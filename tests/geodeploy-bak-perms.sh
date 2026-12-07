#!/bin/bash
# Geodineum-BAK is root's whole: root runs its code, and the sweep pulls a checkout as the owner of its .git. The
# sweep's assertion covers .git and every code file, leaves backups/ and logs/ to gnode, strips group write from
# code, and runs before any repo is pulled; the installer applies the same rule instead of handing BAK to the
# deploy user. Touches no /opt, needs no sudo: chown/chmod are recorded, not run.
#   bash tests/geodeploy-bak-perms.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/geodeploy-bak.XXXXXX")"; trap 'rm -rf "${SB:?}"' EXIT
export GEODINEUM_ROOT="$SB/root" GEODEPLOY_LOG="$SB/log/auto-deploy.log" GEODEPLOY_DEPLOY_USER="$(id -un)"
mkdir -p "$SB/log"; touch "$GEODEPLOY_LOG"
B="$GEODINEUM_ROOT/Geodineum-BAK"
mkdir -p "$B/.git/objects" "$B/scripts/cli" "$B/config/systemd" "$B/backups/valkey" "$B/logs"
touch "$B/.git/config" "$B/scripts/backup-sites.sh" "$B/scripts/cli/x.sh" "$B/config/systemd/sites-backup.service" \
      "$B/README.md" "$B/backups/valkey/dump.rdb" "$B/logs/old.log"
chmod g+w "$B/config/systemd/sites-backup.service" "$B/.git/config" "$B/backups/valkey/dump.rdb" "$B/logs/old.log"

# shellcheck source=/dev/null
source "$HERE/lib/geodeploy.sh"
set +e
REC="$SB/rec.log"; : > "$REC"
printf '#!/bin/bash\necho "$*" >> %q\n' "$REC" > "$SB/rec"; chmod +x "$SB/rec"
_GD_PRIV_ARGV=("$SB/rec")
_gd_priv() { echo "$*" >> "$REC"; }

pass=0; fail=0
is() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
# paths a recorded command named, one per line: <command prefix> <path>...
named() { grep -F -- "$1" "$REC" | sed "s#^.*$1 ##" | tr ' ' '\n' | sed '/^$/d' | sort -u; }
has() { named "$1" | grep -qxF -- "$2" && echo yes || echo no; }

geodeploy_fix_bak_perms "$B"
R='/usr/bin/chown -h root:gnode'
for p in "$B" "$B/.git" "$B/.git/config" "$B/.git/objects" "$B/scripts/backup-sites.sh" "$B/scripts/cli/x.sh" \
         "$B/config/systemd/sites-backup.service" "$B/README.md"; do
    is "root's: ${p#$GEODINEUM_ROOT/}" "$(has "$R" "$p")" yes
done
for p in "$B/backups" "$B/backups/valkey/dump.rdb" "$B/logs" "$B/logs/old.log"; do
    is "not root's (data): ${p#$GEODINEUM_ROOT/}" "$(has "$R" "$p")" no
done
is "backups/ content is gnode's" "$(has '/usr/bin/chown -h gnode:gnode' "$B/backups/valkey/dump.rdb")" yes
W='/usr/bin/chmod g-w,o-w'
is "group write stripped from a unit file root installs" "$(has "$W" "$B/config/systemd/sites-backup.service")" yes
is "group write stripped from .git" "$(has "$W" "$B/.git/config")" yes
is "data keeps its mode" "$(has "$W" "$B/backups/valkey/dump.rdb")" no

O="$HERE/scripts/geodeploy-orchestrator"
first_pull=$(grep -n -m1 -E '^for entry in "\$\{CORE_REPOS' "$O" | cut -d: -f1)
bak=$(grep -n -m1 '^geodeploy_fix_bak_perms ' "$O" | cut -d: -f1)
is "the sweep asserts BAK before it pulls any repo but its own" "$(( ${bak:-99999} < ${first_pull:-0} ))" 1
is "and only once" "$(grep -c '^geodeploy_fix_bak_perms ' "$O")" 1
is "the installer does not hand BAK to the deploy user" \
   "$(grep -cE 'for repo_dir in [^;]*Geodineum-BAK' "$HERE/install.sh")" 0
is "the installer applies the sweep's rule to BAK" "$(grep -c 'geodeploy_fix_bak_perms "\${INSTALL_ROOT}/Geodineum-BAK"' "$HERE/install.sh")" 1
echo "== $pass ok, $fail failed"; exit $(( fail > 0 ))
