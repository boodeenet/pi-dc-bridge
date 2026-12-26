defmodule PiDcBridge.SystemdUnitTest do
  use ExUnit.Case, async: false

  @unit Path.expand("../rel/overlays/etc/systemd/system/pi_dc_bridge.service", __DIR__)
  @docs Path.expand("../docs/linux.md", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  # Parse `Key=Value` lines into %{key => [values in order]} (multi-value
  # keys such as Environment= keep every occurrence).
  defp parse_unit(content) do
    content
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["#", "[", ";"])))
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, "=", parts: 2) do
        [key, value] -> Map.update(acc, key, [value], &(&1 ++ [value]))
        _ -> acc
      end
    end)
  end

  defp section_after(content, heading) do
    case String.split(content, heading, parts: 2) do
      [_before, rest] -> rest
      [_] -> ""
    end
  end

  # Content from `heading` up to the next top-level (`## `) heading.
  defp section_between(content, heading) do
    content |> section_after(heading) |> String.split("\n## ", parts: 2) |> hd()
  end

  defp idx(content, needle) do
    case :binary.match(content, needle) do
      {i, _} -> i
      :nomatch -> flunk("missing: #{inspect(needle)}")
    end
  end

  test "systemd unit exists with neutral user/paths and required settings" do
    assert File.exists?(@unit)
    content = File.read!(@unit)
    unit = parse_unit(content)

    # Neutral names only — no personal/host-specific values.
    refute content =~ "djinn"
    refute content =~ "/home/"
    refute content =~ "_pi_dc_bridge"

    unit_idx = :binary.match(content, "[Unit]") |> elem(0)
    service_idx = :binary.match(content, "[Service]") |> elem(0)
    install_idx = :binary.match(content, "[Install]") |> elem(0)
    assert unit_idx < service_idx
    assert service_idx < install_idx

    expected = %{
      "Description" => ["Delta Chat to pi bridge"],
      "After" => ["network-online.target"],
      "Wants" => ["network-online.target"],
      "Type" => ["simple"],
      "User" => ["pi_dc_bridge"],
      "Group" => ["pi_dc_bridge"],
      "WorkingDirectory" => ["/usr/local/pi_dc_bridge"],
      # Locked-down account/data/log files by default.
      "UMask" => ["0077"],
      "RuntimeDirectory" => ["pi_dc_bridge"],
      "RuntimeDirectoryMode" => ["0700"],
      # Plain path (no `-` prefix): a missing cookie file fails fast.
      "EnvironmentFile" => ["/etc/pi_dc_bridge/pi_dc_bridge.env"],
      "ExecStart" => ["/usr/local/pi_dc_bridge/bin/pi_dc_bridge start"],
      # `ExecStop=-…` tolerates an already-dead/stopped node.
      "ExecStop" => ["-/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop"],
      "Restart" => ["on-failure"],
      "RestartSec" => ["5"],
      "TimeoutStopSec" => ["30"],
      "KillMode" => ["mixed"],
      "WantedBy" => ["multi-user.target"]
    }

    for {key, values} <- expected do
      assert unit[key] == values,
             "unit #{key}=#{inspect(unit[key])}, expected #{inspect(values)}"
    end

    for env <- [
          "PI_DC_CONFIG=/etc/pi_dc_bridge/config.json",
          "LOG_FILE=/var/log/pi_dc_bridge/bridge.log",
          "RELEASE_NODE=pi_dc_bridge@127.0.0.1",
          "RELEASE_TMP=/run/pi_dc_bridge"
        ] do
      assert env in (unit["Environment"] || []), "unit is missing Environment=#{env}"
    end

    refute content =~ "EnvironmentFile=-"
    refute content =~ "ExecStop=/usr/local"
  end

  test "systemd-analyze verify passes when available and the release binary is installed" do
    # Guarded: only run on hosts that have systemd-analyze and the installed
    # release binary the unit points at; otherwise this is a no-op.
    analyzer = System.find_executable("systemd-analyze")
    binary = "/usr/local/pi_dc_bridge/bin/pi_dc_bridge"

    if analyzer && File.exists?(binary) do
      assert {output, 0} = System.cmd(analyzer, ["verify", @unit])
      refute output =~ "error"
    end
  end

  test "docs/linux.md covers systemd install, configure, update and checks" do
    assert File.exists?(@docs)
    docs = File.read!(@docs)

    # Neutral names only, consistent with the unit.
    refute docs =~ "djinn"
    refute docs =~ "_pi_dc_bridge"

    for needle <- [
          # Release build (including the overlay source path for the unit).
          "MIX_ENV=prod mix release pi_dc_bridge --overwrite",
          "_build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service",
          "rel/overlays/etc/systemd/system/pi_dc_bridge.service",
          # Service user/group variables (must match unit User=/Group=).
          "SERVICE_USER=pi_dc_bridge",
          "SERVICE_GROUP=pi_dc_bridge",
          "must match the unit's `User=`/`Group=`",
          # Neutral service user and directories.
          "useradd",
          "pi_dc_bridge",
          "/usr/local/pi_dc_bridge",
          "/etc/pi_dc_bridge",
          "/var/log/pi_dc_bridge",
          # Service user with a real home for pi/Node config/cache.
          "--create-home",
          "--home-dir /var/lib/pi_dc_bridge",
          # Distro/tool assumptions and non-wired fallbacks.
          "shadow-utils",
          "coreutils",
          "openssl",
          "`getent … || groupadd/useradd`",
          "NOLOGIN=\"$(command -v nologin || echo /bin/false)\"",
          "group_exists() { getent group",
          "user_exists() { getent passwd",
          "sudo env pi_dc_bridge_user=",
          "non-systemd or non-shadow-utils",
          "existing `User=`",
          # Locked-down accounts/data/log directories.
          "install -d -m 700 -o \"$SERVICE_USER\" -g \"$SERVICE_GROUP\"",
          "/usr/local/pi_dc_bridge/accounts",
          "/usr/local/pi_dc_bridge/data",
          "chmod 700",
          "world-readable",
          "UMask=0077",
          "RuntimeDirectory=pi_dc_bridge",
          "RuntimeDirectoryMode=0700",
          "Environment=RELEASE_TMP=/run/pi_dc_bridge",
          "RELEASE_TMP=/run/pi_dc_bridge",
          # Config and root-only cookie env file.
          "/etc/pi_dc_bridge/config.json",
          "/etc/pi_dc_bridge/pi_dc_bridge.env",
          "RELEASE_COOKIE=",
          "0600",
          "CONFIG_SOURCE=\"$HOME/pi-dc-bridge-config.json\"",
          "~/pi-dc-bridge-config.json",
          # Guarded config install never overwrites on rerun/update.
          "if [ ! -f /etc/pi_dc_bridge/config.json ]; then install -m 600 -o \"$SERVICE_USER\" -g \"$SERVICE_GROUP\" \"$CONFIG_SOURCE\" /etc/pi_dc_bridge/config.json; fi",
          "never overwrite",
          # Cookie: generated, verified non-empty, umask-077 subshell, validated.
          "COOKIE=\"$(openssl rand -hex 32)\"",
          "[ -n \"$COOKIE\" ]",
          "( umask 077; printf 'RELEASE_COOKIE=%s\\n' \"$COOKIE\" > /etc/pi_dc_bridge/pi_dc_bridge.env )",
          "chmod 600 /etc/pi_dc_bridge/pi_dc_bridge.env",
          "grep '^RELEASE_COOKIE=' /etc/pi_dc_bridge/pi_dc_bridge.env | tail -n 1",
          "add RELEASE_COOKIE=<value> as the last assignment or remove the file",
          "install -d -m 750 -o root -g \"$SERVICE_GROUP\" /etc/pi_dc_bridge",
          "root-owned `0750`",
          "sudo tail -f /var/log/pi_dc_bridge/bridge.log",
          "cannot repair a pre-existing missing home",
          "are overwritten on the next script rerun",
          # Stable accounts/data, never overwriting config/cookie on update.
          "accounts/",
          "data/",
          # Unit install and enable/start.
          "/etc/systemd/system/pi_dc_bridge.service",
          "systemctl daemon-reload",
          "systemctl enable --now pi_dc_bridge",
          # Status/log/health checks; startup validation goes to the journal.
          "systemctl status pi_dc_bridge",
          "journalctl -u pi_dc_bridge",
          "startup validation errors",
          "not to `bridge.log`",
          "early VM/boot",
          "bridge.log",
          "/health",
          # Update flow.
          "systemctl stop pi_dc_bridge",
          "systemctl start pi_dc_bridge",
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
          # epmd / distribution, incl. the RELEASE_DISTRIBUTION=none drop-in.
          "epmd",
          "may stay running after the bridge",
          "be reaped with the service cgroup",
          "it is not a health",
          "RELEASE_DISTRIBUTION=name",
          "RELEASE_DISTRIBUTION=none",
          "RELEASE_NODE=pi_dc_bridge@127.0.0.1",
          "systemctl edit pi_dc_bridge",
          "[Service]\nExecStop=",
          "SIGTERM to the main BEAM process",
          # Tolerant default ExecStop.
          "ExecStop=-/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop",
          # rel/env.sh.eex fallback wording; env file is authoritative.
          "only falls back to `releases/COOKIE`",
          "is\nauthoritative for `RELEASE_COOKIE`",
          # Manual equivalent: root, source env file, fail on empty cookie.
          "Run as root",
          "set -a; . /etc/pi_dc_bridge/pi_dc_bridge.env; set +a",
          "[ -n \"${RELEASE_COOKIE:-}\" ]",
          "runuser -u \"$SERVICE_USER\" -- env",
          "su -s /bin/sh"
        ] do
      assert docs =~ needle, "docs/linux.md is missing: #{inspect(needle)}"
    end

    # Update flow (now script-led): rebuild + rerun the installer, which
    # stops the service BEFORE copying new release files and starts it
    # again afterwards (unless --no-start). Bounded to the Update section
    # so the manual reference below does not satisfy these checks.
    update = section_between(docs, "## Update")
    assert update =~ "scripts/install-linux.sh"
    assert update =~ "MIX_ENV=prod mix release pi_dc_bridge --overwrite"
    assert update =~ "--no-start"
    build_idx = idx(update, "MIX_ENV=prod mix release pi_dc_bridge --overwrite")
    script_idx = idx(update, "sudo scripts/install-linux.sh")
    assert build_idx < script_idx
    stop_idx = idx(update, "systemctl stop pi_dc_bridge")
    copy_idx = idx(update, "cp -Rp _build/prod/rel/pi_dc_bridge/.")
    start_idx = idx(update, "systemctl start pi_dc_bridge")
    assert stop_idx < copy_idx
    assert copy_idx < start_idx
    assert update =~ "restarts a previously stopped service"
    assert update =~ "never overwrite existing\nconfig or cookie on update"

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
    # rel/env.sh.eex only falls back when RELEASE_COOKIE is unset; the
    # systemd env file is authoritative for the service.
    assert readme =~ "only falls back to `releases/COOKIE` for"
    assert readme =~ "`RELEASE_COOKIE` when `RELEASE_COOKIE` is unset"
    assert readme =~ "`/etc/pi_dc_bridge/pi_dc_bridge.env`\nis authoritative for `RELEASE_COOKIE`"
    # Installer mention scoped to the new paragraph that links the
    # Linux docs (not just anywhere in the README).
    paragraph =
      readme
      |> String.split("\n\n")
      |> Enum.find(&String.contains?(&1, "Platform-specific service instructions"))

    assert paragraph =~ "scripts/install-linux.sh"
    assert paragraph =~ "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json"
    assert paragraph =~ "[docs/linux.md](docs/linux.md)"
  end
end
