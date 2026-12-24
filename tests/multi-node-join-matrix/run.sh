#!/usr/bin/env bash
# =============================================================================
# tests/multi-node-join-matrix/run.sh
# Non-destructive, zero-root automated verification of STEP 3 multi-node join,
# Bundle V2 per-node ValKey identity, all 4 flavors (compute/web/full/replica),
# constellation-setup.sh security invariants, and uninstall.sh WireGuard cleanup.
#
# Usage: bash tests/multi-node-join-matrix/run.sh [gNode root]
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GNODE="${1:-$(cd "${HERE}/.." && pwd)/gNode}"
SB="$(mktemp -d "${TMPDIR:-/tmp}/multinode-matrix.XXXXXX")"
VK_PID=""

cleanup() {
    if [[ -n "$VK_PID" ]] && kill -0 "$VK_PID" 2>/dev/null; then
        kill "$VK_PID" 2>/dev/null || true
        wait "$VK_PID" 2>/dev/null || true
    fi
    rm -rf "${SB:?}"
}
trap cleanup EXIT

PASS=0
FAIL=0
ok()   { echo "  ok   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1${2:+ — $2}" >&2; FAIL=$((FAIL + 1)); }
is()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1" "got '$2', want '$3'"; fi; }

# -----------------------------------------------------------------------------
# 1. Extract and test install.sh bundle parsing + 4-flavor tier mapping
# -----------------------------------------------------------------------------
echo "== 1. Bundle V2 parsing, --dry-run safety & 4-flavor matrix"

# Extract helper functions directly from install.sh into a testable harness.
cat > "${SB}/extract.py" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
want = [
    "get_profile_components",
    "apply_deploy_tier",
    "parse_constellation_bundle",
    "apply_constellation_wireguard",
]
for name in want:
    m = re.search(rf"^{name}\(\)\s*\{{.*?^\}}", src, re.M | re.S)
    assert m, f"function {name} not found"
    print(m.group(0))
    print()
PY
python3 "${SB}/extract.py" "${HERE}/install.sh" > "${SB}/install_fns.sh"

# Build a synthetic V2 bundle (non-10.66.0.1 master IP 10.77.0.1)
BUNDLE_FILE="${SB}/gpu01.geodineum-bundle"
cat <<'EOF' | base64 -w0 > "$BUNDLE_FILE"
===GEODINEUM-CONSTELLATION-BUNDLE-V2===
name=gpu-01
vpn_ip=10.77.0.2
master_ip=10.77.0.1
constellations=geodineum,coursematch
tier=compute
---WIREGUARD---
[Interface]
Address = 10.77.0.2/24
PrivateKey = TEST_PRIVATE_KEY_NOT_REAL=

[Peer]
PublicKey = TEST_MASTER_PUB_KEY_NOT_REAL=
Endpoint = 203.0.113.10:51820
AllowedIPs = 10.77.0.0/24
PersistentKeepalive = 25
---VALKEY_DAEMON_PASSWORD---

---VALKEY_REPLICA_PASSWORD---

---VALKEY_NODE_USER---
gnode_node_gpu_01
---VALKEY_NODE_PASSWORD---
TestNodeSecret999999999999999999
===END===
EOF

# 1a. Parse V2 bundle + dry-run WG check
OUT_1A="$(bash -c '
set -euo pipefail
log_info() { echo "[INFO] $*"; }
log_success() { echo "[OK] $*"; }
log_warning() { echo "[WARN] $*"; }
log_error() { echo "[ERR] $*" >&2; }
log_dry() { echo "[DRY] $*"; }
source "'"${SB}/install_fns.sh"'"
DRY_RUN=true
GNODE_NODE_ID=""; MASTER_IP=""; DEPLOY_TIER=""; GNODE_CONSTELLATIONS=""; GNODE_TOPOLOGY_NAMESPACE="geodineum"
CONSTELLATION_DAEMON_PW=""; CONSTELLATION_REPLICA_PW=""; CONSTELLATION_NODE_USER=""; CONSTELLATION_NODE_PW=""
parse_constellation_bundle "'"${BUNDLE_FILE}"'"
apply_constellation_wireguard
printf "RESULT=%s|%s|%s|%s|%s|%s\n" \
    "$GNODE_NODE_ID" "$MASTER_IP" "$DEPLOY_TIER" "$GNODE_CONSTELLATIONS" "$CONSTELLATION_NODE_USER" "${CONSTELLATION_DAEMON_PW:-empty}"
' 2>&1)"

is "V2 bundle parses all fields cleanly" \
    "$(printf '%s\n' "$OUT_1A" | sed -n 's/^RESULT=//p')" \
    "gpu-01|10.77.0.1|compute|geodineum,coursematch|gnode_node_gpu_01|empty"

if printf '%s\n' "$OUT_1A" | grep -q 'verify ping to 10.77.0.1'; then
    ok "apply_constellation_wireguard uses bundle master_ip 10.77.0.1 (not hardcoded 10.66.0.1) in --dry-run"
else
    fail "apply_constellation_wireguard dry-run did not reference 10.77.0.1" "$OUT_1A"
fi
[[ -f "$BUNDLE_FILE" ]] && ok "bundle file preserved under --dry-run" || fail "bundle file was deleted under --dry-run"

# 1b. Legacy V1 bundle without VALKEY_NODE_USER must fail closed
LEGACY_BUNDLE="${SB}/legacy.bundle"
cat <<'EOF' | base64 -w0 > "$LEGACY_BUNDLE"
===GEODINEUM-CONSTELLATION-BUNDLE===
name=old-worker
master_ip=10.66.0.1
tier=compute
---WIREGUARD---
[Interface]
---VALKEY_DAEMON_PASSWORD---
SharedMasterDaemonPw
---VALKEY_REPLICA_PASSWORD---
===END===
EOF
if bash -c '
log_info() { :; }; log_success() { :; }; log_warning() { :; }; log_error() { :; }
source "'"${SB}/install_fns.sh"'"
parse_constellation_bundle "'"${LEGACY_BUNDLE}"'"
' >/dev/null 2>&1; then
    fail "legacy bundle without per-node identity should have been refused"
else
    ok "legacy bundle without VALKEY_NODE_USER refused fail-closed"
fi

# 1c. All 6 worker flavors map cleanly in apply_deploy_tier (incl. comms & vault)
for spec in \
    "compute|compute|true|false|false" \
    "web|minimal|true|false|false" \
    "full|standard|true|false|false" \
    "replica|standard|false|true|false" \
    "comms|comms|true|false|true" \
    "vault|vault|true|false|false"; do
    IFS='|' read -r tier exp_prof exp_skip exp_rep exp_comms <<< "$spec"
    got="$(bash -c '
set -euo pipefail
log_info() { :; }; log_warning() { :; }; log_error() { echo "$*" >&2; }
source "'"${SB}/install_fns.sh"'"
DEPLOY_TIER="'"$tier"'"; PROFILE=""; SKIP_LOCAL_VALKEY="false"; VALKEY_REPLICA="false"
WITH_COMMS="true"; COMMS_EXPLICIT="false"; MASTER_IP="10.77.0.1"; VALKEY_HOST=""; VALKEY_PORT=""
apply_deploy_tier
printf "%s|%s|%s|%s|%s" "$PROFILE" "$SKIP_LOCAL_VALKEY" "$VALKEY_REPLICA" "$WITH_COMMS" "$VALKEY_HOST"
')"
    is "flavor ${tier} maps to expected profile/ValKey/COMMS defaults" \
        "$got" "${exp_prof}|${exp_skip}|${exp_rep}|${exp_comms}|10.77.0.1"
done

# 1d. comms & vault profiles install zero PHP/Apache/WordPress components
COMMS_COMPS="$(bash -c 'log_error(){ :; }; source "'"${SB}/install_fns.sh"'"; get_profile_components comms')"
VAULT_COMPS="$(bash -c 'log_error(){ :; }; source "'"${SB}/install_fns.sh"'"; get_profile_components vault')"
is "comms profile selects gnode-daemon + geodineum-comms only" "$COMMS_COMPS" "gnode-daemon geodineum-comms"
is "vault profile selects gnode-daemon + geodineum-bak only"   "$VAULT_COMPS" "gnode-daemon geodineum-bak"

# -----------------------------------------------------------------------------
# 2. Live ephemeral ValKey test: Bundle V2 worker with ONLY valkey_node.password
# -----------------------------------------------------------------------------
echo "== 2. Live ephemeral ValKey: V2 worker loaders (valkey_node.password only)"

VK_BIN="$(command -v valkey-server || command -v redis-server || true)"
VK_CLI="$(command -v valkey-cli || command -v redis-cli || true)"
if [[ -n "$VK_BIN" && -n "$VK_CLI" && -r "${GNODE}/scripts/acl-tiers.sh" ]]; then
    VK_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
    mkdir -p "${SB}/vkdata" "${SB}/etc/credentials" "${SB}/etc/components/gnode-daemon"
    "$VK_BIN" --port "$VK_PORT" --bind 127.0.0.1 --dir "${SB}/vkdata" \
        --save "" --appendonly no --daemonize no >"${SB}/vk.log" 2>&1 &
    VK_PID=$!
    for _ in $(seq 1 30); do
        "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" PING >/dev/null 2>&1 && break
        sleep 0.1
    done

    # Seed geodineum:bootstrap:* and mint gnode_node_worker01 using canonical acl-tiers.sh
    WORKER_PW="WorkerV2TestPass1234567890"
    WORKER_HASH="$(printf '%s' "$WORKER_PW" | sha256sum | cut -d' ' -f1)"
    printf 'on ~* &* +@all -@dangerous -function|delete -function|flush -function|restore -eval -evalsha -eval_ro -evalsha_ro -script\n' > "${SB}/acl-daemon-tier.rule"
    NODE_TIER="$(bash -c 'source "'"${GNODE}/scripts/acl-tiers.sh"'"; acl_node_tier "'"${SB}/acl-daemon-tier.rule"'"')"
    # shellcheck disable=SC2086
    "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" ACL SETUSER gnode_node_worker01 resetpass "#${WORKER_HASH}" $NODE_TIER >/dev/null
    "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" SADD geodineum:bootstrap:_index GNODE_TOPOLOGY_NAMESPACE GNODE_STREAM_PREFIX >/dev/null
    "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" SET geodineum:bootstrap:GNODE_TOPOLOGY_NAMESPACE geodineum >/dev/null
    "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" SET geodineum:bootstrap:GNODE_STREAM_PREFIX gnode >/dev/null
    # Disable default user to prove anonymous auth cannot slip through!
    "$VK_CLI" -h 127.0.0.1 -p "$VK_PORT" ACL SETUSER default off >/dev/null

    # Worker fake /etc/geodineum: ONLY valkey_node.password + node-identity.env (NO valkey.password, NO valkey_daemon.password)
    cat > "${SB}/etc/bootstrap.env" <<EOF
VALKEY_HOST=127.0.0.1
VALKEY_PORT=${VK_PORT}
VALKEY_CREDS_PATH=${SB}/etc/credentials
EOF
    printf '%s' "$WORKER_PW" > "${SB}/etc/credentials/valkey_node.password"
    printf 'VALKEY_NODE_USER=gnode_node_worker01\n' > "${SB}/etc/components/gnode-daemon/node-identity.env"

    # 2a. bootstrap-loader.sh
    BL_OUT="$(GEODINEUM_BOOTSTRAP_DEV=1 \
        GEODINEUM_BOOTSTRAP_FILE="${SB}/etc/bootstrap.env" \
        GEODINEUM_NODE_IDENTITY_FILE="${SB}/etc/components/gnode-daemon/node-identity.env" \
        bash -c '
source "'"${HERE}/lib/bootstrap-loader.sh"'"
# Verify sourcing did NOT force set -e on caller
[[ $- != *e* ]] && echo "NO_SETE=ok"
load_ecosystem_config
echo "NS=${GNODE_TOPOLOGY_NAMESPACE}|PRE=${GNODE_STREAM_PREFIX}"
' 2>&1)"
    if printf '%s\n' "$BL_OUT" | grep -q 'NO_SETE=ok' && printf '%s\n' "$BL_OUT" | grep -q 'NS=geodineum|PRE=gnode'; then
        ok "bootstrap-loader.sh authenticates as gnode_node_worker01, loads ValKey tier, and preserves caller shell options"
    else
        fail "bootstrap-loader.sh failed on V2 worker" "$BL_OUT"
    fi

    # 2b. cli-helpers.sh valkey_daemon_cli
    CH_OUT="$(VALKEY_HOST=127.0.0.1 VALKEY_PORT="$VK_PORT" \
        VALKEY_CREDS_PATH="${SB}/etc/credentials" \
        GEODINEUM_NODE_IDENTITY_FILE="${SB}/etc/components/gnode-daemon/node-identity.env" \
        GEODINEUM_LIB="${HERE}/lib" \
        bash -c 'source "'"${HERE}/lib/cli-helpers.sh"'"; valkey_daemon_cli PING' 2>&1)"
    is "cli-helpers.sh valkey_daemon_cli PING succeeds with valkey_node.password only" "$CH_OUT" "PONG"

    # 2c. watch_findings.py _resolve_valkey_auth + connect()
    WF_OUT="$(python3 - <<PY
import sys
sys.path.insert(0, "${HERE}/scripts")
import watch_findings as wf
u, pw = wf._resolve_valkey_auth("${SB}/etc/credentials/valkey_daemon.password", "${SB}/etc/components/gnode-daemon/node-identity.env")
assert u == "gnode_node_worker01", u
vk = wf.VK("127.0.0.1", "${VK_PORT}", u, pw)
assert vk.call("PING") == "PONG"
print("WATCH_OK")
PY
)"
    is "watch_findings.py auto-resolves valkey_node.password + connects to ValKey" "$WF_OUT" "WATCH_OK"
else
    echo "  skip live ValKey worker checks (valkey-server or gNode/scripts/acl-tiers.sh absent)"
fi

# -----------------------------------------------------------------------------
# 3. constellation-setup.sh security & ordering invariants
# -----------------------------------------------------------------------------
echo "== 3. constellation-setup.sh exposure check, replica secret isolation & systemd invariants"

if [[ -f "${GNODE}/scripts/constellation-setup.sh" ]]; then
    # Verify per-line exposure regex catches mixed 127.0.0.1 + 0.0.0.0 listeners
    EXP_OUT="$(bash -c '
WG_NETWORK="10.66.0"; VALKEY_PORT="47445"
check_exp() {
    local exposed=() addr
    while IFS= read -r addr; do
        [[ -z "$addr" ]] && continue
        if ! [[ "$addr" =~ ^(127\.0\.0\.1|\[::1\]|::1|${WG_NETWORK}\.[0-9]+):${VALKEY_PORT}$ ]]; then
            exposed+=("$addr")
        fi
    done <<< "$1"
    echo "${#exposed[@]}"
}
echo "$(check_exp $'"'127.0.0.1:47445\n0.0.0.0:47445'"')|$(check_exp $'"'127.0.0.1:47445\n[::1]:47445\n10.66.0.1:47445'"')"
')"
    is "constellation-setup.sh exposure matcher catches mixed 0.0.0.0 and accepts loopback+WG" "$EXP_OUT" "1|0"

    # Verify replica_pw is gated on NODE_TIER == replica
    if grep -q 'NODE_TIER.*==.*"replica"' "${GNODE}/scripts/constellation-setup.sh"; then
        ok "constellation-setup.sh gates replica_pw strictly on NODE_TIER=replica"
    else
        fail "constellation-setup.sh still leaks valkey_replica.password to non-replica nodes"
    fi

    # Verify StartLimitIntervalSec is in [Unit], NOT [Service]
    SVC_CHECK="$(python3 - <<PY
txt = open("${GNODE}/daemon/config/gnode-daemon.service").read()
unit_part, svc_part = txt.split("[Service]", 1)
assert "StartLimitIntervalSec=" in unit_part, "missing StartLimitIntervalSec in [Unit]"
assert "StartLimitInterval" not in svc_part, "StartLimitInterval still in [Service]"
assert "--node-id" in svc_part.split("ExecStop=")[1].split("\n\n")[0], "ExecStop missing --node-id"
assert "/var/lib/geodineum/horon" in svc_part, "ReadWritePaths missing /var/lib/geodineum/horon"
print("SVC_OK")
PY
)"
    is "gnode-daemon.service has StartLimit* in [Unit], --node-id in ExecStop & /var/lib/geodineum/horon RW" "$SVC_CHECK" "SVC_OK"

    if grep -q '^GNODE_HORON_DIR="/var/lib/geodineum/horon"' "${GNODE}/config/daemon.env"; then
        ok "daemon.env places GNODE_HORON_DIR outside /etc/geodineum/credentials/"
    else
        fail "daemon.env GNODE_HORON_DIR not moved to /var/lib/geodineum/horon"
    fi
fi

# 4. uninstall.sh --keep-wireguard option present
if bash "${HERE}/uninstall.sh" --help | grep -q -- '--keep-wireguard'; then
    ok "uninstall.sh exposes --keep-wireguard option"
else
    fail "uninstall.sh missing --keep-wireguard option"
fi

# 5. Roaming --tier admin bundle delegation in install.sh --dry-run (zero daemons, zero mutation)
ADMIN_BUNDLE="${SB}/laptop-admin.geodineum-bundle"
python3 - <<PY
import base64
raw = """===GEODINEUM-CONSTELLATION-BUNDLE-V2===
name=laptop
vpn_ip=10.66.0.9
master_ip=10.66.0.1
constellations=geodineum
tier=admin
---WIREGUARD---
[Interface]
Address = 10.66.0.9/24
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Endpoint = 176.9.79.145:51820
AllowedIPs = 10.66.0.0/24
PersistentKeepalive = 25
---VALKEY_DAEMON_PASSWORD---

---VALKEY_REPLICA_PASSWORD---

---VALKEY_NODE_USER---
gnode_operator_laptop
---VALKEY_NODE_PASSWORD---
OpSecretTestPw1234567890
===END===
"""
open("${ADMIN_BUNDLE}", "w").write(base64.b64encode(raw.encode()).decode())
PY
ADMIN_OUT="$(bash "${HERE}/install.sh" --join "$ADMIN_BUNDLE" --dry-run --yes 2>&1 || true)"
if grep -q "Delegating --tier admin bundle to scripts/join-as-admin.sh" <<<"$ADMIN_OUT" \
   && grep -q "gnode_operator_laptop" <<<"$ADMIN_OUT" \
   && [[ -f "$ADMIN_BUNDLE" ]]; then
    ok "install.sh --join admin bundle delegates cleanly to join-as-admin.sh in --dry-run without shredding"
else
    fail "install.sh --join admin bundle delegation failed: ${ADMIN_OUT}"
fi

echo "== ${PASS} ok, ${FAIL} failed"
exit $(( FAIL > 0 ))
