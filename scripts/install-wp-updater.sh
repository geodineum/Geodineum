#!/bin/bash
# As root: install the daily WordPress updater (scripts/wp-update.sh) as a root-owned copy, so
# what root runs every night cannot be edited from a user's home; re-run after changing wp-update.sh.
#   sudo bash scripts/install-wp-updater.sh [--run-now] [--apply]
set -euo pipefail
APPLY=0; NOW=0
for a in "$@"; do case "$a" in --apply) APPLY=1 ;; --run-now) NOW=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
[[ $EUID -eq 0 ]] || { echo "needs root: sudo bash $0 $*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"; LIB=/usr/local/lib/geodineum
run() { if (( APPLY )); then "$@"; else echo "   WOULD: $*"; fi; }
echo "== on $(hostname -s): [wp-updater] $( ((APPLY)) && echo APPLY || echo 'PLAN, add --apply')"
bash -n "$HERE/wp-update.sh"
run install -d -m 0755 "$LIB"
run install -m 0750 -o root -g root "$HERE/wp-update.sh" "$LIB/wp-update.sh"
if [[ ! -f $LIB/wp-cli.phar ]]; then
    WP_CLI_SRC="${WP_CLI_SOURCE:-$(command -v wp 2>/dev/null || echo /usr/local/bin/wp)}"
    [[ -f "$WP_CLI_SRC" ]] || { echo "STOP: wp-cli not found at $WP_CLI_SRC (set WP_CLI_SOURCE=/path/to/wp-cli.phar)" >&2; exit 1; }
    run install -m 0640 -o root -g www-data "$WP_CLI_SRC" "$LIB/wp-cli.phar"
fi
unit=$(cat <<UNIT
[Unit]
Description=Geodineum: WordPress core, plugins and themes to the latest release (rolled back per site on failure)
After=network-online.target mysql.service apache2.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LIB/wp-update.sh
PrivateTmp=yes
Nice=10
TimeoutStartSec=2h
UNIT
)
timer=$(cat <<'TIMER'
[Unit]
Description=Geodineum: daily WordPress update

[Timer]
OnCalendar=*-*-* 03:30:00 UTC
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
TIMER
)
if (( APPLY )); then
    printf '%s\n' "$unit" > /etc/systemd/system/geodineum-wp-update.service
    printf '%s\n' "$timer" > /etc/systemd/system/geodineum-wp-update.timer
    chmod 0644 /etc/systemd/system/geodineum-wp-update.{service,timer}
    systemctl daemon-reload
    systemctl enable --now geodineum-wp-update.timer
    systemctl list-timers geodineum-wp-update.timer --no-pager | sed 's/^/   /'
    if (( NOW )); then
        echo "   running once now (minutes; one line per site):"
        systemctl start geodineum-wp-update.service || true
        sed 's/^/   /' /var/lib/geodineum/wp-update/last-run
        systemctl is-failed -q geodineum-wp-update.service && echo "   FAILED: see the ROLLED BACK line(s) above and journalctl -u geodineum-wp-update" || echo "   ok"
    fi
else
    echo "   WOULD write /etc/systemd/system/geodineum-wp-update.service:"; printf '%s\n' "$unit" | sed 's/^/      | /'
    echo "   WOULD write /etc/systemd/system/geodineum-wp-update.timer (daily 03:30 UTC, up to 30 min later)"
    echo "   WOULD: systemctl enable --now geodineum-wp-update.timer"
fi
echo "   last run summary: /var/lib/geodineum/wp-update/last-run; log: journalctl -t geodineum-wp-update"
