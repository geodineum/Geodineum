#!/bin/bash
#
# Geodineum Permission Fix
# =========================
# Brings every ecosystem directory back to the permission model.
# Safe to re-run (idempotent). Must run as root.
#
# Issues addressed:
#   1. Web-read files root:root → root:www-data 640 (Apache www-data must read .htaccess)
#   2. World-readable dirs/files → 750/640 with geodineum group
#   3. Non-PHP service repos group www-data → gnode (not PHP-autoloaded)
#   4. Stale backup files with wrong ownership
#   5. ${GEODINEUM_ROOT}/services/ root:root → root:geodineum
#
# Usage:
#   sudo ./scripts/fix-permissions.sh [--dry-run]
#

set -euo pipefail

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

DEPLOY_USER="${GEODEPLOY_DEPLOY_USER:-$( . /etc/geodineum/deploy.env 2>/dev/null; echo "${DEPLOY_USER:-}")}"
DEPLOY_USER="${DEPLOY_USER:-${SUDO_USER:-${USER}}}"
if [[ -z "$DEPLOY_USER" ]] || ! id "$DEPLOY_USER" &>/dev/null; then
    echo "FATAL: deploy user '$DEPLOY_USER' does not exist on this host. Set GEODEPLOY_DEPLOY_USER explicitly." >&2
    exit 1
fi

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

log_info()    { echo -e "${CYAN}[INFO]${NC} $1"; }
log_fix()     { echo -e "${GREEN} FIX${NC}  $1"; }
log_skip()    { echo -e "${DIM} ---${NC}  $1 (already correct)"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_dry()     { echo -e "${YELLOW}[DRY]${NC}  $1"; }
log_step()    { echo ""; echo -e "${CYAN}==>${NC} ${BOLD}$1${NC}"; }

fixes=0

# Run a fix command (or log it in dry-run mode)
fix() {
    local desc="$1"
    shift
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "$desc"
    else
        "$@" && log_fix "$desc" || log_warn "FAILED: $desc"
    fi
    fixes=$((fixes + 1))
}

# Kernel-enforced FD-relative filesystem helper (eliminates path-based TOCTOU symlink races)
_resolve_safe_fs() {
    local cand
    for cand in "${FIX_CLI_ROOT}/lib/safe-fs.py" "/usr/local/lib/geodineum/safe-fs.py"; do
        if [[ -f "$cand" && ! -L "$cand" ]]; then
            if [[ $EUID -eq 0 && "$(/usr/bin/stat -c %U "$cand" 2>/dev/null)" != root ]]; then
                echo -e "${RED}[ERR]${NC}  Refusing non-root safe-fs helper: ${cand}" >&2
                continue
            fi
            printf '%s' "$cand"
            return 0
        fi
    done
    echo -e "${RED}[ERR]${NC}  safe-fs.py helper missing — refusing insecure path-based fallback" >&2
    exit 1
}

safe_fs() {
    local helper
    helper="$(_resolve_safe_fs)"
    (cd / && /usr/bin/python3 -I "$helper" "$@")
}

# Conditional fix — strictly FD-relative via safe-fs.py (never follows symlinks)
fix_ownership() {
    local path="$1"
    local expected_owner="$2"
    local expected_mode="$3"
    local desc="${4:-$path}"
    local recursive="${5:-false}"

    [[ ! -e "$path" || -L "$path" ]] && return 0

    local current_owner current_mode
    current_owner=$(stat -c '%U:%G' "$path" 2>/dev/null)
    current_mode=$(stat -c '%a' "$path" 2>/dev/null)

    local needs_fix=false
    [[ "$current_owner" != "$expected_owner" ]] && needs_fix=true
    [[ "$current_mode" != "$expected_mode" ]] && needs_fix=true

    if [[ "$needs_fix" != "true" && "$recursive" != "true" ]]; then
        return 0
    fi

    local owner_part="${expected_owner}"
    if [[ "$recursive" == "true" ]]; then
        fix "${desc}: ${current_owner} ${current_mode} → ${expected_owner} ${expected_mode}" \
            safe_fs own-tree "$path" "$owner_part"
        fix "${desc}: dirs → ${expected_mode}" \
            safe_fs mode-tree "$path" "$expected_mode" --type d
        local fmode
        case "$expected_mode" in
            750|2750) fmode=640 ;;
            700) fmode=600 ;;
            *) fmode=640 ;;
        esac
        fix "${desc}: files → ${fmode}" \
            safe_fs mode-tree "$path" "$fmode" --type f
    else
        if [[ "$current_owner" != "$expected_owner" ]]; then
            fix "${desc}: ${current_owner} → ${expected_owner}" \
                safe_fs own "$path" "$owner_part"
        fi
        if [[ "$current_mode" != "$expected_mode" ]]; then
            fix "${desc}: ${current_mode} → ${expected_mode}" \
                safe_fs mode "$path" "$expected_mode"
        fi
    fi
}

# =============================================================================
# Checks
# =============================================================================

# Source common.sh for path variables if available
FIX_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIX_CLI_ROOT="$(dirname "$FIX_SCRIPT_DIR")"
[[ -f "${FIX_CLI_ROOT}/lib/common.sh" ]] && source "${FIX_CLI_ROOT}/lib/common.sh" 2>/dev/null || true

# Path variables (use common.sh values or defaults)
GEODINEUM_ROOT="${GEODINEUM_ROOT:-/opt/geodineum}"
GEODINEUM_CONFIG_ROOT="${GEODINEUM_CONFIG_ROOT:-/etc/geodineum}"
GEODINEUM_CREDENTIALS_DIR="${GEODINEUM_CREDENTIALS_DIR:-${GEODINEUM_CONFIG_ROOT}/credentials}"

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERR]${NC}  Must run as root: sudo $0"
    exit 1
fi

# Verify groups exist
if ! getent group geodineum >/dev/null 2>&1; then
    echo -e "${RED}[ERR]${NC}  geodineum group does not exist"
    exit 1
fi
if ! getent group gnode >/dev/null 2>&1; then
    echo -e "${RED}[ERR]${NC}  gnode group does not exist"
    exit 1
fi

echo ""
echo -e "${BOLD}Geodineum Permission Fix${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
[[ "$DRY_RUN" == "true" ]] && echo -e "${YELLOW}DRY RUN — no changes will be made${NC}"

# =============================================================================
# 1. Web-read files: root:www-data 640 (an .htaccess Apache cannot read 403s its subtree)
# =============================================================================

log_step "1. Web-read files (root:www-data 640 — Apache must read .htaccess)"

for _web_root in "${GEODINEUM_ROOT}" "${GEODINEUM_CONFIG_ROOT}"; do
    [[ -d "$_web_root" && ! -L "$_web_root" ]] || continue
    fix "${_web_root}: .htaccess / nginx-deny.conf → root:www-data 640" \
        safe_fs own-tree "$_web_root" "root:www-data" --type f --include-name '.htaccess' --include-name 'nginx-deny.conf'
    fix "${_web_root}: .htaccess / nginx-deny.conf mode → 640" \
        safe_fs mode-tree "$_web_root" "640" --type f --include-name '.htaccess' --include-name 'nginx-deny.conf'
done

# =============================================================================
# 2. ${GEODINEUM_CONFIG_ROOT}/ — remove world access
# =============================================================================

log_step "2. ${GEODINEUM_CONFIG_ROOT}/ (no world access)"

fix_ownership "${GEODINEUM_CONFIG_ROOT}"               "root:geodineum"  "750" "${GEODINEUM_CONFIG_ROOT}/"
fix_ownership "${GEODINEUM_CONFIG_ROOT}/components"     "gnode:geodineum" "750" "${GEODINEUM_CONFIG_ROOT}/components/"
fix_ownership "${GEODINEUM_CONFIG_ROOT}/bootstrap.env"  "gnode:geodineum" "640" "bootstrap.env"

# components subdirs
for d in ${GEODINEUM_CONFIG_ROOT}/components/*/; do
    [[ -d "$d" ]] || continue
    fix_ownership "$d" "gnode:geodineum" "750" "$(basename "$d")/"
    find "$d" -maxdepth 1 -type f 2>/dev/null | while IFS= read -r f; do
        fix_ownership "$f" "gnode:geodineum" "640" "$(basename "$d")/$(basename "$f")"
    done
done

# Credentials dir: gnode:geodineum so ecosystem members can traverse
# Files inside keep their own ownership (gnode:gnode for daemon, gnode:www-data for clients)
fix_ownership "${GEODINEUM_CONFIG_ROOT}/credentials" "gnode:geodineum" "750" "credentials/"

# Sites dir
fix_ownership "${GEODINEUM_CONFIG_ROOT}/sites" "gnode:geodineum" "750" "sites/"

# Clean up stale backups
for bak in ${GEODINEUM_CONFIG_ROOT}/*.bak-*; do
    [[ -f "$bak" ]] || continue
    fix_ownership "$bak" "root:geodineum" "640" "$(basename "$bak")"
done

# =============================================================================
# 3. ${GEODINEUM_ROOT}/services/ — root:root → root:geodineum
# =============================================================================

log_step "3. ${GEODINEUM_ROOT}/services/"

fix_ownership "${GEODINEUM_ROOT}/services" "root:geodineum" "750" "services/"

# Fix any service subdirs
for svc in ${GEODINEUM_ROOT}/services/*/; do
    [[ -d "$svc" ]] || continue
    fix_ownership "$svc" "root:geodineum" "750" "services/$(basename "$svc")/"
done

# =============================================================================
# 5. Daemon binary must be executable by gnode
# =============================================================================

log_step "5. Daemon binary"

DAEMON_BIN="${GEODINEUM_ROOT}/gNode/daemon/target/release/gnode-daemon"
if [[ -f "$DAEMON_BIN" ]]; then
    fix_ownership "$DAEMON_BIN" "gnode:gnode" "750" "gnode-daemon binary"
fi

# =============================================================================
# 6. auto-deploy.sh
# =============================================================================

log_step "6. auto-deploy.sh"

if [[ -f "${GEODINEUM_ROOT}/auto-deploy.sh" ]]; then
    fix_ownership "${GEODINEUM_ROOT}/auto-deploy.sh" ":geodineum" "750" "auto-deploy.sh"
fi

# =============================================================================
# 7. Verify www-data is NOT in gnode group
# =============================================================================

log_step "7. Group membership audit"

if id -nG www-data 2>/dev/null | grep -cw gnode >/dev/null; then
    fix "Remove www-data from gnode group" \
        gpasswd -d www-data gnode
else
    log_skip "www-data not in gnode group"
fi

# www-data stays out of the broad geodineum group: a web RCE must not gain ecosystem-wide read.
for g in geodineum-code geodineum-web; do
    getent group "$g" >/dev/null 2>&1 || groupadd --system "$g"
    if ! id -nG www-data 2>/dev/null | grep -cw "$g" >/dev/null; then
        fix "Add www-data to $g group" usermod -aG "$g" www-data
    else
        log_skip "www-data in $g group"
    fi
done
if id -nG www-data 2>/dev/null | grep -cw geodineum >/dev/null; then
    fix "Remove www-data from geodineum group (blast-radius isolation)" \
        gpasswd -d www-data geodineum
else
    log_skip "www-data not in geodineum group"
fi

# =============================================================================
# 8. Infrastructure repos: group gnode (not PHP-autoloaded, so not www-data)
# =============================================================================

log_step "8. Infrastructure component groups"

for repo in gNode Geodineum-BAK; do
    dir="${GEODINEUM_ROOT}/${repo}"
    [[ ! -d "$dir" || -L "$dir" ]] && continue
    current=$(stat -c '%G' "$dir" 2>/dev/null)
    if [[ "$current" != "gnode" ]]; then
        fix "${repo}: ${current} → gnode" \
            safe_fs own-tree "$dir" ":gnode" --lchown-symlinks
        fix "${repo}: dirs → 750" safe_fs mode-tree "$dir" 750 --type d --prune-name .git
        fix "${repo}: files → 640" safe_fs mode-tree "$dir" 640 --type f --prune-name .git --exclude-name '*.sh'
        fix "${repo}: scripts → 750" safe_fs mode-tree "$dir" 750 --type f --include-name '*.sh' --prune-name .git
    else
        log_skip "${repo} group already gnode"
    fi
done

# Geodineum-COMMS runs as its own user: group geodineum-comms; .gnode/ and logs/ owned by it.
comms_dir="${GEODINEUM_ROOT}/Geodineum-COMMS"
if [[ -d "$comms_dir" && ! -L "$comms_dir" ]]; then
    current=$(stat -c '%G' "$comms_dir" 2>/dev/null)
    if [[ "$current" != "geodineum-comms" ]]; then
        fix "Geodineum-COMMS: ${current} → geodineum-comms" \
            safe_fs own-tree "$comms_dir" ":geodineum-comms" --lchown-symlinks
        fix "Geodineum-COMMS: dirs → 750" safe_fs mode-tree "$comms_dir" 750 --type d --prune-name .git
        fix "Geodineum-COMMS: files → 640" safe_fs mode-tree "$comms_dir" 640 --type f --prune-name .git --exclude-name '*.sh'
        fix "Geodineum-COMMS: scripts → 750" safe_fs mode-tree "$comms_dir" 750 --type f --include-name '*.sh' --prune-name .git
        fix "Geodineum-COMMS: binary → 750" safe_fs mode "$comms_dir/target/release/geodineum-comms" 750 --anchor "$comms_dir"
    else
        log_skip "Geodineum-COMMS group already geodineum-comms"
    fi
    for subdir in "$comms_dir/.gnode" "$comms_dir/logs"; do
        if [[ -d "$subdir" && ! -L "$subdir" ]]; then
            fix_ownership "$subdir" "geodineum-comms:geodineum-comms" "750" "COMMS/$(basename "$subdir")/" "true"
        fi
    done
fi

# Geodineum-BAK: backups/ and logs/ must be gnode-OWNED (service writes as gnode)
for subdir in "${GEODINEUM_ROOT}/Geodineum-BAK/backups" "${GEODINEUM_ROOT}/Geodineum-BAK/logs"; do
    if [[ -d "$subdir" && ! -L "$subdir" ]]; then
        fix_ownership "$subdir" "gnode:gnode" "750" "BAK/$(basename "$subdir")/" "true"
    fi
done

# Release binaries of optional nested Rust components keep their +x after the 640 sweep.
for rel_dir in "${GEODINEUM_ROOT}"/*/*/target/release; do
    [[ -d "$rel_dir" && ! -L "$rel_dir" ]] || continue
    comp_anchor="${rel_dir%/*/target/release}"
    for bin in "$rel_dir"/*; do
        [[ -f "$bin" && ! -L "$bin" ]] || continue
        [[ "$(head -c4 "$bin" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]] || continue
        fix "$(basename "$comp_anchor")/$(basename "$bin"): mode → 0750" \
            safe_fs mode "$bin" 0750 --anchor "$comp_anchor"
    done
done

# =============================================================================
# 9. Shared source: group geodineum-code, the one source-read group (www-data is a member)
# =============================================================================

log_step "9. Shared-source component groups (geodineum-code)"

getent group geodineum-code >/dev/null 2>&1 || groupadd --system geodineum-code
_code_consumers="www-data ${GEODINEUM_CODE_CONSUMERS:-}"
if [[ -r /etc/geodineum/code-consumers.conf ]]; then
    _code_consumers+=" $(awk '!/^[[:space:]]*(#|$)/ {sub(/:.*/, "", $1); print $1}' /etc/geodineum/code-consumers.conf)"
fi
for u in $_code_consumers; do
    id "$u" >/dev/null 2>&1 || continue
    id -nG "$u" 2>/dev/null | grep -cw geodineum-code >/dev/null && continue
    fix "Add $u to geodineum-code group" usermod -aG geodineum-code "$u"
done

# Plus any component whose geodeploy.yaml declares group geodineum-code.
web_repos=(gCore gTemplate gCube gNode-Client)
for _wd in "${GEODINEUM_ROOT}"/*/; do
    _wn="$(basename "$_wd")"
    [[ " ${web_repos[*]} " == *" ${_wn} "* ]] && continue
    grep -qE 'group:[[:space:]]*geodineum-code' "${_wd}geodeploy.yaml" 2>/dev/null \
        && web_repos+=("$_wn")
done
for repo in "${web_repos[@]}"; do
    dir="${GEODINEUM_ROOT}/${repo}"
    [[ ! -d "$dir" || -L "$dir" ]] && continue
    current=$(stat -c '%G' "$dir" 2>/dev/null)
    if [[ "$current" != "geodineum-code" ]]; then
        fix "${repo}: ${current} → geodineum-code" \
            safe_fs own-tree "$dir" ":geodineum-code" --lchown-symlinks
        fix "${repo}: dirs → 2750" safe_fs mode-tree "$dir" 2750 --type d --prune-name .git
        fix "${repo}: files → 640" safe_fs mode-tree "$dir" 640 --type f --prune-name .git
    else
        log_skip "${repo} group already geodineum-code"
    fi
done

# =============================================================================
# 10. .git dirs in prod repos belong to the deploy user (git pull requires write); root's checkouts stay root's
# =============================================================================

log_step "10. .git directory ownership"

for gitdir in ${GEODINEUM_ROOT}/*/.git; do
    [[ -d "$gitdir" && ! -L "$gitdir" ]] || continue
    repo=$(basename "$(dirname "$gitdir")")
    current_owner=$(stat -c '%U' "$gitdir" 2>/dev/null)
    if [[ "$current_owner" != "$DEPLOY_USER" && "$current_owner" != root ]]; then
        fix "${repo}/.git: ${current_owner} → ${DEPLOY_USER}" \
            safe_fs own-tree "$gitdir" "${DEPLOY_USER}:" --anchor "${GEODINEUM_ROOT}/${repo}" --lchown-symlinks
    fi
done

# =============================================================================
# Summary
# =============================================================================

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "${BOLD}Summary: ${fixes} fixes applied${NC}"
echo ""

if [[ "$DRY_RUN" == "true" ]]; then
    echo -e "${YELLOW}No changes were made (dry-run mode).${NC}"
    echo "Run without --dry-run to apply."
else
    echo -e "${BOLD}Verification:${NC}"
    echo "  # Check web-deny files are readable by Apache"
    echo "  sudo -u www-data cat ${GEODINEUM_ROOT}/.htaccess"
    echo ""
    echo "  # Check no world-readable files remain"
    echo "  find ${GEODINEUM_ROOT} /etc/geodineum -maxdepth 1 -perm -o+r 2>/dev/null"
    echo ""
    echo "  # Check group memberships"
    echo "  groups www-data"
    echo ""
    echo -e "  ${DIM}Restart Apache to pick up .htaccess changes: sudo systemctl reload apache2${NC}"
fi
echo ""
