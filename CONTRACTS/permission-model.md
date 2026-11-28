# Permission model

The permission model (ownership, group access classes, the credential model and
the threat model) is documented in [SECURITY.md](../SECURITY.md). The paths and
modes below are what `lib/geodeploy.sh` (`geodeploy_fix_config_perms`,
`geodeploy_fix_all_credentials`) asserts on every pass.

| Path | Owner:group | Mode | Read by |
|---|---|---|---|
| `/etc/geodineum` | `root:geodineum` | `0751` | traversal by all |
| `/etc/geodineum/bootstrap.env` | `root:geodineum-bootstrap` | `0640` | daemon, PHP |
| `/etc/geodineum/components` | `gnode:geodineum-bootstrap` | `0750` | members of `geodineum-bootstrap` |
| `/etc/geodineum/components/**` files | `gnode:geodineum` | `0640` | members of `geodineum` |
| `/etc/geodineum/credentials` | `root:geodineum-creds` | `0751` | listing needs the group |
| `/etc/geodineum/credentials/valkey*.password` (daemon, admin) | `gnode:gnode` | `0600` | the daemon |
| COMMS credentials | `root:geodineum-comms` | `0640` | COMMS |
| `valkey_client_<id>.password` | per its `.owner` sidecar (`root:<group>`) | `0640` | that identity's group |
| `/etc/geodineum/dashboard` | `root:geodineum-dash` | `0750` | dashboard readers |
| `/etc/geodineum/sites` | `gnode:www-data` | `0750` | daemon writes, PHP reads |
| `/etc/geodineum/services` | `gnode:gnode` | `0750` | the daemon |
| shared source | group `geodineum-code` | | the web user and in-process consumers |
