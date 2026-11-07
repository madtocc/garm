# ci-cd: self-hosted GitHub Actions runners in Docker

**Start here:** [docs/setup.md](docs/setup.md) is the one-page setup guide for a laptop or a VPS.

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
KVM. This combination needs only a Docker daemon. The newer single-binary
scalers for a Docker host (ysya/runscaler, and the `dockerscaleset` example in
actions/scaleset, both built on GitHub's scale-set long-poll client) hand every
job the host's Docker socket, which is root on the host and a view of every
other container; this provider gives each job its own daemon in a sidecar, the
same design as actions-runner-controller's `containerMode: dind`, without the
Kubernetes cluster.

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
scripts/init.sh                      # config files, random secrets, builds the runner image (~1 min)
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
`GARM_MAX_RUNNERS`. Disk matters as much: every job keeps its images in the
sidecar's own volume (about 0.5 GB for a job with Postgres and a small image
build; real builds need more), and the Docker disk is shared with everything
else you run. Keep at least 10 GB free; `scripts/status.sh` warns below that.
Hard caps per container can be set in
`garm/garm-provider-docker.toml` (`[resources]`). Each job also takes one
subnet from Docker's address pool.

## Scripts

| Script                  | Purpose                                                                                   |
|-------------------------|-------------------------------------------------------------------------------------------|
| `scripts/init.sh`       | Create `garm/config.toml`, `garm/garm-provider-docker.toml`, `.env`; build the runner image, pin the DinD digest. `--repin` redoes both. |
| `scripts/build-runner-image.sh` | Build `garm-runner-noble:<runner version>` from `runner/Dockerfile` (latest actions/runner, or `--runner-version X.Y.Z`). |
| `scripts/check-runner-version.sh` | Compare the built runner version with the latest release; non-zero when behind. Run weekly. |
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
- **Runner online and idle, job stays queued forever.** The runner version is
  too old. GitHub stops dispatching jobs to self-hosted runners that are not
  updated within 30 days of a newer release, while they still register and show
  as online
  ([changelog, 2026-06-12](https://github.blog/changelog/2026-06-12-github-actions-minimum-version-enforcement-timeline-for-self-hosted-runners/)).
  `scripts/check-runner-version.sh` tells you; the fix is
  `scripts/build-runner-image.sh && docker compose restart garm`. Seen live on
  2026-11-07 with runner 2.336.0 from the provider's image.
- **Job fails midway, annotation says `No space left on device`.** The Docker
  disk is full, so the runner could not even write its own diagnostic log and
  GitHub marks the job failed with no log. Seen live on 2026-11-07 with the
  Docker Desktop disk at 99% (59 GB, 0.6 GB free) while two jobs ran in
  parallel; the job on the runner that hit the limit was lost, its twin
  survived. `scripts/status.sh` shows the free space; `docker system df`
  shows where it went. Free it, or raise the disk image size in Docker
  Desktop, before raising `GARM_MAX_RUNNERS`.
- **GARM logs `new job assigned` but creates no runner.** Seen once right after
  re-enabling the scale set; GitHub re-assigned the job a few minutes later.
  This is [cloudbase/garm#944](https://github.com/cloudbase/garm/issues/944)
  (scale set sized from statistics that undercount assigned jobs), fixed on
  GARM's main branch after v0.2.1 but not yet released. Re-run the job or wait.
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
- **`Container feature is not supported when runner is already running inside
  container.`** in a job log. The host runs cgroup v1; `container:` and
  `services:` jobs need a cgroup v2 host (`docker info` must say
  `cgroup=2`, see [docs/vps.md](docs/vps.md) step 1).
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
| Runner base image `garm-runner-noble` (Ubuntu 24.04) | v0.2.8 | 2026-11-03 | `FROM` in `runner/Dockerfile`, pinned by index digest at build time |
| GitHub Actions runner inside it | 2.338.2 (latest at build) | 2026-10-26 | `scripts/build-runner-image.sh`: release tarball, SHA-256 from the release notes; image `garm-runner-noble:<version>` |
| Runner base `garm-runner-resolute` (Ubuntu 26.04), optional | v0.2.8 | 2026-11-03 | same, via `RUNNER_IMAGE_SOURCE` |
| DinD sidecar `docker:dind` | 29.x    | rolling     | index digest, written by `scripts/init.sh`        |

Notes on these versions, verified on Docker Desktop 28.0.4 / arm64 (offline
on 2026-11-06, live against GitHub at repository level on 2026-11-07):

- The runner image is **built locally**, not pulled: the provider's published
  image ships the runner its upstream base was built with (2.336.0 as of
  v0.2.8), and GitHub's minimum-version enforcement stopped dispatching jobs to
  it. `runner/Dockerfile` takes the provider image and swaps in the pinned
  actions/runner release; the resulting `garm-runner-noble:<version>` has no
  registry digest, so `allow_unpinned_runner_image = true` is set for it (see
  [docs/security.md](docs/security.md)). Check weekly with
  `scripts/check-runner-version.sh`.

- The provider must be registered with `interface_version = "v0.1.0"` on GARM
  v0.2.1 (a GARM bug in its v0.1.1 wrapper, fixed upstream but unreleased).
- The GARM container must run with an init process (`init: true`), or every
  runner leaves a zombie status-watcher process.
- GitHub is moving `ubuntu-latest` from Ubuntu 24.04 to 26.04 in a gradual
  rollout between 2026-10-19 and 2026-11-19, and workflows that are not ready
  can pin `ubuntu-24.04`
  ([GitHub changelog, 2026-09-17](https://github.blog/changelog/2026-09-17-ubuntu-26-generally-available-and-latest-migration)).
  The default here stays on the 24.04 image for parity with what the org's
  workflows ran on so far. Switching to 26.04 is one line:
  `RUNNER_IMAGE_SOURCE=ghcr.io/tzuh-hsu/garm-runner-resolute:v0.2.8 scripts/init.sh --repin && docker compose restart garm`.
  Resolute ships Node 22 (noble: Node 18), GCC 15 and Python 3.14, and it is
  the image the provider author's most recent live tests ran on (26.04 gated
  with provider v0.2.5, 24.04 last gated with v0.2.3).
- The provider's upstream end-to-end tests ran on amd64 Linux; arm64 and
  Docker Desktop were untested upstream. Here, a repository-level scale set
  ran a real job on an arm64 Mac on 2026-11-07 (checkout, Node 22, `sudo`,
  Postgres `services:` container inside the DinD sidecar). The org-level
  round with the GitHub App is the operator's step
  ([docs/first-run.md](docs/first-run.md)).

### Upgrading

- GARM or provider: bump the tag in `garm/Dockerfile`, read both changelogs
  (when GARM ships the #878 fix, switch `interface_version` to `v0.1.1`), then
  `docker compose up -d --build`.
- GitHub Actions runner (do this whenever `scripts/check-runner-version.sh`
  complains, at least monthly): `scripts/build-runner-image.sh && docker compose restart garm`.
- Runner base or DinD image: `scripts/init.sh --repin && docker compose restart garm`
  (rebuilds the runner image on the current base and re-resolves the DinD digest).
  Use `RUNNER_IMAGE_SOURCE=ghcr.io/tzuh-hsu/garm-runner-noble:vX.Y.Z` to pin a
  specific runner image release, or `garm-runner-resolute` for Ubuntu 26.04
  (see the Versions notes above).
- Cache volumes survive upgrades; bump `[cache].generation` in
  `garm/garm-provider-docker.toml` to start them fresh.

## Documents

- [docs/github-app.md](docs/github-app.md): create and install the GitHub App.
- [docs/first-run.md](docs/first-run.md): operator checklist for the first live run.
- [docs/workflows.md](docs/workflows.md): changing workflows, job patterns, caches.
- [docs/security.md](docs/security.md): threat model, org policy, no-Docker scale set.
- [docs/vps.md](docs/vps.md): VPS install, remote UI access, backups, updates.
