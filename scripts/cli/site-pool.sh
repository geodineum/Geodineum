#!/bin/bash
# geodineum site pool — move one site onto its own PHP-FPM pool and Unix user, check it, or move it back.
set -euo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../../lib/site-pool.sh
source "$HERE/../../lib/site-pool.sh"
HOST="on $(hostname -s):"

usage() {
    cat <<'EOF'
Usage: sudo geodineum site pool <site_id> [plan|apply|verify|revert|show] [options]

  plan      (default) print what apply would do
  apply     create the site user, its pool and socket, point the site's vhosts at it
  verify    check the pool serves the site and the site reads only its own credential
  revert    point the vhosts back at the shared pool and remove the record (--purge also removes the user)
  show      print the record

Options (apply; stored in /etc/geodineum/web/<site_id>.env and reused by later runs):
  --docroot <dir>       a docroot of this site id; repeat for a preview copy (default /var/www/<domain from id>)
  --extra-basedir <dir> extra read-only path added to open_basedir (repeat as needed; e.g. /opt/geodineum/Geodine-FrontEnd)
  --kind wp|standalone
  --ext | --no-ext    let the site load optional extensions (GEODINEUM_EXTENSIONS_DIR / GEODINEUM_EXTENSIONS_GROUP), or stop it
  --no-dash           take the site user out of geodineum-dash (kept for old records; every apply
                      does it). There is no --dash: that token reads every key, every site's
                      secrets included, so a site's PHP never holds it
  --max-children <n>    default 8
  --upload-limit-mb <n> raise pool post_max_size/upload_max_filesize (e.g. 272 for Cartridge Hub)
  --php <x.y>           move the pool to this PHP (kept in the record; a new record starts on the
                      version that serves the shared pool, never on another one merely installed)
  --no-basedir        leave open_basedir off (to tell its breakage apart from the user switch)
EOF
}

ID="${1:-}"
[[ -z "$ID" || "$ID" == -h || "$ID" == --help ]] && { usage; [[ -z "$ID" ]] && exit 2; exit 0; }
[[ "$ID" =~ ^[a-z0-9_]+$ ]] || { echo "site_id must be [a-z0-9_]+" >&2; exit 2; }
shift
ACTION=plan; [[ $# -gt 0 && "$1" != --* ]] && { ACTION="$1"; shift; }
DOCROOTS=() EXTRA_BASEDIRS=() KIND="" PRO="" DASH="" MAXC="" UPLOAD_MB="" BASEDIR="" PURGE=0 PHPARG=
while [[ $# -gt 0 ]]; do case "$1" in
    --docroot) DOCROOTS+=("${2%/}"); shift 2 ;;
    --extra-basedir) EXTRA_BASEDIRS+=("${2%/}"); shift 2 ;;
    --kind) KIND="$2"; shift 2 ;;
    --ext|--pro) PRO=1; shift ;;
    --no-ext|--no-pro) PRO=0; shift ;;
    --dash) echo "--dash: a site's PHP never holds the dashboard credential (it reads every key, every site's secrets included)" >&2; exit 2 ;;
    --no-dash) DASH=0; shift ;;
    --max-children) MAXC="$2"; shift 2 ;;
    --upload-limit-mb) UPLOAD_MB="$2"; [[ "$UPLOAD_MB" =~ ^[0-9]+$ ]] || { echo "--upload-limit-mb <int>" >&2; exit 2; }; shift 2 ;;
    --php) PHPARG="$2"; [[ "$PHPARG" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "--php x.y" >&2; exit 2; }; shift 2 ;;
    --no-basedir) BASEDIR=0; shift ;;
    --purge) PURGE=1; shift ;;
    *) usage; exit 2 ;;
esac; done
[[ "$ACTION" =~ ^(plan|apply|verify|revert|show)$ ]] || { usage; exit 2; }
[[ $EUID -eq 0 || "$ACTION" == plan || "$ACTION" == show ]] || { echo "$HOST needs root: sudo geodineum site pool $ID $ACTION" >&2; exit 1; }

U="$(site_pool_user "$ID")"
REC="$SITE_POOL_RECORDS/$ID.env"
SOCK="/run/php/site-$ID.sock"
CRED="$SITE_POOL_CREDS/valkey_client_$ID.password"
INC="$SITE_POOL_APACHE/php-$ID.conf"
APPLY=0; [[ "$ACTION" == apply ]] && APPLY=1

say() { echo "$HOST [site pool $ID] $*"; }
run() { echo "  + $*"; if (( APPLY )); then "$@"; fi; }

load_record() {
    if site_pool_read "$REC" 2>/dev/null; then :; else
        SP_SITE_ID="$ID" SP_SITE_USER="$U" SP_KIND="" SP_DOCROOTS="" SP_PRO=0 SP_DASH=0 SP_MAX_CHILDREN="" SP_BASEDIR=1 SP_EXTRA_BASEDIR="" SP_CRED_OWNER_BEFORE="" SP_PHP="" SP_UPLOAD_LIMIT_MB=""
    fi
    [[ -n "$PHPARG" ]] && SP_PHP="$PHPARG"
    if [[ -z "$SP_PHP" ]]; then
        local f; for f in /etc/php/*/fpm/pool.d/site-"$ID".conf; do [[ -f "$f" ]] && SP_PHP="$(cut -d/ -f4 <<< "$f")"; done
    fi
    [[ -z "$SP_PHP" ]] && SP_PHP="$(site_pool_phpv)"
    PHPV="$SP_PHP"; FPM="php${PHPV}-fpm"; POOL="/etc/php/$PHPV/fpm/pool.d/site-$ID.conf"
    (( ${#DOCROOTS[@]} )) && SP_DOCROOTS="${DOCROOTS[*]}"
    [[ -z "$SP_DOCROOTS" ]] && SP_DOCROOTS="/var/www/$(sed 's/_/./g' <<< "$ID")"
    [[ -n "$KIND" ]] && SP_KIND="$KIND"
    if [[ -z "$SP_KIND" ]]; then
        SP_KIND=standalone
        for d in $SP_DOCROOTS; do [[ -f "$d/wp-config.php" || -f "$d/public_html/wp-config.php" ]] && SP_KIND=wp; done
    fi
    [[ "$SP_KIND" == standalone && -z "$SP_WRITABLE" ]] && SP_WRITABLE="uploads"
    [[ -n "$PRO" ]] && SP_PRO="$PRO"
    # A web pool never reads the dashboard credential: an older record's DASH="1" is cleared here.
    SP_DASH=0
    [[ -n "$MAXC" ]] && SP_MAX_CHILDREN="$MAXC"
    [[ -n "$UPLOAD_MB" ]] && SP_UPLOAD_LIMIT_MB="$UPLOAD_MB"
    [[ -n "$BASEDIR" ]] && SP_BASEDIR="$BASEDIR"
    if [[ "$SP_KIND" == wp ]]; then
        # shellcheck disable=SC2086
        local detected; detected="$(site_pool_detect_extra $SP_DOCROOTS)"
        if (( ${#EXTRA_BASEDIRS[@]} )); then
            SP_EXTRA_BASEDIR="$(printf '%s\n' $detected "${EXTRA_BASEDIRS[@]}" | sed '/^$/d' | sort -u | tr '\n' ' ' | sed 's/ $//')"
        else
            SP_EXTRA_BASEDIR="$detected"
        fi
    elif (( ${#EXTRA_BASEDIRS[@]} )); then
        SP_EXTRA_BASEDIR="$(printf '%s\n' "${EXTRA_BASEDIRS[@]}" | sed '/^$/d' | sort -u | tr '\n' ' ' | sed 's/ $//')"
    fi
    SP_SITE_USER="$U"
    return 0
}

write_record() {
    install -d -m 0750 -o root -g root "$SITE_POOL_RECORDS"
    umask 027
    cat > "$REC" <<EOF
SITE_ID="$SP_SITE_ID"
SITE_USER="$SP_SITE_USER"
KIND="$SP_KIND"
DOCROOTS="$SP_DOCROOTS"
WRITABLE="$SP_WRITABLE"
PRO="$SP_PRO"
DASH="$SP_DASH"
MAX_CHILDREN="${SP_MAX_CHILDREN:-8}"
BASEDIR="$SP_BASEDIR"
EXTRA_BASEDIR="$SP_EXTRA_BASEDIR"
CRED_OWNER_BEFORE="$SP_CRED_OWNER_BEFORE"
PHP="$SP_PHP"
UPLOAD_LIMIT_MB="${SP_UPLOAD_LIMIT_MB:-}"
EOF
    chmod 0640 "$REC"
}

_sp_safe_fs() {
    local cand
    for cand in "$HERE/../../lib/safe-fs.py" "/usr/local/lib/geodineum/safe-fs.py"; do
        if [[ -f "$cand" && ! -L "$cand" ]]; then
            if [[ $EUID -eq 0 && "$(/usr/bin/stat -c %U "$cand" 2>/dev/null)" != root ]]; then
                echo "STOP: refusing non-root safe-fs helper: $cand" >&2
                continue
            fi
            (cd / && /usr/bin/python3 -I "$cand" "$@")
            return $?
        fi
    done
    echo "STOP: safe-fs.py helper not found — refusing insecure path-based traversal" >&2
    return 1
}

traverse_acl() {   # <dir> -> u:$U:--x unless the user already passes
    [[ -d "$1" && ! -L "$1" ]] || return 0
    runuser -u "$U" -- test -x "$1" 2>/dev/null || setfacl -m "u:$U:--x" "$1"
}

tree_acl() {   # <docroot> (FD-relative via safe-fs.py; zero TOCTOU)
    _sp_safe_fs setfacl-tree "$1" --acl-op m --spec "u:$U:rX" --exclude-name '.htaccess' 2>/dev/null || true
    _sp_safe_fs setfacl-tree "$1" --acl-op m --default --spec "u:$U:rX,o::---" --type d 2>/dev/null || true
}

EXT_DIR="$(site_pool_ext_dir)"
EXT_GCORE="${EXT_DIR}/gCore"
EXT_GROUP="$(site_pool_ext_group)"

# Shared /opt trees the site loads, and whether its user can open them.
shared_unreadable() {
    local p d out=()
    for p in /opt/geodineum/gCore /opt/geodineum/gNode-Client $SP_EXTRA_BASEDIR; do
        [[ -d "$p" ]] && ! runuser -u "$U" -- test -r "$p" -a -x "$p" && out+=("$p")
    done
    if [[ "$SP_PRO" == 1 ]]; then
        for d in "$EXT_DIR" "$EXT_GCORE" "$EXT_GCORE"/gCore-*; do
            [[ -d "$d" ]] && ! runuser -u "$U" -- test -r "$d" -a -x "$d" && out+=("$d")
        done
    fi
    printf '%s\n' "${out[@]}"
}

vhost_files() {
    # shellcheck disable=SC2086
    site_pool_vhosts $SP_DOCROOTS
}

do_apply() {
    say "user $U, php $PHPV, kind $SP_KIND, docroots: $SP_DOCROOTS"
    local d f
    for d in $SP_DOCROOTS; do [[ -d "$d" ]] || { say "STOP: no docroot $d"; exit 1; }; done
    [[ -f "$CRED" ]] || { say "STOP: no credential $CRED (register the site first)"; exit 1; }
    command -v setfacl >/dev/null || { say "STOP: setfacl missing (apt install acl)"; exit 1; }
    [[ -n "$PHPV" && -x "$(command -v "php-fpm$PHPV")" ]] || { say "STOP: php-fpm$PHPV not found"; exit 1; }
    systemctl is-active --quiet "$FPM" || { say "STOP: $FPM is not running (install and start it first)"; exit 1; }
    local m; m=$("php-fpm$PHPV" -m 2>/dev/null || true)
    for x in redis curl mbstring; do grep -qx "$x" <<< "$m" || { say "STOP: php$PHPV has no $x extension (apt install php$PHPV-$x)"; exit 1; }; done
    local vh; vh="$(vhost_files)"
    [[ -n "$vh" ]] || { say "STOP: no enabled vhost has DocumentRoot in $SP_DOCROOTS"; exit 1; }
    for g in geodineum-code geodineum-bootstrap; do getent group "$g" >/dev/null || { say "STOP: group $g missing"; exit 1; }; done
    local why
    if (( APPLY )) && ! why=$(site_pool_sweep_wait site_pool_owner_for); then
        say "STOP: $why (it would hand the writable dirs back to www-data)"; exit 1
    fi

    say "1. opcache checks file permissions per pool (global, once)"
    local ini="/etc/php/$PHPV/fpm/conf.d/96-geodineum-site-pools.ini"
    if [[ ! -f "$ini" ]]; then
        echo "  + write $ini: opcache.validate_permission=1, opcache.validate_root=1"
        (( APPLY )) && printf 'opcache.validate_permission=1\nopcache.validate_root=1\n' > "$ini" && chmod 0644 "$ini"
    else echo "  = $ini present"; fi

    say "2. system user and group $U"
    if ! getent group "$U" >/dev/null; then run groupadd --system "$U"; else echo "  = group exists"; fi
    if ! id "$U" >/dev/null 2>&1; then
        run useradd --system --gid "$U" --home-dir "$SITE_POOL_STATE/$ID/home" --no-create-home --shell /usr/sbin/nologin "$U"
    else
        echo "  = user exists"
        if [[ "$(getent passwd "$U" | cut -d: -f6)" != "$SITE_POOL_STATE/$ID/home" ]]; then
            run usermod -d "$SITE_POOL_STATE/$ID/home" "$U" 2>/dev/null \
                || echo "  ! home field left as is while its workers run; the pool sets HOME itself"
        fi
    fi
    local groups="geodineum-code,geodineum-bootstrap" g want
    [[ "$SP_DASH" == 1 ]] && groups+=",geodineum-dash"
    [[ "$SP_PRO" == 1 ]] && getent group "$EXT_GROUP" >/dev/null && groups+=",${EXT_GROUP}"
    run usermod -aG "$groups" "$U"
    for g in geodineum-dash "$EXT_GROUP"; do
        want=$SP_DASH; [[ "$g" == "$EXT_GROUP" ]] && want=$SP_PRO
        [[ "$want" != 1 ]] && id -nG "$U" 2>/dev/null | tr ' ' '\n' | grep -cx "$g" >/dev/null && run gpasswd -d "$U" "$g"
    done

    say "3. record $REC"
    [[ -z "$SP_CRED_OWNER_BEFORE" ]] && SP_CRED_OWNER_BEFORE="$(stat -c '%U:%G:%a' "$CRED")"
    if (( APPLY )); then write_record; else echo "  + write record (credential before: $SP_CRED_OWNER_BEFORE)"; fi

    say "4. state $SITE_POOL_STATE/$ID and logs $SITE_POOL_LOGS/$ID"
    if (( APPLY )); then
        install -d -m 0711 -o root -g root "$SITE_POOL_STATE"
        install -d -m 0700 -o "$U" -g "$U" "$SITE_POOL_STATE/$ID"
        for d in sessions tmp cache home; do install -d -m 0700 -o "$U" -g "$U" "$SITE_POOL_STATE/$ID/$d"; done
        install -d -m 2750 -o root -g geodineum "$SITE_POOL_LOGS"
        install -d -m 2750 -o "$U" -g geodineum "$SITE_POOL_LOGS/$ID"
        # State under /var/lib/geodineum loses its traverse ACL to a StateDirectoryMode=0700 reset.
        if [[ -d "/var/lib/geodineum/sites/$ID" ]]; then
            rm -rf "/var/lib/geodineum/sites/$ID"
            rmdir /var/lib/geodineum/sites 2>/dev/null || true
            setfacl -x "u:$U" /var/lib/geodineum /var/lib/geodineum/sites 2>/dev/null || true
        fi
        traverse_acl "$(dirname "$SITE_POOL_LOGS")"; traverse_acl "$SITE_POOL_LOGS"
    else echo "  + create $SITE_POOL_STATE (0711) with sessions tmp cache home (0700 $U), log dir ($U:geodineum 2750), traverse ACLs on the log parents"; fi

    say "5. docroots: $U reads through an ACL; writable dirs become $U:www-data"
    for d in $SP_DOCROOTS; do
        if (( APPLY )); then
            traverse_acl "$(dirname "$d")"
            tree_acl "$d"
            while IFS= read -r f; do
                _sp_safe_fs own-tree "$f" "$U:www-data" --anchor "$d" --exclude-name '.htaccess'
                _sp_safe_fs mode-tree "$f" 2750 --anchor "$d" --type d
                _sp_safe_fs mode-tree "$f" 0640 --anchor "$d" --type f --exclude-name '.htaccess'
            done < <(site_pool_writable_dirs "$d")
        else
            echo "  + ACL u:$U:rX (and default) on $d; traverse on $(dirname "$d")"
            site_pool_writable_dirs "$d" | sed "s/^/  + chown -R $U:www-data, 2750\/0640: /"
        fi
    done

    say "6. credential $CRED -> root:$U 0640"
    run chgrp "$U" "$CRED"
    run chmod 0640 "$CRED"
    echo "  + sidecar ${CRED}.owner = root:$U:640"
    if (( APPLY )); then printf 'root:%s:640\n' "$U" > "$CRED.owner"; chown root:geodineum-creds "$CRED.owner"; chmod 0644 "$CRED.owner"; fi
    if [[ -d "$SITE_POOL_CREDS/portal-$ID" && ! -L "$SITE_POOL_CREDS/portal-$ID" ]]; then
        echo "  + the portal's client credentials $SITE_POOL_CREDS/portal-$ID -> group $U"
        if (( APPLY )); then
            _sp_safe_fs own-tree "$SITE_POOL_CREDS/portal-$ID" ":$U" --anchor "$SITE_POOL_CREDS"
        fi
    fi

    say "7. pool $POOL"
    local other ov
    for other in /etc/php/*/fpm/pool.d/site-"$ID".conf; do
        [[ -f "$other" && "$other" != "$POOL" ]] || continue
        ov="$(cut -d/ -f4 <<< "$other")"
        echo "  + moving from php $ov: remove $other, reload php$ov-fpm (the site answers 503 until the new pool is up)"
        if (( APPLY )); then rm -f "$other" "/etc/php/$ov/fpm/conf.d/96-geodineum-site-pools.ini.unused"; systemctl reload "php$ov-fpm"; fi
    done
    if (( APPLY )); then
        site_pool_conf "$PHPV" > "$POOL"; chmod 0644 "$POOL"
        if ! "php-fpm$PHPV" -t >/dev/null 2>&1; then
            "php-fpm$PHPV" -t || true; rm -f "$POOL"; say "STOP: php-fpm rejected the pool; removed it"; exit 1
        fi
        systemctl reload "$FPM"
        for _ in $(seq 20); do [[ -S "$SOCK" ]] && break; sleep 0.5; done
        [[ -S "$SOCK" ]] || { say "STOP: $SOCK did not appear (journalctl -u $FPM)"; exit 1; }
    else site_pool_conf "$PHPV" | sed 's/^/    /'; fi

    say "8. apache: $INC, included by each vhost"
    if (( APPLY )); then
        install -d -m 0750 -o root -g root "$SITE_POOL_APACHE"
        site_pool_handler_conf "$ID" > "$INC"; chmod 0640 "$INC"
    fi
    for f in $vh; do
        if grep -qF "Include $INC" "$f"; then echo "  = $f"; continue; fi
        echo "  + $f"
        if (( APPLY )); then
            [[ -f "$f.bak-site-pool" ]] || cp -p "$f" "$f.bak-site-pool"
            sed -i "s#^\([[:space:]]*\)</VirtualHost>#\1    Include $INC\n\1</VirtualHost>#" "$f"
        fi
    done
    if (( APPLY )); then
        if ! apache2ctl configtest >/dev/null 2>&1; then
            apache2ctl configtest || true
            for f in $vh; do [[ -f "$f.bak-site-pool" ]] && cp -p "$f.bak-site-pool" "$f"; done
            say "STOP: apache rejected the config; vhosts restored, the pool stays (revert removes it)"; exit 1
        fi
        systemctl reload apache2
    fi
    (( APPLY )) || { echo; echo "$HOST plan only. Re-run with apply."; exit 0; }
    do_verify
}

do_verify() {
    site_pool_read "$REC" || { say "no record $REC"; exit 1; }
    local fail=0 h code f other
    ok() { echo "  OK   $*"; }
    bad() { echo "  FAIL $*"; fail=1; }
    say "verify"
    [[ -S "$SOCK" ]] && ok "socket $SOCK" || bad "no socket $SOCK"
    for f in $(vhost_files); do grep -qF "Include $INC" "$f" && ok "vhost $f includes the handler" || bad "vhost $f lacks Include $INC"; done
    local hosts
    hosts=$(for f in $(vhost_files); do sed -nE 's/^\s*Server(Name|Alias)\s+//p' "$f"; done | tr ' ' '\n' | sort -u)
    for h in $hosts; do
        for p in / /wp-cron.php; do
            [[ "$p" == /wp-cron.php && "$SP_KIND" != wp ]] && continue
            code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 --resolve "$h:443:127.0.0.1" "https://$h$p" || echo 000)
            [[ "$code" =~ ^(200|301|302|303|401|403)$ ]] && ok "https://$h$p -> $code" || bad "https://$h$p -> $code"
        done
    done
    if ps -o user= -C "php-fpm$PHPV" | grep -cxF "$U" >/dev/null; then ok "php workers run as $U"; else bad "no php worker runs as $U (no PHP request reached the pool?)"; fi
    runuser -u "$U" -- test -w "$SITE_POOL_STATE/$ID/tmp" && ok "$U writes its tmp ($SITE_POOL_STATE/$ID)" || bad "$U cannot write $SITE_POOL_STATE/$ID/tmp"
    runuser -u "$U" -- test -w "$SITE_POOL_LOGS/$ID" && ok "$U writes its log dir" || bad "$U cannot write $SITE_POOL_LOGS/$ID"
    local unreadable; unreadable=$(shared_unreadable)
    if [[ -z "$unreadable" ]]; then ok "$U opens every shared tree it loads"; else
        bad "$U cannot open: $(tr '\n' ' ' <<< "$unreadable")"
        echo "       fix: sudo chgrp geodineum-code <dir>   (the shared-source group; the extensions tree uses $EXT_GROUP once closed)"
    fi
    if [[ "$SP_PRO" != 1 && -d "$EXT_GCORE" ]] && getent group "$EXT_GROUP" >/dev/null; then
        runuser -u "$U" -- test -r "$EXT_GCORE" && bad "$U opens the extensions tree without --ext" || ok "$U cannot open the extensions tree (not enabled)"
    fi
    runuser -u "$U" -- test -r "$CRED" && ok "$U reads its credential" || bad "$U cannot read $CRED"
    runuser -u www-data -- test -r "$CRED" && bad "www-data still reads $CRED" || ok "www-data cannot read the credential"
    other=$(ls "$SITE_POOL_CREDS"/valkey_client_*.password 2>/dev/null | grep -vF "$CRED" | head -1 || true)
    if [[ -n "$other" ]]; then runuser -u "$U" -- test -r "$other" && bad "$U reads $(basename "$other")" || ok "$U cannot read another site's credential"; fi
    local pc; pc=$(ls "$SITE_POOL_CREDS/portal-$ID"/*.password 2>/dev/null | head -1 || true)
    if [[ -n "$pc" ]]; then
        runuser -u "$U" -- test -r "$pc" && ok "$U reads the portal's client credentials" || bad "$U cannot read $pc"
        [[ "$SP_BASEDIR" != 1 ]] || { grep -qF "$SITE_POOL_CREDS/portal-$ID" "$POOL" && ok "the pool's open_basedir includes $SITE_POOL_CREDS/portal-$ID" || bad "the pool's open_basedir leaves out $SITE_POOL_CREDS/portal-$ID (re-run apply)"; }
        runuser -u www-data -- test -r "$pc" && bad "www-data reads $pc" || ok "www-data cannot read the portal's client credentials"
    fi
    local spub=/etc/geodineum/store-seal.pub sbin=/usr/local/lib/geodineum/geodineum-seal
    if [[ -f "$spub" ]]; then
        runuser -u "$U" -- test -r "$spub" && ok "$U reads STORE's sealing key" || bad "$U cannot read $spub"
        runuser -u "$U" -- test -x "$sbin" && ok "$U runs geodineum-seal" || bad "$U cannot run $sbin (install the geodineum-seal helper; personal data writes are refused)"
        local m; m=$(stat -c '%u %a' "$sbin" "$(dirname "$sbin")" 2>/dev/null | tr '\n' ' ')
        [[ $m =~ ^0\ [0-7]*[0145][0145]\ 0\ [0-7]*[0145][0145]\ $ ]] && ok "geodineum-seal and its folder are root's, written by no one else" || bad "geodineum-seal or its folder is not root's alone ($m): the site refuses to run it"
        [[ "$SP_BASEDIR" != 1 ]] || { grep -qF "${sbin%/*}/" "$POOL" && ok "the pool's open_basedir includes ${sbin%/*}/" || bad "the pool's open_basedir leaves out ${sbin%/*}/ (re-run apply)"; }
    fi
    local log="$SITE_POOL_LOGS/$ID/php-error.log"
    if [[ -f "$log" ]]; then
        echo "  ..   $(wc -l < "$log") lines in $log, $(grep -c open_basedir "$log" || true) about open_basedir; last 5:"
        tail -n 5 "$log" | cut -c1-240 | sed 's/^/       /'
    else echo "  ..   no PHP errors logged yet ($log)"; fi
    exit $fail
}

do_revert() {
    site_pool_read "$REC" || { say "no record $REC; nothing to revert"; exit 1; }
    site_pool_closed && { say "STOP: the shared pool is closed, so a reverted site would answer 503; sudo geodineum site pools reopen first"; exit 1; }
    APPLY=1
    local f d before_g before_m
    say "1. vhosts back to the shared pool"
    for f in $(vhost_files); do grep -qF "Include $INC" "$f" && run sed -i "\#Include ${INC//./\\.}#d" "$f"; done
    rm -f "$INC"
    apache2ctl configtest >/dev/null 2>&1 || { apache2ctl configtest || true; say "STOP: apache config invalid after removing the include"; exit 1; }
    run systemctl reload apache2
    say "2. pool removed"
    run rm -f "$POOL"
    run systemctl reload "$FPM"
    say "3. credential back to ${SP_CRED_OWNER_BEFORE:-root:geodineum-web:640}"
    IFS=: read -r _ before_g before_m <<< "${SP_CRED_OWNER_BEFORE:-root:geodineum-web:640}"
    run chown "root:$before_g" "$CRED"
    run chmod "$before_m" "$CRED"
    printf 'root:%s:%s\n' "$before_g" "$before_m" > "$CRED.owner"
    if [[ -d "$SITE_POOL_CREDS/portal-$ID" && ! -L "$SITE_POOL_CREDS/portal-$ID" ]] && (( APPLY )); then
        _sp_safe_fs own-tree "$SITE_POOL_CREDS/portal-$ID" ":$before_g" --anchor "$SITE_POOL_CREDS"
    fi
    say "4. writable dirs back to www-data, ACL entries for $U removed"
    for d in $SP_DOCROOTS; do
        while IFS= read -r f; do
            _sp_safe_fs own-tree "$f" "www-data:www-data" --anchor "$d" --exclude-name '.htaccess'
        done < <(site_pool_writable_dirs "$d")
        _sp_safe_fs setfacl-tree "$d" --acl-op x --spec "u:$U" --exclude-name '.htaccess' 2>/dev/null || true
        _sp_safe_fs setfacl-tree "$d" --acl-op x --default --spec "u:$U" --type d 2>/dev/null || true
        setfacl -x "u:$U" "$(dirname "$d")" 2>/dev/null || true
    done
    run rm -f "$REC"
    if (( PURGE )); then
        say "5. purge user, group and state"
        for d in "$(dirname "$SITE_POOL_LOGS")" "$SITE_POOL_LOGS"; do setfacl -x "u:$U" "$d" 2>/dev/null || true; done
        run rm -rf "${SITE_POOL_STATE:?}/$ID"
        run userdel "$U"
        getent group "$U" >/dev/null && run groupdel "$U"
        echo "  = logs kept in $SITE_POOL_LOGS/$ID"
    else echo "  = user $U kept (revert --purge removes it)"; fi
    say "reverted; the next deploy sweep restores the www-data owners it manages"
}

load_record
case "$ACTION" in
    plan|apply) do_apply ;;
    verify) do_verify ;;
    revert) do_revert ;;
    show) if [[ -r "$REC" ]]; then cat "$REC"; else echo "no record $REC (or not readable without sudo)"; fi ;;
esac
