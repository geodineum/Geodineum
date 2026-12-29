# GeoMesh Zero-Trust Volunteer GPU Guide (MAN-014 A4)

This guide is safe to share with friends contributing off-hours GPU compute to a GeoMesh constellation.

## What Runs on Your Machine (Zero-Trust Guarantee)

- **Zero internal access**: Your machine receives **zero** ValKey credentials, **zero** WireGuard VPN keys, **zero** access to private networks, and **zero** private data/prompts.
- **Zero open ports**: All communication is outbound-only HTTPS (port 443) to `https://mesh.geodineum.com`. Works behind home NAT, Wi-Fi, and CGNAT with no port forwarding.
- **Middle layers only (`shard-volunteer`)**: Your GPU only processes quantized middle-layer activation tensors (`L_a..L_b`) — never raw text prompts or output tokens.
- **Gaming & thermal preemption**: Automatically pauses and releases VRAM when you launch a game (non-geomesh GPU process or GPU util > 25%), unplug AC power on a laptop, exceed 80°C, or step outside your configured off-hours schedule.
- **Sandboxed**: Runs as an unprivileged `geomesh` system user (`ProtectHome=true`, `ProtectSystem=strict`, `NoNewPrivileges=true`).
- **1-command clean removal**: `sudo geomesh-join uninstall --yes` stops all services, shreds all device-born keys, deletes all cached `.tq19` shards, and removes the `geomesh` user cleanly.

---

## 1. Linux (Native) or Windows 11 (WSL2 Ubuntu)

### Prerequisites
- Linux x86_64/arm64 (or Windows 11 with WSL2 Ubuntu + latest NVIDIA Game Ready / Studio driver).
- Single-use invite token (`gmj1:...`, valid for 15 minutes) from the constellation operator.

### Join (1 Command)

```bash
git clone https://github.com/geodineum/Geodineum.git ~/Geodineum
cd ~/Geodineum
sudo ./scripts/geomesh-join.sh join 'gmj1:<PASTE_TOKEN_HERE>' \
  --mode shard-volunteer \
  --broker https://mesh.geodineum.com \
  --gpu auto \
  --max-vram-pct 80 \
  --schedule 23:00-08:00
```

*(Equivalent via the main installer: `sudo ./install.sh --deploy-tier volunteer-gpu --volunteer-invite 'gmj1:...' --schedule 23:00-08:00`.)*

### Check Status & Verify Zero-Trust Isolation

```bash
geomesh-join status
geomesh-join audit
```

### Instant Pause Before Gaming / Resume After

```bash
sudo geomesh-join pause
sudo geomesh-join resume
```

### Complete Clean Uninstall (0 Keys, 0 Services, 0 Shards)

```bash
sudo geomesh-join uninstall --yes
rm -rf ~/Geodineum
```

---

## 2. Windows 11 Quick-Start Notes (WSL2)

1. Open PowerShell (Admin) and ensure WSL2 + Ubuntu is installed: `wsl --install -d Ubuntu`.
2. Ensure systemd is enabled inside WSL2 (`/etc/wsl.conf` contains `[boot]` + `systemd=true`; restart WSL with `wsl --shutdown`).
3. Verify NVIDIA GPU passthrough inside Ubuntu: `nvidia-smi` should show your RTX GPU.
4. Run the 1-command join above inside Ubuntu. When you launch a Windows game, `nvidia-smi` reports GPU activity and `geomesh-preempt-watchdog` pauses volunteering and releases VRAM automatically (or run `wsl sudo geomesh-join pause` from a desktop shortcut).
