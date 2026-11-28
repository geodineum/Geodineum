# SCN: access-grants

**Flow** request(idempotent-pending)→`{ns}:gnode:grants:requests` → COMMS alert (NEVER type=system — dropped) + `dispatch.reply_markup` buttons → decide CLI (master, admin cred) | Telegram press → `{COMMS_INBOUND_SITE}:gnode:comms:inbound:production` → `grants watch` → TTL 72h (`GEODINEUM_GRANTS_TTL_HOURS`) auto-DENY. Env is the LITERAL `production` for the alert (`{<notify site>}:gnode:comms:production`) and the inbound stream. Other subcommands: `pending`, `show <svc>`, `revoke <rid>`, `sweep` (unit `geodineum-grants-sweep.timer`, hourly), `watch [--once]` (unit `geodineum-grants-watch.service`).

**Invariants** (each from a live failure): ledger-then-apply (`:grants:ledger` BEFORE SETUSER; already-decided refused → replay-safe, watch reads from 0) · allowlist ×2 (`COMMS_ADMIN_IDS` at receiver AND watch — inbound stream is writable data; `GEODINEUM_GRANT_ADMINS` narrows only; none → refuse) · buttons not capability-URLs (prefetch fires GETs) · `ACL SAVE` post-apply (memory-only grants reverted 3 services once).

**Notify-site resolve** GEODINEUM_GRANTS_SITE → COMMS_INBOUND_SITE (default geodineum) if its comms config exists → geodineum_com. Impl: gNode/scripts/cli/grants.sh.

**Ledger = holdings** approve = ACL SETUSER now; regrant = resetkeys → base + manifest + approvals in force (newest action per request; grants-ledger.sh); ledger unreadable → REFUSE; `revoke <rid>` → out at next regrant. `grants show` = ledger ∥ effective ACL.
