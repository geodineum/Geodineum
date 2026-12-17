# SCN: receipt-stream

**3 channels** reply `{site}:res:{id}` (s, caller) · RECEIPT `{site}:gnode:receipts:{env}` stream (30 d, observers) · command `{site}:gnode:unified:{env}`. Receipt = metadata + ref (`bref`, `bh`=sha256 body), NEVER body. Signed ⇒ trustworthy in commons (provenance, not secrecy).

**Producers** (own `0600` Hybrid PQ key each; `signer` = who wrote it): gnode-daemon after every keyed reply, relay dispatch & relay verdict (`st` ok|failed|refused|relayed; for `relayed`, `bh` commits the routing dispatch JSON; key `/etc/geodineum/components/gnode-daemon/receipt_signing.key`, `GNODE_RECEIPT_KEY_FILE`) · COMMS terminal delivery (`cmd=comms.deliver`, `cid`=message stream id, `st`=delivery status; key `/var/lib/geodineum-comms/receipt_signing.key`) · workflow/service producers (`gNode-ClientRS`, PHP `Receipt\ReceiptEmitter`, or `gnode-daemon receipt-sign`; key `/var/lib/<service>/receipt_signing.key`). FAIL-CLOSED on signing (no key/sign error ⇒ no row; never unsigned); best-effort on delivery (never fails the work).

**Signed bytes** `name=value\n` × `v alg cid cmd st e ss sn ts bref bh pid fid` in that order, absent optional = empty. `alg`=`hybrid-ed25519-mldsa65` (default, required) | `ml-dsa-65` | `hmac-sha3-256`; standalone `ed25519` RETIRED ⇒ fail closed. `sig`=64B Ed25519 || 3309B NIST FIPS 204 ML-DSA-65 (deterministic `ctx=b""`) = 6746 hex; BOTH halves must verify; `alg` inside ⇒ no downgrade; legacy `ed25519:` keyfiles auto-upgrade on load (`SHA3-256("gnode-pq-seed-v1|gnode-receipt-mldsa65|"||ed_seed)`). Unsigned extras: `wait_ms work_ms model placement rr_counter` (operational; `placement` & `rr_counter` on relay dispatch). Wire: `e pid fid` omitted when absent. `v`=1.

**Registry** HASH `{topology_ns}:gnode:receipt_pubkeys`: field `signer` (sha256(pubkey)[0:8] hex) → `hybrid-ed25519-mldsa65:<3968-hex>` (1984B = 32B Ed25519 || 1952B ML-DSA-65); each producer HSETs its own at start. Unresolvable signer or standalone `ed25519` ⇒ fail closed.

**Trim** each producer `XTRIM MINID ~ now−30d` after XADD.

**Conformance** `receipt-vectors.json` byte-identical across all producers (gNode `daemon/tests/`, `gNode-ClientRS/tests/`, COMMS `tests/`, gNode-Client `tests/`, Geodineum `CONTRACTS/`); pins deterministic `hybrid_ed25519_mldsa65` + `rejected_standalone_ed25519`; format change ⇒ all copies, one commit.
