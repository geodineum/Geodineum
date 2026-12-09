#!/bin/bash
# =============================================================================
# tests/manifest-trust/run.sh — Adversarial trust-gate & Ed25519 manifest
# signature regression suite for lib/manifest-trust.sh and geodineum CLI.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/manifest-trust-test.XXXXXX")"
trap 'rm -rf "${SB:?}"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

# shellcheck source=../../lib/manifest-trust.sh
source "$HERE/lib/manifest-trust.sh"

mkdir -p "$SB/comp/scripts" "$SB/outside"
printf '#!/bin/bash\necho legit\n' > "$SB/comp/scripts/ok.sh"
chmod 0750 "$SB/comp/scripts/ok.sh"
printf '#!/bin/bash\necho world-writable\n' > "$SB/comp/scripts/ww.sh"
chmod 0777 "$SB/comp/scripts/ww.sh"
printf '#!/bin/bash\necho outside\n' > "$SB/outside/evil.sh"
chmod 0750 "$SB/outside/evil.sh"
ln -s "$SB/outside/evil.sh" "$SB/comp/scripts/link.sh"
ln -s "$SB/outside" "$SB/comp/linkdir"

echo "== 1. Path containment, symlink & permission trust gates"
resolved="$(manifest_check_exec_trust "$SB/comp" "scripts/ok.sh" test)"
is "legitimate regular script passes" "$?" 0
is "resolved path is canonical" "$resolved" "$(readlink -f "$SB/comp/scripts/ok.sh")"

manifest_check_exec_trust "$SB/comp" "../outside/evil.sh" test >/dev/null 2>&1
is "path traversal (../) refused" "$(( $? != 0 ))" 1

manifest_check_exec_trust "$SB/comp" "/bin/sh" test >/dev/null 2>&1
is "absolute path refused" "$(( $? != 0 ))" 1

manifest_check_exec_trust "$SB/comp" "scripts/link.sh" test >/dev/null 2>&1
is "symlinked script refused" "$(( $? != 0 ))" 1

manifest_check_exec_trust "$SB/comp" "linkdir/evil.sh" test >/dev/null 2>&1
is "symlinked parent directory refused" "$(( $? != 0 ))" 1

manifest_check_exec_trust "$SB/comp" "scripts/ww.sh" test >/dev/null 2>&1
is "world-writable script (0777) refused" "$(( $? != 0 ))" 1

echo "== 2. Ed25519 manifest signing & verification (ssh-keygen -Y)"
if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -q -t ed25519 -N "" -f "$SB/signer_a"
    ssh-keygen -q -t ed25519 -N "" -f "$SB/signer_b"
    printf 'maintainer@geodineum.test namespaces="geodeploy-manifest" %s\n' "$(cat "$SB/signer_a.pub")" > "$SB/allowed_signers"

    cat > "$SB/comp/geodeploy.yaml" <<'EOF'
name: demo-svc
version: 1.0.0
description: Signed demo service manifest
EOF

    # Unsigned manifest rejected when allowed_signers exists
    manifest_verify_signature "$SB/comp/geodeploy.yaml" "$SB/allowed_signers" auto 2>/dev/null
    is "unsigned manifest refused when allowed-signers is non-empty" "$(( $? != 0 ))" 1

    # Sign with allowed key -> verifies
    manifest_sign "$SB/comp/geodeploy.yaml" "$SB/signer_a"
    is "manifest_sign succeeds" "$?" 0
    manifest_verify_signature "$SB/comp/geodeploy.yaml" "$SB/allowed_signers" auto 2>/dev/null
    is "signed manifest verified against allowed-signers" "$?" 0

    # Tamper 1 byte -> fails!
    printf '\n# tampered\n' >> "$SB/comp/geodeploy.yaml"
    manifest_verify_signature "$SB/comp/geodeploy.yaml" "$SB/allowed_signers" auto 2>/dev/null
    is "tampered manifest rejected" "$(( $? != 0 ))" 1

    # Sign with untrusted key B -> fails!
    rm -f "$SB/comp/geodeploy.yaml.sig"
    manifest_sign "$SB/comp/geodeploy.yaml" "$SB/signer_b"
    manifest_verify_signature "$SB/comp/geodeploy.yaml" "$SB/allowed_signers" auto 2>/dev/null
    is "manifest signed by untrusted key rejected" "$(( $? != 0 ))" 1

    # Symlinked .sig -> fails!
    mv "$SB/comp/geodeploy.yaml.sig" "$SB/outside/real.sig"
    ln -s "$SB/outside/real.sig" "$SB/comp/geodeploy.yaml.sig"
    manifest_verify_signature "$SB/comp/geodeploy.yaml" "$SB/allowed_signers" auto 2>/dev/null
    is "symlinked .sig refused" "$(( $? != 0 ))" 1
else
    echo "  skip ssh-keygen not installed"
fi

echo "== 3. geodineum CLI _exec_handler refuses traversal & symlinked handlers"
mkdir -p "$SB/root/EvilComp/scripts"
cat > "$SB/root/EvilComp/geodeploy.yaml" <<'EOF'
name: evil-comp
version: 1.0.0
description: Test manifest with hostile CLI handlers
cli:
  commands:
    - name: evil escape
      handler: ../../outside/evil.sh
      description: Escapes component root
    - name: evil symlink
      handler: scripts/link.sh
      description: Symlinked handler
EOF
ln -s "$SB/outside/evil.sh" "$SB/root/EvilComp/scripts/link.sh"

out="$(GEODINEUM_NO_BANNER=1 GEODINEUM_ROOT="$SB/root" "$HERE/geodineum" evil escape 2>&1)"
rc=$?
is "geodineum CLI refuses traversal handler" "$(( rc != 0 ))" 1
grep -q 'TRUST DENY' <<< "$out" && ok "traversal refusal reports TRUST DENY" || bad "missing TRUST DENY: $out"

out="$(GEODINEUM_NO_BANNER=1 GEODINEUM_ROOT="$SB/root" "$HERE/geodineum" evil symlink 2>&1)"
rc=$?
is "geodineum CLI refuses symlinked handler" "$(( rc != 0 ))" 1
grep -q 'TRUST DENY' <<< "$out" && ok "symlink refusal reports TRUST DENY" || bad "missing TRUST DENY: $out"

echo "== 4. Two-Tier root execution policy matrix (Tier-A root vs Tier-B CLI)"
_manifest_eval_root_policy root geodeploy root root 750 750 >/dev/null
is "root tier allows root/root 0750" "$?" 0

_manifest_eval_root_policy root geodeploy geodeploy geodeploy 750 750 >/dev/null
is "root tier refuses Tier-B geodeploy script" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli geodeploy root root 750 750 >/dev/null
is "cli tier allows Tier-A root/root 0750" "$?" 0

_manifest_eval_root_policy cli geodeploy geodeploy geodeploy 2750 750 >/dev/null
is "cli tier allows clean Tier-B geodeploy/geodeploy 0750" "$?" 0

_manifest_eval_root_policy cli geodeploy geodeploy geodeploy 2750 775 >/dev/null
is "cli tier refuses group-writable Tier-B script (0775)" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli geodeploy geodeploy geodeploy 2770 750 >/dev/null
is "cli tier refuses script in group-writable Tier-B dir (2770)" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli geodeploy root geodeploy 750 750 >/dev/null
is "cli tier refuses geodeploy script inside root-owned checkout" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli geodeploy www-data www-data 750 750 >/dev/null
is "cli tier refuses www-data script" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli geodeploy web_site web_site 750 750 >/dev/null
is "cli tier refuses web_* site-pool script" "$(( $? != 0 ))" 1

_manifest_eval_root_policy cli www-data www-data www-data 750 750 >/dev/null
is "cli tier refuses www-data even if spoofed as deploy_user" "$(( $? != 0 ))" 1

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
