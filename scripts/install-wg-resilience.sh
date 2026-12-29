#!/usr/bin/env bash
# =============================================================================
# Install reboot & sleep/resume resilience for wg-quick@wg-geodineum + gnode-daemon
# =============================================================================
# Stock wg-quick@.service is Type=oneshot (systemd rejects Restart= on oneshot).
# On roaming workstations, laptops, WSL2 hosts, or Wi-Fi boxes, a reboot or
# suspend/resume can leave the tunnel or gnode-daemon disconnected until manual
# intervention. This helper installs:
#   1. /etc/systemd/system/wg-quick@wg-geodineum.service.d/resilience.conf
#      (valid [Unit] ordering: After/Wants=network-online.target, StartLimitIntervalSec=0)
#   2. /usr/local/lib/geodineum/wg-watchdog.sh
#   3. /etc/systemd/system/geodineum-wg-watchdog.{service,timer} (25s after boot, every 60s)
#
# Safe to run standalone on already-joined nodes (e.g. gpu-pc, gpu-laptop):
#   sudo bash /opt/geodineum/Geodineum/scripts/install-wg-resilience.sh [--master-ip 10.66.0.1] [--dry-run]
# =============================================================================

set -euo pipefail

MASTER_IP="10.66.0.1"
WG_IFACE="${WG_IFACE:-wg-geodineum}"
DRY_RUN="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --master-ip) MASTER_IP="${2:-10.66.0.1}"; shift 2 ;;
        --iface)     WG_IFACE="${2:-wg-geodineum}"; shift 2 ;;
        --dry-run)   DRY_RUN="true"; shift ;;
        -h|--help)
            echo "Usage: sudo $0 [--master-ip 10.66.0.1] [--iface wg-geodineum] [--dry-run]"
            exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

# Auto-detect master IP from bootstrap.env if not explicitly overridden
if [[ "$MASTER_IP" == "10.66.0.1" && -r /etc/geodineum/bootstrap.env ]]; then
    _vh="$(sed -n 's/^VALKEY_HOST=//p' /etc/geodineum/bootstrap.env 2>/dev/null | head -n1 || true)"
    case "$_vh" in
        ""|127.0.0.1|localhost|::1) ;;
        *) MASTER_IP="$_vh" ;;
    esac
fi

if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY] Would install /etc/systemd/system/wg-quick@${WG_IFACE}.service.d/resilience.conf"
    echo "[DRY] Would install /usr/local/lib/geodineum/wg-watchdog.sh (master=${MASTER_IP}, iface=${WG_IFACE})"
    echo "[DRY] Would install & enable geodineum-wg-watchdog.{service,timer}"
    exit 0
fi

if [[ "${EUID:-1000}" -ne 0 ]]; then
    echo "ERROR: must run as root (use sudo)." >&2
    exit 1
fi

# 1. Valid [Unit] drop-in for Type=oneshot wg-quick@.service (never set Restart= on oneshot)
install -d -m 0755 "/etc/systemd/system/wg-quick@${WG_IFACE}.service.d"
cat > "/etc/systemd/system/wg-quick@${WG_IFACE}.service.d/resilience.conf" <<'EOF'
[Unit]
After=network-online.target nss-lookup.target
Wants=network-online.target nss-lookup.target
StartLimitIntervalSec=0
EOF
chmod 0644 "/etc/systemd/system/wg-quick@${WG_IFACE}.service.d/resilience.conf"

# 2. Watchdog script
install -d -m 0755 /usr/local/lib/geodineum
cat > /usr/local/lib/geodineum/wg-watchdog.sh <<EOF
#!/usr/bin/env bash
# Geodineum WireGuard + gNode reboot/resume resilience watchdog.
set -uo pipefail

WG_IFACE="${WG_IFACE}"
MASTER_IP="${MASTER_IP}"
WG_CONF="/etc/wireguard/\${WG_IFACE}.conf"

[[ -f "\$WG_CONF" ]] || exit 0

need_wg_restart=false
if ! ip link show "\$WG_IFACE" >/dev/null 2>&1; then
    need_wg_restart=true
elif ! ping -c 1 -W 2 "\$MASTER_IP" >/dev/null 2>&1; then
    # Only bounce the tunnel if the host has a default route (avoid flapping when offline).
    if ip route show default 2>/dev/null | grep -q '^default'; then
        need_wg_restart=true
    fi
fi

if [[ "\$need_wg_restart" == "true" ]]; then
    logger -t geodineum-wg-watchdog "Tunnel \${WG_IFACE} unreachable (master \${MASTER_IP}) — restarting wg-quick@\${WG_IFACE}"
    systemctl restart "wg-quick@\${WG_IFACE}.service" 2>/dev/null || true
fi

# If gnode-daemon is enabled on this node and stopped/failed, kick it back online.
if systemctl is-enabled --quiet gnode-daemon.service 2>/dev/null; then
    if ! systemctl is-active --quiet gnode-daemon.service 2>/dev/null; then
        logger -t geodineum-wg-watchdog "gnode-daemon inactive — starting gnode-daemon.service"
        systemctl start gnode-daemon.service 2>/dev/null || true
    fi
fi
EOF
chmod 0755 /usr/local/lib/geodineum/wg-watchdog.sh

# 3. Systemd service & timer
cat > /etc/systemd/system/geodineum-wg-watchdog.service <<EOF
[Unit]
Description=Geodineum WireGuard & gNode Reboot/Resume Watchdog
After=network-online.target wg-quick@${WG_IFACE}.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/geodineum/wg-watchdog.sh
EOF
chmod 0644 /etc/systemd/system/geodineum-wg-watchdog.service

cat > /etc/systemd/system/geodineum-wg-watchdog.timer <<'EOF'
[Unit]
Description=Geodineum WireGuard & gNode Watchdog Timer (every 60s)

[Timer]
OnBootSec=25s
OnUnitActiveSec=60s
AccuracySec=10s
Persistent=false

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/geodineum-wg-watchdog.timer

# Also harden remote-ValKey gnode-daemon.service to Restart=always if present
if [[ -f /etc/systemd/system/gnode-daemon.service ]] && [[ -r /etc/geodineum/bootstrap.env ]]; then
    _vh="$(sed -n 's/^VALKEY_HOST=//p' /etc/geodineum/bootstrap.env 2>/dev/null | head -n1 || true)"
    case "$_vh" in
        ""|127.0.0.1|localhost|::1) ;;
        *)
            sed -i 's/^Restart=on-failure$/Restart=always/' /etc/systemd/system/gnode-daemon.service 2>/dev/null || true
            sed -i -E 's/^StartLimitInterval(Sec)?=.*$/StartLimitIntervalSec=0/' /etc/systemd/system/gnode-daemon.service 2>/dev/null || true
            ;;
    esac
fi

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
    systemctl enable --now geodineum-wg-watchdog.timer >/dev/null 2>&1 || true
fi

echo "OK: Installed wg-quick@${WG_IFACE} resilience drop-in + geodineum-wg-watchdog.timer (master=${MASTER_IP})"
