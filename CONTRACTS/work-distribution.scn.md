# WORK DISTRIBUTION :: LLM Reference

## ::PRIME

```
WorkDistribution := Constellation Load Sharing | Consumer-Group Fan-Out | Exposure-Gated Delivery
Implements: at-least-once stream processing via ValKey consumer groups with reclaim
Maintains: zero node-local work state; ownership lives in the group PEL
Coordinates: heterogeneous nodes (server, worker, laptop, GPU) through routing hints
```

A Constellation distributes work by having every node consume the same stream
under one consumer group. Ownership of an entry is held in the group's Pending
Entries List until acknowledged. A node that disappears mid-entry leaves that
entry owned by a dead consumer; without reclaim it is never redelivered and the
caller waits forever. Nodes are heterogeneous and intermittent by design — a
developer laptop is a first-class participant — so delivery is gated by
EXPOSURE, an explicit per-node grant, never by availability alone.

## ::ANCHOR

```
DOMAIN: consumer-group, pending-entries-list, xautoclaim, xclaim, xpending, xack, delconsumer
PATTERN: at-least-once, work-stealing, lease-expiry, reaper, idempotent-retry
VALKEY: XREADGROUP, XPENDING IDLE, XCLAIM, XAUTOCLAIM, XINFO CONSUMERS, XGROUP DELCONSUMER
CONCEPT: liveness, ownership, orphan-recovery, exposure, intermittency, graceful-degradation
```

## ::CONTEXT

```
ARCHITECTURAL_LAYER: daemon / stream processing
LIFECYCLE: join -> declare exposure -> consume -> [reclaim orphans] -> depart -> reap
NODE_CLASSES: {
  persistent:    always-on, load-bearing, full exposure
  intermittent:  laptop/desktop, opt-in exposure, may vanish without notice
  specialised:   GPU/inference, narrow exposure, may be scarce
}
```

Exposure is orthogonal to capability. A node CAN process a request only if it
is exposed to that request's class; a node MAY be capable of far more.

## ::INTERFACE

```
CONCEPT: EXPOSURE
  DECLARED_BY: node configuration
  SHAPE: set<routing_hint>
  SEMANTICS: a node processes an entry IFF entry.hint ∈ node.exposure
  DEFAULT: empty for intermittent nodes; general for persistent nodes
  NEVER: inferred from capability, load, or availability

OPERATION: consume(stream, group, consumer): entries
  PURPOSE: take ownership of undelivered entries
  MUTATES: group PEL — entries become owned by consumer
  FILTERS: by exposure BEFORE processing

OPERATION: reclaim(stream, group, consumer, min_idle): entries
  PURPOSE: recover entries owned by a consumer that stopped
  REQUIRES: min_idle > slowest legitimate processing time
  MUTATES: PEL ownership transfers to the reclaiming consumer
  FILTERS: by exposure BEFORE claiming, never after
  NEVER: claim an entry this node is not exposed to

OPERATION: reap(stream, group): consumers_removed
  PURPOSE: remove consumers that will never return
  REQUIRES: consumer idle > threshold AND pending == 0
  NEVER: delete a consumer holding pending entries — DELCONSUMER discards
         them, converting "stuck" into "lost"
```

## ::PATTERNS

```
ORPHAN_RECOVERY:
  TRIGGER: node vanished holding unacknowledged entries
  SEQUENCE: XPENDING IDLE min_idle -> inspect hints -> XCLAIM matching only -> process -> XACK
  RESULT: entry redelivered to an exposed node; unexposed entries left for one that is

INSPECT_BEFORE_CLAIM:
  TRIGGER: any reclaim
  SEQUENCE: XPENDING (read) -> XRANGE (read hints) -> XCLAIM (only matching ids)
  RESULT: ownership never transfers for work this node will not perform
  ANTIPATTERN: XAUTOCLAIM then filter — ownership has already moved

INTERMITTENT_PARTICIPATION:
  TRIGGER: laptop joins, works, sleeps
  SEQUENCE: join -> declare exposure -> consume exposed only -> depart (DELCONSUMER)
  RESULT: no load-bearing work is ever at risk from a node that may vanish

CONSUMER_HYGIENE:
  TRIGGER: clean shutdown | periodic sweep
  SEQUENCE: clean -> XGROUP DELCONSUMER self
            sweep -> XINFO CONSUMERS -> idle>threshold AND pending==0 -> DELCONSUMER
  RESULT: consumer count tracks live nodes, not historical connections
```

## ::INVARIANTS

```
GUARANTEE: an entry owned by a stopped consumer is eventually redelivered
REQUIRES: at least one live node exposed to that entry's class
ENSURES: node loss degrades throughput, never correctness
NEVER: rely on a restart cycle to clear stuck entries

GUARANTEE: a node processes only what it is exposed to
REQUIRES: exposure declared, not inferred
ENSURES: an untrusted or intermittent node cannot take load-bearing work
NEVER: route by availability alone

GUARANTEE: reclaim never steals live work
REQUIRES: min_idle exceeds the slowest legitimate processing time
ENSURES: no duplicate concurrent processing of one entry
NEVER: reclaim with min_idle = 0 outside first-time group initialisation

GUARANTEE: consumer count is bounded by live participants
REQUIRES: departure removes the consumer; a sweep removes those that did not
ENSURES: group metadata does not grow without bound
NEVER: DELCONSUMER a consumer with pending > 0

GUARANTEE: reclaim is a liveness property of every node
REQUIRES: no gating on node class or specialisation
ENSURES: orphans are recovered wherever exposure allows
NEVER: make orphan recovery a feature only some node types perform
```

## ::GRAPH

```
DEPENDS_ON: [ValKey consumer groups, routing configuration, node exposure declaration]
PROVIDES_TO: [unified stream processing, health stream processing, service dispatch]
COORDINATES_WITH: [peer nodes via shared group, master via topology]
ISOLATED_FROM: [node-local state — there is none; the PEL is the sole ownership record]
```

## ::FAILURE_MODES

```
SWALLOWED_ENTRY:
  CAUSE: consumer dies holding entry; no node performs reclaim
  SYMPTOM: caller waits indefinitely; no error anywhere
  DETECT: XPENDING count grows; consumer idle time unbounded
  PREVENT: universal reclaim, not class-gated

STOLEN_LIVE_WORK:
  CAUSE: reclaim with min_idle below real processing time
  SYMPTOM: one entry processed twice concurrently
  DETECT: duplicate side effects
  PREVENT: min_idle exceeds slowest legitimate processing

MISAPPROPRIATED_ENTRY:
  CAUSE: claim-then-filter; ownership moves for work never performed
  SYMPTOM: entries pending on a node that will not process them
  DETECT: pending entries on a node whose exposure excludes their hint
  PREVENT: inspect before claim

LOST_ENTRY:
  CAUSE: DELCONSUMER on a consumer holding pending entries
  SYMPTOM: entry vanishes from the PEL unprocessed
  DETECT: stream advanced with no corresponding effect
  PREVENT: reap only at pending == 0

UNBOUNDED_CONSUMERS:
  CAUSE: intermittent nodes reconnecting; no departure hook, no sweep
  SYMPTOM: XINFO CONSUMERS grows monotonically
  DETECT: consumer count exceeds live node count
  PREVENT: DELCONSUMER on shutdown plus idle sweep
```
