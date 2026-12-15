#!/bin/bash
# geoblock.sh: drop new inbound connections from whole countries (default CN + KP) on this host.
#
# Source: APNIC's delegated stats, the registry both countries allocate from, checked against its
# published MD5. Enforced by its own nftables table (inet geoblock), so ufw, fail2ban and other firewall hooks
# never touch it and it reloads atomically. Only NEW/INVALID packets are dropped, so replies to
# connections this host opened itself still arrive. A weekly timer refreshes the lists; a refresh
# that downloads fewer prefixes than a sane floor keeps the previous lists.
#
# Registry country is where a block was allocated, not where a packet came from: VPNs, proxies and
# foreign clouds rented by anyone pass, and a block allocated in CN but routed elsewhere is caught.
#
# Dry run by default. Run as root on the host to protect (each node separately if wanted).
#
#   sudo scripts/geoblock.sh                      # fetch, build, check, print the plan
#   sudo scripts/geoblock.sh --apply              # install, load, enable boot + weekly refresh
#   sudo scripts/geoblock.sh --status             # counters and set sizes
#   sudo scripts/geoblock.sh --remove             # unload and uninstall everything
#   sudo GEOBLOCK_COUNTRIES="CN KP HK MO" scripts/geoblock.sh --apply
set -euo pipefail

MODE=plan
case "${1:-}" in
    --apply)   MODE=apply ;;
    --refresh) MODE=refresh ;;
    --status)  MODE=status ;;
    --remove)  MODE=remove ;;
    "")        MODE=plan ;;
    *) echo "usage: $0 [--apply|--status|--remove]" >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }

HOST=$(hostname -s)
say() { printf '[on %s] %s\n' "$HOST" "$*"; }

NFT=/usr/sbin/nft
CURL=/usr/bin/curl
PY=/usr/bin/python3
for b in "$NFT" "$CURL" "$PY" /usr/bin/md5sum /usr/bin/who /usr/bin/systemctl; do
    [[ -x $b ]] || { echo "missing $b" >&2; exit 1; }
done

COUNTRIES=${GEOBLOCK_COUNTRIES:-CN KP}
MIN_PREFIXES=${GEOBLOCK_MIN_PREFIXES:-1000}
URL=https://ftp.apnic.net/stats/apnic/delegated-apnic-latest
ETC=/etc/geoblock
RULESET=$ETC/geoblock.nft
BIN=/usr/local/sbin/geoblock
UNIT=/etc/systemd/system/geoblock.service
RUNIT=/etc/systemd/system/geoblock-refresh.service
TIMER=/etc/systemd/system/geoblock-refresh.timer

if [[ $MODE == status ]]; then
    if $NFT list table inet geoblock >/dev/null 2>&1; then
        $NFT list chain inet geoblock input
        for s in v4 v6; do
            printf '%s prefixes: ' "$s"
            $NFT -j list set inet geoblock "$s" | $PY -c 'import json,sys; d=json.load(sys.stdin)["nftables"]; print(sum(len(x["set"].get("elem",[])) for x in d if "set" in x))'
        done
    else
        say "table inet geoblock is not loaded"
    fi
    systemctl --no-pager status geoblock.service geoblock-refresh.timer 2>/dev/null | grep -E '●|Active|Trigger' || true
    exit 0
fi

if [[ $MODE == remove ]]; then
    systemctl disable --now geoblock-refresh.timer geoblock.service 2>/dev/null || true
    $NFT delete table inet geoblock 2>/dev/null || true
    rm -f "$UNIT" "$RUNIT" "$TIMER" "$BIN"
    rm -rf "$ETC"
    systemctl daemon-reload
    say "removed: table unloaded, units, $BIN and $ETC deleted"
    exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

say "fetching $URL"
$CURL -fsS --max-time 120 -o "$WORK/delegated" "$URL"
$CURL -fsS --max-time 30 -o "$WORK/delegated.md5" "$URL.md5"
want=$(grep -oE '[0-9a-f]{32}' "$WORK/delegated.md5" | head -1)
have=$(md5sum "$WORK/delegated" | cut -d' ' -f1)
[[ -n $want && $want == "$have" ]] || { echo "MD5 mismatch (want '$want', have '$have'); nothing changed" >&2; exit 1; }
say "checksum ok"

# One ruleset file: create-then-delete-then-define makes the reload a single atomic transaction.
$PY - "$WORK/delegated" "$WORK/geoblock.nft" "$COUNTRIES" "$MIN_PREFIXES" <<'PY'
import ipaddress, sys
src, out, countries, floor = sys.argv[1], sys.argv[2], set(sys.argv[3].split()), int(sys.argv[4])
v4, v6 = [], []
seen = set()
for line in open(src):
    f = line.strip().split('|')
    if len(f) < 7 or f[1] not in countries or f[6] not in ('allocated', 'assigned'):
        continue
    seen.add(f[1])
    if f[2] == 'ipv4':
        start = ipaddress.IPv4Address(f[3])
        v4 += ipaddress.summarize_address_range(start, start + int(f[4]) - 1)
    elif f[2] == 'ipv6':
        v6.append(ipaddress.IPv6Network(f'{f[3]}/{f[4]}'))
if countries - seen:
    sys.exit(f'no prefixes for {sorted(countries - seen)}; refusing')
v4 = list(ipaddress.collapse_addresses(v4))
v6 = list(ipaddress.collapse_addresses(v6))
if len(v4) + len(v6) < floor:
    sys.exit(f'only {len(v4) + len(v6)} prefixes for {sorted(countries)}, below the floor of {floor}; refusing')
def elems(nets):
    return ',\n            '.join(str(n) for n in nets) if nets else ''
def setdef(name, typ, nets):
    body = f'        elements = {{\n            {elems(nets)}\n        }}\n' if nets else ''
    return f'    set {name} {{\n        type {typ}\n        flags interval\n{body}    }}\n'
with open(out, 'w') as o:
    o.write('table inet geoblock\ndelete table inet geoblock\ntable inet geoblock {\n')
    o.write(setdef('v4', 'ipv4_addr', v4))
    o.write(setdef('v6', 'ipv6_addr', v6))
    o.write('    chain input {\n'
            '        type filter hook input priority -10; policy accept;\n'
            '        ct state established,related accept\n'
            '        ip saddr @v4 counter drop\n'
            '        ip6 saddr @v6 counter drop\n'
            '    }\n}\n')
with open(out + '.count', 'w') as o:
    o.write(f'{len(v4)} {len(v6)}\n')
PY
read -r n4 n6 < "$WORK/geoblock.nft.count"
say "built: $n4 IPv4 + $n6 IPv6 prefixes for: $COUNTRIES"

$NFT -c -f "$WORK/geoblock.nft"
say "nft syntax check ok"

# Never cut the operator off: refuse if a logged-in session's address falls inside the new sets.
peers=$(who | grep -oE '\([^)]+\)' | tr -d '()' | sort -u)
$PY - "$WORK/geoblock.nft" $peers <<'PY'
import ipaddress, re, sys
nets = [ipaddress.ip_network(m) for m in re.findall(r'([0-9a-f:.]+/\d+)', open(sys.argv[1]).read())]
bad = []
for p in sys.argv[2:]:
    try:
        a = ipaddress.ip_address(p.split('%')[0])
    except ValueError:
        continue
    if any(a.version == n.version and a in n for n in nets):
        bad.append(p)
if bad:
    sys.exit('refusing: connected peer(s) inside the block: ' + ', '.join(bad))
PY
say "no logged-in session (${peers//$'\n'/, }) is inside the block"

if [[ $MODE == plan ]]; then
    say "dry run, nothing changed. --apply would:"
    say "  install $BIN (0750) and $RULESET (0640)"
    say "  load table inet geoblock (drops NEW/INVALID from $n4 + $n6 prefixes)"
    say "  enable geoblock.service (boot) and geoblock-refresh.timer (weekly)"
    exit 0
fi

install -d -m 0750 "$ETC"
install -m 0640 "$WORK/geoblock.nft" "$RULESET.new"
mv -f "$RULESET.new" "$RULESET"
$NFT -f "$RULESET"
say "loaded table inet geoblock"

if [[ $MODE == refresh ]]; then
    exit 0
fi

install -m 0750 "$0" "$BIN"
cat > "$UNIT" <<UNITEOF
[Unit]
Description=Country block (nftables table inet geoblock)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NFT -f $RULESET
ExecStop=$NFT delete table inet geoblock

[Install]
WantedBy=multi-user.target
UNITEOF
cat > "$RUNIT" <<UNITEOF
[Unit]
Description=Refresh country block lists from APNIC
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="GEOBLOCK_COUNTRIES=$COUNTRIES"
ExecStart=$BIN --refresh
UNITEOF
cat > "$TIMER" <<UNITEOF
[Unit]
Description=Weekly country block refresh

[Timer]
OnCalendar=Sun 04:30
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNITEOF
chmod 0640 "$UNIT" "$RUNIT" "$TIMER"
systemctl daemon-reload
systemctl enable geoblock.service >/dev/null
systemctl enable --now geoblock-refresh.timer >/dev/null
say "enabled geoblock.service (boot) and geoblock-refresh.timer (weekly)"
say "verify:   sudo $BIN --status"
say "undo:     sudo $BIN --remove"
