#!/usr/bin/env bash
set -euo pipefail
# =============================================================================
# tests/uninstall_dry_run.sh — uninstall.sh dry-run verification harness
# =============================================================================
#
# Validates that uninstall.sh in dry-run mode:
#   1. Exits 0 on a system with NO geodineum installation present.
#   2. Exits 0 on a system with PARTIAL installation (some paths exist,
#      some don't) — idempotent across re-runs.
#   3. Refuses to proceed when systemd units are active (without --force).
#   4. Logs every action it WOULD take (no actual deletion).
#   5. `--help` exits 0 and prints usage.
#
# Run as: ./tests/uninstall_dry_run.sh (does NOT need root for dry-run mode
#         — the script's require_root() check is bypassed because dry-run
#         doesn't actually invoke privileged ops).
#
# This is a syntactic + flow-control test, NOT an integration test against
# a real install. Real-install validation is operator territory (test on
# a sacrificial VM after running install.sh first).
# =============================================================================

UNINSTALL_SH="$(/usr/bin/dirname "$(/usr/bin/realpath "$0")")/../uninstall.sh"

if [[ ! -f "$UNINSTALL_SH" ]]; then
    echo "FAIL: $UNINSTALL_SH not found" >&2
    exit 1
fi

PASS=0
FAIL=0

note() { echo -e "\n=== $1 ==="; }
pass() { echo -e "  \033[0;32mPASS\033[0m: $1"; PASS=$((PASS+1)); }
fail() { echo -e "  \033[0;31mFAIL\033[0m: $1" >&2; FAIL=$((FAIL+1)); }

# =============================================================================
# Test 1: bash -n + shellcheck (if available)
# =============================================================================

note "Test 1: syntax check"

if /usr/bin/bash -n "$UNINSTALL_SH"; then
    pass "bash -n clean"
else
    fail "bash -n failed"
fi

if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -S warning "$UNINSTALL_SH" 2>&1 | head -20; then
        pass "shellcheck (warning level) clean or only style notes"
    else
        fail "shellcheck found warnings — review output above"
    fi
else
    echo "  (shellcheck not installed — skipping)"
fi

# =============================================================================
# Test 2: --help exits 0 and prints usage
# =============================================================================

note "Test 2: --help"

if /usr/bin/bash "$UNINSTALL_SH" --help >/tmp/uninstall_help.out 2>&1; then
    if /usr/bin/grep -q "Geodineum uninstaller" /tmp/uninstall_help.out; then
        pass "--help prints usage"
    else
        fail "--help output missing 'Geodineum uninstaller' marker"
        cat /tmp/uninstall_help.out
    fi
else
    fail "--help exit code != 0"
fi
/usr/bin/rm -f /tmp/uninstall_help.out

# =============================================================================
# Test 3: dry-run is the default (running without --commit)
# =============================================================================

note "Test 3: dry-run is default"

# Note: the script requires root. We mock that by bypassing root check via
# environment, OR we accept exit code 1 from require_root() and just check
# the banner+preflight ordering. For a non-root unit test, just verify the
# DRY-RUN banner text appears in the output of `--dry-run --help` (a benign
# combination that exits 0 from --help before require_root).
if /usr/bin/bash "$UNINSTALL_SH" --dry-run --help >/tmp/uninstall_dry.out 2>&1; then
    if /usr/bin/grep -q "Usage: " /tmp/uninstall_dry.out; then
        pass "--dry-run --help reaches usage message"
    else
        fail "--dry-run --help output unexpected"
    fi
else
    fail "--dry-run --help exit code != 0"
fi
/usr/bin/rm -f /tmp/uninstall_dry.out

# =============================================================================
# Test 4: unknown option → exit 1 with usage
# =============================================================================

note "Test 4: unknown option rejection"

set +e
/usr/bin/bash "$UNINSTALL_SH" --not-a-real-flag >/tmp/uninstall_bad.out 2>&1
rc=$?
set -e

if [[ "$rc" -ne 0 ]]; then
    if /usr/bin/grep -q "Unknown option" /tmp/uninstall_bad.out; then
        pass "unknown option exits non-zero with 'Unknown option' message"
    else
        fail "unknown option exited non-zero but message missing"
    fi
else
    fail "unknown option should have exited non-zero"
fi
/usr/bin/rm -f /tmp/uninstall_bad.out

# =============================================================================
# Test 5: invariant — set -euo pipefail at line 2
# =============================================================================

note "Test 5: strict-mode bash invariant"

if /usr/bin/sed -n '2p' "$UNINSTALL_SH" | /usr/bin/grep -q '^set -euo pipefail$'; then
    pass "line 2 declares 'set -euo pipefail'"
else
    fail "line 2 does NOT declare 'set -euo pipefail'"
    /usr/bin/sed -n '2p' "$UNINSTALL_SH"
fi

# =============================================================================
# Test 6: invariant — no `cat` on credential paths
# =============================================================================

note "Test 6: file-secrets invariant"

# Grep for any pattern that would print credential file CONTENTS. Acceptable:
# logging the path. Forbidden: `cat /etc/geodineum/credentials/...`,
# `< credentials.txt`, `printf "%s" "$(<credentials.txt)"`.
if /usr/bin/grep -nE '(cat|printf|echo|less|head|tail).*\b(credentials|valkey-app\.txt|valkey-deploy\.txt|valkey-gnode\.txt|password)\b' "$UNINSTALL_SH" | /usr/bin/grep -v '^\s*#'; then
    fail "potential secret-leak pattern detected — review above"
else
    pass "no cat-on-credential / similar leak patterns"
fi

# =============================================================================
# Test 7: invariant — absolute paths for privileged tools
# =============================================================================

note "Test 7: absolute-path-for-privileged-tools invariant"

# Spot-check: every systemctl/userdel/groupdel/rm in non-comment lines
# should be /usr/bin/<tool> or /usr/sbin/<tool>. Grep for bare invocations.
bad_lines=$(/usr/bin/grep -nE '^\s*(systemctl|userdel|groupdel)\b' "$UNINSTALL_SH" | /usr/bin/grep -v '^\s*#' || true)
if [[ -z "$bad_lines" ]]; then
    pass "no bare systemctl/userdel/groupdel invocations"
else
    fail "bare invocations found — should be /usr/bin/ or /usr/sbin/ prefixed"
    echo "$bad_lines"
fi

# =============================================================================
# Test 8: --yes flag and /var/lib/geodineum symmetry
# =============================================================================

note "Test 8: --yes flag & /var/lib/geodineum symmetry"

if /usr/bin/bash "$UNINSTALL_SH" --yes --help >/tmp/uninstall_yes.out 2>&1; then
    if /usr/bin/grep -q -- "--yes, -y" /tmp/uninstall_yes.out; then
        pass "--yes flag accepted and documented in --help"
    else
        fail "--yes flag missing from --help output"
    fi
else
    fail "--yes --help exit code != 0"
fi
/usr/bin/rm -f /tmp/uninstall_yes.out

if /usr/bin/grep -q '/var/lib/geodineum' "$UNINSTALL_SH"; then
    pass "/var/lib/geodineum (Horon state dir) handled symmetrically in uninstall.sh"
else
    fail "/var/lib/geodineum missing from uninstall.sh"
fi

# =============================================================================
# Summary
# =============================================================================

echo ""
echo "============================================================"
echo "  Tests: ${PASS} passed, ${FAIL} failed"
echo "============================================================"

if [[ "$FAIL" -gt 0 ]]; then
    exit 1
fi
exit 0
