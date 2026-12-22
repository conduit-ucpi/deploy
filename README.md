# deploy

The one way Stabledrop services are deployed to their boxes.

- `.github/workflows/deploy.yml` is a reusable workflow every service repo calls, **pinned by full commit SHA**.
- `box/stabledrop-deploy` is the only program a CI deploy key may run on a box.
- `box/lanes/<lane>/<service>.conf` say which services exist in each lane and how they run.

This repo is public on purpose: webapp and contracts are public, and GitHub only lets public repos call public reusable workflows. It holds no secrets, and its safety does not depend on anyone not reading it.

## What it guarantees

| Before | Now |
|---|---|
| The deploy user had a shell and the docker group, which made it root | The `deploy` user's key runs only `sudo stabledrop-deploy <lane>`. That script has four verbs (`arch`, `has-image`, `load`, `deploy`). It has no shell, no port forwarding and no PTY, and the user is not in the docker group. |
| Secrets passed as `docker run -e KEY=value`, visible in `ps` | Secrets go into an env file piped over SSH stdin, written 0600 to tmpfs by root, passed with `--env-file`, then shredded on every exit path |
| Deploy scripts with keys left in `/tmp` on the box | Nothing is written on the box except the shredded env file and an image tarball, which is deleted after load |
| SSH key written to `~/.ssh/deploy_key` on the runner | The key lives in `ssh-agent` only |
| `${{ secrets.X }}` pasted into shell text | Values reach the script only through `env:` and are read by `jq`. None is ever an argument or shell text. |
| `ssh-keyscan`, which trusts whatever answers on that address | Host key pinned in `vars.DEPLOY_HOST_KEY` |
| The caller chose network, ports, volumes and image | The box's root-owned `.conf` decides. The caller picks only the service and commit, and the image must be named `IMAGE_REPO:<sha>` |
| A bad release took the service down | The old container is kept until the new one is healthy, and swapped back if it isn't |
| One key reached everything on the box | One key per lane: a test key cannot touch cherry services, even on a shared box |

What a stolen deploy key can still do: replace a configured service's container with an image of its choosing under that service's name, with that service's network and memory. It cannot run anything else on the box. Next step: verify GitHub build attestations on the box before `load`.

## Using it from a service repo

```yaml
jobs:
  build:            # no `environment:`: the build never has deploy secrets in reach
    outputs:
      image: ${{ steps.meta.outputs.image }}   # ghcr.io/conduit-ucpi/<repo>:<short sha>
    ...
  deploy:
    needs: build
    uses: conduit-ucpi/deploy/.github/workflows/deploy.yml@<40-char sha>
    permissions: { contents: read, packages: read }
    secrets: inherit
    with:
      environment: ${{ startsWith(github.ref, 'refs/tags/cherry') && 'cherry' || 'test' }}
      image: ${{ needs.build.outputs.image }}
      env-vars: |
        # required:
        LOG_LEVEL
        # optional, left out when unset:
        SOME_FLAG?
        # default when unset (also how to pass a literal):
        MODE=review
        # empty when unset, exactly as `-e NAME=${{ vars.NAME }}` used to pass it:
        COOKIE_DOMAIN=
      env-secrets: |
        SOME_API_KEY
        OPTIONAL_KEY?
        MAYBE_EMPTY_KEY=
```

`secrets: inherit` is required. Without it the deploy job sees none of the environment's secrets, even though it runs in that environment. It also passes the repo's own secrets, which is why the pin must be a full commit SHA.

A repo in **another GitHub account** (charliepank/gas-payer-service, charliepank/caddyNoGasCost) gets no secrets from `secrets: inherit` at all, environment or repository. Those repos keep the lane key as a **repository** secret `DEPLOY_SSH_KEY` and pass it explicitly with `secrets: { DEPLOY_SSH_KEY: ${{ secrets.DEPLOY_SSH_KEY }} }`. They need no other secrets. A repository secret is not bound to tags the way an environment secret is, which is acceptable only because nobody but the owner can push to those repos. Lines starting with `#` are comments; a `#` anywhere else is part of the entry.

Each environment needs:

| Name | Kind | Value |
|---|---|---|
| `VM_IP` | var | the box |
| `SERVICE_NAME` | var | the container name; also the `.conf` file name on the box |
| `DEPLOY_HOST_KEY` | var | `ssh-ed25519 AAAA...`, as printed by `install.sh` |
| `DEPLOY_SSH_KEY` | secret | that lane's private key |

## Putting a lane on a box

Each lane (`test`, `cherry`) gets its own key. On a machine you trust:

```sh
ssh-keygen -t ed25519 -N '' -C stabledrop-deploy-test -f deploy_test
gh secret set DEPLOY_SSH_KEY --env test --repo conduit-ucpi/<repo> < deploy_test   # repeat per repo in the lane
```

Lanes are box-side names. `test` and `cherry` are installed on the main box; `box2` (84.32.22.93) is installed only on the second box, with the cherry key, so there that key can run only what is in `box/lanes/box2/`.

On the box, as root, from a checkout of this repo at the commit you're installing:

```sh
sudo box/install.sh test /path/to/deploy_test.pub
```

This installs the script, writes `/etc/stabledrop-deploy/test/*.conf` from `box/lanes/test/`, and creates the `deploy` user without docker group membership. It also writes a sudoers rule that allows exactly `stabledrop-deploy <lane>`, and an `authorized_keys` line owned by root. Last, it prints the box's host key: set that as `DEPLOY_HOST_KEY`, then shred the private key file.

It is idempotent. After changing a `.conf`, re-run it with just the lane (`sudo box/install.sh test`): the lane's key is kept. Pass a new public key to rotate. It needs `jq`, which it installs if missing. If sshd has an `AllowUsers` list, add `deploy` to it, as the script warns.

`install.sh` does **not** touch `gituser`. Once every service in a lane deploys through this:

1. Remove the old CI key's line from `~gituser/.ssh/authorized_keys`, and only that line. `gituser` is the admins' own account and keeps its access; what ends is CI logging in as it. Compare fingerprints (`ssh-keygen -lf`) first, so you don't remove your own key.
2. Delete `~gituser/.docker/config.json`. The old workflows logged in to ghcr on the box and left a token there.
3. Delete `/tmp/docker_run.sh` and `/tmp/deploy_commands.sh`. They contain the chainservice, fanOutChainService and sanctionservice secrets.
4. Delete the `SSH_PRIVATE_KEY` secret from each repo, and rotate every secret that was ever in those files or in `ps`.

Every request is logged to syslog with tag `stabledrop-deploy`, including the client IP, verb, service and sha.

## Adding a service

1. Add `box/lanes/<lane>/<SERVICE_NAME>.conf`:

   ```sh
   IMAGE_REPO=ghcr.io/conduit-ucpi/<repo>
   NETWORK=webnet                # the lane's own docker network: webnet (cherry), testnet (test)
   MEMORY=512m
   # optional:
   # TAG_PREFIX=test-              # images built per environment (webapp): only test-<sha> runs here
   # KEEP_IMAGES=3                 # newest images of IMAGE_REPO kept on the box; older ones are removed
   # HEALTH_TIMEOUT=240            # seconds to become healthy (or, with no HEALTHCHECK, stay up 20s)
   # RUN_ARGS=(-p 80:80 -v caddy_data:/data)
   # EXTRA_NETWORKS=(testnet)      # more networks to join before starting. Only caddy, which serves both lanes
   ```

   Test and production containers are on separate networks and cannot reach each other. A service's URLs for the others must therefore name containers of its own lane.

2. Re-run `install.sh` for that lane on the box. It creates any docker network the lane's confs name that the box does not have.
3. Move the repo's workflow to the `deploy:` job above, and set `DEPLOY_HOST_KEY` and `DEPLOY_SSH_KEY` on its environments.

## Changing this repo

Every service pins a commit, so a change here does nothing until each repo moves its pin. Box script changes need `install.sh` re-run on the boxes. Keep the two compatible: the workflow speaks only the four verbs.
