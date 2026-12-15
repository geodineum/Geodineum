#!/bin/bash
# acl-audit.sh — what every ValKey ACL user accepts, and how wide it is.
#
# Written because rotating one user's password revealed that gnode_daemon accepted THREE: the
# rotation removed the one it replaced and reported success, while two from earlier eras still
# authenticated and nothing tracked them. This asks the same question of every user.
#
# Read-only by default. Never prints a password or a hash. Run as root on the master node (it holds
# the ACL and the credential files).
#
#   sudo scripts/acl-audit.sh                 # the table + what needs a decision
#   sudo scripts/acl-audit.sh --prune <user>  # reduce ONE user to its current password
#   sudo scripts/acl-audit.sh --prune-all     # every user whose current password is identifiable
#   sudo scripts/acl-audit.sh --delete-disabled  # remove users that are `off`
#
# A prune only ever removes a hash when exactly one of the user's hashes matches a credential file
# on disk: that is the proof of which password is in use. Anything else is reported, not touched.
set -euo pipefail
MODE=report; TARGET=""
case "${1:-}" in
    "")         MODE=report ;;
    --prune)    MODE=prune; TARGET="${2:-}"; [[ -n "$TARGET" ]] || { echo "--prune needs a user name" >&2; exit 2; } ;;
    --prune-all) MODE=prune-all ;;
    --delete-disabled) MODE=delete-disabled ;;
    *) echo "usage: $0 [--prune <user>|--prune-all|--delete-disabled]" >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo "run as root on the master node (reads the ACL and the credential files)" >&2; exit 1; }

PORT=${VALKEY_PORT:-47445}
ADMIN_PW="$(</etc/geodineum/credentials/valkey.password)"
A() { REDISCLI_AUTH="$ADMIN_PW" valkey-cli -e --no-auth-warning --raw -p "$PORT" "$@"; }
TMP=$(mktemp -d); chmod 700 "$TMP"; trap 'rm -rf "$TMP"' EXIT

# Every credential this host holds, as hash -> path. A user's password is "identified" when one of
# its hashes is in here; that is what makes a prune provable rather than hopeful.
: > "$TMP/known"
while IFS= read -r f; do
    [[ -r "$f" ]] || continue
    printf '%s\t%s\n' "$(printf '%s' "$(<"$f")" | sha256sum | cut -d' ' -f1)" "$f" >> "$TMP/known"
done < <(find /etc/geodineum -maxdepth 3 -type f \( -name '*.password' -o -name '*.txt' \) 2>/dev/null | sort)

A ACL LIST > "$TMP/live"
aclfile=$(A CONFIG GET aclfile | sed -n 2p)

python3 - "$TMP" "$aclfile" "$MODE" "$TARGET" <<'PY' > "$TMP/report"
import hashlib, re, sys
tmp, aclfile, mode, target = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
known = {}
for line in open(f"{tmp}/known"):
    h, path = line.rstrip("\n").split("\t", 1)
    known.setdefault(h, path)

users = []
for line in open(f"{tmp}/live"):
    line = line.strip()
    if not line.startswith("user "):
        continue
    parts = line.split()
    name, toks = parts[1], parts[2:]
    hashes = [t[1:] for t in toks if re.fullmatch(r"#[0-9a-f]{64}", t)]
    users.append({
        "user": name,
        "on": "on" in toks,
        "nopass": "nopass" in toks,
        "hashes": hashes,
        "matched": [h for h in hashes if h in known],
        "keys": [t for t in toks if t[:1] in "~%"],
        "chans": [t for t in toks if t.startswith("&")],
        "cmds": [t for t in toks if t[:1] in "+-"],
    })

wide_keys = lambda u: any(k in ("~*", "%RW~*") for k in u["keys"])
wide_cmds = lambda u: any(c in ("+@all", "allcommands") for c in u["cmds"])

print(f"{len(users)} ACL users\n")
print(f"{'user':28} {'state':6} {'pw':>2} {'known':>5}  {'keys':>4} {'chan':>4}  grants")
for u in sorted(users, key=lambda u: (-len(u["hashes"]), u["user"])):
    state = "off" if not u["on"] else ("NOPASS" if u["nopass"] else "on")
    grants = []
    if wide_keys(u): grants.append("~* whole keyspace")
    if wide_cmds(u): grants.append("+@all every command")
    if "&*" in u["chans"]: grants.append("&* all channels")
    print(f"{u['user']:28} {state:6} {len(u['hashes']):>2} {len(u['matched']):>5}  "
          f"{len(u['keys']):>4} {len(u['chans']):>4}  {', '.join(grants)}")

def decisions():
    out = []
    for u in users:
        if u["on"] and u["nopass"]:
            why = "enabled with NO password — anyone who can reach the port is this user"
            if u["user"] == "default":
                why += ". Note `requirepass` in the config is IGNORED once an aclfile defines " \
                       "`default`, so a password in valkey.conf does not protect it"
            out.append((u["user"], why))
        extra = len(u["hashes"]) - 1
        if extra > 0:
            if len(u["matched"]) == 1:
                out.append((u["user"], f"accepts {len(u['hashes'])} passwords; the current one is identifiable "
                                       f"({known[u['matched'][0]]}) — prunable"))
            elif len(u["matched"]) == 0:
                out.append((u["user"], f"accepts {len(u['hashes'])} passwords and NONE matches a credential file "
                                       f"on this host — decide before removing any"))
            else:
                out.append((u["user"], f"accepts {len(u['hashes'])} passwords and {len(u['matched'])} match a "
                                       f"credential file — two live consumers, or a stale copy"))
        elif len(u["hashes"]) == 1 and not u["matched"] and u["on"] and not u["nopass"]:
            out.append((u["user"], "its single password matches no credential file here — held by another node, "
                                   "or orphaned"))
        if not u["on"]:
            out.append((u["user"], "disabled — delete it if nothing is coming back"))
    return out

d = decisions()
print(f"\n{len(d)} things needing a decision" + (":" if d else ""))
for user, why in d:
    print(f"  {user:28} {why}")

if mode == "delete-disabled":
    print("\nDELETE")
    for u in users:
        if u["user"] == "default":
            continue                      # ValKey refuses it anyway; say nothing
        if u["on"]:
            continue
        print(f"  DELETE {u['user']}")

if mode in ("prune", "prune-all"):
    print("\nPRUNE")
    for u in users:
        if mode == "prune" and u["user"] != target:
            continue
        if len(u["hashes"]) <= 1:
            print(f"  skip {u['user']}: nothing to remove")
            continue
        if len(u["matched"]) != 1:
            print(f"  REFUSE {u['user']}: {len(u['matched'])} of its {len(u['hashes'])} passwords match a "
                  f"credential file; a prune needs exactly one")
            continue
        print(f"  PRUNE {u['user']} {u['matched'][0]} {known[u['matched'][0]]}")
PY
sed -n '1,/^PRUNE$/p' "$TMP/report" | sed '/^PRUNE$/d'
if [[ -n "$aclfile" ]]; then
    m=$(stat -c '%a' "$aclfile"); o=$(stat -c '%U:%G' "$aclfile")
    echo
    echo "aclfile $aclfile is $o $m"
    case "$m" in *[4567]) echo "  ^ world-readable, and it holds every hash: chmod 0640 $aclfile" ;; esac
fi

[[ "$MODE" == report ]] && {
    echo
    echo "Read-only. On the master node:"
    echo "  sudo $0 --prune <user>        reduce a user to its current password"
    echo "  sudo $0 --delete-disabled     remove the users that are off"
    exit 0
}

if [[ "$MODE" == delete-disabled ]]; then
    rc=0
    # Re-read state per user at the moment of deletion: the report was a snapshot,
    # and a user that came back on since then must not be removed.
    while read -r _ user; do
        [[ -n "${user:-}" ]] || continue
        if A ACL GETUSER "$user" | sed -n '2p' | grep -x on >/dev/null 2>&1; then
            echo "  REFUSE $user: it is enabled now (it was off when the report ran)"; rc=1; continue
        fi
        n=$(A ACL DELUSER "$user")
        [[ "$n" == 1 ]] && echo "  deleted $user" || { echo "  FAILED to delete $user"; rc=1; }
    done < <(sed -n '/^DELETE$/,$p' "$TMP/report" | grep '^  DELETE ')
    [[ -n "$(A CONFIG GET aclfile | sed -n 2p)" ]] && A ACL SAVE >/dev/null
    echo "  ACL saved; the removal survives a restart."
    exit "$rc"
fi

# ── prune: only the lines the report proved
rc=0
while read -r _ user hash path; do
    [[ -n "${user:-}" ]] || continue
    before=$(A ACL GETUSER "$user" | paste -sd'|' -)
    A ACL SETUSER "$user" resetpass "#$hash" >/dev/null
    out=$(REDISCLI_AUTH="$(<"$path")" valkey-cli -e --no-auth-warning --raw -p "$PORT" --user "$user" PING 2>&1 || true)
    if [[ "$out" != PONG ]]; then
        echo "  $user: the identified password failed after the reset — restoring every previous hash" >&2
        while IFS= read -r h; do A ACL SETUSER "$user" "#$h" >/dev/null; done \
            < <(tr '|' '\n' <<<"$before" | grep '^[0-9a-f]\{64\}$')
        rc=1; continue
    fi
    echo "  $user: now accepts only the password in $path"
done < <(sed -n '/^PRUNE$/,$p' "$TMP/report" | grep '^  PRUNE ')
[[ -n "$(A CONFIG GET aclfile | sed -n 2p)" ]] && A ACL SAVE >/dev/null
sed -n '/^PRUNE$/,$p' "$TMP/report" | grep -E '^  (skip|REFUSE)' || true
exit "$rc"
