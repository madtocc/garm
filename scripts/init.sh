#!/usr/bin/env bash
# One-time local setup (idempotent):
#   - garm/config.toml and garm/garm-provider-docker.toml from their .example
#     files, with a fresh 32-char DB passphrase and JWT secret
#   - .env from .env.example (plus a random admin password)
#   - runner and DinD images pinned by their multi-arch index digest
#
#   scripts/init.sh          # create what is missing, keep what exists
#   scripts/init.sh --repin  # re-resolve the image digests (upgrades)
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# Tags the digests are resolved from. The runner tag tracks the provider
# version baked into garm/Dockerfile; docker:dind is what the provider author
# pins in their own gate. Override per run, e.g. DIND_IMAGE_SOURCE=docker:28-dind.
RUNNER_IMAGE_SOURCE="${RUNNER_IMAGE_SOURCE:-ghcr.io/tzuh-hsu/garm-runner-noble:v0.2.8}"
DIND_IMAGE_SOURCE="${DIND_IMAGE_SOURCE:-docker:dind}"

repin=false
case "${1:-}" in
  "") ;;
  --repin) repin=true ;;
  -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
  *) die "unknown argument: $1 (try --repin)" ;;
esac

need docker
need openssl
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

# --- image digests -------------------------------------------------------------
# Index (manifest-list) digest, so one pin serves amd64 and arm64 hosts.
index_digest() {
  local ref="$1" digest
  # The first "digest" in the JSON is the index's own (it precedes "manifests").
  digest="$(docker buildx imagetools inspect "${ref}" --format '{{json .Manifest}}' 2>/dev/null \
    | grep -m1 -oE '"digest": *"sha256:[0-9a-f]{64}"' | grep -oE 'sha256:[0-9a-f]{64}')" \
    || die "could not resolve ${ref}; is the registry reachable?"
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || die "unexpected digest for ${ref}: ${digest}"
  printf '%s' "${digest}"
}

repo_of() { printf '%s' "${1%%@*}" | sed 's/:[^/]*$//'; }   # strip tag, keep registry/path

provider_cfg=garm/garm-provider-docker.toml
if [[ -f "${provider_cfg}" && "${repin}" == false ]]; then
  log "${provider_cfg} exists, keeping it (use --repin to refresh digests)"
else
  log "resolving ${RUNNER_IMAGE_SOURCE}"
  runner_digest="$(index_digest "${RUNNER_IMAGE_SOURCE}")"
  log "resolving ${DIND_IMAGE_SOURCE}"
  dind_digest="$(index_digest "${DIND_IMAGE_SOURCE}")"
  runner_pinned="$(repo_of "${RUNNER_IMAGE_SOURCE}")@${runner_digest}"
  dind_pinned="$(repo_of "${DIND_IMAGE_SOURCE}")@${dind_digest}"

  if [[ -f "${provider_cfg}" ]]; then
    # --repin on an existing (possibly hand-edited) file: swap only the two image lines.
    tmp="$(mktemp "${provider_cfg}.XXXXXX")"
    awk -v r="${runner_pinned}" -v d="${dind_pinned}" -v rt="${RUNNER_IMAGE_SOURCE}" -v dt="${DIND_IMAGE_SOURCE}" -v today="$(date +%Y-%m-%d)" '
      /^runner_image[[:space:]]*=/ { print "runner_image = \"" r "\""; next }
      /^dind_image[[:space:]]*=/   { print "dind_image = \"" d "\""; next }
      /Resolved tag: / && /runner/ { sub(/Resolved tag: .*/, "Resolved tag: " rt " (" today ")") }
      /Resolved tag: / && /sidecar/ { sub(/Resolved tag: .*/, "Resolved tag: " dt " (" today ")") }
      { print }' "${provider_cfg}" > "${tmp}"
    mv "${tmp}" "${provider_cfg}"
    log "re-pinned images in ${provider_cfg}"
  else
    cp garm/garm-provider-docker.toml.example "${provider_cfg}"
    replace_in_file "${provider_cfg}" "__RUNNER_IMAGE__" "${runner_pinned}"
    replace_in_file "${provider_cfg}" "__DIND_IMAGE__" "${dind_pinned}"
    replace_in_file "${provider_cfg}" "__RUNNER_IMAGE_TAG__" "${RUNNER_IMAGE_SOURCE} ($(date +%Y-%m-%d))"
    replace_in_file "${provider_cfg}" "__DIND_IMAGE_TAG__" "${DIND_IMAGE_SOURCE} ($(date +%Y-%m-%d))"
    log "wrote ${provider_cfg}"
  fi
  printf '    runner_image = %s\n    dind_image   = %s\n' "${runner_pinned}" "${dind_pinned}"
  if [[ "${repin}" == true ]] && docker inspect garm >/dev/null 2>&1; then
    log "garm is running; the new pins apply after: docker compose restart garm"
  fi
fi

log "done. Next: edit .env (GitHub section), then: docker compose up -d --build && scripts/bootstrap.sh"
