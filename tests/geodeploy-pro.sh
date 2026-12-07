#!/bin/bash
# geodeploy_deploy_pro and the daemon build gate (geodeploy_gnode_rebuild_pending) against local bare remotes with
# stubbed actions, as the orchestrator runs them, plus gNode's own build trigger; touches no /opt, needs no sudo.
# usage: tests/geodeploy-pro.sh [sandbox-dir]
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/geodeploy.sh"
if [[ -n "${1:-}" ]]; then SB="$1"; rm -rf "$SB"; mkdir -p "$SB"
else SB="$(mktemp -d "${TMPDIR:-/tmp}/geodeploy-pro.XXXXXX")"; trap 'rm -rf "$SB"' EXIT; fi
mkdir -p "$SB"/{remotes,work,log} "$SB"/root/pro/{gCore,gNode,Other}
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
g() { git -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

mkremote() { # name [ext]
    g init --bare "$SB/remotes/$1.git"
    mkdir -p "$SB/work/$1"
    ( cd "$SB/work/$1" && g init && echo init > README \
      && if [[ "${2:-}" == ext ]]; then mkdir -p functions src/handlers && echo n > extension.yaml \
         && echo s1 > extension.sig && echo l1 > functions/a.lua && echo r1 > src/handlers/h.rs; fi \
      && g add -A && g commit -m init && g remote add origin "$SB/remotes/$1.git" && g push origin HEAD:main )
}
push() { ( cd "$SB/work/$1" && mkdir -p "$(dirname "$2")" && echo "$3" > "$2" && g add -A && g commit -m "$2" && g push origin HEAD:main ); }
rmpush() { ( cd "$SB/work/$1" && g rm "$2" && g commit -m "rm $2" && g push origin HEAD:main ); }
deploy_clone() { g clone "$SB/remotes/$1.git" "$SB/root/pro/$2/$1"; }

mkremote gCore-A; mkremote ext-a ext; mkremote ext-bad ext; mkremote other-old; mkremote ext-new ext
deploy_clone gCore-A gCore; deploy_clone ext-a gNode; deploy_clone ext-bad gNode; deploy_clone other-old Other

mkdir -p "$SB/root/gNode/daemon/target/release"
cat > "$SB/root/gNode/geodeploy.yaml" <<'EOF'
runtime:
  group: gnode
  service: gnode-daemon
triggers:
  - match: "daemon/functions/**"
    actions: [lua-reload]
  - match: "daemon/src/**|daemon/Cargo*"
    actions: [build, restart]
build:
  command: scripts/build.sh
EOF
( cd "$SB/root/gNode" && g init && echo x > f && g add -A && g commit -m init )
cat > "$SB/root/gNode/daemon/target/release/gnode-daemon" <<'EOF'
#!/bin/bash
[[ "$1" == verify-extension && ! -f "$2/BAD" ]]
EOF
chmod 750 "$SB/root/gNode/daemon/target/release/gnode-daemon"

export GEODINEUM_ROOT="$SB/root" GEODEPLOY_LOG="$SB/log/auto-deploy.log" GEODEPLOY_DEPLOY_USER="$(id -un)"
touch "$GEODEPLOY_LOG"
# shellcheck source=/dev/null
source "$LIB"
set +e   # the orchestrator runs deploy_pro under ||, where errexit is ignored anyway

ACT="$SB/actions"; : > "$ACT"
PENDING="$SB/log/.pro-gnode-rebuild-pending"
geodeploy_action_lua_reload()    { echo "lua $1" >> "$ACT"; }
geodeploy_action_opcache_clear() { echo "opcache $1" >> "$ACT"; }
geodeploy_action_build()         { echo "build $2 [$_GD_BUILD_CMD]" >> "$ACT"; return "${BUILD_RC:-0}"; }
geodeploy_action_restart()       { echo "restart $1 [$_GD_SERVICE]" >> "$ACT"; }
geodeploy_fix_binaries()         { :; }
geodeploy_fix_gnode_dirs()       { :; }

PASS=0; FAIL=0; RC=0; CYCLE_LOG=""
run() {
    : > "$ACT"
    local before; before=$(wc -l < "$GEODEPLOY_LOG")
    RC=0; geodeploy_deploy_pro >/dev/null 2>&1 || RC=$?
    geodeploy_gnode_rebuild_pending >/dev/null 2>&1 || RC=1
    cd "$SB" || exit 1
    CYCLE_LOG=$(tail -n +"$((before + 1))" "$GEODEPLOY_LOG")
}
check() {
    if eval "$2"; then PASS=$((PASS + 1)); echo "ok   $1"
    else FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     rc=$RC actions=[$(tr '\n' ';' < "$ACT")]"
         echo "     log=[$(grep -v '^From \|^ \* \|^   ' <<< "$CYCLE_LOG" | tr '\n' ';')]"; fi
}
has_log() { grep -qF -- "$1" <<< "$CYCLE_LOG"; }
has_act() { grep -qxF -- "$1" "$ACT"; }
no_act()  { ! grep -q "^$1" "$ACT"; }
head_of() { git -C "$1" rev-parse HEAD; }

run
check "quiet cycle: rc 0, no actions, no pull"      '[[ $RC == 0 ]] && [[ ! -s $ACT ]] && ! has_log PULL && [[ ! -e $PENDING ]]'

push gCore-A x.php v1; push ext-a functions/a.lua l2; push other-old y z
run
check "php + lua change: pulls both"                'has_log "pro/gCore/gCore-A: PULL" && has_log "pro/gNode/ext-a: PULL"'
check "php + lua change: one reload each, no build" 'has_act "lua pro/gNode" && has_act "opcache pro/gCore" && no_act build && [[ $RC == 0 ]]'
check "Other tree is never pulled"                    '! has_log other-old && [[ $(head_of $SB/root/pro/Other/other-old) != $(head_of $SB/work/other-old) ]]'

push ext-a NOTES.md docs
run
check "docs-only extension change: pull, no action" 'has_log "ext-a: PULL" && [[ ! -s $ACT ]] && [[ ! -e $PENDING ]]'

push ext-a extension.sig s2
run
check "signed change: forced build then restart"    'has_act "build pro/gNode [scripts/build.sh --force]" && has_act "restart gNode [gnode-daemon]" && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'

push ext-bad BAD x; push ext-bad src/handlers/h.rs r2
run
check "unverifiable extension: rebuild held, rc 1"  'has_log "rebuild held (signature verification failed: ext-bad" && no_act build && [[ $RC == 1 ]] && [[ -s $PENDING ]]'
run
check "same inputs: no retry, still rc 1, quiet"    'no_act build && [[ $RC == 1 ]] && ! has_log "rebuild held"'
rmpush ext-bad BAD; push ext-bad extension.sig s3
run
check "re-signed: build, restart, pending cleared"  'has_act "build pro/gNode [scripts/build.sh --force]" && has_act "restart gNode [gnode-daemon]" && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'

BUILD_RC=1; push ext-a src/handlers/h.rs r3
run
check "build failure: rc 1, inputs recorded"        'has_act "build pro/gNode [scripts/build.sh --force]" && [[ $RC == 1 ]] && [[ -s $PENDING ]]'
run
check "build failure, same inputs: no rebuild"      'no_act build && [[ $RC == 1 ]]'
BUILD_RC=0; ( cd "$SB/root/gNode" && echo y > f && g commit -am core )
run
check "new gNode commit: retried and cleared"       'has_act "build pro/gNode [scripts/build.sh --force]" && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'

echo "  pro/gCore/gCore-A   # held back" > "$SB/root/unmanaged-repos.conf"
push gCore-A y.php v1
run
check "unmanaged pro repo is not pulled"            '! has_log "gCore-A: PULL" && no_act opcache'
rm "$SB/root/unmanaged-repos.conf"
run
check "released again: pulled"                      'has_log "gCore-A: PULL" && has_act "opcache pro/gCore"'

echo retired > "$SB/root/pro/gNode/ext-a/manifest.sig"; push ext-a NOTES.md docs2
run
check "dirty tree discarded, then pulled"           'has_log "ext-a: DISCARD dirty tree" && has_log "ext-a: PULL" && [[ ! -e $SB/root/pro/gNode/ext-a/manifest.sig ]]'

( cd "$SB/work/gCore-A" && echo amended > y.php && g commit -a --amend -m rewritten && g push --force origin HEAD:main )
run
check "force-pushed history: mirrors origin"        'has_log "gCore-A: PULL" && [[ $(head_of $SB/root/pro/gCore/gCore-A) == $(head_of $SB/work/gCore-A) ]]'

cat > "$SB/root/pro/manifest.yaml" <<EOF
pro:
  - name: ext-new
    remote: $SB/remotes/ext-new.git
    branch: main
    type: gNode
  - name: gCore-A
    remote: $SB/remotes/gCore-A.git
    type: gCore
  - name: other-old
    remote: $SB/remotes/other-old.git
    type: Other
EOF
run
check "manifest clones a missing extension, builds" 'has_log "pro/gNode/ext-new: CLONE success" && has_act "build pro/gNode [scripts/build.sh --force]" && [[ $RC == 0 ]]'
check "manifest ignores other types"                '! has_log "other-old"'

echo "pro: [unclosed" > "$SB/root/pro/manifest.yaml"
push gCore-A z.php v1
run
check "bad manifest: logged, rc 1, pulls continue"  'has_log "manifest parse-failed" && [[ $RC == 1 ]] && has_log "gCore-A: PULL"'
rm "$SB/root/pro/manifest.yaml"

git -C "$SB/root/pro/gNode/ext-a" remote set-url origin "$SB/remotes/missing.git"
push gCore-A w.php v1
run
check "fetch failure: logged, rc 1, others deploy"  'has_log "ext-a: ERROR fetch-failed" && [[ $RC == 1 ]] && has_log "gCore-A: PULL"'
git -C "$SB/root/pro/gNode/ext-a" remote set-url origin "$SB/remotes/ext-a.git"

# gNode's own build trigger (daemon/src/**) goes through the same gate as the extensions.
core() {  # <changed file>: gNode's trigger as geodeploy_repo runs it after a pull
    ( cd "$SB/root/gNode" && echo "$RANDOM" >> f && g commit -am "core $1" )
    : > "$ACT"; _GD_RESTART_QUEUED=""
    geodeploy_parse_descriptor "$SB/root/gNode/geodeploy.yaml" >/dev/null 2>&1
    geodeploy_match_and_run "$SB/root/gNode" gNode "$1" >/dev/null 2>&1
    CORE_RESTART="$_GD_RESTART_QUEUED"
}
core daemon/src/main.rs
check "core change: queued for the gate, not built or restarted" 'no_act build && [[ -z $CORE_RESTART ]] && [[ -e $PENDING ]]'
run
check "core change: the gate builds once, then restarts"        'has_act "build pro/gNode [scripts/build.sh --force]" && has_act "restart gNode [gnode-daemon]" && [[ $(grep -c "^build" $ACT) == 1 ]] && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'
core daemon/functions/x.lua
check "core Lua change: reloaded, no rebuild queued"            'has_act "lua gNode" && no_act build && [[ ! -e $PENDING ]]'
push ext-bad BAD x; push ext-bad src/handlers/h.rs r4; run
core daemon/src/main.rs; run
check "core change, unverifiable extension: held, no restart"   'has_log "rebuild held (signature verification failed: ext-bad" && no_act build && no_act restart && [[ $RC == 1 ]] && [[ -s $PENDING ]]'
run
check "held core change, same inputs: no retry, still rc 1"     'no_act build && [[ $RC == 1 ]]'
rmpush ext-bad BAD; push ext-bad extension.sig s4; run
check "extension re-signed: the held core change builds"         'has_act "build pro/gNode [scripts/build.sh --force]" && has_act "restart gNode [gnode-daemon]" && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'

GEODINEUM_ROOT="$SB/empty"; mkdir -p "$SB/empty"
run
check "host without pro/: no-op"                    '[[ $RC == 0 ]] && [[ ! -s $ACT ]]'
mkdir -p "$SB/empty/gNode"; cp "$SB/root/gNode/geodeploy.yaml" "$SB/empty/gNode/"; ( cd "$SB/empty/gNode" && g init && echo x > f && g add -A && g commit -m init )
( cd "$SB/empty/gNode" && echo y >> f && g commit -am core ); : > "$ACT"; _GD_RESTART_QUEUED=""
geodeploy_parse_descriptor "$SB/empty/gNode/geodeploy.yaml" >/dev/null 2>&1; geodeploy_match_and_run "$SB/empty/gNode" gNode daemon/src/main.rs >/dev/null 2>&1
run
check "host without pro/ or a binary: core change still builds" 'has_act "build pro/gNode [scripts/build.sh --force]" && has_act "restart gNode [gnode-daemon]" && [[ $RC == 0 ]] && [[ ! -e $PENDING ]]'

echo "---- $PASS passed, $FAIL failed"
exit $(( FAIL > 0 ))
