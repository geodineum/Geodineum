#!/bin/bash
# site-visitors.sh — visitor tally per site per month, read-only.
# Source 1 (default, no sudo): the analytics keys gTemplate's beacon writes through
# GNODE_ANALYTICS_HIT, kept 90 days. Unique visitors are per DAY by design (the visitor
# hash rotates daily, no cookie), so a month shows visitor-days, not distinct people.
# Source 2 (--apache, needs sudo): the Apache access logs, for a cross-check and for
# months older than 90 days; bots are excluded by user agent.
#
#   scripts/site-visitors.sh                    # last 3 months, every registered site
#   scripts/site-visitors.sh --months 6 --site example_com
#   sudo scripts/site-visitors.sh --apache      # adds the access-log columns
#   options:   --csv (machine-readable), --daily (one row per day instead of per month)
set -uo pipefail
MONTHS=3; ONLY=""; APACHE=false; CSV=false; DAILY=false
while [[ $# -gt 0 ]]; do case "$1" in
    --months) MONTHS="$2"; shift 2 ;; --site) ONLY="$2"; shift 2 ;; --apache) APACHE=true; shift ;;
    --csv) CSV=true; shift ;; --daily) DAILY=true; shift ;;
    -h|--help) sed -n 2,13p "$0"; exit 0 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac; done
[[ "$MONTHS" =~ ^[0-9]+$ ]] || { echo "--months takes a number" >&2; exit 2; }
CRED="${GEODINEUM_DASH_CRED:-/etc/geodineum/dashboard/geodineum-dashboard.txt}"
[[ -r "$CRED" ]] || { echo "cannot read $CRED (needs group geodineum-dash, or sudo)" >&2; exit 2; }
if $APACHE && [[ $EUID -ne 0 ]]; then echo "--apache reads /var/log/apache2: run with sudo" >&2; exit 2; fi
export REDISCLI_AUTH; REDISCLI_AUTH="$(<"$CRED")"
vk() { valkey-cli --no-auth-warning --raw -h "${VALKEY_HOST:-127.0.0.1}" -p "${VALKEY_PORT:-47445}" --user geodineum_dashboard "$@" 2>/dev/null; }
SINCE="$(date -u -d "$(date -u +%Y-%m-01) -$((MONTHS - 1)) month" +%Y%m%d)"
TODAY="$(date -u +%Y%m%d)"
site_dir() { local d="${1//_/.}"; [[ -d "/var/www/$d" ]] && echo "/var/www/$d" || { [[ -d "/var/www/$1" ]] && echo "/var/www/$1"; }; }
# the services counted from their access log (scripts/visitor-counter.py) are in its list, not in the registry
COUNTED="${VISITOR_COUNTER_CONF:-/etc/geodineum/visitor-counter.conf}"
counted() { [[ -r "$COUNTED" ]] && awk '!/^[[:space:]]*(#|$)/ {print $1}' "$COUNTED"; return 0; }
mapfile -t SITES < <(if [[ -n "$ONLY" ]]; then echo "$ONLY"; else { for s in $(vk SMEMBERS gnode:sites:registry); do [[ -n "$(site_dir "$s")" ]] && echo "$s"; done; counted; } | sort -u; fi)
T="$(mktemp -d)"; chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
for s in "${SITES[@]}"; do
    [[ -n "$s" ]] || continue
    for k in $(vk --scan --pattern "{$s}:visits:*" | sort); do
        d="${k##*:}"; [[ "$d" =~ ^[0-9]{8}$ && "$d" -ge "$SINCE" && "$d" -le "$TODAY" ]] || continue
        visits="$(vk ZCARD "$k")"
        views="$(vk HVALS "{$s}:pagecounts:$d" | awk '{n+=$1} END{print n+0}')"
        human="$(vk HGET "{$s}:bothits:$d" human)"; bot="$(vk HGET "{$s}:bothits:$d" bot)"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$d" "${visits:-0}" "${views:-0}" "${human:-0}" "${bot:-0}" >> "$T/vk.tsv"
    done
done
unset REDISCLI_AUTH
if $APACHE; then
    for s in "${SITES[@]}"; do
        dom="$(basename "$(site_dir "$s")")"
        for f in /var/log/apache2/"${dom}"_access.log*; do
            [[ -f "$f" ]] || continue
            if [[ "$f" == *.gz ]]; then zcat -- "$f"; else cat -- "$f"; fi
        done | awk -v s="$s" -v since="$SINCE" '
            BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = sprintf("%02d", i) }
            { if (match($0, /\[[0-9]+\/[A-Za-z]+\/[0-9]+/) == 0) next
              split(substr($0, RSTART + 1, RLENGTH - 1), p, "/"); d = p[3] mon[p[2]] p[1]; if (d < since) next
              ua = $0; sub(/^.*" "/, "", ua); if (tolower(ua) ~ /bot|crawl|spider|slurp|fetch|monitor|curl|wget|python|scan/) next
              req[d]++; ip = $1; if (!((d SUBSEP ip) in seen)) { seen[d SUBSEP ip] = 1; uniq[d]++ } }
            END { for (d in req) printf "%s\t%s\t%d\t%d\n", s, d, uniq[d], req[d] }' >> "$T/ap.tsv"
    done
fi
printf '%s\n' "${SITES[@]}" > "$T/sites"
python3 - "$T" "$DAILY" "$CSV" "$APACHE" "$SINCE" <<'PY'
import sys, os, collections
T, daily, csv, apache, since = sys.argv[1], sys.argv[2] == "true", sys.argv[3] == "true", sys.argv[4] == "true", sys.argv[5]
def load(p, n):
    rows = collections.defaultdict(lambda: [0] * n)
    if os.path.exists(p):
        for line in open(p):
            f = line.rstrip("\n").split("\t")
            key = (f[0], f[1] if daily else f[1][:6])
            for i, v in enumerate(f[2:2 + n]): rows[key][i] += int(v or 0)
    return rows
vk, ap = load(f"{T}/vk.tsv", 4), load(f"{T}/ap.tsv", 2)
keys = sorted(set(vk) | set(ap))
head = ["site", "day" if daily else "month", "visitor-days", "page views", "human hits", "bot hits"] + (["apache unique IP-days", "apache requests (no bots)"] if apache else [])
out = []
for k in keys:
    period = k[1] if daily else f"{k[1][:4]}-{k[1][4:]}"
    out.append([k[0], period] + [str(x) for x in vk[k]] + ([str(x) for x in ap[k]] if apache else []))
tot = collections.defaultdict(lambda: [0] * (len(head) - 2))
for r in out:
    for i, v in enumerate(r[2:]): tot[r[0]][i] += int(v)
if csv:
    print(",".join(head)); [print(",".join(r)) for r in out]; sys.exit(0)
w = [max(len(h), *(len(r[i]) for r in out)) if out else len(h) for i, h in enumerate(head)]
fmt = lambda r: "  ".join(c.ljust(w[i]) if i < 2 else c.rjust(w[i]) for i, c in enumerate(r))
print(f"Visitors since {since[:4]}-{since[4:6]}-{since[6:]} (analytics keep 90 days; visitor-days count each visitor once per day)")
print(fmt(head)); print("  ".join("-" * x for x in w))
last = None
for r in out:
    if last and r[0] != last: print()
    print(fmt(r)); last = r[0]
print(); print("Totals per site")
for s in sorted(tot): print(fmt([s, "all"] + [str(x) for x in tot[s]]))
silent = [x for x in open(f"{T}/sites").read().split() if x and x not in tot]
if silent:
    print(); print("No analytics recorded in the period (beacon not active, or no visits): " + ", ".join(silent))
PY
