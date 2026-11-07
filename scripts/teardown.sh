#!/usr/bin/env bash
# Remove what scripts/bootstrap.sh created, in dependency order, then stop the
# stack. Keeps the DB, CLI profile and cache volumes unless --purge is given.
#   scripts/teardown.sh          # runners -> scale set -> org/repo -> credentials -> compose down
#   scripts/teardown.sh --purge  # ...and remove every volume (DB, CLI profile, caches)
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need docker
need jq
cd "${REPO_ROOT}"

purge=false
case "${1:-}" in
  "") ;;
  --purge) purge=true ;;
  -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
  *) die "unknown argument: $1 (try --purge)" ;;
esac

if [[ -f .env ]]; then load_env; fi
SCALESET_NAME="${GARM_SCALESET_NAME:-pellar-linux}"
CREDENTIALS_NAME="${GARM_GITHUB_CREDENTIALS_NAME:-github}"

if [[ "$(garm_container_state)" == running* ]] && garm_cli controller show >/dev/null 2>&1; then
  # --- runners and scale set ---------------------------------------------------------
  scaleset_id="$(garm_cli scaleset list --format json | jq -r --arg n "${SCALESET_NAME}" '(. // [])[] | select(.name == $n) | .id')"
  if [[ -n "${scaleset_id}" ]]; then
    log "disabling scale set ${SCALESET_NAME}"
    garm_cli scaleset update "${scaleset_id}" --enabled=false >/dev/null || warn "could not disable the scale set"
    runners="$(garm_cli scaleset runner list "${scaleset_id}" --format json | jq -r '(. // [])[] | .name')"
    for r in ${runners}; do
      log "deleting runner ${r}"
      garm_cli runner delete --force-remove-runner "${r}" >/dev/null || warn "runner delete failed for ${r}"
    done
    # Deletion is asynchronous; give GARM up to 2 minutes to tear the containers down.
    deadline=$(( $(date +%s) + 120 ))
    while [[ -n "$(garm_cli scaleset runner list "${scaleset_id}" --format json | jq -r '(. // [])[] | .name')" ]]; do
      (( $(date +%s) < deadline )) || { warn "runners still listed after 120s; continuing"; break; }
      sleep 5
    done
    log "deleting scale set ${SCALESET_NAME}"
    garm_cli scaleset delete "${scaleset_id}" >/dev/null || warn "scaleset delete failed"
  else
    log "no scale set named ${SCALESET_NAME}"
  fi

  # --- entities using our credentials --------------------------------------------------
  for id in $(garm_cli organization list --format json | jq -r --arg c "${CREDENTIALS_NAME}" '(. // [])[] | select(.credentials_name == $c) | .id'); do
    log "deleting organization ${id}"
    garm_cli organization delete "${id}" >/dev/null || warn "organization delete failed for ${id}"
  done
  for id in $(garm_cli repository list --format json | jq -r --arg c "${CREDENTIALS_NAME}" '(. // [])[] | select(.credentials_name == $c) | .id'); do
    log "deleting repository ${id}"
    garm_cli repository delete "${id}" >/dev/null || warn "repository delete failed for ${id}"
  done

  # --- credentials ------------------------------------------------------------------------------
  cred_id="$(garm_cli github credentials list --format json | jq -r --arg n "${CREDENTIALS_NAME}" '(. // [])[] | select(.name == $n) | .id')"
  if [[ -n "${cred_id}" ]]; then
    log "deleting credentials ${CREDENTIALS_NAME}"
    garm_cli github credentials delete "${cred_id}" >/dev/null || warn "credentials delete failed"
  fi
else
  warn "garm is not running or garm-cli is not logged in; skipping the GARM-side cleanup"
fi

# --- stack ------------------------------------------------------------------------------------------
log "stopping the stack"
if [[ "${purge}" == true ]]; then compose down -v --remove-orphans; else compose down --remove-orphans; fi

# --- anything the provider left on the host (label-scoped, never a global prune) -------------------
leftover="$(docker ps -aq --filter label=garm.docker/managed=true)"
if [[ -n "${leftover}" ]]; then
  log "removing leftover provider containers"
  # shellcheck disable=SC2086
  docker rm -f ${leftover} >/dev/null
fi
leftover="$(docker network ls -q --filter label=garm.docker/managed=true)"
if [[ -n "${leftover}" ]]; then
  log "removing leftover per-job networks"
  # shellcheck disable=SC2086
  docker network rm ${leftover} >/dev/null
fi
if [[ "${purge}" == true ]]; then
  leftover="$(docker volume ls -q --filter label=garm.docker/managed=true; docker volume ls -q --filter label=garm.docker/cache=true)"
  if [[ -n "${leftover}" ]]; then
    log "removing provider volumes (job workspaces and caches)"
    # shellcheck disable=SC2086
    docker volume rm ${leftover} >/dev/null
  fi
fi

remaining="$(docker ps -a --filter name='^garm' --format '  container {{.Names}} ({{.Status}})'
  docker ps -a --filter label=garm.docker/managed=true --format '  container {{.Names}} ({{.Status}})'
  docker network ls --filter label=garm.docker/managed=true --format '  network {{.Name}}'
  docker volume ls --filter label=garm.docker/managed=true --format '  volume {{.Name}}'
  docker volume ls --filter label=garm.docker/cache=true --format '  volume {{.Name}} (cache, kept; use --purge)'
  docker volume ls --filter label=com.docker.compose.project=garm --format '  volume {{.Name}} (DB/CLI profile, kept; use --purge)')"
if [[ -n "${remaining}" ]]; then
  log "done. GARM-related Docker resources still present:"
  printf '%s\n' "${remaining}" | sort -u
else
  log "done. No GARM-related containers, networks or volumes remain."
fi
