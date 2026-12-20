#!/bin/bash
# on every node, as root: install the account watch (scripts/account-watch.py) as a root-owned copy, run daily at 07:40
# node time. It reports through COMMS as the site named by --alert-site.
# The first run records the baseline; after that every change to accounts, privileged groups, sudoers, ssh keys,
# crontabs, units, docker images and listeners is flagged. A quiet night sends nothing: the digest of logins and sudo
# use is kept on the node. --daily auto (default) leaves it to a daily report once one runs here, else alerts carry it;
# report or send fixes the choice (--digest-always sends it every day while it is send).
#   sudo bash scripts/install-account-watch.sh --alert-site <site with COMMS recipients> [--daily auto|report|send] [--digest-always] [--apply]
# Run again without them, the alert site, --daily and --digest-always stay as they were installed.
set -euo pipefail
APPLY=0; ALERT_SITE=""; ARGS=""; DAILY=auto; GIVEN_DAILY=0
while [[ $# -gt 0 ]]; do case "$1" in
    --apply) APPLY=1; shift ;; --alert-site) ALERT_SITE="${2:-}"; shift 2 ;; --digest-always) ARGS="--digest-always"; shift ;; --daily) DAILY="${2:-}"; GIVEN_DAILY=1; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;; esac; done
[[ $EUID -eq 0 ]] || { echo "on $(hostname -s): needs root: sudo bash $0 $*" >&2; exit 1; }
ENVF=/etc/geodineum/account-watch.env
# run again without options: what it was installed with stays
was() { sed -n "s/^$1=//p" "$ENVF" 2>/dev/null | head -1 || true; }
[[ -n "$ALERT_SITE" ]] || ALERT_SITE="$(was ACCOUNT_WATCH_ALERT_SITE)"
[[ $GIVEN_DAILY == 1 ]] || DAILY="$(was ACCOUNT_WATCH_DAILY)"; DAILY="${DAILY:-auto}"
[[ -n "$ARGS" || ! -f "$ENVF" ]] || ARGS="$(was ACCOUNT_WATCH_ARGS)"
[[ "$ALERT_SITE" =~ ^[a-z][a-z0-9_]{0,63}$ ]] || { echo "--alert-site <site_id> is required" >&2; exit 2; }
[[ "$DAILY" =~ ^(auto|report|send)$ ]] || { echo "--daily takes auto, report or send" >&2; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"; LIB=/usr/local/lib/geodineum
for f in account-watch.py watch_findings.py; do python3 -I -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$HERE/$f"; done
echo "== on $(hostname -s): [account-watch] alert site $ALERT_SITE, digest: $DAILY$([[ -n "$ARGS" ]] && echo ", sent daily while send")"
if (( ! APPLY )); then echo "   would install $LIB/account-watch.py, $ENVF, the unit and the 07:40 timer, then run it once (baseline). Add --apply."; exit 0; fi
install -d -m 0755 "$LIB"
install -m 0750 -o root -g root "$HERE/account-watch.py" "$LIB/account-watch.py"
install -m 0640 -o root -g root "$HERE/watch_findings.py" "$LIB/watch_findings.py"
install -d -m 0700 -o root -g root /var/lib/geodineum/account-watch
printf 'ACCOUNT_WATCH_ALERT_SITE=%s\nACCOUNT_WATCH_ARGS=%s\nACCOUNT_WATCH_DAILY=%s\n' "$ALERT_SITE" "$ARGS" "$DAILY" > "$ENVF"; chmod 0640 "$ENVF"
cat > /etc/systemd/system/geodineum-account-watch.service <<UNIT
[Unit]
Description=Geodineum: who can log in, who can become root, who did
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=$ENVF
ExecStart=/usr/bin/python3 -I $LIB/account-watch.py \$ACCOUNT_WATCH_ARGS
SuccessExitStatus=1
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=/var/lib/geodineum/account-watch -/var/lib/geodineum-watch
Nice=10
TimeoutStartSec=10m
UNIT
cat > /etc/systemd/system/geodineum-account-watch.timer <<'TIMER'
[Unit]
Description=Geodineum: daily account watch

[Timer]
OnCalendar=*-*-* 07:40:00
Persistent=true

[Install]
WantedBy=timers.target
TIMER
chmod 0644 /etc/systemd/system/geodineum-account-watch.{service,timer}
systemctl daemon-reload
systemctl enable --now geodineum-account-watch.timer >/dev/null
systemctl start geodineum-account-watch.service || true
journalctl -u geodineum-account-watch.service -n 30 --no-pager -o cat | sed 's/^/   /'
echo "   each change is sent once with buttons (install-watch-decisions.sh); as root instead:"
echo "   sudo /usr/bin/python3 -I $LIB/account-watch.py --accept <id> (or --reject <id>; --accept alone takes all)"
