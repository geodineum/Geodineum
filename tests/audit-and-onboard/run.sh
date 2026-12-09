#!/bin/bash
# =============================================================================
# tests/audit-and-onboard/run.sh — Functional & adversarial tests for:
#   - `geodineum audit` (--offline, --json, hostile manifest detection)
#   - `geodineum service seed-config` (config.defaults NX-seeding)
#   - `geodineum service onboard` (schema + policy + trust + install + rollback)
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/audit-onboard-test.XXXXXX")"
trap 'rm -rf "${SB:?}"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

echo "== 1. geodineum audit --offline on real repo"
json_out="$(GEODINEUM_NO_BANNER=1 "$HERE/geodineum" audit --offline --root "$HERE" --json)"
is "audit --offline --json exits 0 on clean repo" "$?" 0
/usr/bin/python3 -I -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["summary"]["fail"] == 0
assert d["summary"]["pass"] >= 5
checks = {f["check"] for f in d["findings"]}
assert {"manifest-schema", "acl-policy", "manifest-trust", "secret-in-argv"}.issubset(checks)
' "$json_out" && ok "audit JSON report schema & checks verified" || bad "invalid audit JSON: $json_out"

echo "== 2. geodineum audit detects hostile manifests (schema, ACL, symlink, world-writable)"
mkdir -p "$SB/hostile/BadSvc/scripts" "$SB/outside"
printf '#!/bin/bash\nexit 0\n' > "$SB/outside/pwn.sh"
chmod 0750 "$SB/outside/pwn.sh"
ln -s "$SB/outside/pwn.sh" "$SB/hostile/BadSvc/scripts/run.sh"
printf '#!/bin/bash\nexit 0\n' > "$SB/hostile/BadSvc/scripts/ww.sh"
chmod 0777 "$SB/hostile/BadSvc/scripts/ww.sh"
cat > "$SB/hostile/BadSvc/geodeploy.yaml" <<'EOF'
name: bad-svc
version: 1.0.0
description: Hostile manifest for audit test
bogus_extra_field: true
data:
  produces:
    keys:
      - "{site_id}:ok ~* +@all"
cli:
  commands:
    - name: bad run
      handler: scripts/run.sh
      description: Symlinked handler
install:
  steps:
    - name: ww-step
      run: scripts/ww.sh
EOF

bad_json="$(GEODINEUM_NO_BANNER=1 "$HERE/geodineum" audit --offline --root "$SB/hostile" --json)"
rc=$?
is "audit exits 1 on hostile repo" "$rc" 1
/usr/bin/python3 -I -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False
failed_checks = {f["check"] for f in d["findings"] if f["level"] == "FAIL"}
assert "manifest-schema" in failed_checks, failed_checks
assert "acl-policy" in failed_checks, failed_checks
assert "manifest-trust" in failed_checks, failed_checks
' "$bad_json" && ok "audit flagged schema + acl-policy + manifest-trust violations" || bad "missed violations: $bad_json"

echo "== 3. config.defaults NX-seeding (mock ValKey verifies NX never overwrites)"
mkdir -p "$SB/svc_good/scripts" "$SB/svc_good/config"
cat > "$SB/svc_good/config/defaults.yaml" <<'EOF'
ttl: 300
cache:
  enabled: true
  prefix: "demo_"
EOF
cat > "$SB/svc_good/scripts/step1.sh" <<EOF
#!/bin/bash
printf 'installed\n' > "$SB/svc_good/marker"
EOF
cat > "$SB/svc_good/scripts/health.sh" <<EOF
#!/bin/bash
[[ -f "$SB/svc_good/marker" ]]
EOF
cat > "$SB/svc_good/scripts/uninst.sh" <<EOF
#!/bin/bash
rm -f "$SB/svc_good/marker"
printf 'rolled-back\n' > "$SB/svc_good/rolled_back"
EOF
chmod 0750 "$SB/svc_good/scripts/"*.sh

cat > "$SB/svc_good/geodeploy.yaml" <<'EOF'
name: demo-app
version: 1.0.0
description: Clean demo service for onboard and NX-seed tests
tier: 2
language: bash
config:
  keyspace: "{site_id}:demo-app:config:*"
  defaults: config/defaults.yaml
data:
  produces:
    keys:
      - "{site_id}:demo-app:state:*"
install:
  prerequisites:
    commands: [bash]
  steps:
    - name: create-marker
      run: scripts/step1.sh
      on_failure: fatal
      requires_sudo: false
      timeout_seconds: 15
  health_check: scripts/health.sh
uninstall:
  steps:
    - name: cleanup
      run: scripts/uninst.sh
      on_failure: warn
EOF

# Test NX-seeding directly with a mock ValKey store
(
    # shellcheck source=../../lib/manifest-install.sh
    source "$HERE/lib/manifest-install.sh"
    STORE="$SB/vk_store"
    mkdir -p "$STORE"
    printf '999\n' > "$STORE/site_a:demo-app:config:ttl"
    _manifest_valkey_cli() {
        if [[ "$1" == SET && "${4:-}" == NX ]]; then
            local k="$2" v="$3"
            if [[ -e "$STORE/$k" ]]; then
                echo ""
            else
                printf '%s\n' "$v" > "$STORE/$k"
                echo "OK"
            fi
        fi
    }
    service_seed_config_defaults "$SB/svc_good/geodeploy.yaml" site_a >/dev/null
)
is "NX-seed preserved pre-existing operator override (ttl=999)" "$(cat "$SB/vk_store/site_a:demo-app:config:ttl")" 999
is "NX-seed wrote missing nested key cache:enabled=true" "$(cat "$SB/vk_store/site_a:demo-app:config:cache:enabled")" true
is "NX-seed wrote missing nested key cache:prefix=demo_" "$(cat "$SB/vk_store/site_a:demo-app:config:cache:prefix")" demo_

echo "== 4. geodineum service onboard (full happy path + fail-fast policy + rollback)"
GEODINEUM_NO_BANNER=1 "$HERE/geodineum" service onboard "$SB/svc_good/geodeploy.yaml" --site site_a >/dev/null 2>&1
is "service onboard succeeds on valid service" "$?" 0
is "install step created marker" "$(cat "$SB/svc_good/marker")" installed

# Fail-fast on ACL policy violation BEFORE executing any install step
mkdir -p "$SB/svc_badpol/scripts"
cat > "$SB/svc_badpol/scripts/boom.sh" <<EOF
#!/bin/bash
touch "$SB/svc_badpol/SHOULD_NOT_RUN"
EOF
chmod 0750 "$SB/svc_badpol/scripts/boom.sh"
cat > "$SB/svc_badpol/geodeploy.yaml" <<'EOF'
name: bad-pol
version: 1.0.0
description: Service with forbidden ACL grant
data:
  produces:
    keys:
      - "{default}:gcore:secrets:*"
install:
  steps:
    - name: boom
      run: scripts/boom.sh
      on_failure: fatal
EOF
GEODINEUM_NO_BANNER=1 "$HERE/geodineum" service onboard "$SB/svc_badpol/geodeploy.yaml" --site site_a >/dev/null 2>&1
is "service onboard refuses forbidden ACL policy" "$(( $? != 0 ))" 1
is "install step never ran after policy refusal" "$([[ -e "$SB/svc_badpol/SHOULD_NOT_RUN" ]] && echo ran || echo blocked)" blocked

# Rollback on fatal step failure
cat > "$SB/svc_good/scripts/fail_step.sh" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod 0750 "$SB/svc_good/scripts/fail_step.sh"
sed -i 's|scripts/step1.sh|scripts/fail_step.sh|' "$SB/svc_good/geodeploy.yaml"
GEODINEUM_NO_BANNER=1 "$HERE/geodineum" service onboard "$SB/svc_good/geodeploy.yaml" --site site_a --rollback-on-fail >/dev/null 2>&1
is "service onboard returns non-zero on failing install step" "$(( $? != 0 ))" 1
is "--rollback-on-fail ran uninstall.steps" "$(cat "$SB/svc_good/rolled_back" 2>/dev/null)" rolled-back

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
