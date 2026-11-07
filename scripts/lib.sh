#!/usr/bin/env bash
# Shared helpers, sourced by the other scripts. Portable bash (macOS + Linux):
# no `timeout`, no `sed -i`, no `readlink -f`.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

need() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

# Load .env (KEY=VALUE lines, no shell expansion) into the environment.
load_env() {
  local env_file="${REPO_ROOT}/.env"
  [[ -f "${env_file}" ]] || die ".env not found; run scripts/init.sh first"
  set -a
  # shellcheck disable=SC1090
  source "${env_file}"
  set +a
}

compose() {
  docker compose --project-directory "${REPO_ROOT}" "$@"
}

# Run garm-cli inside the container. -T whenever stdin/stdout is not a TTY so
# it also works from scripts and pipes.
garm_cli() {
  local tty_flag=(-T)
  if [[ -t 0 && -t 1 ]]; then tty_flag=(); fi
  compose exec "${tty_flag[@]}" garm garm-cli "$@"
}

garm_container_state() {
  docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' garm 2>/dev/null || true
}

# Wait until the garm container reports healthy. $1 = seconds (default 90).
wait_for_garm() {
  local deadline=$(( $(date +%s) + ${1:-90} ))
  local state
  while :; do
    state="$(garm_container_state)"
    case "${state}" in
      running\|healthy) return 0 ;;
      exited*|dead*) die "garm container stopped; see: docker compose logs garm" ;;
    esac
    if (( $(date +%s) >= deadline )); then
      die "garm did not become healthy in ${1:-90}s (state: ${state:-missing}); see: docker compose logs garm"
    fi
    sleep 2
  done
}

# Architecture of the Docker daemon (not of the shell), as GARM spells it.
daemon_arch() {
  case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "unsupported Docker daemon architecture: $(docker info --format '{{.Architecture}}')" ;;
  esac
}

# --- image references ---------------------------------------------------------------------
# Index (manifest-list) digest of a registry tag, so one pin serves amd64 and arm64.
index_digest() {
  local ref="$1" digest
  # The first "digest" in the JSON is the index's own (it precedes "manifests").
  digest="$(docker buildx imagetools inspect "${ref}" --format '{{json .Manifest}}' 2>/dev/null \
    | grep -m1 -oE '"digest": *"sha256:[0-9a-f]{64}"' | grep -oE 'sha256:[0-9a-f]{64}')" \
    || die "could not resolve ${ref}; is the registry reachable?"
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || die "unexpected digest for ${ref}: ${digest}"
  printf '%s' "${digest}"
}

# registry/path of an image reference, without tag or digest.
repo_of() { printf '%s' "${1%%@*}" | sed 's/:[^/]*$//'; }

# The provider runner image our local image is built FROM (tag; pinned by digest at build time).
export RUNNER_BASE_IMAGE="${RUNNER_IMAGE_SOURCE:-ghcr.io/tzuh-hsu/garm-runner-noble:v0.2.8}"
# Local tag for the image scripts/build-runner-image.sh produces: <LOCAL_RUNNER_REPO>:<runner version>
export LOCAL_RUNNER_REPO="${LOCAL_RUNNER_REPO:-garm-runner-noble}"

# Runner version baked into an image (from its Runner.Listener).
runner_version_of_image() {
  docker run --rm --entrypoint /actions-runner/bin/Runner.Listener "$1" --version 2>/dev/null | tr -d '[:space:]'
}

# --- GitHub release lookups (unauthenticated API; 60 requests/hour) -----------------
# Prints the JSON of an actions/runner release: "latest" or a bare version like 2.338.2.
runner_release_json() {
  local ver="${1:-latest}" url
  if [[ "${ver}" == latest ]]; then url="https://api.github.com/repos/actions/runner/releases/latest"
  else url="https://api.github.com/repos/actions/runner/releases/tags/v${ver}"; fi
  curl -fsSL -H 'Accept: application/vnd.github+json' "${url}" || die "could not fetch ${url}"
}

# JSON array of the recent actions/runner releases (no drafts or pre-releases).
runner_releases_json() {
  curl -fsSL -H 'Accept: application/vnd.github+json' \
    'https://api.github.com/repos/actions/runner/releases?per_page=30' \
    | jq '[.[] | select(.draft == false and .prerelease == false)]' \
    || die "could not fetch the actions/runner release list"
}

# ISO-8601 UTC timestamp (2026-10-26T14:45:12Z) to epoch seconds, GNU or BSD date.
iso_to_epoch() {
  date -u -d "$1" +%s 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s
}
