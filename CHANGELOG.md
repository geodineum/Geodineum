# Changelog

All notable changes to this project are documented here. The format follows Keep a Changelog.

## [0.2.0] — unreleased

### Breaking: the one topology

- The installer declares components by name on the one topology; the manifest `gnode:` block and a constellation-aware ACL policy replace the old registration.
- A new constellation asks for its name at install; an existing host keeps its own.
- Cross-site discovery is GNODE_TOPO_QUERY on the constellation key; GNODE_TENANT_DISCOVER is retired.
- Generic probe-gated heartbeat wrapper with units; the http probe accepts `http:<url>` and bare URLs.
- Registration recipes rewritten for the one topology.


### Removed

- `install.sh --constellation` and `--theme-path`, which had no effect; `uninstall.sh --commit` and `--force`, which did nothing.
- `components.yaml`, which nothing read; the unused config, geodeploy and site templates.
- The CLI's notices for renamed commands.

### Changed

- COMMS gets a narrower ValKey grant: no command streams, no conversation or inference keys.
- The account watch ignores WireGuard's per-boot ports, keeps its digest on the node, and needs `--alert-site`.
- One permission model (`SECURITY.md`) and one CLI reference (`README_CLI.md`).

### Fixed

- A failed install removes the repositories it cloned.

## [0.1.4] — 2026-08-26

### Changed

- `geodineum --version` reports the release.

### Fixed

- The visitors verb no longer reads an authentication error as a site name.
- Every client keeps its `&<site>:events:invalidate` channel grant.

## [0.1.3] — 2026-08-13

### Added

- `geodineum credential add`, the `visitors` verb with a generalized cookieless beacon, and the `mail records` verb with the mail-stack setup script.
- Service-taxonomy onboarding: interview, requirement matrix and one manifest schema.

### Fixed

- Registry probe authentication, the `credentials/` subdirectory, and the symlink log message.

## [0.1.2] — 2026-08-01

### Added

- `CONTRACTS/`: node onboarding, service onboarding, access grants and heartbeat contracts, with agent twins.
- A service-manifest policy and schema.

### Changed

- Node identity is the short hostname, never a role.
- COMMS gets a least-privilege ValKey grant, including its heartbeat write.
- The deploy permission pass names what drifted, asserts only that, and asserts the COMMS signing keys at their real locations.

### Fixed

- A component can read its own environment file; an unreadable one no longer looks absent.
- `harden_wp` path exclusions with a trailing slash.

## [0.1.1] — 2026-07-24

### Added

- `geodineum node expose`: guided exposure of a node's work classes.
- The `compute` install tier, for a node that never faces the internet.

### Changed

- The daemon-tier ACL is defined once; per-node identity arrives with the join bundle.
- The daemon tier is denied `FUNCTION FLUSH` and `FUNCTION RESTORE`.

### Fixed

- The node's receipt signing key is exempt from the group-read sweep.

## [0.1.0] — 2026-07-14

First public release of the Chapter 1 installer.
