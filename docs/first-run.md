# First live run: operator checklist

Round 1 below was run live on 2026-11-07 on an arm64 Mac (Docker Desktop):
bootstrap, scale-set registration, job pickup, JIT runner creation, the DinD
sidecar and the per-job network all worked, and a job with checkout, Node 22,
`sudo` and a Postgres `services:` container passed. That run is also what
found the runner-version enforcement issue that `runner/Dockerfile` fixes.
Round 2, the organisation with the GitHub App, remains the operator's step.
Repeat round 1 on a new host before round 2; it takes 15 minutes.

## Round 1: scratch repository with a PAT (15 minutes)

1. Create a **private** repository, e.g. `<org>/runner-smoke`, and copy
   [`examples/smoke-test.yml`](../examples/smoke-test.yml) to
   `.github/workflows/smoke-test.yml`.
2. Create a classic PAT with the `repo` scope (fine-grained: *Administration:
   Read and write* plus *Metadata* on that one repository). Short expiry.
3. On the laptop:

   ```sh
   scripts/init.sh
   $EDITOR .env        # GARM_GITHUB_PAT=..., GARM_GITHUB_REPO=<org>/runner-smoke
   docker compose up -d --build
   scripts/bootstrap.sh
   ```

   Expected: `init.sh` builds `garm-runner-noble:<runner version>` (about a
   minute), and the `bootstrap.sh` summary lists credentials `github (pat)`,
   the repository and scale set `pellar-linux` with `arm64`. In the repository under **Settings >
   Actions > Runners** the scale set `pellar-linux` is now listed (with zero
   runners, since `GARM_MIN_IDLE_RUNNERS=0`).
4. In the repository, add the Actions variable `CI_RUNNER=pellar-linux`
   (**Settings > Secrets and variables > Actions > Variables**), then trigger
   the workflow from the **Actions** tab (**Run workflow**). If GitHub rejects
   `runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}`, change the line to
   `runs-on: pellar-linux` and note it in [workflows.md](workflows.md).
5. While it runs, in a second terminal:

   ```sh
   scripts/status.sh
   docker ps --filter label=garm.docker/managed=true
   docker network ls --filter label=garm.docker/managed=true
   ```

   Expected within about a minute of the job being queued:
   - `status.sh` shows one runner going `pending` -> `installing` -> `idle` ->
     `active` (the `idle` step is reported by the provider; without it the job
     would not start on GARM v0.2.1). Live, the job was dispatched about 50 s
     after the runner was created. A runner that stays `idle` while the job
     stays queued means an outdated runner version: see the README's
     troubleshooting section and `scripts/check-runner-version.sh`.
   - `docker ps` shows two containers for the instance: the runner
     (`garm.docker/role=runner`) and the DinD sidecar (`role=dind`), plus the
     Postgres service container and the buildx builder once those steps run.
   - one per-job network.
6. The job should pass every step: `uname -m` prints `aarch64`, `docker info`
   prints the sidecar's server version, Postgres answers on `localhost:5432`,
   `sudo` writes under `/opt`, the buildx build reports cache writes to GHA.
   Run it a second time: `cache-from: type=gha` should hit.
7. After the job, `docker ps -a --filter label=garm.docker/managed=true` and
   the network list must be empty again (cache volumes remain, by design).
   `scripts/status.sh` shows no runners.
8. Things to record for the team: how long from "queued" to "running"
   (expect 30 to 90 seconds with `min idle 0`), and anything that behaved
   differently from the hosted runner.

If something is off, see the README's troubleshooting section;
`scripts/garm-cli debug-log` streams GARM's log and
`scripts/garm-cli runner show <name>` lists the instance events.

## Round 2: the organisation with the GitHub App

1. `scripts/teardown.sh` removes the scratch scale set, repository entity and
   PAT credentials from GARM and stops the stack (volumes stay).
2. Create and install the App: [github-app.md](github-app.md). Put the key at
   `secrets/github-app.pem`.
3. In `.env`: clear `GARM_GITHUB_PAT` and `GARM_GITHUB_REPO`, fill in the
   three `GARM_GITHUB_APP_*` keys and `GARM_GITHUB_ORG`.
4. `docker compose up -d && scripts/bootstrap.sh`. The org and the scale set
   appear under org **Settings > Actions > Runners**.
5. **Before pointing anything at it**, apply the org policy from
   [security.md](security.md): runner group restricted to selected private
   repositories, public repositories not allowed, fork PRs require approval.
6. Set the org-level variable `CI_RUNNER=pellar-linux` for the repositories
   that should move (or per repository), run the scratch workflow once more
   from the org scope, then a real workflow of one repository. Watch
   `scripts/status.sh` as in round 1.
7. Revoke the round-1 PAT on GitHub.

## Cleaning up

- Stop serving jobs but keep everything: `docker compose stop`.
- Remove GARM-side objects and stop: `scripts/teardown.sh`. GitHub's scale set
  registration is removed by GARM when the scale set is deleted.
- Wipe the host completely (database, CLI profile, caches, job volumes):
  `scripts/teardown.sh --purge`, then uninstall the GitHub App or delete the
  PAT.
