# Running on a Linux VPS (Ubuntu 24.04, x86_64)

The same `docker compose up` runs on a VPS. Nothing listens on a public port:
GARM long-polls GitHub for jobs, and the API/UI is published on `127.0.0.1`
only.

## Sizing

One concurrent job is a runner container plus a privileged Docker-in-Docker
sidecar. Plan on about **2 vCPU and 4 GiB RAM per concurrent runner**, plus
0.5 GiB for GARM, and 20 GB or more of disk for images and caches
(`GARM_MAX_RUNNERS=2` on a 4 vCPU / 8 GiB box is a sensible start). Disk fills
up slowly: every job's DinD store is discarded, but toolcache and pnpm store
volumes persist per repository (see "Disk" below).

## 1. Install Docker Engine

Follow Docker's apt repository instructions for Ubuntu
(https://docs.docker.com/engine/install/ubuntu/), then:

```sh
sudo apt-get install -y jq git
sudo usermod -aG docker "$USER"   # log out and back in afterwards
docker info --format '{{.ServerVersion}} {{.Architecture}} cgroup={{.CgroupVersion}}'
```

`cgroup=2` is **required**. The GitHub runner refuses `container:` and
`services:` jobs when it finds itself inside a cgroup v1 container
(`/proc/1/cgroup` contains `:/docker/`), with the error `Container feature is
not supported when runner is already running inside container.`; on a cgroup v2
host `/proc/1/cgroup` reads `0::/...` and the check passes. Ubuntu 24.04,
Debian 12 and newer, and current Docker Desktop are cgroup v2. If `docker info`
says `cgroup=1`, boot with `systemd.unified_cgroup_hierarchy=1` on the kernel
command line (`GRUB_CMDLINE_LINUX` in `/etc/default/grub`, then `update-grub`
and reboot), or pick a newer distribution.

Do **not** configure the daemon to listen on TCP (`-H tcp://` or a `hosts`
entry in `daemon.json`). The provider's isolation model assumes the socket is
local only (see [security.md](security.md)).

If you expect more than a handful of concurrent jobs, widen Docker's address
pool, because every job gets its own bridge network:

```json
// /etc/docker/daemon.json
{ "default-address-pools": [ { "base": "10.200.0.0/16", "size": 24 } ] }
```

then `sudo systemctl restart docker`.

## 2. Clone and configure

```sh
git clone <this repository> ~/ci-cd && cd ~/ci-cd
scripts/init.sh                       # config files, secrets, builds the runner image (~1 min)
$EDITOR .env                          # GitHub App or PAT, org or repo (docs/github-app.md)
# copy the App's private key to secrets/github-app.pem (scp from your laptop)
docker compose up -d --build
scripts/bootstrap.sh                  # admin user, controller URLs, credentials, scale set
scripts/status.sh
```

`scripts/init.sh` pins the runner and DinD images by their multi-arch index
digest, so the same `garm-provider-docker.toml` works on the arm64 laptop and
the amd64 VPS. `scripts/bootstrap.sh` detects the daemon architecture and
creates the scale set with `--os-arch amd64`.

The stack has `restart: unless-stopped`, so it comes back after a reboot.
Runners that were mid-job when the host rebooted are cleaned up by the
provider's orphan sweep within a few minutes.

## 3. Reaching the web UI and API safely

GARM speaks plain HTTP with a long-lived admin JWT. Never publish port 9997 on
a public interface without TLS in front of it. Two safe options:

- **SSH tunnel** from your laptop, then open http://127.0.0.1:9997/ui/ locally:

  ```sh
  ssh -N -L 9997:127.0.0.1:9997 user@vps
  ```

- **Tailscale** (or another private network): install it on the VPS, set
  `GARM_BIND_ADDR=<tailscale IP>` in `.env`, `docker compose up -d`. Only the
  tailnet can reach it.

For scripting, `scripts/garm-cli ...` runs on the VPS itself through
`docker compose exec`, so no port needs to be reachable at all.

## 4. Backups

Everything that matters is in two named volumes and two files:

| What                                  | Where                                          |
|---------------------------------------|------------------------------------------------|
| GARM database (credentials, entities) | volume `garm_garm-db` (`/var/lib/garm` inside) |
| garm-cli profile (admin JWT)          | volume `garm_garm-cli`                         |
| GARM config, DB passphrase, JWT secret| `garm/config.toml`                             |
| Provider config and image pins        | `garm/garm-provider-docker.toml`, `.env`       |

The database is SQLite in WAL mode. Back it up while GARM is stopped, or use
SQLite's online backup through the container:

```sh
docker compose stop garm
docker run --rm -v garm_garm-db:/data -v "$PWD/backup:/backup" busybox \
  tar czf /backup/garm-db-$(date +%F).tgz -C /data .
docker compose start garm
cp garm/config.toml garm/garm-provider-docker.toml .env backup/   # keep these private
```

The DB passphrase in `garm/config.toml` is what decrypts the credentials inside
the database: a database backup without the matching `config.toml` is useless.

Restore: `scripts/teardown.sh --purge`, recreate the volume, untar into it,
restore the three files, `docker compose up -d`, `scripts/bootstrap.sh` (it
notices everything already exists and only re-attaches the CLI profile).

## 5. Updating

- **GARM or provider version**: edit the two tags in `garm/Dockerfile`, then
  `docker compose up -d --build`. Read both projects' release notes first; the
  provider's `interface_version` note in `garm/config.toml.example` explains
  why `v0.1.0` is pinned on GARM v0.2.1.
- **GitHub Actions runner**: GitHub stops dispatching jobs to runners more
  than 30 days behind the latest release. Rebuild whenever
  `scripts/check-runner-version.sh` reports a newer release:

  ```sh
  scripts/build-runner-image.sh && docker compose restart garm
  ```

  Running jobs are unaffected; the next runner uses the new image. A weekly
  cron entry that mails you when the runner falls behind (exit code 1):

  ```cron
  # m h dom mon dow   command
  0 7 * * 1  cd /home/<user>/ci-cd && ./scripts/check-runner-version.sh >/dev/null || ./scripts/check-runner-version.sh 2>&1
  ```

  or let it rebuild on its own:

  ```cron
  0 7 * * 1  cd /home/<user>/ci-cd && (./scripts/check-runner-version.sh >/dev/null || (./scripts/build-runner-image.sh >/dev/null && docker compose restart garm)) 2>&1 | logger -t garm-runner
  ```

- **Runner base / DinD images**: `scripts/init.sh --repin` rebuilds the runner
  image on the current provider base and resolves a fresh DinD digest, then
  `docker compose restart garm`.
- **Host**: unattended-upgrades for the OS is fine. Docker Engine upgrades
  restart the daemon, which kills running jobs; do them at a quiet moment.

## Disk

Cache volumes (`docker volume ls --filter label=garm.docker/cache=true`) are
never removed automatically. Reclaim them when no job is running:

```sh
docker volume prune -a --filter label=garm.docker/cache=true
```

Dangling images from DinD sidecars do not accumulate (each sidecar has its own
store that is removed with the job), but the pinned runner and DinD images do
stay after a `--repin`; `docker image prune` removes the old ones.
