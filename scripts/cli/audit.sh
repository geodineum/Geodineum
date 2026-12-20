#!/bin/bash
# =============================================================================
# audit.sh — Geodineum Manifest-to-Live-State Drift & Trust Auditor
# =============================================================================
# Verifies declared manifests, ACL namespace policy, execution & signature
# trust boundaries, static secret hygiene, and (in live mode) host filesystem
# permission drift, group isolation allowlists, and ValKey ACL parity.
#
# Usage:
#   geodineum audit [--offline | --live] [--root <dir>] [--site <id>]
#                   [--json] [--quiet]
#
# Exit codes:
#   0  All checks passed (no FAIL findings)
#   1  One or more FAIL findings detected
#   2  Usage error
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LIB_DIR="${REPO_ROOT}/lib"

# shellcheck source=/dev/null
source "${LIB_DIR}/manifest-policy.sh"
# shellcheck source=/dev/null
source "${LIB_DIR}/manifest-trust.sh"

usage() {
    cat <<'EOF'
Usage: geodineum audit [options]

Audits manifests, ValKey ACL namespace policy, execution trust boundaries,
secret-in-argv posture, and (when live) filesystem/group/ValKey drift.

Options:
  --offline          Run manifest, policy, trust, and static checks only (no root/ValKey needed)
  --live             Include live host checks (safe-fs --dry-run drift, group isolation, ValKey ACLs)
  --root <dir>       Root directory to scan for geodeploy.yaml manifests
                     (default: repo root in --offline mode, else $GEODINEUM_ROOT or /opt/geodineum)
  --site <id>        Site/tenant id used for ACL policy interpolation (default: audit_site)
  --json             Emit machine-readable JSON report to stdout
  -q, --quiet        Only print WARN/FAIL lines and final summary
  -h, --help         Show this help

Exit codes:
  0  No FAIL findings
  1  One or more FAIL findings
  2  Usage error
EOF
}

MODE="auto"
SCAN_ROOT=""
SITE_ID="audit_site"
JSON_OUT=0
QUIET=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --offline) MODE="offline"; shift ;;
        --live)    MODE="live"; shift ;;
        --root)    [[ $# -ge 2 ]] || { echo "ERROR: --root requires a path" >&2; exit 2; }; SCAN_ROOT="$2"; shift 2 ;;
        --site)    [[ $# -ge 2 ]] || { echo "ERROR: --site requires an id" >&2; exit 2; }; SITE_ID="$2"; shift 2 ;;
        --json)    JSON_OUT=1; shift ;;
        -q|--quiet) QUIET=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *)         echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if ! _policy_valid_ident "$SITE_ID"; then
    echo "ERROR: --site must match ^[A-Za-z0-9_.-]+$" >&2
    exit 2
fi

if [[ "$MODE" == "auto" ]]; then
    if [[ -d /etc/geodineum && "${EUID:-$(id -u)}" -eq 0 ]]; then
        MODE="live"
    else
        MODE="offline"
    fi
fi

if [[ -z "$SCAN_ROOT" ]]; then
    if [[ "$MODE" == "offline" ]]; then
        SCAN_ROOT="$REPO_ROOT"
    else
        SCAN_ROOT="${GEODINEUM_ROOT:-/opt/geodineum}"
    fi
fi

if [[ ! -d "$SCAN_ROOT" ]]; then
    echo "ERROR: scan root does not exist: ${SCAN_ROOT}" >&2
    exit 2
fi
SCAN_ROOT="$(cd "$SCAN_ROOT" && pwd)"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
FINDINGS_FILE="$(mktemp "${TMPDIR:-/tmp}/geodineum-audit.XXXXXX")"
trap 'rm -f "${FINDINGS_FILE:-}"' EXIT

record() {
    local level="$1" check="$2" target="$3" detail="$4"
    case "$level" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        WARN) WARN_COUNT=$((WARN_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
    esac
    printf '%s\t%s\t%s\t%s\n' "$level" "$check" "$target" "$detail" >> "$FINDINGS_FILE"
    if (( ! JSON_OUT )); then
        if [[ "$level" != "PASS" || $QUIET -eq 0 ]]; then
            printf '%-4s  %-22s  %-42s  %s\n' "$level" "$check" "$target" "$detail"
        fi
    fi
}

# ---- Discover manifests under SCAN_ROOT ------------------------------------
MANIFESTS=()
if [[ -f "${SCAN_ROOT}/geodeploy.yaml" && ! -L "${SCAN_ROOT}/geodeploy.yaml" ]]; then
    MANIFESTS+=("${SCAN_ROOT}/geodeploy.yaml")
fi
while IFS= read -r m; do
    [[ -n "$m" && -f "$m" && ! -L "$m" ]] || continue
    [[ "$m" == "${SCAN_ROOT}/geodeploy.yaml" ]] && continue
    MANIFESTS+=("$m")
done < <(
    for pat in \
        "${SCAN_ROOT}"/*/geodeploy.yaml \
        "${SCAN_ROOT}"/services/*/geodeploy.yaml \
        "${SCAN_ROOT}"/*/services/*/geodeploy.yaml \
        "${SCAN_ROOT}"/pro/*/*/geodeploy.yaml; do
        [[ -f "$pat" ]] && printf '%s\n' "$pat"
    done | sort -u
)

# ---- 1. Manifest schema validation -----------------------------------------
if (( ${#MANIFESTS[@]} == 0 )); then
    record WARN "manifest-discovery" "$SCAN_ROOT" "no geodeploy.yaml manifests found"
else
    for m in "${MANIFESTS[@]}"; do
        rel_m="${m#"${SCAN_ROOT}/"}"
        [[ "$m" == "${SCAN_ROOT}/geodeploy.yaml" ]] && rel_m="geodeploy.yaml"
        val_out=""
        if val_out="$(GEODINEUM_NO_BANNER=1 "${REPO_ROOT}/geodineum" validate "$m" 2>&1)"; then
            record PASS "manifest-schema" "$rel_m" "valid against geodeploy-manifest.schema.yaml"
        else
            err_line="$(printf '%s\n' "$val_out" | grep -E 'at |YAML parse|Schema' | head -n 1 | sed 's/^[[:space:]]*//')"
            record FAIL "manifest-schema" "$rel_m" "${err_line:-schema validation failed}"
        fi
    done
fi

# ---- 2. ValKey ACL namespace policy lint -----------------------------------
for m in "${MANIFESTS[@]}"; do
    rel_m="${m#"${SCAN_ROOT}/"}"
    [[ "$m" == "${SCAN_ROOT}/geodeploy.yaml" ]] && rel_m="geodeploy.yaml"
    pol_out=""
    if pol_out="$("${REPO_ROOT}/scripts/cli/policy-lint.sh" --site "$SITE_ID" --quiet "$m" 2>&1)"; then
        record PASS "acl-policy" "$rel_m" "all declared patterns satisfy namespace policy"
    else
        err_line="$(printf '%s\n' "$pol_out" | grep -E 'POLICY (DENY|ERROR|REFUSE)' | head -n 1 | sed 's/^[[:space:]]*//')"
        record FAIL "acl-policy" "$rel_m" "${err_line:-ACL policy violation}"
    fi
done

# ---- 3. Manifest execution & signature trust boundaries --------------------
for m in "${MANIFESTS[@]}"; do
    rel_m="${m#"${SCAN_ROOT}/"}"
    [[ "$m" == "${SCAN_ROOT}/geodeploy.yaml" ]] && rel_m="geodeploy.yaml"
    mdir="$(dirname "$m")"

    # Optional Ed25519 manifest signature verification (enforced when allowed-signers is active)
    sig_err=""
    if sig_err="$(manifest_verify_signature "$m" 2>&1)"; then
        if [[ -s "${GEODINEUM_MANIFEST_ALLOWED_SIGNERS:-/etc/geodineum/manifest-allowed-signers}" || "${GEODINEUM_REQUIRE_SIGNED_MANIFEST:-auto}" =~ ^(true|1|yes)$ ]]; then
            record PASS "manifest-signature" "$rel_m" "Ed25519 signature verified"
        fi
    else
        record FAIL "manifest-signature" "$rel_m" "$(printf '%s' "$sig_err" | tr '\n' ' ')"
    fi

    # Extract every executable/file path referenced by the manifest and check containment + symlink + perms
    abs_m="$(readlink -f "$m")"
    refs="$( (cd / && /usr/bin/python3 -I -c '
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    d = yaml.safe_load(fh) or {}
if not isinstance(d, dict):
    sys.exit(0)
def emit(kind, rel):
    if isinstance(rel, str) and rel.strip():
        print(f"{kind}\t{rel.strip()}")
cli = d.get("cli") or {}
if isinstance(cli, dict):
    for c in cli.get("commands") or []:
        if isinstance(c, dict):
            emit("cli.handler", c.get("handler"))
            emit("cli.fallback", c.get("fallback"))
inst = d.get("install") or {}
if isinstance(inst, dict):
    for s in inst.get("steps") or []:
        if isinstance(s, dict):
            emit("install.step", s.get("run"))
    emit("install.health", inst.get("health_check"))
uninst = d.get("uninstall") or {}
if isinstance(uninst, dict):
    for s in uninst.get("steps") or []:
        if isinstance(s, dict):
            emit("uninstall.step", s.get("run"))
cfg = d.get("config") or {}
if isinstance(cfg, dict):
    emit("config.defaults", cfg.get("defaults"))
' "$abs_m" 2>/dev/null) || true)"

    if [[ -n "$refs" ]]; then
        trust_bad=0
        trust_checked=0
        while IFS=$'\t' read -r ref_kind ref_rel; do
            [[ -n "$ref_rel" ]] || continue
            trust_checked=$((trust_checked + 1))
            t_err=""
            if [[ "$ref_kind" == "config.defaults" ]]; then
                if ! t_err="$(manifest_safe_child_path "$mdir" "$ref_rel" 2>&1 >/dev/null)"; then
                    record FAIL "manifest-trust" "${rel_m}:${ref_kind}" "${ref_rel} — ${t_err}"
                    trust_bad=$((trust_bad + 1))
                fi
            else
                ref_tier="root"
                [[ "$ref_kind" == cli.* ]] && ref_tier="cli"
                if ! t_err="$(manifest_check_exec_trust "$mdir" "$ref_rel" "${rel_m}:${ref_kind}" "$ref_tier" 2>&1 >/dev/null)"; then
                    record FAIL "manifest-trust" "${rel_m}:${ref_kind}" "${ref_rel} — ${t_err}"
                    trust_bad=$((trust_bad + 1))
                fi
            fi
        done <<< "$refs"
        if (( trust_bad == 0 )); then
            record PASS "manifest-trust" "$rel_m" "${trust_checked} declared path(s) contained, non-symlink, safe perms"
        fi
    fi
done

# ---- 4. Static secret-in-argv check (when inside a git repo) ---------------
if [[ -d "${SCAN_ROOT}/.git" && -f "${REPO_ROOT}/tests/no-secret-in-argv.sh" ]]; then
    if bash "${REPO_ROOT}/tests/no-secret-in-argv.sh" "$SCAN_ROOT" >/dev/null 2>&1; then
        record PASS "secret-in-argv" "$SCAN_ROOT" "zero plaintext ValKey passwords in shell argv"
    else
        record FAIL "secret-in-argv" "$SCAN_ROOT" "plaintext ValKey password pattern detected in shell argv"
    fi
fi

# ---- 5. Live host posture checks (--live) ----------------------------------
if [[ "$MODE" == "live" ]]; then
    # 5a. Group isolation allowlist: www-data must never hold privileged or dash groups
    if id www-data >/dev/null 2>&1; then
        www_groups="$(id -nG www-data 2>/dev/null || true)"
        bad_g=""
        for g in gnode geodineum geodineum-creds geodineum-dash; do
            if tr ' ' '\n' <<< "$www_groups" | grep -qxF "$g"; then
                bad_g+="${bad_g:+, }${g}"
            fi
        done
        if [[ -z "$bad_g" ]]; then
            record PASS "group-isolation" "www-data" "not a member of gnode/geodineum/geodineum-creds/geodineum-dash"
        else
            record FAIL "group-isolation" "www-data" "forbidden group membership: ${bad_g}"
        fi
    fi

    # 5b. No web_* site pool user in geodineum-dash
    if getent group geodineum-dash >/dev/null 2>&1; then
        dash_bad="$(getent group geodineum-dash | cut -d: -f4 | tr ',' '\n' | grep -E '^(www-data|web_)' | tr '\n' ',' | sed 's/,$//' || true)"
        if [[ -z "$dash_bad" ]]; then
            record PASS "group-isolation" "geodineum-dash" "no web/site-pool accounts hold dashboard token group"
        else
            record FAIL "group-isolation" "geodineum-dash" "web accounts in geodineum-dash: ${dash_bad}"
        fi
    fi

    # 5c. safe-fs.py --dry-run permission drift check on /etc/geodineum/credentials and /var/log/geodineum/deploy
    SAFE_FS="${LIB_DIR}/safe-fs.py"
    if [[ -f "$SAFE_FS" && ! -L "$SAFE_FS" ]]; then
        if [[ -d /etc/geodineum/credentials ]]; then
            cred_drift="$( (cd / && /usr/bin/python3 -I "$SAFE_FS" mode /etc/geodineum/credentials 0751 --dry-run --print-fixed 2>/dev/null) || true)"
            if [[ -z "$cred_drift" ]]; then
                record PASS "fs-drift" "/etc/geodineum/credentials" "mode 0751 converged"
            else
                record WARN "fs-drift" "/etc/geodineum/credentials" "mode drift detected (expected 0751)"
            fi
        fi
        if [[ -d /var/log/geodineum/deploy ]]; then
            dep_drift="$( (cd / && /usr/bin/python3 -I "$SAFE_FS" own-tree /var/log/geodineum/deploy root:geodineum --dry-run --print-fixed 2>/dev/null | head -n 5) || true)"
            if [[ -z "$dep_drift" ]]; then
                record PASS "fs-drift" "/var/log/geodineum/deploy" "ownership root:geodineum converged"
            else
                record FAIL "fs-drift" "/var/log/geodineum/deploy" "non-root ownership drift inside deploy log dir"
            fi
        fi
    fi

    # 5d. Live ValKey client ACL audit: ensure no gnode_client_* user holds wildcard '~*', '+@all',
    # unexpected '+keys', or unauthorized '+scan' (non-site daemons/apps without keyspace_scan: true)
    admin_pw="${VALKEY_CREDS_PATH:-/etc/geodineum/credentials}/valkey.password"
    if [[ -r "$admin_pw" ]] && command -v valkey-cli >/dev/null 2>&1; then
        vk_port="${VALKEY_PORT:-47445}"
        vk_host="${VALKEY_HOST:-127.0.0.1}"
        vk_pw="$(cat "$admin_pw" 2>/dev/null || true)"
        if [[ -n "$vk_pw" ]]; then
            bad_acls=""
            scan_keys_tmp="$(mktemp "${TMPDIR:-/tmp}/geodineum-audit-acl.XXXXXX")"
            ents_tmp="$(mktemp "${TMPDIR:-/tmp}/geodineum-audit-ents.XXXXXX")"
            : > "$scan_keys_tmp"
            REDISCLI_AUTH="$vk_pw" valkey-cli -h "$vk_host" -p "$vk_port" --no-auth-warning --raw \
                HGETALL '{geodineum}:gnode:constellation:entities' > "$ents_tmp" 2>/dev/null || : > "$ents_tmp"
            while IFS= read -r acl_line; do
                [[ "$acl_line" == "user gnode_client_"* ]] || continue
                acl_user="${acl_line#user }"
                acl_user="${acl_user%% *}"
                if [[ " $acl_line " == *" ~* "* || " $acl_line " == *" +@all "* ]]; then
                    bad_acls+="${bad_acls:+, }${acl_user}"
                fi
                # Skip disabled users for live command-grant checks
                [[ " $acl_line " == *" on "* ]] || continue
                dr_scan="$(REDISCLI_AUTH="$vk_pw" valkey-cli -h "$vk_host" -p "$vk_port" --no-auth-warning --raw \
                    ACL DRYRUN "$acl_user" SCAN 0 2>&1 | head -n 1 || true)"
                dr_keys="$(REDISCLI_AUTH="$vk_pw" valkey-cli -h "$vk_host" -p "$vk_port" --no-auth-warning --raw \
                    ACL DRYRUN "$acl_user" KEYS '*' 2>&1 | head -n 1 || true)"
                printf '%s\t%s\t%s\n' "$acl_user" \
                    "$([[ "$dr_scan" == "OK" ]] && echo 1 || echo 0)" \
                    "$([[ "$dr_keys" == "OK" ]] && echo 1 || echo 0)" >> "$scan_keys_tmp"
            done < <(REDISCLI_AUTH="$vk_pw" valkey-cli -h "$vk_host" -p "$vk_port" --no-auth-warning ACL LIST 2>/dev/null || true)

            if [[ -z "$bad_acls" ]]; then
                record PASS "valkey-acl-live" "gnode_client_*" "no client ACL holds wildcard '~*' or '+@all'"
            else
                record FAIL "valkey-acl-live" "gnode_client_*" "over-broad live ACL on: ${bad_acls}"
            fi

            acl_scan_summary="$( (cd / && /usr/bin/python3 -I -c '
import glob, json, os, re, sys
sk_path, ents_path, scan_root = sys.argv[1], sys.argv[2], sys.argv[3]
SHAPES = {"1": "node", "2": "component", "3.1": "site", "3.2": "app", "3.3": "daemon"}
PROFILE_SHAPE = {"web": "site", "headless": "app", "service": "daemon", "system": "daemon", "component": "daemon"}

ent_shapes = {}
el = [x.rstrip("\n") for x in open(ents_path, encoding="utf-8", errors="replace")]
for i in range(0, len(el) - 1, 2):
    eid, raw = el[i], el[i + 1]
    if not eid:
        continue
    try:
        d = json.loads(raw)
    except Exception:
        continue
    if not isinstance(d, dict):
        continue
    sh = str(d.get("sh", "") or "")
    shape = SHAPES.get(sh) or (d.get("shape") if isinstance(d.get("shape"), str) else "")
    if shape:
        ent_shapes[eid] = shape

def parse_manifest(path):
    ids, shape, profile, kscan = set(), "", "", None
    in_gnode = False
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if re.match(r"^[A-Za-z0-9_-]+:", line):
                    in_gnode = line.startswith("gnode:")
                m = re.match(r"^\s*keyspace_scan:\s*[\"'\'']?(true|false)[\"'\'']?(?:\s*(?:#.*)?)?$", line)
                if m:
                    kscan = m.group(1)
                m = re.match(r"^profile:\s*[\"'\'']?([A-Za-z0-9_-]+)[\"'\'']?", line)
                if m:
                    profile = m.group(1)
                if in_gnode:
                    m = re.match(r"^\s+shape:\s*[\"'\'']?([A-Za-z0-9_-]+)[\"'\'']?", line)
                    if m:
                        shape = m.group(1)
                    m = re.match(r"^\s+heartbeat:\s*[\"'\'']?([A-Za-z0-9_-]+)[\"'\'']?", line)
                    if m:
                        ids.add(m.group(1))
                m = re.match(r"^\s*-\s*(?:id|name):\s*[\"'\'']?([A-Za-z0-9_-]+)[\"'\'']?", line)
                if m:
                    ids.add(m.group(1))
    except OSError:
        return {}
    if not shape and profile in PROFILE_SHAPE:
        shape = PROFILE_SHAPE[profile]
    return {sid: {"shape": shape, "keyspace_scan": kscan} for sid in ids}

mfiles = []
disc = "/etc/geodineum/components/gnode-daemon/discovery-paths.conf"
if os.path.isfile(disc):
    try:
        for l in open(disc, encoding="utf-8", errors="replace"):
            p = l.strip()
            if not p or p.startswith("#"):
                continue
            if os.path.isfile(p):
                mfiles.append(p)
            elif os.path.isdir(p):
                for c in (os.path.join(p, "gnode_services.yaml"), os.path.join(p, ".geodineum", "gnode_services.yaml")):
                    if os.path.isfile(c):
                        mfiles.append(c)
    except OSError:
        pass

roots = [scan_root, "/opt/geodineum", "/var/www"] + glob.glob("/home/*/gh")
for r in roots:
    if not r or not os.path.isdir(r):
        continue
    for pat in (
        os.path.join(r, ".geodineum", "gnode_services.yaml"),
        os.path.join(r, "*", ".geodineum", "gnode_services.yaml"),
        os.path.join(r, "*", "*", ".geodineum", "gnode_services.yaml"),
    ):
        mfiles.extend(sorted(glob.glob(pat)))

# what is deployed decides before a checkout: discovery paths first, then the roots in their order
manifests = {}
seen = set()
for mf in mfiles:
    rp = os.path.realpath(mf)
    if rp in seen:
        continue
    seen.add(rp)
    for sid, info in parse_manifest(rp).items():
        manifests.setdefault(sid, info)

keys_bad, scan_bad, scan_warn = [], [], []
for line in open(sk_path, encoding="utf-8", errors="replace"):
    parts = line.rstrip("\n").split("\t")
    if len(parts) != 3:
        continue
    u, has_scan, has_keys = parts[0], parts[1] == "1", parts[2] == "1"
    sid = u[len("gnode_client_"):]
    if has_keys:
        keys_bad.append(u)
    if has_scan:
        m = manifests.get(sid) or {}
        kscan = m.get("keyspace_scan")
        shape = ent_shapes.get(sid) or m.get("shape") or ""
        if not shape and os.path.isfile(f"/etc/geodineum/site-pools/{sid}.env"):
            shape = "site"
        if kscan == "true":
            continue
        if kscan == "false":
            scan_bad.append(f"{u}(keyspace_scan=false)")
        elif shape == "site":
            continue
        elif shape:
            scan_bad.append(f"{u}({shape})")
        else:
            scan_warn.append(u)

print("KEYS_BAD=" + ", ".join(keys_bad))
print("SCAN_BAD=" + ", ".join(scan_bad))
print("SCAN_WARN=" + ", ".join(scan_warn))
print("EVALUATED=1")
' "$scan_keys_tmp" "$ents_tmp" "$SCAN_ROOT" 2>/dev/null) || true)"
            rm -f "$scan_keys_tmp" "$ents_tmp"

            keys_bad="$(sed -n 's/^KEYS_BAD=//p' <<< "$acl_scan_summary")"
            scan_bad="$(sed -n 's/^SCAN_BAD=//p' <<< "$acl_scan_summary")"
            scan_warn="$(sed -n 's/^SCAN_WARN=//p' <<< "$acl_scan_summary")"

            if [[ "$acl_scan_summary" != *"EVALUATED=1"* ]]; then
                record WARN "valkey-acl-keys" "gnode_client_*" "'+keys' and '+scan' grants could not be evaluated"
            elif [[ -z "$keys_bad" ]]; then
                record PASS "valkey-acl-keys" "gnode_client_*" "no client ACL holds unexpected '+keys'"
            else
                record FAIL "valkey-acl-keys" "gnode_client_*" "unexpected '+keys' grant on: ${keys_bad}"
            fi

            if [[ "$acl_scan_summary" != *"EVALUATED=1"* ]]; then
                :
            elif [[ -n "$scan_bad" ]]; then
                record FAIL "valkey-acl-scan" "gnode_client_*" "unauthorized '+scan' on non-site/opted-out accounts: ${scan_bad}${scan_warn:+; shape unknown: ${scan_warn}}"
            elif [[ -n "$scan_warn" ]]; then
                record WARN "valkey-acl-scan" "gnode_client_*" "'+scan' held by accounts with unresolved shape/manifest: ${scan_warn}"
            else
                record PASS "valkey-acl-scan" "gnode_client_*" "all '+scan' grants match site shape or manifest keyspace_scan: true"
            fi
        fi
    fi
fi

# ---- Final output ----------------------------------------------------------
if (( JSON_OUT )); then
    (cd / && /usr/bin/python3 -I -c '
import json, sys
mode, root, p, w, f, fpath = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), sys.argv[6]
findings = []
with open(fpath, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.rstrip("\n").split("\t", 3)
        if len(parts) == 4:
            findings.append({"level": parts[0], "check": parts[1], "target": parts[2], "detail": parts[3]})
print(json.dumps({
    "ok": f == 0,
    "mode": mode,
    "root": root,
    "summary": {"pass": p, "warn": w, "fail": f},
    "findings": findings,
}, indent=2))
' "$MODE" "$SCAN_ROOT" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$FINDINGS_FILE")
else
    echo ""
    echo "Audit (${MODE}, root=${SCAN_ROOT}): ${PASS_COUNT} pass, ${WARN_COUNT} warn, ${FAIL_COUNT} fail"
fi

(( FAIL_COUNT == 0 ))
