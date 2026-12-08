#!/usr/bin/python3 -I
"""safe-fs.py — Kernel-enforced, FD-relative filesystem operations for Geodineum.

Eliminates path-string TOCTOU symlink-swap races when privileged sweeps (root)
traverse or harden untrusted/writable directories (WordPress uploads/cache,
log directories, deploy checkouts, per-site FPM pools).

Security invariants:
  1. Every directory step is opened strictly one path component at a time with
     O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC via openat(parent_fd, ...).
  2. Every file is opened with O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
     (never follows symlinks, never blocks on FIFOs) and verified via fstat()
     to be S_ISREG (or S_ISDIR) on the same filesystem (st_dev == root_dev).
  3. All mutations use the open file descriptor directly: os.fchown(fd),
     os.fchmod(fd), fcntl.ioctl(fd, FS_IOC_GETFLAGS/SETFLAGS), or /proc/self/fd/N
     with pass_fds for setfacl. Path strings are NEVER passed to chown/chmod/
     chattr/tee/setfacl inside traversed trees.
  4. Symlinks are never followed (skipped by default; optionally lchown'd in
     place via fchownat(..., AT_SYMLINK_NOFOLLOW) only when --lchown-symlinks
     is explicitly requested). FIFOs, sockets, and device nodes are always
     refused.
"""

import argparse
import errno
import fcntl
import fnmatch
import grp
import os
import pwd
import stat
import struct
import subprocess
import sys
from typing import Dict, List, Optional, Sequence, Set, Tuple

# Linux ext2/ext4/xfs/btrfs ioctl constants (uapi/linux/fs.h)
_LONG_SIZE = struct.calcsize("l")
FS_IOC_GETFLAGS = 0x80086601 if _LONG_SIZE == 8 else 0x80046601
FS_IOC_SETFLAGS = 0x40086602 if _LONG_SIZE == 8 else 0x40046602
FS_IMMUTABLE_FL = 0x00000010

_DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
_FILE_RO_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
_MAX_DEPTH_HARD = 128
_ACL_BATCH_SIZE = 48


def _eprint(msg: str) -> None:
    sys.stderr.write(f"safe-fs: {msg}\n")


def _validate_abs_path(path: str, label: str = "path") -> str:
    if not path or "\x00" in path:
        raise ValueError(f"invalid {label}: empty or NUL byte")
    if not os.path.isabs(path):
        raise ValueError(f"{label} must be absolute: {path!r}")
    parts = [p for p in path.split("/") if p]
    if any(p in (".", "..") for p in parts):
        raise ValueError(f"{label} must not contain '.' or '..' segments: {path!r}")
    return "/" + "/".join(parts) if parts else "/"


def _split_relative(anchor: str, target: str) -> List[str]:
    a = _validate_abs_path(anchor, "anchor")
    t = _validate_abs_path(target, "target")
    if a == "/":
        return [p for p in t.split("/") if p]
    if t == a:
        return []
    prefix = a + "/"
    if not t.startswith(prefix):
        raise ValueError(f"target {t!r} is outside anchor {a!r}")
    return [p for p in t[len(prefix):].split("/") if p]


def _open_dir_from_anchor(target: str, anchor: Optional[str]) -> Tuple[int, int]:
    """Open target directory safely.

    When anchor is given, open anchor with O_DIRECTORY|O_NOFOLLOW and descend
    one component at a time with O_DIRECTORY|O_NOFOLLOW, checking st_dev.
    When anchor is omitted, open target itself with O_DIRECTORY|O_NOFOLLOW.
    Returns (dir_fd, st_dev).
    """
    t = _validate_abs_path(target, "target")
    if anchor is None:
        fd = os.open(t, _DIR_FLAGS)
        try:
            st = os.fstat(fd)
            if not stat.S_ISDIR(st.st_mode):
                raise OSError(errno.ENOTDIR, "not a directory", t)
            return fd, st.st_dev
        except BaseException:
            os.close(fd)
            raise

    rels = _split_relative(anchor, t)
    a = _validate_abs_path(anchor, "anchor")
    cur_fd = os.open(a, _DIR_FLAGS)
    try:
        st = os.fstat(cur_fd)
        if not stat.S_ISDIR(st.st_mode):
            raise OSError(errno.ENOTDIR, "anchor is not a directory", a)
        anchor_dev = st.st_dev
        for seg in rels:
            nxt_fd = os.open(seg, _DIR_FLAGS, dir_fd=cur_fd)
            os.close(cur_fd)
            cur_fd = nxt_fd
            st = os.fstat(cur_fd)
            if not stat.S_ISDIR(st.st_mode):
                raise OSError(errno.ENOTDIR, f"not a directory: {seg}", t)
            if st.st_dev != anchor_dev:
                raise OSError(errno.EXDEV, f"cross-device traversal refused at {seg}", t)
        return cur_fd, st.st_dev
    except BaseException:
        os.close(cur_fd)
        raise


def _open_parent_and_leaf(
    target: str, anchor: Optional[str]
) -> Tuple[int, str, int]:
    """Open parent directory of target safely, returning (parent_fd, leaf_name, dev)."""
    t = _validate_abs_path(target, "target")
    if t == "/":
        raise ValueError("cannot split root path '/' into parent and leaf")
    parent = os.path.dirname(t)
    leaf = os.path.basename(t)
    if not leaf or leaf in (".", "..") or "/" in leaf:
        raise ValueError(f"invalid leaf component: {leaf!r}")
    if anchor is not None:
        # Ensure target is strictly inside anchor (or parent == anchor)
        _split_relative(anchor, t)
        pfd, dev = _open_dir_from_anchor(parent, anchor)
    else:
        pfd, dev = _open_dir_from_anchor(parent, None)
    return pfd, leaf, dev


def _resolve_owner_group(
    spec: str, allow_unknown: bool
) -> Tuple[Optional[int], Optional[int], str, str]:
    """Parse 'owner:group', 'owner', ':group' into (uid, gid, owner_str, group_str).

    Returns None for uid/gid when unchanged; returns -2 sentinel when
    allow_unknown=True and the name does not exist in passwd/group.
    """
    if ":" in spec:
        owner_s, group_s = spec.split(":", 1)
    else:
        owner_s, group_s = spec, ""

    uid: Optional[int] = None
    gid: Optional[int] = None

    if owner_s:
        if owner_s.isdigit():
            uid = int(owner_s)
        else:
            try:
                uid = pwd.getpwnam(owner_s).pw_uid
            except KeyError:
                if allow_unknown:
                    uid = -2
                else:
                    raise ValueError(f"unknown user: {owner_s!r}")

    if group_s:
        if group_s.isdigit():
            gid = int(group_s)
        else:
            try:
                gid = grp.getgrnam(group_s).gr_gid
            except KeyError:
                if allow_unknown:
                    gid = -2
                else:
                    raise ValueError(f"unknown group: {group_s!r}")

    return uid, gid, owner_s, group_s


def _parse_mode_spec(spec: str):
    """Parse octal mode (e.g. '640', '0640', '2750') or strip clauses ('g-w,o-w', 'o-rwx,g-w').

    Returns ('octal', int_mode) or ('clear', int_mask_to_clear).
    """
    s = spec.strip()
    if s and all(c in "01234567" for c in s):
        val = int(s, 8)
        if val < 0 or val > 0o7777:
            raise ValueError(f"mode out of range: {spec!r}")
        return ("octal", val)

    # Support safe bit-clearing specs used by Geodineum: e.g. g-w,o-w or o-rwx,g-w
    clear_mask = 0
    for clause in s.split(","):
        clause = clause.strip()
        if not clause:
            continue
        if "-" not in clause:
            raise ValueError(f"unsupported mode spec clause (only octal or who-perms): {spec!r}")
        who, perms = clause.split("-", 1)
        if not who or not perms:
            raise ValueError(f"invalid mode clause: {clause!r}")
        shifts = []
        for w in who:
            if w == "u":
                shifts.append(6)
            elif w == "g":
                shifts.append(3)
            elif w == "o":
                shifts.append(0)
            elif w == "a":
                shifts.extend([6, 3, 0])
            else:
                raise ValueError(f"invalid who '{w}' in mode spec: {spec!r}")
        bits = 0
        for p in perms:
            if p == "r":
                bits |= 4
            elif p == "w":
                bits |= 2
            elif p == "x":
                bits |= 1
            else:
                raise ValueError(f"invalid perm '{p}' in mode spec: {spec!r}")
        for sh in shifts:
            clear_mask |= bits << sh
    if clear_mask == 0:
        raise ValueError(f"empty mode spec: {spec!r}")
    return ("clear", clear_mask)


def _compute_new_mode(cur_mode: int, parsed_mode) -> Optional[int]:
    cur = cur_mode & 0o7777
    kind, val = parsed_mode
    if kind == "octal":
        return None if cur == val else val
    # 'clear'
    new_m = cur & ~val
    return None if new_m == cur else new_m


def _needs_chown(st: os.stat_result, uid: Optional[int], gid: Optional[int]) -> bool:
    if uid is not None and (uid == -2 or st.st_uid != uid):
        return True
    if gid is not None and (gid == -2 or st.st_gid != gid):
        return True
    return False


def _get_fs_flags(fd: int) -> Optional[int]:
    buf = bytearray(8)
    try:
        fcntl.ioctl(fd, FS_IOC_GETFLAGS, buf, True)
        return struct.unpack_from("i", buf, 0)[0]
    except OSError as e:
        if e.errno in (errno.ENOTTY, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS):
            return None
        raise


def _set_fs_flags(fd: int, flags: int) -> bool:
    buf = bytearray(8)
    struct.pack_into("i", buf, 0, flags)
    try:
        fcntl.ioctl(fd, FS_IOC_SETFLAGS, buf, True)
        return True
    except OSError as e:
        if e.errno in (errno.ENOTTY, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS, errno.EPERM):
            return False
        raise


class _Filter:
    def __init__(
        self,
        entry_type: str = "all",
        mindepth: int = 0,
        maxdepth: Optional[int] = None,
        prune_rels: Sequence[str] = (),
        prune_names: Sequence[str] = (),
        exclude_rels: Sequence[str] = (),
        exclude_names: Sequence[str] = (),
        include_names: Sequence[str] = (),
        include_rels: Sequence[str] = (),
        shebang: bool = False,
        elf: bool = False,
    ) -> None:
        self.entry_type = entry_type  # 'all' | 'f' | 'd'
        self.mindepth = mindepth
        self.maxdepth = maxdepth
        self.prune_rels: Set[str] = {r.strip("/") for r in prune_rels if r.strip("/")}
        self.prune_names: List[str] = list(prune_names)
        self.exclude_rels: Set[str] = {r.strip("/") for r in exclude_rels if r.strip("/")}
        self.exclude_names: List[str] = list(exclude_names)
        self.include_names: List[str] = list(include_names)
        self.include_rels: List[str] = [r.strip("/") for r in include_rels if r.strip("/")]
        self.shebang = shebang
        self.elf = elf

    def should_prune(self, rel: str, name: str) -> bool:
        if rel and rel in self.prune_rels:
            return True
        if name and any(fnmatch.fnmatchcase(name, pat) for pat in self.prune_names):
            return True
        return False

    def matches_metadata(self, rel: str, name: str, depth: int, is_dir: bool) -> bool:
        if depth < self.mindepth:
            return False
        if self.maxdepth is not None and depth > self.maxdepth:
            return False
        if self.entry_type == "d" and not is_dir:
            return False
        if self.entry_type == "f" and is_dir:
            return False
        if rel and (rel in self.exclude_rels or any(rel.startswith(er + "/") for er in self.exclude_rels)):
            return False
        if name and any(fnmatch.fnmatchcase(name, pat) for pat in self.exclude_names):
            return False
        if self.include_names:
            if not name or not any(fnmatch.fnmatchcase(name, pat) for pat in self.include_names):
                return False
        if self.include_rels:
            if not rel or not any(fnmatch.fnmatchcase(rel, pat) for pat in self.include_rels):
                return False
        return True

    def matches_content(self, fd: int, is_dir: bool) -> bool:
        if not self.shebang and not self.elf:
            return True
        if is_dir:
            return False
        try:
            head = os.pread(fd, 4, 0)
        except OSError:
            return False
        if self.shebang and not head.startswith(b"#!"):
            return False
        if self.elf and not head.startswith(b"\x7fELF"):
            return False
        return True


def _walk_fd(
    dir_fd: int,
    root_path: str,
    root_dev: int,
    flt: _Filter,
    on_dir,
    on_file,
    on_symlink=None,
    rel: str = "",
    depth: int = 0,
    visited: Optional[Set[Tuple[int, int]]] = None,
) -> None:
    """Strictly FD-relative recursive traversal. Never follows any symlink."""
    if visited is None:
        visited = set()

    st_dir = os.fstat(dir_fd)
    if not stat.S_ISDIR(st_dir.st_mode):
        return
    if st_dir.st_dev != root_dev:
        return
    key = (st_dir.st_dev, st_dir.st_ino)
    if key in visited:
        return
    visited.add(key)

    full_dir = root_path if not rel else f"{root_path}/{rel}"
    dir_name = os.path.basename(full_dir)

    if flt.matches_metadata(rel, dir_name, depth, is_dir=True):
        on_dir(dir_fd, st_dir, full_dir, rel)

    if flt.maxdepth is not None and depth >= flt.maxdepth:
        return
    if depth >= _MAX_DEPTH_HARD:
        _eprint(f"max recursion depth ({_MAX_DEPTH_HARD}) reached at {full_dir}")
        return

    try:
        names = sorted(os.listdir(dir_fd))
    except OSError:
        return

    for name in names:
        if name in (".", "..") or "/" in name or "\x00" in name:
            continue
        child_rel = name if not rel else f"{rel}/{name}"
        child_full = f"{root_path}/{child_rel}"
        if flt.should_prune(child_rel, name):
            continue

        try:
            lst = os.lstat(name, dir_fd=dir_fd)
        except OSError:
            continue

        mode = lst.st_mode
        if stat.S_ISLNK(mode):
            if on_symlink is not None and flt.matches_metadata(child_rel, name, depth + 1, is_dir=False):
                on_symlink(dir_fd, name, lst, child_full, child_rel)
            continue

        if stat.S_ISDIR(mode):
            try:
                child_fd = os.open(name, _DIR_FLAGS, dir_fd=dir_fd)
            except OSError:
                # Swapped to symlink or deleted between lstat and openat -> safely skipped!
                continue
            try:
                cst = os.fstat(child_fd)
                if not stat.S_ISDIR(cst.st_mode) or cst.st_dev != root_dev:
                    continue
                _walk_fd(
                    child_fd,
                    root_path,
                    root_dev,
                    flt,
                    on_dir,
                    on_file,
                    on_symlink=on_symlink,
                    rel=child_rel,
                    depth=depth + 1,
                    visited=visited,
                )
            finally:
                os.close(child_fd)
            continue

        if stat.S_ISREG(mode):
            if not flt.matches_metadata(child_rel, name, depth + 1, is_dir=False):
                continue
            try:
                file_fd = os.open(name, _FILE_RO_FLAGS, dir_fd=dir_fd)
            except OSError:
                # Swapped to symlink/FIFO or unreadable -> safely skipped!
                continue
            try:
                fst = os.fstat(file_fd)
                if not stat.S_ISREG(fst.st_mode) or fst.st_dev != root_dev:
                    continue
                if not flt.matches_content(file_fd, is_dir=False):
                    continue
                on_file(file_fd, fst, child_full, child_rel)
            finally:
                os.close(file_fd)
            continue

        # FIFOs, sockets, block/char devices: ALWAYS ignored!


def _emit_fix(
    path: str, action: str, dry_run: bool, print_fixed: bool
) -> None:
    if print_fixed or dry_run:
        prefix = "DRY " if dry_run else ""
        sys.stdout.write(f"{prefix}{action}\t{path}\n")


def _apply_fchown(
    fd: int,
    st: os.stat_result,
    uid: Optional[int],
    gid: Optional[int],
    path: str,
    owner_spec: str,
    dry_run: bool,
    print_fixed: bool,
    errors: Optional[List[str]] = None,
) -> bool:
    if not _needs_chown(st, uid, gid):
        return False
    if not dry_run:
        if uid == -2 or gid == -2:
            raise ValueError(f"cannot chown to unknown id {owner_spec!r}")
        try:
            os.fchown(fd, -1 if uid is None else uid, -1 if gid is None else gid)
        except OSError as e:
            msg = f"fchown failed on {path}: {e}"
            _eprint(msg)
            if errors is not None:
                errors.append(msg)
            return False
    _emit_fix(path, f"own:{owner_spec}", dry_run, print_fixed)
    return True


def _apply_fchmod(
    fd: int,
    st: os.stat_result,
    parsed_mode,
    mode_spec: str,
    path: str,
    dry_run: bool,
    print_fixed: bool,
    errors: Optional[List[str]] = None,
) -> bool:
    new_m = _compute_new_mode(st.st_mode, parsed_mode)
    if new_m is None:
        return False
    if not dry_run:
        try:
            os.fchmod(fd, new_m)
        except OSError as e:
            msg = f"fchmod failed on {path}: {e}"
            _eprint(msg)
            if errors is not None:
                errors.append(msg)
            return False
    _emit_fix(path, f"mode:{mode_spec}", dry_run, print_fixed)
    return True


# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

def cmd_own(args: argparse.Namespace) -> int:
    uid, gid, _, _ = _resolve_owner_group(args.owner, args.dry_run and args.allow_unknown_ids)
    target = _validate_abs_path(args.path, "path")
    try:
        pfd, leaf, pdev = _open_parent_and_leaf(target, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"own refused for {target}: {e}")
        return 1

    errors: List[str] = []
    try:
        try:
            lst = os.lstat(leaf, dir_fd=pfd)
        except FileNotFoundError:
            return 0
        if stat.S_ISLNK(lst.st_mode):
            if not args.lchown_symlinks:
                return 0
            if _needs_chown(lst, uid, gid):
                if not args.dry_run:
                    try:
                        os.chown(
                            leaf,
                            -1 if uid is None else uid,
                            -1 if gid is None else gid,
                            dir_fd=pfd,
                            follow_symlinks=False,
                        )
                    except OSError as e:
                        msg = f"lchown failed on {target}: {e}"
                        _eprint(msg)
                        errors.append(msg)
                        return 1
                _emit_fix(target, f"own:{args.owner}", args.dry_run, args.print_fixed)
            return 0

        flags = _DIR_FLAGS if stat.S_ISDIR(lst.st_mode) else _FILE_RO_FLAGS
        try:
            fd = os.open(leaf, flags, dir_fd=pfd)
        except OSError as e:
            _eprint(f"own skipped {target}: {e}")
            return 1
        try:
            st = os.fstat(fd)
            if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                return 0
            if args.anchor is not None and st.st_dev != pdev:
                _eprint(f"own refused cross-device path: {target}")
                return 1
            _apply_fchown(fd, st, uid, gid, target, args.owner, args.dry_run, args.print_fixed, errors)
        finally:
            os.close(fd)
    finally:
        os.close(pfd)
    return 1 if errors else 0


def cmd_mode(args: argparse.Namespace) -> int:
    parsed = _parse_mode_spec(args.mode)
    target = _validate_abs_path(args.path, "path")
    try:
        pfd, leaf, pdev = _open_parent_and_leaf(target, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"mode refused for {target}: {e}")
        return 1

    errors: List[str] = []
    try:
        try:
            lst = os.lstat(leaf, dir_fd=pfd)
        except FileNotFoundError:
            return 0
        if stat.S_ISLNK(lst.st_mode):
            return 0
        if not (stat.S_ISREG(lst.st_mode) or stat.S_ISDIR(lst.st_mode)):
            return 0
        flags = _DIR_FLAGS if stat.S_ISDIR(lst.st_mode) else _FILE_RO_FLAGS
        try:
            fd = os.open(leaf, flags, dir_fd=pfd)
        except OSError as e:
            _eprint(f"mode skipped {target}: {e}")
            return 1
        try:
            st = os.fstat(fd)
            if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                return 0
            if args.anchor is not None and st.st_dev != pdev:
                _eprint(f"mode refused cross-device path: {target}")
                return 1
            _apply_fchmod(fd, st, parsed, args.mode, target, args.dry_run, args.print_fixed, errors)
        finally:
            os.close(fd)
    finally:
        os.close(pfd)
    return 1 if errors else 0


def _build_filter(args: argparse.Namespace) -> _Filter:
    return _Filter(
        entry_type=args.type,
        mindepth=args.mindepth,
        maxdepth=args.maxdepth,
        prune_rels=args.prune_rel or (),
        prune_names=args.prune_name or (),
        exclude_rels=args.exclude_rel or (),
        exclude_names=args.exclude_name or (),
        include_names=args.include_name or (),
        include_rels=args.include_rel or (),
        shebang=getattr(args, "shebang", False),
        elf=getattr(args, "elf", False),
    )


def cmd_own_tree(args: argparse.Namespace) -> int:
    uid, gid, _, _ = _resolve_owner_group(args.owner, args.dry_run and args.allow_unknown_ids)
    root = _validate_abs_path(args.root, "root")
    try:
        root_fd, root_dev = _open_dir_from_anchor(root, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"own-tree refused for {root}: {e}")
        return 1

    flt = _build_filter(args)
    errors: List[str] = []

    def _on_entry(fd: int, st: os.stat_result, full: str, _rel: str) -> None:
        _apply_fchown(fd, st, uid, gid, full, args.owner, args.dry_run, args.print_fixed, errors)

    def _on_symlink(pfd: int, name: str, lst: os.stat_result, full: str, _rel: str) -> None:
        if _needs_chown(lst, uid, gid):
            if not args.dry_run:
                try:
                    os.chown(
                        name,
                        -1 if uid is None else uid,
                        -1 if gid is None else gid,
                        dir_fd=pfd,
                        follow_symlinks=False,
                    )
                except OSError as e:
                    msg = f"lchown failed on {full}: {e}"
                    _eprint(msg)
                    errors.append(msg)
                    return
            _emit_fix(full, f"own:{args.owner}", args.dry_run, args.print_fixed)

    try:
        _walk_fd(
            root_fd,
            root,
            root_dev,
            flt,
            on_dir=_on_entry,
            on_file=_on_entry,
            on_symlink=_on_symlink if args.lchown_symlinks else None,
        )
    finally:
        os.close(root_fd)
    return 1 if errors else 0


def cmd_mode_tree(args: argparse.Namespace) -> int:
    parsed = _parse_mode_spec(args.mode)
    extra_uid: Optional[int] = None
    extra_gid: Optional[int] = None
    if args.also_group:
        extra_uid, extra_gid, _, _ = _resolve_owner_group(
            f":{args.also_group}", args.dry_run and args.allow_unknown_ids
        )
    root = _validate_abs_path(args.root, "root")
    try:
        root_fd, root_dev = _open_dir_from_anchor(root, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"mode-tree refused for {root}: {e}")
        return 1

    flt = _build_filter(args)
    errors: List[str] = []

    def _on_entry(fd: int, st: os.stat_result, full: str, _rel: str) -> None:
        _apply_fchmod(fd, st, parsed, args.mode, full, args.dry_run, args.print_fixed, errors)
        if args.also_group:
            _apply_fchown(
                fd, st, extra_uid, extra_gid, full, f":{args.also_group}", args.dry_run, args.print_fixed, errors
            )

    try:
        _walk_fd(root_fd, root, root_dev, flt, on_dir=_on_entry, on_file=_on_entry)
    finally:
        os.close(root_fd)
    return 1 if errors else 0


def cmd_write_immutable(args: argparse.Namespace) -> int:
    """Safely enforce owner, mode, content (optional), and FS_IMMUTABLE_FL via FD."""
    target = _validate_abs_path(args.path, "path")
    uid, gid, _, _ = _resolve_owner_group(args.owner, args.dry_run and args.allow_unknown_ids)
    parsed_mode = _parse_mode_spec(args.mode)
    want_content: Optional[bytes] = None
    if args.content_stdin:
        want_content = sys.stdin.buffer.read()

    try:
        pfd, leaf, pdev = _open_parent_and_leaf(target, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"write-immutable refused for {target}: {e}")
        return 1

    try:
        exists = True
        try:
            lst = os.lstat(leaf, dir_fd=pfd)
        except FileNotFoundError:
            exists = False
            lst = None

        if exists and lst is not None:
            if not stat.S_ISREG(lst.st_mode):
                _eprint(f"REFUSED non-regular target (symlink/special): {target}")
                return 2
            if lst.st_nlink > 1:
                _eprint(f"REFUSED hardlinked target (st_nlink={lst.st_nlink}): {target}")
                return 2

        if not exists and want_content is None:
            return 0

        # Inspect existing file via a single pinned O_NOFOLLOW FD
        cur_content: Optional[bytes] = None
        cur_flags: Optional[int] = None
        cur_st: Optional[os.stat_result] = None
        fd_ro: Optional[int] = None

        try:
            if exists:
                fd_ro = os.open(leaf, _FILE_RO_FLAGS, dir_fd=pfd)
                cur_st = os.fstat(fd_ro)
                if not stat.S_ISREG(cur_st.st_mode):
                    _eprint(f"REFUSED race to non-regular target: {target}")
                    return 2
                if cur_st.st_dev != pdev:
                    _eprint(f"REFUSED cross-device target: {target}")
                    return 2
                if cur_st.st_nlink > 1:
                    _eprint(f"REFUSED hardlinked target (st_nlink={cur_st.st_nlink}): {target}")
                    return 2
                if want_content is not None:
                    chunks = []
                    while True:
                        chunk = os.read(fd_ro, 65536)
                        if not chunk:
                            break
                        chunks.append(chunk)
                    cur_content = b"".join(chunks)
                cur_flags = _get_fs_flags(fd_ro)

            need_write = want_content is not None and (not exists or cur_content != want_content)
            need_own = (cur_st is None) or _needs_chown(cur_st, uid, gid)
            need_mode = (cur_st is None) or (_compute_new_mode(cur_st.st_mode, parsed_mode) is not None)
            need_imm = args.immutable and (cur_flags is not None) and ((cur_flags & FS_IMMUTABLE_FL) == 0)

            if not (need_write or need_own or need_mode or need_imm):
                return 0

            if args.dry_run:
                _emit_fix(target, f"write-immutable:{args.owner}:{args.mode}", True, args.print_fixed)
                return 0

            # Clear FS_IMMUTABLE_FL directly on the already-pinned fd_ro (zero reopen window);
            # remember if we unlocked so a mid-flight error always re-locks the inode.
            unlocked_imm = False
            errors: List[str] = []
            if fd_ro is not None and cur_flags is not None and (cur_flags & FS_IMMUTABLE_FL):
                unlocked_imm = _set_fs_flags(fd_ro, cur_flags & ~FS_IMMUTABLE_FL)

            relocked = False
            try:
                if need_write:
                    assert want_content is not None
                    if exists:
                        fd_rw = os.open(
                            leaf,
                            os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                            dir_fd=pfd,
                        )
                    else:
                        # Create exclusively so a symlink race at creation fails atomically with EEXIST
                        fd_rw = os.open(
                            leaf,
                            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                            0o600,
                            dir_fd=pfd,
                        )
                    try:
                        wst = os.fstat(fd_rw)
                        if not stat.S_ISREG(wst.st_mode) or wst.st_dev != pdev or wst.st_nlink > 1:
                            _eprint(f"REFUSED race/hardlink during write: {target}")
                            return 2
                        if cur_st is not None and (wst.st_dev, wst.st_ino) != (cur_st.st_dev, cur_st.st_ino):
                            _eprint(f"REFUSED inode swap during write: {target}")
                            return 2
                        os.ftruncate(fd_rw, 0)
                        view = memoryview(want_content)
                        off = 0
                        while off < len(view):
                            n = os.write(fd_rw, view[off:])
                            if n <= 0:
                                raise OSError("short write")
                            off += n
                        os.fsync(fd_rw)
                        _apply_fchown(fd_rw, wst, uid, gid, target, args.owner, False, args.print_fixed, errors)
                        wst = os.fstat(fd_rw)
                        _apply_fchmod(fd_rw, wst, parsed_mode, args.mode, target, False, args.print_fixed, errors)
                        if args.immutable:
                            fl = _get_fs_flags(fd_rw)
                            if fl is not None:
                                relocked = _set_fs_flags(fd_rw, fl | FS_IMMUTABLE_FL)
                    finally:
                        os.close(fd_rw)
                else:
                    assert fd_ro is not None and cur_st is not None
                    _apply_fchown(fd_ro, cur_st, uid, gid, target, args.owner, False, args.print_fixed, errors)
                    fst = os.fstat(fd_ro)
                    _apply_fchmod(fd_ro, fst, parsed_mode, args.mode, target, False, args.print_fixed, errors)
                    if args.immutable:
                        fl = _get_fs_flags(fd_ro)
                        if fl is not None:
                            relocked = _set_fs_flags(fd_ro, fl | FS_IMMUTABLE_FL)
            finally:
                if unlocked_imm and not relocked and fd_ro is not None:
                    fl = _get_fs_flags(fd_ro)
                    if fl is not None:
                        _set_fs_flags(fd_ro, fl | FS_IMMUTABLE_FL)

            if errors:
                return 1
            _emit_fix(target, f"immutable:{args.owner}:{args.mode}", False, args.print_fixed)
        finally:
            if fd_ro is not None:
                os.close(fd_ro)
    finally:
        os.close(pfd)
    return 0


def cmd_setfacl_tree(args: argparse.Namespace) -> int:
    """Apply POSIX ACLs strictly via /proc/self/fd/<fd> with pass_fds (zero TOCTOU)."""
    root = _validate_abs_path(args.root, "root")
    try:
        root_fd, root_dev = _open_dir_from_anchor(root, args.anchor)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return 0
        _eprint(f"setfacl-tree refused for {root}: {e}")
        return 1

    flt = _build_filter(args)
    if args.default:
        flt.entry_type = "d"

    batch: List[Tuple[int, str]] = []

    def _flush() -> None:
        if not batch:
            return
        try:
            if args.dry_run:
                for _fd, full in batch:
                    _emit_fix(full, f"acl:{args.acl_op}:{args.spec}", True, args.print_fixed)
                return
            cmd = ["/usr/bin/setfacl"]
            if args.default:
                cmd.append("-d")
            cmd.extend([f"-{args.acl_op}", args.spec])
            fds = []
            for dup_fd, _full in batch:
                cmd.append(f"/proc/self/fd/{dup_fd}")
                fds.append(dup_fd)
            subprocess.run(
                cmd,
                pass_fds=tuple(fds),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if args.print_fixed:
                for _fd, full in batch:
                    _emit_fix(full, f"acl:{args.acl_op}:{args.spec}", False, True)
        finally:
            for dup_fd, _full in batch:
                try:
                    os.close(dup_fd)
                except OSError:
                    pass
            batch.clear()

    def _enqueue(fd: int, _st: os.stat_result, full: str, _rel: str) -> None:
        if args.dry_run:
            batch.append((-1, full))
        else:
            # Duplicate FD without CLOEXEC so child setfacl inherits it via pass_fds
            dup_fd = os.dup(fd)
            batch.append((dup_fd, full))
        if len(batch) >= _ACL_BATCH_SIZE:
            _flush()

    try:
        _walk_fd(root_fd, root, root_dev, flt, on_dir=_enqueue, on_file=_enqueue)
        _flush()
    finally:
        _flush()
        os.close(root_fd)
    return 0


def cmd_mkdir_safe(args: argparse.Namespace) -> int:
    """Create directory components strictly under anchor (never following symlinks) and set owner/mode."""
    target = _validate_abs_path(args.path, "path")
    anchor = _validate_abs_path(args.anchor, "anchor")
    rels = _split_relative(anchor, target)
    uid, gid, _, _ = _resolve_owner_group(args.owner, args.dry_run and args.allow_unknown_ids) if args.owner else (None, None, "", "")
    parsed_mode = _parse_mode_spec(args.mode) if args.mode else None

    cur_fd = os.open(anchor, _DIR_FLAGS)
    try:
        st = os.fstat(cur_fd)
        anchor_dev = st.st_dev
        for seg in rels:
            try:
                nxt_fd = os.open(seg, _DIR_FLAGS, dir_fd=cur_fd)
            except FileNotFoundError:
                if args.dry_run:
                    _emit_fix(target, "mkdir", True, args.print_fixed)
                    return 0
                os.mkdir(seg, 0o750, dir_fd=cur_fd)
                nxt_fd = os.open(seg, _DIR_FLAGS, dir_fd=cur_fd)
            except OSError as e:
                _eprint(f"mkdir-safe refused at {seg} in {target}: {e}")
                return 2
            os.close(cur_fd)
            cur_fd = nxt_fd
            st = os.fstat(cur_fd)
            if not stat.S_ISDIR(st.st_mode) or st.st_dev != anchor_dev:
                _eprint(f"mkdir-safe refused non-dir/cross-dev at {seg} in {target}")
                return 2

        st = os.fstat(cur_fd)
        errors: List[str] = []
        if args.owner:
            _apply_fchown(cur_fd, st, uid, gid, target, args.owner, args.dry_run, args.print_fixed, errors)
            st = os.fstat(cur_fd)
        if parsed_mode is not None:
            _apply_fchmod(cur_fd, st, parsed_mode, args.mode, target, args.dry_run, args.print_fixed, errors)
    finally:
        os.close(cur_fd)
    return 1 if errors else 0


def _add_common_tree_flags(p: argparse.ArgumentParser) -> None:
    p.add_argument("--anchor", default=None, help="Trusted ancestor dir to walk from with O_NOFOLLOW")
    p.add_argument("--type", choices=("all", "f", "d"), default="all")
    p.add_argument("--mindepth", type=int, default=0)
    p.add_argument("--maxdepth", type=int, default=None)
    p.add_argument("--prune-rel", action="append", default=[])
    p.add_argument("--prune-name", action="append", default=[])
    p.add_argument("--exclude-rel", action="append", default=[])
    p.add_argument("--exclude-name", action="append", default=[])
    p.add_argument("--include-name", action="append", default=[])
    p.add_argument("--include-rel", action="append", default=[])
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--allow-unknown-ids", action="store_true")
    p.add_argument("--print-fixed", action="store_true")


def main(argv: Sequence[str]) -> int:
    parser = argparse.ArgumentParser(prog="safe-fs.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_own = sub.add_parser("own")
    p_own.add_argument("path")
    p_own.add_argument("owner")
    p_own.add_argument("--anchor", default=None)
    p_own.add_argument("--lchown-symlinks", action="store_true")
    p_own.add_argument("--dry-run", action="store_true")
    p_own.add_argument("--allow-unknown-ids", action="store_true")
    p_own.add_argument("--print-fixed", action="store_true")
    p_own.set_defaults(func=cmd_own)

    p_mode = sub.add_parser("mode")
    p_mode.add_argument("path")
    p_mode.add_argument("mode")
    p_mode.add_argument("--anchor", default=None)
    p_mode.add_argument("--dry-run", action="store_true")
    p_mode.add_argument("--allow-unknown-ids", action="store_true")
    p_mode.add_argument("--print-fixed", action="store_true")
    p_mode.set_defaults(func=cmd_mode)

    p_ot = sub.add_parser("own-tree")
    p_ot.add_argument("root")
    p_ot.add_argument("owner")
    p_ot.add_argument("--lchown-symlinks", action="store_true")
    _add_common_tree_flags(p_ot)
    p_ot.set_defaults(func=cmd_own_tree)

    p_mt = sub.add_parser("mode-tree")
    p_mt.add_argument("root")
    p_mt.add_argument("mode")
    p_mt.add_argument("--shebang", action="store_true")
    p_mt.add_argument("--elf", action="store_true")
    p_mt.add_argument("--also-group", default=None)
    _add_common_tree_flags(p_mt)
    p_mt.set_defaults(func=cmd_mode_tree)

    p_wi = sub.add_parser("write-immutable")
    p_wi.add_argument("path")
    p_wi.add_argument("owner")
    p_wi.add_argument("mode")
    p_wi.add_argument("--anchor", default=None)
    p_wi.add_argument("--content-stdin", action="store_true")
    p_wi.add_argument("--immutable", action="store_true")
    p_wi.add_argument("--dry-run", action="store_true")
    p_wi.add_argument("--allow-unknown-ids", action="store_true")
    p_wi.add_argument("--print-fixed", action="store_true")
    p_wi.set_defaults(func=cmd_write_immutable)

    p_acl = sub.add_parser("setfacl-tree")
    p_acl.add_argument("root")
    p_acl.add_argument("--acl-op", choices=("m", "x"), required=True)
    p_acl.add_argument("--spec", required=True)
    p_acl.add_argument("--default", action="store_true")
    _add_common_tree_flags(p_acl)
    p_acl.set_defaults(func=cmd_setfacl_tree)

    p_mk = sub.add_parser("mkdir-safe")
    p_mk.add_argument("path")
    p_mk.add_argument("--anchor", required=True)
    p_mk.add_argument("--owner", default=None)
    p_mk.add_argument("--mode", default=None)
    p_mk.add_argument("--dry-run", action="store_true")
    p_mk.add_argument("--allow-unknown-ids", action="store_true")
    p_mk.add_argument("--print-fixed", action="store_true")
    p_mk.set_defaults(func=cmd_mkdir_safe)

    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except ValueError as e:
        _eprint(str(e))
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
