# ci-cd: self-hosted GitHub Actions runners in Docker

Ephemeral, self-hosted GitHub Actions runners for the org's private
repositories, packaged so one `docker compose up` works on a laptop (Docker
Desktop, Apple silicon) and on a Linux VPS (x86_64). [GARM](https://github.com/cloudbase/garm)
(GitHub Actions Runner Manager) talks to GitHub and decides when a runner is
needed; [garm-provider-docker](https://github.com/TzuH-Hsu/garm-provider-docker)
turns each request into a throwaway runner container with its own Docker
daemon, so the org's existing workflows (`docker/build-push-action`,
`services:` containers, `sudo`) run unchanged. The alternatives were ruled out
by the hosts we have: GARM with its Incus/LXD provider needs a Linux host,
actions-runner-controller needs a Kubernetes cluster, and Fireactions needs
KVM. This combination needs only a Docker daemon.

## How it works

GitHub never connects to this machine. GARM registers a **runner scale set**
with GitHub and long-polls it for queued jobs, so no inbound port, webhook or
public hostname is needed. When a job is queued, GARM asks the provider for a
runner; the provider creates a private bridge network, a runner container
(Ubuntu 24.04, unprivileged `runner` user with passwordless `sudo`) and a
privileged Docker-in-Docker sidecar that shares the runner's network namespace,
then streams a just-in-time registration config into the runner over an
in-memory tmpfs. The runner takes exactly one job, and everything created for
it is removed afterwards. GARM, the provider binary and `garm-cli` all live in
one container that holds the host's Docker socket; nothing else does.

```
GitHub  <-- long-poll --  GARM (container, :9997 on loopback)
                             |  exec
                          garm-provider-docker  -- /var/run/docker.sock -->  host Docker
                                                                              per job: network + runner + DinD sidecar
```

## Quick start (macOS, Docker Desktop)

Prerequisites: Docker Desktop (Compose v2, Buildx), `jq`, `openssl`
(preinstalled). GitHub credentials: see [docs/github-app.md](docs/github-app.md),
or a PAT for the first scratch run ([docs/first-run.md](docs/first-run.md)).

```sh
git clone <this repository> && cd ci-cd
scripts/init.sh                      # config files, random secrets, pinned image digests
$EDITOR .env                         # GitHub App or PAT, org or repo
docker compose up -d --build         # GARM + provider, healthy in ~15 s
scripts/bootstrap.sh                 # admin user, controller URLs, credentials, scale set
scripts/status.sh                    # scale sets, runners, events, provider containers
```

Then in a workflow: `runs-on: pellar-linux`. Open http://127.0.0.1:9997/ui/
for GARM's web UI (admin user and password are in `.env`).

## Quick start (Linux VPS)

Same five commands on Ubuntu 24.04 with Docker Engine; the images are
multi-arch and `bootstrap.sh` picks `amd64` from the daemon. Sizing, remote
access to the UI, backups and updates: [docs/vps.md](docs/vps.md).

## Switching a workflow

```yaml
jobs:
  build:
    runs-on: pellar-linux            # was: ubuntu-latest
```

or, switchable per repository/org through an Actions variable (**verify on the
first live run** that GitHub accepts the expression):

```yaml
    runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

`ubuntu-latest` is never matched by a self-hosted runner. Details, the three
job patterns and what differs from hosted runners: [docs/workflows.md](docs/workflows.md).
A ready-made smoke test: [examples/smoke-test.yml](examples/smoke-test.yml).

## What works and what does not

Works: `docker/setup-buildx-action` + `docker/build-push-action` with
`cache-from/cache-to: type=gha`; `services:` containers with health checks
reachable on `localhost`; `container:` jobs; `sudo`; `setup-node`,
`setup-java`, `setup-terraform`, AWS CLI/ECR; per-repository toolcache and pnpm
store that persist across jobs.

Does not: macOS or Windows jobs; public repositories and fork pull requests
(a privileged Docker daemon per job means **trusted code only**, see
[docs/security.md](docs/security.md)); x86_64-only artefacts on the arm64
laptop without emulation.

## Resource sizing

| Component                    | CPU         | Memory          |
|------------------------------|-------------|-----------------|
| GARM container               | negligible  | ~100 MiB        |
| One runner + DinD sidecar    | 2 vCPU      | 3 to 4 GiB      |

Docker Desktop's default VM (8 CPU, ~8 GiB) runs `GARM_MAX_RUNNERS=2`
comfortably alongside normal work; raise the VM memory before raising
`GARM_MAX_RUNNERS`. Hard caps per container can be set in
`garm/garm-provider-docker.toml` (`[resources]`). Each job also takes one
subnet from Docker's address pool.

## Scripts

| Script                  | Purpose                                                                                   |
|-------------------------|-------------------------------------------------------------------------------------------|
| `scripts/init.sh`       | Create `garm/config.toml`, `garm/garm-provider-docker.toml`, `.env`; pin digests. `--repin` refreshes the pins. |
| `scripts/bootstrap.sh`  | Idempotent GARM setup from `.env`: admin, controller URLs, credentials, org/repo, scale set. |
| `scripts/garm-cli`      | `garm-cli` inside the container (no macOS build exists). `scripts/garm-cli --help`.        |
| `scripts/status.sh`     | Scale sets, runners, last instance events, provider-owned containers/networks/volumes.      |
| `scripts/teardown.sh`   | Runners, scale set, org/repo, credentials, `compose down`. `--purge` also removes volumes.  |

All scripts are bash, run on macOS and Linux, need `docker` and `jq`.

## Troubleshooting

- **Runner stuck in `pending` or `installing`.** `scripts/garm-cli runner show <name>`
  lists the instance events; `scripts/garm-cli debug-log` streams GARM's log;
  `docker logs <runner container>` shows the runner's own output. Common
  causes: the runner image could not be pulled (first pull is ~1.5 GB),
  GitHub unreachable from the container, or the provider's status report did
  not arrive (`installing` for more than 90 s). GARM's bootstrap timeout
  (20 min) eventually reaps it; to remove it now:
  `scripts/garm-cli runner delete --force-remove-runner <name>`.
- **Job queued, no runner created.** `scripts/garm-cli scaleset list` shows
  the scale set enabled? `max-runners` reached? GARM logs mention
  `401`/`403`: the credentials lack *Self-hosted runners: Read & write* or the
  App is not installed on the org. The runner group's repository access may
  exclude the repository (docs/security.md).
- **`bootstrap.sh` timed out waiting for health.** `docker compose logs garm`.
  A TOML error in `garm/config.toml` or `garm-provider-docker.toml` stops GARM
  at startup; `scripts/init.sh --repin` rewrites the image lines.
- **`could not find an available, non-overlapping IPv4 address pool`.** The
  Docker address pool is exhausted: leftover networks from crashed jobs
  (`docker network ls --filter label=garm.docker/managed=true`, the provider's
  orphan sweep removes them within minutes, or `scripts/teardown.sh`), or
  widen `default-address-pools` in Docker's daemon settings.
- **Docker Desktop restarted or the laptop slept.** GARM comes back on its own
  (`restart: unless-stopped`); runners that were running are gone and their job
  fails on GitHub; the orphan sweep cleans the containers; GitHub re-queues
  nothing, re-run the job.
- **`garm-cli` says it is not logged in.** The admin token lives in the
  `garm_garm-cli` volume; re-run `scripts/bootstrap.sh`, which re-attaches the
  profile (or `scripts/garm-cli profile login -u admin -p ...`).

## Versions

| Component                 | Version  | Released    | Pinned how                                        |
|---------------------------|----------|-------------|---------------------------------------------------|
| GARM                      | v0.2.1   | 2026-05-08  | tag in `garm/Dockerfile`                          |
| garm-provider-docker      | v0.2.8   | 2026-11-03  | tag in `garm/Dockerfile` (binary copied from image) |
| Runner image `garm-runner-noble` (Ubuntu 24.04) | v0.2.8 | 2026-11-03 | tag + index digest, written by `scripts/init.sh` |
| DinD sidecar `docker:dind` | 29.x    | rolling     | index digest, written by `scripts/init.sh`        |

Notes on these versions, verified here on 2026-11-06 on Docker Desktop
28.0.4 / arm64:

- The provider must be registered with `interface_version = "v0.1.0"` on GARM
  v0.2.1 (a GARM bug in its v0.1.1 wrapper, fixed upstream but unreleased).
- The GARM container must run with an init process (`init: true`), or every
  runner leaves a zombie status-watcher process.
- The provider's upstream end-to-end tests ran on amd64 Linux; arm64 and
  Docker Desktop were untested upstream. Here, the provider binary, config
  loading, `extra_specs` validation and the runner image (`sudo`, Docker CLI,
  runner binary) were verified on arm64; the first job is an operator step
  ([docs/first-run.md](docs/first-run.md)).

### Upgrading

- GARM or provider: bump the tag in `garm/Dockerfile`, read both changelogs
  (when GARM ships the #878 fix, switch `interface_version` to `v0.1.1`), then
  `docker compose up -d --build`.
- Runner or DinD image: `scripts/init.sh --repin && docker compose restart garm`.
  Use `RUNNER_IMAGE_SOURCE=ghcr.io/tzuh-hsu/garm-runner-noble:vX.Y.Z` to pin a
  specific runner image release, or `...garm-runner-resolute:...` for Ubuntu
  26.04 once the org's workflows expect it.
- Cache volumes survive upgrades; bump `[cache].generation` in
  `garm/garm-provider-docker.toml` to start them fresh.

## Documents

- [docs/github-app.md](docs/github-app.md): create and install the GitHub App.
- [docs/first-run.md](docs/first-run.md): operator checklist for the first live run.
- [docs/workflows.md](docs/workflows.md): changing workflows, job patterns, caches.
- [docs/security.md](docs/security.md): threat model, org policy, no-Docker scale set.
- [docs/vps.md](docs/vps.md): VPS install, remote UI access, backups, updates.
