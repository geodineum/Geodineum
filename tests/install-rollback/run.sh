#!/bin/bash
# install.sh's rollback wrapper around fetch_component: a new clone is recorded in INSTALLED_REPOS, a pre-existing
# tree is not, and the original's return code comes through.
#   bash tests/install-rollback/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
D="$(mktemp -d)"; trap 'rm -rf "${D:?}"' EXIT
pass=0; fail=0
is() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1: got '$2', want '$3'"; fi; }
wrapper="$(awk '/# Track component fetches for rollback/{f=1} f{print} f&&/^    }$/{exit}' "$HERE/install.sh")"
[[ -n "$wrapper" ]] || { echo "  FAIL wrapper not found in install.sh"; exit 1; }
INSTALL_ROOT="$D"; INSTALLED_REPOS=()
get_install_dir() { echo "$1"; }
fetch_component() { [[ "$1" == broken ]] && return 3; mkdir -p "${INSTALL_ROOT}/$1"; return 0; }
eval "$wrapper"
fetch_component alpha; is "a new clone returns 0" "$?" 0
is "a new clone is recorded" "${INSTALLED_REPOS[*]}" "$D/alpha"
fetch_component alpha; is "an existing tree is not recorded again" "${#INSTALLED_REPOS[@]}" 1
rc=0; fetch_component broken || rc=$?; is "a failure returns the original's code" "$rc" 3
is "a failure records nothing" "${#INSTALLED_REPOS[@]}" 1

# Verify transactional EXIT-trap rollback removes newly created paths/repos
# while preserving pre-existing paths untouched.
TXN_BLOCK="$(awk '/# Transactional Install Journal & Rollback Primitives/{f=1} f{print} f&&/^}$/&&prev~/exit 130/{exit} {prev=$0}' "$HERE/install.sh")"
[[ -n "$TXN_BLOCK" ]] || { echo "  FAIL transactional rollback block not found in install.sh"; exit 1; }
PRE_FILE="$D/preexisting.txt"
echo "keep-me" > "$PRE_FILE"
set +e
bash -c '
set -euo pipefail
log_info() { :; }
log_error() { :; }
DRY_RUN="false"
INSTALL_ROOT="$1"
'"$TXN_BLOCK"'
TXN_ACTIVE="true"
trap _txn_on_exit EXIT
track_path_if_new "$1/preexisting.txt"
track_path_if_new "$1/new-dir"
mkdir -p "$1/new-dir"
track_path_if_new "$1/new-dir/child.conf"
echo "secret" > "$1/new-dir/child.conf"
mkdir -p "$1/new-repo"
INSTALLED_REPOS+=("$1/new-repo")
# Simulate unexpected hard exit 1 mid-phase
exit 1
' _ "$D" >/dev/null 2>&1
txn_rc=$?
set -e
is "failed transaction propagates non-zero exit code" "$txn_rc" 1
is "newly created child file rolled back" "$([[ ! -e "$D/new-dir/child.conf" ]] && echo gone || echo kept)" "gone"
is "newly created parent dir rolled back" "$([[ ! -e "$D/new-dir" ]] && echo gone || echo kept)" "gone"
is "newly cloned repo rolled back" "$([[ ! -e "$D/new-repo" ]] && echo gone || echo kept)" "gone"
is "pre-existing file preserved by rollback" "$(cat "$PRE_FILE" 2>/dev/null || echo missing)" "keep-me"

echo "== $pass ok, $fail failed"; exit $(( fail > 0 ))
