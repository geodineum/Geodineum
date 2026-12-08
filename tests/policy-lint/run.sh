#!/bin/bash
# =============================================================================
# tests/policy-lint/run.sh — Offline ValKey ACL namespace policy & CLI linter
# adversarial test suite.
#
# Runs completely offline (no valkey-server, no root, no /opt/geodineum/gNode)
# and verifies both yq and Python-fallback YAML parsing paths.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINTER="$HERE/scripts/cli/policy-lint.sh"
SB="$(mktemp -d "${TMPDIR:-/tmp}/policy-lint-test.XXXXXX")"
trap 'rm -rf "${SB:?}"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

# shellcheck source=../../lib/manifest-policy.sh
source "$HERE/lib/manifest-policy.sh"

echo "== 1. Adversarial ACL token-injection & smuggling patterns denied"
for p in \
    '' \
    '*' \
    'site_a:* ~* +@all' \
    $'site_a:x\t~*' \
    'site_a:x(+@all)' \
    'site_a:x;+@all' \
    'site_a:x`id`' \
    'site_a:x$y' \
    'site_a:x%W~*' \
    '~~site_a:x' \
    'site_a:../site_b:*' \
    '{site_a}:gnode:{uninterpolated}' \
    '{site_a}:' \
    'site_a:' \
    'gnode:*' \
    '{production}:gnode:*' \
    '{default}:gcore:secrets:*' \
    'topology:site_b:*' \
    'template:site_b:*' \
    'gnode:consumer_groups_verified:site_b:*'
do
    policy_validate_pattern "$p" site_a site_a geodineum 2>/dev/null \
        && bad "admitted forbidden pattern: $p" \
        || ok "refused: $p"
done

echo "== 2. Invalid identifiers rejected"
for bad_id in '' '*' 'site a' 'site_a;~*' '{site_a}' 'a/b'; do
    policy_validate_pattern "site_a:ok" "$bad_id" site_a geodineum 2>/dev/null \
        && bad "admitted invalid site_id: $bad_id" \
        || ok "refused invalid site_id: $bad_id"
done

echo "== 3. Read-only downgrade (%R~) cannot be bypassed via leading '~' or multi-colon heartbeat"
for p in \
    '{geodineum}:gnode:*' \
    '~{geodineum}:gnode:*' \
    '~gnode:sites:registry' \
    '~{default}:gcore:config:*' \
    '{geodineum}:gnode:heartbeat:a:b:site_a:*' \
    '{geodineum}:gnode:heartbeat:staging:site_b:node1'
do
    got="$(policy_key_grant_form "$p" site_a geodineum)"
    want="%R~${p#'~'}"
    is "read-only downgrade enforced for $p" "$got" "$want"
done

for p in \
    '{geodineum}:gnode:heartbeat:*:site_a:*' \
    '{geodineum}:gnode:heartbeat:staging:site_a:node1' \
    '{site_a}:gnode:comms:*' \
    'cache:site_a:*'
do
    got="$(policy_key_grant_form "$p" site_a geodineum)"
    is "own namespace stays read-write for $p" "$got" "~${p}"
done

echo "== 4. Prefix smuggling (& / %W~) rejected during manifest composition"
cat > "$SB/smuggle.yaml" <<'EOF'
data:
  produces:
    keys:
      - "%W~{geodineum}:gnode:*"
      - "&{site_id}:events:*"
      - "{site_id}:ok ~* +@all"
EOF
policy_compose_key_grants "$SB/smuggle.yaml" site_a site_a geodineum >/dev/null 2>&1 \
    && bad "smuggled manifest composed" \
    || ok "smuggled manifest refused"

echo "== 5. Non-default constellation channels inherit gnode.constellation"
cat > "$SB/custom-eco.yaml" <<'EOF'
gnode:
  constellation: orbit7
data:
  ecosystem_well_known: true
  consumes:
    keys:
      - "{{ecosystem}}:gnode:constellation:entities"
  produces:
    keys:
      - "{site_id}:state:*"
    channels:
      - "{{ecosystem}}:gnode:broadcast:status"
EOF
keys="$(policy_compose_key_grants "$SB/custom-eco.yaml" alpha alpha)"
chans="$(policy_compose_channel_grants "$SB/custom-eco.yaml" alpha alpha)"
grep -qxF '%R~{orbit7}:gnode:constellation:entities' <<< "$keys" \
    && ok "custom constellation key downgraded to %R~{orbit7}" \
    || bad "custom constellation key missing: $keys"
grep -qxF '&{orbit7}:gnode:broadcast:status' <<< "$chans" \
    && ok "custom constellation channel inherited orbit7" \
    || bad "custom constellation channel wrong: $chans"

echo "== 6. Standalone CLI (policy-lint.sh & geodineum policy lint)"
out="$("$LINTER" --site alpha "$SB/custom-eco.yaml")"
rc=$?
is "policy-lint.sh returns 0 on valid manifest" "$rc" 0
grep -q '^PASS ' <<< "$out" && ok "human output prints PASS" || bad "missing PASS: $out"

json_out="$("$LINTER" --site alpha --json "$SB/custom-eco.yaml")"
rc=$?
is "policy-lint.sh --json returns 0" "$rc" 0
/usr/bin/python3 -I -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert len(d["results"]) == 1
r = d["results"][0]
assert r["ecosystem"] == "orbit7"
assert "%R~{orbit7}:gnode:constellation:entities" in r["key_grants"]
assert "&{orbit7}:gnode:broadcast:status" in r["channel_grants"]
' "$json_out" && ok "--json report schema & contents verified" || bad "bad --json output: $json_out"

"$LINTER" --site alpha --quiet "$SB/smuggle.yaml" >/dev/null 2>&1
is "policy-lint.sh returns 1 on policy violation" "$?" 1

"$LINTER" --site alpha "$SB/nonexistent.yaml" >/dev/null 2>&1
is "policy-lint.sh returns 2 on missing file" "$?" 2

GEODINEUM_NO_BANNER=1 "$HERE/geodineum" policy lint --quiet --site alpha "$SB/custom-eco.yaml"
is "geodineum policy lint built-in dispatch succeeds" "$?" 0

echo "== 7. Python3 fallback works without yq in PATH"
# Create a restricted bin dir with standard tools but NO yq
NOYQ="$SB/noyq-bin"
mkdir -p "$NOYQ"
for b in bash sh cat grep sed tr head tail mktemp rm dirname basename readlink env python3; do
    p="$(command -v "$b" 2>/dev/null || true)"
    [[ -n "$p" ]] && ln -s "$p" "$NOYQ/$b"
done
py_out="$(PATH="$NOYQ" "$LINTER" --site alpha --json "$SB/custom-eco.yaml" 2>&1)"
rc=$?
is "policy-lint.sh works with zero yq (Python fallback)" "$rc" 0
grep -q '"ecosystem": "orbit7"' <<< "$py_out" \
    && ok "Python fallback resolved gnode.constellation=orbit7" \
    || bad "Python fallback output unexpected: $py_out"

echo "== 8. Malformed / non-mapping YAML fails closed (never silent PASS)"
printf 'data:\n  produces: [\n    unclosed\n' > "$SB/broken.yaml"
"$LINTER" --site alpha "$SB/broken.yaml" >/dev/null 2>&1
is "malformed YAML returns exit 1 (fail closed)" "$?" 1
PATH="$NOYQ" "$LINTER" --site alpha "$SB/broken.yaml" >/dev/null 2>&1
is "malformed YAML returns exit 1 in Python fallback too" "$?" 1
printf -- '- just\n- a\n- list\n' > "$SB/list.yaml"
"$LINTER" --site alpha "$SB/list.yaml" >/dev/null 2>&1
is "non-mapping YAML root returns exit 1" "$?" 1
"$LINTER" --site >/dev/null 2>&1
is "missing --site value returns exit 2" "$?" 2

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
