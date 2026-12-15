#!/bin/bash
# The sweep's group self-heals: usermod and groupadd from /usr/sbin (where Ubuntu has them), and a consumer that joins
# is restarted only when it is the one that joined and only if it runs (try-restart never starts a stopped unit).
# Every privileged call is recorded, none is made. Needs no sudo.
#   bash tests/geodeploy-group-heal.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/geodeploy-groups.XXXXXX")"; trap 'rm -rf "${SB:?}"' EXIT
export GEODINEUM_ROOT="$SB/root" GEODEPLOY_LOG="$SB/auto-deploy.log" GEODEPLOY_DEPLOY_USER="$(id -un)"
mkdir -p "$GEODINEUM_ROOT"; touch "$GEODEPLOY_LOG"
# shellcheck source=/dev/null
source "$HERE/lib/geodeploy.sh"
set +e
PRIV="$SB/priv"
_gd_priv() { echo "$*" >> "$PRIV"; }
geodeploy_fpm_units() { echo php8.3-fpm; }
declare -A GROUPS_OF
id() {
    case "${1:-}" in
        -nG) echo "${GROUPS_OF[$2]-}" ;;
        *) [[ -n "${GROUPS_OF[$1]+x}" ]] ;;
    esac
}
getent() { [[ "$1" == group ]] && return 0; command getent "$@"; }

pass=0; fail=0
is() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
calls() { grep -c -- "$1" "$PRIV" 2>/dev/null | tr -d ' '; }

: > "$PRIV"; GROUPS_OF=([www-data]="www-data" [worker]="geodineum geodineum-code")
GEODINEUM_CODE_CONSUMERS="worker" geodeploy_ensure_code_members
is "www-data joins geodineum-code with usermod from /usr/sbin" "$(calls '^/usr/sbin/usermod -aG geodineum-code www-data$')" 1
is "PHP-FPM reloads" "$(calls '^/usr/bin/systemctl reload php8.3-fpm$')" 1
is "Apache restarts only if it runs" "$(calls '^/usr/bin/systemctl try-restart apache2$')" 1
is "never a plain restart (it would start a stopped Apache)" "$(calls 'systemctl restart')" 0
is "extra consumer is left alone when it did not join" "$(calls 'worker.service')" 0

: > "$PRIV"; GROUPS_OF=([www-data]="www-data geodineum-code" [worker]="geodineum")
GEODINEUM_CODE_CONSUMERS="worker" geodeploy_ensure_code_members
is "extra consumer joins" "$(calls '^/usr/sbin/usermod -aG geodineum-code worker$')" 1
is "and only that consumer restarts, if it runs" "$(calls '^/usr/bin/systemctl try-restart worker.service$') $(calls apache2)" "1 0"

: > "$PRIV"; GROUPS_OF=([www-data]="www-data geodineum-code" [worker]="geodineum geodineum-code")
GEODINEUM_CODE_CONSUMERS="worker" geodeploy_ensure_code_members
is "both members already: nothing runs" "$(wc -l < "$PRIV" | tr -d ' ')" 0

: > "$PRIV"; GROUPS_OF=([gnode]="gnode")
GEODEPLOY_DEPLOY_USER=nobody-here geodeploy_ensure_dash_members
is "the dashboard group heals with usermod from /usr/sbin too" "$(calls '^/usr/sbin/usermod -aG geodineum-dash gnode$')" 1

# The dashboard credential reads every key, every site's secrets included: no web pool holds it, whatever its record says.
: > "$PRIV"; GROUPS_OF=([gnode]="gnode geodineum-dash" [www-data]="www-data geodineum-dash" [operator]="operator geodineum-dash"
    [web_staging_x]="web_staging_x geodineum-code geodineum-dash" [web_other]="web_other geodineum-code")
site_pool_users() { printf '%s\n' web_staging_x web_other; }
site_pool_flag_users() { echo web_staging_x; }   # an older record still says DASH="1"
GEODEPLOY_DEPLOY_USER=nobody-here geodeploy_ensure_dash_members
is "a site's pool user leaves the dashboard group" "$(calls '^/usr/bin/gpasswd -d web_staging_x geodineum-dash$')" 1
is "www-data leaves it too" "$(calls '^/usr/bin/gpasswd -d www-data geodineum-dash$')" 1
is "no pool user is added, even with DASH=1 in its record" "$(calls 'usermod -aG geodineum-dash web_')" 0
is "a pool user outside the group is left alone" "$(calls 'web_other')" 0
is "an operator and gnode stay" "$(calls 'gpasswd -d operator') $(calls 'gpasswd -d gnode')" "0 0"
is "PHP-FPM reloads, so running workers drop the group" "$(calls '^/usr/bin/systemctl reload php8.3-fpm$')" 1

# Allowlist: an unlisted web_orphan or nologin account in getent group geodineum-dash is ALSO removed,
# and a failed gpasswd -d logs a warning instead of failing silently.
getent() {
    if [[ "$1" == group && "${2:-}" == geodineum-dash ]]; then
        echo "geodineum-dash:x:998:gnode,operator,web_orphan,svc_nologin"
        return 0
    fi
    if [[ "$1" == passwd && "${2:-}" == operator ]]; then
        echo "operator:x:1001:1001::/home/operator:/bin/bash"
        return 0
    fi
    if [[ "$1" == passwd && "${2:-}" == svc_nologin ]]; then
        echo "svc_nologin:x:997:997::/nonexistent:/usr/sbin/nologin"
        return 0
    fi
    [[ "$1" == group ]] && return 0
    command getent "$@"
}
: > "$PRIV"; : > "$GEODEPLOY_LOG"
GROUPS_OF=([gnode]="gnode geodineum-dash" [operator]="operator geodineum-dash" [web_orphan]="web_orphan geodineum-dash" [svc_nologin]="svc_nologin geodineum-dash")
GEODEPLOY_DEPLOY_USER=nobody-here geodeploy_ensure_dash_members
is "unlisted web_orphan member is removed by allowlist" "$(calls '^/usr/bin/gpasswd -d web_orphan geodineum-dash$')" 1
is "unlisted nologin service member is removed by allowlist" "$(calls '^/usr/bin/gpasswd -d svc_nologin geodineum-dash$')" 1
is "human login operator still stays under allowlist" "$(calls 'gpasswd -d operator')" 0

_gd_priv() { echo "$*" >> "$PRIV"; [[ "$1" == /usr/bin/gpasswd ]] && return 1; return 0; }
: > "$PRIV"; : > "$GEODEPLOY_LOG"
GEODEPLOY_DEPLOY_USER=nobody-here geodeploy_ensure_dash_members
is "failed gpasswd -d logs a WARN instead of failing silently" "$(grep -c 'WARN failed to remove web_orphan from geodineum-dash' "$GEODEPLOY_LOG" | tr -d ' ')" 1
_gd_priv() { echo "$*" >> "$PRIV"; }
getent() { [[ "$1" == group ]] && return 0; command getent "$@"; }
unset -f site_pool_users site_pool_flag_users

# the daemon binary: a root build writes root:root; it must carry the gNode checkout's group (run as gnode)
_gd_priv() {
    if [[ "$1" == /usr/bin/python3 && "${3:-}" == *safe-fs.py ]]; then
        "$@" --dry-run --allow-unknown-ids | tee -a "$PRIV"
    else
        echo "$*" >> "$PRIV"
    fi
}
mkdir -p "$GEODINEUM_ROOT/gNode/daemon/target/release"
printf '\x7fELF' > "$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon"; chmod 0750 "$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon"
# Simulate gNode checkout group differing from binary's group (works even in unprivileged userns)
stat() {
    if [[ "$1" == "-c" && "$2" == "%G" && "$3" == "$GEODINEUM_ROOT/gNode" ]]; then
        echo "gnode_test_grp"
    else
        command stat "$@"
    fi
}
: > "$PRIV"; geodeploy_fix_daemon_binary
is "a daemon binary in another group is given the checkout's group" "$(calls "^DRY own:$(command id -un):gnode_test_grp	$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon$")" 1
is "and its folder keeps the setgid bit for the next build" "$(calls "^DRY mode:2750	$GEODINEUM_ROOT/gNode/daemon/target/release$")" 1
: > "$PRIV"; geodeploy_fix_binaries "$GEODINEUM_ROOT/gNode" gNode
is "a fresh build's binary gets the checkout's group too" "$(calls "^DRY own::gnode_test_grp	$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon$")" 1
unset -f stat

is "no privileged call names /usr/bin/usermod or /usr/bin/groupadd anywhere in the sweep" \
   "$(grep -c -E '/usr/bin/(usermod|groupadd)' "$HERE/lib/geodeploy.sh")" 0

echo "$pass passed, $fail failed"
(( fail == 0 ))
