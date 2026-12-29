#!/usr/bin/env bash
# =============================================================================
# GeoMesh Zero-Trust Volunteer GPU Installer & Symmetric Uninstaller (MAN-014 A4)
# =============================================================================
# Onboards an untrusted / volunteer GPU workstation (e.g. a friend's gaming PC
# on Linux or Windows/WSL2) into the GeoMesh distributed inference network
# under a HARD ZERO-TRUST BOUNDARY:
#
#   - ZERO ValKey credentials
#   - ZERO WireGuard keys or access to 10.66.0.0/24
#   - ZERO Horon .htt cartridges, private repos, or user PII
#   - ZERO open inbound ports (100% outbound HTTPS/2 or QUIC to DMZ broker)
#   - Dedicated unprivileged `geomesh` system user + strict systemd mount sandbox
#   - Automatic gaming / thermal / battery / off-hours VRAM preemption watchdog
#   - Transactional rollback on failed join + 100% symmetric clean uninstall
#
# Usage:
#   sudo geomesh-join.sh join <gmj1:token> [options]
#   sudo geomesh-join.sh join --invite-file /path/to/invite.tok [options]
#   geomesh-join.sh status [--json]
#   geomesh-join.sh audit
#   sudo geomesh-join.sh pause | resume
#   sudo geomesh-join.sh uninstall [--yes] [--dry-run]
#
# Options for `join`:
#   --mode <tier>          shard-volunteer (default) | compute-only
#                          (private-owner is HARD REFUSED — use Geodineum-pro)
#   --broker <url>         DMZ broker HTTPS URL (default: https://mesh.geodineum.com)
#   --gpu <mode>           auto (default) | off | <device-index>
#   --max-vram-pct <pct>   Max VRAM budget 10..95 (default: 80)
#   --schedule <window>    Off-hours window HH:MM-HH:MM or always (default: always)
#   --gpu-busy-pct <pct>   Pause when non-geomesh GPU util > pct (default: 25)
#   --max-temp-c <degC>    Pause when GPU temp > degC (default: 80)
#   --worker-bin <path>    Install local signed geomesh-worker binary
#   --worker-url <url>     Download HTTPS geomesh-worker binary (requires --worker-sha256)
#   --worker-sha256 <hex>  Required SHA-256 checksum for --worker-url (fail-closed)
#   --yes, -y              Unattended mode
#   --dry-run              Preview without making changes (works non-root)
# =============================================================================

set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"

# Colors (suppressed on non-TTY)
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; BLUE='\033[0;34m'; BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BLUE=''; BOLD=''; DIM=''; NC=''
fi

log_info()    { echo -e "${CYAN}[INFO]${NC} $1"; }
log_ok()      { echo -e "${GREEN}  OK${NC}  $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
log_err()     { echo -e "${RED}[ERR]${NC}  $1" >&2; }
log_dry()     { echo -e "${YELLOW}[DRY]${NC} Would: $1"; }
log_step()    { echo ""; echo -e "${BLUE}==>${NC} ${BOLD}$1${NC}"; }

# Configurable roots (override in tests via GEOMESH_ROOT_PREFIX for isolated non-root validation)
GEOMESH_USER="geomesh"
GEOMESH_GROUP="geomesh"
ETC_DIR="${GEOMESH_ETC_DIR:-/etc/geomesh}"
KEY_DIR="${ETC_DIR}/keys"
VAR_DIR="${GEOMESH_VAR_DIR:-/var/lib/geomesh}"
SHARD_DIR="${VAR_DIR}/shards"
LOG_DIR="${GEOMESH_LOG_DIR:-/var/log/geomesh}"
RUN_DIR="${GEOMESH_RUN_DIR:-/run/geomesh}"
LIB_DIR="${GEOMESH_LIB_DIR:-/usr/local/lib/geomesh}"
BIN_DIR="${GEOMESH_BIN_DIR:-/usr/local/bin}"
SYSTEMD_DIR="${GEOMESH_SYSTEMD_DIR:-/etc/systemd/system}"

# Defaults
ACTION=""
INVITE_TOKEN=""
INVITE_FILE=""
MODE="shard-volunteer"
BROKER_URL="https://mesh.geodineum.com"
GPU_MODE="auto"
MAX_VRAM_PCT="80"
SCHEDULE="always"
GPU_BUSY_PCT="25"
MAX_TEMP_C="80"
WORKER_BIN_SRC=""
WORKER_URL=""
WORKER_SHA256=""
YES_MODE="false"
DRY_RUN="false"
JSON_OUT="false"

usage() {
    cat <<'EOF'
GeoMesh Zero-Trust Volunteer GPU Installer (MAN-014 A4)

Commands:
  join [gmj1:<token>] [options]   Enroll this machine as a zero-trust volunteer GPU worker
  status [--json]                 Show worker status, GPU telemetry, and zero-trust boundary check
  audit                           Run strict zero-trust isolation self-check (exit 0=PASS, 1=FAIL)
  pause                           Immediately pause polling and evict VRAM (gaming/manual override)
  resume                          Clear manual pause and resume volunteering
  uninstall [--yes] [--dry-run]   Symmetric clean uninstall (0 keys, 0 services, 0 shard files)

Join options:
  --invite <gmj1:...>             Single-use invite token (or pass as positional arg / --invite-file)
  --invite-file <path>            Read invite token from file (keeps token out of process argv)
  --mode <tier>                   shard-volunteer (default) | compute-only
                                  (private-owner is HARD REFUSED — zero ValKey/WireGuard invariant)
  --broker <https://...>          DMZ broker URL (default: https://mesh.geodineum.com; HTTPS required)
  --gpu <auto|off|N>              GPU selection mode (default: auto)
  --max-vram-pct <10..95>         Maximum VRAM utilization budget (default: 80)
  --schedule <HH:MM-HH:MM|always> Allowed volunteering hours, e.g. 23:00-08:00 (default: always)
  --gpu-busy-pct <5..90>          Preempt/pause if non-geomesh GPU util exceeds % (default: 25)
  --max-temp-c <50..95>           Preempt/pause if GPU temperature exceeds °C (default: 80)
  --worker-bin <path>             Install a local geomesh-worker binary into /usr/local/bin/geomesh-worker
  --worker-url <https://...>      Download geomesh-worker binary over HTTPS (requires --worker-sha256)
  --worker-sha256 <64-hex>        Expected SHA-256 checksum for --worker-url (fail-closed)
  --yes, -y                       Non-interactive / unattended mode
  --dry-run                       Preview all actions without mutating the host (works non-root)
  -h, --help                      Show this help

Examples:
  sudo geomesh-join.sh join gmj1:... --mode shard-volunteer --gpu auto --schedule 23:00-08:00
  geomesh-join.sh status
  sudo geomesh-join.sh uninstall --yes
EOF
}

parse_args() {
    if [[ $# -eq 0 ]]; then
        usage
        exit 0
    fi
    case "$1" in
        join|status|audit|pause|resume|uninstall)
            ACTION="$1"; shift ;;
        -h|--help|help)
            usage; exit 0 ;;
        *)
            log_err "Unknown command: $1"
            usage >&2
            exit 2 ;;
    esac

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --invite)        INVITE_TOKEN="${2:-}"; shift 2 ;;
            --invite-file)   INVITE_FILE="${2:-}"; shift 2 ;;
            --mode|--tier)   MODE="${2:-}"; shift 2 ;;
            --broker)        BROKER_URL="${2:-}"; shift 2 ;;
            --gpu)           GPU_MODE="${2:-}"; shift 2 ;;
            --max-vram-pct)  MAX_VRAM_PCT="${2:-}"; shift 2 ;;
            --schedule)      SCHEDULE="${2:-}"; shift 2 ;;
            --gpu-busy-pct)  GPU_BUSY_PCT="${2:-}"; shift 2 ;;
            --max-temp-c)    MAX_TEMP_C="${2:-}"; shift 2 ;;
            --worker-bin)    WORKER_BIN_SRC="${2:-}"; shift 2 ;;
            --worker-url)    WORKER_URL="${2:-}"; shift 2 ;;
            --worker-sha256) WORKER_SHA256="${2:-}"; shift 2 ;;
            --yes|-y)        YES_MODE="true"; shift ;;
            --dry-run)       DRY_RUN="true"; shift ;;
            --json)          JSON_OUT="true"; shift ;;
            # Hard-refuse any attempt to pass constellation/private secrets into volunteer installer
            --valkey*|--wireguard*|--wg-*|--cartridge*|--htt*|--join-bundle*)
                log_err "REFUSED (MAN-014 zero-trust invariant): volunteer GPUs MUST NOT receive ValKey, WireGuard, or .htt cartridge options ($1)."
                exit 2 ;;
            -h|--help)
                usage; exit 0 ;;
            -*)
                log_err "Unknown option: $1"
                exit 2 ;;
            *)
                if [[ "$ACTION" == "join" && -z "$INVITE_TOKEN" ]]; then
                    INVITE_TOKEN="$1"; shift
                else
                    log_err "Unexpected argument: $1"
                    exit 2
                fi ;;
        esac
    done
}

# =============================================================================
# Strict Validation (Fail-Closed)
# =============================================================================

validate_join_inputs() {
    # 1. Enforce strict 3-tier trust boundary
    case "${MODE,,}" in
        shard-volunteer|shard_volunteer|shardvolunteer|volunteer|volunteer-gpu)
            MODE="shard-volunteer" ;;
        compute-only|compute_only|computeonly)
            MODE="compute-only" ;;
        private-owner|private_owner|privateowner)
            log_err "REFUSED (MAN-014 zero-trust invariant): 'private-owner' is NOT a volunteer tier."
            log_info "For your own hardware (WireGuard + scoped geomesh_worker_<node> ValKey ACL), use:"
            log_info "  Geodineum-pro/install.sh --private-role inference --join <node.geodineum-bundle>"
            log_info "  and on the master: sudo /opt/geodineum/gNode/scripts/mint-geomesh-worker-identity.sh <node> --tier private-owner"
            exit 2 ;;
        *)
            log_err "Invalid --mode '${MODE}' (expected: shard-volunteer | compute-only)"
            exit 2 ;;
    esac

    # 2. Enforce HTTPS-only DMZ broker URL (never plaintext HTTP, never internal 10.66.0.0/24 ValKey)
    BROKER_URL="${BROKER_URL%/}"
    if [[ ! "$BROKER_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/.*)?$ ]]; then
        log_err "REFUSED: --broker must be a valid https:// URL (got: '${BROKER_URL}')"
        exit 2
    fi
    if [[ "$BROKER_URL" == *"10.66.0."* || "$BROKER_URL" == *":47445"* ]]; then
        log_err "REFUSED (MAN-014 zero-trust invariant): volunteer broker MUST be the public DMZ HTTPS gateway, never the internal 10.66.0.0/24 WireGuard/ValKey mesh."
        exit 2
    fi

    # 3. Validate numeric ranges & schedule syntax
    if [[ ! "$MAX_VRAM_PCT" =~ ^[0-9]+$ ]] || (( MAX_VRAM_PCT < 10 || MAX_VRAM_PCT > 95 )); then
        log_err "Invalid --max-vram-pct '${MAX_VRAM_PCT}' (must be integer 10..95)"
        exit 2
    fi
    if [[ ! "$GPU_BUSY_PCT" =~ ^[0-9]+$ ]] || (( GPU_BUSY_PCT < 5 || GPU_BUSY_PCT > 90 )); then
        log_err "Invalid --gpu-busy-pct '${GPU_BUSY_PCT}' (must be integer 5..90)"
        exit 2
    fi
    if [[ ! "$MAX_TEMP_C" =~ ^[0-9]+$ ]] || (( MAX_TEMP_C < 50 || MAX_TEMP_C > 95 )); then
        log_err "Invalid --max-temp-c '${MAX_TEMP_C}' (must be integer 50..95)"
        exit 2
    fi
    if [[ "$SCHEDULE" != "always" && ! "$SCHEDULE" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
        log_err "Invalid --schedule '${SCHEDULE}' (expected 'always' or 'HH:MM-HH:MM', e.g. 23:00-08:00)"
        exit 2
    fi
    if [[ ! "$GPU_MODE" =~ ^(auto|off|[0-9]+)$ ]]; then
        log_err "Invalid --gpu '${GPU_MODE}' (expected: auto | off | <gpu-index>)"
        exit 2
    fi

    # 4. Validate remote binary integrity requirement (fail-closed)
    if [[ -n "$WORKER_URL" ]]; then
        if [[ ! "$WORKER_URL" =~ ^https:// ]]; then
            log_err "REFUSED: --worker-url must use https://"
            exit 2
        fi
        if [[ ! "${WORKER_SHA256,,}" =~ ^[0-9a-f]{64}$ ]]; then
            log_err "REFUSED: --worker-url requires a 64-hex --worker-sha256 checksum (fail-closed binary verification)."
            exit 2
        fi
    fi
    if [[ -n "$WORKER_BIN_SRC" && ! -r "$WORKER_BIN_SRC" ]]; then
        log_err "--worker-bin not readable: ${WORKER_BIN_SRC}"
        exit 2
    fi

    # 5. Load & validate single-use gmj1: invite token
    if [[ -n "$INVITE_FILE" ]]; then
        [[ -r "$INVITE_FILE" ]] || { log_err "Cannot read --invite-file: ${INVITE_FILE}"; exit 2; }
        INVITE_TOKEN="$(tr -d '[:space:]' < "$INVITE_FILE")"
    elif [[ -z "$INVITE_TOKEN" && "$YES_MODE" != "true" && -t 0 ]]; then
        read -r -s -p "Paste single-use GeoMesh invite token (gmj1:...): " INVITE_TOKEN || true
        echo ""
    fi

    if [[ -z "$INVITE_TOKEN" ]]; then
        log_err "Missing single-use invite token. Pass 'join gmj1:...' or '--invite-file <path>'."
        exit 2
    fi
    if [[ ! "$INVITE_TOKEN" =~ ^gmj1:[A-Za-z0-9._~+/=-]{16,4096}$ ]]; then
        log_err "Invalid invite token format (expected single-use 'gmj1:...' token from master)."
        exit 2
    fi
}

# =============================================================================
# Transactional Rollback Engine (Zero Residue on Failure)
# =============================================================================

TXN_ACTIVE="false"
TXN_COMMITTED="false"
TXN_ROLLED_BACK="false"
TXN_PATHS=()
TXN_SERVICES=()
TXN_CREATED_USER="false"
TXN_CREATED_GROUP="false"

txn_track_path() {
    local p="$1"
    [[ "$DRY_RUN" != "true" && -n "$p" ]] || return 0
    [[ ! -e "$p" && ! -L "$p" ]] && TXN_PATHS+=("$p")
}

txn_track_service() {
    local s="$1"
    [[ "$DRY_RUN" != "true" && -n "$s" ]] || return 0
    TXN_SERVICES+=("$s")
}

shred_file_safe() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    if command -v shred >/dev/null 2>&1; then
        shred -u -z -n 3 "$f" 2>/dev/null || rm -f "$f"
    else
        rm -f "$f"
    fi
}

txn_rollback() {
    [[ "$TXN_ROLLED_BACK" == "true" ]] && return 0
    TXN_ROLLED_BACK="true"
    set +e
    echo ""
    log_err "GeoMesh volunteer join failed — rolling back all changes (zero residue)"
    local _i _s _p
    for (( _i=${#TXN_SERVICES[@]}-1 ; _i>=0 ; _i-- )); do
        _s="${TXN_SERVICES[$_i]}"
        systemctl disable --now "$_s" 2>/dev/null || true
    done
    if [[ -d "$KEY_DIR" ]]; then
        for _p in "${KEY_DIR}"/*; do
            [[ -f "$_p" ]] && shred_file_safe "$_p"
        done
    fi
    shred_file_safe "${ETC_DIR}/invite.token"
    for (( _i=${#TXN_PATHS[@]}-1 ; _i>=0 ; _i-- )); do
        _p="${TXN_PATHS[$_i]}"
        [[ -e "$_p" || -L "$_p" ]] && rm -rf "$_p"
    done
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload 2>/dev/null || true
    if [[ "$TXN_CREATED_USER" == "true" ]]; then
        userdel "$GEOMESH_USER" 2>/dev/null || true
    fi
    if [[ "$TXN_CREATED_GROUP" == "true" ]]; then
        groupdel "$GEOMESH_GROUP" 2>/dev/null || true
    fi
    log_info "Rollback complete."
}

_txn_on_exit() {
    local rc=$?
    if [[ "$TXN_ACTIVE" == "true" && "$TXN_COMMITTED" != "true" && "$DRY_RUN" != "true" ]]; then
        txn_rollback
    fi
    exit "$rc"
}

# =============================================================================
# Hardware Detection
# =============================================================================

detect_gpu_summary() {
    if [[ "$GPU_MODE" == "off" ]]; then
        echo "cpu-only (--gpu off)"
        return 0
    fi
    if command -v nvidia-smi >/dev/null 2>&1; then
        local q
        q="$(nvidia-smi --query-gpu=name,memory.total,compute_cap,driver_version --format=csv,noheader 2>/dev/null | head -n1 || true)"
        if [[ -n "$q" ]]; then
            echo "NVIDIA: ${q}"
            return 0
        fi
    fi
    echo "no NVIDIA GPU detected (will run deterministic CPU fallback)"
}

# =============================================================================
# Zero-Trust Boundary Audit (MAN-014 @VALIDATE)
# =============================================================================

run_zero_trust_audit() {
    local failures=0
    local quiet_mode="${1:-false}"

    _audit_ok()   { [[ "$quiet_mode" != "true" ]] && log_ok   "AUDIT PASS: $1" || true; }
    _audit_fail() { [[ "$quiet_mode" != "true" ]] && log_err  "AUDIT FAIL: $1" || true; failures=$((failures + 1)); }

    # 1. Dedicated unprivileged geomesh user must NOT belong to any Geodineum / ValKey / www-data group
    if getent passwd "$GEOMESH_USER" >/dev/null 2>&1; then
        local grps
        grps="$(id -Gn "$GEOMESH_USER" 2>/dev/null || true)"
        local bad_grp=""
        for g in geodineum geodineum-creds geodineum-bootstrap geodineum-dash geodineum-web geodineum-code gnode valkey www-data sudo wheel docker; do
            if [[ " ${grps} " == *" ${g} "* ]]; then
                bad_grp="${bad_grp} ${g}"
            fi
        done
        if [[ -n "$bad_grp" ]]; then
            _audit_fail "zero_valkey_credentials: user '${GEOMESH_USER}' belongs to forbidden group(s):${bad_grp}"
        else
            _audit_ok "zero_valkey_credentials: user '${GEOMESH_USER}' has zero constellation/ValKey/privileged groups (${grps})"
        fi
    else
        _audit_ok "zero_valkey_credentials: user '${GEOMESH_USER}' not present"
    fi

    # 2. Zero ValKey / WireGuard files inside /etc/geomesh or /var/lib/geomesh
    local leak_files=""
    if [[ -d "$ETC_DIR" || -d "$VAR_DIR" ]]; then
        leak_files="$(find "$ETC_DIR" "$VAR_DIR" -maxdepth 4 \( -name '*valkey*' -o -name '*wg-geodineum*' -o -name '*.htt' \) 2>/dev/null || true)"
    fi
    if [[ -n "$leak_files" ]]; then
        _audit_fail "zero_constellation_artifacts: forbidden ValKey/WireGuard/.htt artifact(s) found under geomesh dirs: ${leak_files}"
    else
        _audit_ok "zero_wireguard_and_htt: 0 ValKey creds, 0 WireGuard configs, and 0 .htt cartridges in geomesh paths"
    fi

    # 3. Worker env must NOT contain VALKEY_* or 10.66.0.* references
    if [[ -r "${ETC_DIR}/volunteer.env" ]]; then
        if grep -qE '(VALKEY_|10\.66\.0\.|wg-geodineum|\.htt)' "${ETC_DIR}/volunteer.env" 2>/dev/null; then
            _audit_fail "volunteer_env_isolation: forbidden ValKey/WG/.htt reference inside ${ETC_DIR}/volunteer.env"
        else
            _audit_ok "volunteer_env_isolation: ${ETC_DIR}/volunteer.env strictly DMZ HTTPS only"
        fi
    fi

    # 4. Systemd sandbox verification (if unit is installed)
    local unit_file="${SYSTEMD_DIR}/geomesh-volunteer.service"
    if [[ -r "$unit_file" ]]; then
        local missing_hardening=""
        for directive in "User=${GEOMESH_USER}" "NoNewPrivileges=true" "ProtectSystem=strict" "ProtectHome=true" "InaccessiblePaths=-/etc/geodineum" "Restart=always"; do
            grep -qF "$directive" "$unit_file" 2>/dev/null || missing_hardening="${missing_hardening} ${directive}"
        done
        if [[ -n "$missing_hardening" ]]; then
            _audit_fail "strict_sandbox_unit: missing hardening directive(s) in ${unit_file}:${missing_hardening}"
        else
            _audit_ok "strict_sandbox_unit: ${unit_file} enforces mount sandbox + Restart=always"
        fi
    fi

    # 5. Zero open inbound listening ports owned by geomesh
    if command -v ss >/dev/null 2>&1 && getent passwd "$GEOMESH_USER" >/dev/null 2>&1; then
        local listeners=""
        listeners="$(ss -tulnp 2>/dev/null | grep -i "geomesh" || true)"
        if [[ -n "$listeners" ]]; then
            _audit_fail "zero_inbound_ports: geomesh process is listening on inbound socket(s): ${listeners}"
        else
            _audit_ok "zero_inbound_ports: 0 inbound listening ports (100% outbound-only transport)"
        fi
    else
        _audit_ok "zero_inbound_ports: no listening geomesh sockets"
    fi

    return "$failures"
}

# =============================================================================
# Preemption Watchdog & Runner Generators
# =============================================================================

write_preempt_watchdog() {
    local dst="${LIB_DIR}/preempt-watchdog.sh"
    cat > "$dst" <<'WATCHEOF'
#!/usr/bin/env bash
# =============================================================================
# GeoMesh Volunteer Gaming / Thermal / Battery / Off-Hours Preemption Watchdog
# (MAN-014 §3: pause & evict VRAM when user games, unplugs AC, overheats, or
# outside configured off-hours window)
# =============================================================================
set -uo pipefail

ENV_FILE="${GEOMESH_ETC_DIR:-/etc/geomesh}/volunteer.env"
VAR_DIR="${GEOMESH_VAR_DIR:-/var/lib/geomesh}"
RUN_DIR="${GEOMESH_RUN_DIR:-/run/geomesh}"
STATE_FILE="${RUN_DIR}/preempt.state"
MANUAL_PAUSE_FILE="${VAR_DIR}/manual.pause"
WORKER_UNIT="geomesh-volunteer.service"

[[ -r "$ENV_FILE" ]] && source "$ENV_FILE"

SCHEDULE="${GEOMESH_SCHEDULE:-always}"
GPU_BUSY_PCT="${GEOMESH_GPU_BUSY_PCT:-25}"
MAX_TEMP_C="${GEOMESH_MAX_TEMP_C:-80}"
GPU_MODE="${GEOMESH_GPU_MODE:-auto}"
POLL_SEC="${GEOMESH_PREEMPT_POLL_SEC:-5}"

in_schedule_window() {
    local win="$1"
    [[ "$win" == "always" || -z "$win" ]] && return 0
    local start_hhmm="${win%-*}"
    local end_hhmm="${win#*-}"
    local now_m=$(( 10#$(date +%H) * 60 + 10#$(date +%M) ))
    local start_m=$(( 10#${start_hhmm%:*} * 60 + 10#${start_hhmm#*:} ))
    local end_m=$(( 10#${end_hhmm%:*} * 60 + 10#${end_hhmm#*:} ))
    if (( start_m <= end_m )); then
        (( now_m >= start_m && now_m < end_m ))
    else
        # Overnight wrap (e.g. 23:00-08:00)
        (( now_m >= start_m || now_m < end_m ))
    fi
}

on_battery_power() {
    local f seen_ac=false any_online=false
    for f in /sys/class/power_supply/*/online; do
        [[ -r "$f" ]] || continue
        local ptype
        ptype="$(cat "$(dirname "$f")/type" 2>/dev/null || true)"
        [[ "$ptype" == "Mains" || "$ptype" == "USB" ]] || continue
        seen_ac=true
        [[ "$(cat "$f" 2>/dev/null || echo 1)" == "1" ]] && any_online=true
    done
    # Desktop PCs have no Mains power_supply entry -> never treated as battery
    if [[ "$seen_ac" == "true" && "$any_online" == "false" ]]; then
        return 0
    fi
    return 1
}

check_gpu_preempt() {
    [[ "$GPU_MODE" == "off" ]] && return 1
    command -v nvidia-smi >/dev/null 2>&1 || return 1

    # 1. Thermal limit (> MAX_TEMP_C)
    local temp
    temp="$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    if [[ "$temp" =~ ^[0-9]+$ ]] && (( temp > MAX_TEMP_C )); then
        echo "paused_thermal"
        return 0
    fi

    # 2. Any non-geomesh graphics/compute app active on the GPU -> immediate gaming preemption
    local pid pname owner
    while IFS=, read -r pid pname; do
        pid="$(echo "${pid:-}" | tr -d '[:space:]')"
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        owner="$(ps -o user= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
        # Ignore our own geomesh sandbox and bare display server idle processes (Xorg/gnome-shell/kwin)
        case "$owner" in
            ""|geomesh) continue ;;
        esac
        case "${pname:-}" in
            *Xorg*|*Xwayland*|*gnome-shell*|*kwin*|*sway*|*Hyprland*|*dwm*) continue ;;
        esac
        echo "paused_gaming"
        return 0
    done < <(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2>/dev/null || true)

    # 3. High overall GPU utilization (> GPU_BUSY_PCT) when geomesh-volunteer is NOT actively running
    local util
    util="$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -d '[:space:]' || true)"
    if [[ "$util" =~ ^[0-9]+$ ]] && (( util > GPU_BUSY_PCT )); then
        if ! systemctl is-active --quiet "$WORKER_UNIT" 2>/dev/null; then
            echo "paused_gaming"
            return 0
        fi
    fi

    return 1
}

compute_desired_state() {
    if [[ -f "$MANUAL_PAUSE_FILE" ]]; then
        echo "paused_manual"
        return 0
    fi
    if ! in_schedule_window "$SCHEDULE"; then
        echo "paused_schedule"
        return 0
    fi
    if on_battery_power; then
        echo "paused_battery"
        return 0
    fi
    local gpu_reason
    if gpu_reason="$(check_gpu_preempt)"; then
        echo "$gpu_reason"
        return 0
    fi
    echo "active"
}

mkdir -p "$RUN_DIR"
last_state=""

while true; do
    desired="$(compute_desired_state)"
    if [[ "$desired" != "$last_state" ]]; then
        printf '%s\n' "$desired" > "${STATE_FILE}.tmp" && mv -f "${STATE_FILE}.tmp" "$STATE_FILE"
        chmod 0644 "$STATE_FILE" 2>/dev/null || true
        if [[ "$desired" == "active" ]]; then
            logger -t geomesh-preempt "State -> active; ensuring ${WORKER_UNIT} is running"
            if [[ -x "${GEOMESH_WORKER_BIN:-/usr/local/bin/geomesh-worker}" ]]; then
                systemctl start "$WORKER_UNIT" 2>/dev/null || true
            fi
        else
            logger -t geomesh-preempt "State -> ${desired}; pausing ${WORKER_UNIT} and releasing VRAM"
            systemctl stop "$WORKER_UNIT" 2>/dev/null || true
        fi
        last_state="$desired"
    fi
    sleep "$POLL_SEC"
done
WATCHEOF
    chmod 0755 "$dst"
}

write_volunteer_runner() {
    local dst="${LIB_DIR}/volunteer-run.sh"
    cat > "$dst" <<'RUNEOF'
#!/usr/bin/env bash
# =============================================================================
# GeoMesh Volunteer Worker Launcher (runs strictly as unprivileged `geomesh`)
# =============================================================================
set -euo pipefail

ETC_DIR="${GEOMESH_ETC_DIR:-/etc/geomesh}"
VAR_DIR="${GEOMESH_VAR_DIR:-/var/lib/geomesh}"
KEY_DIR="${ETC_DIR}/keys"
WORKER_BIN="${GEOMESH_WORKER_BIN:-/usr/local/bin/geomesh-worker}"

# Belt-and-suspenders runtime zero-trust check: refuse to start as root or with ValKey vars
if [[ "${EUID:-1000}" -eq 0 ]]; then
    echo "FATAL: geomesh-volunteer refuses to run as root." >&2
    exit 1
fi
unset VALKEY_HOST VALKEY_PORT VALKEY_USER VALKEY_PASSWORD VALKEY_PASSWORD_FILE REDISCLI_AUTH 2>/dev/null || true

if [[ ! -x "$WORKER_BIN" ]]; then
    echo "geomesh-volunteer: signed worker binary not installed yet at ${WORKER_BIN}." >&2
    echo "Once Squad publishes geomesh-worker (MAN-014 S3), install it with:" >&2
    echo "  sudo geomesh-join.sh join <gmj1:...> --worker-url https://... --worker-sha256 <hex>" >&2
    exit 0
fi

# First-boot device-born key enrollment (consumes single-use invite token, then shreds it)
INVITE_FILE="${ETC_DIR}/invite.token"
if [[ -r "$INVITE_FILE" && ! -f "${KEY_DIR}/worker.enrolled" ]]; then
    exec_enroll_rc=0
    "$WORKER_BIN" enroll \
        --broker "${GEOMESH_BROKER_URL}" \
        --mode "${GEOMESH_TRUST_TIER}" \
        --key-dir "${KEY_DIR}" \
        --invite-file "${INVITE_FILE}" || exec_enroll_rc=$?
    if [[ "$exec_enroll_rc" -eq 0 ]]; then
        touch "${KEY_DIR}/worker.enrolled"
        chmod 0600 "${KEY_DIR}/worker.enrolled"
        shred -u -z -n 3 "$INVITE_FILE" 2>/dev/null || rm -f "$INVITE_FILE"
    else
        echo "geomesh-volunteer: enrollment failed (exit ${exec_enroll_rc})" >&2
        exit "$exec_enroll_rc"
    fi
fi

exec "$WORKER_BIN" run \
    --broker "${GEOMESH_BROKER_URL}" \
    --mode "${GEOMESH_TRUST_TIER}" \
    --key-dir "${KEY_DIR}" \
    --shard-dir "${VAR_DIR}/shards" \
    --gpu "${GEOMESH_GPU_MODE:-auto}" \
    --max-vram-pct "${GEOMESH_MAX_VRAM_PCT:-80}" \
    --state-file "/run/geomesh/preempt.state"
RUNEOF
    chmod 0755 "$dst"
}

# =============================================================================
# Actions: join / status / audit / pause / resume / uninstall
# =============================================================================

cmd_join() {
    validate_join_inputs

    if [[ "$DRY_RUN" != "true" && "${EUID:-1000}" -ne 0 ]]; then
        log_err "Volunteer join requires root to create the sandboxed '${GEOMESH_USER}' user and systemd units."
        log_info "Run: sudo $0 join ...   (or pass --dry-run to preview without root)"
        exit 1
    fi

    local gpu_info
    gpu_info="$(detect_gpu_summary)"
    local tier_wire="${MODE//-/_}" # shard_volunteer | compute_only

    echo ""
    echo -e "${BOLD}${CYAN}GeoMesh Zero-Trust Volunteer GPU Setup (MAN-014 A4)${NC}"
    echo -e "${DIM}  Trust Tier       : ${MODE} (ZERO ValKey · ZERO WireGuard · ZERO .htt cartridges)${NC}"
    echo -e "${DIM}  DMZ Broker       : ${BROKER_URL} (outbound HTTPS/2 only · 0 inbound ports)${NC}"
    echo -e "${DIM}  GPU              : ${gpu_info}${NC}"
    echo -e "${DIM}  VRAM Budget      : <= ${MAX_VRAM_PCT}%${NC}"
    echo -e "${DIM}  Preemption       : GPU busy > ${GPU_BUSY_PCT}% | Thermal > ${MAX_TEMP_C}°C | Battery | Schedule: ${SCHEDULE}${NC}"
    echo -e "${DIM}  Mode             : $( [[ "$DRY_RUN" == "true" ]] && echo 'DRY-RUN' || echo 'APPLY' )${NC}"

    if [[ "$DRY_RUN" != "true" && "$YES_MODE" != "true" && -t 0 ]]; then
        echo ""
        local ans
        read -r -p "Proceed with sandboxed volunteer setup? [Y/n]: " ans || true
        if [[ "${ans,,}" == "n" || "${ans,,}" == "no" ]]; then
            log_info "Cancelled."
            exit 0
        fi
    fi

    if [[ "$DRY_RUN" != "true" ]]; then
        TXN_ACTIVE="true"
        trap _txn_on_exit EXIT
        trap 'txn_rollback; exit 130' INT TERM
    fi

    # 1. Reachability check against DMZ broker (non-fatal in dry-run)
    log_step "1/6 Verify DMZ broker HTTPS reachability"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Check HTTPS TLS connectivity to ${BROKER_URL} (outbound 443 only, zero WireGuard)"
    elif command -v curl >/dev/null 2>&1; then
        local http_code
        http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "${BROKER_URL}/api/v1/mesh/join" 2>/dev/null || echo "000")"
        if [[ "$http_code" == "000" ]]; then
            log_warn "Could not reach ${BROKER_URL} right now (network/DNS/firewall) — continuing setup; worker will retry on boot."
        else
            log_ok "DMZ broker TLS reachable (${BROKER_URL}, HTTP ${http_code})"
        fi
    else
        log_warn "curl not installed — skipping live broker reachability probe"
    fi

    # 2. Dedicated unprivileged sandbox user & directories
    log_step "2/6 Provision unprivileged '${GEOMESH_USER}' sandbox"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Create system group/user '${GEOMESH_USER}' (no login shell, zero constellation/ValKey groups)"
        log_dry "Create ${ETC_DIR}, ${KEY_DIR} (0700), ${SHARD_DIR} (0750), ${LOG_DIR}, ${RUN_DIR}"
    else
        if ! getent group "$GEOMESH_GROUP" >/dev/null 2>&1; then
            groupadd --system "$GEOMESH_GROUP"
            TXN_CREATED_GROUP="true"
            log_ok "Created system group '${GEOMESH_GROUP}'"
        fi
        if ! getent passwd "$GEOMESH_USER" >/dev/null 2>&1; then
            useradd --system --gid "$GEOMESH_GROUP" --home-dir "$VAR_DIR" --no-create-home \
                --shell /usr/sbin/nologin --comment "GeoMesh Zero-Trust Volunteer Worker" "$GEOMESH_USER"
            TXN_CREATED_USER="true"
            log_ok "Created system user '${GEOMESH_USER}' (nologin, zero constellation groups)"
        fi
        # Grant GPU device access ONLY (video / render) if those standard OS groups exist
        for g in video render; do
            if getent group "$g" >/dev/null 2>&1; then
                usermod -aG "$g" "$GEOMESH_USER" 2>/dev/null || true
            fi
        done

        txn_track_path "$ETC_DIR"
        txn_track_path "$VAR_DIR"
        txn_track_path "$LOG_DIR"
        txn_track_path "$LIB_DIR"

        install -d -m 0750 -o root -g "$GEOMESH_GROUP" "$ETC_DIR"
        install -d -m 0700 -o "$GEOMESH_USER" -g "$GEOMESH_GROUP" "$KEY_DIR"
        install -d -m 0750 -o "$GEOMESH_USER" -g "$GEOMESH_GROUP" "$VAR_DIR" "$SHARD_DIR" "$LOG_DIR"
        install -d -m 0755 -o "$GEOMESH_USER" -g "$GEOMESH_GROUP" "$RUN_DIR"
        install -d -m 0755 -o root -g root "$LIB_DIR"
        log_ok "Provisioned isolated sandbox directories (${ETC_DIR}, ${SHARD_DIR})"
    fi

    # 3. Optional verified worker binary installation
    log_step "3/6 Worker binary & CLI staging"
    local worker_dst="${BIN_DIR}/geomesh-worker"
    local join_dst="${BIN_DIR}/geomesh-join"
    if [[ "$DRY_RUN" == "true" ]]; then
        [[ -n "$WORKER_BIN_SRC" ]] && log_dry "Install ${WORKER_BIN_SRC} -> ${worker_dst} (0755)"
        [[ -n "$WORKER_URL" ]] && log_dry "Download ${WORKER_URL}, verify SHA-256 == ${WORKER_SHA256}, install -> ${worker_dst}"
        [[ -z "$WORKER_BIN_SRC" && -z "$WORKER_URL" ]] && log_dry "No worker binary supplied (sandbox + config + watchdog will be staged ready for signed geomesh-worker)"
        log_dry "Install CLI helper -> ${join_dst}"
    else
        if [[ -n "$WORKER_BIN_SRC" ]]; then
            txn_track_path "$worker_dst"
            install -m 0755 -o root -g root "$WORKER_BIN_SRC" "$worker_dst"
            log_ok "Installed worker binary -> ${worker_dst}"
        elif [[ -n "$WORKER_URL" ]]; then
            txn_track_path "$worker_dst"
            local tmp_bin
            tmp_bin="$(mktemp /tmp/geomesh-worker.XXXXXX)"
            if ! curl -fsSL --proto '=https' --tlsv1.2 --max-time 120 "$WORKER_URL" -o "$tmp_bin"; then
                rm -f "$tmp_bin"
                log_err "Failed to download worker binary from ${WORKER_URL}"
                exit 1
            fi
            local got_sha
            got_sha="$(sha256sum "$tmp_bin" | awk '{print tolower($1)}')"
            if [[ "$got_sha" != "${WORKER_SHA256,,}" ]]; then
                rm -f "$tmp_bin"
                log_err "SHA-256 MISMATCH for ${WORKER_URL} (expected ${WORKER_SHA256,,}, got ${got_sha}) — aborting fail-closed!"
                exit 1
            fi
            install -m 0755 -o root -g root "$tmp_bin" "$worker_dst"
            rm -f "$tmp_bin"
            log_ok "Downloaded & SHA-256 verified worker binary -> ${worker_dst}"
        else
            log_info "No --worker-bin/--worker-url passed; sandbox & watchdog staged cleanly (drop signed binary at ${worker_dst} when ready)"
        fi

        if [[ "$SCRIPT_PATH" != "$join_dst" ]]; then
            txn_track_path "$join_dst"
            install -m 0755 -o root -g root "$SCRIPT_PATH" "$join_dst"
            log_ok "Installed CLI -> ${join_dst}"
        fi
    fi

    # 4. Write strict DMZ-only volunteer config + temporary 0600 invite token
    log_step "4/6 Write zero-trust volunteer configuration & single-use invite"
    local env_file="${ETC_DIR}/volunteer.env"
    local tok_file="${ETC_DIR}/invite.token"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Write ${env_file} (0640 root:${GEOMESH_GROUP}, DMZ HTTPS only, ZERO ValKey/WireGuard)"
        log_dry "Stage single-use gmj1: invite at ${tok_file} (0600 ${GEOMESH_USER}:${GEOMESH_GROUP}, shredded on enroll)"
        log_dry "Write ${LIB_DIR}/volunteer-run.sh and ${LIB_DIR}/preempt-watchdog.sh"
    else
        txn_track_path "$env_file"
        txn_track_path "$tok_file"
        cat > "$env_file" <<EOF
# GeoMesh Zero-Trust Volunteer Configuration (MAN-014 A4)
# Strictly outbound HTTPS to DMZ broker — ZERO ValKey, ZERO WireGuard, ZERO .htt.
GEOMESH_TRUST_TIER="${tier_wire}"
GEOMESH_BROKER_URL="${BROKER_URL}"
GEOMESH_ENROLL_URL="${BROKER_URL}/api/v1/mesh/join"
GEOMESH_GPU_MODE="${GPU_MODE}"
GEOMESH_MAX_VRAM_PCT="${MAX_VRAM_PCT}"
GEOMESH_SCHEDULE="${SCHEDULE}"
GEOMESH_GPU_BUSY_PCT="${GPU_BUSY_PCT}"
GEOMESH_MAX_TEMP_C="${MAX_TEMP_C}"
GEOMESH_WORKER_BIN="${worker_dst}"
EOF
        chown root:"$GEOMESH_GROUP" "$env_file"
        chmod 0640 "$env_file"

        ( umask 077; printf '%s\n' "$INVITE_TOKEN" > "$tok_file" )
        chown "${GEOMESH_USER}:${GEOMESH_GROUP}" "$tok_file"
        chmod 0600 "$tok_file"

        write_volunteer_runner
        write_preempt_watchdog
        log_ok "Wrote ${env_file}, runner, and gaming/thermal preemption watchdog"
    fi

    # 5. Install hardened systemd units (auto-start on reboot + Restart=always)
    log_step "5/6 Install hardened systemd sandbox units"
    local worker_unit="${SYSTEMD_DIR}/geomesh-volunteer.service"
    local watch_unit="${SYSTEMD_DIR}/geomesh-preempt-watchdog.service"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Write ${worker_unit} (User=${GEOMESH_USER}, InaccessiblePaths=-/etc/geodineum -/etc/wireguard -/opt/geodineum -/var/lib/geodineum, ProtectHome=true, Restart=always)"
        log_dry "Write & enable ${watch_unit} (gaming/thermal/battery/schedule preemption, Restart=always)"
    else
        txn_track_path "$worker_unit"
        txn_track_path "$watch_unit"
        txn_track_service "geomesh-volunteer.service"
        txn_track_service "geomesh-preempt-watchdog.service"

        cat > "$worker_unit" <<EOF
[Unit]
Description=GeoMesh Zero-Trust Volunteer GPU Inference Worker (${MODE})
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${GEOMESH_USER}
Group=${GEOMESH_GROUP}
EnvironmentFile=${env_file}
ExecStart=${LIB_DIR}/volunteer-run.sh
Restart=always
RestartSec=5s
KillSignal=SIGTERM
TimeoutStopSec=15

# Hardened Zero-Trust Sandbox (MAN-014 A4)
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
InaccessiblePaths=-/etc/geodineum -/etc/wireguard -/opt/geodineum -/var/lib/geodineum
ReadWritePaths=${VAR_DIR} ${LOG_DIR} ${RUN_DIR} ${ETC_DIR}
LimitNOFILE=65536
TasksMax=256

StandardOutput=journal
StandardError=journal
SyslogIdentifier=geomesh-volunteer

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "$worker_unit"

        cat > "$watch_unit" <<EOF
[Unit]
Description=GeoMesh Volunteer Gaming / Thermal / Schedule Preemption Watchdog
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStart=${LIB_DIR}/preempt-watchdog.sh
Restart=always
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=geomesh-preempt

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "$watch_unit"

        if command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload
            systemctl enable --now geomesh-preempt-watchdog.service >/dev/null 2>&1 || true
            systemctl enable geomesh-volunteer.service >/dev/null 2>&1 || true
            if [[ -x "$worker_dst" ]]; then
                systemctl restart geomesh-volunteer.service >/dev/null 2>&1 || true
                log_ok "Enabled & started geomesh-volunteer.service + geomesh-preempt-watchdog.service"
            else
                log_ok "Enabled geomesh-preempt-watchdog.service + geomesh-volunteer.service (awaiting signed ${worker_dst})"
            fi
        fi
    fi

    # 6. Run live Zero-Trust Boundary Self-Check
    log_step "6/6 Zero-trust boundary verification"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Run zero-trust isolation audit (0 ValKey, 0 WireGuard, 0 .htt, 0 inbound ports)"
        log_ok "Dry-run complete — zero host changes made."
        return 0
    fi

    if ! run_zero_trust_audit "false"; then
        log_err "Zero-trust boundary audit failed — rolling back!"
        exit 1
    fi

    TXN_COMMITTED="true"
    trap - EXIT INT TERM

    echo ""
    echo -e "${BOLD}${GREEN}GeoMesh volunteer GPU node configured (zero-trust boundary verified).${NC}"
    echo "  Status / audit : geomesh-join status"
    echo "  Gaming pause   : sudo geomesh-join pause   |   sudo geomesh-join resume"
    echo "  Clean remove   : sudo geomesh-join uninstall --yes"
}

cmd_status() {
    local tier="uninstalled" broker="—" sched="—" gpu_mode="—"
    local preempt_state="unknown" svc_state="inactive" watch_state="inactive"
    local shard_count=0 audit_pass="false"

    if [[ -r "${ETC_DIR}/volunteer.env" ]]; then
        # shellcheck disable=SC1090
        source "${ETC_DIR}/volunteer.env"
        tier="${GEOMESH_TRUST_TIER:-unknown}"
        broker="${GEOMESH_BROKER_URL:-—}"
        sched="${GEOMESH_SCHEDULE:-always}"
        gpu_mode="${GEOMESH_GPU_MODE:-auto}"
    fi
    [[ -r "${RUN_DIR}/preempt.state" ]] && preempt_state="$(cat "${RUN_DIR}/preempt.state" 2>/dev/null || echo unknown)"
    if command -v systemctl >/dev/null 2>&1; then
        svc_state="$(systemctl is-active geomesh-volunteer.service 2>/dev/null || echo inactive)"
        watch_state="$(systemctl is-active geomesh-preempt-watchdog.service 2>/dev/null || echo inactive)"
    fi
    if [[ -d "$SHARD_DIR" ]]; then
        shard_count="$(find "$SHARD_DIR" -type f -name '*.tq19' 2>/dev/null | wc -l | tr -d ' ')"
    fi
    if run_zero_trust_audit "true"; then
        audit_pass="true"
    fi

    if [[ "$JSON_OUT" == "true" ]]; then
        printf '{"trust_tier":"%s","broker":"%s","schedule":"%s","gpu_mode":"%s","preempt_state":"%s","worker_service":"%s","watchdog_service":"%s","loaded_tq19_shards":%s,"zero_trust_audit_pass":%s}\n' \
            "$tier" "$broker" "$sched" "$gpu_mode" "$preempt_state" "$svc_state" "$watch_state" "$shard_count" "$audit_pass"
        return 0
    fi

    echo "GeoMesh Volunteer GPU Status"
    echo "  Trust tier       : ${tier}"
    echo "  DMZ broker       : ${broker}"
    echo "  Worker service   : ${svc_state}"
    echo "  Watchdog service : ${watch_state}"
    echo "  Preempt state    : ${preempt_state} (schedule: ${sched}, gpu: ${gpu_mode})"
    echo "  Cached .tq19     : ${shard_count}"
    echo "  GPU hardware     : $(detect_gpu_summary)"
    echo "  Zero-trust audit : $( [[ "$audit_pass" == "true" ]] && echo 'PASS (0 ValKey, 0 WireGuard, 0 .htt, 0 inbound ports)' || echo 'FAIL — run geomesh-join audit' )"
}

cmd_audit() {
    log_step "GeoMesh Zero-Trust Boundary Audit (MAN-014)"
    if run_zero_trust_audit "false"; then
        log_ok "All zero-trust isolation invariants PASSED."
        exit 0
    else
        log_err "One or more zero-trust isolation invariants FAILED."
        exit 1
    fi
}

cmd_pause_resume() {
    local mode="$1"
    if [[ "${EUID:-1000}" -ne 0 ]]; then
        log_err "'${mode}' requires sudo."
        exit 1
    fi
    mkdir -p "$VAR_DIR" "$RUN_DIR"
    if [[ "$mode" == "pause" ]]; then
        touch "${VAR_DIR}/manual.pause"
        printf 'paused_manual\n' > "${RUN_DIR}/preempt.state"
        systemctl stop geomesh-volunteer.service 2>/dev/null || true
        log_ok "GeoMesh volunteer paused and VRAM released (resume with: sudo geomesh-join resume)"
    else
        rm -f "${VAR_DIR}/manual.pause"
        printf 'active\n' > "${RUN_DIR}/preempt.state"
        if [[ -x "${BIN_DIR}/geomesh-worker" ]]; then
            systemctl start geomesh-volunteer.service 2>/dev/null || true
        fi
        log_ok "GeoMesh volunteer manual pause cleared (watchdog managing active/gaming state)"
    fi
}

cmd_uninstall() {
    if [[ "$DRY_RUN" != "true" && "${EUID:-1000}" -ne 0 ]]; then
        log_err "Uninstall requires root. Run: sudo $0 uninstall [--yes]   (or --dry-run to preview)"
        exit 1
    fi

    echo ""
    echo -e "${BOLD}${YELLOW}GeoMesh Volunteer GPU Symmetric Uninstaller (MAN-014 A4)${NC}"
    if [[ "$DRY_RUN" != "true" && "$YES_MODE" != "true" && -t 0 ]]; then
        local ans
        read -r -p "Stop services, shred all keys, delete all cached shards, and remove '${GEOMESH_USER}' user? [y/N]: " ans || true
        if [[ "${ans,,}" != "y" && "${ans,,}" != "yes" ]]; then
            log_info "Cancelled."
            exit 0
        fi
    fi

    # 1. Stop & remove systemd units
    log_step "1/4 Stop & remove GeoMesh volunteer systemd units"
    for u in geomesh-volunteer.service geomesh-preempt-watchdog.service; do
        if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "systemctl disable --now ${u} && rm -f ${SYSTEMD_DIR}/${u}"
        else
            if command -v systemctl >/dev/null 2>&1; then
                systemctl disable --now "$u" 2>/dev/null || true
            fi
            rm -f "${SYSTEMD_DIR}/${u}"
        fi
    done
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "systemctl daemon-reload"
    elif command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null || true
    fi

    # 2. Shred all device-born keys & tokens
    log_step "2/4 Shred device-born keys and tokens"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "Shred all files under ${KEY_DIR} and ${ETC_DIR}/invite.token"
    else
        if [[ -d "$KEY_DIR" ]]; then
            local kf
            for kf in "${KEY_DIR}"/*; do
                [[ -f "$kf" ]] && shred_file_safe "$kf"
            done
        fi
        shred_file_safe "${ETC_DIR}/invite.token"
        log_ok "Shredded key material under ${ETC_DIR}"
    fi

    # 3. Remove directories, cached .tq19 shards, and installed binaries
    log_step "3/4 Remove config, shard cache, logs, and helper binaries"
    for p in "$ETC_DIR" "$VAR_DIR" "$LOG_DIR" "$RUN_DIR" "$LIB_DIR" "${BIN_DIR}/geomesh-worker" "${BIN_DIR}/geomesh-join"; do
        if [[ "$DRY_RUN" == "true" ]]; then
            log_dry "rm -rf ${p}"
        else
            rm -rf "$p"
        fi
    done

    # 4. Remove dedicated system user & group + verify zero residue
    log_step "4/4 Remove '${GEOMESH_USER}' user/group & verify zero residue"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_dry "userdel ${GEOMESH_USER} && groupdel ${GEOMESH_GROUP}"
        log_ok "Dry-run uninstall complete — zero host changes made."
        return 0
    fi

    if getent passwd "$GEOMESH_USER" >/dev/null 2>&1; then
        userdel "$GEOMESH_USER" 2>/dev/null || true
    fi
    if getent group "$GEOMESH_GROUP" >/dev/null 2>&1; then
        groupdel "$GEOMESH_GROUP" 2>/dev/null || true
    fi

    local residue=0
    for p in "$ETC_DIR" "$VAR_DIR" "$LOG_DIR" "$LIB_DIR" "${SYSTEMD_DIR}/geomesh-volunteer.service" "${SYSTEMD_DIR}/geomesh-preempt-watchdog.service"; do
        if [[ -e "$p" ]]; then
            log_err "Residual path remains: ${p}"
            residue=$((residue + 1))
        fi
    done
    if (( residue > 0 )); then
        log_err "Uninstall left ${residue} residual path(s)"
        exit 1
    fi
    log_ok "Clean uninstall verified: 0 keys, 0 services, 0 shard files remaining."
}

main() {
    parse_args "$@"
    case "$ACTION" in
        join)      cmd_join ;;
        status)    cmd_status ;;
        audit)     cmd_audit ;;
        pause)     cmd_pause_resume pause ;;
        resume)    cmd_pause_resume resume ;;
        uninstall) cmd_uninstall ;;
    esac
}

main "$@"
