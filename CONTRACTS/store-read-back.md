# STORE Read-Back — what a site or service gave STORE, asked back

> The consumer's contract for Geodineum-STORE: how a registered site or service
> has its own rows kept, and how it reads them back over the gNode relay. Machine
> twin: `store-read-back.scn.md`. Onboarding steps: `SERVICE_ONBOARDING.md` §6
> (Case 3). The adapter side (how rows reach SQLite or horon): `store-adapter.md`.
>
> Code wins over this file. STORE = `Geodineum-STORE` (paths below are relative
> to it unless named), gNode = `gNode/daemon`, the PHP client = `gNode-Client`.

## 1. The shape of it

1. The service writes entries to a stream of **its own** (`{<id>}:…`) that a STORE
   detector watches. A service without a detector of its own uses
   `{<id>}:app:events` (§2).
2. STORE keeps them through its adapters (SQLite, one file per site; or a
   configured adapter). Nothing is read back from ValKey: the rows live in the adapter.
3. The service sends `store_list` or `store_get` on its own unified stream with
   `_rt geodineum_store`. The daemon checks reach and forwards to STORE's
   placement; STORE answers on that stream; the daemon writes the answer to
   `{<id>}:res:<request id>`, where the service picks it up.

The caller is the **hash tag of the stream the daemon read the command from**:
STORE reads it from `_rr`, which the daemon stamps itself
(`gNode … relay/reply.rs:121-124` `stamp_origin`; STORE
`crates/geodineum-store/src/core/serve.rs:26-30,128`). `ss` and a caller-written
`_rr` are never trusted; `scripts/s45-cycle.sh` forges both and gets its own rows.

## 2. Persist — where and how to write

**The generic stream.** Detector `app-events`
(`crates/geodineum-store/detectors/builtin.yaml:67-71`):

| Stream | Kept as | Retention | Served |
|---|---|---|---|
| `{<id>}:app:events` | every entry; unmarked → `app.event`, marked → its own `t` in `app.*` | 730 d | `app.*` |

Any layer-3 entity (site 3.1, app 3.2, daemon 3.3) may use it: STORE keeps streams
of layer-3 members only (`core/valkey.rs:31-39`), and `scripts/acl-families.sh:44`
grants STORE `~{<id>}:app:events` per member. The constellation's own tag is kept too
(`core/valkey.rs:63`, `site == c`), and `acl-families.sh` grants its `~{<c>}:app:events`,
so constellation-level services can keep their own rows under `{<c>}:app:events`
(e.g. `pz=1 t=app.report.daily`). A kind
outside `app.*` there (`report.daily`) is kept as `generic.entry` and never served. The writer needs no grant: its base
ACL covers `{<id>}:*` (`gNode/scripts/onboard-service.sh:166-170`).

Streams that already have their own detector (`site:events`, `planning:events`,
`shop:events`, `gnode:comms:<env>`, …) are listed in `SERVICE_ONBOARDING.md` §6.

**The fields STORE reads on an entry** (`core/select.rs`, `core/envelope.rs`, `core/seal.rs`):

| Field | Meaning | Code |
|---|---|---|
| `pz` (`persist`, `persistence`) | `1`/`true` keep under its own `t`; `0`/`false` never keep | `select.rs:11,214-222` |
| `t` (`type`) | the kind, dotted lowercase (`app.booking.created`). Outside the stream's namespace (`form.entry` on `app:events`) it is kept as `generic.entry`, which is never served; one word `x` becomes `generic.x` | `select.rs:178-197` |
| `sj` | the data subject, an **id** (`<site>.u.<hex16>`), never an address; `erase --subject` and `subject` filters find it by its sha256 | `select.rs:219`, `envelope.rs:20-24` |
| `sx` | comma list of keys inside `p` that hold personal data: sealed before the row is written | `seal.rs:28-30,36-52` |
| `sc` | the producer sealed them already (gCore-Contract `Events\Sealer`); STORE stores as is | `seal.rs:33` |
| `sh` | the row's place in its kind's hierarchy, `/`-separated lowercase segments (`2026/11`); the `path` filter | `envelope.rs:47` |
| `sd` | this entry deletes the row with that idem (of its own kind and site) instead of keeping itself | `envelope.rs:49` |

A row's identity is its **idem** `<c>:<site>:<kind>:<entry id>`
(`envelope.rs:41`), e.g. `geodineum:bookings_app:app.booking.created:1794000000000-0`.

From PHP, gCore-Contract's `Events\EventStore` with namespace `app` writes exactly
this: `{<site>}:app:events` with `pz=1 t=<kind> id v by ts p`, `sx`/`sj` for the
sensitive keys and `sc` when it holds STORE's public key
(`gCore-Contract/src/Events/EventStore.php`).

## 3. Request

```
XADD {<id>}:gnode:unified:<env> * t c id <request id> c <command> p '<JSON object>' ss <id> sn <node> ts <ms> _rt geodineum_store
GET  {<id>}:res:<request id>
```

`<request id>` is at most 128 characters (`relay/reply.rs:53`); gNode-Client uses
`rl-<24 hex>`.

| Command | `p` | Answer (`result`) |
|---|---|---|
| `ping` | `{}` | `"pong"` |
| `store_get` | `{kind, idem, subject?}` | `{record: <record> \| null, adapter}` |
| `store_list` | `{kind, limit?, since?, until?, subject?, path?}` | `{records: [<record>…], limit, adapter}` |

(`core/serve.rs:85-118`)

- `kind`: dotted lowercase, at least two segments (`select.rs:100-108`).
- `limit`: 1..100, default 100; outside the range it is clamped and the answer
  says which limit was used (`serve.rs:18,102`).
- `since` / `until`: integer milliseconds, `since ≤ ts < until`; anything else is
  refused (`serve.rs:104-108`; `store-adapter.md` `list`).
- `subject`: the raw id as written in `sj`; STORE hashes it (`serve.rs:109-110`).
- `path`: a branch by whole segments: `2026` holds `2026/11`, not `20261/…`.
- Order: newest first, a `ts` tie by idem descending (`adapters/sqlite/src/main.rs:387`).
- `store_get` of a row that belongs to another site answers `record: null`,
  exactly like a missing one (`serve.rs:96-97`).

## 4. Answer

The daemon writes one JSON text to `{<id>}:res:<request id>`
(`relay/reply.rs:148-162`), `SET … EX 300` for an answer STORE gave
(`reply.rs:50`), `EX 10` for a relay refusal (`integration/response_key.rs:23`):

```json
{"id": "<request id>", "status": "ok", "result": {…}, "error": null, "timestamp": …}
```

A record is STORE's envelope (`core/envelope.rs:32-50`, `adapters/sqlite/src/main.rs:71-85`):

```json
{"v": 1, "kind": "app.booking.created", "site": "bookings_app", "c": "geodineum",
 "source": {"stream": "{bookings_app}:app:events", "id": "1794000000000-0"},
 "ts": 1794000000000, "idem": "geodineum:bookings_app:app.booking.created:1794000000000-0",
 "schema_ver": 1, "subject": "<sha256 hex> | null", "payload": "{\"id\":\"b1\",…}", "path": "2026/11"}
```

`payload` is a **string**: every field of the kept entry (`pz`, `t`, `sj`, `sh` included)
as canonical JSON (`envelope.rs:27-30`). Fields that
were sealed are not in it; their ciphertext is in `payload.sc`, which only the
STORE node can open (`seal.rs:1-6`). Read-back gives no plaintext of personal data.

## 5. Refusals

`status: "error"` and `error` holds the sentence. gNode-Client's `StoreException::getReason()`
maps them (`src/Store/StoreClient.php`, `reason()`):

| `error` begins / contains | Who | Reason | What to do |
|---|---|---|---|
| `Relay denied by policy: <id> may not reach geodineum_store (label:persistence)` | relay | `denied` | hold `persistence` (operator; re-register the entity) |
| `… (layer)` | relay | `denied` | an app or daemon lists `geodineum_store` in `peers` |
| `… (env)` | relay | `denied` | STORE is `production` (`scripts/deploy-master.sh:40`); a staging caller cannot read back |
| `… (undeclared)` / `(deny)` | relay | `denied` | register the entity / an operator deny is active |
| `Relay target not found:` / `Relay error:` | relay | `unroutable` | STORE has no placement: on the STORE node, `sudo geodineum status geodineum_store` |
| `kind <k> is not served over the relay` | STORE | `not_served` | no detector with `serve: true` opens that namespace (`mail.*`, `gnode.*`, `generic.*` never) |
| `retry: …` | STORE | `retry` | every adapter keeping the kind failed; ask again |
| `kind (dotted lowercase) required`, `idem required`, `<k> must be an integer (ms)`, `no adapter keeps <k>`, `unknown command …`, an adapter's refusal | STORE | `refused` | fix the request |
| no key within the wait | — | `timeout` | STORE stopped, or its placement stream is unread |

The relay sentences: `gNode … integration/consumer_groups.rs:1570,1705,1723`;
reach reasons: `gnode_topo.lua:1533-1553`. STORE's: `serve.rs:69,71,81,87,92,106,117`.

## 6. Who may ask

All of these, or the relay refuses (`SERVICE_ONBOARDING.md` §1 Reach):

- the caller is a registered layer-3 entity and holds `persistence` (STORE requires it);
- an app or daemon lists `geodineum_store` in `peers` (STORE is a daemon at 0.5; a site at 0.7 is above it);
- the caller's environment is STORE's (`production`) or STORE's is `global`;
- the daemon reads the caller's unified stream (a `gnode-daemon` group on it).

The answer never holds another site's rows (`serve.rs:96-97,113-114`). Two sites
using the same kind (`app.booking.created`) each see their own.

## 7. Limits and what is not there

- **100 records per answer.** No cursor: page with `until` = the oldest `ts`
  received, which skips any other row of that same millisecond (entry ids are
  `<ms>-<seq>`, so one stream can hold several in one ms). Not solved.
- **Retention**: 730 d on `app:events`, fixed; a service cannot choose its own.
- **One namespace for everyone.** `app.*` is shared by every service; the site is
  the boundary, not the kind. A service that needs its own namespace (`booking.*`)
  still needs a detector and an `acl-families.sh` line (a STORE change).
- **Only what is already kept.** Entries written before STORE's ACL named the
  stream are kept once STORE reads it from the start of the stream (groups start
  at `0`, `core/valkey.rs:73-78`), as far as the stream still holds them.
- **Cycle test.** Proven with the real daemon on a throwaway ValKey
  (`Geodineum-STORE/scripts/s45-cycle.sh`).
- `data.persist:` in `schemas/geodeploy-manifest.schema.yaml` is currently advisory;
  the `app:events` detector is the standard route instead.
- Keys (hashes, strings) are not kept; only stream entries.

## 8. Examples

PHP, any gCore site or service (`gNode-Client` `src/Store/StoreClient.php`):

```php
$store = $client->getStore();                      // 10 s wait; new StoreClient($client, 30000) for more
$rows  = $store->list('app.booking.created', ['limit' => 20, 'path' => '2026/11']);
foreach ($rows as $r) { $booking = \gCore\gNode\Store\StoreClient::payload($r); }
$one   = $store->get('app.booking.created', $rows[0]['idem']);
// catch (\gCore\gNode\Exception\StoreException $e) { $e->getReason(); $e->isRetryable(); }
```

Raw, from a shell with the service's credential:

```bash
XADD '{bookings_app}:app:events' '*' pz 1 t app.booking.created sj bookings_app.u.0123456789abcdef sh 2026/11 id b1 seats 2
XADD '{bookings_app}:gnode:unified:production' '*' t c id l-1 c store_list p '{"kind":"app.booking.created","path":"2026/11"}' ss bookings_app sn cli ts "$(date +%s%3N)" _rt geodineum_store
GET  '{bookings_app}:res:l-1'
```
