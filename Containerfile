# syntax=docker/dockerfile:1

# Runtime image for pi-dc-bridge with deltachat-rpc-server and pi (plus Node).
# Build with: podman build -t pi-dc-bridge .

ARG ELIXIR_IMAGE=docker.io/hexpm/elixir:1.19.5-erlang-28.5.0.1-debian-bookworm-20261123-slim
ARG NODE_IMAGE=docker.io/library/node:24.24-bookworm-slim

FROM ${ELIXIR_IMAGE} AS build

ENV MIX_ENV=prod
WORKDIR /src

COPY mix.exs ./
COPY config ./config
COPY lib ./lib
COPY rel ./rel

RUN mix release pi_dc_bridge --overwrite

FROM ${NODE_IMAGE} AS runtime

ARG DC_VERSION=v2.73.0
ARG DC_ARCH=x86_64
ARG PI_VERSION=1.11.0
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
    && chmod 0755 /usr/local/bin/deltachat-rpc-server

RUN npm install -g "@earendil-works/pi-coding-agent@${PI_VERSION}" \
    && npm cache clean --force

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
