# GARM v0.2.1 plus the Docker provider binary.
#
# Both base images are multi-arch (linux/amd64 + linux/arm64), so the same
# Dockerfile builds on an arm64 Mac (Docker Desktop) and an x86_64 VPS with no
# arch-specific downloads. The provider image exists only to carry the static
# binary; GARM execs it as a subprocess, it never runs as a container.
#
# Versions (see README "Versions"):
#   GARM      v0.2.1  (2026-05-08)  ghcr.io/cloudbase/garm
#   provider  v0.2.8  (2026-11-03)  ghcr.io/tzuh-hsu/garm-provider-docker
FROM ghcr.io/tzuh-hsu/garm-provider-docker:v0.2.8 AS provider

FROM ghcr.io/cloudbase/garm:v0.2.1

COPY --from=provider /garm-provider-docker /opt/garm/providers.d/garm-provider-docker

# SQLite database lives here (named volume in docker-compose.yml).
RUN mkdir -p /var/lib/garm

# garm-cli keeps its profile (controller URL + admin JWT) in
# /root/.local/share/garm-cli/config.toml; docker-compose.yml persists that
# directory in a named volume so scripts/garm-cli survives `docker compose down`.
RUN mkdir -p /root/.local/share/garm-cli

# Inherited from the base image: ENTRYPOINT ["/bin/garm", "-config", "/etc/garm/config.toml"]
