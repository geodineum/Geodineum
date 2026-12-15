#!/bin/bash
#
# Receipt-layer sign-off: does the signed receipt stream actually hold up?
#
# This is the gate on removing the legacy `t=r`/`br` stream writes. Nothing
# should be deleted on the strength of "we deployed the emitter" — the question
# is whether receipts are being written, whether their signatures verify
# against the published registry, and whether EVERY entry is signed. That last
# one matters most: one unsigned row in a shared stream means the fail-closed
# emission path has a hole, and an observer trusting the stream would be
# trusting an unauthenticated record.
#
# Lives in the repo, not /tmp, on purpose: the previous copy of this check was
# staged in /tmp, was gone by the next session, and the sign-off it gated never
# happened.
#
# Run on EVERY constellation node. Each node has its own signer, and a
# receipt is only as verifiable as the registry entry for the node that wrote it.
#
#   sudo bash scripts/verify-receipts.sh [--sample N] [--all]
#
#     --sample N   verify the N most recent entries per stream (default 200)
#     --all        verify every entry in every stream
#
# Exit 0 = everything examined verified. Non-zero = a real finding; do not
# proceed to removing the legacy writes.

set -uo pipefail

SAMPLE=200
CHECK_ALL=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --sample)  SAMPLE="${2:-200}"; shift 2 ;;
        --all)     CHECK_ALL=1; shift ;;
        -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "FATAL: must run as root — the daemon credential and this node's private signing key are not readable otherwise." >&2
    exit 2
fi

# ── credentials ────────────────────────────────────────────────────────────
# Mirrors valkey-cli-secure.sh. `gnode_daemon` names a privilege TIER, not a
# login: where the master minted this node its own user, that user IS the
# daemon tier here. Note the wrapper reads VALKEY_USER from the ENVIRONMENT —
# passing `--user gnode_daemon` as an argument leaves it authenticating as the
# default gnode_client and NOAUTHing on every call, which is precisely what
# silently broke the previous version of this check.
# Connection comes from /etc/geodineum/bootstrap.env, which is the canonical
# declaration of where this node's ValKey actually is. Defaulting to localhost
# is wrong on every node that does not own the ValKey: a constellation WORKER
# reaches the master over the VPN (VALKEY_HOST=10.66.0.1), and a hardcoded
# 127.0.0.1 there produces "Connection refused" against a server that is
# healthy — the exact trap valkey-cli-secure.sh documents as "defaulting it
# away silently pointed every caller at a localhost that isn't there".
# Precedence: an explicit environment override (debugging) > bootstrap.env >
# the localhost default, which now only applies when there is no bootstrap.env
# at all.
_ENV_HOST="${VALKEY_HOST:-}"
_ENV_PORT="${VALKEY_PORT:-}"
BOOTSTRAP_ENV="/etc/geodineum/bootstrap.env"
if [[ -r "$BOOTSTRAP_ENV" ]]; then
    # shellcheck disable=SC1090
    . "$BOOTSTRAP_ENV"
else
    echo "WARNING: ${BOOTSTRAP_ENV} not readable — falling back to localhost, which is wrong on a worker node." >&2
fi

CREDS_DIR="${VALKEY_CREDS_PATH:-/etc/geodineum/credentials}"
export GV_HOST="${_ENV_HOST:-${VALKEY_HOST:-127.0.0.1}}"
export GV_PORT="${_ENV_PORT:-${VALKEY_PORT:-47445}}"
export GV_USER="gnode_daemon"
PASSWORD_FILENAME="valkey_daemon.password"

NODE_IDENTITY_ENV="/etc/geodineum/components/gnode-daemon/node-identity.env"
if [[ -r "$NODE_IDENTITY_ENV" ]]; then
    # shellcheck disable=SC1090
    . "$NODE_IDENTITY_ENV"
    if [[ -n "${VALKEY_NODE_USER:-}" && -r "${CREDS_DIR}/valkey_node.password" ]]; then
        GV_USER="$VALKEY_NODE_USER"
        PASSWORD_FILENAME="valkey_node.password"
    fi
fi

# The PATH is exported, never the secret: the password stays in the file it
# already lives in and is read by the verifier (running as root) at the moment
# it connects. Nothing puts it in argv, the environment, or a new file, where
# any local user could read it out of /proc.
export GV_PASSWORD_FILE="${CREDS_DIR}/${PASSWORD_FILENAME}"
if [[ ! -r "$GV_PASSWORD_FILE" ]]; then
    echo "FATAL: cannot read ${GV_PASSWORD_FILE}" >&2
    exit 2
fi

export GV_TOPOLOGY_NS="${GNODE_TOPOLOGY_NAMESPACE:-geodineum}"
export GV_SIGNER_KEY="${GNODE_RECEIPT_KEY_FILE:-/etc/geodineum/components/gnode-daemon/receipt_signing.key}"
export GV_COMMS_KEY="${COMMS_RECEIPT_KEY_FILE:-/var/lib/geodineum-comms/receipt_signing.key}"
export GV_RECEIPT_BIN="${GNODE_RECEIPT_BIN:-}"
export GV_SAMPLE="$SAMPLE"
export GV_ALL="$CHECK_ALL"

python3 - <<'PYEOF'
import glob
import hashlib
import json
import os
import shutil
import subprocess
import sys

def _missing(mod, apt_hint):
    found = glob.glob("/home/*/.local/lib/python3*/site-packages/" + mod)
    lines = ["FATAL: python3 module %r is not importable AS ROOT." % mod]
    if found:
        lines += [
            "  It IS installed, but only for another account: %s" % found[0],
            "  A --user install is not on root's path. Either install it",
            "  system-wide, or re-run without sudo (which this check cannot do —",
            "  it needs the daemon credential and the private signing key).",
        ]
    lines += ["  system-wide: %s" % apt_hint]
    sys.exit("\n".join(lines))


try:
    import redis
except ImportError:
    _missing("redis", 'pip3 install "redis>=4.3"   (NOT apt on Ubuntu 22.04 — '
                      'python3-redis is 3.5.3 there, too old for fcall)')


def resolve_receipt_bin():
    candidates = [
        os.environ.get("GV_RECEIPT_BIN", ""),
        "/opt/geodineum/gNode/daemon/target/release/gnode-daemon",
        shutil.which("gnode-daemon") or "",
    ]
    for c in candidates:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    sys.exit(
        "FATAL: gnode-daemon binary not found for Hybrid PQ (Ed25519+ML-DSA-65) receipt verification.\n"
        "  Set GNODE_RECEIPT_BIN or build /opt/geodineum/gNode/daemon/target/release/gnode-daemon."
    )


RECEIPT_BIN = resolve_receipt_bin()
PQ_ALGS = {"hybrid-ed25519-mldsa65", "ml-dsa-65", "hmac-sha3-256"}

HOST = os.environ["GV_HOST"]
PORT = int(os.environ["GV_PORT"])
USER = os.environ["GV_USER"]
NS = os.environ["GV_TOPOLOGY_NS"]
SIGNER_KEY = os.environ["GV_SIGNER_KEY"]
COMMS_KEY = os.environ.get("GV_COMMS_KEY", "")
SAMPLE = int(os.environ["GV_SAMPLE"])
CHECK_ALL = os.environ["GV_ALL"] == "1"
with open(os.environ["GV_PASSWORD_FILE"]) as fh:
    PASSWORD = fh.read().strip()

tty = sys.stdout.isatty()
G = "\033[32m" if tty else ""
R = "\033[31m" if tty else ""
Y = "\033[33m" if tty else ""
D = "\033[2m" if tty else ""
X = "\033[0m" if tty else ""

failures = 0


def ok(m):
    print("  {}PASS{}  {}".format(G, X, m))


def bad(m):
    print("  {}FAIL{}  {}".format(R, X, m))


def warn(m):
    print("  {}WARN{}  {}".format(Y, X, m))


def info(m):
    print("  {}····{}  {}".format(D, X, m))


def derive_pubkey(key_path):
    proc = subprocess.run(
        [RECEIPT_BIN, "receipt-pubkey", "--key-file", key_path],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError((proc.stderr or proc.stdout).strip() or f"exit {proc.returncode}")
    return json.loads(proc.stdout)


def verify_pq_sig(alg, reg_value, sig_hex, canonical_bytes):
    proc = subprocess.run(
        [RECEIPT_BIN, "receipt-verify", "--pubkey", reg_value, "--sig", sig_hex, "--alg", alg],
        input=canonical_bytes,
        capture_output=True,
        check=False,
    )
    if proc.returncode == 0:
        return True, ""
    err = (proc.stderr or proc.stdout).decode("utf-8", errors="replace").strip()
    return False, err or f"exit {proc.returncode}"


r = redis.Redis(host=HOST, port=PORT, username=USER, password=PASSWORD,
                decode_responses=True, socket_connect_timeout=5)

print("\n== connection ==")
try:
    r.ping()
    ok("authenticated as {} at {}:{}".format(USER, HOST, PORT))
    info("PQ verifier binary: {}".format(RECEIPT_BIN))
except Exception as exc:
    bad("cannot reach ValKey as {} at {}:{} — {}".format(USER, HOST, PORT, exc))
    if HOST in ("127.0.0.1", "localhost"):
        info("this node is configured for a LOCAL ValKey. On a constellation "
             "worker that is wrong — it reaches the master over the VPN. Check "
             "VALKEY_HOST in /etc/geodineum/bootstrap.env.")
    else:
        info("check the VPN is up (wg show) and that the master's ValKey is "
             "listening on that address.")
    sys.exit(1)

# ── 1. the signer registry ────────────────────────────────────────────────
print("\n== signer registry ==")
reg_key = "{%s}:gnode:receipt_pubkeys" % NS
try:
    registry = r.hgetall(reg_key)
except Exception as exc:
    bad("HGETALL {} failed: {}".format(reg_key, exc))
    sys.exit(1)

if not registry:
    bad("{} is EMPTY — no signer has published a key, so no receipt is "
        "verifiable by anyone".format(reg_key))
    sys.exit(1)

pubkeys = {}
for signer_id, value in registry.items():
    if ":" not in value:
        bad("{}: malformed value (want alg:pubkey_hex)".format(signer_id))
        failures += 1
        continue
    alg, pk_hex = value.split(":", 1)
    try:
        pk = bytes.fromhex(pk_hex)
    except ValueError:
        bad("{}: public key is not valid hex".format(signer_id))
        failures += 1
        continue
    expect = hashlib.sha256(pk).digest()[:8].hex()
    if expect != signer_id:
        bad("{}: fingerprint MISMATCH — sha256(pubkey)[:8] is {}. The entry "
            "does not describe its own key.".format(signer_id, expect))
        failures += 1
        continue
    if alg not in PQ_ALGS:
        bad("{}: alg={} is RETIRED/DISALLOWED (standalone ed25519 forbidden; hybrid-ed25519-mldsa65 or PQ required)"
            .format(signer_id, alg))
        failures += 1
        continue
    pubkeys[signer_id] = (alg, value)
    ok("{}  alg={}  ({} B) fingerprint self-consistent".format(signer_id, alg, len(pk)))

info("{} PQ signer(s) published at {}".format(len(pubkeys), reg_key))

# ── 2. local producer signing keys (daemon, COMMS, workflow/services) ─────
print("\n== local producer signing keys ==")
discovered_keys = []
for fixed in (SIGNER_KEY, COMMS_KEY):
    if fixed and fixed not in discovered_keys:
        discovered_keys.append(fixed)
for pattern in ("/etc/geodineum/components/*/receipt_signing.key", "/var/lib/*/receipt_signing.key"):
    for path in sorted(glob.glob(pattern)):
        if path not in discovered_keys:
            discovered_keys.append(path)

for key_path in discovered_keys:
    if not os.path.exists(key_path):
        info("{} absent — producer has not signed a receipt on this node yet".format(key_path))
        continue
    mode = oct(os.stat(key_path).st_mode & 0o777)[2:]
    if mode != "600":
        bad("{} is mode {}, must be 600 — a private signing key readable "
            "beyond its owner is a forgeable identity".format(key_path, mode))
        failures += 1
    else:
        ok("{} mode 600".format(key_path))
    try:
        meta = derive_pubkey(key_path)
        my_id = meta["signer_id"]
        my_alg = meta["alg"]
        if my_alg not in PQ_ALGS:
            bad("{} uses disallowed alg={}".format(key_path, my_alg))
            failures += 1
        elif my_id in pubkeys:
            ok("{} signer {} ({}) IS published in the registry".format(key_path, my_id, my_alg))
        else:
            bad("{} signer {} ({}) is NOT in the registry — receipts it writes cannot be verified"
                .format(key_path, my_id, my_alg))
            failures += 1
    except Exception as exc:
        bad("could not derive Hybrid PQ public key for {}: {}".format(key_path, exc))
        failures += 1

# ── 3. locate the receipt streams ─────────────────────────────────────────
print("\n== receipt streams ==")
streams = []
cursor = 0
while True:
    cursor, batch = r.scan(cursor=cursor, match="*:gnode:receipts:*", count=500)
    for key in batch:
        if r.type(key) == "stream":
            streams.append(key)
    if cursor == 0:
        break

if not streams:
    bad("no receipt stream exists — the emitter has never written one. "
        "Nothing may be removed on this evidence.")
    sys.exit(1)

for s in sorted(streams):
    info("{}  len={}".format(s, r.xlen(s)))

# ── 4. verify signatures (strict Hybrid PQ / PQ-only) ─────────────────────
print("\n== signature verification ==")

CANON = ("v={v}\nalg={alg}\ncid={cid}\ncmd={cmd}\nst={st}\ne={e}\n"
         "ss={ss}\nsn={sn}\nts={ts}\nbref={bref}\nbh={bh}\npid={pid}\nfid={fid}\n")
CANON_FIELDS = ("v", "alg", "cid", "cmd", "st", "e", "ss", "sn", "ts",
                "bref", "bh", "pid", "fid")


def canonical(f):
    return CANON.format(**{k: f.get(k, "") for k in CANON_FIELDS}).encode("utf-8")


total = verified = unsigned = bad_sig = unknown_signer = retired_alg = 0
by_signer = {}
for s in sorted(streams):
    entries = r.xrange(s) if CHECK_ALL else r.xrevrange(s, count=SAMPLE)
    for entry_id, f in entries:
        total += 1
        sig = f.get("sig", "")
        signer = f.get("signer", "")
        row_alg = f.get("alg", "")
        if signer:
            by_signer[signer] = by_signer.get(signer, 0) + 1
        if not sig or not signer:
            unsigned += 1
            bad("{} {}: UNSIGNED (cmd={}) — emission is not fail-closed here"
                .format(s, entry_id, f.get("cmd", "?")))
            continue
        if row_alg not in PQ_ALGS:
            retired_alg += 1
            bad("{} {}: DISALLOWED alg={} (standalone ed25519 retired; PQ required; cmd={})"
                .format(s, entry_id, row_alg or "<empty>", f.get("cmd", "?")))
            continue
        if signer not in pubkeys:
            unknown_signer += 1
            bad("{} {}: signer {} is not in the registry — unverifiable"
                .format(s, entry_id, signer))
            continue
        reg_alg, reg_value = pubkeys[signer]
        if reg_alg != row_alg:
            bad_sig += 1
            bad("{} {}: alg mismatch (row={} vs registry={}; signer={})"
                .format(s, entry_id, row_alg, reg_alg, signer))
            continue
        sig_ok, err = verify_pq_sig(row_alg, reg_value, sig, canonical(f))
        if sig_ok:
            verified += 1
        else:
            bad_sig += 1
            bad("{} {}: SIGNATURE INVALID (alg={}, signer={}, cmd={}) — {}"
                .format(s, entry_id, row_alg, signer, f.get("cmd", "?"), err))

scope = "all entries" if CHECK_ALL else "most recent {} per stream".format(SAMPLE)
print()
info("examined {} receipt(s) ({})".format(total, scope))

if by_signer:
    for sid, n in sorted(by_signer.items(), key=lambda kv: -kv[1]):
        known = " (registered PQ)" if sid in pubkeys else " (UNKNOWN/RETIRED SIGNER)"
        info("  {:>5}  from signer {}{}".format(n, sid, known))
for sid in sorted(pubkeys):
    if sid not in by_signer:
        info("      0  from signer {} — published but has emitted NOTHING in "
             "the examined window".format(sid))
if total == 0:
    bad("streams exist but hold no entries — nothing has been emitted yet")
    failures += 1
else:
    if verified:
        ok("{} Hybrid PQ signature(s) verified against the registry".format(verified))
    if unsigned:
        bad("{} UNSIGNED entr(ies)".format(unsigned))
        failures += unsigned
    if retired_alg:
        bad("{} entr(ies) with retired/non-PQ algorithm".format(retired_alg))
        failures += retired_alg
    if bad_sig:
        bad("{} INVALID signature(s)".format(bad_sig))
        failures += bad_sig
    if unknown_signer:
        bad("{} entr(ies) from an unpublished signer".format(unknown_signer))
        failures += unknown_signer

# ── 5. metric FCALL contract ──────────────────────────────────────────────
# Cheap, and it is the exact call that error-replied on every client init
# before the empty-vs-absent fix. A regression here is silent otherwise.
print("\n== metric FCALL contract ==")
if not hasattr(r, "fcall"):
    # Receipt verification above needs nothing newer than redis-py 3.4; only
    # this probe needs 4.3+. Skipping it is honest and keeps the sign-off
    # usable on an older client — but it is a SKIP, reported as such, never
    # silence that could be mistaken for a pass.
    warn("SKIPPED — redis-py {} has no fcall() (needs >= 4.3). Receipt "
         "verification above is unaffected; re-run with a newer client to "
         "cover this.".format(getattr(redis, "__version__", "?")))
else:
    probes = (("extra_json omitted", ["_verify", "verify:probe", "1"]),
              ("extra_json empty", ["_verify", "verify:probe", "1", ""]),
              ("extra_json valid", ["_verify", "verify:probe", "1", '{"k":"v"}']))
    for label, args in probes:
        try:
            r.fcall("GNODE_MONITORING_TRACK_METRIC", 0, *args)
            ok("{}: accepted".format(label))
        except Exception as exc:
            bad("{}: REJECTED — {}".format(label, exc))
            failures += 1

print()
if failures:
    print("{}RECEIPT LAYER NOT SIGNED OFF{} — {} finding(s). "
          "Do NOT remove the t=r/br writes.".format(R, X, failures))
    sys.exit(1)
print("{}RECEIPT LAYER VERIFIED{} on this node. "
      "Run it on the other node before removing anything.".format(G, X))
sys.exit(0)
PYEOF
