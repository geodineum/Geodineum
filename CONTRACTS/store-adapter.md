# Geodineum-STORE Adapter Contract

STORE keeps what the constellation must not lose. The core reads ValKey
streams, decides what to keep, and hands each record to one or more
**adapters**. An adapter owns durable writes to ONE database and nothing
else. Any program in any language that passes `geodineum-store conform`
is an adapter.

The core owns consumption, batching, watermarks, idempotency keys,
retention clocks, the erasure ledger, retries and status. The adapter
never sees ValKey and the core never sees a database credential.

## Transport

The core starts the adapter as a child process.

- **stdin**: one JSON object per line, one request each.
- **stdout**: exactly one JSON object per line per request, in request order.
- **stderr**: the adapter's log, free form.
- **Configuration**: environment variables only, from the adapter's own env
  file (`root:geodineum-store 0640`).
- **EOF on stdin** is a clean stop: discard any open batch and exit.

A reply is `{"ok": true, "op": <op>, ...}`, or a refusal:

```json
{"ok": false, "op": "<op or null>", "retryable": false, "error": "why"}
```

`retryable: true` means the same request may succeed later (database
unreachable, lock timeout, a batch is open). `false` means the request is
wrong and repeating it will not help. A line that is not a JSON object is
refused with `"op": null`. No line ever ends the process except EOF.

## The record (envelope)

```json
{"v": 1, "kind": "form.entry", "site": "example_com", "c": "geodineum",
 "source": {"stream": "example_com:gnode:comms:production", "id": "1792600000000-0"},
 "ts": 1792600000000, "idem": "geodineum:example_com:form.entry:1792600000000-0",
 "schema_ver": 1, "subject": "<64 hex>", "payload": "{\"email\":\"…\"}"}
```

| Field | Rules |
|---|---|
| `v` | Envelope version, `1` |
| `kind` | Dotted lowercase, e.g. `booking.event` |
| `site` | The service whose stream the record came from |
| `c` | Constellation |
| `source` | Stream and entry id it was read from |
| `ts` | Integer milliseconds |
| `idem` | `<c>:<site>:<kind>:<source id>`; with `kind`, the row's identity |
| `schema_ver` | Integer; the payload's version within its kind |
| `subject` | sha256 hex of the data subject (lowercased, trimmed email), or `null` |
| `payload` | A **string**: canonical JSON text made by the core |
| `path` | Optional. The record's place in its kind's hierarchy, `/`-separated lowercase segments (`person/values/2026-11`), from a marked entry's `sh`. An adapter returns it and may refuse a malformed one |

The adapter stores `payload` verbatim and returns it byte-identical. It never
parses or re-serialises it. A database that cannot hold every UTF-8
character (MySQL `utf8`, as opposed to `utf8mb4`) fails conformance on the vectors.

## Operations

| Request | Reply | Notes |
|---|---|---|
| `{"op":"hello","proto":1}` | `proto`, `adapter`, `version` | First request of every start |
| `{"op":"ping"}` | `ok` (may add `rows`) | Allowed at any time |
| `{"op":"begin","batch":B}` | `ok` | At most one open batch |
| `{"op":"upsert","batch":B,"record":R}` | `ok` = staged | Insert, or replace the row with the same `(kind, idem)` |
| `{"op":"delete","batch":B,"kind":K,"idem":I,"subject":S}` | `ok` = staged | A missing row is not an error. `subject` optional: it spares an adapter that keeps subjects apart the search. The core sends one for a marked entry's `sd` (a row of the entry's own site) |
| `{"op":"commit","batch":B,"watermark":W}` | `ok`, `watermark` | `W` null = rows not read from a stream now (reseal, backfill), the watermark stays. Rows and watermark in ONE transaction (per site where the adapter keeps sites apart; the core sends one site per batch); reply only after it is durable |
| `{"op":"erase","subject":S,"kinds":[…]}` | `count` | `kinds` absent = every kind; durable before the reply |
| `{"op":"get","kind":K,"idem":I,"site":S,"subject":H}` | `record` or `null` | `site` optional: an adapter that needs it reads it from the idem (`<c>:<site>:<kind>:<source id>`). `subject` optional: narrows where to look |
| `{"op":"list","kind":K,"site":S,"since":a,"until":b,"limit":n,"subject":H,"path":P}` | `records` | `a ≤ ts < b` (each optional); newest first, a `ts` tie ordered by `idem` descending (bytewise); `limit` capped at 1000. `subject`: one subject's rows. `path`: the branch `P`, by whole segments (`person/values` holds `person/values/2026-11`, not `person/values2/…`) |
| `{"op":"expire","stream":G,"before":T,"kinds":[…],"except":[…]}` | `count` | Retention: every row whose source stream matches glob `G` (`*` = any run, all else literal) and `ts < T`, in every site's store; durable before the reply. `kinds` (optional): only rows of those kinds; `except` (optional): never rows of those kinds. An adapter that cannot honour either refuses the request; it never ignores them |
| `{"op":"sites"}` | `sites` | The sites the adapter holds (rewrites walk them) |
| `{"op":"scan","site":S,"after":I,"limit":n}` | `records` | A site's rows by `idem` ascending (bytewise), after `I`; `limit` capped at 500 |
| `{"op":"compact"}` | `ok` | Rewrite storage so freed space holds no old values (SQLite: VACUUM every file) |

**A store per site.** An adapter may keep each site apart (one SQLite file, or one
database, per site). The core sends one site per batch, so a batch's rows and the watermark
of that site's streams still commit in one transaction. A batch that spans sites (an older
core, a hand-driven test) commits site by site; after a failure its replay lands once (I2).
`erase` covers every site's store before it replies.

**A store per subject.** An adapter may also keep each subject apart inside a site (the horon
adapter: one `.htt` per subject per kind). The site stays the outer boundary: the same subject on two
sites is two files. Such an adapter assumes a row's subject does not change under its idem.

`get`, `list`, `erase`, `expire`, `sites`, `scan` and `compact` see committed state only. While a batch is open
they are refused with `retryable: true`. A failed commit means nothing from
that batch was persisted, and the batch is closed.

## The five invariants

1. **At least once, end to end.** The core acknowledges a stream entry (XACK)
   only after the adapter has acknowledged the commit holding it. The
   adapter's share is invariants 3 and 4.
2. **Idempotent upsert.** The same `(kind, idem)` upserted twice, in one batch
   or across batches, is one row, holding the last write.
3. **No early ack.** A commit's `ok` means the data is on disk. A row
   acknowledged by a commit survives SIGKILL of the adapter the instant
   after the reply.
4. **Crash-safe handoff.** A batch whose commit was never acknowledged leaves
   no row. The core replays it, and invariant 2 lands each record once.
5. **Erase is complete.** After `erase` is acknowledged, no row with that subject
   remains in the named kinds, including after a restart. The core writes its
   ledger `{geodineum_store}:<c>:erasures` (subject hash only) BEFORE it issues an erase.
6. **Deleted means gone from disk.** Erased, expired or rewritten values are not left readable
   in freed storage (SQLite: `secure_delete`, a WAL checkpoint (TRUNCATE) after erase, expire and
   compact, so a process killed right after the reply leaves no copy; `compact` after a reseal).

**Retention per kind.** The core's purge sends one `expire` per stream family, and where a family's
kinds are kept for different times, one per kind (`kinds`) and one for the rest (`except`). Money
receipts (`gnode.receipt.money`) are kept 2555 days beside other receipts' 730 on the same stream.

## Conformance

```
geodineum-store conform --adapter <exec> [--env-file <file>] [-- <adapter args>]
```

The conformance tool drives the adapter as the core does. It SIGKILLs the
adapter where the core or the box could die, restarts it on the same
configuration, and reads back. It prints PASS or FAIL for the protocol, for
each invariant and for retention (`R`: `expire` narrowed by `kinds` and `except`,
and surviving SIGKILL), with each failing check and its evidence, and exits
non-zero on any FAIL.

Every run uses fresh site ids and subjects, so it can run against a database
that already holds data, and against the same database again. Its rows stay
behind, under kinds `conform.*` and sites `conform_*`.

The vectors are `store-adapter-vectors.json`, beside this file and
byte-identical to `contract/store-adapter-vectors.json` in the STORE
repository, which the tool embeds. They hold the records (one with a payload
of escapes, `€`, an emoji and a newline), the batches loaded, the expected
`list` answers and the lines that must be refused.

## Reference: the upsert per database

Adapters that exist: SQLite (live, one file per site), horon (optional local adapter),
MySQL, and Postgres (one database in MySQL or schema in Postgres per site, `store_<site>`;
keys compared bytewise via VARBINARY / TEXT COLLATE "C"; a server that acknowledges a commit
before it is on disk is refused).

```sql
-- sqlite / postgres
INSERT INTO records (kind, idem, …) VALUES (…)
  ON CONFLICT (kind, idem) DO UPDATE SET site = excluded.site, …;
-- mysql
INSERT INTO records (kind, idem, …) VALUES (…)
  ON DUPLICATE KEY UPDATE site = VALUES(site), …;
```

The primary key is `(kind, idem)`. `subject` and `(kind, site, ts)` are indexed.
