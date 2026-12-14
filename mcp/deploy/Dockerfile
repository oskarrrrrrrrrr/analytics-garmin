# syntax=docker/dockerfile:1
#
# health_mcp container image (planning artefact, see docs/MCP-ORACLE.md).
#
# Build from the REPOSITORY ROOT: the mcp package depends on the analytics
# library one directory up (`openstrap_analytics: path: ..`), so the build
# context must contain both.
#
#   docker build -f mcp/deploy/Dockerfile -t health-mcp .
#
# Oracle A1 is arm64. Build on the VM itself, or cross-build with
#   docker buildx build --platform linux/arm64 -f mcp/deploy/Dockerfile -t health-mcp .
# (dart:stable is multi-arch; under QEMU emulation the AOT compile is slow but works).
#
# BuildKit picks up mcp/deploy/Dockerfile.dockerignore automatically for this
# Dockerfile; it allow-lists only the sources needed, so no token files, GDPR
# exports or caches can leak into the build context.

############################ build stage ############################
# Pin both base images by digest before a real deployment, e.g.
#   FROM dart:stable@sha256:<digest> AS build
# (`docker buildx imagetools inspect dart:stable` prints the current digest),
# and bump the digests deliberately. Tags alone can change under you.
FROM dart:stable AS build

WORKDIR /src
# Dependency resolution first, so code edits do not invalidate the pub cache layer.
COPY pubspec.yaml ./pubspec.yaml
COPY mcp/pubspec.yaml mcp/pubspec.lock ./mcp/
# The path dependency needs the parent's lib/ to resolve; copy it before pub get.
COPY lib ./lib
WORKDIR /src/mcp
RUN dart pub get --enforce-lockfile

COPY mcp/bin ./bin
COPY mcp/lib ./lib
RUN mkdir -p /out && dart compile exe bin/health_mcp.dart -o /out/health_mcp

############################ runtime stage ##########################
# debian:bookworm-slim rather than scratch + /runtime/ on purpose:
#  * the server restricts its secret files with `chmod` via Process.runSync
#    (mcp/lib/src/paths.dart). On scratch there is no chmod binary, the call
#    fails silently and token files would keep default permissions.
#  * tzdata is needed so TZ resolves to a real zone (the evaluation keys days
#    by local date).
#  * bash is present, which lets the HEALTHCHECK below probe /healthz without
#    installing curl or wget.
FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 healthmcp \
 && useradd --system --uid 10001 --gid healthmcp --home-dir /nonexistent \
      --no-create-home --shell /usr/sbin/nologin healthmcp \
 && mkdir -p /config /data \
 && chown healthmcp:healthmcp /config /data \
 && chmod 700 /config /data

COPY --from=build /out/health_mcp /usr/local/bin/health_mcp

ENV HEALTH_MCP_CONFIG_DIR=/config \
    HEALTH_MCP_DATA_DIR=/data \
    TZ=Europe/Berlin
# Optional (not set here on purpose):
#   HEALTH_MCP_AUTO_SYNC_MINUTES  default 60; 0 or negative disables auto-sync
#   HEALTH_MCP_HTTP_TOKEN         overrides /config/http_bearer_token; prefer the
#                                 file, env vars show up in `docker inspect`.

# /config: garmin_tokens.json, http_bearer_token, profile.json (secrets, 0600)
# /data:   day cache and sync state (health data)
VOLUME ["/config", "/data"]

USER healthmcp:healthmcp
EXPOSE 8765

# Liveness only: /healthz is unauthenticated and returns "ok" with no data.
HEALTHCHECK --interval=60s --timeout=5s --start-period=10s --retries=3 \
  CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8765 && printf 'GET /healthz HTTP/1.0\\r\\nHost: localhost\\r\\n\\r\\n' >&3 && grep -q '^ok' <&3"]

ENTRYPOINT ["/usr/local/bin/health_mcp"]
# 0.0.0.0 is needed INSIDE the container so Docker's port forward can reach it.
# Publish the port on the host's loopback only, never on all interfaces:
#   docker run -d --name health-mcp --restart unless-stopped \
#     -p 127.0.0.1:8765:8765 \
#     -v health-mcp-config:/config -v health-mcp-data:/data \
#     health-mcp
# Caddy on the host then proxies https://HOST/mcp -> 127.0.0.1:8765.
# Add "--allow-host", "health.example.com" (the Caddy hostname). Never add
# "--no-auth": the server refuses it on 0.0.0.0 anyway, and behind a proxy it
# would serve anyone without a token.
CMD ["serve", "--http", "--host", "0.0.0.0", "--port", "8765"]
