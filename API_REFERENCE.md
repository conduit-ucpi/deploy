# deploy reference

Describes `main` at commit `2ca5c08` (2026-12-22).

## What it is for

The standard deploy for Stabledrop containers. A reusable GitHub workflow ships one image over SSH to a box and starts it. A forced-command script on the box is the only thing the CI key can run. This repository is public and holds no secrets.

## What it owns

- How each container runs on a box: image repository, tag prefix, docker network(s), memory, extra `docker run` arguments. These live in `box/lanes/<lane>/<service>.conf`, not in the caller.
- The list of services that may be deployed in each lane (one conf per service).
- The format of `env-vars` / `env-secrets` entries and of the image reference.
- Rollback: the old container is kept until the new one is healthy.

## Interface

### Reusable workflow `.github/workflows/deploy.yml` (`on: workflow_call`)

Call it from a job, pinned by full 40-character commit SHA:
`uses: conduit-ucpi/deploy/.github/workflows/deploy.yml@<sha>` with `permissions: { contents: read, packages: read }`.

| Input | Required | Meaning |
|---|---|---|
| `environment` | yes | GitHub environment of the caller repository that the deploy job runs in |
| `image` | yes | Must match `^ghcr\.io/(conduit-ucpi|charliepank)/[a-z0-9._-]+(/[a-z0-9._-]+)?:([a-z0-9]+-)?([0-9a-f]{7,40})$`. The part after `:` is the tag sent to the box |
| `env-vars` | no | Container environment taken from the environment's variables, one entry per line |
| `env-secrets` | no | Container environment taken from the environment's secrets, one entry per line |

Secrets: same-account (conduit-ucpi) callers must pass `secrets: inherit`. Callers in another account pass `secrets: { DEPLOY_SSH_KEY: ${{ secrets.DEPLOY_SSH_KEY }} }` from a repository secret (declared optional secret `DEPLOY_SSH_KEY`).

Entry forms for `env-vars` and `env-secrets` (names must match `[A-Za-z_][A-Za-z0-9_]*`):

| Entry | Effect |
|---|---|
| `NAME` | required; the deploy fails before contacting the box if unset or empty |
| `NAME?` | optional; left out of the container when unset |
| `NAME=default` | `env-vars` only: the variable's value, or `default` when unset. Also how a literal is passed |
| `NAME=` | the value, or an empty value when unset (allowed for secrets too) |
| `# ...` | whole-line comment |

A multi-line value is accepted only if it is JSON; it is passed compacted to one line. Anything else multi-line fails.

The caller's environment must define:

| Name | Kind | Meaning |
|---|---|---|
| `VM_IP` | var | the box |
| `SERVICE_NAME` | var | container name; also the conf file name (`<SERVICE_NAME>.conf`) in the lane |
| `DEPLOY_HOST_KEY` | var | the box's pinned host key, `ssh-ed25519 AAAA...`, as printed by `box/install.sh` |
| `DEPLOY_SSH_KEY` | secret | the lane's private key |

The lane is not chosen by the caller. It is fixed per key in the box's `authorized_keys` line.

What the job does: checks the four settings and the image pattern; builds the env file in memory; loads the key into `ssh-agent`; connects as user `deploy` with the pinned host key; asks the box `arch`; `has-image`; if absent pulls the image for the box's platform on the runner and streams `docker save | gzip` to `load`; pipes the env file to `deploy`. Concurrency group `deploy-<environment>-<repository>`, not cancelled in progress. Timeout 30 minutes.

What a caller must provide:
1. A build job (with no `environment:`) that pushes a ghcr.io image tagged with the commit SHA (7 to 40 hex), optionally with a lowercase prefix such as `test-`, `cherry-` or `sha-`, and outputs the full reference.
2. A conf for its container in `box/lanes/<lane>/`, installed on the box by `box/install.sh`.
3. The environment variables and secret above on each GitHub environment it deploys with.
4. A deploy job as above. Git tag patterns are the caller's own: this repository defines none.

### Box script `box/stabledrop-deploy` (installed as `/usr/local/sbin/stabledrop-deploy`)

Run as `sudo stabledrop-deploy <lane>` by the forced command; the requested command arrives in `SSH_ORIGINAL_COMMAND` and is word-split only.

| Verb | Stdin | Result |
|---|---|---|
| `arch` | none | prints `dpkg --print-architecture` or `uname -m` |
| `has-image <service> <tag>` | none | exit 0 if `IMAGE_REPO:<tag>` is present, 1 if not, 2 if refused |
| `load <service> <tag>` | gzip of a `docker save` tarball | loads it only if the tarball names exactly `IMAGE_REPO:<tag>`; limit 6 GiB uncompressed |
| `deploy <service> <tag>` | env file, `NAME=value` lines, limit 65536 bytes | replaces the container; rolls back if unhealthy |

- `<service>` matches `^[a-z0-9][a-z0-9-]{0,62}$`; `<tag>` matches `^([a-z0-9]+-)?([0-9a-f]{7,40})$` and must equal the conf's `TAG_PREFIX` followed by the SHA. Lane matches `^[a-z0-9][a-z0-9-]{0,31}$`.
- Refusals exit 2 with a `refused: ...` line; a failed deploy exits 1.
- `deploy` stops the running container and renames it `<service>-previous`, then `docker create` with `--name <service> --network NETWORK --restart unless-stopped --memory MEMORY --env-file ...`, labels `me.stabledrop.deploy.sha` and `me.stabledrop.deploy.lane`, and `RUN_ARGS`; connects `EXTRA_NETWORKS`; starts it.
- Healthy means Docker health status `healthy` with restart count 0; with no HEALTHCHECK, running 20 seconds without a restart. Waits up to `HEALTH_TIMEOUT` seconds. On failure the previous container is renamed back and started.
- After success it keeps the `KEEP_IMAGES` newest images of `IMAGE_REPO` and removes older ones not in use.
- One deploy per service at a time (`flock`, waits up to 600 s). Every request is logged to syslog with tag `stabledrop-deploy`.
- Paths on the box: confs `/etc/stabledrop-deploy/<lane>/`, env files and locks `/run/stabledrop-deploy`, incoming tarballs `/var/lib/stabledrop-deploy/incoming`.

### Conf format `box/lanes/<lane>/<service>.conf`

A bash file sourced as root. It must be root-owned and not group or world writable.

| Setting | Required | Default | Meaning |
|---|---|---|---|
| `IMAGE_REPO` | yes | | e.g. `ghcr.io/conduit-ucpi/<repo>` |
| `NETWORK` | yes | | docker network (`webnet` for cherry and box2, `testnet` for test, `bridge` for alloy) |
| `MEMORY` | yes | | `docker --memory` value |
| `TAG_PREFIX` | no | empty | empty or like `test-`; only tags with exactly this prefix run |
| `HEALTH_TIMEOUT` | no | `240` | seconds |
| `KEEP_IMAGES` | no | `3` | 1 to 99 |
| `RUN_ARGS` | no | `()` | bash array of extra `docker create` arguments (ports, volumes) |
| `EXTRA_NETWORKS` | no | `()` | bash array of more networks to join (only caddy uses it) |

### `box/install.sh <lane> [public-key-file]`

Run as root on the box from a checkout. Installs the script, replaces `/etc/stabledrop-deploy/<lane>/` with the repository's confs, creates the docker networks the confs name, creates the `deploy` user (not in the docker group), writes `/etc/sudoers.d/stabledrop-deploy` and a `restrict,command=...` line in `/home/deploy/.ssh/authorized_keys`, and prints the host key. Without a key file it keeps the lane's existing key. The key must be `ssh-ed25519`.

### Lanes and services (conf file name = `SERVICE_NAME`)

| Lane | Services |
|---|---|
| `test` (network `testnet`) | `ap2service`, `chainservice`, `communitiesservice`, `contractservice`, `disputeservice`, `emailservice`, `fanoutchainservice`, `fanoutservice` (image `contractfanoutservice`), `resultservice`, `sanctionservice` (volume `sanctionservice-lists`), `userservice` (image `web3userservice`), `webapp-test` (`TAG_PREFIX=test-`), `whitelabel-demo-test`, `whitelabelservice` |
| `cherry` (network `webnet`) | the same services with a `-prod` suffix (`ap2service-prod` ... `whitelabelservice-prod`, `webapp-prod` with `TAG_PREFIX=cherry-`, `sanctionservice-prod` with volume `sanctionservice-prod-lists`), plus `caddy` (image `ghcr.io/conduit-ucpi/caddy/caddy`, `TAG_PREFIX=sha-`, ports 80/443, also on `testnet`) and `alloy` (image `logshipper`, network `bridge`, read-only Docker socket). No whitelabel-demo |
| `box2` (network `webnet`) | `alloy`, `caddy-nogascost` (image `ghcr.io/charliepank/caddynogascost`, ports 80/443), `gas-payer-service` (image `ghcr.io/charliepank/gas-payer-service`, read-only config mount), `whitelabel-demo` |

### Callers found in sibling repositories

All pin a commit of this workflow. Environment chosen from the git tag:

| Repository | Environment expression (summary) |
|---|---|
| ap2service, contractfanoutservice, resultservice, whitelabelservice, fanOutChainService | tag starts `v` -> `production`; ref contains `cherry` -> `cherry`; else `test` |
| contractservice, web3userservice, webapp, chainservice, sanctionservice | tag starts `v` -> `production`; starts `cherry` -> `cherry`; else `test` |
| disputeservice, communitiesservice | tag starts `v` or ref contains `cherry` -> `cherry`; else `test` |
| emailservice | tag starts `cherry-v` -> `production`; else `test` |
| whitelabel-demo | tag starts `cherry` -> `cherry`; else `test` |
| caddy | `cherry*` tags only -> `cherry` |
| gas-payer-service (other account) | `cherry*` tags only -> `cherry` |
| caddyNoGasCost (other account) | `v*` tags -> `production` |
| logshipper | `v*` tags -> matrix of `production` and `box2` |

Not callers: contracts, blockchain-relay-utility, medusa-payment-plugin. Callers pin different commits; several pin commits older than the current tip.

## Served OpenAPI

none

## What it calls

- The box over SSH (user `deploy`, address from `vars.VM_IP`).
- ghcr.io from the runner (`docker login` with `github.token`, `docker pull`). The box never pulls.
- Docker on the box.

## Configuration

- Caller environment: `VM_IP`, `SERVICE_NAME`, `DEPLOY_HOST_KEY` (vars); `DEPLOY_SSH_KEY` (secret); plus whatever names the caller lists in `env-vars` / `env-secrets`.
- Box: conf settings listed above. Script constants: `MAX_ENV_BYTES`, `MAX_IMAGE_BYTES`, `CONF_ROOT`, `WORK_DIR`, `INCOMING_DIR`.

## Release

No build, image or tag. A change to the workflow takes effect when a caller moves its pinned SHA. A change to `box/stabledrop-deploy` or a conf takes effect when `box/install.sh <lane>` is re-run on the box. `.github/workflows/lint.yml` runs on push to `main` and on pull requests.
