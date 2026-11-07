#!/usr/bin/env bash
# Compare the runner version in the configured runner image with the latest
# actions/runner release. GitHub stops dispatching jobs to runners that are not
# updated within 30 days of a newer release (changelog 2026-06-12), so run this
# weekly (docs/vps.md has a cron line). Exit codes: 0 up to date, 1 behind,
# 2 could not check. Fix: scripts/build-runner-image.sh && docker compose restart garm
#   scripts/check-runner-version.sh                 # image from garm/garm-provider-docker.toml
#   scripts/check-runner-version.sh --image <ref>   # any local image
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need docker
need curl
need jq
cd "${REPO_ROOT}"

image=""
case "${1:-}" in
  "") ;;
  --image) image="${2:-}"; [[ -n "${image}" ]] || die "--image needs a value" ;;
  -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
  *) die "unknown argument: $1" ;;
esac
if [[ -z "${image}" ]]; then
  cfg=garm/garm-provider-docker.toml
  [[ -f "${cfg}" ]] || { echo "${cfg} not found; run scripts/init.sh first" >&2; exit 2; }
  image="$(sed -n 's/^runner_image[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "${cfg}" | head -1)"
  [[ -n "${image}" ]] || { echo "no runner_image in ${cfg}" >&2; exit 2; }
fi

docker image inspect "${image}" >/dev/null 2>&1 || { echo "runner image ${image} is not present locally; run scripts/build-runner-image.sh" >&2; exit 2; }
have="$(runner_version_of_image "${image}")"
[[ "${have}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "could not read the runner version from ${image}" >&2; exit 2; }

releases="$(runner_releases_json)"
latest="$(jq -r 'max_by(.published_at) | .tag_name' <<<"${releases}" | sed 's/^v//')"
if [[ "${have}" == "${latest}" ]]; then
  echo "ok: ${image} runs runner ${have}, which is the latest release"
  exit 0
fi

# GitHub's 30-day clock starts at the FIRST release newer than the installed
# one, not at the latest patch. Compare versions numerically.
first_newer="$(jq -r --arg have "${have}" '
  def v: ltrimstr("v") | split(".") | map(tonumber);
  [.[] | select((.tag_name | v) > ($have | v))] | min_by(.published_at) | "\(.tag_name | ltrimstr("v")) \(.published_at)"' <<<"${releases}")"
if [[ -z "${first_newer}" || "${first_newer}" == "null null" ]]; then
  echo "warning: ${image} runs runner ${have}; latest is ${latest} but no newer release was found in the last 30 releases (version ahead of GitHub?)"
  exit 1
fi
newer_ver="${first_newer%% *}"
newer_date="${first_newer##* }"
days=$(( ( $(date -u +%s) - $(iso_to_epoch "${newer_date}") ) / 86400 ))
left=$(( 30 - days ))
if (( left > 0 )); then
  echo "warning: ${image} runs runner ${have}; ${newer_ver} was released ${days} days ago (${newer_date}), latest is ${latest}."
  echo "GitHub stops sending jobs to runners more than 30 days behind a newer release: about ${left} days left."
else
  echo "URGENT: ${image} runs runner ${have}; ${newer_ver} was released ${days} days ago (${newer_date}), latest is ${latest}."
  echo "GitHub has likely stopped sending jobs to these runners (they still show online and idle)."
fi
echo "Fix: scripts/build-runner-image.sh && docker compose restart garm"
exit 1
