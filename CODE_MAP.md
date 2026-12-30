# deploy code map

Describes `main` at commit `2ca5c08` (2026-12-22).

## Layout

- `.github/workflows/deploy.yml`: the reusable deploy workflow (one job, one bash step).
- `.github/workflows/lint.yml`: shellcheck and conf syntax check.
- `box/stabledrop-deploy`: the forced-command script that runs on a box.
- `box/install.sh`: installs or refreshes one lane on a box.
- `box/lanes/test/`, `box/lanes/cherry/`, `box/lanes/box2/`: one `.conf` per container per lane.

## Shared building blocks

Workflow step (`.github/workflows/deploy.yml`):
- `build_env` / `lookup`: turn `env-vars` and `env-secrets` entries into `NAME=value` lines, reading values with `jq` from `toJSON(vars)` / `toJSON(secrets)`. Extend here for a new entry form.
- `box`: runs one verb on the box over SSH with the pinned host key.
- `retry <attempts> <cmd>`: retry with a growing delay.

Box script (`box/stabledrop-deploy`):
- `load_service`: validates service and tag, sources the conf, checks ownership and mode, sets `IMAGE`. Every verb except `arch` starts with it.
- `cmd_arch`, `cmd_has_image`, `cmd_load`, `cmd_deploy`: the four verbs.
- `wait_healthy`: health wait used by `cmd_deploy`.
- `prune_images`: keeps the newest `KEEP_IMAGES` images.
- `log` / `die`: syslog plus stderr; `die` exits 2.

## Where to extend

- Add a service: add `box/lanes/<lane>/<SERVICE_NAME>.conf` (copy `box/lanes/test/resultservice.conf` or `box/lanes/cherry/resultservice-prod.conf`), re-run `box/install.sh <lane>` on the box, then add the deploy job to the service's workflow.
- A container that needs ports or volumes: `RUN_ARGS`, as in `box/lanes/cherry/caddy.conf` and `box/lanes/test/sanctionservice.conf`.
- An image built per environment: `TAG_PREFIX`, as in `box/lanes/test/webapp-test.conf`.
- A container on two networks: `EXTRA_NETWORKS`, as in `box/lanes/cherry/caddy.conf`.
- A new box: a new lane directory, as `box/lanes/box2/`.
- A new verb must be added to both the `case $VERB` in `box/stabledrop-deploy` and the workflow step; the workflow speaks only the four verbs.

## Tests

No automated tests of behaviour. `lint.yml` runs:
- `/usr/bin/shellcheck -s bash box/stabledrop-deploy box/install.sh` (shellcheck pinned to 0.9.0)
- `for f in box/lanes/*/*.conf; do bash -n "$f"; done`

The workflow file itself is not linted.

## Known duplicates

- `box/lanes/box2/alloy.conf` and `box/lanes/cherry/alloy.conf` are identical.
- Each service has near-identical confs in `box/lanes/test/` and `box/lanes/cherry/`, differing in name, `NETWORK` and (webapp) `TAG_PREFIX`.
- The service-name and tag patterns are written in both `.github/workflows/deploy.yml` and `box/stabledrop-deploy`.
- `box/install.sh` refers to an `INSTALL.md` that is not in the repository.
