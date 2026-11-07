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
