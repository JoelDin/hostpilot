# syntax=docker/dockerfile:1
#
# hostpilot MCP server image (also contains the hostpilot CLI).
#
#   docker build -t hostpilot-mcp:dev .
#   docker run -i --rm hostpilot-mcp:dev --version
#
# stdio is the default transport: always run it with `-i` (stdin) and NEVER with `-t`
# (a TTY corrupts the JSON-RPC stream). See docs/mcp.md for the volume mounts.

ARG PYTHON_VERSION=3.13
ARG UV_VERSION=0.14

FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

# ---------------------------------------------------------------------------------------
# build: sdist -> wheel (the wheel bundles the bash CLI: hostpilot, lib/, remote/, ...),
# then install it into a self-contained virtualenv that is copied into the runtime image.
# ---------------------------------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim AS build
COPY --from=uv /uv /usr/local/bin/uv
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_NO_CACHE=1
WORKDIR /src
COPY . .
# `uv build` builds the sdist first and the wheel from that sdist, so this also proves the
# sdist is complete. The venv uses the base image's /usr/local/bin/python, which is the
# same path in the runtime stage.
RUN uv build --out-dir /dist \
 && uv venv /opt/hostpilot \
 && uv pip install --python /opt/hostpilot/bin/python /dist/*.whl \
 && /opt/hostpilot/bin/hostpilot-mcp --version

# ---------------------------------------------------------------------------------------
# runtime
# ---------------------------------------------------------------------------------------
FROM python:${PYTHON_VERSION}-slim

ARG VERSION=1.2.0
ARG REVISION=unknown
LABEL org.opencontainers.image.title="hostpilot-mcp" \
      org.opencontainers.image.description="MCP server for hostpilot: let AI assistants inspect (and, when explicitly allowed, operate) Linux and Windows servers over SSH" \
      org.opencontainers.image.source="https://github.com/JoelDin/hostpilot" \
      org.opencontainers.image.url="https://github.com/JoelDin/hostpilot" \
      org.opencontainers.image.documentation="https://github.com/JoelDin/hostpilot/blob/main/docs/mcp.md" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      io.modelcontextprotocol.server.name="io.github.joeldin/hostpilot"

# Runtime tools needed by the bash CLI. bash, coreutils (timeout, base64, sha256sum),
# gzip, tar and iconv (libc-bin) are part of the slim base already; they are listed so the
# requirement is explicit. tini reaps the ssh/bash grandchildren the server may orphan.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        bash coreutils gzip tar libc-bin openssh-client sshpass ca-certificates tini \
 && rm -rf /var/lib/apt/lists/*

# Non-root user. UID/GID 1000 matches the first user on most Linux desktops, so a
# read-only bind mount of ~/.ssh (keys are mode 0600) is readable. Rebuild with
# --build-arg UID=... --build-arg GID=... if yours differ (see docs/mcp.md).
ARG UID=1000
ARG GID=1000
RUN groupadd --gid "${GID}" hostpilot \
 && useradd --uid "${UID}" --gid "${GID}" --create-home --home-dir /home/hostpilot --shell /bin/bash hostpilot \
 && install -d -m 700 -o hostpilot -g hostpilot \
        /home/hostpilot/.ssh \
        /home/hostpilot/.config/hostpilot \
        /home/hostpilot/.local/share/hostpilot

COPY --from=build /opt/hostpilot /opt/hostpilot

ENV PATH="/opt/hostpilot/bin:${PATH}" \
    HOME=/home/hostpilot \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    NO_COLOR=1 \
    HOSTPILOT_IN_CONTAINER=1

# Mount points (no VOLUME instruction on purpose: anonymous volumes would shadow bind mounts
# and pile up). Defaults the CLI uses for this HOME:
#   /home/hostpilot/.config/hostpilot        hostpilot.conf, hosts.conf, secrets  (ro is fine)
#   /home/hostpilot/.ssh                     keys (ro), known_hosts (mount rw to persist accept-new)
#   /home/hostpilot/.local/share/hostpilot   DATA_DIR: run logs, audit log, backups (rw)
USER hostpilot
WORKDIR /home/hostpilot

ENTRYPOINT ["/usr/bin/tini", "--", "hostpilot-mcp"]
CMD []
