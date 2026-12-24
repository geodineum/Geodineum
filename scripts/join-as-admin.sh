#!/bin/bash
# join-as-admin.sh — enroll a roaming admin workstation in the constellation mesh.
#
# What this is NOT: a serving worker node. It installs no daemon, no Apache/PHP,
# no local ValKey, registers no service and answers no relayed command — so you
# can connect and disconnect from behind any NAT without affecting estate liveness
# or load.
#
# What it gives you:
#   - Roaming WireGuard mesh tunnel (`wg-geodineum`, no ListenPort, keepalive=25)
#   - Revocable per-workstation ValKey operator identity (`gnode_operator_<name>`)
#     stored in `/etc/geodineum/credentials/valkey_operator.password` (0640) +
#     `/etc/geodineum/operator-identity.env` (never the master's root password!)
#   - `/usr/local/bin/geodineum` CLI + `valkey-cli`
#
# Preferred 1-command bundle mode (minted on the master via
# `sudo geodineum node add <name> roaming --tier admin`):
#   on the laptop:  sudo scripts/join-as-admin.sh --join ~/<name>.geodineum-bundle [--cli-from /path/to/Geodineum]
#   (also invoked automatically by `sudo ./install.sh --join ~/<name>.geodineum-bundle`)
#
# Manual mode (self-generated keypair):
#   on the laptop:  sudo scripts/join-as-admin.sh --master-pubkey "<key>" \
#                        --master-endpoint "<master_public_ip>:51820" --vpn-ip 10.66.0.9
#
# Verify or uninstall:
#   on the laptop:  sudo scripts/join-as-admin.sh --verify-only
#   on the laptop:  sudo scripts/join-as-admin.sh --uninstall
#
# Idempotent: in manual mode an existing private key is never regenerated.
set -uo pipefail

WG_IFACE=${WG_IFACE:-wg-geodineum}
WG_NETWORK=${WG_NETWORK:-10.66.0}
WG_PORT=${GEODINEUM_WG_PORT:-51820}
MASTER_IP="${WG_NETWORK}.1"
VALKEY_PORT=${VALKEY_PORT:-47445}
WG_DIR=/etc/wireguard
KEY_FILE="$WG_DIR/${WG_IFACE}.key"
CONF_FILE="$WG_DIR/${WG_IFACE}.conf"
CRED_DIR=${CRED_DIR:-/etc/geodineum/credentials}
CRED_GROUP=${CRED_GROUP:-geodineum-creds}
OP_ENV_FILE=/etc/geodineum/operator-identity.env
OP_PW_FILE="$CRED_DIR/valkey_operator.password"
CLI_LINK=/usr/local/bin/geodineum

MASTER_PUBKEY=""
MASTER_ENDPOINT=""
VPN_IP=""
NODE_NAME="$(hostname -s 2>/dev/null || echo admin)"
CLI_FROM=""
JOIN_BUNDLE=""
MODE=join
DRY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --join)            JOIN_BUNDLE=${2:?needs a bundle path}; shift 2 ;;
        --master-pubkey)   MASTER_PUBKEY=${2:?needs a key}; shift 2 ;;
        --master-endpoint) MASTER_ENDPOINT=${2:?needs host:port}; shift 2 ;;
        --vpn-ip)          VPN_IP=${2:?needs an address}; shift 2 ;;
        --name)            NODE_NAME=${2:?needs a name}; shift 2 ;;
        --cli-from)        CLI_FROM=${2:?needs a path}; shift 2 ;;
        --verify-only)     MODE=verify; shift ;;
        --uninstall)       MODE=uninstall; shift ;;
        --dry-run)         DRY=true; shift ;;
        -h|--help)         sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

hr() { printf '%s\n' "────────────────────────────────────────────────────────────────────────"; }
say() { printf '  %s\n' "$*"; }
die() { printf 'on the laptop: %s\n' "$*" >&2; exit 1; }

# --dry-run writes nothing, so it does not demand root.
[[ $EUID -eq 0 || "$DRY" == "true" ]] || die "this needs sudo (it writes $WG_DIR and brings up an interface)"

# ───────────────────────────────────────────────────────────── uninstall
if [[ "$MODE" == uninstall ]]; then
    hr; echo "on the laptop: removing roaming admin workstation enrollment"
    if [[ "$DRY" == "true" ]]; then
        say "[dry] would stop & disable wg-quick@${WG_IFACE}"
        say "[dry] would remove $CONF_FILE $KEY_FILE $KEY_FILE.pub"
        say "[dry] would remove $OP_PW_FILE $OP_ENV_FILE /etc/geodineum/bootstrap.env"
        say "[dry] would remove $CLI_LINK (if symlink)"
        exit 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "wg-quick@${WG_IFACE}" >/dev/null 2>&1 || true
    fi
    ip link delete "$WG_IFACE" 2>/dev/null || true
    rm -f "$CONF_FILE" "$KEY_FILE" "$KEY_FILE.pub" "$OP_PW_FILE" "$OP_ENV_FILE" /etc/geodineum/bootstrap.env
    [[ -L "$CLI_LINK" ]] && rm -f "$CLI_LINK"
    say "admin workstation disconnected and local credentials removed."
    say "on the master (to revoke server-side peer & operator ACL): sudo geodineum node remove ${NODE_NAME}"
    exit 0
fi

# ───────────────────────────────────────────────────────────── verify
verify() {
    local rc=0
    local target_ip="$MASTER_IP"
    [[ -r /etc/geodineum/bootstrap.env ]] && target_ip="$(sed -n 's/^VALKEY_HOST=//p' /etc/geodineum/bootstrap.env | tr -d '"' | head -1)"
    target_ip="${target_ip:-$MASTER_IP}"

    hr; echo "on the laptop: is this workstation on the mesh?"

    if ip link show "$WG_IFACE" >/dev/null 2>&1; then
        say "interface            $WG_IFACE up"
    else
        say "interface            $WG_IFACE ABSENT"; return 1
    fi

    local hs
    hs=$(wg show "$WG_IFACE" latest-handshakes 2>/dev/null | awk '{print $2}' | sort -rn | head -1)
    if [[ -n "$hs" && "$hs" != "0" ]]; then
        say "last handshake       $(( $(date +%s) - hs ))s ago"
    else
        say "last handshake       NEVER — the master has not accepted this peer"
        say "                     on the master: sudo geodineum node add $NODE_NAME roaming --pubkey \"\$(cat $KEY_FILE.pub)\""
        rc=1
    fi

    if ping -c1 -W2 "$target_ip" >/dev/null 2>&1; then
        say "master reachable     $target_ip"
    else
        say "master reachable     NO ($target_ip did not answer ping)"; rc=1
    fi

    [[ -x "$CLI_LINK" ]] && say "cli                  $CLI_LINK" || { say "cli                  ABSENT"; rc=1; }

    # Prefer the revocable per-workstation operator identity; fall back to legacy dashboard cred.
    local cred="" op_user=""
    if [[ -r "$OP_PW_FILE" ]]; then
        cred="$OP_PW_FILE"
        if [[ -r "$OP_ENV_FILE" ]]; then
            op_user="$(sed -n 's/^VALKEY_OPERATOR_USER=//p' "$OP_ENV_FILE" | tr -d '"' | head -1)"
        fi
    else
        cred=$(find "$CRED_DIR" -maxdepth 1 -type f -name '*dash*' 2>/dev/null | head -1)
    fi

    if [[ -n "$cred" ]]; then
        say "credential           present (${op_user:-legacy-default}), mode $(stat -c '%a %U:%G' "$cred")"
        if command -v valkey-cli >/dev/null 2>&1 || command -v redis-cli >/dev/null 2>&1; then
            local cli; cli=$(command -v valkey-cli 2>/dev/null || command -v redis-cli)
            local -a auth_args=()
            [[ -n "$op_user" ]] && auth_args=(--user "$op_user")
            if REDISCLI_AUTH=$(<"$cred") "$cli" --no-auth-warning -h "$target_ip" -p "$VALKEY_PORT" "${auth_args[@]}" PING >/dev/null 2>&1; then
                say "valkey               PONG from $target_ip:$VALKEY_PORT as ${op_user:-default}"
            else
                say "valkey               NO ANSWER from $target_ip:$VALKEY_PORT as ${op_user:-default}"; rc=1
            fi
        fi
    else
        say "credential           ABSENT — enroll with a --tier admin bundle or copy a credential"
        rc=1
    fi
    hr
    [[ $rc -eq 0 ]] && echo "on the mesh. This workstation registers nothing and answers nothing." \
                    || echo "not yet complete — the lines marked above say what is missing."
    return $rc
}

[[ "$MODE" == verify ]] && { verify; exit $?; }

# ───────────────────────────────────────────────────────────── bundle mode
if [[ -n "$JOIN_BUNDLE" ]]; then
    [[ -r "$JOIN_BUNDLE" ]] || die "cannot read bundle: $JOIN_BUNDLE"
    RAW_BUNDLE="$(tr -d '[:space:]' < "$JOIN_BUNDLE" | base64 -d 2>/dev/null)" \
        || die "bundle is not valid base64: $JOIN_BUNDLE"
    [[ "$RAW_BUNDLE" == *"===GEODINEUM-CONSTELLATION-BUNDLE-V2==="* ]] \
        || die "expected GEODINEUM-CONSTELLATION-BUNDLE-V2 in $JOIN_BUNDLE"

    _b_name="$(awk '/^---WIREGUARD---/{exit} /^name=/{sub(/^name=/,"");print;exit}' <<<"$RAW_BUNDLE")"
    _b_master="$(awk '/^---WIREGUARD---/{exit} /^master_ip=/{sub(/^master_ip=/,"");print;exit}' <<<"$RAW_BUNDLE")"
    _b_vpn="$(awk '/^---WIREGUARD---/{exit} /^vpn_ip=/{sub(/^vpn_ip=/,"");print;exit}' <<<"$RAW_BUNDLE")"
    _b_tier="$(awk '/^---WIREGUARD---/{exit} /^tier=/{sub(/^tier=/,"");print;exit}' <<<"$RAW_BUNDLE")"
    _b_wg="$(awk '/^---WIREGUARD---/{f=1;next} /^---VALKEY_/{exit} f{print}' <<<"$RAW_BUNDLE")"
    _b_user="$(awk '/^---VALKEY_NODE_USER---/{f=1;next} /^---/{exit} f{print}' <<<"$RAW_BUNDLE" | tr -d '[:space:]')"
    _b_pw="$(awk '/^---VALKEY_NODE_PASSWORD---/{f=1;next} /^===/ || /^---/{exit} f{print}' <<<"$RAW_BUNDLE" | tr -d '[:space:]')"

    [[ -n "$_b_wg" && -n "$_b_master" && -n "$_b_user" && -n "$_b_pw" ]] \
        || die "bundle is missing WireGuard config, master_ip, or operator credential"
    [[ -z "$_b_tier" || "$_b_tier" == "admin" ]] \
        || die "bundle tier is '${_b_tier}' (expected 'admin' for join-as-admin.sh)"

    NODE_NAME="${_b_name:-$NODE_NAME}"
    MASTER_IP="$_b_master"
    VPN_IP="$_b_vpn"

    hr; echo "on the laptop: enrolling roaming admin workstation '${NODE_NAME}' from bundle"
    say "vpn_ip        ${VPN_IP} -> master ${MASTER_IP}:${VALKEY_PORT}"
    say "identity      ${_b_user} (revocable via 'sudo geodineum node remove ${NODE_NAME}' on master)"

    if [[ "$DRY" == "true" ]]; then
        say "[dry] would ensure wireguard-tools + valkey-cli"
        say "[dry] would write $CONF_FILE (0600 root:root) and start wg-quick@${WG_IFACE}"
        say "[dry] would write $OP_PW_FILE (0640) and $OP_ENV_FILE (VALKEY_OPERATOR_USER=${_b_user})"
        say "[dry] would write /etc/geodineum/bootstrap.env (VALKEY_HOST=${MASTER_IP})"
        [[ -n "$CLI_FROM" ]] && say "[dry] would link $CLI_LINK -> $CLI_FROM/geodineum"
        say "[dry] would shred & remove $JOIN_BUNDLE after applying"
        exit 0
    fi

    # 1. dependencies
    need=()
    command -v wg >/dev/null 2>&1 || need+=(wireguard-tools)
    command -v valkey-cli >/dev/null 2>&1 || command -v redis-cli >/dev/null 2>&1 || need+=(valkey-tools)
    if [[ ${#need[@]} -gt 0 ]] && command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq "${need[@]}" || die "install failed: ${need[*]}"
    fi

    # 2. WireGuard roaming tunnel
    install -d -m 0700 -o root -g root "$WG_DIR"
    tmp="$(mktemp)"; chmod 0600 "$tmp"
    printf '%s\n' "$_b_wg" > "$tmp"
    mv "$tmp" "$CONF_FILE"; chmod 0600 "$CONF_FILE"; chown root:root "$CONF_FILE"
    systemctl enable --now "wg-quick@${WG_IFACE}" >/dev/null 2>&1 \
        || systemctl restart "wg-quick@${WG_IFACE}" >/dev/null 2>&1 \
        || die "wg-quick@${WG_IFACE} failed to start"
    say "wg-quick@${WG_IFACE} active"

    # 3. Revocable operator credential + bootstrap.env (zero daemons)
    install -d -m 0755 -o root -g root /etc/geodineum
    install -d -m 0750 -o root -g root "$CRED_DIR"
    getent group "$CRED_GROUP" >/dev/null 2>&1 && chgrp "$CRED_GROUP" "$CRED_DIR"
    ( umask 077; printf '%s\n' "$_b_pw" > "$OP_PW_FILE" )
    chown "root:${CRED_GROUP}" "$OP_PW_FILE" 2>/dev/null || chown root:root "$OP_PW_FILE"
    chmod 0640 "$OP_PW_FILE"
    cat > "$OP_ENV_FILE" <<EOF
VALKEY_OPERATOR_USER=${_b_user}
VALKEY_OPERATOR_PASSWORD_FILE=${OP_PW_FILE}
EOF
    chmod 0644 "$OP_ENV_FILE"
    cat > /etc/geodineum/bootstrap.env <<EOF
VALKEY_HOST=${MASTER_IP}
VALKEY_PORT=${VALKEY_PORT}
VALKEY_CREDS_PATH=${CRED_DIR}
VALKEY_USER=${_b_user}
VALKEY_PASSWORD_FILE=${OP_PW_FILE}
EOF
    chmod 0644 /etc/geodineum/bootstrap.env

    # 4. CLI link
    if [[ -n "$CLI_FROM" && -x "$CLI_FROM/geodineum" ]]; then
        ln -sfn "$CLI_FROM/geodineum" "$CLI_LINK"
        say "linked $CLI_LINK -> $CLI_FROM/geodineum"
    fi

    # 5. Shred single-use bundle
    shred -u "$JOIN_BUNDLE" 2>/dev/null || rm -f "$JOIN_BUNDLE"
    say "shredded applied bundle: $JOIN_BUNDLE"

    verify
    exit $?
fi

# ───────────────────────────────────────────────────────────── manual mode
[[ -n "$MASTER_PUBKEY"   ]] || die "--master-pubkey is required (or pass --join <bundle>)"
[[ -n "$MASTER_ENDPOINT" ]] || die "--master-endpoint is required, as <master_public_ip>:$WG_PORT"
[[ -n "$VPN_IP"          ]] || die "--vpn-ip is required; pick a free ${WG_NETWORK}.x the master has not assigned"

# ───────────────────────────────────────────────────── 1. dependencies
hr; echo "on the laptop: 1. the two tools this needs, and nothing else"
need=()
command -v wg      >/dev/null 2>&1 || need+=(wireguard-tools)
command -v valkey-cli >/dev/null 2>&1 || command -v redis-cli >/dev/null 2>&1 || need+=(valkey-tools)
if [[ ${#need[@]} -gt 0 ]]; then
    say "missing: ${need[*]}"
    if [[ "$DRY" == "true" ]]; then
        say "[dry] would install them"
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq "${need[@]}" \
            || die "install failed — install ${need[*]} by hand and re-run"
        say "installed: ${need[*]}"
    else
        die "no apt-get here; install ${need[*]} by hand and re-run"
    fi
else
    say "wireguard-tools and a valkey client are present"
fi

# ─────────────────────────────────────────────────────── 2. keypair
hr; echo "on the laptop: 2. this workstation's key"
[[ "$DRY" == "true" ]] || install -d -m 0700 -o root -g root "$WG_DIR"
if [[ -s "$KEY_FILE" ]]; then
    say "keeping the existing key — regenerating it would orphan the master's peer entry"
else
    if [[ "$DRY" == "true" ]]; then
        say "[dry] would generate $KEY_FILE"
    else
        (umask 077; wg genkey > "$KEY_FILE") || die "wg genkey failed"
        chmod 0600 "$KEY_FILE"; chown root:root "$KEY_FILE"
        say "generated $KEY_FILE ($(stat -c '%a %U:%G' "$KEY_FILE"))"
    fi
fi
if [[ "$DRY" != "true" ]]; then
    wg pubkey < "$KEY_FILE" > "$KEY_FILE.pub" || die "wg pubkey failed"
    chmod 0644 "$KEY_FILE.pub"
    PUBKEY=$(<"$KEY_FILE.pub")
else
    PUBKEY="<generated-on-a-real-run>"
fi

# ──────────────────────────────────────────────── 3. the master's turn
hr; echo "on the laptop: 3. membership is granted by the master, never taken"
echo
echo "  on the master: sudo geodineum node add $NODE_NAME roaming --pubkey \"$PUBKEY\""
echo
say "'roaming' means no static Endpoint is written for this peer; WireGuard learns"
say "this workstation's address from the first authenticated packet it sends."
echo
if [[ "$DRY" != "true" ]]; then
    read -r -p "  press enter once that has run on the master (ctrl-c to stop here) " _
fi

# ────────────────────────────────────────────────────────── 4. tunnel
hr; echo "on the laptop: 4. the tunnel"
if [[ "$DRY" == "true" ]]; then
    say "[dry] would write $CONF_FILE for ${VPN_IP}/24 → ${MASTER_ENDPOINT}"
else
    tmp=$(mktemp); chmod 0600 "$tmp"
    {
        printf '[Interface]\n'
        printf 'Address = %s/24\n' "$VPN_IP"
        printf 'PrivateKey = %s\n\n' "$(<"$KEY_FILE")"
        printf '[Peer]\n# Constellation master\n'
        printf 'PublicKey = %s\n' "$MASTER_PUBKEY"
        printf 'Endpoint = %s\n' "$MASTER_ENDPOINT"
        printf 'AllowedIPs = %s.0/24\n' "$WG_NETWORK"
        printf 'PersistentKeepalive = 25\n'
    } > "$tmp"
    mv "$tmp" "$CONF_FILE"; chmod 0600 "$CONF_FILE"; chown root:root "$CONF_FILE"
    say "wrote $CONF_FILE ($(stat -c '%a %U:%G' "$CONF_FILE"))"

    systemctl enable --now "wg-quick@${WG_IFACE}" >/dev/null 2>&1 \
        || systemctl restart "wg-quick@${WG_IFACE}" >/dev/null 2>&1 \
        || die "wg-quick@${WG_IFACE} would not start — journalctl -u wg-quick@${WG_IFACE}"
    say "wg-quick@${WG_IFACE} $(systemctl is-active "wg-quick@${WG_IFACE}" 2>/dev/null)"
fi

# ───────────────────────────────────────────────────────────── 5. cli
hr; echo "on the laptop: 5. the CLI"
if [[ -n "$CLI_FROM" ]]; then
    if [[ -x "$CLI_FROM/geodineum" ]]; then
        [[ "$DRY" == "true" ]] && say "[dry] would link $CLI_LINK → $CLI_FROM/geodineum" || {
            ln -sfn "$CLI_FROM/geodineum" "$CLI_LINK"
            say "linked $CLI_LINK → $CLI_FROM/geodineum"
        }
    else
        say "no executable 'geodineum' under $CLI_FROM — skipping the link"
    fi
elif [[ -x "$CLI_LINK" ]]; then
    say "already present at $CLI_LINK"
else
    say "not installed. Clone the installer repo on this laptop and re-run with"
    say "  --cli-from /path/to/Geodineum"
fi

# ────────────────────────────────────────────────────── 6. credential
hr; echo "on the laptop: 6. the credential — prefer a --tier admin bundle for revocable operator access"
if [[ "$DRY" == "true" ]]; then
    say "[dry] would create $CRED_DIR mode 0750, group $CRED_GROUP"
else
    [[ -d "$CRED_DIR" ]] || install -d -m 0751 "$CRED_DIR" 2>/dev/null
    getent group "$CRED_GROUP" >/dev/null 2>&1 && chgrp "$CRED_GROUP" "$CRED_DIR" 2>/dev/null
    say "directory $CRED_DIR ($(stat -c '%a %U:%G' "$CRED_DIR" 2>/dev/null))"
fi
echo
say "TIP: For full revocable operator access, enroll from the master with:"
echo "  on the master:  sudo geodineum node add $NODE_NAME roaming --tier admin"
echo "  on the laptop:  sudo ./install.sh --join ~/${NODE_NAME}.geodineum-bundle --yes"

# ────────────────────────────────────────────────────────── 7. verify
if [[ "$DRY" == "true" ]]; then
    hr; echo "dry run: nothing was written."
    exit 0
fi
verify
rc=$?
hr
echo "This workstation is a client of the mesh. It registered nothing, it holds no"
echo "writer lease, and no entity was added to the topology — so the estate's"
echo "liveness census and the load axis do not change because of it."
exit $rc
