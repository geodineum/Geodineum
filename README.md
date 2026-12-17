<p align="center">
  <a href="https://geodineum.com">
    <img src="https://geodineum.com/wp-content/uploads/2026/07/logo_geodineum_launch.png" alt="Geodineum" width="128">
  </a>
</p>

# Geodineum

The installer and orchestrator for a ValKey-backed multi-service ecosystem: a
Linux host runs one or more services, and each service declares its own wiring
(install, config, logging, CLI, backup, and data routing) in a single manifest.

Built by **Niels Erik Toren** · shell installer + `geodineum` CLI + manifest contract

---

## What it is

Geodineum installs and wires an ecosystem of services around a shared ValKey
backend. A service author writes their binary and one `geodeploy.yaml`; the
orchestrator reads the manifest and handles everything else: deploy, ValKey ACL
grants, systemd, logging, CLI dispatch, and backup hints. Complexity is opt-in: a
manifest that omits a section gets the convention default.

This repository is the canonical installer, the `geodineum` operator CLI, and the
manifest contract. The components that plug into it (`gNode`, `gNode-Client`,
`gNode-ClientRS`, `gCore`, `gTemplate`, `gCube`, `Geodineum-COMMS`,
`Geodineum-BAK`) each live in their own repository and ship their own manifest.

## Public build surface

What you build against is the **`geodeploy.yaml` manifest**: one file declaring a
service's identity, deploy, install/uninstall, logging, config, data
(streams/keys/channels, composed into ValKey ACL grants), backup, and CLI verbs.
Its schema is the source of truth:
**`schemas/geodeploy-manifest.schema.yaml`** (JSON Schema), and
`geodineum validate` checks any manifest against it. The reference service that
exercises every section is **`services/hello-world/`**.

The other surface is the **`geodineum` CLI**: install/uninstall, per-service
lifecycle, site and config management, schema validation, and constellation
membership. Each installed component contributes its own manifest-declared verbs,
discovered automatically. Adding one is a `cli:` entry plus a handler script, no
recompile. Run `geodineum --help` for the resolved command set.

**Internal**: `install.sh`, `uninstall.sh`, and the shared helper libraries under
`lib/` are implementation and may change.

## Capabilities

- **Idempotent phased install**: a single `install.sh` runs the ecosystem
  install end to end; re-running converges rather than duplicating.
- **Manifest-driven deploy & auto-discovery**: pulls core repos, site-local
  checkouts, and any checkout declaring `auto.enabled: true` in its
  `geodeploy.yaml`, applies trigger actions (chmod, opcache-clear, build,
  restart), and enforces optional commit pinning & Ed25519 signatures.
- **Kernel-enforced FD-relative permission convergence (`lib/safe-fs.py`)**:
  every privileged permission, ACL, and immutable `.htaccess` sweep walks
  component-by-component via `O_NOFOLLOW | O_DIRECTORY` `openat()` and mutates
  only pinned file descriptors (`fchown`, `fchmod`, `FS_IOC_SETFLAGS` ioctl,
  `/proc/self/fd` `setfacl`), eliminating root-walks-untrusted-tree TOCTOU
  symlink/hardlink races.
- **Composed ValKey ACLs & offline policy linter (`geodineum policy lint`)**: a
  service's declared `data.consumes` / `data.produces` become least-privilege
  ACL grants with automatic `%R~` read-only downgrades; `policy lint` validates
  any manifest offline (with `--json` output for CI) and blocks ACL token
  injection, prefix smuggling, and malformed YAML.
- **Transactional service lifecycle (`geodineum service onboard`)**: validates
  schema, execution/signature trust, and ACL namespace policy before running
  locked install steps, NX-seeding `config.defaults` into ValKey (never
  overwriting existing operator overrides), running `health_check`, and
  publishing to the registry — with optional `--rollback-on-fail`.
- **Manifest-to-live-state auditor (`geodineum audit`)**: verifies schema
  compliance, ACL policy, CLI/install execution trust boundaries, optional
  Ed25519 manifest signatures (`geodeploy.yaml.sig`), static secret-in-argv
  hygiene, and (in `--live` mode) filesystem drift, group isolation, and live
  ValKey ACLs.
- **Auto-discovered, trust-gated CLI**: component verbs are dispatched straight
  from their manifests with path-containment, non-symlink, and root-ownership
  checks; no central registration or recompile.
- **Multi-node constellations**: several nodes share one ValKey brain over a
  private WireGuard VPN, ValKey never touching the public internet. Every node
  gets a unique node id: the wizard prompts for one on a constellation join, and
  flag-driven joins default it to the host's name, so a worker never collides
  with the master's identity.
- **Signed extensions, your choice**: official gNode extensions are signed with
  the project's Ed25519 author key and verified against a rotatable
  `AUTHOR_KEYSET` embedded in the daemon, with optional post-quantum ML-DSA-65
  co-signatures (`extension.pq.sig`, enforced when `GNODE_EXT_REQUIRE_PQ=1`).
  Operators decide the policy with `GNODE_SIGNED_EXT_ONLY=1` (loads only
  officially-signed extensions, the installer's default); leave it off to run
  your own unsigned extensions during development or self-hosting.

## Contract

The manifest contract is **`schemas/geodeploy-manifest.schema.yaml`**.
Cross-component contracts, the permission model, and this ecosystem's README
standard live in **[`CONTRACTS/`](CONTRACTS/)**; each component repository ships
its own `CONTRACT.md`. Multi-node deployment is walked through in
**[`docs/MULTI_NODE_DEPLOYMENT.md`](docs/MULTI_NODE_DEPLOYMENT.md)**.

## Onboard a service

Read **[`CONTRACTS/SERVICE_ONBOARDING.md`](CONTRACTS/SERVICE_ONBOARDING.md)**: one
document from registration to proof, for a website, an app, a daemon or a service
composed from ones already registered. Its twin
**[`SERVICE_ONBOARDING.scn.md`](CONTRACTS/SERVICE_ONBOARDING.scn.md)** carries the
same rules in compressed form, for agents. The entry point is
`sudo geodineum register`; it writes the service's place in the mesh (identity,
grants, reach) to `.geodineum/gnode_services.yaml`. A component the orchestrator
deploys also carries a `geodeploy.yaml`.

## Quick start

Clone to `/opt/geodineum/Geodineum/` and run the installer:

```sh
sudo ./install.sh
```

Then exercise the manifest-driven surface: install the bundled reference service,
call a component verb, and inspect the registry:

```sh
sudo geodineum service onboard services/hello-world/geodeploy.yaml
geodineum policy lint --json geodeploy.yaml services/hello-world/geodeploy.yaml
geodineum audit --offline --root .
geodineum validate --all         # every geodeploy.yaml checked against the schema
```

Authoring your own service is one `geodeploy.yaml` plus a few idempotent shell
steps. Copy `services/hello-world/`, validate it with `geodineum validate`,
lint its ACLs with `geodineum policy lint`, and onboard it with
`sudo geodineum service onboard`.

## Limits worth knowing

- **Multi-node replica tier is experimental**: web, full and compute nodes are
  supported; a local read/write-split ValKey replica is not.
- **Backup is wholesale, not per-service**: the RDB snapshot covers everything;
  per-service `backup.*` entries are introspective hints, not selective backups.
- **Validated on a fresh Ubuntu 22.04 host**: the full install → uninstall →
  reinstall cycle is exercised there; other distributions are untested.

## Collaborate

Contributions are welcome. Open an issue describing the problem before the
pull request.

- Fork, branch, and open a pull request against `main`; we review every PR.
- Changes to a wire contract can be proposed, but expect intense scrutiny. Any
  accepted change must update **both** `CONTRACT.md` and `CONTRACT.scn.md` in
  the same commit.
- A change to a signed extension must be re-signed in the same commit; only
  maintainers hold the author key, so extension PRs land unsigned and are
  signed on merge.

## Author & support

Built by **Niels Erik Toren**.

If you want to support the work:

| Currency | Address |
|---|---|
| Bitcoin (BTC) | `bc1qwf78fjgapt2gcts4mwf3gnfkclvqgtlg4gpu4d` |
| Ethereum (ETH) | `0xf38b517Dd2005d93E0BDc1e9807665074c5eC731` / `nierto.eth` |
| Monero (XMR) | `8BPaSoq1pEJH4LgbGNQ92kFJA3oi2frE4igHvdP9Lz2giwhFo2VnNvGT8XABYasjtoVY2Qb3LVHv6CP3qwcJ8UnyRtjWRZ5` |

## Disclaimer

This software is provided **"as is"**, without warranty of any kind, express or
implied. Use of this software is entirely at your own risk. In no event shall the
author or contributors be held liable for any damages arising from the use or
inability to use this software.

## License

Licensed under either of

* [Apache License, Version 2.0](LICENSE-APACHE)
* [MIT License](LICENSE-MIT)

at your option.
