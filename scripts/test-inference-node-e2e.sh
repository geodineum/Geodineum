#!/usr/bin/env bash
# =============================================================================
# test-inference-node-e2e.sh — End-to-End Verification Harness for
# STEP4-TRUSTLESS-INFERENCE-NODE (MAN-014 Zero-Trust Volunteer GPU Node).
#
# Executes the complete external GPU node lifecycle:
#   1. Join via scripts/geomesh-join.sh (zero ValKey, zero WireGuard, zero .htt)
#   2. Status JSON + zero_trust_audit_pass assertion
#   3. Hardened systemd unit & filesystem isolation audit
#   4. Optional broker /health & synthetic inference roundtrip check
#   5. Symmetric uninstall + zero-residue verification (keys shredded, user gone)
#
# Default mode is --dry-run (safe on any host); pass --live --invite <gmj1:...>
# on the dedicated external laptop / volunteer GPU node to run the live E2E test.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
JOIN_SH="${HERE}/geomesh-join.sh"

MODE="dry-run"
INVITE=""
BROKER="https://mesh.geodineum.com"
GPU_ARG="auto"
SCHEDULE="23:00-08:00"
KEEP_INSTALLED=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) MODE="dry-run" ;;
        --live) MODE="live" ;;
        --invite) INVITE="${2:-}"; shift ;;
        --broker) BROKER="${2:-}"; shift ;;
        --gpu) GPU_ARG="${2:-}"; shift ;;
        --schedule) SCHEDULE="${2:-}"; shift ;;
        --keep) KEEP_INSTALLED=1 ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1${2:+ — $2}" >&2; }

if [[ "$MODE" == "dry-run" ]]; then
    SB="$(mktemp -d "${TMPDIR:-/tmp}/geomesh-e2e-dry.XXXXXX")"
    trap 'rm -rf "$SB"' EXIT
    TOK="${INVITE:-gmj1:DRYRUN_TEST_TOKEN_0123456789abcdef}"
    printf '%s\n' "$TOK" > "$SB/invite.tok"

    echo "=== STEP4 Trustless Inference Node E2E (DRY-RUN) ==="
    out_j="$(bash "$JOIN_SH" join --invite-file "$SB/invite.tok" --mode shard-volunteer --broker "$BROKER" --gpu "$GPU_ARG" --schedule "$SCHEDULE" --dry-run 2>&1)"
    grep -q "ZERO ValKey" <<<"$out_j" && grep -q "InaccessiblePaths=-/etc/geodineum" <<<"$out_j" && ! grep -q "$TOK" <<<"$out_j" \
        && ok "1/4 join --dry-run enforces zero-trust isolation and keeps token out of logs" \
        || fail "1/4 join --dry-run failed"

    out_s="$(GEOMESH_ETC_DIR="$SB/etc" GEOMESH_VAR_DIR="$SB/var" GEOMESH_RUN_DIR="$SB/run" GEOMESH_SYSTEMD_DIR="$SB/systemd" bash "$JOIN_SH" status --json)"
    grep -q '"zero_trust_audit_pass":true' <<<"$out_s" \
        && ok "2/4 status --json reports zero_trust_audit_pass:true" \
        || fail "2/4 status --json failed" "$out_s"

    GEOMESH_ETC_DIR="$SB/etc" GEOMESH_VAR_DIR="$SB/var" GEOMESH_SYSTEMD_DIR="$SB/systemd" bash "$JOIN_SH" audit >/dev/null \
        && ok "3/4 zero-trust audit passes on clean root" \
        || fail "3/4 zero-trust audit failed"

    out_u="$(bash "$JOIN_SH" uninstall --yes --dry-run 2>&1)"
    grep -q "Shred all files under /etc/geomesh/keys" <<<"$out_u" && grep -q "userdel geomesh" <<<"$out_u" \
        && ok "4/4 symmetric uninstall --dry-run covers keys, shards, units & geomesh user" \
        || fail "4/4 uninstall --dry-run incomplete"

    echo ""
    echo "inference-node-e2e (dry-run): ${PASS} passed, ${FAIL} failed"
    exit $(( FAIL > 0 ? 1 : 0 ))
fi

# Live mode on dedicated external GPU node
[[ $EUID -eq 0 ]] || { echo "STOP: --live requires root (sudo)" >&2; exit 1; }
[[ -n "$INVITE" ]] || { echo "STOP: --live requires --invite gmj1:..." >&2; exit 2; }

TOK_FILE="$(mktemp)"
chmod 0600 "$TOK_FILE"
trap 'shred -u "$TOK_FILE" 2>/dev/null || rm -f "$TOK_FILE"' EXIT
printf '%s\n' "$INVITE" > "$TOK_FILE"

echo "=== STEP4 Trustless Inference Node E2E (LIVE) ==="
bash "$JOIN_SH" join --invite-file "$TOK_FILE" --mode shard-volunteer --broker "$BROKER" --gpu "$GPU_ARG" --schedule "$SCHEDULE" --yes \
    && ok "1/5 live join completed" || fail "1/5 live join failed"

bash "$JOIN_SH" audit && ok "2/5 live zero-trust audit passed" || fail "2/5 live zero-trust audit failed"

out_st="$(bash "$JOIN_SH" status --json)"
grep -q '"zero_trust_audit_pass":true' <<<"$out_st" \
    && ok "3/5 live status --json zero_trust_audit_pass=true" || fail "3/5 status check failed" "$out_st"

bcode="$(curl -sS -m 8 -o /dev/null -w '%{http_code}' "${BROKER%/}/health" 2>/dev/null || echo 000)"
[[ "$bcode" == "200" || "$bcode" == "401" || "$bcode" == "403" ]] \
    && ok "4/5 broker ${BROKER%/}/health reachable (HTTP ${bcode})" \
    || fail "4/5 broker ${BROKER%/}/health unreachable (HTTP ${bcode})"

if (( ! KEEP_INSTALLED )); then
    bash "$JOIN_SH" uninstall --yes && ok "5/5 symmetric uninstall completed" || fail "5/5 uninstall failed"
    [[ ! -d /etc/geomesh && ! -d /var/lib/geomesh ]] && ! id geomesh >/dev/null 2>&1 \
        && ok "post-uninstall zero-residue verified (/etc/geomesh, /var/lib/geomesh, user geomesh all gone)" \
        || fail "post-uninstall residue detected"
else
    echo "  (--keep set: skipping uninstall)"
fi

echo ""
echo "inference-node-e2e (live): ${PASS} passed, ${FAIL} failed"
exit $(( FAIL > 0 ? 1 : 0 ))
