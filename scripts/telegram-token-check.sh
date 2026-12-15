#!/bin/bash
# What Telegram says about a bot token. Asks at a prompt, shows nothing of the token itself but its length and a
# short fingerprint, and sends no message. Needs no root.
#   bash scripts/telegram-token-check.sh
set -uo pipefail
API="${COMMS_TELEGRAM_API:-https://api.telegram.org}"
read -rsp "Token (not shown): " T; echo
printf '  length %s, fingerprint %s\n' "${#T}" "$(printf '%s' "$T" | sha256sum | cut -c1-8)"
[[ "$T" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]] && echo "  shape: looks like a token" || echo "  shape: NOT a token (extra characters, or only part of it)"
B="$(printf 'url = "%s/bot%s/getMe"\n' "$API" "$T" | curl -sS --max-time 20 -K - -w '\n%{http_code}' 2>&1)"
code="${B##*$'\n'}"; body="${B%$'\n'*}"; T=''
echo "  HTTP $code"
printf '%s' "$body" | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print("  no JSON from Telegram"); sys.exit(1)
if d.get("ok"):
    r = d["result"]; print("  Telegram knows it: @%s, id %s" % (r.get("username"), r.get("id")))
else:
    print("  Telegram refused it: %s %s" % (d.get("error_code"), d.get("description")))'
