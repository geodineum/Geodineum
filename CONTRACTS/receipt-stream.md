# Receipt stream — the signed record of a command's outcome

A command's outcome travels on three channels, one per need:

| Channel | Key | Lifetime | Read by |
|---|---|---|---|
| Reply | `{site}:res:{id}` | seconds | the caller |
| **Receipt** | `{site}:gnode:receipts:{env}` (stream) | 3 days once STORE has it, at most 30 | observers, each with its own consumer group or cursor; Geodineum-STORE keeps it |
| Command | `{site}:gnode:unified:{env}` (stream) | — | the services that handle it |

A receipt is metadata and a reference, never the result body. It is signed, so it can sit on a
shared stream and still be trusted: provenance, not secrecy.

## Producers

| Producer | `cmd` | `cid` | `st` | Key file (private, never leaves the host) |
|---|---|---|---|---|
| gnode-daemon, after every keyed reply (fast lane, ordered/batch lane, relay dispatch, and relay verdicts) | the command | the request id | `ok` \| `failed` \| `refused` \| `relayed` | `/etc/geodineum/components/gnode-daemon/receipt_signing.key` (`GNODE_RECEIPT_KEY_FILE`) |
| Geodineum-COMMS, at each message's terminal delivery outcome | `comms.deliver` | the message's stream entry id | the delivery status (`sent`, `failed`, …) | `/var/lib/geodineum-comms/receipt_signing.key` (`COMMS_RECEIPT_KEY_FILE`) |
| Workflow / service producers (`Receipt\ReceiptEmitter`, `gNode-ClientRS`, or `gnode-daemon receipt-sign`) | the caller's | the caller's | the caller's | `/var/lib/<service>/receipt_signing.key` (mode `0600`) |

Each producer signs with its own key, so `signer` names who wrote the receipt. Signing is fail-closed: a
producer without a key, or whose signing fails, writes no receipt. An unsigned row is never written. A
receipt that cannot be delivered never fails the work it describes.

## Wire fields

| Field | Meaning | Signed |
|---|---|---|
| `v` | schema version, `1` | yes |
| `alg` | post-quantum signature algorithm: `hybrid-ed25519-mldsa65` (default, required) \| `ml-dsa-65` \| `hmac-sha3-256`. Standalone `ed25519` is retired and MUST fail closed. | yes |
| `cid` | correlation id: joins request, reply and receipt | yes |
| `cmd` | the command or action | yes |
| `st` | outcome (`ok` \| `failed` \| `refused` \| `relayed` for gnode-daemon relay dispatch receipts) | yes |
| `e` | error text; absent when there is none (signed as empty) | yes |
| `ss` | producing site | yes |
| `sn` | producing node | yes |
| `ts` | completion time, ms since epoch | yes |
| `bref` | where the body lives (e.g. the reply key) | yes |
| `bh` | hex sha256 of the body (for `st=relayed` dispatch receipts, commits the routing dispatch JSON) | yes |
| `pid`, `fid` | parent and flow id (lineage), optional; signed as empty when absent | yes |
| `wait_ms`, `work_ms`, `model`, `placement`, `rr_counter` | timing, model, and operational routing fields (`placement`, `rr_counter` on relay dispatch), optional | no |
| `sig` | hex signature (`6746` lowercase hex = `64 B` Ed25519 \|\| `3309 B` NIST FIPS 204 ML-DSA-65 for `hybrid-ed25519-mldsa65`) | — |
| `signer` | first 8 bytes of sha256(public key), hex | — |

## Signature

The signed bytes are these lines, in this order, each `name=value\n`, UTF-8, absent optionals as empty:

    v, alg, cid, cmd, st, e, ss, sn, ts, bref, bh, pid, fid

`sig` = Hybrid Post-Quantum `Ed25519 (RFC 8032) || ML-DSA-65 (NIST FIPS 204, deterministic, ctx = b"")` over those bytes, lowercase hex. BOTH halves MUST verify; a single-bit tamper in either half fails closed. `alg` is inside the signed bytes, so the scheme cannot be downgraded without breaking the signature. Standalone `ed25519`, unknown, or empty `alg` MUST fail verification.

Legacy `ed25519:<64-hex>` keyfiles on disk are automatically upgraded on load via `SHA3-256("gnode-pq-seed-v1|gnode-receipt-mldsa65|" || ed_seed)` and atomically rewritten `0600` as `hybrid-ed25519-mldsa65:<128-hex>`.

## Key registry

`{topology_ns}:gnode:receipt_pubkeys` is a hash: field = `signer`, value = `<alg>:<public key hex>` (`hybrid-ed25519-mldsa65:<3968-hex>` for the `1984 B` composite key `ed25519_pk[32] || mldsa65_pk[1952]`). Each
producer publishes its own entry at start (idempotent). A verifier resolves `signer` there, then checks
`sig` over the signed bytes. A receipt whose signer is not in the registry is unverifiable, not valid.

## Retention

Geodineum-STORE keeps every receipt (two years, payments seven). It reads the stream in a group per
adapter, `geodineum-store:<adapter>`, and acknowledges an entry only once it has written it. The
stream itself is the hot copy:

- A receipt that every `geodineum-store:*` group has acknowledged leaves the stream once it is 3 days
  old. Today's and yesterday's stay for the observers that read them here (COMMS's morning summary).
- A receipt STORE has not written stays, up to 30 days. Nothing stays longer, with or without STORE.
- gnode-daemon trims to that after it writes, asking STORE's groups at most once a minute per stream.
  It says once a day when a stream has no STORE group. The other producers trim with
  `XTRIM MINID ~ <now − 30 d>`, which never cuts what the daemon keeps.

## Conformance

`receipt-vectors.json` (byte-identical across gNode `daemon/tests/`, `gNode-ClientRS/tests/`, Geodineum-COMMS `tests/`, gNode-Client `tests/`, and `Geodineum/CONTRACTS/`) holds the deterministic `hybrid_ed25519_mldsa65` golden vector and the `rejected_standalone_ed25519` fail-closed vector.
Every producer asserts against it. A change to the signed format changes the vectors, in every copy, in
one commit.
