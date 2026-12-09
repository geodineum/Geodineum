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

## Kernel-enforced FD-relative permission convergence (`lib/safe-fs.py`)

Privileged permission sweeps (`lib/geodeploy.sh`, `scripts/fix-permissions.sh`,
`scripts/cli/site-pool.sh`, `scripts/cli/site-pools.sh`, `lib/common.sh`,
`lib/service-taxonomy.sh`) never pass path strings inside writable or untrusted
trees to `chown`, `chmod`, `chattr`, `tee`, or `setfacl`. Instead, all sweeps
execute through `lib/safe-fs.py` (invoked via `cd / && /usr/bin/python3 -I`,
refusing non-root helper copies when `EUID == 0`):

- Every directory step is opened strictly one path component at a time from a
  trusted `--anchor` using `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`,
  verifying `st_dev == anchor_dev`.
- Files are opened with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` (never
  following symlinks, never blocking on FIFOs, ignoring special files).
- Mutations operate directly on the pinned file descriptor (`os.fchown`,
  `os.fchmod`, `FS_IOC_GETFLAGS`/`FS_IOC_SETFLAGS` ioctl for `FS_IMMUTABLE_FL`,
  and batched `/proc/self/fd/<fd>` with `pass_fds` for `setfacl`).
- `write-immutable` rejects hardlinks (`st_nlink > 1`), verifies inode identity
  across writes, and re-locks `FS_IMMUTABLE_FL` in a `finally` block on error.

## Manifest trust, execution gates & continuous audit

- **Two-tier CLI & install trust gate (`lib/manifest-trust.sh`)**: every
  manifest-declared CLI handler, fallback, install/uninstall step, and
  `health_check` is verified to stay strictly inside its component root with
  zero `..` escapes, zero symlink components, and no world-writable bits. When
  running as `root`, install/uninstall/health hooks require strict `root`-only
  ownership (`mode & 0022 == 0`); interactive `sudo geodineum` CLI dispatch
  permits Tier-A (`root`) or clean Tier-B (`DEPLOY_USER`, e.g. `geodeploy`)
  handlers only when both component dir and script have zero group/world write
  (`mode & 0022 == 0`), refusing root-checkout drift, `www-data`, and `web_*`.
- **Optional Ed25519 manifest signing**: operators can sign `geodeploy.yaml`
  with `geodineum manifest sign <manifest> <ed25519-key>` and enforce
  verification across CLI dispatch, `service onboard`/`install`, and
  `auto.enabled` discovery by populating root-owned
  `/etc/geodineum/manifest-allowed-signers` (or setting
  `GEODINEUM_REQUIRE_SIGNED_MANIFEST=true`).
- **Offline & live auditing (`geodineum audit`)**: verifies manifest schemas,
  ACL namespace policy (`geodineum policy lint`), execution & signature trust,
  secret-in-argv hygiene, and (in `--live` mode) `safe-fs.py --dry-run` drift,
  group isolation allowlists, and live ValKey client ACLs.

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
