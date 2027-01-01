#!/usr/bin/env bash
# =============================================================================
# tests/flavor-install-matrix/run.sh
# End-to-end non-root verification of the STEP 3 4-flavor install/uninstall
# matrix (compute, web, full, replica) — both standalone --deploy-tier and
# real V2 --join <bundle> paths + symmetric uninstall.sh --dry-run --yes.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL_SH="${HERE}/install.sh"
UNINSTALL_SH="${HERE}/uninstall.sh"
TMPDIR_M="$(mktemp -d "${TMPDIR:-/tmp}/flavor-matrix.XXXXXX")"
trap 'rm -rf "$TMPDIR_M"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1${2:+ — $2}" >&2; }

make_v2_bundle() {
    local tier="$1" out="$2"
    cat <<EOF | base64 -w0 > "$out"
===GEODINEUM-CONSTELLATION-BUNDLE-V2===
name=node-${tier}
vpn_ip=10.66.0.42
master_ip=10.66.0.1
constellations=geodineum
tier=${tier}
---WIREGUARD---
[Interface]
Address = 10.66.0.42/24
PrivateKey = TEST_ONLY_NOT_A_REAL_WG_KEY=

[Peer]
PublicKey = TEST_ONLY_NOT_A_REAL_MASTER_KEY=
Endpoint = 198.51.100.10:51820
AllowedIPs = 10.66.0.0/24
PersistentKeepalive = 25
---VALKEY_DAEMON_PASSWORD---

---VALKEY_REPLICA_PASSWORD---
$( [[ "$tier" == "replica" ]] && echo "TestReplicaOnlySecret999999999" || echo "" )
---VALKEY_NODE_USER---
gnode_node_node_${tier}
---VALKEY_NODE_PASSWORD---
TestNodeOnlySecret999999999999
===END===
EOF
}

echo "=== 1. Full install.sh --deploy-tier --dry-run --yes matrix (compute, web, full, replica) ==="
for tier in compute web full replica; do
    out="$(bash "$INSTALL_SH" --deploy-tier "$tier" --dry-run --yes 2>&1)"
    if grep -q "Deploy tier: ${tier} " <<<"$out"; then
        ok "standalone --deploy-tier ${tier} --dry-run --yes completed cleanly"
    else
        fail "standalone --deploy-tier ${tier} failed" "$(tail -n 10 <<<"$out")"
    fi

    case "$tier" in
        compute)
            grep -q "gnode-daemon" <<<"$out" && grep -q "gNode-ClientRS" <<<"$out" && ! grep -q "Cloning gcore " <<<"$out" \
                && ok "compute: clones gNode + gNode-ClientRS only (no gCore)" \
                || fail "compute component plan mismatch"
            ;;
        web)
            grep -q "Cloning gcore " <<<"$out" && grep -q "gNode-Client.git" <<<"$out" && ! grep -q "Cloning gnode-daemon " <<<"$out" \
                && ok "web: clones gCore + gNode-Client only (no gNode daemon)" \
                || fail "web component plan mismatch"
            ;;
        full)
            grep -q "Cloning gnode-daemon " <<<"$out" && grep -q "Cloning gcore " <<<"$out" && ! grep -q "Detect or install ValKey" <<<"$out" \
                && ok "full: clones gNode + gCore + clients without local ValKey install" \
                || fail "full component plan mismatch"
            ;;
        replica)
            grep -q "Cloning gnode-daemon " <<<"$out" && grep -q "Cloning gcore " <<<"$out" && grep -q "Detect or install ValKey" <<<"$out" \
                && ok "replica: clones gNode + gCore + schedules local ValKey replica install" \
                || fail "replica component plan mismatch"
            ;;
    esac
done

echo "=== 2. Real V2 --join <bundle> --dry-run --yes matrix (compute, web, full, replica) ==="
for tier in compute web full replica; do
    bundle="${TMPDIR_M}/node-${tier}.geodineum-bundle"
    make_v2_bundle "$tier" "$bundle"
    out="$(bash "$INSTALL_SH" --join "$bundle" --dry-run --yes 2>&1)"
    if grep -q "identity: gnode_node_node_${tier}, master: 10.66.0.1, tier: ${tier}" <<<"$out" \
       && grep -q "master ValKey=10.66.0.1:47445" <<<"$out" \
       && [[ -f "$bundle" ]]; then
        ok "--join V2 bundle (${tier}): parsed identity/tier, routed to 10.66.0.1:47445, preserved bundle in --dry-run"
    else
        fail "--join V2 bundle (${tier}) failed" "$(tail -n 12 <<<"$out")"
    fi
done

echo "=== 3. Symmetric uninstall.sh verification (fail-closed non-root + artifact symmetry) ==="
uninst_rc=0
uninst_out="$(bash "$UNINSTALL_SH" --dry-run --yes 2>&1)" || uninst_rc=$?
if [[ "$uninst_rc" -ne 0 ]] && grep -q "Must run as root" <<<"$uninst_out"; then
    ok "uninstall.sh fails closed cleanly when invoked without root"
else
    fail "uninstall.sh non-root check unexpected (rc=${uninst_rc})" "$uninst_out"
fi
if grep -q "gnode-daemon" "$UNINSTALL_SH" \
   && grep -q "/etc/geodineum" "$UNINSTALL_SH" \
   && grep -q "/var/lib/geodineum" "$UNINSTALL_SH" \
   && grep -q "wg-geodineum" "$UNINSTALL_SH" \
   && grep -q "valkey" "$UNINSTALL_SH"; then
    ok "uninstall.sh symmetrically covers all 4 flavor artifacts (gnode-daemon, ValKey, WireGuard, /etc+/var/lib)"
else
    fail "uninstall.sh missing one or more flavor cleanup targets"
fi

echo ""
echo "flavor-install-matrix: ${PASS} passed, ${FAIL} failed"
exit $(( FAIL > 0 ? 1 : 0 ))
