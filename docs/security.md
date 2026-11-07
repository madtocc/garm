# Security model

This setup gives every job a root-equivalent Docker daemon. That is what the
org's workflows need (`docker/build-push-action`, `services:` containers), and
it is also the main risk. Read this before pointing a repository at it.

## What a job can and cannot do

Each job gets its own bridge network, a runner container (Ubuntu 24.04, runs as
the unprivileged `runner` user with passwordless `sudo`), a workspace volume,
and a **privileged** Docker-in-Docker sidecar that shares the runner's network
namespace. All of it is created for the job and destroyed with it. The host
Docker socket is never mounted into a runner or a sidecar; the GARM container
is the only one that holds it.

- **Jobs are isolated from each other**: separate network, filesystem, Docker
  image store. A job cannot see another job's containers or workspace.
- **Jobs are not isolated from the host**: the sidecar runs `Privileged=true`.
  Code that runs as root inside a privileged container (and `sudo` inside the
  runner gives root) can escape to the host kernel. A malicious job can read
  anything the host can read, including GARM's database and the Docker socket.
- Jobs can also reach whatever the host network can reach. On the laptop that
  is the LAN; on a VPS it is the VPS's network.

So: **this is a runner for code you trust**. It protects against accidents and
against one job leaking into another, not against a hostile workflow.

## Rules

1. **Private repositories only.** GitHub's own guidance is that self-hosted
   runners should almost never serve public repositories, because anyone can
   open a pull request that runs code. The org has public repositories, so
   restrict the org-level runners:
   - org **Settings > Actions > Runners**: the scale set appears under
     *Runner scale sets* with its runner group (the `Default` group). Open the
     group and set **Repository access** to *Selected repositories*, ticking
     only private repositories. Untick *Allow public repositories*.
   - Alternatively create a dedicated runner group for the scale set
     (`garm-cli scaleset add --runner-group <name>`) with the same restriction.
2. **Require approval for fork pull requests.** In each repository (and as the
   org default) under **Settings > Actions > General > Fork pull request
   workflows from outside collaborators**, choose **Require approval for all
   external contributors** (the strictest option). A fork PR then runs nothing
   until a maintainer approves it.
3. **Keep high-value secrets off the host.** Anything the runner host can read
   is readable by a job that escapes. Do not store production credentials on
   the laptop or VPS beyond what CI legitimately uses; prefer short-lived cloud
   credentials (OIDC to AWS) over long-lived keys in repository secrets.
4. **The GARM container's socket mount is root on the host.** Treat
   `garm/config.toml` (DB passphrase, JWT secret), `.env` and `secrets/` as
   root-level secrets. They are gitignored and created with mode 600/700.
5. **Never expose the Docker daemon on TCP**, and never publish GARM's port
   9997 beyond loopback or a private network (see [vps.md](vps.md)).
6. **One trust level per host.** Do not mix this org's runners with runners for
   untrusted projects on the same machine.

## The `allowed_dind_modes` ceiling

`garm/garm-provider-docker.toml` sets
`allowed_dind_modes = ["none", "privileged-sidecar"]`. A scale set selects a
mode in its `extra_specs`; it can never pick a mode outside this list, and
`extra_specs` cannot set an image, a socket path or the privileged flag at all.
Shrink the ceiling to `["none"]` and restart GARM to make privileged DinD
impossible host-wide, whatever a scale set asks for.

## A scale set without Docker

For jobs that only need Node, Java, Terraform or the AWS CLI, add a second
scale set with `dind_mode: none`: no privileged container, no daemon for the
job to talk to, and startup a few seconds faster.

```sh
scripts/garm-cli scaleset add --org <ORG_ID> --provider-name docker \
  --name pellar-linux-nodocker --image unused --flavor unused \
  --os-type linux --os-arch "$(docker info --format '{{.Architecture}}' | sed 's/aarch64/arm64/;s/x86_64/amd64/')" \
  --min-idle-runners 0 --max-runners 2 \
  --extra-specs '{"dind_mode":"none"}' --enabled
```

Target it with `runs-on: pellar-linux-nodocker`. Any `docker` call in such a
job fails immediately. Jobs with `services:` or `container:` need the DinD
scale set.

## `allow_unpinned_runner_image`

The provider normally refuses a `runner_image` that is not pinned by digest,
so that a registry tag moving under you cannot change what runs your jobs. Our
runner image is built locally by `scripts/build-runner-image.sh` and exists
only in this host's image store, so it has no registry digest, and the flag is
set for it. The pin did not disappear, it moved: `runner/Dockerfile` builds
`FROM` the provider image resolved to its index digest at build time, and the
actions/runner tarball is checked against the SHA-256 published in GitHub's
release notes before it is unpacked. Nothing else can change the local tag
except someone with access to the Docker socket, who already owns the host.

Setting the flag for a **registry** tag would be a different matter: the image
would then be whatever the registry serves for that tag at pull time, with no
check on this side. Never do that. If the provider ships an image with a
current runner, go back to `runner_image = "ghcr.io/...@sha256:<digest>"` and
drop the flag (the comment in `garm/garm-provider-docker.toml.example` shows
how).

## Shared caches

`allow_org_shared = true` in the provider config lets every repository of the
org share one toolcache (setup-node, setup-java downloads) and one pnpm store
per Ubuntu release. A compromised job could plant a poisoned tool version for
the next job of another repository. This is accepted because all served
repositories are private and owned by the same team; set it to `false` (and
lose caching on org-level scale sets) if that ever changes.

## What GARM stores

GitHub App private key or PAT, encrypted with the 32-character DB passphrase
(AES-256) inside the SQLite database. The admin JWT lives in the `garm-cli`
volume. Runners receive only a just-in-time registration config delivered over
an in-memory tmpfs; the GitHub credentials never reach a runner.
