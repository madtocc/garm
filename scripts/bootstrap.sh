#!/usr/bin/env bash
# Idempotent first-time setup of the running GARM instance, driven by .env:
#   1. start the stack if needed and wait for it to be healthy
#   2. create the admin user (garm-cli init) or re-attach the CLI profile
#   3. set the controller URLs (loopback: GARM and the provider share a container)
#   4. add the GitHub credentials (GitHub App, or a PAT for a repo-level first run)
#   5. add the organisation (GARM_GITHUB_ORG) or repository (GARM_GITHUB_REPO)
#   6. create the scale set workflows target with `runs-on: <GARM_SCALESET_NAME>`
# Safe to re-run: every step checks before it creates. Secrets are never printed.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need docker
need jq
cd "${REPO_ROOT}"
[[ -f garm/config.toml && -f garm/garm-provider-docker.toml ]] || die "config files missing; run scripts/init.sh first"
load_env

# --- validate .env before touching anything --------------------------------------
GARM_API_URL="http://127.0.0.1:9997"
CREDENTIALS_NAME="${GARM_GITHUB_CREDENTIALS_NAME:-github}"
SCALESET_NAME="${GARM_SCALESET_NAME:-pellar-linux}"
MIN_IDLE="${GARM_MIN_IDLE_RUNNERS:-0}"
MAX_RUNNERS="${GARM_MAX_RUNNERS:-2}"
OS_ARCH="${GARM_OS_ARCH:-}"
PROVIDER_NAME="docker"

[[ -n "${GARM_ADMIN_USERNAME:-}" && -n "${GARM_ADMIN_PASSWORD:-}" && -n "${GARM_ADMIN_EMAIL:-}" ]] \
  || die "GARM_ADMIN_USERNAME, GARM_ADMIN_EMAIL and GARM_ADMIN_PASSWORD must be set in .env"

auth_type=""
if [[ -n "${GARM_GITHUB_APP_ID:-}" || -n "${GARM_GITHUB_APP_INSTALLATION_ID:-}" ]]; then
  [[ -n "${GARM_GITHUB_APP_ID:-}" && -n "${GARM_GITHUB_APP_INSTALLATION_ID:-}" ]] \
    || die "set both GARM_GITHUB_APP_ID and GARM_GITHUB_APP_INSTALLATION_ID in .env (docs/github-app.md)"
  key_path="${GARM_GITHUB_APP_PRIVATE_KEY_PATH:-}"
  [[ -n "${key_path}" ]] || die "GARM_GITHUB_APP_PRIVATE_KEY_PATH is empty in .env"
  [[ -r "${key_path}" ]] || die "GitHub App private key not readable: ${key_path} (docs/github-app.md)"
  grep -q 'PRIVATE KEY' "${key_path}" || die "${key_path} does not look like a PEM private key"
  auth_type="app"
  [[ -z "${GARM_GITHUB_PAT:-}" ]] || warn "GARM_GITHUB_PAT is also set; the GitHub App wins"
elif [[ -n "${GARM_GITHUB_PAT:-}" ]]; then
  auth_type="pat"
else
  die "no GitHub credentials in .env: fill in GARM_GITHUB_APP_ID + GARM_GITHUB_APP_INSTALLATION_ID + GARM_GITHUB_APP_PRIVATE_KEY_PATH (docs/github-app.md) or GARM_GITHUB_PAT (docs/first-run.md)"
fi

entity_kind=""
if [[ -n "${GARM_GITHUB_ORG:-}" && -n "${GARM_GITHUB_REPO:-}" ]]; then
  die "set either GARM_GITHUB_ORG or GARM_GITHUB_REPO in .env, not both"
elif [[ -n "${GARM_GITHUB_ORG:-}" ]]; then
  entity_kind="organization"
elif [[ -n "${GARM_GITHUB_REPO:-}" ]]; then
  [[ "${GARM_GITHUB_REPO}" == */* ]] || die "GARM_GITHUB_REPO must be owner/name"
  entity_kind="repository"
  repo_owner="${GARM_GITHUB_REPO%%/*}"
  repo_name="${GARM_GITHUB_REPO#*/}"
else
  die "set GARM_GITHUB_ORG (org-level runners) or GARM_GITHUB_REPO=owner/name in .env"
fi

[[ "${MIN_IDLE}" =~ ^[0-9]+$ && "${MAX_RUNNERS}" =~ ^[1-9][0-9]*$ ]] || die "GARM_MIN_IDLE_RUNNERS / GARM_MAX_RUNNERS must be integers"
if [[ -z "${OS_ARCH}" ]]; then OS_ARCH="$(daemon_arch)"; fi
[[ "${OS_ARCH}" == amd64 || "${OS_ARCH}" == arm64 ]] || die "GARM_OS_ARCH must be amd64 or arm64"

# --- 1. stack ----------------------------------------------------------------------
if [[ "$(garm_container_state)" != running* ]]; then
  log "starting the stack"
  compose up -d
fi
log "waiting for garm to be healthy"
wait_for_garm 120

# --- 2. admin user / CLI profile ------------------------------------------------------
if garm_cli controller show >/dev/null 2>&1; then
  log "garm-cli is logged in"
elif garm_cli profile list 2>/dev/null | grep -q 'garm'; then
  log "refreshing the garm-cli login"
  garm_cli profile login --username "${GARM_ADMIN_USERNAME}" --password "${GARM_ADMIN_PASSWORD}" >/dev/null
else
  log "initialising GARM (admin user ${GARM_ADMIN_USERNAME})"
  if ! out="$(garm_cli init --name garm --url "${GARM_API_URL}" \
        --username "${GARM_ADMIN_USERNAME}" --email "${GARM_ADMIN_EMAIL}" --password "${GARM_ADMIN_PASSWORD}" \
        --metadata-url "${GARM_API_URL}/api/v1/metadata" --callback-url "${GARM_API_URL}/api/v1/callbacks" \
        --webhook-url "${GARM_API_URL}/webhooks" --agent-url "${GARM_API_URL}/agent" 2>&1)"; then
    if grep -q 'status 409' <<<"${out}"; then
      # Already initialised (e.g. the garm-cli volume was removed): just log in.
      log "GARM is already initialised; re-creating the garm-cli profile"
      garm_cli profile add --name garm --url "${GARM_API_URL}" \
        --username "${GARM_ADMIN_USERNAME}" --password "${GARM_ADMIN_PASSWORD}" >/dev/null
    else
      die "garm-cli init failed: ${out}"
    fi
  fi
fi
garm_cli controller show >/dev/null || die "garm-cli cannot talk to GARM after login"

# --- 3. controller URLs -----------------------------------------------------------------
# The provider fetches JIT credentials from the metadata URL and posts runner
# status to the callback URL from inside the GARM container, and only allows
# plain http:// to a loopback host. Runners never talk to GARM directly.
log "setting controller URLs to ${GARM_API_URL}"
garm_cli controller update \
  --metadata-url "${GARM_API_URL}/api/v1/metadata" \
  --callback-url "${GARM_API_URL}/api/v1/callbacks" \
  --webhook-url "${GARM_API_URL}/webhooks" \
  --agent-url "${GARM_API_URL}/agent" >/dev/null

# --- 4. GitHub credentials -----------------------------------------------------------------
existing_cred="$(garm_cli github credentials list --format json | jq -r --arg n "${CREDENTIALS_NAME}" '(. // [])[] | select(.name == $n) | .["auth-type"] // .auth_type // "?"')"
if [[ -n "${existing_cred}" ]]; then
  log "credentials '${CREDENTIALS_NAME}' already exist (type ${existing_cred}); keeping them"
elif [[ "${auth_type}" == app ]]; then
  log "adding GitHub App credentials '${CREDENTIALS_NAME}' (app id ${GARM_GITHUB_APP_ID})"
  # garm-cli reads the PEM from its own filesystem, so copy it into the
  # container for the duration of one command, then remove it again.
  compose cp "${key_path}" garm:/tmp/github-app.pem
  if ! garm_cli github credentials add --name "${CREDENTIALS_NAME}" \
        --description "GitHub App for self-hosted runners" --endpoint github.com \
        --auth-type app --app-id "${GARM_GITHUB_APP_ID}" \
        --app-installation-id "${GARM_GITHUB_APP_INSTALLATION_ID}" \
        --private-key-path /tmp/github-app.pem >/dev/null; then
    compose exec -T garm rm -f /tmp/github-app.pem
    die "adding GitHub App credentials failed"
  fi
  compose exec -T garm rm -f /tmp/github-app.pem
else
  log "adding PAT credentials '${CREDENTIALS_NAME}'"
  garm_cli github credentials add --name "${CREDENTIALS_NAME}" \
    --description "PAT for self-hosted runners (first run)" --endpoint github.com \
    --auth-type pat --pat-oauth-token "${GARM_GITHUB_PAT}" >/dev/null \
    || die "adding PAT credentials failed"
fi

# --- 5. entity -----------------------------------------------------------------------------------
if [[ "${entity_kind}" == organization ]]; then
  entity_id="$(garm_cli organization list --format json | jq -r --arg n "${GARM_GITHUB_ORG}" '(. // [])[] | select(.name == $n) | .id')"
  if [[ -n "${entity_id}" ]]; then
    log "organization ${GARM_GITHUB_ORG} already registered (${entity_id})"
  else
    log "registering organization ${GARM_GITHUB_ORG}"
    garm_cli organization add --name "${GARM_GITHUB_ORG}" --credentials "${CREDENTIALS_NAME}" \
      --random-webhook-secret >/dev/null || die "organization add failed (are the credentials installed on ${GARM_GITHUB_ORG} with 'Self-hosted runners: Read & write'?)"
    entity_id="$(garm_cli organization list --format json | jq -r --arg n "${GARM_GITHUB_ORG}" '(. // [])[] | select(.name == $n) | .id')"
  fi
  entity_flag=(--org "${entity_id}")
else
  entity_id="$(garm_cli repository list --format json | jq -r --arg o "${repo_owner}" --arg n "${repo_name}" '(. // [])[] | select(.owner == $o and .name == $n) | .id')"
  if [[ -n "${entity_id}" ]]; then
    log "repository ${GARM_GITHUB_REPO} already registered (${entity_id})"
  else
    log "registering repository ${GARM_GITHUB_REPO}"
    garm_cli repository add --owner "${repo_owner}" --name "${repo_name}" --credentials "${CREDENTIALS_NAME}" \
      --random-webhook-secret >/dev/null || die "repository add failed (does the token have access to ${GARM_GITHUB_REPO}?)"
    entity_id="$(garm_cli repository list --format json | jq -r --arg o "${repo_owner}" --arg n "${repo_name}" '(. // [])[] | select(.owner == $o and .name == $n) | .id')"
  fi
  entity_flag=(--repo "${entity_id}")
fi
[[ -n "${entity_id}" ]] || die "could not determine the entity id after registering it"

# --- 6. scale set ------------------------------------------------------------------------------
scaleset_id="$(garm_cli scaleset list --format json | jq -r --arg n "${SCALESET_NAME}" '(. // [])[] | select(.name == $n) | .id')"
if [[ -n "${scaleset_id}" ]]; then
  log "scale set ${SCALESET_NAME} already exists (id ${scaleset_id})"
else
  log "creating scale set ${SCALESET_NAME} (os ${OS_ARCH}, min idle ${MIN_IDLE}, max ${MAX_RUNNERS}, DinD privileged-sidecar)"
  # --image/--flavor are mandatory for garm-cli but ignored by this provider:
  # the image comes from garm-provider-docker.toml, DinD from extra_specs.
  garm_cli scaleset add "${entity_flag[@]}" \
    --provider-name "${PROVIDER_NAME}" --name "${SCALESET_NAME}" \
    --image unused --flavor unused \
    --os-type linux --os-arch "${OS_ARCH}" \
    --min-idle-runners "${MIN_IDLE}" --max-runners "${MAX_RUNNERS}" \
    --extra-specs '{"dind_mode":"privileged-sidecar"}' \
    --enabled >/dev/null || die "scaleset add failed"
  scaleset_id="$(garm_cli scaleset list --format json | jq -r --arg n "${SCALESET_NAME}" '(. // [])[] | select(.name == $n) | .id')"
fi

# --- summary -------------------------------------------------------------------------------------------
cat <<SUMMARY

Done.
  GARM API / UI      ${GARM_API_URL}/ui/  (admin user: ${GARM_ADMIN_USERNAME})
  credentials        ${CREDENTIALS_NAME} (${auth_type})
  ${entity_kind}$(printf '%*s' $(( 19 - ${#entity_kind} )) '')${GARM_GITHUB_ORG:-${GARM_GITHUB_REPO:-}} (id ${entity_id})
  scale set          ${SCALESET_NAME} (id ${scaleset_id}, ${OS_ARCH}, min idle ${MIN_IDLE}, max ${MAX_RUNNERS})

Point a workflow at it with:   runs-on: ${SCALESET_NAME}
Watch it with:                 scripts/status.sh
SUMMARY
