#!/bin/bash
# =============================================================================
# manifest-trust.sh — Execution trust & Ed25519 signature gates for manifests
# =============================================================================
# Shared trust boundary for `geodineum` CLI manifest command dispatch,
# `lib/manifest-install.sh` lifecycle hooks, `scripts/geodeploy-orchestrator`
# auto-discovery, and `scripts/cli/audit.sh`.
#
# Invariants:
#   1. Path containment: a manifest-declared script (CLI handler, fallback,
#      install/uninstall step, health_check, config.defaults) MUST resolve
#      strictly inside its component root with zero `..` escapes and zero
#      symlinks anywhere along the relative path.
#   2. Root execution gate: when EUID == 0 (e.g. `sudo geodineum <verb>` or
#      `sudo geodineum service install`), a script is refused unless BOTH the
#      component root and the script are owned by root and neither is group-
#      or world-writable (mode & 0022 == 0). Explicit opt-out for local dev
#      testing only: GEODINEUM_ALLOW_UNTRUSTED_EXEC=1.
#   3. Optional Ed25519 manifest signing: when GEODINEUM_REQUIRE_SIGNED_MANIFEST
#      is true/1/yes OR `/etc/geodineum/manifest-allowed-signers` exists and is
#      non-empty (root-owned when EUID == 0), `<manifest>.sig` MUST verify via
#      `ssh-keygen -Y verify -n geodeploy-manifest`.
# =============================================================================

[[ -n "${_GEODINEUM_MANIFEST_TRUST_SH:-}" ]] && return 0
_GEODINEUM_MANIFEST_TRUST_SH=1

GEODINEUM_MANIFEST_ALLOWED_SIGNERS="${GEODINEUM_MANIFEST_ALLOWED_SIGNERS:-/etc/geodineum/manifest-allowed-signers}"
GEODINEUM_REQUIRE_SIGNED_MANIFEST="${GEODINEUM_REQUIRE_SIGNED_MANIFEST:-auto}"

# Resolve a manifest-declared relative path strictly inside <base_dir>,
# rejecting absolute paths, `..`, NULs, and any symlink component under base_dir.
# Prints the normalized absolute path on stdout; returns 0 on success, 1 on refusal.
manifest_safe_child_path() {
    local base_dir="$1"
    local rel_path="$2"
    [[ -n "$base_dir" && -n "$rel_path" ]] || return 1
    local abs_base
    abs_base="$(cd "$base_dir" 2>/dev/null && pwd -P)" || {
        echo "TRUST DENY: base directory missing: ${base_dir}" >&2
        return 1
    }
    (cd / && /usr/bin/python3 -I -c '
import os, stat, sys
base, rel = sys.argv[1], sys.argv[2]
if "\x00" in base or "\x00" in rel:
    sys.stderr.write("TRUST DENY: NUL byte in path\n")
    sys.exit(1)
if os.path.isabs(rel):
    sys.stderr.write(f"TRUST DENY: absolute path not allowed: {rel}\n")
    sys.exit(1)
parts = [p for p in rel.split("/") if p]
if not parts or any(p in (".", "..") for p in parts):
    sys.stderr.write(f"TRUST DENY: traversal segment in path: {rel}\n")
    sys.exit(1)
base_norm = os.path.realpath(base)
if not os.path.isdir(base_norm):
    sys.stderr.write(f"TRUST DENY: base directory missing: {base}\n")
    sys.exit(1)
cur = base_norm
for seg in parts:
    cur = os.path.join(cur, seg)
    try:
        st = os.lstat(cur)
    except OSError:
        sys.stderr.write(f"TRUST DENY: path not found: {cur}\n")
        sys.exit(1)
    if stat.S_ISLNK(st.st_mode):
        sys.stderr.write(f"TRUST DENY: symlink component refused: {cur}\n")
        sys.exit(1)
final_real = os.path.realpath(cur)
if final_real != base_norm and not final_real.startswith(base_norm + os.sep):
    sys.stderr.write(f"TRUST DENY: path escapes component root: {rel}\n")
    sys.exit(1)
if not stat.S_ISREG(st.st_mode):
    sys.stderr.write(f"TRUST DENY: target is not a regular file: {cur}\n")
    sys.exit(1)
print(cur)
' "$abs_base" "$rel_path")
}

# Verify that a manifest-declared executable/script is safe to run.
# Usage: manifest_check_exec_trust <base_dir> <rel_path> [label]
# Prints resolved absolute path on stdout if trusted; emits diagnostic on stderr and returns 1 otherwise.
manifest_check_exec_trust() {
    local base_dir="$1"
    local rel_path="$2"
    local label="${3:-manifest-script}"
    local resolved
    resolved="$(manifest_safe_child_path "$base_dir" "$rel_path")" || return 1

    # Always refuse world-writable scripts, even when non-root.
    local script_perm
    script_perm="$(/usr/bin/stat -c '%a' "$resolved" 2>/dev/null || echo "")"
    if [[ -n "$script_perm" ]] && (( (8#${script_perm} & 8#0002) != 0 )); then
        echo "TRUST DENY [${label}]: world-writable script refused (${resolved}, mode ${script_perm})" >&2
        return 1
    fi

    # Root execution trust boundary: root only executes root-owned, non-group/world-writable scripts
    # inside a root-owned component directory (unless explicitly overridden for local testing).
    if [[ "${EUID:-$(id -u)}" -eq 0 && "${GEODINEUM_ALLOW_UNTRUSTED_EXEC:-0}" != "1" ]]; then
        local base_owner script_owner
        base_owner="$(/usr/bin/stat -c '%U' "$base_dir" 2>/dev/null || echo "")"
        script_owner="$(/usr/bin/stat -c '%U' "$resolved" 2>/dev/null || echo "")"
        if [[ "$base_owner" != "root" || "$script_owner" != "root" ]]; then
            echo "TRUST DENY [${label}]: refusing to run non-root script as root (${resolved} owned by ${script_owner}, root dir owned by ${base_owner})" >&2
            return 1
        fi
        if [[ -n "$script_perm" ]] && (( (8#${script_perm} & 8#0022) != 0 )); then
            echo "TRUST DENY [${label}]: refusing group/world-writable script as root (${resolved}, mode ${script_perm})" >&2
            return 1
        fi
    fi

    printf '%s' "$resolved"
    return 0
}

# Sign a manifest file using an OpenSSH Ed25519 private key (creates <manifest>.sig).
# Usage: manifest_sign <manifest_path> <private_key_path>
manifest_sign() {
    local manifest_path="$1"
    local key_path="$2"
    [[ -f "$manifest_path" && ! -L "$manifest_path" ]] || { echo "TRUST ERROR: manifest not found: $manifest_path" >&2; return 1; }
    [[ -f "$key_path" && -r "$key_path" ]] || { echo "TRUST ERROR: private key not readable: $key_path" >&2; return 1; }
    command -v ssh-keygen >/dev/null 2>&1 || { echo "TRUST ERROR: ssh-keygen required" >&2; return 1; }
    /usr/bin/ssh-keygen -Y sign -f "$key_path" -n geodeploy-manifest "$manifest_path" >/dev/null 2>&1
}

# Verify a manifest's detached SSH Ed25519 signature (<manifest>.sig) against allowed_signers.
# Enforcement:
#   - GEODINEUM_REQUIRE_SIGNED_MANIFEST=true|1|yes -> mandatory
#   - GEODINEUM_REQUIRE_SIGNED_MANIFEST=false|0|no -> skipped
#   - auto (default) -> enforced iff allowed_signers exists and is non-empty
# Usage: manifest_verify_signature <manifest_path> [allowed_signers] [mode]
manifest_verify_signature() {
    local manifest_path="$1"
    local signers="${2:-$GEODINEUM_MANIFEST_ALLOWED_SIGNERS}"
    local mode="${3:-$GEODINEUM_REQUIRE_SIGNED_MANIFEST}"
    local enforce=0

    case "$mode" in
        true|1|yes) enforce=1 ;;
        false|0|no) enforce=0 ;;
        *) [[ -s "$signers" ]] && enforce=1 ;;
    esac

    (( enforce )) || return 0

    if [[ ! -f "$manifest_path" || -L "$manifest_path" ]]; then
        echo "TRUST DENY: manifest missing or symlink: ${manifest_path}" >&2
        return 1
    fi
    if [[ ! -f "$signers" || -L "$signers" || ! -r "$signers" ]]; then
        echo "TRUST DENY: manifest signature required but allowed-signers missing/unreadable: ${signers}" >&2
        return 1
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 && "$(/usr/bin/stat -c '%U' "$signers" 2>/dev/null)" != "root" ]]; then
        echo "TRUST DENY: allowed-signers file is not root-owned: ${signers}" >&2
        return 1
    fi

    local sig_path="${manifest_path}.sig"
    if [[ ! -f "$sig_path" || -L "$sig_path" || ! -r "$sig_path" ]]; then
        echo "TRUST DENY: missing detached manifest signature: ${sig_path}" >&2
        return 1
    fi
    command -v ssh-keygen >/dev/null 2>&1 || {
        echo "TRUST DENY: ssh-keygen not available to verify ${sig_path}" >&2
        return 1
    }

    # Try each principal declared in allowed_signers (standard OpenSSH allowed_signers format: "<principal> [options] <keytype> <key>").
    local principal matched=0
    while IFS= read -r principal; do
        [[ -n "$principal" ]] || continue
        if /usr/bin/ssh-keygen -Y verify -f "$signers" -I "$principal" -n geodeploy-manifest \
                -s "$sig_path" < "$manifest_path" >/dev/null 2>&1; then
            matched=1
            break
        fi
    done < <(awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$signers" | sort -u)

    if (( matched )); then
        return 0
    fi
    echo "TRUST DENY: manifest signature verification failed for ${manifest_path} against ${signers}" >&2
    return 1
}
