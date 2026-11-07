#!/usr/bin/env bash
# One-time local setup (idempotent):
#   - garm/config.toml and garm/garm-provider-docker.toml from their .example
#     files, with a fresh 32-char DB passphrase and JWT secret
#   - .env from .env.example (plus a random admin password)
#   - the local runner image (scripts/build-runner-image.sh, current GitHub
#     Actions runner on the provider's image) and the DinD image pinned by digest
#
#   scripts/init.sh          # create what is missing, keep what exists
#   scripts/init.sh --repin  # rebuild the runner image, re-resolve the DinD digest
#
# Env: RUNNER_IMAGE_SOURCE (provider base image tag), RUNNER_VERSION (X.Y.Z,
# default latest release), DIND_IMAGE_SOURCE (default docker:dind).
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

DIND_IMAGE_SOURCE="${DIND_IMAGE_SOURCE:-docker:dind}"

repin=false
case "${1:-}" in
  "") ;;
  --repin) repin=true ;;
  -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
  *) die "unknown argument: $1 (try --repin)" ;;
esac

need docker
need openssl
need curl
need jq
docker buildx version >/dev/null 2>&1 || die "docker buildx is required to resolve image digests"

cd "${REPO_ROOT}"

# --- secrets -----------------------------------------------------------------
rand_hex() { openssl rand -hex "$1"; }   # 2 chars per byte

# Replace a literal placeholder in a file (portable: no sed -i).
replace_in_file() {
  local file="$1" from="$2" to="$3" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  # shellcheck disable=SC2064  # expand now: remove this temp file if we die mid-way
  trap "rm -f '${tmp}'" EXIT
  awk -v from="${from}" -v to="${to}" '{
    out = ""; rest = $0
    while ((i = index(rest, from)) > 0) { out = out substr(rest, 1, i-1) to; rest = substr(rest, i+length(from)) }
    print out rest
  }' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

if [[ -f garm/config.toml ]]; then
  log "garm/config.toml exists, keeping it"
else
  cp garm/config.toml.example garm/config.toml
  replace_in_file garm/config.toml "__DB_PASSPHRASE__" "$(rand_hex 16)"   # 32 chars, as GARM requires
  replace_in_file garm/config.toml "__JWT_SECRET__" "$(rand_hex 32)"
  chmod 600 garm/config.toml
  log "wrote garm/config.toml (new DB passphrase and JWT secret)"
fi

if [[ -f .env ]]; then
  log ".env exists, keeping it"
else
  cp .env.example .env
  replace_in_file .env "GARM_ADMIN_PASSWORD=" "GARM_ADMIN_PASSWORD=$(rand_hex 16)"
  chmod 600 .env
  log "wrote .env (random admin password); fill in the GitHub section before scripts/bootstrap.sh"
fi

mkdir -p secrets
chmod 700 secrets

# --- images -------------------------------------------------------------------------
provider_cfg=garm/garm-provider-docker.toml
if [[ -f "${provider_cfg}" && "${repin}" == false ]]; then
  log "${provider_cfg} exists, keeping it (use --repin to rebuild the runner image and refresh the DinD digest)"
else
  build_args=()
  [[ -n "${RUNNER_VERSION:-}" ]] && build_args=(--runner-version "${RUNNER_VERSION}")
  log "building the runner image (scripts/build-runner-image.sh${build_args[*]:+ ${build_args[*]}})"
  # ${arr[@]+"${arr[@]}"}: an empty array is "unbound" for bash 3.2 (macOS) under set -u.
  runner_image="$("${REPO_ROOT}/scripts/build-runner-image.sh" ${build_args[@]+"${build_args[@]}"})"
  [[ -n "${runner_image}" ]] || die "build-runner-image.sh produced no image name"
  log "resolving ${DIND_IMAGE_SOURCE}"
  dind_pinned="$(repo_of "${DIND_IMAGE_SOURCE}")@$(index_digest "${DIND_IMAGE_SOURCE}")"
  runner_note="Built $(date +%Y-%m-%d) from ${RUNNER_BASE_IMAGE} with actions/runner ${runner_image##*:}"
  dind_tag_note="${DIND_IMAGE_SOURCE} ($(date +%Y-%m-%d))"
  dind_note="Resolved tag: ${dind_tag_note}"

  if [[ -f "${provider_cfg}" ]]; then
    # --repin on an existing (possibly hand-edited) file: swap only the image lines.
    tmp="$(mktemp "${provider_cfg}.XXXXXX")"
    awk -v r="${runner_image}" -v d="${dind_pinned}" -v rn="${runner_note}" -v dn="${dind_note}" '
      /^runner_image[[:space:]]*=/ { print "runner_image = \"" r "\""; next }
      /^dind_image[[:space:]]*=/   { print "dind_image = \"" d "\""; next }
      /^# (Built [0-9-]+ from|Resolved tag: ghcr)/ { print "# " rn; next }
      /Resolved tag: / && /sidecar/ { sub(/Resolved tag: .*/, dn) }
      { print }' "${provider_cfg}" > "${tmp}"
    mv "${tmp}" "${provider_cfg}"
    grep -q '^allow_unpinned_runner_image[[:space:]]*=[[:space:]]*true' "${provider_cfg}" \
      || warn "${provider_cfg} lacks 'allow_unpinned_runner_image = true'; the local image needs it (see the .example file)"
    log "re-pinned images in ${provider_cfg}"
  else
    cp garm/garm-provider-docker.toml.example "${provider_cfg}"
    replace_in_file "${provider_cfg}" "__RUNNER_IMAGE__" "${runner_image}"
    replace_in_file "${provider_cfg}" "__DIND_IMAGE__" "${dind_pinned}"
    replace_in_file "${provider_cfg}" "__RUNNER_IMAGE_TAG__" "${runner_note}"
    replace_in_file "${provider_cfg}" "__DIND_IMAGE_TAG__" "${dind_tag_note}"
    chmod 600 "${provider_cfg}"
    log "wrote ${provider_cfg}"
  fi
  printf '    runner_image = %s (local build, see runner/Dockerfile)\n    dind_image   = %s\n' "${runner_image}" "${dind_pinned}"
  if [[ "${repin}" == true ]] && docker inspect garm >/dev/null 2>&1; then
    log "garm is running; the new images apply after: docker compose restart garm"
  fi
fi

log "done. Next: edit .env (GitHub section), then: docker compose up -d --build && scripts/bootstrap.sh"
