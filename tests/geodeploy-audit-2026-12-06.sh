#!/bin/bash
# Regression tests for 2026-12-06 audit findings #2, #3, #4, #5 in Geodineum & gNode scripts.
# Touches no /opt, needs no sudo.
#   bash tests/geodeploy-audit-2026-12-06.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/geodeploy-audit.XXXXXX")"
trap 'rm -rf "${SB:?}"' EXIT

export GEODINEUM_ROOT="$SB/root"
export GEODEPLOY_LOG="$SB/log/auto-deploy.log"
export GEODEPLOY_DEPLOY_USER="$(id -un)"
export GEODEPLOY_PINS_FILE="$SB/deploy-pins.conf"
export GEODEPLOY_ALLOWED_SIGNERS="$SB/deploy-allowed-signers"
mkdir -p "$SB/log" "$GEODINEUM_ROOT/gNode/scripts" "$SB/remotes" "$SB/work"
touch "$GEODEPLOY_LOG"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
g() { git -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

# shellcheck source=/dev/null
source "$HERE/lib/geodeploy.sh"
set +e

pass=0; fail=0
is() {
    if [[ "$2" == "$3" ]]; then
        pass=$((pass + 1)); echo "ok   $1"
    else
        fail=$((fail + 1)); echo "FAIL $1: got '$2', want '$3'"
    fi
}
logged() { grep -c -- "$1" "$GEODEPLOY_LOG" 2>/dev/null | tr -d ' '; }

# ---------------------------------------------------------------------------
# Finding #5: lua-reload never runs deploy-owned script as root; refuses symlinks
# ---------------------------------------------------------------------------
RUN_LOG="$SB/run_as.log"
geodeploy_run_as() {
    local u="$1"; shift
    echo "run_as=${u} cmd=$*" >> "$RUN_LOG"
    "$@"
}

# Deploy-owned gNode checkout
( cd "$GEODINEUM_ROOT/gNode" && g init )
LUA_SCRIPT="$GEODINEUM_ROOT/gNode/scripts/load-valkey-functions.sh"
printf '#!/bin/bash\nexit 0\n' > "$LUA_SCRIPT"
chmod 0750 "$LUA_SCRIPT"

: > "$RUN_LOG"
geodeploy_action_lua_reload "gNode"
is "deploy-owned lua-reload runs as deploy user, never root" \
   "$(grep -c "^run_as=${GEODEPLOY_DEPLOY_USER} cmd=${LUA_SCRIPT}$" "$RUN_LOG")" 1

# Symlinked script must be refused
rm -f "$LUA_SCRIPT"
printf '#!/bin/bash\nexit 0\n' > "$SB/evil.sh"; chmod 0750 "$SB/evil.sh"
ln -s "$SB/evil.sh" "$LUA_SCRIPT"
: > "$RUN_LOG"; : > "$GEODEPLOY_LOG"
geodeploy_action_lua_reload "gNode"
is "symlinked lua-reload script is refused" "$(wc -l < "$RUN_LOG" | tr -d ' ')" 0
is "symlink refusal is logged" "$(logged 'WARN lua-reload refused (symlink')" 1
rm -f "$LUA_SCRIPT"

# Root-owned checkout with non-root script must be refused
printf '#!/bin/bash\nexit 0\n' > "$LUA_SCRIPT"; chmod 0750 "$LUA_SCRIPT"
_gd_owner_of() {
    if [[ "$1" == */.git ]]; then echo root; else echo "$GEODEPLOY_DEPLOY_USER"; fi
}
: > "$RUN_LOG"; : > "$GEODEPLOY_LOG"
geodeploy_action_lua_reload "gNode"
is "non-root script in root-owned checkout is refused" "$(wc -l < "$RUN_LOG" | tr -d ' ')" 0
is "owner mismatch refusal is logged" "$(logged 'WARN refused to run')" 1

# Restore real _gd_owner_of
_gd_owner_of() { /usr/bin/stat -c %U "$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# Finding #2: deploy pinning + SSH commit signature enforcement + opt-in cron
# ---------------------------------------------------------------------------
g init --bare "$SB/remotes/Demo.git"
(
    cd "$SB/work"
    g clone "$SB/remotes/Demo.git" Demo
    cd Demo
    echo "v1" > a.txt
    g add a.txt && g commit -m "v1"
    g push origin HEAD:main
)
g clone "$SB/remotes/Demo.git" "$GEODINEUM_ROOT/Demo"
COMMIT_V1="$(git -C "$SB/work/Demo" rev-parse HEAD)"

(
    cd "$SB/work/Demo"
    echo "v2-unsigned" > a.txt
    g add a.txt && g commit -m "v2 unsigned"
    g push origin HEAD:main
)
COMMIT_V2="$(git -C "$SB/work/Demo" rev-parse HEAD)"

# Pinning: Demo pinned to v1 stays at v1 even though origin/main moved to v2
printf 'Demo|%s\n' "$COMMIT_V1" > "$GEODEPLOY_PINS_FILE"
is "geodeploy_target_ref resolves pinned SHA" "$(geodeploy_target_ref Demo main)" "$COMMIT_V1"
(
    cd "$GEODINEUM_ROOT/Demo"
    _GD_RUN_AS="$GEODEPLOY_DEPLOY_USER"
    geodeploy_fetch main
    geodeploy_has_changes main "$(geodeploy_target_ref Demo main)"
)
is "pinned repo reports no changes when HEAD == pin" "$?" 1
rm -f "$GEODEPLOY_PINS_FILE"

# Signature enforcement: unsigned v2 is REFUSED when GEODEPLOY_REQUIRE_SIGNED=true
: > "$GEODEPLOY_LOG"
(
    cd "$GEODINEUM_ROOT/Demo"
    _GD_RUN_AS="$GEODEPLOY_DEPLOY_USER"
    GEODEPLOY_REQUIRE_SIGNED=true
    geodeploy_pull main "origin/main" "Demo"
)
is "unsigned commit is refused when GEODEPLOY_REQUIRE_SIGNED=true" "$?" 1
is "HEAD stays on v1 after refused unsigned pull" "$(git -C "$GEODINEUM_ROOT/Demo" rev-parse HEAD)" "$COMMIT_V1"

# SSH-signed commit verified against GEODEPLOY_ALLOWED_SIGNERS succeeds
if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -q -t ed25519 -N "" -f "$SB/signing_key"
    printf 't@example.com namespaces="git" %s\n' "$(cat "$SB/signing_key.pub")" > "$GEODEPLOY_ALLOWED_SIGNERS"
    (
        cd "$SB/work/Demo"
        echo "v3-signed" > a.txt
        g add a.txt
        git -c gpg.format=ssh -c user.signingkey="$SB/signing_key" commit -S -m "v3 signed" >/dev/null 2>&1
        g push origin HEAD:main
    )
    COMMIT_V3="$(git -C "$SB/work/Demo" rev-parse HEAD)"

    # First verify unsigned v2 is still rejected even with valid allowed-signers file
    (
        cd "$GEODINEUM_ROOT/Demo"
        _GD_RUN_AS="$GEODEPLOY_DEPLOY_USER"
        geodeploy_fetch main
        geodeploy_pull main "$COMMIT_V2" "Demo"
    )
    is "unsigned commit rejected when allowed-signers file exists" "$?" 1

    # Now verify signed v3 is accepted!
    (
        cd "$GEODINEUM_ROOT/Demo"
        _GD_RUN_AS="$GEODEPLOY_DEPLOY_USER"
        geodeploy_pull main "origin/main" "Demo"
    )
    is "SSH-signed commit accepted when signer is allowed" "$?" 0
    is "HEAD advanced to signed v3" "$(git -C "$GEODINEUM_ROOT/Demo" rev-parse HEAD)" "$COMMIT_V3"
fi

# Opt-in root cron check in install.sh
is "install.sh defaults ENABLE_AUTO_DEPLOY to false" \
   "$(grep -c 'ENABLE_AUTO_DEPLOY="${GEODINEUM_AUTO_DEPLOY:-false}"' "$HERE/install.sh")" 1
is "install.sh supports --enable-auto-deploy flag" \
   "$(grep -c -- '--enable-auto-deploy' "$HERE/install.sh")" 3

# ---------------------------------------------------------------------------
# Finding #4: daemon ACL denies FUNCTION DELETE, bundles never ship valkey_daemon.password
# ---------------------------------------------------------------------------
is "install.sh acl_daemon_tier denies function|delete" \
   "$(grep -c -- '"-function|delete"' "$HERE/install.sh")" 1
GNODE_SETUP="$(dirname "$HERE")/gNode/scripts/constellation-setup.sh"
if [[ -f "$GNODE_SETUP" ]]; then
    is "constellation-setup.sh never reads valkey_daemon.password" \
       "$(grep -c 'valkey_daemon\.password' "$GNODE_SETUP" | tr -d ' ')" 1
    is "constellation-setup.sh does not cat valkey_daemon.password" \
       "$(grep -c 'cat.*valkey_daemon\.password' "$GNODE_SETUP" | tr -d ' ')" 0
fi

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
