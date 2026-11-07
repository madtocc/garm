# Pointing workflows at the runners

## The one line that changes

A scale set is addressed by its **name**, not by labels. Nothing matches
`ubuntu-latest` on a self-hosted runner: that label belongs to GitHub's hosted
pool, and a job that asks for it keeps going to GitHub no matter how many
self-hosted runners are idle.

Before:

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
```

After:

```yaml
jobs:
  build:
    runs-on: pellar-linux
```

### Switchable with a variable

To flip a repository (or the whole org) between hosted and self-hosted without
editing every workflow, read the target from an Actions variable:

```yaml
    runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

Set `CI_RUNNER=pellar-linux` under **Settings > Secrets and variables >
Actions > Variables** (repository or organisation level). Unset, the job stays
on `ubuntu-latest`. GitHub's documentation lists "a single variable containing
a string" as a valid `runs-on` form
([Choosing the runner for a job](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/choose-the-runner-for-a-job)),
so `runs-on: ${{ vars.CI_RUNNER }}` is documented; only the `|| 'ubuntu-latest'`
fallback against an *unset* variable is the part to **confirm on the first live
run**. If the job is rejected with a `runs-on` error, use the plain name.
[`examples/smoke-test.yml`](../examples/smoke-test.yml) uses this form.

Scale-set runners carry only their scale-set name as a label. They do not have
`self-hosted`, `linux` or `arm64`, so the array form `runs-on: [self-hosted,
linux]` never matches them; use the name.

## The three job patterns in this org

### 1. Docker build with buildx and the GitHub cache

```yaml
    steps:
      - uses: actions/checkout@v4
      - uses: docker/setup-buildx-action@v3
      - uses: docker/build-push-action@v5
        with:
          context: .
          push: true
          tags: ${{ steps.meta.outputs.tags }}
          cache-from: type=gha
          cache-to: type=gha,mode=max
```

Works unchanged. `setup-buildx-action` creates a `docker-container` builder
inside the job's own Docker daemon (the DinD sidecar). `type=gha` talks to
GitHub's cache service over HTTPS using the job's token, exactly as on a hosted
runner, so cache hits carry over between hosted and self-hosted runs of the
same repository. Layers are fetched from GitHub on every job because the
sidecar's image store is empty at job start; the first build after a change is
not faster than on GitHub, but the cache keeps rebuilds cheap.

Note the host architecture: on the laptop the runner is **arm64**, so an image
built there is `linux/arm64`. Run those jobs on the amd64 VPS, or accept
emulation (`docker/setup-qemu-action@v3` plus `platforms: linux/amd64`) for a
build. Do not *run* amd64 images in jobs on Apple silicon: emulation is slow and
iptables fails inside emulated amd64 containers
([docker/for-mac#1302](https://github.com/docker/for-mac/issues/1302)), which
breaks Docker-in-Docker style tooling. Pull arm64 images for `services:`,
`container:` and `docker run` steps.

### 2. Postgres as a `services:` container

```yaml
    services:
      postgres:
        image: postgres:17
        ports: ["5432:5432"]
        env: { POSTGRES_PASSWORD: ci }
        options: --health-cmd pg_isready --health-interval 5s --health-retries 10
```

Works unchanged. The runner starts the service through the sidecar daemon; the
sidecar shares the runner's network namespace, so the published port is
reachable at `localhost:5432` from the steps, as on a hosted runner. The health
check is honoured before steps start.

### 3. `sudo` and tool installs

```yaml
      - run: sudo apt-get install -y some-package
```

Works: the runner user has passwordless `sudo`. `/usr/local/bin` and
`/usr/local/lib` are owned by the runner user, so install scripts that drop
binaries there work without root as well. Every job starts from the same image,
so an `apt-get install` runs on every job; move anything heavy into a derived
runner image if it becomes slow.

## `container:` jobs

Jobs with `container: image: ...` run their steps inside that image, started
by the sidecar daemon. Supported, including JavaScript actions such as
`actions/checkout`, because the provider shares the runner's externals volume
with the sidecar.

## What is different from `ubuntu-latest`

| Area                        | Hosted `ubuntu-latest`             | `pellar-linux`                                                            |
|-----------------------------|------------------------------------|---------------------------------------------------------------------------|
| OS                          | Ubuntu 24.04, moving to 26.04 in a rollout from 2026-10-19 to 2026-11-19 ([changelog](https://github.blog/changelog/2026-09-17-ubuntu-26-generally-available-and-latest-migration)) | Ubuntu 24.04 (`garm-runner-noble`); 26.04 via `garm-runner-resolute`, see README "Versions" |
| Architecture                | x86_64                             | arm64 on the laptop, x86_64 on the VPS                                    |
| Preinstalled toolchains     | Hundreds (Java, Go, Python, ...)   | git, gh, jq, Docker CLI + Compose, Node 18 (22 on resolute), pnpm 9, AWS CLI, build tools |
| Languages                   | preinstalled                       | from `setup-*` actions; downloads are cached per repository in a toolcache  |
| Node for actions            | bundled with the runner            | bundled with the runner                                                   |
| Docker                      | host daemon                        | per-job privileged DinD sidecar, empty image store at start               |
| Concurrency                 | per-plan                           | `GARM_MAX_RUNNERS` (default 2) per host                                   |
| Fresh VM per job            | yes                                | fresh containers per job; toolcache and pnpm store persist per repository |
| `sudo`                      | yes                                | yes                                                                       |
| macOS / Windows jobs        | yes                                | no (Linux only)                                                           |

`setup-java@v4` with `distribution: temurin` and `java-version: 17`,
`setup-node@v4` with Node 22, `hashicorp/setup-terraform`, and
`aws-actions/configure-aws-credentials` all download for the host architecture
and work on arm64 as well as amd64. Terraform providers and npm packages with
native binaries also need arm64 builds; nearly all mainstream ones have them.

## Caches

- **`actions/cache` and `type=gha`**: GitHub's cache service, works unchanged,
  shared with hosted runs.
- **Toolcache** (`/opt/hostedtoolcache`): a Docker volume per repository (or
  per org with `allow_org_shared`), so `setup-node`/`setup-java` download once.
- **pnpm store** (`/opt/pnpm-store`): a volume per repository; `pnpm install`
  reuses it through `pnpm_config_store_dir`. Works with pnpm 9 (the pinned
  major); bump `[cache].pnpm_major` in the provider config together with the
  runner image if the org moves to another major.

## Picking the right runner per job

Mix freely inside one workflow: Docker builds on `pellar-linux`, a job that
needs x86_64 or macOS on GitHub's runners. Jobs that `needs:` each other do
not have to run on the same runner type.
