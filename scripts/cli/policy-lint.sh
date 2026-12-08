#!/bin/bash
# =============================================================================
# policy-lint.sh — Offline ValKey ACL namespace policy linter for manifests
# =============================================================================
# Validates geodeploy.yaml / gnode_services.yaml data.consumes/produces key,
# stream, and channel patterns against Geodineum's static namespace policy
# (lib/manifest-policy.sh) without needing a live ValKey server or root.
#
# Usage:
#   geodineum policy lint <manifest.yaml> [manifest2.yaml ...]
#                         [--site <site_id>] [--service <name>]
#                         [--ecosystem <constellation>] [--json] [--quiet]
#
# Exit codes:
#   0  All manifests pass namespace policy
#   1  One or more manifests violated namespace policy
#   2  Usage error or missing manifest file
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

POLICY_LIB=""
for _cand in "${REPO_ROOT}/lib/manifest-policy.sh" "${GEODINEUM_LIB:-/usr/local/lib/geodineum}/manifest-policy.sh"; do
    if [[ -r "$_cand" ]]; then
        POLICY_LIB="$_cand"
        break
    fi
done
if [[ -z "$POLICY_LIB" ]]; then
    echo "ERROR: manifest-policy.sh not found" >&2
    exit 2
fi
# shellcheck source=../../lib/manifest-policy.sh
source "$POLICY_LIB"

usage() {
    cat <<'EOF'
Usage: policy-lint.sh [options] <manifest.yaml> [manifest2.yaml ...]

Lints Geodineum manifests (geodeploy.yaml / gnode_services.yaml) offline
against the ValKey ACL namespace policy and prints the composed least-privilege
ACL key & channel grants (including %R~ read-only downgrades).

Options:
  --site <id>          Site / tenant identifier for {site_id} interpolation (default: example_site)
  --service <name>     Service name for {service} interpolation (default: same as --site)
  --ecosystem <name>   Override constellation namespace (default: manifest's gnode.constellation or geodineum)
  --json               Emit machine-readable JSON report to stdout
  --quiet, -q          Suppress grant listing on success; only print violations
  -h, --help           Show this help

Exit codes:
  0  All manifests passed policy
  1  Policy violation(s) detected
  2  Usage error or unreadable file
EOF
}

SITE_ID="example_site"
SERVICE_NAME=""
ECOSYSTEM_OVERRIDE=""
JSON_OUT=0
QUIET=0
MANIFESTS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --site)      [[ $# -ge 2 ]] || { echo "ERROR: --site requires a value" >&2; exit 2; }; SITE_ID="$2"; shift 2 ;;
        --service)   [[ $# -ge 2 ]] || { echo "ERROR: --service requires a value" >&2; exit 2; }; SERVICE_NAME="$2"; shift 2 ;;
        --ecosystem) [[ $# -ge 2 ]] || { echo "ERROR: --ecosystem requires a value" >&2; exit 2; }; ECOSYSTEM_OVERRIDE="$2"; shift 2 ;;
        --json)      JSON_OUT=1; shift ;;
        -q|--quiet)  QUIET=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        --)          shift; while [[ $# -gt 0 ]]; do MANIFESTS+=("$1"); shift; done ;;
        -*)          echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)           MANIFESTS+=("$1"); shift ;;
    esac
done

[[ -n "$SERVICE_NAME" ]] || SERVICE_NAME="$SITE_ID"

if (( ${#MANIFESTS[@]} == 0 )); then
    echo "ERROR: at least one manifest file is required" >&2
    usage >&2
    exit 2
fi

if ! _policy_valid_ident "$SITE_ID" || ! _policy_valid_ident "$SERVICE_NAME"; then
    echo "ERROR: --site and --service must match ^[A-Za-z0-9_.-]+$" >&2
    exit 2
fi
if [[ -n "$ECOSYSTEM_OVERRIDE" ]] && ! _policy_valid_ident "$ECOSYSTEM_OVERRIDE"; then
    echo "ERROR: --ecosystem must match ^[A-Za-z0-9_.-]+$" >&2
    exit 2
fi

overall_rc=0
json_records=()

for manifest in "${MANIFESTS[@]}"; do
    if [[ ! -f "$manifest" || ! -r "$manifest" ]]; then
        echo "ERROR: manifest not readable: ${manifest}" >&2
        exit 2
    fi

    eco="${ECOSYSTEM_OVERRIDE:-$(policy_manifest_constellation "$manifest")}"
    if ! _policy_valid_ident "$eco"; then
        echo "ERROR: invalid constellation identifier '${eco}' in ${manifest}" >&2
        overall_rc=1
        continue
    fi

    key_err_file="$(mktemp "${TMPDIR:-/tmp}/policy-lint-k.XXXXXX")"
    chan_err_file="$(mktemp "${TMPDIR:-/tmp}/policy-lint-c.XXXXXX")"
    trap 'rm -f "${key_err_file:-}" "${chan_err_file:-}"' EXIT

    key_rc=0
    chan_rc=0
    keys_out="$(policy_compose_key_grants "$manifest" "$SITE_ID" "$SERVICE_NAME" "$eco" 2>"$key_err_file")" || key_rc=$?
    chans_out="$(policy_compose_channel_grants "$manifest" "$SITE_ID" "$SERVICE_NAME" "$eco" 2>"$chan_err_file")" || chan_rc=$?

    err_text="$(cat "$key_err_file" "$chan_err_file")"
    rm -f "$key_err_file" "$chan_err_file"

    status="pass"
    if (( key_rc != 0 || chan_rc != 0 )); then
        status="fail"
        overall_rc=1
    fi

    if (( JSON_OUT )); then
        rec="$(/usr/bin/python3 -I -c '
import json, sys
manifest, status, site, service, eco, keys_s, chans_s, errs_s = sys.argv[1:9]
keys = [x for x in keys_s.splitlines() if x]
chans = [x for x in chans_s.splitlines() if x]
errs = [x.strip() for x in errs_s.splitlines() if x.strip()]
print(json.dumps({
    "manifest": manifest,
    "status": status,
    "site_id": site,
    "service": service,
    "ecosystem": eco,
    "key_grants": keys,
    "channel_grants": chans,
    "errors": errs,
}))
' "$manifest" "$status" "$SITE_ID" "$SERVICE_NAME" "$eco" "$keys_out" "$chans_out" "$err_text")"
        json_records+=("$rec")
    else
        if [[ "$status" == "pass" ]]; then
            if (( ! QUIET )); then
                echo "PASS  ${manifest}  (site=${SITE_ID} service=${SERVICE_NAME} ecosystem=${eco})"
                if [[ -n "$keys_out" ]]; then
                    while IFS= read -r g; do [[ -n "$g" ]] && echo "  key      ${g}"; done <<< "$keys_out"
                fi
                if [[ -n "$chans_out" ]]; then
                    while IFS= read -r g; do [[ -n "$g" ]] && echo "  channel  ${g}"; done <<< "$chans_out"
                fi
            fi
        else
            echo "FAIL  ${manifest}  (site=${SITE_ID} service=${SERVICE_NAME} ecosystem=${eco})" >&2
            [[ -n "$err_text" ]] && printf '%s\n' "$err_text" >&2
        fi
    fi
done

if (( JSON_OUT )); then
    /usr/bin/python3 -I -c '
import json, sys
items = [json.loads(x) for x in sys.argv[1:]]
print(json.dumps({"ok": all(i["status"] == "pass" for i in items), "results": items}, indent=2))
' "${json_records[@]}"
fi

exit "$overall_rc"
