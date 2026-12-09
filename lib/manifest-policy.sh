#!/bin/bash
# =============================================================================
# manifest-policy.sh — static namespace policy for manifest-declared ACL grants
# =============================================================================
# Interpolates a manifest's consumes/produces patterns and refuses any outside
# the allowed prefixes below or containing ACL token-injection characters; one
# refusal aborts the whole composition.
# =============================================================================

[[ -n "${_GEODINEUM_MANIFEST_POLICY_SH:-}" ]] && return 0
_GEODINEUM_MANIFEST_POLICY_SH=1

# ---- Identifier & YAML helpers ---------------------------------------------

_policy_valid_ident() {
    [[ -n "${1:-}" && "$1" =~ ^[A-Za-z0-9_.-]+$ ]]
}

# Read a YAML scalar or list from a manifest using yq when available, falling
# back to isolated python3 -I + PyYAML so offline linting works without yq.
_policy_yaml_eval() {
    local manifest_path="$1" expr="$2"
    [[ -f "$manifest_path" ]] || return 1
    if command -v yq &>/dev/null; then
        yq eval "$expr" "$manifest_path" 2>/dev/null
        return $?
    fi
    command -v python3 &>/dev/null || return 1
    /usr/bin/python3 -I -c '
import sys, yaml
path, mode = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh) or {}
if not isinstance(doc, dict):
    sys.exit(0)

def dig(obj, dotted):
    cur = obj
    for part in dotted.lstrip(".").split("."):
        if not part:
            continue
        if isinstance(cur, dict) and part in cur:
            cur = cur[part]
        else:
            return None
    return cur

if mode == "constellation":
    v = dig(doc, ".gnode.constellation")
    print("" if v is None else str(v))
elif mode == "ewk":
    v = dig(doc, ".data.ecosystem_well_known")
    print("true" if v is True else "false")
elif mode == "has_data":
    paths = [
        ".data.consumes.streams", ".data.consumes.keys", ".data.consumes.channels",
        ".data.produces.streams", ".data.produces.keys", ".data.produces.channels",
        ".consumes", ".produces",
    ]
    total = 0
    for p in paths:
        v = dig(doc, p)
        if isinstance(v, list):
            total += len(v)
    print(total)
elif mode.startswith("list:"):
    v = dig(doc, mode[5:])
    if isinstance(v, list):
        for item in v:
            if item is not None:
                print(str(item))
' "$manifest_path" "$expr" 2>/dev/null
}

# Verify the manifest is syntactically valid YAML (mapping or empty document).
# Fails closed so corrupt manifests can never silently pass as 0 violations.
policy_validate_yaml() {
    local manifest_path="$1"
    [[ -f "$manifest_path" && -r "$manifest_path" ]] || {
        echo "  POLICY ERROR: manifest not readable: '$manifest_path'" >&2
        return 1
    }
    if command -v yq &>/dev/null; then
        local _ty
        if ! _ty="$(yq eval 'tag' "$manifest_path" 2>/dev/null)"; then
            echo "  POLICY ERROR: malformed YAML in '$manifest_path'" >&2
            return 1
        fi
        case "$_ty" in
            "!!map"|"!!null"|"") return 0 ;;
            *)
                echo "  POLICY ERROR: manifest root must be a YAML mapping (got ${_ty}): '$manifest_path'" >&2
                return 1
                ;;
        esac
    fi
    command -v python3 &>/dev/null || return 1
    if ! /usr/bin/python3 -I -c '
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh)
if doc is not None and not isinstance(doc, dict):
    sys.exit(2)
' "$manifest_path" 2>/dev/null; then
        echo "  POLICY ERROR: malformed YAML in '$manifest_path'" >&2
        return 1
    fi
    return 0
}

# ---- Interpolation ---------------------------------------------------------

# Usage: policy_interpolate <pattern> <site_id> [service-name] [ecosystem]
policy_interpolate() {
    local pattern="$1"
    local site_id="$2"
    local service_name="${3:-$site_id}"
    local ecosystem="${4:-geodineum}"
    local p="$pattern"
    p="${p//\{site_id\}/${site_id}}"
    p="${p//\{service\}/${service_name}}"
    p="${p//\{ecosystem\}/${ecosystem}}"
    printf '%s' "$p"
}

# Usage: policy_manifest_constellation <manifest_path> [default]
policy_manifest_constellation() {
    local manifest_path="$1" dflt="${2:-${GNODE_TOPOLOGY_NAMESPACE:-geodineum}}" c=""
    if [[ -f "$manifest_path" ]]; then
        if command -v yq &>/dev/null; then
            c=$(yq eval '.gnode.constellation // ""' "$manifest_path" 2>/dev/null | tr -d '"')
        else
            c=$(_policy_yaml_eval "$manifest_path" "constellation" || true)
        fi
    fi
    [[ -n "$c" && "$c" != "null" ]] && printf '%s' "$c" || printf '%s' "$dflt"
}

# ---- Allowed prefix list ---------------------------------------------------

_policy_well_known_prefixes() {
    local site_id="$1"
    local service_name="${2:-$site_id}"
    local ecosystem="${3:-geodineum}"
    cat <<EOF
{${site_id}}:${service_name}:
{${site_id}}:gnode:
{${site_id}}:gcore:
{${site_id}}:bundle:
{${site_id}}:cache:
{${site_id}}:metrics:
{${site_id}}:state:
{${site_id}}:events:
{${site_id}}:notify:
{${site_id}}:results:
{${site_id}}:
{${ecosystem}}:gnode:
$( [[ "$ecosystem" == "geodineum" ]] && cat <<SHARED
{default}:gcore:config:
gnode:site:
gnode:sites:
gnode:routing:
gnode:consumer_groups_verified:${site_id}:
topology:${site_id}:
template:${site_id}:
SHARED
)
error:${site_id}:
cache:${site_id}:
session:${site_id}:
${site_id}:error:
${site_id}:cache:
${site_id}:session:
${site_id}:gnode:
${site_id}:
EOF
}

# ---- Grant form ------------------------------------------------------------
# Only the daemon and the operator write shared keys: read-only (%R~) except
# the service's own 5-segment heartbeat key ({eco}:gnode:heartbeat:<env|*>:site_id:<node|*>).
# Usage: policy_key_grant_form <interpolated-pattern> <site_id> [ecosystem]
policy_key_grant_form() {
    local raw="$1"
    local site_id="$2"
    local ecosystem="${3:-geodineum}"
    # Normalize any single leading '~' so '~{geodineum}:gnode:*' can never bypass %R~ downgrade.
    local p="${raw#[~]}"

    # Strict 5-segment heartbeat check: env segment must be '*' or a simple identifier (no ':').
    local hb_tail=""
    if [[ "$p" == "{${ecosystem}}:gnode:heartbeat:"* ]]; then
        hb_tail="${p#\{${ecosystem}\}:gnode:heartbeat:}"
    elif [[ "$p" == "{geodineum}:gnode:heartbeat:"* ]]; then
        hb_tail="${p#\{geodineum\}:gnode:heartbeat:}"
    fi
    if [[ -n "$hb_tail" ]]; then
        local hb_env="${hb_tail%%:*}"
        local hb_rest="${hb_tail#*:}"
        if [[ "$hb_env" != "$hb_tail" && ( "$hb_env" == "*" || "$hb_env" =~ ^[A-Za-z0-9_-]+$ ) && "$hb_rest" == "${site_id}:"* ]]; then
            printf '~%s' "$p"
            return 0
        fi
    fi

    case "$p" in
        "{${ecosystem}}:gnode:"*|"{geodineum}:gnode:"*|"{default}:gcore:config:"*|gnode:site:*|gnode:sites:*|gnode:routing:*)
            printf '%%R~%s' "$p" ;;
        *)
            printf '~%s' "$p" ;;
    esac
}

# ---- Validation ------------------------------------------------------------

# Usage: policy_validate_pattern <interpolated-pattern> <site_id> [service] [ecosystem]
policy_validate_pattern() {
    local pattern="$1"
    local site_id="$2"
    local service_name="${3:-$site_id}"
    local ecosystem="${4:-geodineum}"

    if ! _policy_valid_ident "$site_id" || ! _policy_valid_ident "$service_name" || ! _policy_valid_ident "$ecosystem"; then
        echo "  POLICY DENY: invalid identifier (site_id='${site_id}', service='${service_name}', ecosystem='${ecosystem}')" >&2
        return 1
    fi

    # Reject whitespace, control characters, or ValKey ACL token-injection metacharacters
    # before and after stripping a single leading '~' or '&'.
    if [[ "$pattern" =~ [[:space:][:cntrl:]] ]]; then
        echo "  POLICY DENY: pattern contains whitespace or control characters: '$pattern'" >&2
        return 1
    fi

    # Strip at most one leading '~' OR '&' (quoted so bash never tilde-expands or parses '&').
    local p="$pattern"
    if [[ "$p" == '~'* ]]; then
        p="${p#'~'}"
    elif [[ "$p" == '&'* ]]; then
        p="${p#'&'}"
    fi

    if [[ -z "$p" || "$p" == "*" ]]; then
        echo "  POLICY DENY: empty or wildcard-all pattern: '$pattern'" >&2
        return 1
    fi

    # Strict character allowlist for ValKey key/channel glob patterns:
    # alphanumeric, ':', '_', '-', '.', '/', '*', '?', '{', '}' only.
    # Blocks ACL selector/command/modifier smuggling (~, &, %, +, -, @, (, ), quotes, backslash, $).
    if [[ ! "$p" =~ ^[A-Za-z0-9:_./*?\{\}-]+$ ]]; then
        echo "  POLICY DENY: pattern contains forbidden ACL characters: '$pattern'" >&2
        return 1
    fi

    # Reject path-traversal segments or double-wildcard-only suffixes after bare hash tag
    if [[ "$p" == *..* ]]; then
        echo "  POLICY DENY: pattern contains '..' sequence: '$pattern'" >&2
        return 1
    fi

    # Only allow '{...}' hash tags at the very start of the pattern (prevents uninterpolated placeholders)
    local _after_tag="$p"
    if [[ "$p" =~ ^\{[A-Za-z0-9_.-]+\}:(.*)$ ]]; then
        _after_tag="${BASH_REMATCH[1]}"
    fi
    if [[ "$_after_tag" == *'{'* || "$_after_tag" == *'}'* ]]; then
        echo "  POLICY DENY: pattern contains uninterpolated or misplaced braces: '$pattern'" >&2
        return 1
    fi

    local prefix
    while IFS= read -r prefix; do
        [[ -n "$prefix" ]] || continue
        if [[ "$p" == "$prefix"* ]]; then
            # Must have at least one character after the allowed prefix
            if [[ "${#p}" -le "${#prefix}" ]]; then
                echo "  POLICY DENY: bare namespace prefix without key suffix: '$pattern'" >&2
                return 1
            fi
            return 0
        fi
    done < <(_policy_well_known_prefixes "$site_id" "$service_name" "$ecosystem")

    echo "  POLICY DENY: pattern outside service namespace + well-known set: '$pattern'" >&2
    return 1
}

# ---- Manifest readers ------------------------------------------------------

# Usage: policy_read_patterns <manifest_path> <yq-path>; one pattern per line.
policy_read_patterns() {
    local manifest_path="$1" yq_path="$2"
    [[ -f "$manifest_path" ]] || return 1
    if command -v yq &>/dev/null; then
        # Newer yq rejects the `[] // empty` form.
        yq eval "(${yq_path} // [])[]" "$manifest_path" 2>/dev/null
    else
        _policy_yaml_eval "$manifest_path" "list:${yq_path}"
    fi
}

_policy_ecosystem_well_known() {
    local manifest_path="$1"
    if command -v yq &>/dev/null; then
        yq eval '.data.ecosystem_well_known // false' "$manifest_path" 2>/dev/null
    else
        _policy_yaml_eval "$manifest_path" "ewk"
    fi
}

# ---- What a gCore site declares --------------------------------------------
# Reads: its own runtime meta, the site list, the shared manager config defaults (never the shared secrets:
# each is one tenant's key). Writes: its consumer-group check
# and its legacy error/cache/session keys. One pattern per line, uninterpolated.
policy_site_consumes() {
    printf '%s\n' 'gnode:site:{site_id}:meta' 'gnode:sites:registry' '{default}:gcore:config:*'
}
policy_site_produces() {
    printf '%s\n' 'gnode:consumer_groups_verified:{site_id}:*' 'error:{site_id}:*' 'cache:{site_id}:*' 'session:{site_id}:*'
}

# ---- Grant composition -----------------------------------------------------

# One ACL key grant per line; any policy violation refuses the whole composition.
# Usage: policy_compose_key_grants <manifest_path> <site_id> [service] [ecosystem]
policy_compose_key_grants() {
    local manifest_path="$1"
    local site_id="$2"
    local service_name="${3:-$site_id}"
    local ecosystem="${4:-}"
    [[ -n "$ecosystem" ]] || ecosystem="$(policy_manifest_constellation "$manifest_path")"

    policy_validate_yaml "$manifest_path" || return 1

    local raw interp yq_path
    local failed=0
    local out=()

    # geodeploy.yaml nests under data:; gnode_services.yaml uses top-level consumes:/produces:.
    for yq_path in '.data.consumes.streams' '.data.consumes.keys' \
                   '.data.produces.streams' '.data.produces.keys' \
                   '.consumes' '.produces'; do
        while IFS= read -r raw; do
            [[ -n "$raw" ]] || continue
            # Key grants must never carry channel ('&') or explicit ACL modifier ('%') prefixes.
            if [[ "$raw" == '&'* || "$raw" == '%'* ]]; then
                echo "  POLICY DENY: forbidden prefix on key pattern: '$raw'" >&2
                failed=$((failed + 1))
                continue
            fi
            interp=$(policy_interpolate "$raw" "$site_id" "$service_name" "$ecosystem")
            if policy_validate_pattern "$interp" "$site_id" "$service_name" "$ecosystem"; then
                out+=("$(policy_key_grant_form "$interp" "$site_id" "$ecosystem")")
            else
                failed=$((failed + 1))
            fi
        done < <(policy_read_patterns "$manifest_path" "$yq_path")
    done

    # data.ecosystem_well_known: own gnode namespace, read-only topology, own heartbeat key.
    if [[ "$(_policy_ecosystem_well_known "$manifest_path")" == "true" ]]; then
        out+=("~{${site_id}}:gnode:*")
        out+=("%R~{${ecosystem}}:gnode:*")
        out+=("~{${ecosystem}}:gnode:heartbeat:*:${site_id}:*")
        if [[ "$ecosystem" == "geodineum" ]]; then out+=("%R~{default}:gcore:config:*"); fi
    fi

    if [[ $failed -gt 0 ]]; then
        echo "  POLICY REFUSE: ${failed} pattern(s) violated namespace policy; ACL not composed" >&2
        return 1
    fi

    (( ${#out[@]} )) && printf '%s\n' "${out[@]}"
    return 0
}

# One ACL channel grant (&-prefixed) per line.
# Usage: policy_compose_channel_grants <manifest_path> <site_id> [service] [ecosystem]
policy_compose_channel_grants() {
    local manifest_path="$1"
    local site_id="$2"
    local service_name="${3:-$site_id}"
    local ecosystem="${4:-}"
    [[ -n "$ecosystem" ]] || ecosystem="$(policy_manifest_constellation "$manifest_path")"

    policy_validate_yaml "$manifest_path" || return 1

    local raw interp yq_path
    local failed=0
    local out=()

    for yq_path in '.data.consumes.channels' '.data.produces.channels'; do
        while IFS= read -r raw; do
            [[ -n "$raw" ]] || continue
            if [[ "$raw" == '~'* || "$raw" == '%'* ]]; then
                echo "  POLICY DENY: forbidden prefix on channel pattern: '$raw'" >&2
                failed=$((failed + 1))
                continue
            fi
            local raw_stripped="${raw#[&]}"
            interp=$(policy_interpolate "$raw_stripped" "$site_id" "$service_name" "$ecosystem")
            if policy_validate_pattern "&${interp}" "$site_id" "$service_name" "$ecosystem"; then
                out+=("&${interp}")
            else
                failed=$((failed + 1))
            fi
        done < <(policy_read_patterns "$manifest_path" "$yq_path")
    done

    if [[ "$(_policy_ecosystem_well_known "$manifest_path")" == "true" ]]; then
        out+=("&{${ecosystem}}:gnode:broadcast:*")
    fi

    # Every client publishes bundle invalidations here, whatever its manifest declares.
    out+=("&${site_id}:events:invalidate")

    if [[ $failed -gt 0 ]]; then
        echo "  POLICY REFUSE: ${failed} channel pattern(s) violated namespace policy" >&2
        return 1
    fi

    (( ${#out[@]} )) && printf '%s\n' "${out[@]}"
    return 0
}

# ---- Does the manifest declare any stream, key or channel? -----------------

# Usage: policy_manifest_has_data <manifest_path>
policy_manifest_has_data() {
    local manifest_path="$1"
    [[ -f "$manifest_path" ]] || return 1
    local n
    if command -v yq &>/dev/null; then
        n=$(yq eval '
            ((.data.consumes.streams // [])  | length) +
            ((.data.consumes.keys // [])     | length) +
            ((.data.consumes.channels // []) | length) +
            ((.data.produces.streams // [])  | length) +
            ((.data.produces.keys // [])     | length) +
            ((.data.produces.channels // []) | length) +
            ((.consumes // []) | length) +
            ((.produces // []) | length)
        ' "$manifest_path" 2>/dev/null)
    else
        n=$(_policy_yaml_eval "$manifest_path" "has_data" || echo 0)
    fi
    [[ "$n" -gt 0 ]] 2>/dev/null
}
