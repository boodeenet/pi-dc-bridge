defmodule PiDcBridge.SystemdUnitTest do
  use ExUnit.Case, async: false

  @unit Path.expand("../rel/overlays/etc/systemd/system/pi_dc_bridge.service", __DIR__)
  @docs Path.expand("../docs/linux.md", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  test "systemd unit exists with neutral user/paths and required settings" do
    assert File.exists?(@unit)
    content = File.read!(@unit)

    # Neutral names only — no personal/host-specific values.
    refute content =~ "djinn"
    refute content =~ "/home/"
    refute content =~ "_pi_dc_bridge"

    unit_idx = :binary.match(content, "[Unit]") |> elem(0)
    service_idx = :binary.match(content, "[Service]") |> elem(0)
    install_idx = :binary.match(content, "[Install]") |> elem(0)
    assert unit_idx < service_idx
    assert service_idx < install_idx

    for line <- [
          "Description=Delta Chat to pi bridge",
          "After=network-online.target",
          "Wants=network-online.target",
          "Type=simple",
          "User=pi_dc_bridge",
          "Group=pi_dc_bridge",
          "WorkingDirectory=/usr/local/pi_dc_bridge",
          "Environment=PI_DC_CONFIG=/etc/pi_dc_bridge/config.json",
          "Environment=LOG_FILE=/var/log/pi_dc_bridge/bridge.log",
          "Environment=RELEASE_NODE=pi_dc_bridge@127.0.0.1",
          # Plain path (no `-` prefix): a missing cookie file fails fast.
          "EnvironmentFile=/etc/pi_dc_bridge/pi_dc_bridge.env",
          "ExecStart=/usr/local/pi_dc_bridge/bin/pi_dc_bridge start",
          "ExecStop=/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop",
          "Restart=on-failure",
          "RestartSec=5",
          "TimeoutStopSec=30",
          "KillMode=mixed",
          "WantedBy=multi-user.target"
        ] do
      assert content =~ line, "unit is missing: #{line}"
    end

    refute content =~ "EnvironmentFile=-"
  end

  test "docs/linux.md covers systemd install, configure, update and checks" do
    assert File.exists?(@docs)
    docs = File.read!(@docs)

    # Neutral names only, consistent with the unit.
    refute docs =~ "djinn"
    refute docs =~ "_pi_dc_bridge"

    for needle <- [
          # Release build (including the overlay source path for the unit).
          "MIX_ENV=prod mix release pi_dc_bridge",
          "_build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service",
          "rel/overlays/etc/systemd/system/pi_dc_bridge.service",
          # Neutral service user and directories.
          "useradd",
          "pi_dc_bridge",
          "/usr/local/pi_dc_bridge",
          "/etc/pi_dc_bridge",
          "/var/log/pi_dc_bridge",
          # Config and root-only cookie env file.
          "/etc/pi_dc_bridge/config.json",
          "/etc/pi_dc_bridge/pi_dc_bridge.env",
          "RELEASE_COOKIE=",
          "0600",
          # Stable accounts/data, never overwriting config/cookie on update.
          "accounts/",
          "data/",
          "never overwrite",
          # Unit install and enable/start.
          "/etc/systemd/system/pi_dc_bridge.service",
          "systemctl daemon-reload",
          "systemctl enable --now pi_dc_bridge",
          # Status/log/health checks.
          "systemctl status pi_dc_bridge",
          "journalctl -u pi_dc_bridge",
          "bridge.log",
          "/health",
          # Update flow.
          "systemctl restart pi_dc_bridge",
          # Service-user PATH/pi/Node guidance.
          "PATH=",
          "pi_dc_bridge.env",
          "Node",
          # Size-based rotation.
          "log_max_no_bytes",
          "log_max_no_files",
          "LOG_MAX_NO_BYTES",
          "LOG_MAX_NO_FILES",
          # epmd / distribution.
          "epmd",
          "RELEASE_DISTRIBUTION=name",
          "RELEASE_DISTRIBUTION=none",
          "RELEASE_NODE=pi_dc_bridge@127.0.0.1"
        ] do
      assert docs =~ needle, "docs/linux.md is missing: #{needle}"
    end

    # No distro package assumptions.
    for pkg <- ["apt-get", "apt install", "yum install", "dnf install", "apk add", "pacman -S"] do
      refute docs =~ pkg, "docs/linux.md must not assume distro packages: #{pkg}"
    end
  end

  test "README links both Linux and FreeBSD deployment docs" do
    readme = File.read!(@readme)

    assert readme =~ "[docs/linux.md](docs/linux.md)"
    assert readme =~ "systemd"
    assert readme =~ "[docs/freebsd.md](docs/freebsd.md)"
    assert readme =~ "rc.d"
    # Rotation wording must not imply rc.d is the only env mechanism.
    assert readme =~ "pi_dc_bridge.env"
  end
end
