# Setup guide: laptop or VPS in 15 minutes

One page, in order. The same commands work on a Mac with Docker Desktop and on
an Ubuntu VPS; the few differences are marked **VPS**. Details live in the
other docs, linked where they matter. Everything below was run for real on an
arm64 Mac on 2026-11-07.

## 0. What you need

- Docker with Compose v2 and Buildx: Docker Desktop on the Mac, Docker Engine
  on the VPS (https://docs.docker.com/engine/install/ubuntu/), your user in the
  `docker` group. The host must be cgroup v2 (`docker info --format
  '{{.CgroupVersion}}'` prints `2`; Ubuntu 24.04 and Docker Desktop are).
- `git`, `jq`, `curl`, `openssl` (`sudo apt-get install -y jq git` on the VPS).
- Room for jobs: about 2 vCPU and 4 GiB per concurrent runner, 20 GB disk.
- Outbound HTTPS only. Nothing has to be reachable from the internet: GARM
  long-polls GitHub, so no public port, webhook or domain is needed.
- A GitHub credential (step 2).

## 1. Clone and initialise

```sh
git clone <this repository> ci-cd && cd ci-cd
scripts/init.sh
```

`init.sh` writes `garm/config.toml` (random DB passphrase and JWT secret),
`garm/garm-provider-docker.toml` (DinD image pinned by digest), `.env` (random
admin password), creates `secrets/`, and builds the runner image
`garm-runner-noble:<version>` with the current GitHub Actions runner (about a
minute, ~200 MB download). All of these are gitignored.

## 2. Choose the GitHub credential and fill in `.env`

Pick one. Both are read by `scripts/bootstrap.sh`.

**A. Quick test on one private repository (PAT).** Good for a first run on a
new machine. Create a classic PAT with the `repo` scope (or use `gh auth
token` for a repository you own), then:

```dotenv
GARM_GITHUB_PAT=<token>
GARM_GITHUB_REPO=<owner>/<repo>
GARM_GITHUB_ORG=
```

**B. The organisation (GitHub App).** The production setup. Create and
install the App once per org following [github-app.md](github-app.md) (two
permissions: org *Self-hosted runners: Read & write*, repo *Metadata:
Read-only*), save the key as `secrets/github-app.pem`, then:

```dotenv
GARM_GITHUB_APP_ID=<app id>
GARM_GITHUB_APP_INSTALLATION_ID=<installation id>
GARM_GITHUB_APP_PRIVATE_KEY_PATH=./secrets/github-app.pem
GARM_GITHUB_ORG=<org>
GARM_GITHUB_REPO=
GARM_GITHUB_PAT=
```

Leave `GARM_SCALESET_NAME=pellar-linux` (what workflows will target) and
`GARM_MAX_RUNNERS=2` unless the host is bigger. Architecture is auto-detected.

## 3. Start and bootstrap

```sh
docker compose up -d --build
scripts/bootstrap.sh
```

Bootstrap is idempotent: it creates the GARM admin user, sets the controller
URLs, stores the credential, registers the repo or org, and creates the scale
set. It ends with a summary like:

```
  credentials        github (app)
  organization       <org> (id ...)
  scale set          pellar-linux (id 1, amd64, min idle 0, max 2)
```

The scale set now appears on GitHub under **Settings > Actions > Runners** of
the repo or org, with zero runners until a job needs one.

**Before any real repository uses an org-level scale set**, apply
[security.md](security.md): runner group restricted to selected private
repositories, public repositories excluded, and **Require approval for all
external contributors** for fork pull requests. A job gets a privileged Docker
daemon; this is for code you trust.

## 4. Point a workflow at it and run one

Either change the label directly:

```yaml
    runs-on: pellar-linux          # was: ubuntu-latest
```

or keep workflows switchable with a repository or org variable (verified):

```yaml
    runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

and set `CI_RUNNER=pellar-linux` under **Settings > Secrets and variables >
Actions > Variables**. Unset, the job stays on GitHub's hosted runner.

For a first run copy [`examples/smoke-test.yml`](../examples/smoke-test.yml)
into `.github/workflows/` of the test repository and start it from the
Actions tab. Expect the job to start 20 to 60 seconds after it is queued and
to pass every step (checkout, Node 22, `sudo`, a Postgres `services:`
container, a buildx build with the GitHub cache). A second run starts in a few
seconds if an idle runner is still around and hits the build cache.

Watch it from the host:

```sh
scripts/status.sh                                   # scale sets, runners, events
docker ps --filter label=garm.docker/managed=true   # runner + DinD sidecar per job
```

The GARM web UI is at http://127.0.0.1:9997/ui/ (user and password in `.env`).
**VPS:** it is bound to loopback on purpose; open it through an SSH tunnel
(`ssh -N -L 9997:127.0.0.1:9997 user@vps`), never by publishing the port
([vps.md](vps.md)).

## 5. Keep it running

- **Runner version, weekly.** GitHub stops giving jobs to self-hosted runners
  more than 30 days behind a newer runner release; they stay online and idle
  while jobs queue forever. `scripts/check-runner-version.sh` exits non-zero
  when that is near; fix with `scripts/build-runner-image.sh && docker compose
  restart garm`. **VPS:** add the cron line from [vps.md](vps.md).
- **Disk, monthly.** Docker's disk is shared with everything else you run, and
  a full disk kills jobs midway. `scripts/status.sh` prints the free space and
  warns below 10 GB.
- **Reboots.** The stack has `restart: unless-stopped`; runners that were
  mid-job are cleaned up by the provider within minutes and the job must be
  re-run.
- **Upgrades and backups:** [vps.md](vps.md). Everything that matters is the
  two named volumes (`garm_garm-db`, `garm_garm-cli`), `garm/config.toml` (its
  passphrase decrypts the DB), `garm/garm-provider-docker.toml` and `.env`.
- **Stop or remove:** `docker compose stop` pauses; `scripts/teardown.sh`
  removes runners, scale set, org/repo and credentials from GARM and GitHub,
  then stops the stack (`--purge` also deletes the volumes and caches).

## 6. If something is off

| Symptom | Likely cause and fix |
|---|---|
| Runner shows online and idle on GitHub, job stays queued | Runner too old for GitHub's 30-day window. `scripts/check-runner-version.sh`, then rebuild as above. |
| Job queued, GARM logs `new job assigned` but no runner appears | Credential lacks *Self-hosted runners: Read & write* / App not installed on the org; or GARM v0.2.1 issue 944 (re-run the job). `scripts/garm-cli debug-log` shows GARM's log. |
| `bootstrap.sh` times out waiting for health | TOML error in `garm/*.toml`: `docker compose logs garm`. |
| `services:` or `container:` job fails with "Container feature is not supported when runner is already running inside container" | Host is cgroup v1; switch to cgroup v2 ([vps.md](vps.md)). |
| Job dies midway, annotation `No space left on device` | Docker's disk is full. `scripts/status.sh` shows free space, `docker system df` shows where it went; free it or raise Docker Desktop's disk image size. |
| Runner stuck `pending`/`installing` | Image pull or GitHub unreachable from the container; `scripts/garm-cli runner show <name>`; force-remove with `scripts/garm-cli runner delete --force-remove-runner <name>`. |

More in the README's troubleshooting section and in [workflows.md](workflows.md)
for what differs from `ubuntu-latest`.
