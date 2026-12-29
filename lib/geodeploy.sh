#!/bin/bash
# =============================================================================
# geodeploy — shared deploy library for the Geodineum ecosystem
# =============================================================================
# Git operations, permissions, build actions, service management and
# dirty-tree recovery. Sourced by scripts/geodeploy-orchestrator,
# scripts/fix-permissions.sh and install.sh.
#
# Optional overlay lib/geodeploy-extras.sh (not in this repo) may define
#   geodeploy_fix_extras <name> <repo_dir>   — per-component fix-ups
#   geodeploy_fix_log_extras <log_root>      — extra log-dir ownership
# =============================================================================

set -euo pipefail

# Per-site PHP pools: a site with a record in /etc/geodineum/web keeps its own user on its writable dirs.
_GD_SITE_POOL_LIB="$(dirname "${BASH_SOURCE[0]}")/site-pool.sh"
# shellcheck source=site-pool.sh
[[ -f "$_GD_SITE_POOL_LIB" ]] && source "$_GD_SITE_POOL_LIB"

_GEODEPLOY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=manifest-trust.sh
[[ -f "${_GEODEPLOY_LIB_DIR}/manifest-trust.sh" ]] && source "${_GEODEPLOY_LIB_DIR}/manifest-trust.sh"
for _gd_extras in \
    "${_GEODEPLOY_LIB_DIR}/geodeploy-extras.sh" \
    "/etc/geodineum/hooks.d/geodeploy-extras.sh" \
    "${GEODINEUM_PRO_DIR:-${GEODINEUM_ROOT:-/opt/geodineum}/Geodineum-pro}/lib/geodeploy-extras.sh"; do
    if [[ -f "$_gd_extras" && ! -L "$_gd_extras" ]]; then
        # When running as root, only source root-owned overlay hooks.
        if [[ "$EUID" -ne 0 ]] || [[ "$(stat -c %u "$_gd_extras" 2>/dev/null || echo 1)" == "0" ]]; then
            # shellcheck source=/dev/null
            source "$_gd_extras"
            break
        fi
    fi
done
unset _gd_extras

# =============================================================================
# Configuration
# =============================================================================
GEODINEUM_ROOT="${GEODINEUM_ROOT:-/opt/geodineum}"
GEODINEUM_LOG_ROOT="${GEODINEUM_LOG_ROOT:-/var/log/geodineum}"
# Root's: the sweep opens it; commands run as a checkout's owner only inherit the open file.
GEODEPLOY_LOG="${GEODEPLOY_LOG:-${GEODINEUM_LOG_ROOT}/deploy/auto-deploy.log}"
GEODEPLOY_LOG_MAX="${GEODEPLOY_LOG_MAX:-2000}"
# Deploy user from the environment, else /etc/geodineum/deploy.env (the only source under cron).
if [[ -z "${GEODEPLOY_DEPLOY_USER:-}" ]] && [[ -n "${DEPLOY_USER:-}" ]]; then
    GEODEPLOY_DEPLOY_USER="$DEPLOY_USER"
fi
if [[ -z "${GEODEPLOY_DEPLOY_USER:-}" ]] && [[ -r /etc/geodineum/deploy.env ]]; then
    # shellcheck source=/dev/null
    . /etc/geodineum/deploy.env
    GEODEPLOY_DEPLOY_USER="${DEPLOY_USER:-}"
fi
GEODEPLOY_DEPLOY_USER="${GEODEPLOY_DEPLOY_USER:-${SUDO_USER:-${USER:-}}}"
if [[ -z "$GEODEPLOY_DEPLOY_USER" ]]; then
    # Log always; stderr (cron mail) at most once per hour.
    _gd_fatal_msg="FATAL: deploy user unresolved (GEODEPLOY_DEPLOY_USER + DEPLOY_USER + /etc/geodineum/deploy.env + SUDO_USER + USER all empty). Set GEODEPLOY_DEPLOY_USER explicitly or run install.sh first."
    if declare -F geodeploy_log >/dev/null 2>&1; then
        geodeploy_log "$_gd_fatal_msg"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $_gd_fatal_msg" >> "$GEODEPLOY_LOG" 2>/dev/null || true
    fi
    _gd_fatal_stamp="$(dirname "$GEODEPLOY_LOG")/.fatal-stderr-stamp"
    _gd_now=$(date +%s)
    _gd_last=$(cat "$_gd_fatal_stamp" 2>/dev/null || echo 0)
    if (( _gd_now - _gd_last > 3600 )); then
        echo "$_gd_fatal_msg" >&2
        echo "$_gd_now" > "$_gd_fatal_stamp" 2>/dev/null || true
    fi
    return 1 2>/dev/null || exit 1
fi

# Loaded from geodeploy.yaml per-repo (defaults)
_GD_OWNER="${GEODEPLOY_DEPLOY_USER}"
_GD_GROUP="gnode"
_GD_SERVICE=""
_GD_DIRTY="discard"
_GD_BUILD_TYPE=""
_GD_BUILD_DIR=""
_GD_BUILD_CMD=""
_GD_TRIGGERS=()

# =============================================================================
# Logging
# =============================================================================
# A message identical to the previous line collapses into it with a repeat counter.
geodeploy_log() {
    local raw="$1"
    local last
    last=$(tail -n 1 "$GEODEPLOY_LOG" 2>/dev/null || true)

    local last_body="${last#\[*\] }"
    last_body="${last_body% (repeated *}"

    if [[ -n "$last" && "$last_body" == "$raw" ]]; then
        local n=1
        if [[ "$last" =~ \(repeated\ ([0-9]+)x ]]; then
            n="${BASH_REMATCH[1]}"
        fi
        n=$((n + 1))
        # Safe: the orchestrator's flock makes this the only writer.
        local first_stamp="${last%%]*}]"
        sed -i '$d' "$GEODEPLOY_LOG" 2>/dev/null || true
        echo "${first_stamp} ${raw} (repeated ${n}x, last $(date '+%Y-%m-%d %H:%M:%S'))" >> "$GEODEPLOY_LOG"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $raw" >> "$GEODEPLOY_LOG"
    fi

    local lc
    lc=$(wc -l < "$GEODEPLOY_LOG" 2>/dev/null || echo 0)
    if [ "$lc" -gt "$GEODEPLOY_LOG_MAX" ]; then
        tail -n "$GEODEPLOY_LOG_MAX" "$GEODEPLOY_LOG" > "${GEODEPLOY_LOG}.tmp"
        mv "${GEODEPLOY_LOG}.tmp" "$GEODEPLOY_LOG"
    fi
}

# =============================================================================
# Checkout owners
# =============================================================================
# A checkout whose .git root owns is root's: root pulls and builds it, nobody else writes it.
# Every other checkout belongs to the deploy user. Only root can make a checkout root's.
_gd_owner_of() { /usr/bin/stat -c %U "$1" 2>/dev/null; }

geodeploy_checkout_owner() {
    local owner
    owner="$(_gd_owner_of "${1%/}/.git")"
    case "$owner" in
        root|geodeploy) echo "$owner" ;;
        *)              echo "$GEODEPLOY_DEPLOY_USER" ;;
    esac
}

# Run as <user> with that user's HOME and toolchain; never run git as root in a checkout another account owns.
geodeploy_run_as() {
    local user="$1"; shift
    if [[ "$(/usr/bin/id -un)" == "$user" ]]; then
        "$@"
    else
        local _home
        _home=$(/usr/bin/getent passwd "$user" | /usr/bin/cut -d: -f6)
        /usr/bin/sudo -u "$user" \
            env HOME="$_home" PATH="${_home}/.cargo/bin:/usr/local/bin:/usr/bin:/bin" \
            "$@"
    fi
}

# As the owner of the checkout being deployed (_GD_RUN_AS, set per checkout).
geodeploy_as_owner() {
    geodeploy_run_as "${_GD_RUN_AS:-$GEODEPLOY_DEPLOY_USER}" "$@"
}

# Isolated python3 invocation: -I strips cwd, PYTHONPATH, and user site-packages,
# and running from `/` ensures a deploy-user-owned checkout can never shadow stdlib
# modules (e.g. json.py / yaml.py) when invoked by root.
_gd_python3() {
    (cd / && /usr/bin/python3 -I "$@")
}

_gd_abspath() {
    local p="$1"
    if [[ "$p" == /* ]]; then
        printf '%s' "$p"
    else
        printf '%s/%s' "$(pwd)" "$p"
    fi
}

# =============================================================================
# YAML parsing — extract geodeploy.yaml into shell variables
# =============================================================================
geodeploy_parse_descriptor() {
    local descriptor
    descriptor="$(_gd_abspath "$1")"

    if [[ ! -f "$descriptor" ]]; then
        return 1
    fi

    local parsed
    parsed=$(_gd_python3 -c "
import yaml, sys, json
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f) or {}
r = d.get('runtime', {})
b = d.get('build', {})
dt = d.get('dirty-tree', {})
triggers = d.get('triggers', [])
print(json.dumps({
    'group': r.get('group', 'gnode'),
    'service': r.get('service', ''),
    'dirty': dt.get('strategy', 'discard'),
    'build_type': b.get('type', ''),
    'build_dir': b.get('working_dir', '.'),
    'build_cmd': b.get('command', ''),
    'triggers': [{'match': t.get('match',''), 'actions': t.get('actions',[])} for t in triggers]
}))
" "$descriptor" 2>/dev/null) || return 1

    _GD_GROUP=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['group'])")
    _GD_SERVICE=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['service'])")
    _GD_DIRTY=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['dirty'])")
    _GD_BUILD_TYPE=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['build_type'])")
    _GD_BUILD_DIR=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['build_dir'])")
    _GD_BUILD_CMD=$(echo "$parsed" | _gd_python3 -c "import sys,json; print(json.load(sys.stdin)['build_cmd'])")

    return 0
}

# Set defaults for a component type (when no geodeploy.yaml exists)
geodeploy_set_defaults() {
    local comp_type="${1:-php}"  # php | rust-daemon | rust-lib | lua | bash

    _GD_OWNER="${GEODEPLOY_DEPLOY_USER}"
    _GD_DIRTY="discard"
    _GD_BUILD_TYPE=""
    _GD_BUILD_DIR="."
    _GD_BUILD_CMD=""
    _GD_SERVICE=""

    case "$comp_type" in
        php)
            _GD_GROUP="www-data"
            ;;
        rust-daemon|lua|bash)
            _GD_GROUP="gnode"
            ;;
        rust-lib)
            _GD_GROUP="gnode"
            ;;
        *)
            _GD_GROUP="gnode"
            ;;
    esac
}

# =============================================================================
# Git operations (supports SSH deploy keys AND per-org read-only HTTPS PATs)
# =============================================================================
# Resolve a per-org read-only PAT file for an https://github.com/<org>/... URL:
#   1) /etc/geodineum/credentials/github_<org>.pat (e.g. github_geodineum.pat, github_nierto.pat)
#   2) /etc/geodineum/credentials/github.pat       (shared fallback)
# Returns 1 for non-HTTPS URLs (SSH deploy keys are untouched) or when no PAT file exists.
_geodeploy_pat_file_for_url() {
    local url="${1:-}"
    local cred_dir="${GEODINEUM_CREDENTIAL_DIR:-/etc/geodineum/credentials}"
    local org cand
    [[ "$url" =~ ^https://([^/@]+@)?github\.com/([A-Za-z0-9_.-]+)/ ]] || return 1
    org="${BASH_REMATCH[2],,}"
    for cand in "${cred_dir}/github_${org}.pat" "${cred_dir}/github.pat"; do
        if [[ -r "$cand" && -s "$cand" ]]; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

_geodeploy_pat_file_for_remote() {
    local remote="${1:-origin}"
    local dir="${2:-}"
    local url=""
    if [[ -n "$dir" ]]; then
        url="$(geodeploy_as_owner git -C "$dir" remote get-url "$remote" 2>/dev/null || true)"
    else
        url="$(geodeploy_as_owner git remote get-url "$remote" 2>/dev/null || true)"
    fi
    _geodeploy_pat_file_for_url "$url"
}

# Run a network git command (`fetch`, `clone`, etc.) as <owner>, always non-interactive
# (GIT_TERMINAL_PROMPT=0) and injecting an ephemeral 0700 GIT_ASKPASS helper when the
# target URL is https://github.com/<org>/... and a matching PAT file exists.
# Never writes tokens to .git/config, argv, or logs; write-before-chown safe under fs.protected_regular=2.
_geodeploy_git_net_with_auth() {
    local owner="$1"
    local url="$2"
    shift 2
    local pat_file=""
    pat_file="$(_geodeploy_pat_file_for_url "$url" 2>/dev/null || true)"
    if [[ -z "$pat_file" ]]; then
        geodeploy_run_as "$owner" env GIT_TERMINAL_PROMPT=0 git "$@"
        return $?
    fi
    local tok askpass rc=0
    tok="$(tr -d '\r\n' < "$pat_file" 2>/dev/null || true)"
    if [[ -z "$tok" ]]; then
        geodeploy_run_as "$owner" env GIT_TERMINAL_PROMPT=0 git "$@"
        return $?
    fi
    askpass="$(/usr/bin/mktemp /tmp/.geodeploy-fetch-askpass.XXXXXX)"
    /bin/chmod 0700 "$askpass"
    {
        printf '#!/bin/sh\n'
        printf 'case "$1" in\n'
        printf '  *Username*|*username*) printf "x-access-token\\n" ;;\n'
        printf '  *) printf "%%s\\n" %q ;;\n' "$tok"
        printf 'esac\n'
    } > "$askpass"
    if [[ "$(/usr/bin/id -u)" -eq 0 && "$owner" != "root" ]]; then
        /bin/chown "$owner" "$askpass" 2>/dev/null || true
    fi
    geodeploy_run_as "$owner" env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$askpass" git "$@" || rc=$?
    /bin/rm -f "$askpass"
    return "$rc"
}

_geodeploy_git_fetch_with_auth() {
    local remote="$1"; shift
    local owner="${_GD_RUN_AS:-$GEODEPLOY_DEPLOY_USER}"
    local url=""
    url="$(geodeploy_run_as "$owner" git remote get-url "$remote" 2>/dev/null || true)"
    _geodeploy_git_net_with_auth "$owner" "$url" fetch "$remote" "$@"
}

geodeploy_fetch() {
    local branch="$1"
    local remote="${2:-origin}"

    # The permission sweeps own file modes; git tracking them would show a dirty tree.
    geodeploy_as_owner git config core.fileMode false 2>> "$GEODEPLOY_LOG"
    local err rc=0
    err="$(_geodeploy_git_fetch_with_auth "$remote" "$branch" 2>&1 >/dev/null)" || rc=$?
    [[ -n "$err" ]] && _geodeploy_redact <<< "$err" >> "$GEODEPLOY_LOG"
    return "$rc"
}

# Credentials in a URL (scheme://user:secret@host) or GitHub PAT shapes never reach the log.
_geodeploy_redact() {
    /usr/bin/sed -E \
        -e 's#(://)[^/@[:space:]]+@#\1#g' \
        -e 's/gh[pousr]_[A-Za-z0-9_]{10,}/***REDACTED_GH_TOKEN***/g' \
        -e 's/github_pat_[A-Za-z0-9_]{10,}/***REDACTED_GH_PAT***/g'
}

# Every checkout under GEODINEUM_ROOT: never pushes, never tracks modes. Runs as the checkout's owner.
geodeploy_assert_git_guards() {
    local dir name owner now changed
    for dir in "${GEODINEUM_ROOT}"/*/; do
        [[ -d "${dir}.git" ]] || continue
        name="$(basename "$dir")"
        owner="$(_gd_owner_of "${dir}.git")"
        changed=""
        for kv in "remote.origin.pushurl=READ_ONLY_DEPLOY_NO_PUSH" "core.fileMode=false"; do
            now="$(_geodeploy_git_as "$owner" -C "$dir" config --get "${kv%%=*}" 2>/dev/null)" || now=""
            [[ "$now" == "${kv#*=}" ]] && continue
            if _geodeploy_git_as "$owner" -C "$dir" config "${kv%%=*}" "${kv#*=}" 2>> "$GEODEPLOY_LOG"; then
                changed+=" ${kv%%=*}=${kv#*=}"
            else
                geodeploy_log "${name}: WARN could not set ${kv%%=*} (as ${owner})"
            fi
        done
        if [[ -n "$changed" ]]; then geodeploy_log "${name}: guards set:${changed}"; fi
    done
    return 0
}

# An unmanaged checkout is never pulled: fetch its refs only and log it when behind origin.
geodeploy_report_unmanaged_behind() {
    local dir="${1%/}" name owner branch behind url
    name="$(basename "$dir")"
    owner="$(/usr/bin/stat -c %U "${dir}/.git" 2>/dev/null)" || return 0
    url="$(_geodeploy_git_as "$owner" -C "$dir" remote get-url origin 2>/dev/null || true)"
    local err
    err="$(_geodeploy_git_net_with_auth "$owner" "$url" \
        -c core.sshCommand="ssh -o BatchMode=yes -o ConnectTimeout=15" \
        -C "$dir" fetch -q origin 2>&1 >/dev/null)" || {
        geodeploy_log "COVERAGE: ${name} (unmanaged) could not be fetched: $(_geodeploy_redact <<< "$err" | tr '\n' ' ')"
        return 0
    }
    branch="$(_geodeploy_git_as "$owner" -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null)" || return 0
    behind="$(_geodeploy_git_as "$owner" -C "$dir" rev-list --count "HEAD..origin/${branch}" 2>/dev/null)" || return 0
    if [[ "${behind:-0}" -gt 0 ]]; then
        local how="sudo -u ${owner} git -C ${dir} pull --ff-only"
        [[ "$name" == "Geodineum-BAK" ]] && how="sudo bash <another checkout>/scripts/deploy.sh"
        geodeploy_log "COVERAGE WARNING: ${name} is unmanaged and ${behind} commit(s) behind origin/${branch} — deploy it by hand: ${how}"
    fi
    return 0
}

_geodeploy_git_as() {
    local owner="$1"; shift
    geodeploy_run_as "$owner" git "$@"
}

# Optional deploy pinning and commit signature enforcement.
GEODEPLOY_PINS_FILE="${GEODEPLOY_PINS_FILE:-/etc/geodineum/deploy-pins.conf}"
GEODEPLOY_ALLOWED_SIGNERS="${GEODEPLOY_ALLOWED_SIGNERS:-/etc/geodineum/deploy-allowed-signers}"
GEODEPLOY_REQUIRE_SIGNED="${GEODEPLOY_REQUIRE_SIGNED:-auto}"

# Resolve the target ref for a repo: a pin in deploy-pins.conf (`name|ref_or_sha`) wins over floating origin/<branch>.
geodeploy_target_ref() {
    local name="$1"
    local branch="$2"
    if [[ -n "$name" && -f "$GEODEPLOY_PINS_FILE" && ! -L "$GEODEPLOY_PINS_FILE" && -r "$GEODEPLOY_PINS_FILE" ]]; then
        if [[ "${EUID:-$(id -u)}" -eq 0 && "$(_gd_owner_of "$GEODEPLOY_PINS_FILE")" != root ]]; then
            geodeploy_log "${name}: WARN ignoring ${GEODEPLOY_PINS_FILE} (not owned by root)"
        else
            local pin_name pin_ref
            while IFS='|' read -r pin_name pin_ref || [[ -n "$pin_name" ]]; do
                pin_name="${pin_name%%#*}"
                pin_name="${pin_name//[[:space:]]/}"
                pin_ref="${pin_ref%%#*}"
                pin_ref="${pin_ref//[[:space:]]/}"
                if [[ "$pin_name" == "$name" && -n "$pin_ref" ]]; then
                    echo "$pin_ref"
                    return 0
                fi
            done < "$GEODEPLOY_PINS_FILE"
        fi
    fi
    echo "origin/${branch}"
}

# Verify a commit signature before resetting a checkout to it.
# Enforced when GEODEPLOY_REQUIRE_SIGNED=true or when GEODEPLOY_ALLOWED_SIGNERS exists and is non-empty.
geodeploy_verify_commit() {
    local target_ref="$1"
    local name="${2:-repo}"
    local enforce=0

    case "$GEODEPLOY_REQUIRE_SIGNED" in
        true|1|yes) enforce=1 ;;
        false|0|no) enforce=0 ;;
        *) [[ -s "$GEODEPLOY_ALLOWED_SIGNERS" ]] && enforce=1 ;;
    esac

    (( enforce )) || return 0

    if [[ ! -f "$GEODEPLOY_ALLOWED_SIGNERS" || -L "$GEODEPLOY_ALLOWED_SIGNERS" || ! -r "$GEODEPLOY_ALLOWED_SIGNERS" ]]; then
        geodeploy_log "${name}: ERROR signature verification required but ${GEODEPLOY_ALLOWED_SIGNERS} is missing or unreadable — deploy REFUSED"
        return 1
    fi
    if [[ "${EUID:-$(id -u)}" -eq 0 && "$(_gd_owner_of "$GEODEPLOY_ALLOWED_SIGNERS")" != root ]]; then
        geodeploy_log "${name}: ERROR ${GEODEPLOY_ALLOWED_SIGNERS} is not owned by root — deploy REFUSED"
        return 1
    fi

    local out=""
    if [[ "${GEODEPLOY_GPG_VERIFY:-false}" == "true" ]]; then
        out="$(geodeploy_as_owner git verify-commit "$target_ref" 2>&1)" || {
            geodeploy_log "${name}: ERROR GPG signature verification failed for ${target_ref} — deploy REFUSED"
            [[ -n "$out" ]] && _geodeploy_redact <<< "$out" >> "$GEODEPLOY_LOG"
            return 1
        }
    else
        out="$(geodeploy_as_owner git -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=${GEODEPLOY_ALLOWED_SIGNERS}" \
            verify-commit "$target_ref" 2>&1)" || {
            geodeploy_log "${name}: ERROR SSH commit signature verification failed for ${target_ref} — deploy REFUSED"
            [[ -n "$out" ]] && _geodeploy_redact <<< "$out" >> "$GEODEPLOY_LOG"
            return 1
        }
    fi
    return 0
}

geodeploy_has_changes() {
    local branch="$1"
    local target="${2:-origin/${branch}}"
    local local_rev remote_rev

    local_rev=$(geodeploy_as_owner git rev-parse HEAD 2>/dev/null)
    remote_rev=$(geodeploy_as_owner git rev-parse "${target}^{commit}" 2>/dev/null || geodeploy_as_owner git rev-parse "$target" 2>/dev/null)
    [[ -n "$remote_rev" ]] || return 1

    [[ "$local_rev" != "$remote_rev" ]]
}

geodeploy_get_changed() {
    local branch="$1"
    local target="${2:-origin/${branch}}"
    geodeploy_as_owner git diff --name-only HEAD "$target" 2>/dev/null
}

geodeploy_get_revs() {
    local branch="$1"
    local target="${2:-origin/${branch}}"
    local local_rev remote_rev count

    local_rev=$(geodeploy_as_owner git rev-parse --short HEAD 2>/dev/null)
    remote_rev=$(geodeploy_as_owner git rev-parse --short "${target}^{commit}" 2>/dev/null || geodeploy_as_owner git rev-parse --short "$target" 2>/dev/null)
    count=$(geodeploy_as_owner git rev-list --count "HEAD..${target}" 2>/dev/null || echo 0)

    echo "${local_rev}|${remote_rev}|${count}"
}

geodeploy_pull() {
    local branch="$1"
    local target="${2:-origin/${branch}}"
    local name="${3:-${branch}}"

    geodeploy_verify_commit "$target" "$name" || return 1

    # Deploy targets mirror origin (or the pinned ref): reset, never merge; checkout -B re-attaches a detached HEAD.
    geodeploy_as_owner git reset --hard "$target" 2>> "$GEODEPLOY_LOG" || return 1
    if [[ "$target" == "origin/${branch}" ]]; then
        geodeploy_as_owner git symbolic-ref -q HEAD >/dev/null 2>&1 \
            || geodeploy_as_owner git checkout -B "$branch" "$target" 2>> "$GEODEPLOY_LOG"
    fi
}

# =============================================================================
# Dirty tree handling
# =============================================================================
geodeploy_handle_dirty() {
    local strategy="${1:-stash}"
    local name="${2:-unknown}"

    if geodeploy_as_owner git diff --quiet HEAD 2>/dev/null && [ -z "$(geodeploy_as_owner git ls-files --others --exclude-standard 2>/dev/null)" ]; then
        return 0  # Clean
    fi

    case "$strategy" in
        stash|discard)
            # clean must keep untracked runtime dirs: daemon state, ValKey backups, caches, cargo target/.
            geodeploy_log "${name}: DISCARD dirty tree (force-sync to origin)"
            geodeploy_as_owner git checkout -- . 2>> "$GEODEPLOY_LOG"
            geodeploy_as_owner git clean -fd \
                -e logs -e .gnode -e backups -e cache -e target \
                2>> "$GEODEPLOY_LOG"
            return 0
            ;;
        skip)
            geodeploy_log "${name}: SKIP dirty tree (strategy=skip)"
            return 1
            ;;
        force)
            geodeploy_log "${name}: FORCE checkout (discarding local changes)"
            geodeploy_as_owner git checkout -- . 2>> "$GEODEPLOY_LOG"
            geodeploy_as_owner git clean -fd \
                -e logs -e .gnode -e backups -e cache -e target \
                2>> "$GEODEPLOY_LOG"
            return 0
            ;;
        *)
            geodeploy_log "${name}: WARN unknown dirty-tree strategy '${strategy}', skipping"
            return 1
            ;;
    esac
}

# =============================================================================
# Actions — called by trigger matching
# =============================================================================

geodeploy_action_build() {
    local repo_dir="$1"
    local name="$2"
    local build_dir="${_GD_BUILD_DIR:-.}"
    local build_cmd="${_GD_BUILD_CMD}"

    cd "${repo_dir}/${build_dir}" || return 1

    if [[ -n "$build_cmd" ]]; then
        # build_cmd comes from the repo: one command, argv-split, no shell metacharacters.
        if [[ "$build_cmd" =~ [\;\&\|\`\$\<\>] ]]; then
            geodeploy_log "${name}: BUILD rejected (forbidden shell metachars in build_cmd: ${build_cmd})"
            return 1
        fi
        local -a build_argv
        # shellcheck disable=SC2206  # intentional word-splitting
        build_argv=( $build_cmd )
        if geodeploy_as_owner "${build_argv[@]}" 2>> "$GEODEPLOY_LOG"; then
            geodeploy_log "${name}: BUILD success"
            return 0
        else
            geodeploy_log "${name}: ERROR build-failed"
            return 1
        fi
    elif [[ "$_GD_BUILD_TYPE" == "cargo" ]]; then
        if geodeploy_as_owner cargo build --release 2>> "$GEODEPLOY_LOG"; then
            geodeploy_log "${name}: BUILD cargo success"
            return 0
        else
            geodeploy_log "${name}: ERROR cargo-build-failed"
            return 1
        fi
    fi
    return 0
}

geodeploy_action_restart() {
    local name="$1"
    local service="${_GD_SERVICE}"

    if [[ -z "$service" ]]; then
        geodeploy_log "${name}: WARN no service defined, skip restart"
        return 0
    fi

    if systemctl is-active --quiet "$service" 2>/dev/null; then
        if _gd_priv /usr/bin/systemctl restart "$service" 2>> "$GEODEPLOY_LOG"; then
            geodeploy_log "${name}: RESTART ${service} success"
            return 0
        else
            geodeploy_log "${name}: WARN restart ${service} failed"
            return 1
        fi
    else
        geodeploy_log "${name}: SKIP restart (${service} not active)"
    fi
}

# A value from this node's daemon.env, unquoted; empty when absent or unreadable.
_gd_daemon_env() {
    local f="${GNODE_DAEMON_ENV:-/etc/geodineum/components/gnode-daemon/daemon.env}" v=""
    [[ -r "$f" ]] && v="$(sed -n "s/^${1}=//p" "$f" 2>/dev/null | head -n 1)"
    v="${v//\"/}"; v="${v//\'/}"; echo "${v// /}"
}

# Run a script located inside a checkout strictly as that checkout's owner, never as root
# when the checkout or script is owned by a non-root user, and never through a symlink.
_gd_exec_checkout_script() {
    local repo_dir="$1"
    local script="$2"
    local label="$3"
    shift 3

    if [[ -L "$script" ]]; then
        geodeploy_log "${label}: WARN refused to run symlinked script ${script}"
        return 126
    fi
    if [[ ! -f "$script" || ! -x "$script" ]]; then
        return 127
    fi

    local repo_owner script_owner
    repo_owner="$(geodeploy_checkout_owner "$repo_dir")"
    script_owner="$(_gd_owner_of "$script")"

    if [[ "$repo_owner" == root && "$script_owner" != root ]]; then
        geodeploy_log "${label}: WARN refused to run ${script} as root (file owner is ${script_owner})"
        return 126
    fi
    if [[ "$repo_owner" != root && "$script_owner" != "$repo_owner" ]]; then
        geodeploy_log "${label}: WARN refused to run ${script} (owner mismatch: ${script_owner} vs checkout owner ${repo_owner})"
        return 126
    fi

    geodeploy_run_as "$repo_owner" "$@"
}

# Best effort: the daemon and COMMS re-read their site discovery now. Never fails the sweep.
geodeploy_announce_deployed() {
    local name="$1" rev="$2"
    local gnode_dir="${GEODINEUM_ROOT}/gNode"
    local vcli="${gnode_dir}/scripts/valkey-cli-secure.sh"
    [[ -x "$vcli" && ! -L "$vcli" ]] || { geodeploy_log "${name}: WARN component_deployed not announced (valkey-cli-secure.sh not found)"; return 0; }
    local ns node vk_user data id
    ns="$(_gd_daemon_env GNODE_TOPOLOGY_NAMESPACE)"; ns="${ns:-geodineum}"
    node="$(_gd_daemon_env GNODE_NODE_ID)"; node="${node:-$(hostname -s)}"
    vk_user="$(_gd_daemon_env VALKEY_USER)"; vk_user="${vk_user:-gnode_daemon}"
    data=$(printf '{"component":"%s","rev":"%s","node":"%s","ts":%s}' "$name" "${rev:0:12}" "$node" "$(date +%s)")
    id=$(_gd_exec_checkout_script "$gnode_dir" "$vcli" "$name" \
        env "VALKEY_USER=${vk_user}" timeout 5 "$vcli" XADD "{${ns}}:gnode:broadcast:global" MAXLEN '~' 1000 '*' \
        type component_deployed data "$data" 2>&1) || true
    if [[ "$id" =~ ^[0-9]+-[0-9]+$ ]]; then
        geodeploy_log "${name}: announced component_deployed"
    else
        geodeploy_log "${name}: WARN component_deployed not announced (${id:-no reply}); consumers catch up at their next poll"
    fi
    return 0
}

# APCu survives an FPM reload; the config loaders compare this generation on every hit.
geodeploy_action_generation_bump() {
    local name="$1"
    local gnode_dir="${GEODINEUM_ROOT}/gNode"
    local vcli="${gnode_dir}/scripts/valkey-cli-secure.sh"
    if [[ ! -x "$vcli" || -L "$vcli" ]]; then
        geodeploy_log "${name}: WARN generation-bump skipped (valkey-cli-secure.sh not found)"
        return 0
    fi
    local sites vk_user
    vk_user="$(_gd_daemon_env VALKEY_USER)"; vk_user="${vk_user:-gnode_daemon}"
    sites=$(_gd_exec_checkout_script "$gnode_dir" "$vcli" "$name" \
        env "VALKEY_USER=${vk_user}" "$vcli" SMEMBERS gnode:sites:registry 2>/dev/null) || sites=""
    if [[ -z "$sites" ]]; then
        geodeploy_log "${name}: WARN generation-bump skipped (registry unreadable as daemon tier — APCu config stale for up to 300 s)"
        return 0
    fi
    local site n=0 gen
    while IFS= read -r site; do
        [[ -n "$site" ]] || continue
        if gen=$(_gd_exec_checkout_script "$gnode_dir" "$vcli" "$name" \
            env "VALKEY_USER=${vk_user}" "$vcli" FCALL GNODE_CONSTELLATION_GENERATION_INCR 0 "$site" "deploy:${name}" 2>&1); then
            n=$((n + 1))
        else
            geodeploy_log "${name}: WARN generation-bump failed for ${site}: ${gen}"
        fi
    done <<< "$sites"
    geodeploy_log "${name}: generation-bumped (${n} sites)"
    return 0
}

# Every active PHP FPM unit: per-site pools may run on several PHP versions at once.
geodeploy_fpm_units() {
    local unit
    for unit in php8.5-fpm php8.4-fpm php8.3-fpm php-fpm; do
        systemctl is-active --quiet "$unit" 2>/dev/null && echo "$unit"
    done
    return 0
}

# OPcache lives in FPM shared memory, so only an FPM reload clears it; a CLI reset does not.
geodeploy_action_opcache_clear() {
    local name="$1"
    local unit n=0
    for unit in $(geodeploy_fpm_units); do
        if _gd_priv /usr/bin/systemctl reload "$unit" 2>/dev/null; then
            geodeploy_log "${name}: opcache-cleared (${unit} reloaded)"
        else
            geodeploy_log "${name}: WARN opcache-clear failed (${unit} reload denied)"
        fi
        n=$((n + 1))
    done
    if (( n > 0 )); then
        geodeploy_action_generation_bump "$name"
        return 0
    fi
    php -r "if(function_exists('opcache_reset')){opcache_reset();}" 2>/dev/null \
        && geodeploy_log "${name}: opcache-cleared (cli only — no active FPM unit)"
}

geodeploy_action_php_fpm_restart() {
    local name="$1"
    local unit n=0
    for unit in $(geodeploy_fpm_units); do
        if _gd_priv /usr/bin/systemctl restart "$unit" 2>/dev/null; then
            geodeploy_log "${name}: php-fpm-restarted (${unit})"
        else
            geodeploy_log "${name}: WARN php-fpm-restart failed (${unit})"
        fi
        n=$((n + 1))
    done
    (( n > 0 )) && return 0
    geodeploy_log "${name}: WARN php-fpm-restart skipped (no active FPM unit)"
}

geodeploy_action_lua_reload() {
    local name="$1"
    local gnode_dir="${GEODINEUM_ROOT}/gNode"
    local script="${gnode_dir}/scripts/load-valkey-functions.sh"

    if [[ -L "$script" ]]; then
        geodeploy_log "${name}: WARN lua-reload refused (symlink: ${script})"
        return 1
    fi
    if [[ ! -x "$script" ]]; then
        geodeploy_log "${name}: WARN lua reload script not found"
        return 0
    fi

    # Never execute a deploy-user-owned script as root: run strictly as the gNode checkout's owner.
    if _gd_exec_checkout_script "$gnode_dir" "$script" "$name" "$script" >/dev/null 2>&1; then
        geodeploy_log "${name}: lua-functions-reloaded"
    else
        geodeploy_log "${name}: WARN lua-reload-failed"
    fi
}

geodeploy_action_service_install() {
    local repo_dir="$1"
    local name="$2"
    local changed="$3"

    local service_files svc src installed=0
    service_files=$(echo "$changed" | grep '\.service$' || true)

    # A unit file is code root runs: only a checkout root owns may install one.
    for svc in $service_files; do
        src="${repo_dir}/${svc}"
        [[ -f "$src" && ! -L "$src" ]] || continue
        if [[ "$(geodeploy_checkout_owner "$repo_dir")" != root ]]; then
            geodeploy_log "${name}: SERVICE $(basename "$svc") changed in a checkout root does not own; install it by hand: sudo install -m 0644 ${src} /etc/systemd/system/ && sudo systemctl daemon-reload"
            continue
        fi
        if _gd_priv /usr/bin/install -m 0644 -o root -g root "$src" /etc/systemd/system/ 2>> "$GEODEPLOY_LOG"; then
            geodeploy_log "${name}: SERVICE installed $(basename "$svc")"
            installed=1
        else
            geodeploy_log "${name}: ERROR SERVICE install failed for $(basename "$svc"); the installed unit is unchanged"
        fi
    done

    if (( installed )); then
        _gd_priv /usr/bin/systemctl daemon-reload 2>> "$GEODEPLOY_LOG"
    fi
    return 0
}

# =============================================================================
# Trigger matching — match changed files against geodeploy.yaml patterns
# =============================================================================
geodeploy_match_and_run() {
    local repo_dir="$1"
    local name="$2"
    local changed="$3"
    local descriptor
    descriptor="$(_gd_abspath "${repo_dir}/geodeploy.yaml")"
    _GD_BUILT=0; _GD_BUILD_FAILED=0

    if [[ ! -f "$descriptor" ]]; then
        return 0
    fi

    _gd_python3 -c "
import yaml, json, sys, fnmatch

with open(sys.argv[1]) as f:
    d = yaml.safe_load(f) or {}

changed = sys.argv[2].strip().split('\n') if sys.argv[2].strip() else []
triggers = d.get('triggers', [])

matched_actions = set()
for trigger in triggers:
    patterns = trigger.get('match', '').split('|')
    actions = trigger.get('actions', [])
    for pat in patterns:
        pat = pat.strip()
        if not pat:
            continue
        for f in changed:
            if fnmatch.fnmatch(f, pat):
                for a in actions:
                    matched_actions.add(a)
                break  # One match per pattern is enough

for action in sorted(matched_actions):
    print(action)
" "$descriptor" "$changed" 2>/dev/null > "${GEODEPLOY_LOG}.actions.$$" || true

    # Restart is queued until after the permission passes (see geodeploy_repo).
    _GD_RESTART_QUEUED=""
    local _actions=()
    mapfile -t _actions < "${GEODEPLOY_LOG}.actions.$$"
    rm -f "${GEODEPLOY_LOG}.actions.$$"
    local action _gnode_queued=0
    for action in "${_actions[@]}"; do
        case "$action" in
            build)
                if [[ "$name" == "gNode" ]]; then
                    # Every daemon build goes through one gate (geodeploy_gnode_rebuild_pending): the
                    # extensions verified by the running binary first, held and retried when an input
                    # moves, restarted only after a build that succeeded. Built once per cycle, after
                    # the pro extensions are pulled too.
                    : > "$(_gd_gnode_pending)"; _gnode_queued=1
                    geodeploy_log "gNode: rebuild queued for the signature gate (reported as pro/gNode)"
                elif geodeploy_action_build "$repo_dir" "$name"; then _GD_BUILT=1; else _GD_BUILD_FAILED=1; fi
                ;;
            restart)
                # The gate restarts gNode after its build; a restart now would only cycle the old binary.
                (( _gnode_queued )) || _GD_RESTART_QUEUED="$name"
                ;;
            opcache-clear)
                geodeploy_action_opcache_clear "$name"
                ;;
            php-fpm-restart)
                geodeploy_action_php_fpm_restart "$name"
                ;;
            lua-reload)
                geodeploy_action_lua_reload "$name"
                ;;
            service-install)
                geodeploy_action_service_install "$repo_dir" "$name" "$changed"
                ;;
            chmod-scripts)
                local _sf_helper
                if _sf_helper="$(_gd_safe_fs_path)"; then
                    geodeploy_as_owner /usr/bin/python3 -I "$_sf_helper" mode-tree "$repo_dir" 750 \
                        --type f --include-name '*.sh' --prune-name .git 2>/dev/null || true
                fi
                geodeploy_log "${name}: chmod-scripts"
                ;;
            custom)
                # Never run shell strings from a repo: the sweep runs as root.
                geodeploy_log "${name}: WARN 'custom' action is no longer supported. Add a named geodeploy_action_* dispatch instead."
                ;;
            *)
                geodeploy_log "${name}: WARN unknown action '${action}'"
                ;;
        esac
    done
}

# =============================================================================
# Privileged operations — kernel-enforced FD-relative traversal (safe-fs.py)
# =============================================================================
# Every tree walk and ownership/mode/ACL/immutable mutation runs through
# lib/safe-fs.py via `python3 -I` from `/`, using O_NOFOLLOW + openat()
# component-by-component descent and fchown()/fchmod()/ioctl() on the opened
# file descriptor. No path string is ever handed to chown/chmod/chattr/tee/
# setfacl inside an untrusted or writable tree.

# argv prefix for legacy callers; empty when root.
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    _GD_PRIV_ARGV=()
else
    _GD_PRIV_ARGV=(/usr/bin/sudo)
fi

_gd_priv() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        "$@"
    else
        /usr/bin/sudo "$@"
    fi
}

# Locate the trusted safe-fs.py helper. When running as root, refuse a symlink
# or any copy not owned by root; never fall back to path-based find|xargs.
_gd_safe_fs_path() {
    local cand
    for cand in "${_GEODEPLOY_LIB_DIR}/safe-fs.py" "/usr/local/lib/geodineum/safe-fs.py"; do
        if [[ -f "$cand" && ! -L "$cand" ]]; then
            if [[ "${EUID:-$(id -u)}" -eq 0 && "$(_gd_owner_of "$cand")" != root ]]; then
                geodeploy_log "SAFE-FS: REFUSED non-root helper ${cand}"
                continue
            fi
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

_gd_safe_fs() {
    local helper
    helper="$(_gd_safe_fs_path)" || {
        geodeploy_log "SAFE-FS: ERROR safe-fs.py helper missing — refusing insecure path-based fallback"
        return 1
    }
    (cd / && _gd_priv /usr/bin/python3 -I "$helper" "$@")
}

# Paths corrected this run, with a sample so a recurring count can be traced to its rule.
_GD_PERM_FIXES=0
_GD_PERM_SAMPLE=""
_GD_PERM_SAMPLE_MAX=5

_gd_note_fix() {
    _GD_PERM_FIXES=$(( _GD_PERM_FIXES + 1 ))
    if (( _GD_PERM_FIXES <= _GD_PERM_SAMPLE_MAX )); then
        _GD_PERM_SAMPLE="${_GD_PERM_SAMPLE}${_GD_PERM_SAMPLE:+, }$1"
    fi
}

# Record fixed paths printed by safe-fs.py --print-fixed (`[DRY ]<action>\t<path>`).
_gd_record_safe_fs_fixes() {
    local label="$1" line path
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        path="${line#*$'\t'}"
        [[ -n "$path" ]] && _gd_note_fix "${path}(${label})"
    done
}

# Translate either native safe-fs.py flags (--type, --prune-rel, ...) or legacy
# find predicates (-type, -mindepth, -maxdepth, -not -name, -name, -not -path)
# from overlays into safe-fs.py argv in the caller's `_sf_args` array.
_gd_translate_tree_args() {
    local root="${1%/}"; shift
    _sf_args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --anchor|--type|--mindepth|--maxdepth|--prune-rel|--prune-name|--exclude-rel|--exclude-name|--include-name|--include-rel|--also-group)
                _sf_args+=("$1" "$2"); shift 2 ;;
            --lchown-symlinks|--shebang|--elf|--dry-run|--allow-unknown-ids)
                _sf_args+=("$1"); shift ;;
            -type)
                _sf_args+=(--type "$2"); shift 2 ;;
            -mindepth)
                _sf_args+=(--mindepth "$2"); shift 2 ;;
            -maxdepth)
                _sf_args+=(--maxdepth "$2"); shift 2 ;;
            -name)
                _sf_args+=(--include-name "$2"); shift 2 ;;
            -not|'!')
                case "${2:-}" in
                    -name)
                        _sf_args+=(--exclude-name "$3"); shift 3 ;;
                    -type)
                        # symlinks are always skipped by default in safe-fs.py
                        shift 3 ;;
                    -path)
                        local pat="$3"
                        if [[ "$pat" == '*/.git/*' || "$pat" == '*/.git*' ]]; then
                            _sf_args+=(--prune-name .git)
                        elif [[ "$pat" == '*/target/*' || "$pat" == '*/target*' ]]; then
                            _sf_args+=(--prune-name target)
                        elif [[ "$pat" == "${root}/"* ]]; then
                            local rel="${pat#${root}/}"
                            rel="${rel%/\*}"
                            _sf_args+=(--exclude-rel "$rel")
                        fi
                        shift 3 ;;
                    *)
                        shift ;;
                esac ;;
            *)
                shift ;;
        esac
    done
}

# Assert owner:group on one path via O_NOFOLLOW FD when it differs.
_gd_own() {
    local path="$1" owner="$2" group="$3"; shift 3
    [[ -e "$path" || -L "$path" ]] || return 0
    local out
    out="$(_gd_safe_fs own "$path" "${owner}:${group}" --print-fixed "$@" 2>/dev/null)" || true
    [[ -n "$out" ]] && _gd_record_safe_fs_fixes "own" <<< "$out"
    return 0
}

# Assert mode on ONE path via O_NOFOLLOW FD when it differs. Never follows symlinks.
_gd_mode() {
    local path="$1" mode="$2"; shift 2
    [[ -e "$path" && ! -L "$path" ]] || return 0
    local out
    out="$(_gd_safe_fs mode "$path" "$mode" --print-fixed "$@" 2>/dev/null)" || true
    [[ -n "$out" ]] && _gd_record_safe_fs_fixes "mode ${mode}" <<< "$out"
    return 0
}

# FD-relative recursive ownership convergence. Extra args accept safe-fs.py flags
# (or legacy find predicates from overlays).
_gd_own_tree() {
    local root="$1" owner="$2" group="$3"; shift 3
    [[ -d "$root" && ! -L "$root" ]] || return 0
    local -a _sf_args=()
    _gd_translate_tree_args "$root" "$@"
    local out
    out="$(_gd_safe_fs own-tree "$root" "${owner}:${group}" --print-fixed "${_sf_args[@]}" 2>/dev/null)" || true
    [[ -n "$out" ]] && _gd_record_safe_fs_fixes "own ${owner}:${group}" <<< "$out"
    return 0
}

# FD-relative recursive mode convergence. Numeric chmod asserts exact bits (e.g. 2750 on setgid dirs).
_gd_mode_tree() {
    local root="$1" mode="$2"; shift 2
    [[ -d "$root" && ! -L "$root" ]] || return 0
    local -a _sf_args=()
    _gd_translate_tree_args "$root" "$@"
    local out
    out="$(_gd_safe_fs mode-tree "$root" "$mode" --print-fixed "${_sf_args[@]}" 2>/dev/null)" || true
    [[ -n "$out" ]] && _gd_record_safe_fs_fixes "mode ${mode}" <<< "$out"
    return 0
}

# Only the owner may write build output and git metadata: every site pool is in the group, runs these binaries and
# deploys from these objects. Strictly FD-relative via safe-fs.py.
_gd_strip_group_write() {
    local root="$1"; shift
    [[ -d "$root" && ! -L "$root" ]] || return 0
    local out count=0
    out="$(_gd_safe_fs mode-tree "$root" "g-w,o-w" --print-fixed "$@" 2>/dev/null)" || true
    if [[ -n "$out" ]]; then
        count=$(printf '%s\n' "$out" | grep -c . || echo 0)
        (( count > 0 )) && _gd_note_fix "${root}(group write removed from ${count})"
    fi
    return 0
}

# =============================================================================
# Permissions
# =============================================================================
geodeploy_fix_perms() {
    local repo_dir="$1"
    local owner="${2:-${_GD_OWNER}}"
    local group="${3:-${_GD_GROUP}}"

    # A missing group makes the chown below silently no-op.
    getent group "$group" >/dev/null 2>&1 || _gd_priv /usr/sbin/groupadd --system "$group" 2>/dev/null || true

    if ! _gd_safe_fs own-tree "$repo_dir" "${owner}:${group}" --lchown-symlinks 2>/dev/null; then
        geodeploy_log "PERMS WARNING: safe-fs own-tree ${owner}:${group} ${repo_dir} failed. Tree NOT converged."
    fi

    # setgid so files git creates inherit the repo group; cargo's target/ manages its own modes.
    _gd_mode_tree "$repo_dir" 2750 --type d --prune-name .git --prune-name target

    _gd_mode_tree "$repo_dir" 640 --type f --prune-name .git --prune-name target \
        --exclude-name '.htaccess' --exclude-name 'nginx-deny.conf' --exclude-name '*.sh' --exclude-name '*.bash'

    _gd_mode_tree "$repo_dir" 750 --type f --include-name '*.sh' --include-name '*.bash' --prune-name .git

    # Extensionless scripts, found by shebang directly on the O_NOFOLLOW FD: repo root CLIs, scripts/, bin/.
    for script_dir in "${repo_dir}" "${repo_dir}/scripts" "${repo_dir}/bin"; do
        [[ -d "$script_dir" && ! -L "$script_dir" ]] || continue
        local _depth=2
        [[ "$script_dir" == "$repo_dir" ]] && _depth=1
        _gd_mode_tree "$script_dir" 750 --anchor "$repo_dir" --type f --maxdepth "$_depth" \
            --prune-name .git --shebang
    done

    _gd_strip_group_write "${repo_dir}/.git" --anchor "$repo_dir"

    # Apache (www-data) must read these or it fails closed with 403.
    for deny_file in "${repo_dir}/.htaccess" "${repo_dir}/nginx-deny.conf"; do
        if [[ -f "$deny_file" && ! -L "$deny_file" ]]; then
            _gd_own "$deny_file" root www-data --anchor "$repo_dir"
            _gd_mode "$deny_file" 640 --anchor "$repo_dir"
        fi
    done

    # www-data traverses these repo roots: gNode's .gnode/ link, gNode-Client's autoload.
    local repo_name
    repo_name=$(basename "$repo_dir")
    case "$repo_name" in
        gNode|gNode-Client)
            _gd_mode "$repo_dir" 751
            ;;
    esac
}

# Restore the execute bit on Rust release binaries, found by ELF magic directly on the O_NOFOLLOW FD.
geodeploy_fix_binaries() {
    local repo_dir="$1"
    local name="$2"
    local _t _repo_group
    while IFS= read -r -d '' _t; do
        _gd_strip_group_write "$_t" --anchor "$repo_dir"
    done < <(find "$repo_dir" -maxdepth 3 -type d -name target -not -path '*/.git/*' -print0 2>/dev/null)

    _repo_group="$(stat -c %G "$repo_dir" 2>/dev/null || true)"
    local -a _grp_flag=()
    [[ -n "$_repo_group" ]] && _grp_flag=(--also-group "$_repo_group")
    local out
    out="$(_gd_safe_fs mode-tree "$repo_dir" 0750 --type f --elf "${_grp_flag[@]}" \
        --include-rel 'target/release/*' --include-rel '*/target/release/*' \
        --prune-name .git --prune-name deps --prune-name build \
        --prune-name .fingerprint --prune-name incremental \
        --exclude-name '*.d' --exclude-name '*.rlib' --print-fixed 2>/dev/null)" || true
    [[ -n "$out" ]] && _gd_record_safe_fs_fixes "bin 0750" <<< "$out"
}

# The backup service writes these as gnode.
geodeploy_fix_bak_dirs() {
    local repo_dir="$1"

    for writable_dir in "${repo_dir}/backups" "${repo_dir}/logs"; do
        if [[ -d "$writable_dir" && ! -L "$writable_dir" ]]; then
            _gd_own_tree "$writable_dir" gnode gnode --anchor "$repo_dir"
            _gd_mode "$writable_dir" 750 --anchor "$repo_dir"
        fi
    done
}

# COMMS writes .gnode/ and logs/ (its unit's ReadWritePaths) as its own user.
geodeploy_fix_comms_dirs() {
    local repo_dir="$1"

    for writable_dir in "${repo_dir}/.gnode" "${repo_dir}/logs"; do
        [[ -L "$writable_dir" ]] && continue
        _gd_safe_fs mkdir-safe "$writable_dir" --anchor "$repo_dir" --owner geodineum-comms:geodineum-comms --mode 2750 2>/dev/null || true
        _gd_own_tree "$writable_dir" geodineum-comms geodineum-comms --anchor "$repo_dir"
        _gd_mode "$writable_dir" 2750 --anchor "$repo_dir"
    done
}

# gNode's untracked logs/ is in the unit's ReadWritePaths: if missing, the daemon fails to start (226/NAMESPACE).
geodeploy_fix_gnode_dirs() {
    local repo_dir="$1"

    if [[ ! -L "${repo_dir}/logs" ]]; then
        _gd_safe_fs mkdir-safe "${repo_dir}/logs" --anchor "$repo_dir" --owner gnode:gnode --mode 2750 2>/dev/null || true
        _gd_own_tree "${repo_dir}/logs" gnode gnode --anchor "$repo_dir"
        _gd_mode "${repo_dir}/logs" 2750 --anchor "$repo_dir"
    fi

    if [[ ! -e "${repo_dir}/.gnode" && ! -L "${repo_dir}/.gnode" ]]; then
        _gd_priv /usr/bin/ln -s /etc/geodineum/credentials "${repo_dir}/.gnode" 2>/dev/null
    fi
}

# Restart consumers only when a member was added: groups are fixed at process start.
geodeploy_ensure_code_members() {
    local entry u svc fpm added=""
    local -A svc_map=()
    local -a consumers=(www-data)
    local _cfg_consumers="${GEODINEUM_CODE_CONSUMERS:-}"
    if [[ -r /etc/geodineum/code-consumers.conf ]]; then
        _cfg_consumers+=" $(awk '!/^[[:space:]]*(#|$)/ {print $1}' /etc/geodineum/code-consumers.conf)"
    fi
    for entry in $_cfg_consumers; do
        u="${entry%%:*}"
        svc="${entry#*:}"
        [[ "$svc" == "$entry" ]] && svc="${u}.service"
        [[ -n "$u" && "$u" != "www-data" ]] || continue
        consumers+=("$u")
        svc_map["$u"]="$svc"
    done
    getent group geodineum-code >/dev/null 2>&1 \
        || _gd_priv /usr/sbin/groupadd --system geodineum-code 2>/dev/null || true
    for u in "${consumers[@]}"; do
        id "$u" >/dev/null 2>&1 || continue
        id -nG "$u" 2>/dev/null | tr ' ' '\n' | grep -cx geodineum-code >/dev/null && continue
        _gd_priv /usr/sbin/usermod -aG geodineum-code "$u" 2>/dev/null && added+=" $u"
    done
    [[ -n "$added" ]] || return 0
    geodeploy_log "ensure_code_members: joined geodineum-code:${added}"
    # Groups are read at process start: restart only the consumer that joined, and only if it runs.
    if [[ " $added " == *" www-data "* ]]; then
        for fpm in $(geodeploy_fpm_units); do _gd_priv /usr/bin/systemctl reload "$fpm" 2>/dev/null || true; done
        _gd_priv /usr/bin/systemctl try-restart apache2 2>/dev/null || true
    fi
    for u in $added; do
        [[ "$u" == "www-data" ]] && continue
        svc="${svc_map[$u]:-${u}.service}"
        _gd_priv /usr/bin/systemctl try-restart "$svc" 2>/dev/null || true
    done
}

# Converge geodineum-dash membership (readers of the dashboard credential); reload FPM only on change.
# Allowlist policy: only gnode, a login deploy user, and human login operators (never www-data, never
# any web_* or recorded site pool user, never any nologin/false service account) may hold this group.
geodeploy_ensure_dash_members() {
    local changed=0 u fpm
    getent group geodineum-dash >/dev/null 2>&1 \
        || { _gd_priv /usr/sbin/groupadd --system geodineum-dash 2>/dev/null && changed=1; }
    local du="${GEODEPLOY_DEPLOY_USER:-}"
    case "$(getent passwd "$du" 2>/dev/null | cut -d: -f7)" in */nologin|*/false) du="" ;; esac
    for u in gnode "$du"; do
        [[ -n "$u" ]] || continue
        id "$u" >/dev/null 2>&1 || continue
        id -nG "$u" 2>/dev/null | tr ' ' '\n' | grep -cx geodineum-dash >/dev/null && continue
        _gd_priv /usr/sbin/usermod -aG geodineum-dash "$u" 2>/dev/null && changed=1
    done

    local pool_users=$'\n' _pu
    if declare -F site_pool_users >/dev/null; then
        while IFS= read -r _pu; do
            [[ -n "$_pu" ]] && pool_users+="${_pu}"$'\n'
        done < <(site_pool_users)
    fi

    # Inspect actual group members from getent PLUS www-data and known site_pool_users.
    local candidates=""
    local group_members
    group_members="$(getent group geodineum-dash 2>/dev/null | cut -d: -f4 | tr ',' '\n' || true)"
    candidates="$(printf '%s\n%s\n%s\n' "$group_members" "www-data" "${pool_users}" | awk 'NF && !seen[$0]++')"

    local shell
    while IFS= read -r u; do
        [[ -n "$u" ]] || continue
        [[ "$u" == gnode || ( -n "$du" && "$u" == "$du" ) ]] && continue
        # Allowlist: a human operator login (not www-data, not web_*, not a site pool, not nologin/false) stays.
        if [[ "$u" != "www-data" && "$u" != web_* && "$pool_users" != *$'\n'"${u}"$'\n'* ]]; then
            shell="$(getent passwd "$u" 2>/dev/null | cut -d: -f7)"
            if [[ -n "$shell" && "$shell" != */nologin && "$shell" != */false ]]; then
                continue
            fi
        fi
        if ! id -nG "$u" 2>/dev/null | tr ' ' '\n' | grep -cx geodineum-dash >/dev/null; then
            # Still remove if getent group listed it explicitly (e.g., deleted/stale account).
            [[ $'\n'"${group_members}"$'\n' == *$'\n'"${u}"$'\n'* ]] || continue
        fi
        if _gd_priv /usr/bin/gpasswd -d "$u" geodineum-dash >/dev/null 2>&1; then
            changed=1
            geodeploy_log "ensure_dash_members: removed ${u} from geodineum-dash (not in operator allowlist)"
        else
            geodeploy_log "ensure_dash_members: WARN failed to remove ${u} from geodineum-dash"
        fi
    done <<< "$candidates"

    [[ $changed -eq 0 ]] && return 0
    geodeploy_log "ensure_dash_members: geodineum-dash membership changed → reloading PHP-FPM"
    for fpm in $(geodeploy_fpm_units); do _gd_priv /usr/bin/systemctl reload "$fpm" 2>/dev/null || true; done
}

# Keep the helper list in lockstep with install.sh ensure_bootstrap_loader_installed.
geodeploy_ensure_helper_libs() {
    local src="${_GEODEPLOY_LIB_DIR}"
    local repo_dir
    repo_dir="$(dirname "$src")"
    local dst="/usr/local/lib/geodineum"
    if [[ ! -f "${src}/bootstrap-loader.sh" ]]; then
        geodeploy_log "ensure_helper_libs: source bootstrap-loader.sh missing at ${src} (skipped)"
        return 0
    fi
    if [[ "$(geodeploy_checkout_owner "$repo_dir")" != root ]]; then
        geodeploy_log "ensure_helper_libs: WARN skipped (${repo_dir} is not owned by root; install helper libs by hand)"
        return 0
    fi
    _gd_priv /usr/bin/install -d -m 0755 -o root -g root "$dst" 2>/dev/null
    local _helper
    for _helper in bootstrap-loader.sh common.sh cli-helpers.sh manifest-registry.sh manifest-policy.sh manifest-install.sh manifest-trust.sh assert-env-readable.sh safe-fs.py; do
        [[ -f "${src}/${_helper}" && ! -L "${src}/${_helper}" ]] || continue
        if [[ "$(_gd_owner_of "${src}/${_helper}")" != root ]]; then
            geodeploy_log "ensure_helper_libs: WARN skipped ${_helper} (not owned by root)"
            continue
        fi
        _gd_priv /usr/bin/install -m 0755 -o root -g root "${src}/${_helper}" "${dst}/${_helper}" 2>/dev/null
    done
}

# =============================================================================
# WordPress site hardening
# =============================================================================
# www-data reads source, writes only dirs where PHP cannot run; .htaccess is immutable.

# PHP blocker for writable dirs: engine off for mod_php, SetHandler None for FPM.
_GEODEPLOY_PHP_BLOCK='<FilesMatch "\.(?:php[1-7]?|phtml|phar|phps)$">
    Require all denied
</FilesMatch>
<IfModule mod_php.c>
    php_flag engine off
</IfModule>
<IfModule mod_php7.c>
    php_flag engine off
</IfModule>
<IfModule mod_php8.c>
    php_flag engine off
</IfModule>
<FilesMatch "\.(?:php[1-7]?|phtml|phar|phps)$">
    SetHandler None
    ForceType application/octet-stream
    Header set Content-Disposition attachment
</FilesMatch>
<Files .htaccess>
    Require all denied
</Files>'

geodeploy_harden_wp_site() {
    # No trailing slash: find -path matches strings, and `//` would match nothing.
    local site_dir="${1%/}"
    local wp_root="$site_dir"

    # With a public_html/ docroot, www-data must not own the parent, or it could swap the docroot.
    if [ -f "${wp_root}/public_html/wp-config.php" ]; then
        wp_root="${wp_root}/public_html"
        _gd_own "$site_dir" "${GEODEPLOY_DEPLOY_USER}" www-data
        _gd_mode "$site_dir" 750
    fi
    [ -f "${wp_root}/wp-config.php" ] || return 0

    # 1. Source; the writable dirs (node and contents) and .htaccess belong to the later steps.
    _gd_own_tree "$wp_root" "${GEODEPLOY_DEPLOY_USER}" www-data \
        --anchor "$site_dir" --exclude-name '.htaccess' \
        --prune-rel 'wp-content/uploads' \
        --prune-rel 'wp-content/cache' \
        --prune-rel 'wp-content/upgrade' \
        --prune-rel 'wp-content/wflogs' \
        --prune-rel 'wp-content/gcore-logs'
    _gd_mode_tree "$wp_root" 750 --anchor "$site_dir" --type d \
        --prune-rel 'wp-content/uploads' \
        --prune-rel 'wp-content/cache' \
        --prune-rel 'wp-content/upgrade' \
        --prune-rel 'wp-content/wflogs' \
        --prune-rel 'wp-content/gcore-logs'
    _gd_mode_tree "$wp_root" 640 --anchor "$site_dir" --type f --exclude-name '.htaccess' \
        --prune-rel 'wp-content/uploads' \
        --prune-rel 'wp-content/cache' \
        --prune-rel 'wp-content/upgrade' \
        --prune-rel 'wp-content/wflogs' \
        --prune-rel 'wp-content/gcore-logs'

    # A site on its own pool: its user owns the writable dirs and reads the rest through an FD-relative ACL.
    local _wr_owner=www-data
    if declare -F site_pool_owner_for >/dev/null; then
        _wr_owner="$(site_pool_owner_for "$site_dir" || true)"
        if [[ -n "$_wr_owner" ]] && id "$_wr_owner" >/dev/null 2>&1; then
            getfacl -cp "$wp_root" 2>/dev/null | grep -c "^user:${_wr_owner}:r" >/dev/null \
                || _gd_safe_fs setfacl-tree "$site_dir" --acl-op m --spec "u:${_wr_owner}:rX" \
                    --exclude-name '.htaccess' 2>/dev/null || true
        else
            _wr_owner=www-data
        fi
    fi
    local _wr_dmode=750
    [[ "$_wr_owner" != www-data ]] && _wr_dmode=2750

    # 2. Writable dirs: www-data, or the site's own user when it runs its own pool.
    #    Every descent is anchored at $wp_root with O_DIRECTORY|O_NOFOLLOW (zero TOCTOU).
    for writable_dir in \
        "${wp_root}/wp-content/uploads" \
        "${wp_root}/wp-content/cache" \
        "${wp_root}/wp-content/upgrade" \
        "${wp_root}/wp-content/gcore-logs" \
        "${wp_root}/wp-content/wflogs"; do
        if [[ -d "$writable_dir" && ! -L "$writable_dir" ]]; then
            _gd_own_tree "$writable_dir" "$_wr_owner" www-data --anchor "$wp_root" --exclude-name '.htaccess'
            _gd_mode_tree "$writable_dir" "$_wr_dmode" --anchor "$wp_root" --type d
            _gd_mode_tree "$writable_dir" 640 --anchor "$wp_root" --type f --exclude-name '.htaccess'
        fi
    done

    # 3. PHP execution blocker in writable dirs (FD-relative write + fchown/fchmod + FS_IMMUTABLE_FL ioctl)
    for writable_dir in \
        "${wp_root}/wp-content/uploads" \
        "${wp_root}/wp-content/gcore-logs" \
        "${wp_root}/wp-content/cache"; do
        if [[ -d "$writable_dir" && ! -L "$writable_dir" ]]; then
            local htaccess="${writable_dir}/.htaccess"
            local _ht_out
            _ht_out="$(printf '%s\n' "$_GEODEPLOY_PHP_BLOCK" \
                | _gd_safe_fs write-immutable "$htaccess" root:www-data 0640 \
                    --anchor "$wp_root" --content-stdin --immutable --print-fixed 2>/dev/null)" || true
            [[ -n "$_ht_out" ]] && _gd_record_safe_fs_fixes "htaccess immutable" <<< "$_ht_out"
        fi
    done

    # 4. Root .htaccess: root:www-data 640, immutable; unlocked only when it drifted (FD-relative).
    if [[ -f "${wp_root}/.htaccess" && ! -L "${wp_root}/.htaccess" ]]; then
        local _root_ht="${wp_root}/.htaccess"
        local _rht_out
        _rht_out="$(_gd_safe_fs write-immutable "$_root_ht" root:www-data 0640 \
            --anchor "$site_dir" --immutable --print-fixed 2>/dev/null)" || true
        [[ -n "$_rht_out" ]] && _gd_record_safe_fs_fixes "htaccess immutable" <<< "$_rht_out"
    fi

    # 5. .geodineum/ config (beside WordPress or at the site root): www-data reads, never writes.
    local _gdir
    for _gdir in "${wp_root}/.geodineum" "${site_dir}/.geodineum"; do
        [[ -d "$_gdir" && ! -L "$_gdir" ]] || continue
        [[ "$_gdir" == "${site_dir}/.geodineum" && "$wp_root" == "$site_dir" ]] && continue
        _gd_own_tree "$_gdir" "${GEODEPLOY_DEPLOY_USER}" www-data --anchor "$site_dir"
        _gd_mode_tree "$_gdir" 750 --anchor "$site_dir" --type d
        _gd_mode_tree "$_gdir" 640 --anchor "$site_dir" --type f
    done

    # Best-effort: the installer calls this unguarded under set -e.
    return 0
}

geodeploy_harden_all_wp() {
    local www_root="${1:-/var/www}"

    for site_dir in "${www_root}"/*/; do
        [[ -d "$site_dir" ]] || continue
        local site_name
        site_name="$(basename "$site_dir")"
        [[ "$site_name" == "html" || "$site_name" == "lost+found" ]] && continue
        geodeploy_harden_wp_site "$site_dir" || true
    done
    return 0
}

# =============================================================================
# /etc/geodineum permissions
# =============================================================================
# www-data reads only through single-purpose groups, never the broad geodineum ones.
# STORE runs outside the geodineum group and keeps its own keys (seal, mail backup login) here:
# the layout its installers make (Geodineum-STORE install-service.sh, seal-key.sh, mail-node setup).
geodeploy_fix_store_config() {
    local dir="$1" svc=geodineum_store f
    [[ -d "$dir" ]] || return 0
    getent passwd "$svc" >/dev/null 2>&1 || return 0
    # STORE traverses components/ as a geodineum-bootstrap member, as COMMS does.
    if ! id -nG "$svc" 2>/dev/null | tr ' ' '\n' | grep -cx geodineum-bootstrap >/dev/null; then
        _gd_priv /usr/sbin/usermod -aG geodineum-bootstrap "$svc" 2>/dev/null \
            && _gd_priv /usr/bin/systemctl try-restart geodineum-store.service 2>/dev/null
        _gd_note_fix "${svc}(group geodineum-bootstrap)"
    fi
    _gd_own "$dir" root "$svc"; _gd_mode "$dir" 0750
    _gd_own_tree "$dir" root "$svc" --mindepth 1 --maxdepth 1 --type f
    _gd_mode_tree "$dir" 0640 --mindepth 1 --maxdepth 1 --type f
    if [[ -d "$dir/detectors.d" && ! -L "$dir/detectors.d" ]]; then
        _gd_own_tree "$dir/detectors.d" root "$svc" --anchor "$dir"
        _gd_mode "$dir/detectors.d" 0750 --anchor "$dir"
        _gd_mode_tree "$dir/detectors.d" 0640 --anchor "$dir" --type f
    fi
    if [[ -d "$dir/seal" && ! -L "$dir/seal" ]]; then
        _gd_own_tree "$dir/seal" "$svc" "$svc" --anchor "$dir"
        _gd_mode "$dir/seal" 0700 --anchor "$dir"
        _gd_mode_tree "$dir/seal" 0600 --anchor "$dir" --type f --include-name '*.key'
        _gd_mode_tree "$dir/seal" 0640 --anchor "$dir" --type f --exclude-name '*.key'
    fi
    if [[ -d "$dir/mailbak" && ! -L "$dir/mailbak" ]]; then
        _gd_own "$dir/mailbak" "$svc" "$svc" --anchor "$dir"; _gd_mode "$dir/mailbak" 0700 --anchor "$dir"
        for f in "$dir/mailbak"/*; do
            [[ -f "$f" && ! -L "$f" ]] || continue
            case "${f##*/}" in
                id_ed25519) _gd_own "$f" "$svc" "$svc" --anchor "$dir"; _gd_mode "$f" 0600 --anchor "$dir" ;;
                id_ed25519.pub) _gd_own "$f" "$svc" "$svc" --anchor "$dir"; _gd_mode "$f" 0640 --anchor "$dir" ;;
                *) _gd_own "$f" root "$svc" --anchor "$dir"; _gd_mode "$f" 0640 --anchor "$dir" ;;
            esac
        done
    fi
}

geodeploy_fix_config_perms() {
    local config_root="${1:-/etc/geodineum}"

    [[ ! -d "$config_root" ]] && return 0

    # o+x: www-data traverses to credentials/ and bootstrap.env.
    _gd_own "$config_root" root geodineum
    _gd_mode "$config_root" 751

    # The gNode daemon refuses to start unless bootstrap.env is 0640 (or 0600).
    if [[ -f "${config_root}/bootstrap.env" ]]; then
        _gd_own "${config_root}/bootstrap.env" root geodineum-bootstrap
        _gd_mode "${config_root}/bootstrap.env" 0640

        # The daemon rejects any key beyond these three: rewrite, keeping the values.
        local _extra
        _extra=$(grep -E "^[A-Z_]+=" "${config_root}/bootstrap.env" 2>/dev/null \
            | grep -vE "^(VALKEY_HOST|VALKEY_PORT|VALKEY_CREDS_PATH)=" \
            | head -1 || true)
        if [[ -n "$_extra" ]]; then
            geodeploy_log "bootstrap.env: content drift detected, rewriting to strict 3-key shape"
            local _host _port _creds _ts
            _host=$(grep -E '^VALKEY_HOST=' "${config_root}/bootstrap.env" | tail -1 | cut -d= -f2 | tr -d "\"'\r\n")
            _port=$(grep -E '^VALKEY_PORT=' "${config_root}/bootstrap.env" | tail -1 | cut -d= -f2 | tr -d "\"'\r\n")
            _creds=$(grep -E '^VALKEY_CREDS_PATH=' "${config_root}/bootstrap.env" | tail -1 | cut -d= -f2 | tr -d "\"'\r\n")
            [[ "$_host" =~ ^[A-Za-z0-9._:-]+$ ]] || _host="127.0.0.1"
            [[ "$_port" =~ ^[0-9]+$ ]] || _port="47445"
            [[ "$_creds" =~ ^/[A-Za-z0-9._/-]+$ ]] || _creds="/etc/geodineum/credentials"
            _ts=$(date +%Y%m%d-%H%M%S)
            _gd_priv /usr/bin/cp --no-dereference "${config_root}/bootstrap.env" "${config_root}/bootstrap.env.archived-${_ts}" 2>/dev/null || true
            printf 'VALKEY_HOST=%s\nVALKEY_PORT=%s\nVALKEY_CREDS_PATH=%s\n' "$_host" "$_port" "$_creds" \
                | _gd_safe_fs write-immutable "${config_root}/bootstrap.env" root:geodineum-bootstrap 0640 \
                    --anchor "$config_root" --content-stdin --print-fixed >/dev/null 2>&1 || true
        fi
    fi

    # ── components/ ──
    if [[ -d "${config_root}/components" ]]; then
        _gd_own "${config_root}/components" gnode geodineum-bootstrap
        _gd_mode "${config_root}/components" 0750
        # STORE's folder is set by geodeploy_fix_store_config; the default passes leave it out.
        local _store="${config_root}/components/geodineum-store"
        _gd_own_tree "${config_root}/components" gnode geodineum-bootstrap --anchor "$config_root" \
            --mindepth 1 --type d --prune-rel 'geodineum-store'
        _gd_mode_tree "${config_root}/components" 0750 --anchor "$config_root" \
            --mindepth 1 --type d --prune-rel 'geodineum-store'

        # Default gnode:geodineum 0640; the exceptions set below are excluded so the two never fight.
        _gd_own_tree "${config_root}/components" gnode geodineum --anchor "$config_root" --type f \
            --exclude-name 'receipt_signing.key' \
            --exclude-rel 'gCore/gcore.env' \
            --exclude-rel 'gTemplate/gtemplate.env' \
            --exclude-rel 'geodineum-comms/geodineum-comms.env' \
            --prune-rel 'geodineum-store'
        _gd_mode_tree "${config_root}/components" 0640 --anchor "$config_root" --type f \
            --exclude-name 'receipt_signing.key' --prune-rel 'geodineum-store'

        local _receipt_key="${config_root}/components/gnode-daemon/receipt_signing.key"
        if [[ -f "$_receipt_key" ]]; then
            _gd_own "$_receipt_key" gnode gnode
            _gd_mode "$_receipt_key" 0600
        fi

        :

        # PHP-readable envs: www-data reads them through geodineum-bootstrap.
        for php_env in \
            "${config_root}/components/gCore/gcore.env" \
            "${config_root}/components/gTemplate/gtemplate.env"; do
            if [[ -f "$php_env" ]]; then
                _gd_own "$php_env" root geodineum-bootstrap
                _gd_mode "$php_env" 0640
            fi
        done

        # COMMS runs outside geodineum, and its optional EnvironmentFile fails silently.
        _comms_env="${config_root}/components/geodineum-comms/geodineum-comms.env"
        if [[ -f "$_comms_env" ]] && getent group geodineum-comms >/dev/null 2>&1; then
            _gd_own "$_comms_env" root geodineum-comms
            _gd_mode "$_comms_env" 0640
        fi
        geodeploy_fix_store_config "$_store"
    fi

    # ── credentials/: o+x lets service users reach their own file; listing needs the group ──
    if [[ -d "${config_root}/credentials" ]]; then
        _gd_own "${config_root}/credentials" root geodineum-creds
        _gd_mode "${config_root}/credentials" 0751
    fi

    # ── dashboard/: the read-only dashboard token; install.sh provisions its content ──
    if getent group geodineum-dash >/dev/null 2>&1; then
        [[ -d "${config_root}/dashboard" ]] \
            || _gd_priv /usr/bin/install -d -m 0750 -o root -g geodineum-dash "${config_root}/dashboard" 2>/dev/null
    fi
    if [[ -d "${config_root}/dashboard" ]]; then
        _gd_own "${config_root}/dashboard" root geodineum-dash
        _gd_mode "${config_root}/dashboard" 0750
        if [[ -f "${config_root}/dashboard/geodineum-dashboard.txt" ]]; then
            _gd_own "${config_root}/dashboard/geodineum-dashboard.txt" gnode geodineum-dash
            _gd_mode "${config_root}/dashboard/geodineum-dashboard.txt" 0640
        else
            geodeploy_log "fix_config_perms: dashboard credential MISSING (${config_root}/dashboard/geodineum-dashboard.txt) — run provision_dashboard_acl (re-run install.sh) or wp-admin module pages will show 'credentials not found'"
        fi
    fi

    # ── sites/: the daemon writes, PHP reads ──
    if [[ -d "${config_root}/sites" && ! -L "${config_root}/sites" ]]; then
        _gd_own "${config_root}/sites" gnode www-data --anchor "$config_root"
        _gd_mode "${config_root}/sites" 0750 --anchor "$config_root"
        _gd_own_tree "${config_root}/sites" gnode www-data --anchor "$config_root" --mindepth 1
        _gd_mode_tree "${config_root}/sites" 0750 --anchor "$config_root" --mindepth 1 --type d
        _gd_mode_tree "${config_root}/sites" 0640 --anchor "$config_root" --type f
    fi

    # ── services/ ──
    if [[ -d "${config_root}/services" && ! -L "${config_root}/services" ]]; then
        _gd_own "${config_root}/services" gnode gnode --anchor "$config_root"
        _gd_mode "${config_root}/services" 0750 --anchor "$config_root"
        _gd_own_tree "${config_root}/services" gnode gnode --anchor "$config_root" --mindepth 1
        _gd_mode_tree "${config_root}/services" 0750 --anchor "$config_root" --mindepth 1 --type d
        _gd_mode_tree "${config_root}/services" 0640 --anchor "$config_root" --type f
    fi
}

# COMMS keeps its signing key in /var/lib (its unit cannot write /etc); owner-only.
geodeploy_fix_comms_signing_key() {
    local key="${1:-/var/lib/geodineum-comms/receipt_signing.key}"
    [[ -f "$key" ]] || return 0
    getent passwd geodineum-comms >/dev/null 2>&1 || return 0
    _gd_own "$key" geodineum-comms geodineum-comms
    _gd_mode "$key" 0600
    return 0
}

# Geodineum-BAK: root owns all of it (root runs its code), the backup timer runs its scripts as gnode and writes
# backups/; directories keep setgid as fix_perms sets it.
geodeploy_fix_bak_perms() {
    local bak="${1:-${GEODINEUM_ROOT}/Geodineum-BAK}"
    [[ -d "$bak" ]] || return 0
    # The WHOLE checkout, .git included. Root runs its code (sites-backup.service as root, deploy.sh
    # installs its units and logrotate config), and the sweep pulls a checkout as the owner of its
    # .git: asserting root on the top folder and scripts/ alone left .git with the deploy user after
    # an installer pass, so every cycle ran git as an account that cannot enter the folder ("cannot
    # change to .../Geodineum-BAK/: Permission denied") and .last-success was withheld for days.
    # backups/ and logs/ are data, the gnode timer's (geodeploy_fix_bak_dirs).
    _gd_own_tree "$bak" root gnode --lchown-symlinks --prune-rel backups --prune-rel logs
    _gd_mode "$bak" 2750
    # No group or other write on code root runs (the gnode group has login members).
    _gd_strip_group_write "$bak" --prune-rel backups --prune-rel logs
    if [[ -d "$bak/scripts" && ! -L "$bak/scripts" ]]; then
        _gd_mode_tree "$bak/scripts" 2750 --anchor "$bak" --type d --prune-name .git
        _gd_mode_tree "$bak/scripts" 0750 --anchor "$bak" --type f --include-name '*.sh' --prune-name .git
    fi
    if [[ -d "$bak/backups" && ! -L "$bak/backups" ]]; then
        _gd_own_tree "$bak/backups" gnode gnode --anchor "$bak"
        _gd_mode "$bak/backups" 2750 --anchor "$bak"
    fi
}

# Log subdirectories are owned by their writer; group geodineum reads across them.
geodeploy_fix_log_perms() {
    local log_root="${1:-${GEODINEUM_LOG_ROOT}}"

    [[ ! -d "$log_root" || -L "$log_root" ]] && return 0

    _gd_own "$log_root" root geodineum
    _gd_mode "$log_root" 2750

    for dir in gnode valkey; do
        _gd_own_tree "${log_root}/${dir}" gnode geodineum --anchor "$log_root"
    done

    _gd_own_tree "${log_root}/comms" geodineum-comms geodineum --anchor "$log_root"

    for dir in gcore apache wordpress themes; do
        _gd_own_tree "${log_root}/${dir}" www-data geodineum --anchor "$log_root"
    done

    # Only root writes the deploy log: a folder another account owns lets it point root's writes elsewhere.
    _gd_own_tree "${log_root}/deploy" root geodineum --anchor "$log_root"

    if declare -F geodeploy_fix_log_extras >/dev/null; then
        geodeploy_fix_log_extras "$log_root"
    fi

    # setgid carries the group to new log files.
    _gd_mode_tree "$log_root" 2750 --type d
    _gd_mode_tree "$log_root" 640 --type f
}

# =============================================================================
# Credential provisioning — called by `geodineum register`
# =============================================================================
# A credential file is readable by its runtime user only.
geodeploy_fix_credential() {
    local cred_file="$1"
    local runtime_user="$2"

    if [[ ! -f "$cred_file" ]]; then
        return 1
    fi

    _gd_own "$cred_file" "$runtime_user" "$runtime_user"
    _gd_mode "$cred_file" 600
}

# Changes together with gNode/scripts/onboard-service.sh; see CONTRACTS/permission-model.md.
geodeploy_fix_all_credentials() {
    local creds_dir="${1:-/etc/geodineum/credentials}"

    [[ ! -d "$creds_dir" ]] && return 0

    # 0751 as in install.sh: service users traverse to their own files without listing.
    _gd_own "$creds_dir" root geodineum-creds
    _gd_mode "$creds_dir" 0751

    for f in \
        "${creds_dir}/valkey_daemon.password" \
        "${creds_dir}/valkey.password" \
        "${creds_dir}/valkey_client.password"; do
        [[ -f "$f" ]] && geodeploy_fix_credential "$f" "gnode"
    done

    # Per-node and replica credentials stay readable by gnode + geodineum-creds (0640)
    # so both gnode-daemon and operator tools (bootstrap-loader, smoketest-node) work.
    for f in \
        "${creds_dir}/valkey_node.password" \
        "${creds_dir}/valkey_replica.password"; do
        if [[ -f "$f" ]]; then
            _gd_own "$f" gnode geodineum-creds
            _gd_mode "$f" 0640
        fi
    done

    # COMMS reads its credentials through its group but cannot rewrite them.
    for f in \
        "${creds_dir}/valkey_comms.password" \
        "${creds_dir}"/smtp_comms.*; do
        if [[ -f "$f" ]]; then
            _gd_own "$f" root geodineum-comms
            _gd_mode "$f" 0640
        fi
    done

    # Client creds follow their <cred>.owner sidecar (owner:group:mode); without one they are left alone.
    for f in "${creds_dir}"/valkey_client_*.password; do
        [[ -f "$f" ]] || continue
        local sidecar="${f}.owner" o="" g="" m=""
        [[ -f "$sidecar" ]] || continue
        IFS=: read -r o g m < "$sidecar"
        o="${o:-root}"; g="${g:-geodineum}"; m="${m:-640}"
        [[ "$o" == "www-data" ]] && o=root                 # never www-data-owned
        getent group "$g" >/dev/null 2>&1 || g=geodineum   # unknown group → safe
        _gd_own "$f" "$o" "$g"
        _gd_mode "$f" "$m"
        _gd_own "$sidecar" root geodineum-creds
        _gd_mode "$sidecar" 0644
    done

    for f in "${creds_dir}/.htaccess" "${creds_dir}/nginx-deny.conf"; do
        if [[ -f "$f" ]]; then
            _gd_own "$f" root www-data
            _gd_mode "$f" 640
        fi
    done
}

# =============================================================================
# Optional sibling extensions: ${GEODINEUM_EXTENSIONS_DIR:-${GEODINEUM_ROOT}/pro}/{gCore,gNode}/*
# =============================================================================
# A `pro/<type>/<name>` line in unmanaged-repos.conf holds a checkout back.
_gd_pro_unmanaged() {
    [[ -r "${GEODINEUM_ROOT}/unmanaged-repos.conf" ]] || return 1
    grep -qxE "[[:space:]]*${1}[[:space:]]*(#.*)?" "${GEODINEUM_ROOT}/unmanaged-repos.conf"
}

# An extension group limits access to optional extension libraries once that group exists.
_gd_pro_group() {
    local g="${GEODINEUM_EXTENSIONS_GROUP:-geodineum-ext}"
    if getent group "$g" >/dev/null 2>&1; then echo "$g"; else echo geodineum-code; fi
}

# The daemon rebuild marker: queued by gNode's own trigger or an extension's change, consumed by the gate.
_gd_gnode_pending() { echo "$(dirname "$GEODEPLOY_LOG")/.pro-gnode-rebuild-pending"; }

geodeploy_deploy_pro() {
    local pro_root="${GEODINEUM_EXTENSIONS_DIR:-${GEODINEUM_ROOT}/pro}"
    [[ -d "$pro_root" ]] || return 0

    local manifest="${pro_root}/manifest.yaml"
    local pending
    pending="$(_gd_gnode_pending)"
    local failed=0 php_changed=0 lua_changed=0
    local entries name branch remote comp_type pro_dir label changed local_rev remote_rev count

    if [[ -r "$manifest" ]]; then
        local abs_manifest
        abs_manifest="$(_gd_abspath "$manifest")"
        if entries=$(_gd_python3 -c "
import yaml, sys
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f) or {}
for e in d.get('pro', []):
    print('|'.join(str(e.get(k, dflt)) for k, dflt in (('name', ''), ('branch', 'main'), ('remote', ''), ('type', ''))))
" "$abs_manifest" 2>/dev/null); then
            while IFS='|' read -r name branch remote comp_type; do
                [[ -n "$name" && ( "$comp_type" == "gCore" || "$comp_type" == "gNode" ) ]] || continue
                pro_dir="${pro_root}/${comp_type}/${name}"
                label="pro/${comp_type}/${name}"
                if [[ -e "$pro_dir" ]] || _gd_pro_unmanaged "$label"; then continue; fi
                _GD_RUN_AS="$GEODEPLOY_DEPLOY_USER"
                if _geodeploy_git_net_with_auth "$_GD_RUN_AS" "$remote" clone --branch "$branch" "$remote" "$pro_dir" 2>> "$GEODEPLOY_LOG"; then
                    geodeploy_log "${label}: CLONE success"
                    if [[ "$comp_type" == "gNode" ]]; then
                        _gd_safe_fs own-tree "$pro_dir" ":gnode" --lchown-symlinks 2>/dev/null || true
                        : > "$pending"
                    else
                        _gd_safe_fs own-tree "$pro_dir" ":$(_gd_pro_group)" --lchown-symlinks 2>/dev/null || true
                    fi
                    _gd_safe_fs mode-tree "$pro_dir" "o-rwx,g-w" 2>/dev/null || true
                    if [[ "$comp_type" == "gCore" ]] && geodeploy_parse_descriptor "${pro_dir}/geodeploy.yaml" && [[ -n "$_GD_BUILD_TYPE$_GD_BUILD_CMD" ]]; then
                        geodeploy_action_build "$pro_dir" "$label" || failed=1
                        _gd_safe_fs own-tree "$pro_dir" ":$(_gd_pro_group)" --lchown-symlinks 2>/dev/null || true
                        _gd_safe_fs mode-tree "$pro_dir" "o-rwx,g-w" 2>/dev/null || true
                    fi
                else
                    geodeploy_log "${label}: ERROR clone-failed"
                    failed=1
                fi
            done <<< "$entries"
        else
            geodeploy_log "pro: ERROR manifest parse-failed (${manifest})"
            failed=1
        fi
    fi

    for pro_dir in "$pro_root"/gCore/*/ "$pro_root"/gNode/*/; do
        pro_dir="${pro_dir%/}"
        [[ -d "${pro_dir}/.git" && ! -L "$pro_dir" ]] || continue
        comp_type="$(basename "$(dirname "$pro_dir")")"
        label="pro/${comp_type}/$(basename "$pro_dir")"
        if _gd_pro_unmanaged "$label"; then continue; fi
        cd "$pro_dir" || { failed=1; continue; }
        _GD_RUN_AS="$(geodeploy_checkout_owner "$pro_dir")"

        branch=$(geodeploy_as_owner git rev-parse --abbrev-ref HEAD 2>/dev/null) || branch=""
        [[ -n "$branch" && "$branch" != "HEAD" ]] || branch="main"

        if ! geodeploy_fetch "$branch"; then
            geodeploy_log "${label}: ERROR fetch-failed"
            failed=1
            continue
        fi
        local pro_target
        pro_target="$(geodeploy_target_ref "$label" "$branch")"
        if [[ "$pro_target" != "origin/${branch}" ]]; then
            _geodeploy_git_fetch_with_auth origin --tags 2>> "$GEODEPLOY_LOG" || true
        fi
        geodeploy_has_changes "$branch" "$pro_target" || continue

        IFS='|' read -r local_rev remote_rev count <<< "$(geodeploy_get_revs "$branch" "$pro_target")"
        changed=$(geodeploy_get_changed "$branch" "$pro_target")
        geodeploy_handle_dirty discard "$label"
        if ! geodeploy_pull "$branch" "$pro_target" "$label"; then
            geodeploy_log "${label}: ERROR pull-failed"
            failed=1
            continue
        fi
        geodeploy_log "${label}: PULL ${local_rev}→${remote_rev} (${count} commits)"

        if [[ "$comp_type" == "gCore" ]]; then
            if grep -qE '\.php$' <<< "$changed"; then php_changed=1; fi
            if geodeploy_parse_descriptor "${pro_dir}/geodeploy.yaml"; then
                geodeploy_match_and_run "$pro_dir" "$label" "$changed"
                _gd_safe_fs own-tree "$pro_dir" ":$(_gd_pro_group)" --lchown-symlinks 2>/dev/null || true
                _gd_safe_fs mode-tree "$pro_dir" "o-rwx,g-w" 2>/dev/null || true
            fi
        else
            if grep -qE '^(functions/.*\.lua|extension\.yaml)$' <<< "$changed"; then lua_changed=1; fi
            if grep -qE '^(src/|extension\.(yaml|sig)$)' <<< "$changed"; then : > "$pending"; fi
        fi
    done

    if (( lua_changed )); then
        geodeploy_action_lua_reload "pro/gNode"
    fi
    if (( php_changed )); then
        geodeploy_action_opcache_clear "pro/gCore"
    fi
    return "$failed"
}

# The daemon binary carries the gNode checkout's group (a root build writes root:root, which gnode cannot run).
geodeploy_fix_daemon_binary() {
    local gnode_dir="${GEODINEUM_ROOT}/gNode"
    local bin="${gnode_dir}/daemon/target/release/gnode-daemon"
    [[ -f "$bin" && -d "$gnode_dir" ]] || return 0
    _gd_own "$bin" "$(stat -c %U "$bin")" "$(stat -c %G "$gnode_dir")"
    _gd_mode "$bin" 0750
    _gd_mode "$(dirname "$bin")" 2750
}

# Once per cycle, after the core repos and pro/ are pulled, on every host: the daemon is rebuilt only through
# geodeploy_pro_rebuild_daemon, whichever side queued it. gNode's own trigger used to build directly, without the
# extension check, without a retry once its commit was pulled, and with a restart even when the build failed.
geodeploy_gnode_rebuild_pending() {
    local pending rc=0
    pending="$(_gd_gnode_pending)"
    if [[ -f "$pending" ]]; then geodeploy_pro_rebuild_daemon "$pending" || rc=1; fi
    geodeploy_fix_daemon_binary
    return "$rc"
}

# The daemon build gate. build.rs refuses an unverified extension (the build fails), so verify with the running binary
# first: a rebuild that cannot pass is held with its reason, its inputs recorded, and retried when any of them moves.
geodeploy_pro_rebuild_daemon() {
    local pending="$1"
    local gnode_dir="${GEODINEUM_ROOT}/gNode"
    local bin="${gnode_dir}/daemon/target/release/gnode-daemon"
    local inputs ext bad=""

    inputs=$(for ext in "$gnode_dir" "${GEODINEUM_ROOT}"/pro/gNode/*/; do
        _geodeploy_git_as "$(geodeploy_checkout_owner "$ext")" -C "$ext" rev-parse HEAD 2>/dev/null || true
    done | sha256sum | cut -c1-16)
    _GD_RUN_AS="$(geodeploy_checkout_owner "$gnode_dir")"
    if [[ "$(cat "$pending" 2>/dev/null)" == "$inputs" ]]; then return 1; fi

    local -a exts=()
    for ext in "${GEODINEUM_ROOT}"/pro/gNode/*/; do [[ -f "${ext}extension.yaml" ]] && exts+=("${ext%/}"); done
    if (( ${#exts[@]} )) && [[ ! -x "$bin" ]]; then
        geodeploy_log "pro/gNode: ERROR rebuild held (no daemon binary to verify extensions with)"
        echo "$inputs" > "$pending"
        return 1
    fi
    for ext in "${exts[@]}"; do
        geodeploy_as_owner "$bin" verify-extension "$ext" >/dev/null 2>&1 || bad+=" $(basename "$ext")"
    done
    if [[ -n "$bad" ]]; then
        geodeploy_log "pro/gNode: ERROR rebuild held (signature verification failed:${bad}; a rebuild would drop them)"
        echo "$inputs" > "$pending"
        return 1
    fi

    if ! geodeploy_parse_descriptor "${gnode_dir}/geodeploy.yaml"; then
        geodeploy_log "pro/gNode: ERROR rebuild held (gNode descriptor unreadable)"
        echo "$inputs" > "$pending"
        return 1
    fi
    _GD_BUILD_CMD="${_GD_BUILD_CMD:-scripts/build.sh} --force"
    if ! geodeploy_action_build "$gnode_dir" "pro/gNode"; then
        echo "$inputs" > "$pending"
        return 1
    fi
    geodeploy_fix_binaries "$gnode_dir" "gNode"
    geodeploy_fix_gnode_dirs "$gnode_dir"
    geodeploy_action_restart "gNode" || return 1
    rm -f "$pending"
    geodeploy_announce_deployed "pro/gNode" "$inputs"
}

# =============================================================================
# Symlink management — ensure declared links exist after pull
# =============================================================================
# geodeploy.yaml `links: [{target: <abs path>, link: <repo-relative>}]`; runs on every deploy.
geodeploy_ensure_links() {
    local repo_dir="$1"
    local name="$2"
    local descriptor
    descriptor="$(_gd_abspath "${repo_dir}/geodeploy.yaml")"
    local owner
    owner="$(geodeploy_checkout_owner "$repo_dir")"

    [[ ! -f "$descriptor" ]] && return 0

    _gd_python3 -c "
import yaml, sys, json
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f) or {}
for link in d.get('links', []):
    t = link.get('target', '')
    l = link.get('link', '')
    if t and l:
        print(json.dumps({'target': t, 'link': l}))
" "$descriptor" 2>/dev/null | while read -r entry; do
        local target link link_path
        target=$(echo "$entry" | _gd_python3 -c "import json,sys;print(json.load(sys.stdin)['target'])")
        link=$(echo "$entry" | _gd_python3 -c "import json,sys;print(json.load(sys.stdin)['link'])")
        link_path="${repo_dir}/${link}"

        # The link stays inside the checkout and is made by its owner, never by root.
        if [[ "$link" == /* || "/${link}/" == */../* ]]; then
            geodeploy_log "${name}: WARN link ${link} leaves the checkout, skipping"
            continue
        fi

        if [[ ! -e "$target" ]]; then
            geodeploy_log "${name}: WARN link target missing: ${target}"
            continue
        fi

        if [[ -L "$link_path" ]]; then
            local current_target
            current_target=$(readlink -f "$link_path" 2>/dev/null)
            local expected_target
            expected_target=$(readlink -f "$target" 2>/dev/null)
            if [[ "$current_target" != "$expected_target" ]]; then
                geodeploy_run_as "$owner" ln -sfn "$target" "$link_path"
                geodeploy_log "${name}: LINK updated ${link} → ${target}"
            fi
        elif [[ ! -e "$link_path" ]]; then
            geodeploy_run_as "$owner" ln -sfn "$target" "$link_path"
            geodeploy_log "${name}: LINK created ${link} → ${target}"
        else
            geodeploy_log "${name}: WARN ${link} exists and is not a symlink, skipping"
        fi
    done
}

# =============================================================================
# Main deploy cycle for a single repo
# =============================================================================
geodeploy_repo() {
    local name="$1"
    local branch="$2"
    local repo_dir="${GEODINEUM_ROOT}/${name}"

    [[ ! -d "${repo_dir}/.git" ]] && return 0

    cd "$repo_dir" || return 1
    _GD_RUN_AS="$(geodeploy_checkout_owner "$repo_dir")"
    _GD_OWNER="$_GD_RUN_AS"

    geodeploy_as_owner git config core.fileMode false 2>/dev/null || true

    # Follow the checked-out branch; the configured one applies only to a detached HEAD.
    local current_branch
    current_branch=$(geodeploy_as_owner git rev-parse --abbrev-ref HEAD 2>/dev/null)
    if [[ -n "$current_branch" && "$current_branch" != "HEAD" ]]; then
        branch="$current_branch"
    fi

    geodeploy_fetch "$branch" || {
        geodeploy_log "${name}: ERROR fetch-failed"
        return 1
    }

    local target_ref
    target_ref="$(geodeploy_target_ref "$name" "$branch")"
    if [[ "$target_ref" != "origin/${branch}" ]]; then
        _geodeploy_git_fetch_with_auth origin --tags 2>> "$GEODEPLOY_LOG" || true
    fi

    if ! geodeploy_has_changes "$branch" "$target_ref"; then
        # No new commits, but ownership may have drifted; skip what other rules own on purpose.
        if [[ -f "${repo_dir}/geodeploy.yaml" ]]; then
            geodeploy_parse_descriptor "${repo_dir}/geodeploy.yaml" || true
        fi
        local _drifted
        _drifted="$(find "$repo_dir" -not -path '*/.git*' -not -path '*/target*' \
                -not -name '.htaccess' -not -name 'nginx-deny.conf' \
                -not -path "${repo_dir}/logs" -not -path "${repo_dir}/logs/*" \
                -not -path "${repo_dir}/backups" -not -path "${repo_dir}/backups/*" \
                -not -path "${repo_dir}/.gnode" -not -path "${repo_dir}/.gnode/*" \
                \( ! -group "$_GD_GROUP" -o ! -user "$_GD_OWNER" \) \
                -printf '%p (%u:%g)' -quit 2>/dev/null)"
        if [[ -n "$_drifted" ]]; then
            geodeploy_log "${name}: ownership drift detected (no new commits) — converging to ${_GD_OWNER}:${_GD_GROUP}; first offender: ${_drifted}"
            geodeploy_fix_perms "$repo_dir" "$_GD_OWNER" "$_GD_GROUP"
        fi
        return 0
    fi

    if [[ -f "${repo_dir}/geodeploy.yaml" ]]; then
        geodeploy_parse_descriptor "${repo_dir}/geodeploy.yaml"
    fi

    local pre_deploy_rev
    pre_deploy_rev=$(geodeploy_as_owner git rev-parse HEAD 2>/dev/null)
    IFS='|' read -r local_rev remote_rev count <<< "$(geodeploy_get_revs "$branch" "$target_ref")"

    geodeploy_handle_dirty "$_GD_DIRTY" "$name" || return 0

    local changed
    changed=$(geodeploy_get_changed "$branch" "$target_ref")

    if geodeploy_pull "$branch" "$target_ref" "$name"; then
        geodeploy_log "${name}: PULL ${local_rev}→${remote_rev} (${count} commits)"

        # The pull may have changed geodeploy.yaml itself.
        if [[ -f "${repo_dir}/geodeploy.yaml" ]]; then
            geodeploy_parse_descriptor "${repo_dir}/geodeploy.yaml" || true
        fi

        geodeploy_match_and_run "$repo_dir" "$name" "$changed"

        geodeploy_fix_perms "$repo_dir" "$_GD_OWNER" "$_GD_GROUP"
        geodeploy_fix_binaries "$repo_dir" "$name"

        geodeploy_ensure_links "$repo_dir" "$name"

        if [[ "$name" == "Geodineum-BAK" ]]; then
            geodeploy_fix_bak_dirs "$repo_dir"
        fi
        if [[ "$name" == "gNode" ]]; then
            geodeploy_fix_gnode_dirs "$repo_dir"
        fi
        if [[ "$name" == "Geodineum-COMMS" ]]; then
            geodeploy_fix_comms_dirs "$repo_dir"
        fi
        if [[ "$_GD_GROUP" == "geodineum-code" ]]; then
            geodeploy_ensure_code_members
        fi
        if declare -F geodeploy_fix_extras >/dev/null; then
            geodeploy_fix_extras "$name" "$repo_dir"
        fi

        # The queued restart runs only once ownership, modes and runtime dirs are settled.
        local _restarted=0 _restart_failed=0
        if [[ -n "${_GD_RESTART_QUEUED:-}" ]]; then
            if geodeploy_action_restart "$_GD_RESTART_QUEUED"; then _restarted=1; else _restart_failed=1; fi
            _GD_RESTART_QUEUED=""
        fi
        if (( (${_GD_BUILT:-0} || _restarted) && !${_GD_BUILD_FAILED:-0} && !_restart_failed )); then
            geodeploy_announce_deployed "$name" "$remote_rev"
        fi

        # Best-effort: publish the manifest to ValKey for `geodineum describe` and `geodineum logs`.
        # Only source from a root-owned Geodineum checkout when running as root.
        local _registry_lib="${GEODINEUM_ROOT}/Geodineum/lib/manifest-registry.sh"
        if [[ -f "${repo_dir}/geodeploy.yaml" && -r "$_registry_lib" && ! -L "$_registry_lib" ]]; then
            if [[ "${EUID:-$(id -u)}" -ne 0 ]] \
                    || { [[ "$(geodeploy_checkout_owner "${GEODINEUM_ROOT}/Geodineum")" == root ]] \
                         && [[ "$(_gd_owner_of "$_registry_lib")" == root ]]; }; then
                # shellcheck source=/dev/null
                source "$_registry_lib"
                manifest_publish_registry "${repo_dir}/geodeploy.yaml" 2>/dev/null || true
            else
                geodeploy_log "${name}: WARN skipped manifest_publish_registry (${_registry_lib} is not root-owned)"
            fi
        fi
    else
        geodeploy_log "${name}: ERROR pull-failed ${local_rev}→${remote_rev}"
        return 1
    fi
}

# =============================================================================
# Auto-deploy manifest discovery (auto.enabled: true)
# =============================================================================
# Discovers checkouts under <root> whose geodeploy.yaml declares `auto.enabled: true`
# (and not `unmanaged: true` or listed in unmanaged-repos.conf / skip list).
# Emits `name|branch` lines; never follows symlinked checkouts or manifests, and
# honors manifest_verify_signature when manifest signing is active.
geodeploy_discover_auto_repos() {
    local root="${1:-${GEODINEUM_ROOT:-/opt/geodineum}}"
    local skip_list="${2:-}"
    local unmanaged_file="${root}/unmanaged-repos.conf"
    local repo_dir name manifest parsed enabled unmanaged branch

    for repo_dir in "${root}"/*/; do
        repo_dir="${repo_dir%/}"
        [[ -d "$repo_dir" && ! -L "$repo_dir" ]] || continue
        [[ -d "${repo_dir}/.git" && ! -L "${repo_dir}/.git" ]] || continue
        manifest="${repo_dir}/geodeploy.yaml"
        [[ -f "$manifest" && ! -L "$manifest" && -r "$manifest" ]] || continue

        name="$(basename "$repo_dir")"
        if [[ -n "$skip_list" && "$skip_list" == *$'\n'"${name}"$'\n'* ]]; then
            continue
        fi
        if [[ -r "$unmanaged_file" ]] && grep -qxE "[[:space:]]*${name}[[:space:]]*(#.*)?" "$unmanaged_file" 2>/dev/null; then
            continue
        fi

        parsed="$(_gd_python3 -c '
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    d = yaml.safe_load(fh) or {}
if not isinstance(d, dict):
    sys.exit(0)
unmanaged = "true" if d.get("unmanaged") is True else "false"
auto = d.get("auto") or {}
enabled = "true" if isinstance(auto, dict) and auto.get("enabled") is True else "false"
branch = str(auto.get("branch") or "auto") if isinstance(auto, dict) else "auto"
if branch in ("", "null", "auto"):
    branch = "main"
print(f"{enabled}|{unmanaged}|{branch}")
' "$(_gd_abspath "$manifest")" 2>/dev/null)" || continue

        IFS='|' read -r enabled unmanaged branch <<< "$parsed"
        [[ "$enabled" == "true" && "$unmanaged" != "true" ]] || continue

        if declare -F manifest_verify_signature >/dev/null 2>&1; then
            if ! manifest_verify_signature "$manifest" 2>/dev/null; then
                geodeploy_log "${name}: WARN auto.enabled skipped (manifest signature check failed)"
                continue
            fi
        fi

        printf '%s|%s\n' "$name" "${branch:-main}"
    done
    return 0
}

# =============================================================================
# Post-deploy check: the web tree is still readable by Apache
# =============================================================================
# Logs only; never changes anything.
geodeploy_verify_web_readable() {
    local root="${1:-${GEODINEUM_ROOT:-/opt/geodineum}}"
    local repo drift dirs_no_x
    # Plus every component whose geodeploy.yaml uses group geodineum-code.
    local -a repos=(gCore gTemplate gCube gNode-Client) _wd _wn
    for _wd in "${root}"/*/; do
        _wn="$(basename "$_wd")"
        [[ " ${repos[*]} " == *" ${_wn} "* ]] && continue
        grep -qE 'group:[[:space:]]*geodineum-code' "${_wd}geodeploy.yaml" 2>/dev/null \
            && repos+=("$_wn")
    done
    for repo in "${repos[@]}"; do
        [[ -d "${root}/${repo}" ]] || continue
        drift=$(find "${root}/${repo}" -type f ! -group www-data ! -group geodineum-code ! -path '*/.git/*' 2>/dev/null | head -1)
        dirs_no_x=$(find "${root}/${repo}" -type d ! -perm -g+x ! -path '*/.git/*' 2>/dev/null | head -1)
        if [[ -n "$drift" ]]; then
            geodeploy_log "WEB-PERM WARNING: ${repo} has non-www-data group files (e.g. ${drift#${root}/}). Apache reads may fail intermittently — run: sudo ${root}/Geodineum/scripts/fix-permissions.sh"
        fi
        if [[ -n "$dirs_no_x" ]]; then
            geodeploy_log "WEB-PERM WARNING: ${repo} has non-traversable dir (e.g. ${dirs_no_x#${root}/}). Apache cannot reach files below it."
        fi
    done
}
