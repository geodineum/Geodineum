# Component-Liveness Heartbeat

The shared "am I up" signal. Every long-running component writes one key;
the operator dashboard joins those keys against the constellation registry
to render per-node component health. Absence *is* the down signal — there
is no deregistration step, only expiry.

## The wire form

```
{<topology_ns>}:gnode:heartbeat:<env>:<component>:<node>
```

| Segment | Value | Rules |
|---|---|---|
| `topology_ns` | `geodineum` unless overridden | Brace-literal hash tag |
| `gnode` | **literal** | Never built from a configurable prefix — one env override would diverge a writer from every reader |
| `env` | DTAP environment (`production`, `testing`, …) or `all` | The component's own resolved environment; `gnode-daemon` writes `all` unless pinned, so readers try the resolved env, `production`, then `all` |
| `component` | stable component name | `gnode-daemon`, `comms`, `gschedule`, `gflow` |
| `node` | the node's declared id | See below |

Value — JSON, self-describing when found detached from its key:

```json
{"ts": 1753900000, "pid": 1234, "comp": "comms", "node": "node1"}
```

The generic Bash writer sends `{"ts", "comp", "node", "probe"}` (no `pid`; `probe`
is the probe kind). Readers judge by `ts` only.

Write: `SETEX <key> 120 <value>`, refreshed ~every 60s. TTL is twice the
cadence: one missed refresh survives, two reads as down.

The daemon writes its key into every constellation it serves
(`GNODE_CONSTELLATIONS`, else the namespace): a site placed on the node reads
its health from the daemon key of its own constellation.

## The node segment

The node id is the node's **identity**: the same value as the daemon's
`GNODE_NODE_ID`, which is also its consumer-group consumer name and its
constellation entity id. Default and convention: **short hostname**
(first dot-label of the kernel hostname, `hostname -s`). Components with
no node configuration of their own derive exactly that.

It is a name, not a role. `master` belongs in the node entity's `node_role`
axis, never in an identity slot — a role in an
identity slot renames the node when its role changes, and heartbeats,
consumer names and constellation entities all silently fork.

Without the segment every node in a constellation would write the same
key, and one dead daemon would hide behind another node's fresh `ts`.

## Reading

1. Node list: one `HGETALL {<ns>}:gnode:constellation:entities` — the
   registry every daemon re-asserts at startup. No `SCAN`.
2. Per component × env × node: direct `GET` on the key above.
3. Staleness is judged by `ts`, not by key presence alone: the gCore reader and the
   constellation worker call ≤75 s up; `geodineum status` prints `(stale)` for an
   age of 120 s or more.

READ: the per-site ACL grant `~{geodineum}:gnode:*` covers both the
registry read and every heartbeat key.

WRITE: a writer's own ACL must include the family. Service users get it
via onboarding's `~{<ns>}:gnode:*`; geodineum_comms gets it explicitly
(`~*:gnode:heartbeat:*:comms:*` in the installer's `acl_comms_keys`). When adding a census row, verify the writer's grant with
`ACL DRYRUN <user> SETEX <key> 120 x` — never assume coverage.

## Value fields (additive — readers judge liveness by `ts`, everything else optional)

| Field | Writer | Meaning |
|---|---|---|
| `ts`, `comp`, `node` (and `pid`) | all (`pid` from every writer but the Bash one) | the base contract |
| `la1`, `cores`, `mem_used_mb`, `mem_total_mb` | **gnode-daemon only** | node resources from /proc — the daemon is the node's authority, and ONE component per node reporting hardware keeps the numbers from disagreeing |

Consumers: `geodineum status` (operator table + `--json`) and the daemon's
`constellation_status` command (the agent-facing twin — same JSON shape, so a
table and a function-call result never disagree about the estate).

## Writers (the census — update this table when adding one)

| Component | Language | Site |
|---|---|---|
| gnode-daemon | Rust | `gNode/daemon/src/integration/heartbeat.rs` (canonical helpers + literal-pinning tests) |
| Geodineum-COMMS | Rust | `src/main.rs` `write_heartbeat` |
| gSchedule | Rust | `src/config.rs` `k_heartbeat` |
| gFlow | Node.js | `engine/heartbeat.js` |
| any registered app, daemon or scheduled job | Bash | `Geodineum/scripts/heartbeat/geodineum-heartbeat.sh` (systemd timer, writes only when its probe passes; installed by `geodineum register` through `install-heartbeat.sh`) |

Readers: `gCore/gcore-mu/wp-hooks.php` `gcore_fetch_component_health`; `gNode/scripts/cli/status.sh`.

Five writers in three languages cannot share code, so the wire form is
pinned **here** and each writer carries a test (or the reviewed literal)
against it — the same discipline as `utils::field_names` for the command
schema. If you change the form, change every row of the census and this
document in the same commit.
