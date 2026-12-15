# STORE READ-BACK :: persist + ask back — LLM Primer

> SCN primer. Audience = an agent wiring a site or service to keep rows in Geodineum-STORE
> and read them back. TRUTH = code (`Geodineum-STORE/crates/geodineum-store/src/core/{serve,select,envelope,seal,valkey}.rs`,
> `…/detectors/builtin.yaml`, `scripts/acl-families.sh`; `gNode/daemon/src/integration/{relay/reply.rs,consumer_groups.rs}`;
> `gNode-Client/src/Store/StoreClient.php`). Human twin: [[store-read-back]].
> Neighbours: [[SERVICE_ONBOARDING]] (Case 3) [[store-adapter]].

## ::PRIME

```
FLOW := service XADDs own stream (detector watches) → STORE keeps via adapter (sqlite per site | configured adapter)
  → service XADDs store_list|store_get on {<id>}:gnode:unified:<env> + _rt geodineum_store → daemon: reach → forward
  → STORE answers on its placement stream → daemon SET {<id>}:res:<rid> (EX 300; relay refusal EX 10).
CALLER := hash tag of the stream the daemon read (daemon stamps _rr, reply.rs:121-124; serve.rs:26-30). ss + forged _rr IGNORED.
GENERIC := detector app-events (builtin.yaml:67-71): {*}:app:events → every entry kept; unmarked app.event,
  marked pz=1 its own t ∈ app.* · 730d · serve:true · acl-families.sh:44 per member. No STORE change per service.
  + the constellation's own tag {<c>}:app:events (valkey.rs:63 site==c): constellation-level rows,
  e.g. t=app.report.daily; a kind outside app.* (e.g. report.daily) → generic.entry.
MARK := pz 1|0 · t kind (other namespace → generic.entry, never served; 1 word → generic.<w>) · sj subject ID (hashed)
  · sx personal keys in p (sealed) · sc producer-sealed · sh path a/b/c · sd delete idem. idem = <c>:<site>:<kind>:<entry id>.
PHP PRODUCER := gCore-Contract Events\EventStore ns 'app' → {<site>}:app:events pz=1 t id v by ts p sx sj sc (EventStore.php:56-59,240-268).
```

## ::WIRE

```
REQ  XADD {<id>}:gnode:unified:<env> * t c id <rid ≤128> c <cmd> p '<json object>' ss <id> sn <node> ts <ms> _rt geodineum_store
ANS  GET {<id>}:res:<rid> → {id, status ok|error, result, error, timestamp}
ping                → "pong"
store_get  {kind, idem, subject?}                         → {record|null, adapter}   (other site's row ≡ missing)
store_list {kind, limit 1..100 (clamped, default 100), since?, until? (int ms, since ≤ ts < until), subject? (raw id), path?}
                                                          → {records[], limit, adapter}  newest first, ts tie idem desc
RECORD := {v, kind, site, c, source{stream,id}, ts, idem, schema_ver, subject sha256|null, payload STRING (all entry fields,
  canonical JSON; sealed keys only as payload.sc — opaque, STORE node key only), path?}
```

## ::REFUSALS → StoreException::getReason()

```
"Relay denied by policy: … (label:persistence|layer|env|undeclared|deny)" → denied   (consumer_groups.rs:1570)
"Relay target not found:" | "Relay error:"                            → unroutable (:1705,:1723)  STORE unplaced
"kind <k> is not served over the relay"                                → not_served (serve.rs:69)  mail.*|gnode.*|generic.*
"retry: …"                                                             → retry      (serve.rs:81)
kind/idem/since malformed · "no adapter keeps" · unknown command · adapter refusal → refused
no key within wait → timeout · send threw → unreachable · reply w/o records|record → malformed · bad args pre-wire → invalid
retryable := unroutable | retry | timeout | unreachable
```

## ::WHO_MAY_ASK

```
holds persistence ∧ (site | peers ∋ geodineum_store for app|daemon) ∧ env = production (STORE's) ∧ daemon group on caller stream.
STORE reads only layer-3 members' streams ∧ acl-families.sh selector (re-run after a new member / STORE regrant).
```

## ::CLIENT (gNode-Client)

```
$client->getStore() → StoreClient (10 s; new StoreClient($client, ms) for more) · ping() · get(kind, idem, subject?) → ?record
· list(kind, {limit,since,until,subject,path}) → records · StoreClient::payload(record) → array.
$client->relay(target, cmd, params, timeoutMs) → reply|null; timeout leaves the daemon-unreachable flag untouched.
```

## ::LIMITS

```
100/answer, no cursor (until = oldest ts drops same-ms rows) · 730d fixed on app:events · app.* shared by all (site = boundary)
· own namespace (booking.*) still = detector + acl-families line · data.persist: advisory (use app:events detector) · keys not kept.
```

## ::PROOF

```
throwaway: Geodineum-STORE scripts/s45-cycle.sh (real daemon, PORT=4799x) — bookings_app keeps 4 rows from app:events,
  reads back by kind/subject/path/limit; example_com sees only its own app.* row.
```

## ::GRAPH

CO_LESSON: [[store-read-back]] [[SERVICE_ONBOARDING]] [[store-adapter]] [[REGISTRATION]] [[access-grants]]
