#!/usr/bin/env bash
# Build the local runner image: the provider's runner image with a current
# GitHub Actions runner (see runner/Dockerfile for why).
#
#   scripts/build-runner-image.sh                      # latest actions/runner release
#   scripts/build-runner-image.sh --runner-version 2.338.2
#
# Needs network (GitHub API + release download, ~200 MB) and about a minute.
# Prints progress on stderr and the resulting image name on stdout, so
# scripts/init.sh can capture it. Then: docker compose restart garm.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

version=latest
while [[ $# -gt 0 ]]; do
  case "$1" in
    --runner-version) version="${2:-}"; shift 2 ;;
    --runner-version=*) version="${1#*=}"; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ "${version}" == latest || "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--runner-version must be X.Y.Z"

need docker
need curl
need jq
docker buildx version >/dev/null 2>&1 || die "docker buildx is required"

log "looking up actions/runner release ${version}" >&2
release="$(runner_release_json "${version}")"
version="$(jq -r '.tag_name' <<<"${release}" | sed 's/^v//')"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected tag in release JSON"
published="$(jq -r '.published_at' <<<"${release}")"

# Checksums are embedded in the release notes as HTML comments:
#   <!-- BEGIN SHA linux-arm64 -->671...<!-- END SHA linux-arm64 -->
sha_of() {
  jq -r '.body' <<<"${release}" | grep -oE "BEGIN SHA ${1} -->[0-9a-f]{64}" | head -1 | grep -oE '[0-9a-f]{64}' || true
}
sha_x64="$(sha_of linux-x64)"
sha_arm64="$(sha_of linux-arm64)"
[[ ${#sha_x64} -eq 64 && ${#sha_arm64} -eq 64 ]] || die "could not find the linux-x64/linux-arm64 SHA-256 in the v${version} release notes"
log "runner v${version} (released ${published}); sha256 x64=${sha_x64:0:12}... arm64=${sha_arm64:0:12}..." >&2

log "resolving base image ${RUNNER_BASE_IMAGE}" >&2
base_pinned="$(repo_of "${RUNNER_BASE_IMAGE}")@$(index_digest "${RUNNER_BASE_IMAGE}")"

image="${LOCAL_RUNNER_REPO}:${version}"
log "building ${image} from ${base_pinned} (host architecture)" >&2
docker build --pull \
  --build-arg "BASE_IMAGE=${base_pinned}" \
  --build-arg "RUNNER_VERSION=${version}" \
  --build-arg "RUNNER_SHA256_X64=${sha_x64}" \
  --build-arg "RUNNER_SHA256_ARM64=${sha_arm64}" \
  --label "org.opencontainers.image.base.name=${RUNNER_BASE_IMAGE}" \
  --label "org.opencontainers.image.base.digest=${base_pinned##*@}" \
  --label "pellar.runner-version=${version}" \
  -t "${image}" "${REPO_ROOT}/runner" >&2

got="$(runner_version_of_image "${image}")"
[[ "${got}" == "${version}" ]] || die "built image reports runner ${got:-?}, expected ${version}"
log "ok: ${image} runs Runner.Listener ${got}" >&2
printf '%s\n' "${image}"
