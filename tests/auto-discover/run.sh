#!/bin/bash
# =============================================================================
# tests/auto-discover/run.sh — Tests for zero-hardcode `auto.enabled: true`
# manifest discovery in lib/geodeploy.sh (`geodeploy_discover_auto_repos`).
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/auto-discover-test.XXXXXX")"
trap 'rm -rf "${SB:?}"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

export GEODINEUM_ROOT="$SB/root"
export GEODEPLOY_LOG="$SB/deploy.log"
export GEODEPLOY_DEPLOY_USER="$(id -un)"
mkdir -p "$GEODINEUM_ROOT" "$SB/outside"
: > "$GEODEPLOY_LOG"

# shellcheck source=../../lib/geodeploy.sh
source "$HERE/lib/geodeploy.sh"
set +e

mk_repo() {
    local name="$1" yaml="$2"
    mkdir -p "$GEODINEUM_ROOT/$name/.git"
    printf '%s\n' "$yaml" > "$GEODINEUM_ROOT/$name/geodeploy.yaml"
}

mk_repo AutoDefault 'name: auto-default
version: 1.0.0
description: Auto enabled default branch
auto:
  enabled: true
  branch: auto'

mk_repo AutoPinned 'name: auto-pinned
version: 1.0.0
description: Auto enabled custom branch
auto:
  enabled: true
  branch: release'

mk_repo DisabledSvc 'name: disabled-svc
version: 1.0.0
description: Auto disabled
auto:
  enabled: false'

mk_repo UnmanagedYaml 'name: unmanaged-yaml
version: 1.0.0
description: Unmanaged via yaml
unmanaged: true
auto:
  enabled: true'

mk_repo UnmanagedConf 'name: unmanaged-conf
version: 1.0.0
description: Unmanaged via conf
auto:
  enabled: true'
printf 'UnmanagedConf\n' > "$GEODINEUM_ROOT/unmanaged-repos.conf"

mk_repo AlreadyCore 'name: already-core
version: 1.0.0
description: Already in CORE_REPOS
auto:
  enabled: true'

# Symlinked repo dir & symlinked manifest must be ignored
mkdir -p "$SB/outside/SymlinkRepo/.git"
printf 'auto:\n  enabled: true\n' > "$SB/outside/SymlinkRepo/geodeploy.yaml"
ln -s "$SB/outside/SymlinkRepo" "$GEODINEUM_ROOT/SymlinkRepo"

mkdir -p "$GEODINEUM_ROOT/SymlinkManifest/.git"
ln -s "$SB/outside/SymlinkRepo/geodeploy.yaml" "$GEODINEUM_ROOT/SymlinkManifest/geodeploy.yaml"

skip=$'\nAlreadyCore\n'
found="$(geodeploy_discover_auto_repos "$GEODINEUM_ROOT" "$skip" | sort)"
expected=$'AutoDefault|main\nAutoPinned|release'
is "discovers only eligible auto.enabled checkouts with right branches" "$found" "$expected"

# Signature enforcement on auto-discovered manifests
if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -q -t ed25519 -N "" -f "$SB/key"
    printf 'ops@test namespaces="geodeploy-manifest" %s\n' "$(cat "$SB/key.pub")" > "$SB/signers"
    manifest_sign "$GEODINEUM_ROOT/AutoPinned/geodeploy.yaml" "$SB/key"

    GEODINEUM_MANIFEST_ALLOWED_SIGNERS="$SB/signers"
    found_signed="$(geodeploy_discover_auto_repos "$GEODINEUM_ROOT" "$skip" | sort)"
    is "when allowed-signers is set, only signed auto.enabled repos are admitted" "$found_signed" "AutoPinned|release"
fi

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
