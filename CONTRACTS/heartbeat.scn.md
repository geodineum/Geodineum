# SCN: heartbeat

**Key** `{<ns>}:gnode:heartbeat:<env>:<component>:<node>` · `gnode` LITERAL (never prefix-config) · SETEX 120, refresh ~60 (TTL=2×cadence: 1 miss survives, 2 = down) · absence IS down, no dereg.

**Daemon** writes one key per SERVED constellation (`GNODE_CONSTELLATIONS`, else ns) — a site placed on the node reads health from ITS constellation's daemon key.

**Env** gnode-daemon writes `all` unless pinned; readers try resolved env, `production`, `all`. **Value** `{"ts":u64,"pid":u32,"comp":str,"node":str}` — self-describing detached; the Bash writer sends `ts,comp,node,probe` (no pid). Daemon adds `la1,cores,mem_used_mb,mem_total_mb` (node authority; additive, readers treat as optional). Consumers: `geodineum status [--json]` ≡ daemon cmd `constellation_status` (same JSON shape).

**node** = identity = `GNODE_NODE_ID` = consumer name = constellation entity id = **short hostname** (first dot-label). NEVER `master` — role ≠ identity; role lives in the node entity's `node_role` axis. Without the segment: all nodes → one key → dead daemon hides behind live peer's ts.

**Read** HGETALL `{ns}:gnode:constellation:entities` → node list (no SCAN) → GET per component×env×node → judge by ts (gCore + constellation worker ≤75s = up; `geodineum status` prints `(stale)` at ≥120s). READ grant `~{geodineum}:gnode:*` covers all; WRITE needs the family in the WRITER's ACL (comms: `~*:gnode:heartbeat:*:comms:*` in installer acl_comms_keys). New census row ⇒ `ACL DRYRUN <user> SETEX` first.

**Census** (update WITH form changes, same commit): gnode-daemon Rust `integration/heartbeat.rs` (canonical+tests) · COMMS Rust `main.rs::write_heartbeat` · gSchedule Rust `config.rs::k_heartbeat` · gFlow Node `engine/heartbeat.js` · generic Bash `scripts/heartbeat/geodineum-heartbeat.sh` (timer, probe-gated, installed by `register`). Readers: gCore `wp-hooks.php::gcore_fetch_component_health`, gNode `cli/status.sh`.

3 languages, no shared code → form pinned HERE, per-writer literal tests (≡ field_names discipline).
