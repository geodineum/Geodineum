#!/usr/bin/env bash
# =============================================================================
# Non-root automated verification for STEP4-TRUSTLESS-INFERENCE-NODE (MAN-014 A4)
# and WireGuard/Inference-Node reboot resilience.
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
JOIN_SCRIPT="${REPO_ROOT}/scripts/geomesh-join.sh"
WG_RES_SCRIPT="${REPO_ROOT}/scripts/install-wg-resilience.sh"
INSTALL_SH="${REPO_ROOT}/install.sh"
UNINSTALL_SH="${REPO_ROOT}/uninstall.sh"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/geomesh-volunteer-test.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }

check_cmd() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}

check_fail_rc() {
    local desc="$1" want_rc="$2"; shift 2
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq "$want_rc" ]]; then ok "$desc"; else fail "$desc (expected rc=${want_rc}, got rc=${rc})"; fi
}

echo "=== Syntax & Static Hygiene ==="
check_cmd "bash -n scripts/geomesh-join.sh" bash -n "$JOIN_SCRIPT"
check_cmd "bash -n scripts/install-wg-resilience.sh" bash -n "$WG_RES_SCRIPT"
check_cmd "bash -n install.sh" bash -n "$INSTALL_SH"
check_cmd "bash -n uninstall.sh" bash -n "$UNINSTALL_SH"

echo "=== Zero-Trust Boundary Enforcement (MAN-014 @MUST) ==="
FAKE_TOK="gmj1:TEST_SINGLE_USE_TOKEN_0123456789abcdef"

check_fail_rc "refuses --mode private-owner (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --mode private-owner --dry-run

check_fail_rc "refuses plaintext http:// broker (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --broker http://mesh.geodineum.com --dry-run

check_fail_rc "refuses internal 10.66.0.1 WireGuard broker (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --broker https://10.66.0.1:47445 --dry-run

check_fail_rc "refuses --valkey-* flag (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --valkey-host 10.66.0.1 --dry-run

check_fail_rc "refuses --wireguard-* flag (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --wireguard-conf /etc/wireguard/wg.conf --dry-run

check_fail_rc "refuses --htt-* cartridge flag (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --htt-dir /var/lib/geodineum/horon --dry-run

check_fail_rc "refuses malformed invite token without gmj1: prefix (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "not-a-gmj1-token" --dry-run

check_fail_rc "refuses --worker-url without --worker-sha256 (fail-closed, exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --worker-url https://mesh.geodineum.com/bin/geomesh-worker --dry-run

check_fail_rc "refuses invalid schedule format (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --schedule "25:99-08:00" --dry-run

check_fail_rc "refuses out-of-range --max-vram-pct 99 (exit 2)" 2 \
    bash "$JOIN_SCRIPT" join "$FAKE_TOK" --max-vram-pct 99 --dry-run

echo "=== Dry-Run Volunteer Join, Delegation & Uninstall Symmetry ==="
out_join="$(bash "$JOIN_SCRIPT" join "$FAKE_TOK" --mode shard-volunteer --broker https://mesh.geodineum.com --gpu auto --max-vram-pct 80 --schedule 23:00-08:00 --dry-run 2>&1)"
if grep -q "ZERO ValKey" <<<"$out_join" && grep -q "InaccessiblePaths=-/etc/geodineum" <<<"$out_join" && ! grep -q "$FAKE_TOK" <<<"$out_join"; then
    ok "shard-volunteer dry-run enforces sandbox & never echoes raw gmj1 token"
else
    fail "shard-volunteer dry-run output check failed"
fi

# --invite-file mode (keeps token out of argv)
printf '%s\n' "$FAKE_TOK" > "${TMPDIR_TEST}/invite.tok"
check_cmd "compute-only --invite-file --dry-run succeeds" \
    bash "$JOIN_SCRIPT" join --invite-file "${TMPDIR_TEST}/invite.tok" --mode compute-only --dry-run

# Public install.sh --deploy-tier volunteer-gpu delegation
out_deleg="$(bash "$INSTALL_SH" --deploy-tier volunteer-gpu --volunteer-invite "$FAKE_TOK" --schedule 23:00-08:00 --dry-run 2>&1)"
if grep -q "Delegating --deploy-tier volunteer-gpu to scripts/geomesh-join.sh" <<<"$out_deleg" \
   && grep -q "GeoMesh Zero-Trust Volunteer GPU Setup" <<<"$out_deleg"; then
    ok "install.sh --deploy-tier volunteer-gpu delegates cleanly before Phase 0"
else
    fail "install.sh --deploy-tier volunteer-gpu delegation failed"
fi

# Symmetric uninstall dry-run
out_uninst="$(bash "$JOIN_SCRIPT" uninstall --yes --dry-run 2>&1)"
if grep -q "Shred all files under /etc/geomesh/keys" <<<"$out_uninst" \
   && grep -q "userdel geomesh" <<<"$out_uninst"; then
    ok "geomesh-join.sh uninstall --dry-run covers key shred, shards, units & geomesh user"
else
    fail "geomesh-join.sh uninstall --dry-run missing cleanup steps"
fi

# Status & Audit in isolated clean root
out_status="$(GEOMESH_ETC_DIR="${TMPDIR_TEST}/etc" GEOMESH_VAR_DIR="${TMPDIR_TEST}/var" GEOMESH_RUN_DIR="${TMPDIR_TEST}/run" GEOMESH_SYSTEMD_DIR="${TMPDIR_TEST}/systemd" \
    bash "$JOIN_SCRIPT" status --json)"
if grep -q '"zero_trust_audit_pass":true' <<<"$out_status"; then
    ok "geomesh-join.sh status --json reports zero_trust_audit_pass:true on clean root"
else
    fail "geomesh-join.sh status --json failed: ${out_status}"
fi

# Audit MUST FAIL if a forbidden .htt cartridge or valkey credential leaks into geomesh dirs
mkdir -p "${TMPDIR_TEST}/dirty_var/shards" "${TMPDIR_TEST}/dirty_etc"
touch "${TMPDIR_TEST}/dirty_var/shards/secret.htt"
if ! GEOMESH_ETC_DIR="${TMPDIR_TEST}/dirty_etc" GEOMESH_VAR_DIR="${TMPDIR_TEST}/dirty_var" GEOMESH_SYSTEMD_DIR="${TMPDIR_TEST}/systemd" \
    bash "$JOIN_SCRIPT" audit >/dev/null 2>&1; then
    ok "geomesh-join.sh audit fails closed when .htt cartridge appears in shard dir"
else
    fail "geomesh-join.sh audit did NOT catch leaked .htt file!"
fi

echo "=== WireGuard & Inference-Node Reboot Resilience ==="
out_wg="$(bash "$WG_RES_SCRIPT" --master-ip 10.66.0.1 --dry-run 2>&1)"
if grep -q "wg-quick@wg-geodineum.service.d/resilience.conf" <<<"$out_wg" \
   && grep -q "geodineum-wg-watchdog" <<<"$out_wg"; then
    ok "install-wg-resilience.sh --dry-run stages valid [Unit] drop-in + watchdog timer"
else
    fail "install-wg-resilience.sh --dry-run output mismatch"
fi

# Verify NO invalid Restart= directive in wg-quick Type=oneshot drop-in
if ! awk '/cat >.*resilience\.conf/,/^EOF/' "$WG_RES_SCRIPT" | grep -q '^Restart='; then
    ok "wg-quick@wg-geodineum resilience.conf omits invalid Restart= on Type=oneshot"
else
    fail "wg-quick@wg-geodineum resilience.conf illegally contains Restart= on Type=oneshot!"
fi

# Verify uninstall.sh cleans up resilience drop-in + watchdog
if grep -q "geodineum-wg-watchdog.timer" "$UNINSTALL_SH" \
   && grep -q "wg-quick@wg-geodineum.service.d/resilience.conf" "$UNINSTALL_SH"; then
    ok "uninstall.sh symmetrically removes wg-quick resilience drop-in & watchdog timer"
else
    fail "uninstall.sh missing wg-quick resilience cleanup"
fi

echo ""
echo "volunteer-gpu-join: ${PASS} passed, ${FAIL} failed"
exit $(( FAIL > 0 ? 1 : 0 ))
