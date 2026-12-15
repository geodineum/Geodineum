#!/bin/bash
# As root (daily by geodineum-wp-update.timer): every WordPress site to the latest release, its
# plugins and themes from wordpress.org too. WordPress cannot update itself here (its core is read-only to
# www-data, deliberately), so this is the only updater. Per site: database + files backed up, each page's
# answer recorded, update, database upgrade, the same answers and the official core checksums required;
# otherwise that site is rolled back and the run goes on with the next one, ending non-zero.
#   wp-update.sh [--site <domain>] [--channel latest|minor] [--dry-run]
set -euo pipefail
CHANNEL=latest; ONLY_SITE=""; DRY=0
while [[ $# -gt 0 ]]; do case "$1" in
    --site) ONLY_SITE="$2"; shift 2 ;; --channel) CHANNEL="$2"; shift 2 ;; --dry-run) DRY=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;; esac; done
[[ $CHANNEL =~ ^(latest|minor)$ ]] || { echo "--channel latest|minor" >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo "needs root" >&2; exit 1; }
WPCLI=/usr/local/lib/geodineum/wp-cli.phar
STATE=/var/lib/geodineum/wp-update; BK=/var/backups/geodineum/wp-update-$(date -u +%Y%m%dT%H%M%SZ)
install -d -m 0750 "$STATE"
log() { echo "$*"; logger -t geodineum-wp-update -- "$*"; }
[[ -f $WPCLI ]] || { log "STOP: $WPCLI missing"; exit 1; }

SITES=()
for v in /var/www/*/wp-includes/version.php /var/www/*/public_html/wp-includes/version.php; do
    [[ -f $v ]] || continue; R=${v%/wp-includes/version.php}
    D=$(grep -lE "DocumentRoot\s+\"?$R/?\"?\s*$" /etc/apache2/sites-enabled/*.conf 2>/dev/null | sort -r | head -1 | xargs -r awk '/^\s*ServerName/{print $2; exit}' || true)
    [[ -n $D && ( -z $ONLY_SITE || $D == "$ONLY_SITE" ) ]] && SITES+=("$R|$D|$(stat -c %U:%G "$v")")
done
mapfile -t SITES < <(printf '%s\n' "${SITES[@]}" | awk -F'|' '{print ($2 ~ /^staging\./ ? 0 : 1) "\t" $0}' | sort | cut -f2-)

status_of() { # the status code of one page, or "critical" for WordPress's critical-error page
    local body; body=$(curl -sk --max-time 30 -w '\n%{http_code}' --resolve "$1:443:127.0.0.1" "https://$1$2" || true)
    [[ $body == *"critical error on this website"* ]] && { echo critical; return; }
    echo "${body##*$'\n'}"
}
baseline() { local p out=""; for p in / /wp-login.php /wp-json/ "/?p=1&nocache=$RANDOM"; do out+="${p%%&*}=$(status_of "$1" "$p") "; done; echo "$out"; }
current() { sed -nE "s/^\\\$wp_version = '([^']+)'.*/\1/p" "$1/wp-includes/version.php"; }

# the release to run: the newest overall, or the newest of each site's own branch
OFFERS=$(curl -fsS --max-time 30 https://api.wordpress.org/core/version-check/1.7/)
target_for() { python3 -I -c '
import json,sys
offers=[o["current"] for o in json.loads(sys.argv[1])["offers"]]
key=lambda v: tuple(int(x) for x in v.split("."))
if sys.argv[2]=="latest": print(max(offers,key=key))
else:
    b=".".join(sys.argv[3].split(".")[:2]); same=[o for o in offers if o.startswith(b+".") or o==b]
    print(max(same,key=key) if same else sys.argv[3])' "$OFFERS" "$CHANNEL" "$1"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fetch() { # fetch <version>: the verified release unpacked at $T/<version>/wordpress, its checksums at $T/<version>/sums.json
    [[ -d $T/$1/wordpress ]] && return 0
    mkdir -p "$T/$1"
    curl -fsS -o "$T/$1/wp.tgz" "https://wordpress.org/wordpress-$1.tar.gz"
    [[ $(sha1sum < "$T/$1/wp.tgz" | cut -c1-40) == $(curl -fsS "https://wordpress.org/wordpress-$1.tar.gz.sha1" | cut -c1-40) ]] || { log "STOP: wordpress-$1 checksum mismatch"; return 1; }
    tar -xzf "$T/$1/wp.tgz" -C "$T/$1"
    curl -fsS -o "$T/$1/sums.json" "https://api.wordpress.org/core/checksums/1.0/?version=$1&locale=en_US"
}
core_ok() { python3 -I - "$1" "$2" <<'PY'
import json,sys,hashlib,os
cs=json.load(open(sys.argv[1]))['checksums']; R=sys.argv[2]
bad=[f for f,h in cs.items() if not f.startswith('wp-content/') and (not os.path.exists(os.path.join(R,f)) or hashlib.md5(open(os.path.join(R,f),'rb').read()).hexdigest()!=h)]
sys.exit(1 if bad else 0)
PY
}
wpc() { # wp-cli as the files' owner, with no plugin or theme code loaded
    local R=$1 O=$2; shift 2; sudo -u "${O%:*}" php "$WPCLI" --path="$R" --skip-plugins --skip-themes "$@" 2>/dev/null; }

FAILED=0; SUMMARY=()
for s in "${SITES[@]}"; do IFS='|' read -r R D O <<<"$s"
    cur=$(current "$R"); want=$(target_for "$cur")
    plugins=$(wpc "$R" "$O" plugin list --update=available --field=name | tr '\n' ' ' || true)
    themes=$(wpc "$R" "$O" theme list --update=available --field=name | tr '\n' ' ' || true)
    if [[ $cur == "$want" && -z ${plugins// } && -z ${themes// } ]]; then SUMMARY+=("$D current ($cur)"); continue; fi
    log "$D: core $cur -> $want; plugins: ${plugins:-none}; themes: ${themes:-none}"
    (( DRY )) && { SUMMARY+=("$D would update"); continue; }
    B="$BK/$D"; install -d -m 0700 "$B"
    DB=$(sed -nE "s/.*define\( *'DB_NAME' *, *'([A-Za-z0-9_]+)'.*/\1/p" "$R/wp-config.php" | head -1)
    mysqldump --single-transaction "$DB" | gzip > "$B/$DB.sql.gz"
    tar -czf "$B/files.tgz" -C "$R" wp-admin wp-includes wp-content/plugins wp-content/themes $(cd "$R" && find . -maxdepth 1 -type f ! -name wp-config.php ! -name '.*' -printf '%P\n')
    base=$(baseline "$D")
    ok=1
    if [[ $cur != "$want" ]]; then
        if fetch "$want"; then
            rsync -a --delete --exclude .htaccess --chown="$O" --chmod=D0750,F0640 "$T/$want/wordpress/wp-admin/" "$R/wp-admin/"
            rsync -a --delete --exclude .htaccess --chown="$O" --chmod=D0750,F0640 "$T/$want/wordpress/wp-includes/" "$R/wp-includes/"
            find "$T/$want/wordpress" -maxdepth 1 -type f -exec rsync -a --chown="$O" --chmod=F0640 {} "$R/" \;
        else ok=0; fi
    fi
    # wp-cli unpacks into wp-content/upgrade as the files' owner
    [[ -n ${plugins// }${themes// } ]] && install -d -o "${O%:*}" -g "${O#*:}" -m 0750 "$R/wp-content/upgrade" && chown "$O" "$R/wp-content/upgrade"
    if (( ok )) && [[ -n ${plugins// } ]]; then wpc "$R" "$O" plugin update --all --quiet >/dev/null || ok=0; fi
    if (( ok )) && [[ -n ${themes// } ]]; then wpc "$R" "$O" theme update --all --quiet >/dev/null || ok=0; fi
    if (( ok )); then
        # only what was updated: root-owned security decoys stay root:root and read-only (FD-relative via safe-fs.py)
        _sf_helper=""
        for _cand in "$(dirname "$(readlink -f "$0")")/../lib/safe-fs.py" "/usr/local/lib/geodineum/safe-fs.py"; do
            if [[ -f "$_cand" && ! -L "$_cand" ]] && { [[ $EUID -ne 0 ]] || [[ "$(/usr/bin/stat -c %U "$_cand" 2>/dev/null)" == root ]]; }; then
                _sf_helper="$_cand"; break
            fi
        done
        if [[ -n "$_sf_helper" ]]; then
            for x in $plugins; do
                if [[ -d "$R/wp-content/plugins/$x" && ! -L "$R/wp-content/plugins/$x" ]]; then
                    (cd / && /usr/bin/python3 -I "$_sf_helper" mode-tree "$R/wp-content/plugins/$x" 0750 --anchor "$R" --type d) || true
                    (cd / && /usr/bin/python3 -I "$_sf_helper" mode-tree "$R/wp-content/plugins/$x" 0640 --anchor "$R" --type f) || true
                fi
            done
            for x in $themes; do
                if [[ -d "$R/wp-content/themes/$x" && ! -L "$R/wp-content/themes/$x" ]]; then
                    (cd / && /usr/bin/python3 -I "$_sf_helper" mode-tree "$R/wp-content/themes/$x" 0750 --anchor "$R" --type d) || true
                    (cd / && /usr/bin/python3 -I "$_sf_helper" mode-tree "$R/wp-content/themes/$x" 0640 --anchor "$R" --type f) || true
                fi
            done
        fi
        sudo -u "$(bash "$(dirname "$(readlink -f "$0")")/cli/site-user.sh" --root "$R")" php "$WPCLI" --path="$R" --skip-plugins --skip-themes core update-db --quiet >/dev/null 2>&1 || true
        after=$(baseline "$D")
        [[ $after == "$base" ]] || { log "$D: was [$base], now [$after]"; ok=0; }
        if (( ok )) && [[ $cur != "$want" ]]; then core_ok "$T/$want/sums.json" "$R" || { log "$D: core checksums differ from $want"; ok=0; }; fi
    fi
    if (( ok )); then SUMMARY+=("$D updated: core $(current "$R"), plugins ${plugins:-none}, themes ${themes:-none}")
    else
        rm -rf "$R/wp-admin" "$R/wp-includes" "$R/wp-content/plugins" "$R/wp-content/themes"
        tar -xzf "$B/files.tgz" -C "$R"
        zcat "$B/$DB.sql.gz" | mysql "$DB"
        SUMMARY+=("$D ROLLED BACK to $cur (now [$(baseline "$D")]); backup $B"); FAILED=1
    fi
done

find /var/backups/geodineum -maxdepth 1 -name 'wp-update-*' -type d -mtime +14 -exec rm -rf {} + 2>/dev/null || true
{ date -u +%FT%TZ; printf '%s\n' "${SUMMARY[@]}"; } > "$STATE/last-run"
for l in "${SUMMARY[@]}"; do log "  $l"; done
exit $FAILED
