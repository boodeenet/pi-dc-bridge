# syntax=docker/dockerfile:1

# Runtime image for pi-dc-bridge with deltachat-rpc-server and the standalone
# pi binary (no Node.js runtime needed).
# Build with: podman build -t pi-dc-bridge .

ARG ELIXIR_IMAGE=docker.io/hexpm/elixir:1.19.5-erlang-28.5.0.1-debian-bookworm-20261123-slim
ARG BASE_IMAGE=docker.io/library/debian:bookworm-20261218-slim

FROM ${ELIXIR_IMAGE} AS build

ENV MIX_ENV=prod
WORKDIR /src

COPY mix.exs ./
COPY config ./config
COPY lib ./lib
COPY rel ./rel

RUN mix release pi_dc_bridge --overwrite

FROM ${BASE_IMAGE} AS runtime

ARG DC_VERSION=v2.73.0
ARG DC_ARCH=x86_64
# Pinned SHA-256 of deltachat-rpc-server-${DC_ARCH}-linux for DC_VERSION.
# Default is the x86_64-linux asset; for aarch64-linux on v2.73.0 pass
# DC_SHA256=7d963f769909003a796dcb8d2d5f30123b0c505e84db24d9bacc39ebb288bc54.
# When overriding DC_VERSION or DC_ARCH, pass the matching DC_SHA256.
ARG DC_SHA256=f231da493dc6aa26291042d562b16db3ad0a01d4c1aa905b7e27cb3e123f85f6
ARG PI_VERSION=1.11.0
ARG PI_ARCH=x64
ARG DEBIAN_FRONTEND=noninteractive

# Empty LOG_FILE keeps logs on the container console instead of writing
# bridge.log; the control API stays loopback-bound by default, so to publish
# it set SEND_CONTROL_BIND (e.g. 0.0.0.0) and SEND_CONTROL_TOKEN at run time;
# distribution is disabled so the release needs no cookie or epmd.
ENV LANG=C.UTF-8 \
    HOME=/root \
    PI_DC_CONFIG=/etc/pi_dc_bridge/config.json \
    LOG_FILE="" \
    RELEASE_DISTRIBUTION=none

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        libncurses6 \
        libssl3 \
        libtinfo6 \
        ripgrep \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL \
      -o /usr/local/bin/deltachat-rpc-server \
      "https://github.com/chatmail/core/releases/download/${DC_VERSION}/deltachat-rpc-server-${DC_ARCH}-linux" \
    && echo "${DC_SHA256}  /usr/local/bin/deltachat-rpc-server" | sha256sum -c - \
    && chmod 0755 /usr/local/bin/deltachat-rpc-server

RUN curl -fsSL \
      -o "/tmp/pi-linux-${PI_ARCH}.tar.gz" \
      "https://github.com/earendil-works/pi/releases/download/v${PI_VERSION}/pi-linux-${PI_ARCH}.tar.gz" \
    && curl -fsSL \
      -o /tmp/SHA256SUMS \
      "https://github.com/earendil-works/pi/releases/download/v${PI_VERSION}/SHA256SUMS" \
    && grep -qF "  pi-linux-${PI_ARCH}.tar.gz" /tmp/SHA256SUMS \
    && (cd /tmp && grep -F "  pi-linux-${PI_ARCH}.tar.gz" SHA256SUMS | sha256sum -c -) \
    && tar --no-same-owner --no-same-permissions -xzf "/tmp/pi-linux-${PI_ARCH}.tar.gz" -C /opt \
    && rm -f "/tmp/pi-linux-${PI_ARCH}.tar.gz" /tmp/SHA256SUMS \
    && test -x /opt/pi/pi \
    && test "$(/opt/pi/pi --version)" = "${PI_VERSION}" \
    && printf '#!/bin/sh\nexec /opt/pi/pi "$@"\n' > /usr/local/bin/pi \
    && chmod 0755 /usr/local/bin/pi

COPY --from=build /src/_build/prod/rel/pi_dc_bridge /opt/pi_dc_bridge

RUN install -d -m 0700 /etc/pi_dc_bridge /var/lib/pi_dc_bridge \
    && printf '{}\n' > /etc/pi_dc_bridge/config.json \
    && chmod 0600 /etc/pi_dc_bridge/config.json \
    && if [ -f /opt/pi_dc_bridge/releases/COOKIE ]; then chmod 0600 /opt/pi_dc_bridge/releases/COOKIE; fi

WORKDIR /var/lib/pi_dc_bridge
VOLUME ["/var/lib/pi_dc_bridge"]

EXPOSE 4567

ENTRYPOINT ["/opt/pi_dc_bridge/bin/pi_dc_bridge"]
CMD ["start"]
