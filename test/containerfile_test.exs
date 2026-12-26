defmodule PiDcBridge.ContainerfileTest do
  use ExUnit.Case, async: false

  @containerfile Path.expand("../Containerfile", __DIR__)
  @containerignore Path.expand("../.containerignore", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  test "Containerfile is a pinned multi-stage release image" do
    assert File.exists?(@containerfile)
    content = File.read!(@containerfile)

    refute content =~ "djinn"
    refute content =~ "/home/"

    assert content =~ "AS build"
    assert content =~ ~S(FROM ${BASE_IMAGE} AS runtime)
    assert content =~ "ARG ELIXIR_IMAGE=docker.io/hexpm/elixir:"
    assert content =~ ~r/ARG BASE_IMAGE=docker\.io\/library\/debian:bookworm-\d{8}-slim/
    assert content =~ "COPY mix.exs ./"
    assert content =~ "COPY config ./config"
    assert content =~ "COPY lib ./lib"
    assert content =~ "COPY rel ./rel"
    assert content =~ "mix release pi_dc_bridge --overwrite"

    # Release COOKIE copied into the image is tightened to 0600 in the
    # RUN block after COPY (only when it exists).
    assert content =~ "COPY --from=build /src/_build/prod/rel/pi_dc_bridge /opt/pi_dc_bridge"

    assert content =~
             "if [ -f /opt/pi_dc_bridge/releases/COOKIE ]; then chmod 0600 /opt/pi_dc_bridge/releases/COOKIE; fi"

    copy_pos = :binary.match(content, "COPY --from=build") |> elem(0)
    cookie_pos = :binary.match(content, "chmod 0600 /opt/pi_dc_bridge/releases/COOKIE") |> elem(0)
    assert cookie_pos > copy_pos

    assert content =~ "apt-get install -y --no-install-recommends"
    assert content =~ "chatmail/core/releases/download"
    assert content =~ "deltachat-rpc-server-${DC_ARCH}-linux"
    assert content =~ "ARG PI_VERSION=1.11.0"
    assert content =~ "ARG PI_ARCH=x64"

    assert content =~
             "earendil-works/pi/releases/download/v${PI_VERSION}/pi-linux-${PI_ARCH}.tar.gz"

    assert content =~ "earendil-works/pi/releases/download/v${PI_VERSION}/SHA256SUMS"
    assert content =~ "sha256sum -c -"
    assert content =~ "tar --no-same-owner --no-same-permissions"
    assert content =~ "test -x /opt/pi/pi"
    assert content =~ ~S|test "$(/opt/pi/pi --version)" = "${PI_VERSION}"|
    assert content =~ "exec /opt/pi/pi"

    assert :binary.match(content, "ARG DC_SHA256") != :nomatch
    assert :binary.match(content, "echo \"${DC_SHA256}") != :nomatch
    pi_checksum_pos = :binary.match(content, "grep -F \"  pi-linux-") |> elem(0)
    extract_pos = :binary.match(content, "tar --no-same-owner") |> elem(0)
    assert extract_pos > pi_checksum_pos
    refute content =~ "@earendil-works/pi-coding-agent@"
    refute content =~ "npm install"
    refute content =~ "NODE_IMAGE"

    for needle <- [
          "HOME=/root",
          "PI_DC_CONFIG=/etc/pi_dc_bridge/config.json",
          "LOG_FILE=\"\"",
          "RELEASE_DISTRIBUTION=none",
          "WORKDIR /var/lib/pi_dc_bridge",
          ~S(VOLUME ["/var/lib/pi_dc_bridge"]),
          "EXPOSE 4567",
          ~S(ENTRYPOINT ["/opt/pi_dc_bridge/bin/pi_dc_bridge"]),
          ~S(CMD ["start"])
        ] do
      assert content =~ needle, "Containerfile is missing #{inspect(needle)}"
    end

    # Control API must stay loopback-bound by default in the image.
    refute content =~ "SEND_CONTROL_BIND=0.0.0.0"
    assert content =~ "SEND_CONTROL_BIND"
    assert content =~ "SEND_CONTROL_TOKEN"
  end

  test ".containerignore excludes secrets, local state and build output" do
    assert File.exists?(@containerignore)

    patterns =
      @containerignore
      |> File.read!()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    for pattern <- ["/.git", "/_build", "/accounts", "/data", "/config.json", "/erl_crash.dump"] do
      assert pattern in patterns, ".containerignore is missing #{pattern}"
    end
  end

  test "README documents the Podman build and run commands" do
    readme = File.read!(@readme)

    assert readme =~ "## Podman"
    assert readme =~ "podman build -t pi-dc-bridge ."
    assert readme =~ "podman run"
    assert readme =~ "/etc/pi_dc_bridge/config.json"
    assert readme =~ "/var/lib/pi_dc_bridge"
    assert readme =~ "pi-dc-bridge-state:/var/lib/pi_dc_bridge"
    assert readme =~ "127.0.0.1:4567:4567"
    assert readme =~ "/workspace"
    assert readme =~ "-e SEND_CONTROL_BIND=0.0.0.0"
    assert readme =~ "-e SEND_CONTROL_TOKEN="
    assert readme =~ "stays loopback-bound"
    assert readme =~ "SEND_CONTROL_TOKEN"
    assert readme =~ "Containerfile` build args"
    refute readme =~ "NODE_IMAGE"

    containerfile = File.read!(Path.expand("../Containerfile", __DIR__))
    assert containerfile =~ "PI_ARCH"
    assert containerfile =~ "BASE_IMAGE"
  end
end
