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
