#!/bin/bash
# =============================================================================
# manifest-install.sh — run a geodeploy.yaml's install:, uninstall:,
# config.defaults NX-seeding, health_check, and transactional service_onboard
# =============================================================================
# Functions return 0/1 and never exit; outcomes are recorded under
# geodineum:registry:<name>. Every executed script passes manifest-trust.sh
# containment, symlink, and (when EUID == 0) root-ownership checks.
# =============================================================================

[[ -n "${_GEODINEUM_MANIFEST_INSTALL_SH:-}" ]] && return 0
_GEODINEUM_MANIFEST_INSTALL_SH=1

_mi_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
[[ -f "${_mi_lib_dir}/manifest-registry.sh" ]] && source "${_mi_lib_dir}/manifest-registry.sh"
# shellcheck source=/dev/null
[[ -f "${_mi_lib_dir}/manifest-trust.sh" ]] && source "${_mi_lib_dir}/manifest-trust.sh"
# shellcheck source=/dev/null
[[ -f "${_mi_lib_dir}/manifest-policy.sh" ]] && source "${_mi_lib_dir}/manifest-policy.sh"

if [[ -t 1 ]] && [[ -z "${MI_RED:-}" ]]; then
    MI_RED='\033[0;31m'; MI_GREEN='\033[0;32m'; MI_YELLOW='\033[1;33m'
    MI_CYAN='\033[0;36m'; MI_DIM='\033[2m'; MI_BOLD='\033[1m'; MI_NC='\033[0m'
else
    MI_RED=''; MI_GREEN=''; MI_YELLOW=''; MI_CYAN=''; MI_DIM=''; MI_BOLD=''; MI_NC=''
fi

_mi_log()    { echo -e "${MI_CYAN}[INFO]${MI_NC} $*"; }
_mi_ok()     { echo -e "${MI_GREEN}[OK]${MI_NC}   $*"; }
_mi_warn()   { echo -e "${MI_YELLOW}[WARN]${MI_NC} $*" >&2; }
_mi_fail()   { echo -e "${MI_RED}[FAIL]${MI_NC} $*" >&2; }
_mi_dry()    { echo -e "${MI_DIM}[DRY]${MI_NC}  $*"; }

# ---- YAML reader (yq with isolated python3 -I fallback) --------------------

_mi_yaml_query() {
    local m="$1" mode="$2" arg="${3:-}"
    [[ -f "$m" ]] || return 1
    local abs_m
    abs_m="$(readlink -f "$m")"
    (cd / && /usr/bin/python3 -I -c '
import sys, yaml
path, mode, arg = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh) or {}
if not isinstance(doc, dict):
    sys.exit(0)

def dig(obj, dotted, default=None):
    cur = obj
    for part in dotted.lstrip(".").split("."):
        if not part:
            continue
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return default
    return default if cur is None else cur

if mode == "scalar":
    v = dig(doc, arg, "")
    if isinstance(v, bool):
        print("true" if v else "false")
    else:
        print("" if v is None else str(v))
elif mode == "list":
    v = dig(doc, arg, [])
    if isinstance(v, list):
        for item in v:
            if item is not None:
                print(str(item))
elif mode == "steps":
    steps = dig(doc, arg, [])
    dflt_fail = "fatal" if arg.startswith(".install") else "warn"
    if isinstance(steps, list):
        for s in steps:
            if not isinstance(s, dict):
                continue
            name = str(s.get("name") or "")
            run = str(s.get("run") or "")
            on_fail = str(s.get("on_failure") or dflt_fail)
            req_sudo = "true" if s.get("requires_sudo") is True else "false"
            timeout_s = str(s.get("timeout_seconds") or 600)
            print("\x1f".join([name, run, on_fail, req_sudo, timeout_s]))
' "$abs_m" "$mode" "$arg" 2>/dev/null)
}

# ---- helpers ---------------------------------------------------------------

# Manifest path for a name: registry, then /opt/geodineum/<name>, then ./services/<name>.
_mi_find_manifest() {
    local name="$1"
    local root="${GEODINEUM_ROOT:-/opt/geodineum}"
    local candidate

    if declare -F manifest_get_field >/dev/null 2>&1; then
        candidate=$(manifest_get_field "$name" "manifest_path" 2>/dev/null)
        [[ -n "$candidate" && -f "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    fi
    candidate="${root}/${name}/geodeploy.yaml"
    [[ -f "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    candidate="./services/${name}/geodeploy.yaml"
    [[ -f "$candidate" ]] && { printf '%s' "$candidate"; return 0; }

    return 1
}

# Accept a manifest path or a name.
_mi_resolve_manifest() {
    local arg="$1"
    if [[ -f "$arg" ]]; then
        printf '%s' "$arg"
        return 0
    fi
    _mi_find_manifest "$arg"
}

# Read .name from a manifest (fallback: dirname).
_mi_manifest_name() {
    local m="$1"
    local n
    n=$(_mi_yaml_query "$m" scalar ".name")
    [[ -n "$n" && "$n" != "null" ]] && { printf '%s' "$n"; return 0; }
    basename "$(dirname "$m")"
}

# Returns 0 ok, 1 failed with on_failure=fatal, 2 failed with warn or skip.
# Usage: _mi_run_step <manifest-dir> <name> <run> <on_failure> <requires_sudo> <timeout_seconds> <dry_run>
_mi_run_step() {
    local mdir="$1" name="$2" run="$3" on_failure="$4" requires_sudo="$5"
    local timeout_s="$6" dry_run="$7"

    if [[ ! "$timeout_s" =~ ^[0-9]+$ || "$timeout_s" -lt 1 || "$timeout_s" -gt 3600 ]]; then
        _mi_fail "[$name] invalid timeout_seconds: ${timeout_s}"
        return 1
    fi

    local script
    if ! script="$(manifest_check_exec_trust "$mdir" "$run" "$name")"; then
        _mi_fail "[$name] step refused by trust gate: ${run}"
        [[ "$on_failure" == "fatal" ]] && return 1 || return 2
    fi

    if [[ ! -x "$script" ]]; then
        _mi_warn "[$name] script not executable, attempting with bash: ${script}"
    fi

    if [[ "$requires_sudo" == "true" ]]; then
        if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
            _mi_fail "[$name] requires_sudo: true but caller is not root"
            [[ "$on_failure" == "fatal" ]] && return 1 || return 2
        fi
    fi

    if [[ "$dry_run" == "true" ]]; then
        _mi_dry "[$name] would run: ${script} (timeout=${timeout_s}s, on_failure=${on_failure})"
        return 0
    fi

    _mi_log "[$name] running ${run} (timeout=${timeout_s}s)"
    local t0 t1 rc
    t0=$(date +%s 2>/dev/null || echo 0)

    if [[ -x "$script" ]]; then
        timeout --preserve-status "$timeout_s" "$script" 2>&1
        rc=$?
    else
        timeout --preserve-status "$timeout_s" bash "$script" 2>&1
        rc=$?
    fi

    t1=$(date +%s 2>/dev/null || echo 0)
    local elapsed=$((t1 - t0))

    if [[ $rc -eq 0 ]]; then
        _mi_ok "[$name] completed in ${elapsed}s"
        return 0
    fi

    if [[ $rc -eq 124 ]]; then
        _mi_fail "[$name] TIMEOUT after ${timeout_s}s"
    else
        _mi_fail "[$name] exit=${rc} (after ${elapsed}s)"
    fi

    case "$on_failure" in
        fatal) return 1 ;;
        warn)  _mi_warn "[$name] on_failure=warn — continuing"; return 2 ;;
        skip)  return 2 ;;
        *)     _mi_warn "[$name] unknown on_failure='${on_failure}', treating as fatal"; return 1 ;;
    esac
}

# Per-service flock on FD 200 in an owner-verified 0700 directory (no eval, no shared /tmp squat).
_mi_lock() {
    local raw_name="$1"
    local safe_name="${raw_name//[^A-Za-z0-9_.-]/_}"
    [[ -n "$safe_name" ]] || safe_name="service"

    local lockdir
    if [[ -d /var/lock && -w /var/lock ]]; then
        lockdir="/var/lock/geodineum"
    else
        lockdir="/tmp/geodineum-locks-$(id -u)"
    fi

    if [[ -L "$lockdir" ]]; then
        _mi_fail "refusing symlinked lock directory: ${lockdir}"
        return 1
    fi
    if [[ ! -d "$lockdir" ]]; then
        mkdir -m 0700 -p "$lockdir" 2>/dev/null || {
            _mi_warn "could not create lockdir ${lockdir} — running without lock"
            MI_LOCK_FD=""
            return 0
        }
    fi
    if [[ ! -O "$lockdir" || -L "$lockdir" ]]; then
        _mi_fail "lock directory ${lockdir} is not owned by current user"
        return 1
    fi

    local lockfile="${lockdir}/${safe_name}.lock"
    if [[ -L "$lockfile" ]]; then
        _mi_fail "refusing symlinked lockfile: ${lockfile}"
        return 1
    fi

    if ! exec 200>"$lockfile" 2>/dev/null; then
        _mi_warn "could not open lockfile $lockfile — running without lock"
        MI_LOCK_FD=""
        return 0
    fi
    if ! flock -n 200; then
        _mi_fail "another install/uninstall for '${raw_name}' is in progress (lock $lockfile)"
        exec 200>&-
        return 1
    fi
    MI_LOCK_FD=200
    return 0
}

_mi_unlock() {
    [[ -n "${MI_LOCK_FD:-}" ]] && exec 200>&- 2>/dev/null
    MI_LOCK_FD=""
}

_mi_audit() {
    local name="$1"; shift
    declare -F manifest_get_field >/dev/null 2>&1 || return 0
    declare -F _manifest_valkey_cli >/dev/null 2>&1 || return 0
    _manifest_valkey_cli HSET "geodineum:registry:${name}" "$@" >/dev/null 2>&1 || true
}

# ---- public API: config.defaults NX-seeding --------------------------------

# Seed a manifest's `config.defaults` (JSON or YAML map) into ValKey using
# strict NX semantics (`SET <key> <val> NX`), so existing operator-customized
# values are NEVER overwritten.
# Usage: service_seed_config_defaults <manifest> [site_id]
service_seed_config_defaults() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }
    local site_id="${2:-${MI_SITE_ID:-default}}"
    local name mdir defaults_rel keyspace
    name=$(_mi_manifest_name "$m")
    mdir=$(dirname "$m")

    defaults_rel=$(_mi_yaml_query "$m" scalar ".config.defaults")
    [[ -n "$defaults_rel" && "$defaults_rel" != "null" ]] || return 0

    local defaults_file
    if ! defaults_file="$(manifest_safe_child_path "$mdir" "$defaults_rel")"; then
        _mi_fail "[${name}] config.defaults path refused: ${defaults_rel}"
        return 1
    fi

    keyspace=$(_mi_yaml_query "$m" scalar ".config.keyspace")
    [[ -n "$keyspace" && "$keyspace" != "null" ]] || keyspace="{site_id}:${name}:config:*"
    keyspace="${keyspace//\{site_id\}/${site_id}}"
    keyspace="${keyspace//\{service\}/${name}}"
    local prefix="${keyspace%\*}"
    [[ "$prefix" == *: ]] || prefix="${prefix}:"

    local pairs
    if ! pairs="$( (cd / && /usr/bin/python3 -I -c '
import json, sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh)
if doc is None:
    sys.exit(0)
if not isinstance(doc, dict):
    sys.stderr.write("config.defaults must be a key-value mapping\n")
    sys.exit(1)

def flatten(obj, pfx=""):
    for k, v in obj.items():
        ks = str(k)
        full = f"{pfx}:{ks}" if pfx else ks
        if isinstance(v, dict):
            flatten(v, full)
        elif isinstance(v, bool):
            print(f"{full}\x1f" + ("true" if v else "false"))
        elif isinstance(v, (list, tuple)):
            print(f"{full}\x1f" + json.dumps(v))
        elif v is None:
            print(f"{full}\x1f")
        else:
            print(f"{full}\x1f{v}")

flatten(doc)
' "$defaults_file") )"; then
        _mi_fail "[${name}] failed to parse config.defaults: ${defaults_file}"
        return 1
    fi

    [[ -n "$pairs" ]] || return 0

    local k v full_key seeded=0 skipped=0
    while IFS=$'\x1f' read -r k v; do
        [[ -n "$k" ]] || continue
        full_key="${prefix}${k}"
        if [[ "${MI_DRY_RUN:-false}" == "true" ]]; then
            _mi_dry "[${name}] would SET NX ${full_key} = ${v}"
            seeded=$((seeded + 1))
            continue
        fi
        if declare -F _manifest_valkey_cli >/dev/null 2>&1; then
            local res
            res="$(_manifest_valkey_cli SET "$full_key" "$v" NX 2>/dev/null || echo "__ERR__")"
            if [[ "$res" == "OK" ]]; then
                seeded=$((seeded + 1))
            elif [[ "$res" == "__ERR__" ]]; then
                _mi_warn "[${name}] ValKey unreachable while NX-seeding ${full_key}"
                return 0
            else
                skipped=$((skipped + 1))
            fi
        else
            _mi_warn "[${name}] manifest-registry.sh unavailable — skipping config.defaults NX-seed"
            return 0
        fi
    done <<< "$pairs"

    if [[ "${MI_DRY_RUN:-false}" == "true" ]]; then
        _mi_dry "[${name}] config.defaults dry-run: ${seeded} key(s) under ${prefix}*"
    else
        _mi_ok "[${name}] config.defaults NX-seeded: ${seeded} set, ${skipped} already present"
    fi
    return 0
}

# ---- public API: prerequisites ---------------------------------------------

# Usage: service_check_prerequisites <manifest>; warns per missing item.
service_check_prerequisites() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }

    local name; name=$(_mi_manifest_name "$m")
    local missing=0

    local cmd pkg ext
    while IFS= read -r cmd; do
        [[ -z "$cmd" || "$cmd" == "null" ]] && continue
        if ! command -v "$cmd" >/dev/null 2>&1; then
            _mi_warn "[${name}] missing command on PATH: $cmd"
            missing=$((missing + 1))
        fi
    done < <(_mi_yaml_query "$m" list ".install.prerequisites.commands")

    while IFS= read -r pkg; do
        [[ -z "$pkg" || "$pkg" == "null" ]] && continue
        if command -v dpkg >/dev/null 2>&1; then
            if ! dpkg -s "$pkg" >/dev/null 2>&1; then
                _mi_warn "[${name}] apt package not installed: $pkg"
                missing=$((missing + 1))
            fi
        fi
    done < <(_mi_yaml_query "$m" list ".install.prerequisites.apt")

    if command -v php >/dev/null 2>&1; then
        local php_loaded
        php_loaded=$(php -m 2>/dev/null | tr '[:upper:]' '[:lower:]')
        while IFS= read -r ext; do
            [[ -z "$ext" || "$ext" == "null" ]] && continue
            if ! printf '%s\n' "$php_loaded" | grep -cxF "$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')" >/dev/null; then
                _mi_warn "[${name}] PHP extension not loaded: $ext"
                missing=$((missing + 1))
            fi
        done < <(_mi_yaml_query "$m" list ".install.prerequisites.php_ext")
    fi

    if [[ $missing -eq 0 ]]; then
        _mi_ok "[${name}] prerequisites met"
        return 0
    fi
    _mi_fail "[${name}] $missing prerequisite(s) missing"
    return 1
}

# ---- public API: install ---------------------------------------------------

# Usage: service_install <manifest>; honours MI_DRY_RUN, MI_SKIP_PREREQ, MI_SKIP_HEALTH, MI_SITE_ID.
service_install() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }

    if declare -F manifest_verify_signature >/dev/null 2>&1; then
        manifest_verify_signature "$m" || return 1
    fi

    local name mdir
    name=$(_mi_manifest_name "$m")
    mdir=$(dirname "$m")

    _mi_log "${MI_BOLD}Installing service:${MI_NC} $name"
    _mi_log "${MI_DIM}manifest: ${m}${MI_NC}"

    _mi_lock "$name" || return 1
    trap '_mi_unlock' RETURN

    if [[ "${MI_SKIP_PREREQ:-false}" != "true" ]]; then
        if ! service_check_prerequisites "$m"; then
            _mi_fail "[${name}] prerequisites not met — aborting (use MI_SKIP_PREREQ=true to bypass)"
            _mi_audit "$name" install:last_run_at "$(date -Iseconds)" install:last_run_ok "false" install:last_run_reason "prerequisites-not-met"
            return 1
        fi
    fi

    local -a steps=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && steps+=("$line")
    done < <(_mi_yaml_query "$m" steps ".install.steps")

    if (( ${#steps[@]} == 0 )); then
        _mi_log "[${name}] no install.steps — convention default no-op"
    fi

    local passed=0 warned=0
    local sname srun son_failure srequires_sudo stimeout
    for line in "${steps[@]}"; do
        IFS=$'\x1f' read -r sname srun son_failure srequires_sudo stimeout <<< "$line"
        _mi_run_step "$mdir" "$sname" "$srun" "$son_failure" "$srequires_sudo" "$stimeout" \
                     "${MI_DRY_RUN:-false}"
        case $? in
            0) passed=$((passed + 1)) ;;
            1) _mi_fail "[${name}] install aborted at step '$sname'"
               _mi_audit "$name" install:last_run_at "$(date -Iseconds)" install:last_run_ok "false" install:last_run_reason "fatal-step-$sname"
               return 1 ;;
            2) warned=$((warned + 1)) ;;
        esac
    done

    # NX-seed declared config.defaults (never overwrites existing operator values)
    service_seed_config_defaults "$m" "${MI_SITE_ID:-default}" || {
        _mi_fail "[${name}] config.defaults seeding failed"
        return 1
    }

    local health_ok="skipped" health_reason=""
    local health_check
    health_check=$(_mi_yaml_query "$m" scalar ".install.health_check")
    if [[ -n "$health_check" && "$health_check" != "null" && "${MI_SKIP_HEALTH:-false}" != "true" ]]; then
        local hscript
        if ! hscript="$(manifest_check_exec_trust "$mdir" "$health_check" "${name}:health_check")"; then
            _mi_warn "[${name}] health_check refused by trust gate: ${health_check}"
            health_ok="false"; health_reason="trust-denied"
        elif [[ "${MI_DRY_RUN:-false}" == "true" ]]; then
            _mi_dry "[${name}] would run health_check: ${hscript}"
            health_ok="dry-run"
        else
            _mi_log "[${name}] running health_check: ${health_check}"
            local hrc=0
            if [[ -x "$hscript" ]]; then
                "$hscript" || hrc=$?
            else
                bash "$hscript" || hrc=$?
            fi
            if [[ $hrc -eq 0 ]]; then
                _mi_ok "[${name}] health_check OK"; health_ok="true"
            else
                _mi_warn "[${name}] health_check exit=$hrc"; health_ok="false"; health_reason="exit-$hrc"
            fi
        fi
        _mi_audit "$name" health:last_check_at "$(date -Iseconds)" health:last_ok "$health_ok" health:last_reason "$health_reason"
    fi

    _mi_audit "$name" install:last_run_at "$(date -Iseconds)" install:last_run_ok "true" install:last_run_reason "ok"
    _mi_ok "${MI_BOLD}[${name}] install complete${MI_NC} (steps: ${passed} ok, ${warned} warned, health: ${health_ok})"
    return 0
}

# ---- public API: uninstall ------------------------------------------------

# Usage: service_uninstall <manifest>; honours MI_DRY_RUN, MI_KEEP_DATA.
service_uninstall() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }

    if declare -F manifest_verify_signature >/dev/null 2>&1; then
        manifest_verify_signature "$m" || return 1
    fi

    local name mdir
    name=$(_mi_manifest_name "$m")
    mdir=$(dirname "$m")

    _mi_log "${MI_BOLD}Uninstalling service:${MI_NC} $name"
    _mi_log "${MI_DIM}manifest: ${m}${MI_NC}"
    [[ "${MI_KEEP_DATA:-false}" == "true" ]] && _mi_log "${MI_YELLOW}--keep-data${MI_NC} (preserve_on_keep_data paths will NOT be removed)"

    _mi_lock "$name" || return 1
    trap '_mi_unlock' RETURN

    local -a steps=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && steps+=("$line")
    done < <(_mi_yaml_query "$m" steps ".uninstall.steps")

    if (( ${#steps[@]} == 0 )); then
        _mi_log "[${name}] no uninstall.steps — nothing to run"
    fi

    local passed=0 warned=0
    local sname srun son_failure srequires_sudo stimeout
    for line in "${steps[@]}"; do
        IFS=$'\x1f' read -r sname srun son_failure srequires_sudo stimeout <<< "$line"
        _mi_run_step "$mdir" "$sname" "$srun" "$son_failure" "$srequires_sudo" "$stimeout" \
                     "${MI_DRY_RUN:-false}"
        case $? in
            0) passed=$((passed + 1)) ;;
            1) _mi_fail "[${name}] uninstall aborted at step '$sname'"; return 1 ;;
            2) warned=$((warned + 1)) ;;
        esac
    done

    if [[ "${MI_KEEP_DATA:-false}" == "true" ]]; then
        local preserved
        preserved=$(_mi_yaml_query "$m" list ".uninstall.preserve_on_keep_data")
        if [[ -n "$preserved" ]]; then
            _mi_log "[${name}] preserved on --keep-data:"
            printf '%s\n' "$preserved" | sed 's/^/    /'
        fi
    fi

    if [[ "${MI_DRY_RUN:-false}" != "true" ]] && declare -F manifest_drop_registry >/dev/null 2>&1; then
        manifest_drop_registry "$name"
    fi

    _mi_ok "${MI_BOLD}[${name}] uninstall complete${MI_NC} (steps: ${passed} ok, ${warned} warned)"
    return 0
}

# ---- public API: health ---------------------------------------------------

# Usage: service_health <manifest>
service_health() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }
    local name; name=$(_mi_manifest_name "$m")
    local mdir; mdir=$(dirname "$m")

    local health_check
    health_check=$(_mi_yaml_query "$m" scalar ".install.health_check")
    if [[ -z "$health_check" || "$health_check" == "null" ]]; then
        _mi_log "[${name}] no health_check declared"
        return 0
    fi

    local hscript
    if ! hscript="$(manifest_check_exec_trust "$mdir" "$health_check" "${name}:health_check")"; then
        _mi_fail "[${name}] health_check refused by trust gate: ${health_check}"
        _mi_audit "$name" health:last_check_at "$(date -Iseconds)" health:last_ok "false" health:last_reason "trust-denied"
        return 1
    fi

    _mi_log "[${name}] running health_check: ${health_check}"
    local rc=0
    if [[ -x "$hscript" ]]; then
        "$hscript" || rc=$?
    else
        bash "$hscript" || rc=$?
    fi

    if [[ $rc -eq 0 ]]; then
        _mi_ok "[${name}] healthy"
        _mi_audit "$name" health:last_check_at "$(date -Iseconds)" health:last_ok "true" health:last_reason ""
        return 0
    fi
    _mi_fail "[${name}] health_check exit=$rc"
    _mi_audit "$name" health:last_check_at "$(date -Iseconds)" health:last_ok "false" health:last_reason "exit-$rc"
    return 1
}

# ---- public API: transactional onboard ------------------------------------

# Validate schema + trust/signature + ACL namespace policy BEFORE mutating,
# then run service_install (prereqs + steps + config.defaults NX-seed + health)
# and publish to the manifest registry. Optional MI_ROLLBACK_ON_FAIL=true runs
# service_uninstall if installation aborts.
# Usage: service_onboard <manifest> [site_id]
service_onboard() {
    local m
    m=$(_mi_resolve_manifest "$1") || { _mi_fail "manifest not found: $1"; return 1; }
    local name; name=$(_mi_manifest_name "$m")
    local site_id="${2:-${MI_SITE_ID:-$name}}"
    local repo_root
    repo_root="$(cd "${_mi_lib_dir}/.." && pwd)"

    _mi_log "${MI_BOLD}[${name}] Onboarding pipeline${MI_NC} (site=${site_id}, dry_run=${MI_DRY_RUN:-false})"

    # 1. Schema validation (fail fast before any mutation)
    if [[ -x "${repo_root}/geodineum" ]]; then
        if ! GEODINEUM_NO_BANNER=1 "${repo_root}/geodineum" validate "$m" >/dev/null 2>&1; then
            _mi_fail "[${name}] schema validation failed — aborting onboard"
            GEODINEUM_NO_BANNER=1 "${repo_root}/geodineum" validate "$m" >&2 || true
            return 1
        fi
        _mi_ok "[${name}] schema valid"
    fi

    # 2. Manifest signature check (when signing policy is active)
    if declare -F manifest_verify_signature >/dev/null 2>&1; then
        manifest_verify_signature "$m" || return 1
        _mi_ok "[${name}] manifest signature/trust verified"
    fi

    # 3. ValKey ACL namespace policy gate
    if [[ "${MI_SKIP_POLICY:-false}" != "true" ]] && declare -F policy_compose_key_grants >/dev/null 2>&1; then
        local eco
        eco="$(policy_manifest_constellation "$m")"
        if ! policy_compose_key_grants "$m" "$site_id" "$name" "$eco" >/dev/null; then
            _mi_fail "[${name}] ACL key policy violation — aborting onboard"
            return 1
        fi
        if ! policy_compose_channel_grants "$m" "$site_id" "$name" "$eco" >/dev/null; then
            _mi_fail "[${name}] ACL channel policy violation — aborting onboard"
            return 1
        fi
        _mi_ok "[${name}] ACL namespace policy passed (ecosystem=${eco})"
    fi

    # 4. Lifecycle install + config.defaults NX-seed + health_check
    if ! MI_SITE_ID="$site_id" service_install "$m"; then
        if [[ "${MI_ROLLBACK_ON_FAIL:-false}" == "true" && "${MI_DRY_RUN:-false}" != "true" ]]; then
            _mi_warn "[${name}] rolling back via uninstall.steps"
            service_uninstall "$m" || true
        fi
        return 1
    fi

    # 5. Registry publish (best effort; skipped in dry-run)
    if [[ "${MI_DRY_RUN:-false}" != "true" ]] && declare -F manifest_publish_registry >/dev/null 2>&1; then
        manifest_publish_registry "$m" 2>/dev/null || true
    fi

    _mi_ok "${MI_BOLD}[${name}] onboard complete${MI_NC}"
    return 0
}
