# Security Model

Geodineum is a multi-component ecosystem (a Rust daemon, a PHP framework and
client library, background services, and web themes) that share one ValKey
backend. The deployment is designed so that compromising any single component
yields the least possible additional access. This document describes that model
so it can be reviewed and reasoned about.

## Principles

1. **One group, one access class.** Every system group grants exactly one kind
   of read, to exactly the identities that need it. Reading shared *source code*
   and reading *credentials* are always different groups — they are never
   conflated, so a grant of one can never imply the other.
2. **Credentials are group-readable and never group-writable, except the
   daemon's own.** Site, service and COMMS credentials are `root:<group>` mode
   `0640`: the runtime user reads them through its group but cannot modify or
   replace them. The daemon/admin password is the exception: it is owned by the
   daemon's runtime user, mode `0600`.
3. **Least privilege by default; the web user is contained.** The web server
   user (`www-data`) can read what it must serve and its own sites' credentials —
   and nothing else. It is a member of no service-credential group and no
   service-runtime group.
4. **Services are isolated from the web tier.** A network-facing service never
   joins the web server's group, so a service compromise cannot read website
   content or any site credential, and a web compromise cannot reach a service
   identity.
5. **No world-readable secrets, ever.** Files default to `0640`, directories and
   executables to `0750`/`2750`. The "other" permission bit is denied.

## Credential ownership

| Credential | Owner:group | Mode | Who can read |
|---|---|---|---|
| Daemon / admin backend password | `gnode:gnode` | `0600` | the daemon only |
| COMMS credentials | `root:geodineum-comms` | `0640` | COMMS, via group |
| Per-site web credential | `root:geodineum-web` | `0640` | the web user, via group |
| Per-service credential | `root:<group>` per its `.owner` sidecar | `0640` | `app`, `daemon` and `scheduled` services: their own single-member group; `gcore-service` and `custom`: the `geodineum` group |

Each credential carries a sibling ownership descriptor that the deployment layer
treats as the source of truth, so a deploy can never silently re-own a service
credential to the web user. Credentials live under a directory that permits
traversal but not listing.

## Backend access control

The ValKey backend uses per-identity ACL users with scoped command grants.
Dangerous capabilities are denied to client identities — there is no access to
debugging commands (which can crash the server), and
connection-management is limited to a client's own handshake and observability.
Each component authenticates as its own ACL user.

Key scanning (`SCAN`) is withheld from services unless their manifest declares
`keyspace_scan: true`. A site keeps it by default, because gCore lists the
site's own cache keys through it; `keyspace_scan: false` removes it.

## Shared source and the web tier

Deployed framework, library, and theme source is owned by a dedicated
source-read group whose members are exactly the processes that load that code
(the web user and any in-process service consumer). It is **not** owned by a
credentials group, so source-read access never implies credential access.

Web roots are readable by the web user and writable only in the specific
directories that must accept uploads; executable content is blocked in those
directories. Every `.htaccess` is root-owned and web-readable (so the web server
never fails closed) and is set immutable so it cannot be overwritten by a
compromised web process.

## Threat model summary

- A compromise of the **web user** can read public framework source, the
  credentials of the sites it already serves, and web content — but no service
  identity, no daemon/admin credential, and no other component.
- A compromise of a **service** can read public framework source and its own
  credential — but no web content, no site credential, and no other service.
- A compromise that gains the **daemon/admin** credential is the high-value
  target and is held to the narrowest possible membership.

## Known limitations

- A site on the shared web pool shares the web-user identity with every other
  such site, so co-hosted sites can read each other's files.
  `sudo geodineum site pool <site_id> apply` moves a site onto its own PHP-FPM
  pool and Unix user; until then, treat co-hosted sites as a shared trust
  boundary.

- `SCAN` lists key names across every tenant, since key patterns hide values but
  not names. Sites keep it by default; removing it from sites is planned work.

## Reporting a vulnerability

Please report security issues privately to the maintainer rather than opening a
public issue. We aim to acknowledge reports promptly and will coordinate
disclosure once a fix is available.
