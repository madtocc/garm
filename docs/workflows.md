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
on `ubuntu-latest`. **Verify on the first live run**: GitHub documents
expressions in `runs-on`, but the `||` fallback against an unset variable is
the part to confirm. If the job is rejected with a `runs-on` error, use the
plain name. [`examples/smoke-test.yml`](../examples/smoke-test.yml) uses this
form.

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
built there is `linux/arm64`. Add `platforms: linux/amd64` (QEMU emulation via
`docker/setup-qemu-action@v3`, slow) or run those jobs on the amd64 VPS.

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
| OS                          | Ubuntu 24.04 (26.04 from 2026-10-19) | Ubuntu 24.04 (`garm-runner-noble`)                                      |
| Architecture                | x86_64                             | arm64 on the laptop, x86_64 on the VPS                                    |
| Preinstalled toolchains     | Hundreds (Java, Go, Python, ...)   | git, gh, jq, Docker CLI + Compose, Node 18, pnpm 9, AWS CLI, build tools   |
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
