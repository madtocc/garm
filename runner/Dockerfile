# Runner image for garm-provider-docker with a current GitHub Actions runner.
#
# The provider's published image (ghcr.io/tzuh-hsu/garm-runner-noble) ships the
# runner version its digest-pinned upstream base was built with, and lags behind
# GitHub's releases. GitHub enforces a minimum runner version: a self-hosted
# runner not updated within 30 days of a newer release stops receiving jobs
# while still registering and showing as online/idle ("GitHub Actions: Minimum
# version enforcement timeline for self-hosted runners", changelog 2026-06-12,
# https://github.blog/changelog/2026-06-12-github-actions-minimum-version-enforcement-timeline-for-self-hosted-runners/).
# Observed live on 2026-11-07: runner 2.336.0 sat "Listening for Jobs" forever
# while 2.338.2 took the same queued job within seconds.
#
# This image keeps everything from the provider image (entrypoint, sudo, Docker
# CLI, cache layout, garm.docker/os-release label) and only swaps
# /actions-runner for the pinned actions/runner release for the build
# architecture, verified against the SHA-256 published in the release notes.
#
# Built by scripts/build-runner-image.sh, which fills in the ARGs:
#   docker build -t garm-runner-noble:2.338.2 --build-arg RUNNER_VERSION=2.338.2 \
#     --build-arg RUNNER_SHA256_ARM64=<sha> --build-arg RUNNER_SHA256_X64=<sha> runner/
ARG BASE_IMAGE=ghcr.io/tzuh-hsu/garm-runner-noble:v0.2.8
FROM ${BASE_IMAGE}

ARG RUNNER_VERSION=2.338.2
ARG RUNNER_SHA256_X64
ARG RUNNER_SHA256_ARM64
ARG TARGETARCH

USER root
RUN set -eu; \
    case "${TARGETARCH}" in \
      amd64) arch=x64;   sha="${RUNNER_SHA256_X64}" ;; \
      arm64) arch=arm64; sha="${RUNNER_SHA256_ARM64}" ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    [ -n "${sha}" ] || { echo "missing RUNNER_SHA256 build arg for ${arch}" >&2; exit 1; }; \
    cd /tmp; \
    curl -fsSLo runner.tgz "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-${arch}-${RUNNER_VERSION}.tar.gz"; \
    echo "${sha}  runner.tgz" | sha256sum -c -; \
    rm -rf /actions-runner/bin /actions-runner/externals; \
    tar -xzf runner.tgz -C /actions-runner; \
    rm -f runner.tgz; \
    chown -R runner:runner /actions-runner; \
    /actions-runner/bin/Runner.Listener --version
