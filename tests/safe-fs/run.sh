#!/bin/bash
# =============================================================================
# tests/safe-fs/run.sh — Adversarial symlink-swap, TOCTOU race, FIFO, traversal,
# and bootstrap.env command-injection regression suite for lib/safe-fs.py and
# lib/geodeploy.sh.
#
# Reproduces Round-2 High #1 (root-walks-untrusted-tree symlink-swap privilege
# escalation) and verifies the kernel-enforced O_NOFOLLOW FD-relative engine
# defeats every attack vector cleanly. Runs without root or /opt.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SAFE_FS="$HERE/lib/safe-fs.py"
SB="$(mktemp -d "${TMPDIR:-/tmp}/safe-fs-test.XXXXXX")"
RACE_PID=""
cleanup() {
    [[ -n "$RACE_PID" ]] && kill "$RACE_PID" 2>/dev/null && wait "$RACE_PID" 2>/dev/null || true
    rm -rf "${SB:?}"
}
trap cleanup EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   $*"; }
bad() { fail=$((fail + 1)); echo "  FAIL $*"; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

sf() { (cd / && /usr/bin/python3 -I "$SAFE_FS" "$@"); }

OUTSIDE="$SB/outside"
mkdir -p "$OUTSIDE/secret_dir"
printf 'CANARY-UNTOUCHED\n' > "$OUTSIDE/canary"
chmod 0600 "$OUTSIDE/canary"
printf 'DIR-SECRET\n' > "$OUTSIDE/secret_dir/victim.txt"
chmod 0600 "$OUTSIDE/secret_dir/victim.txt"
chmod 0700 "$OUTSIDE/secret_dir"

SITE="$SB/www/example.com"
mkdir -p "$SITE/wp-content/uploads/sub" "$SITE/wp-content/cache" "$SITE/wp-content/gcore-logs"
printf '<?php // wp-config\n' > "$SITE/wp-config.php"
printf 'real upload\n' > "$SITE/wp-content/uploads/photo.jpg"
chmod 0666 "$SITE/wp-content/uploads/photo.jpg"
chmod 0777 "$SITE/wp-content/uploads/sub"

echo "== 1. Leaf & directory symlinks inside untrusted tree"
ln -s "$OUTSIDE/canary" "$SITE/wp-content/uploads/evil.php"
ln -s "$OUTSIDE/secret_dir" "$SITE/wp-content/uploads/escape_dir"

sf mode-tree "$SITE/wp-content/uploads" 0640 --anchor "$SITE" --type f --exclude-name '.htaccess'
sf mode-tree "$SITE/wp-content/uploads" 0750 --anchor "$SITE" --type d
is "regular file inside uploads converged to 640" "$(stat -c %a "$SITE/wp-content/uploads/photo.jpg")" 640
is "regular subdir inside uploads converged to 750" "$(stat -c %a "$SITE/wp-content/uploads/sub")" 750
is "leaf symlink target outside tree untouched (stays 600)" "$(stat -c %a "$OUTSIDE/canary")" 600
is "dir symlink target outside tree untouched (dir stays 700)" "$(stat -c %a "$OUTSIDE/secret_dir")" 700
is "file inside dir symlink target untouched (stays 600)" "$(stat -c %a "$OUTSIDE/secret_dir/victim.txt")" 600

echo "== 2. Symlinked & hardlinked .htaccess inside writable dir (write-immutable)"
ln -s "$OUTSIDE/canary" "$SITE/wp-content/uploads/.htaccess"
printf 'Require all denied\n' | sf write-immutable "$SITE/wp-content/uploads/.htaccess" "$(id -un):$(id -gn)" 0640 \
    --anchor "$SITE" --content-stdin 2>/dev/null
rc=$?
is "symlinked .htaccess refused with exit 2" "$rc" 2
is "outside canary content untouched after symlinked .htaccess write" "$(cat "$OUTSIDE/canary")" "CANARY-UNTOUCHED"
is "outside canary mode untouched (stays 600)" "$(stat -c %a "$OUTSIDE/canary")" 600
rm -f "$SITE/wp-content/uploads/.htaccess"

ln "$OUTSIDE/canary" "$SITE/wp-content/uploads/.htaccess"
printf 'Require all denied\n' | sf write-immutable "$SITE/wp-content/uploads/.htaccess" "$(id -un):$(id -gn)" 0640 \
    --anchor "$SITE" --content-stdin 2>/dev/null
rc=$?
is "hardlinked .htaccess refused with exit 2" "$rc" 2
is "outside canary content untouched after hardlinked .htaccess write" "$(cat "$OUTSIDE/canary")" "CANARY-UNTOUCHED"
is "outside canary mode untouched after hardlink refusal (stays 600)" "$(stat -c %a "$OUTSIDE/canary")" 600
rm -f "$SITE/wp-content/uploads/.htaccess"

echo "== 3. Symlinked ancestor dir (wp-content/cache -> outside)"
rmdir "$SITE/wp-content/cache"
ln -s "$OUTSIDE/secret_dir" "$SITE/wp-content/cache"
printf 'Require all denied\n' | sf write-immutable "$SITE/wp-content/cache/.htaccess" "$(id -un):$(id -gn)" 0640 \
    --anchor "$SITE" --content-stdin 2>/dev/null
rc=$?
is "write-immutable refuses symlinked parent directory" "$(( rc != 0 ))" 1
is "no .htaccess created in outside target" "$([[ -e "$OUTSIDE/secret_dir/.htaccess" ]] && echo exists || echo absent)" absent
sf mode-tree "$SITE/wp-content/cache" 0640 --anchor "$SITE" --type f 2>/dev/null
rc=$?
is "mode-tree refuses symlinked root under anchor" "$(( rc != 0 ))" 1
is "outside dir file still 600 after symlinked root attempt" "$(stat -c %a "$OUTSIDE/secret_dir/victim.txt")" 600
rm -f "$SITE/wp-content/cache" && mkdir -p "$SITE/wp-content/cache"

echo "== 4. Path traversal (..) and outside-anchor rejection"
sf mode "$SITE/wp-content/../../outside/canary" 0640 --anchor "$SITE" 2>/dev/null
is "path containing '..' rejected" "$(( $? != 0 ))" 1
sf mode "$OUTSIDE/canary" 0640 --anchor "$SITE" 2>/dev/null
is "path outside anchor rejected" "$(( $? != 0 ))" 1
is "outside canary still 600" "$(stat -c %a "$OUTSIDE/canary")" 600

echo "== 5. FIFO (named pipe) inside untrusted tree does not hang"
mkfifo "$SITE/wp-content/uploads/blocker.fifo"
chmod 0666 "$SITE/wp-content/uploads/blocker.fifo"
timeout 5 /usr/bin/python3 -I "$SAFE_FS" mode-tree "$SITE/wp-content/uploads" 0640 --anchor "$SITE" --type f
rc=$?
is "mode-tree completes immediately with FIFO present" "$rc" 0
is "FIFO mode untouched (ignored as non-regular)" "$(stat -c %a "$SITE/wp-content/uploads/blocker.fifo")" 666
rm -f "$SITE/wp-content/uploads/blocker.fifo"

echo "== 6. write-immutable content write + quiet idempotency"
printf 'Deny from all\n' | sf write-immutable "$SITE/wp-content/uploads/.htaccess" "$(id -un):$(id -gn)" 0640 \
    --anchor "$SITE" --content-stdin --print-fixed > "$SB/wi1.out"
is "first write-immutable creates .htaccess with expected content" "$(cat "$SITE/wp-content/uploads/.htaccess")" "Deny from all"
is "first write-immutable sets mode 640" "$(stat -c %a "$SITE/wp-content/uploads/.htaccess")" 640
printf 'Deny from all\n' | sf write-immutable "$SITE/wp-content/uploads/.htaccess" "$(id -un):$(id -gn)" 0640 \
    --anchor "$SITE" --content-stdin --print-fixed > "$SB/wi2.out"
is "second write-immutable is a quiet no-op (zero churn)" "$(wc -l < "$SB/wi2.out" | tr -d ' ')" 0

echo "== 7. LIVE CONCURRENT SYMLINK-SWAP TOCTOU RACE TEST"
RACE_ROOT="$SB/race_tree"
mkdir -p "$RACE_ROOT/real_sub"
printf 'legit\n' > "$RACE_ROOT/real_sub/victim.txt"
printf 'legit\n' > "$RACE_ROOT/real_file"
chmod 0666 "$RACE_ROOT/real_sub/victim.txt" "$RACE_ROOT/real_file"

# Attacker tight-loop: rapidly atomically swaps race_dir <-> symlink(outside/secret_dir)
# and race_file <-> symlink(outside/canary) while safe-fs.py sweeps repeatedly.
/usr/bin/python3 -I -c '
import os, sys, time
root, outside_dir, outside_file = sys.argv[1:4]
real_sub = os.path.join(root, "real_sub")
link_sub = os.path.join(root, "link_sub")
race_dir = os.path.join(root, "race_dir")
real_f = os.path.join(root, "real_file")
race_f = os.path.join(root, "race_file")
stop_at = time.monotonic() + 8.0
i = 0
while time.monotonic() < stop_at:
    i += 1
    try:
        # Swap directory slot between real dir and symlink to outside_dir
        tmp = os.path.join(root, f".swap_d_{i & 1}")
        try: os.unlink(tmp)
        except OSError: pass
        if i & 1:
            os.symlink(outside_dir, tmp)
        else:
            os.mkdir(tmp, 0o777)
            with open(os.path.join(tmp, "victim.txt"), "w") as fh:
                fh.write("ok\n")
            os.chmod(os.path.join(tmp, "victim.txt"), 0o666)
        try:
            if os.path.islink(race_dir):
                os.unlink(race_dir)
            elif os.path.isdir(race_dir):
                try: os.unlink(os.path.join(race_dir, "victim.txt"))
                except OSError: pass
                os.rmdir(race_dir)
        except OSError:
            pass
        try: os.rename(tmp, race_dir)
        except OSError: pass

        # Swap file slot between regular file and symlink to outside_file
        tmpf = os.path.join(root, f".swap_f_{i & 1}")
        try: os.unlink(tmpf)
        except OSError: pass
        if i & 1:
            os.symlink(outside_file, tmpf)
        else:
            with open(tmpf, "w") as fh:
                fh.write("ok\n")
            os.chmod(tmpf, 0o666)
        os.replace(tmpf, race_f)
    except OSError:
        pass
' "$RACE_ROOT" "$OUTSIDE/secret_dir" "$OUTSIDE/canary" &
RACE_PID=$!

for _ in $(seq 1 40); do
    sf mode-tree "$RACE_ROOT" 0640 --type f 2>/dev/null || true
    sf mode-tree "$RACE_ROOT" 0750 --type d 2>/dev/null || true
done

kill "$RACE_PID" 2>/dev/null || true
wait "$RACE_PID" 2>/dev/null || true
RACE_PID=""

is "race: outside canary mode NEVER modified (stays 600)" "$(stat -c %a "$OUTSIDE/canary")" 600
is "race: outside canary content NEVER modified" "$(cat "$OUTSIDE/canary")" "CANARY-UNTOUCHED"
is "race: outside secret_dir mode NEVER modified (stays 700)" "$(stat -c %a "$OUTSIDE/secret_dir")" 700
is "race: outside secret_dir/victim.txt NEVER modified (stays 600)" "$(stat -c %a "$OUTSIDE/secret_dir/victim.txt")" 600
is "race: outside secret_dir/victim.txt content intact" "$(cat "$OUTSIDE/secret_dir/victim.txt")" "DIR-SECRET"

echo "== 8. bootstrap.env drift rewrite refuses shell command injection"
export GEODINEUM_ROOT="$SB/root" GEODEPLOY_LOG="$SB/deploy.log" GEODEPLOY_DEPLOY_USER="$(id -un)"
mkdir -p "$SB/root" "$SB/etc"
: > "$GEODEPLOY_LOG"
# shellcheck source=../../lib/geodeploy.sh
source "$HERE/lib/geodeploy.sh"
set +e
# Override _gd_priv to execute safe-fs directly as current user (skipping root chown in userns)
_gd_priv() {
    if [[ "$1" == /usr/bin/python3 && "${3:-}" == *safe-fs.py ]]; then
        local -a fixed=() a
        for a in "$@"; do
            [[ "$a" == root:* || "$a" == gnode:* ]] && a="$(id -un):$(id -gn)"
            fixed+=("$a")
        done
        "${fixed[@]}"
    elif [[ "$1" == /usr/bin/cp ]]; then
        "$@"
    fi
}
cat > "$SB/etc/bootstrap.env" <<EOF
VALKEY_HOST=\$(touch $SB/pwned)
VALKEY_PORT=47445
VALKEY_CREDS_PATH=/etc/geodineum/credentials
EXTRA_DRIFT_KEY=boom
EOF
geodeploy_fix_config_perms "$SB/etc"
is "bootstrap.env rewrite did NOT execute injected \$(...)" "$([[ -e "$SB/pwned" ]] && echo PWNED || echo safe)" safe
is "bootstrap.env sanitized malicious VALKEY_HOST to safe default" "$(grep '^VALKEY_HOST=' "$SB/etc/bootstrap.env")" "VALKEY_HOST=127.0.0.1"
is "bootstrap.env dropped EXTRA_DRIFT_KEY" "$(grep -c '^EXTRA_DRIFT_KEY=' "$SB/etc/bootstrap.env" | tr -d ' ')" 0

echo "== 9. geodeploy_harden_wp_site end-to-end symlink immunity"
rm -f "$SITE/wp-content/uploads/.htaccess"
ln -s "$OUTSIDE/canary" "$SITE/wp-content/uploads/.htaccess"
ln -s "$OUTSIDE/canary" "$SITE/.htaccess"
geodeploy_harden_wp_site "$SITE"
is "harden_wp_site leaves symlinked uploads/.htaccess canary untouched" "$(cat "$OUTSIDE/canary")" "CANARY-UNTOUCHED"
is "harden_wp_site leaves symlinked canary mode untouched (600)" "$(stat -c %a "$OUTSIDE/canary")" 600

echo "== $pass ok, $fail failed"
exit $(( fail > 0 ))
