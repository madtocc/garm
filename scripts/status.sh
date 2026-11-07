#!/usr/bin/env bash
# What GARM and the provider are doing right now: scale sets, runners, recent
# instance events, and the Docker resources the provider owns on this host.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need docker
need jq
cd "${REPO_ROOT}"

state="$(garm_container_state)"
echo "garm container: ${state:-not created}"

echo; echo "## docker disk (where images, volumes and job workspaces live)"
runner_image="$(sed -n 's/^runner_image *= *"\(.*\)"/\1/p' garm/garm-provider-docker.toml 2>/dev/null | head -1 || true)"
disk_line=""
if [[ -n "${runner_image}" ]]; then
  # "/" inside any container is the disk Docker stores everything on (the
  # Docker Desktop VM disk on macOS), so this measures the right thing on both.
  disk_line="$(docker run --rm --pull=never --entrypoint df "${runner_image}" -Pk / 2>/dev/null | tail -1 || true)"
fi
if [[ -z "${disk_line}" ]]; then
  echo "(not measured: runner image ${runner_image:-unset} is not present locally)"
else
  read -r _ total_k _ avail_k use_pct _ <<<"${disk_line}"
  printf 'free %s GB of %s GB (%s used)\n' \
    "$(awk -v k="${avail_k}" 'BEGIN{printf "%.1f", k/1048576}')" \
    "$(awk -v k="${total_k}" 'BEGIN{printf "%.0f", k/1048576}')" "${use_pct}"
  if (( avail_k < 10 * 1048576 )); then
    echo "WARNING: under 10 GB free. Jobs fail with 'No space left on device' and GitHub marks them failed."
    echo "         Free space ('docker system df' shows where it went; 'docker builder prune' is the safe first step),"
    echo "         or raise Docker Desktop > Settings > Resources > Disk image size."
  fi
fi
[[ "${state}" == running* ]] || exit 0
if ! garm_cli controller show >/dev/null 2>&1; then
  echo "garm-cli is not logged in; run scripts/bootstrap.sh"
  exit 0
fi

echo; echo "## scale sets"
garm_cli scaleset list

echo; echo "## runners"
runners_json="$(garm_cli scaleset list --format json | jq -r '(. // [])[] | .id' | while read -r id; do
  garm_cli scaleset runner list "${id}" --format json
done | jq -s 'map(. // []) | add // []')"
if [[ "$(jq 'length' <<<"${runners_json}")" == 0 ]]; then
  echo "(none)"
else
  jq -r '.[] | [.name, .status, .runner_status, (.updated_at // "")] | @tsv' <<<"${runners_json}" \
    | awk 'BEGIN{printf "%-32s %-12s %-12s %s\n","NAME","STATUS","RUNNER","UPDATED"} {printf "%-32s %-12s %-12s %s\n",$1,$2,$3,$4}'
  echo; echo "## recent instance events"
  jq -r '.[].name' <<<"${runners_json}" | while read -r name; do
    echo "--- ${name}"
    garm_cli runner show "${name}" --format json \
      | jq -r '(.status_messages // [])[-5:][] | "  " + (.created_at // "") + "  " + (.event_level // "") + "  " + (.message // "")'
  done
fi

echo; echo "## provider-managed containers (runner + DinD sidecar per job)"
docker ps -a --filter label=garm.docker/managed=true \
  --format 'table {{.Names}}\t{{.Status}}\t{{.Label "garm.docker/role"}}\t{{.Label "garm.docker/instance-name"}}'
echo; echo "## provider-managed networks"
docker network ls --filter label=garm.docker/managed=true --format 'table {{.Name}}\t{{.Driver}}\t{{.Label "garm.docker/instance-name"}}'
echo; echo "## cache volumes (persist across jobs; see README upgrade notes)"
docker volume ls --filter label=garm.docker/cache=true --format 'table {{.Name}}\t{{.Label "garm.docker/cache-kind"}}'
