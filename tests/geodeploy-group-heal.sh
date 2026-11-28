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

: > "$PRIV"; GROUPS_OF=([www-data]="www-data" [geodine]="geodineum geodineum-code")
geodeploy_ensure_code_members
is "www-data joins geodineum-code with usermod from /usr/sbin" "$(calls '^/usr/sbin/usermod -aG geodineum-code www-data$')" 1
is "PHP-FPM reloads" "$(calls '^/usr/bin/systemctl reload php8.3-fpm$')" 1
is "Apache restarts only if it runs" "$(calls '^/usr/bin/systemctl try-restart apache2$')" 1
is "never a plain restart (it would start a stopped Apache)" "$(calls 'systemctl restart')" 0
is "Geodine is left alone when it did not join" "$(calls 'geodine.service')" 0

: > "$PRIV"; GROUPS_OF=([www-data]="www-data geodineum-code" [geodine]="geodineum")
geodeploy_ensure_code_members
is "geodine joins" "$(calls '^/usr/sbin/usermod -aG geodineum-code geodine$')" 1
is "and only Geodine restarts, if it runs" "$(calls '^/usr/bin/systemctl try-restart geodine.service$') $(calls apache2)" "1 0"

: > "$PRIV"; GROUPS_OF=([www-data]="www-data geodineum-code" [geodine]="geodineum geodineum-code")
geodeploy_ensure_code_members
is "both members already: nothing runs" "$(wc -l < "$PRIV" | tr -d ' ')" 0

: > "$PRIV"; GROUPS_OF=([gnode]="gnode")
GEODEPLOY_DEPLOY_USER=nobody-here geodeploy_ensure_dash_members
is "the dashboard group heals with usermod from /usr/sbin too" "$(calls '^/usr/sbin/usermod -aG geodineum-dash gnode$')" 1

# the daemon binary: a root build writes root:root; it must carry the gNode checkout's group (run as gnode)
OTHER=$(command id -Gn | tr " " "\n" | grep -vx "$(command id -gn)" | head -1)
if [[ -n "$OTHER" ]]; then
    mkdir -p "$GEODINEUM_ROOT/gNode/daemon/target/release"; chgrp "$OTHER" "$GEODINEUM_ROOT/gNode"
    printf '\x7fELF' > "$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon"; chmod 0750 "$GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon"
    : > "$PRIV"; geodeploy_fix_daemon_binary
    is "a daemon binary in another group is given the checkout's group" "$(calls "chown -h $(command id -un):$OTHER $GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon")" 1
    is "and its folder keeps the setgid bit for the next build" "$(calls "chmod 2750 $GEODINEUM_ROOT/gNode/daemon/target/release$")" 1
    : > "$PRIV"; geodeploy_fix_binaries "$GEODINEUM_ROOT/gNode" gNode
    is "a fresh build's binary gets the checkout's group too" "$(calls "chown -h $(command id -un):$OTHER $GEODINEUM_ROOT/gNode/daemon/target/release/gnode-daemon")" 1
fi

is "no privileged call names /usr/bin/usermod or /usr/bin/groupadd anywhere in the sweep" \
   "$(grep -c -E '/usr/bin/(usermod|groupadd)' "$HERE/lib/geodeploy.sh")" 0

echo "$pass passed, $fail failed"
(( fail == 0 ))
