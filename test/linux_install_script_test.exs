defmodule PiDcBridge.LinuxInstallScriptTest do
  use ExUnit.Case, async: false

  @script Path.expand("../scripts/install-linux.sh", __DIR__)
  @alias_script Path.expand("../scripts/linux_install.sh", __DIR__)
  @docs Path.expand("../docs/linux.md", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  defp idx(content, needle) do
    case :binary.match(content, needle) do
      {i, _} -> i
      :nomatch -> flunk("missing: #{inspect(needle)}")
    end
  end

  # Content from `heading` up to the next top-level (`## `) heading.
  defp section_between(content, heading) do
    case String.split(content, heading, parts: 2) do
      [_before, rest] -> rest |> String.split("\n## ", parts: 2) |> hd()
      [_] -> ""
    end
  end

  test "install script exists, is executable and passes sh -n" do
    assert File.exists?(@script)
    assert File.stat!(@script).mode |> Bitwise.band(0o111) != 0
    # No alias script was requested; only scripts/install-linux.sh.
    refute File.exists?(@alias_script)

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end

  test "install script is POSIX sh with neutral env-overridable defaults and flags" do
    content = File.read!(@script)

    assert String.starts_with?(content, "#!/bin/sh")
    assert content =~ "set -eu"
    refute content =~ "djinn"
    refute content =~ "_pi_dc_bridge"
    refute content =~ "[["
    refute content =~ "rsync"
    refute content =~ "bash"
    refute content =~ ~r/(^|\s)sed\s+-/
    refute content =~ ~r/^\s*local\s/

    # Env-overridable defaults matching the bundled unit.
    assert content =~ ~S|pi_dc_bridge_user="${pi_dc_bridge_user:-pi_dc_bridge}"|
    assert content =~ ~S|pi_dc_bridge_group="${pi_dc_bridge_group:-pi_dc_bridge}"|
    assert content =~ ~S|pi_dc_bridge_dir="${pi_dc_bridge_dir:-/usr/local/pi_dc_bridge}"|

    assert content =~
             ~S|pi_dc_bridge_config="${pi_dc_bridge_config:-/etc/pi_dc_bridge/config.json}"|

    assert content =~
             ~S|pi_dc_bridge_env_file="${pi_dc_bridge_env_file:-/etc/pi_dc_bridge/pi_dc_bridge.env}"|

    assert content =~ ~S|pi_dc_bridge_log="${pi_dc_bridge_log:-/var/log/pi_dc_bridge/bridge.log}"|
    assert content =~ ~S|pi_dc_bridge_unit_dir="${pi_dc_bridge_unit_dir:-/etc/systemd/system}"|
    assert content =~ ~S|pi_dc_bridge_home="${pi_dc_bridge_home:-/var/lib/pi_dc_bridge}"|
    assert content =~ ~S|release_dir="_build/prod/rel/pi_dc_bridge"|
    assert content =~ ~S|config_source="config.json"|

    # Flags, both `--flag VALUE` and `--flag=VALUE` forms.
    assert content =~ "--release"
    assert content =~ "--release=*"
    assert content =~ "--config"
    assert content =~ "--config=*"
    assert content =~ "--no-start"
    assert content =~ "-h|--help"
    assert content =~ "unknown flag"
    assert content =~ "exit 2"
  end

  test "install script validates before any mutation, in order" do
    content = File.read!(@script)

    systemctl_idx = idx(content, "command -v systemctl >/dev/null 2>&1")
    release_bin_idx = idx(content, ~S|[ ! -f "${release_dir}/bin/pi_dc_bridge" ]|)

    release_unit_idx =
      idx(content, ~S|[ ! -f "${release_dir}/etc/systemd/system/pi_dc_bridge.service" ]|)

    config_idx =
      idx(content, ~S|[ ! -f "${pi_dc_bridge_config}" ] && [ ! -f "${config_source}" ]|)

    cookie_idx = idx(content, ~S|grep -q '^RELEASE_COOKIE=.' "${pi_dc_bridge_env_file}"|)
    group_idx = idx(content, "groupadd --system")
    user_idx = idx(content, "useradd --system")
    stop_idx = idx(content, "systemctl stop pi_dc_bridge")
    copy_idx = idx(content, ~S|cp -a "${release_dir}/." "${pi_dc_bridge_dir}/"|)

    assert systemctl_idx < release_bin_idx
    assert release_bin_idx < release_unit_idx
    assert release_unit_idx < config_idx
    assert config_idx < cookie_idx
    assert cookie_idx < group_idx
    assert group_idx < user_idx
    assert user_idx < stop_idx
    assert stop_idx < copy_idx

    # Release hints, openssl only needed when creating the env file.
    assert content =~ "MIX_ENV=prod mix release pi_dc_bridge"
    assert content =~ "elif ! command -v openssl >/dev/null 2>&1"
    assert content =~ "command -v nologin"
    assert content =~ "/sbin/nologin"
    assert content =~ "/bin/false"
  end

  test "install script is idempotent for user, dirs, config and cookie" do
    content = File.read!(@script)

    # Group/user created only when missing; existing homes untouched.
    assert content =~
             "id -g \"$pi_dc_bridge_group\" >/dev/null 2>&1 || groupadd --system \"$pi_dc_bridge_group\""

    assert content =~
             "id -u \"$pi_dc_bridge_user\" >/dev/null 2>&1 || useradd --system --gid \"$pi_dc_bridge_group\" --create-home --home-dir \"$pi_dc_bridge_home\" --shell \"$nologin\" \"$pi_dc_bridge_user\""

    for line <- String.split(content, "\n") do
      refute String.contains?(line, "chown") and String.contains?(line, "pi_dc_bridge_home"),
             "must not chown the service home: #{inspect(line)}"

      # The cookie env file stays root-owned; it is only chmod'ed.
      refute String.contains?(line, "chown") and String.contains?(line, "pi_dc_bridge_env_file"),
             "must not chown the env file away from root: #{inspect(line)}"
    end

    # A running service is stopped (guarded) before files change.
    assert content =~ "systemctl is-active --quiet pi_dc_bridge"
    assert content =~ "was_stopped"

    # Directories: 0700 state/config/log dirs, 0755 unit dir.
    assert content =~
             ~S|install -d -m 0700 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "$pi_dc_bridge_dir"|

    assert content =~ ~S|install -d -m 0755 "$pi_dc_bridge_unit_dir"|
    assert content =~ ~S|"${pi_dc_bridge_dir}/accounts"|
    assert content =~ ~S|"${pi_dc_bridge_dir}/data"|
    assert content =~ ~S|"$config_dir"|
    assert content =~ ~S|"$env_dir"|
    assert content =~ ~S|"$log_dir"|

    # Config installed only when missing (600), otherwise untouched.
    assert content =~ ~S|if [ ! -f "${pi_dc_bridge_config}" ]; then|

    assert content =~
             ~S|install -m 600 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "${config_source}" "${pi_dc_bridge_config}"|

    # Cookie env file created only when missing; existing one validated.
    assert content =~ ~S|if [ ! -f "${pi_dc_bridge_env_file}" ]; then|
    assert content =~ ~S|cookie="$(openssl rand -hex 32)"|
    assert content =~ ~S|[ -n "$cookie" ]|
    assert content =~ "(umask 077;"
    assert content =~ "printf 'RELEASE_COOKIE=%s"
    assert content =~ ~S|chmod 600 "${pi_dc_bridge_env_file}"|
    assert content =~ ~S|grep -q '^RELEASE_COOKIE=.' "${pi_dc_bridge_env_file}"|

    # Ownership/permissions, including the release COOKIE fallback file.
    assert content =~
             ~S|chown -R "$pi_dc_bridge_user:$pi_dc_bridge_group" "$pi_dc_bridge_dir"|

    assert content =~
             ~S|chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_config}" "${pi_dc_bridge_log}"|

    assert content =~
             ~S|chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_dir}/releases/COOKIE"|

    assert content =~ ~S|chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE"|

    assert content =~
             ~S|chmod 700 "$pi_dc_bridge_dir" "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data"|

    assert content =~
             ~S|chmod 600 "${pi_dc_bridge_config}" "${pi_dc_bridge_env_file}" "${pi_dc_bridge_log}"|
  end

  test "install script templates the installed unit with configured values" do
    content = File.read!(@script)

    assert content =~
             ~S|template_unit="${pi_dc_bridge_dir}/etc/systemd/system/pi_dc_bridge.service"|

    for needle <- [
          ~S|printf 'User=%s\n' "$pi_dc_bridge_user"|,
          ~S|printf 'Group=%s\n' "$pi_dc_bridge_group"|,
          ~S|printf 'WorkingDirectory=%s\n' "$pi_dc_bridge_dir"|,
          ~S|printf 'Environment=PI_DC_CONFIG=%s\n' "$pi_dc_bridge_config"|,
          ~S|printf 'Environment=LOG_FILE=%s\n' "$pi_dc_bridge_log"|,
          ~S|printf 'EnvironmentFile=%s\n' "$pi_dc_bridge_env_file"|,
          ~S|printf 'ExecStart=%s/bin/pi_dc_bridge start\n' "$pi_dc_bridge_dir"|,
          ~S|printf 'ExecStop=-%s/bin/pi_dc_bridge stop\n' "$pi_dc_bridge_dir"|,
          "User=*)",
          "Group=*)",
          "WorkingDirectory=*)",
          "Environment=PI_DC_CONFIG=*)",
          "Environment=LOG_FILE=*)",
          "EnvironmentFile=*)",
          "ExecStart=*)",
          "ExecStop=*)"
        ] do
      assert content =~ needle, "installer is missing unit templating: #{inspect(needle)}"
    end

    # Temp file in the unit dir, cleaned up via trap, installed 644.
    assert content =~ ~S|unit_tmp="${pi_dc_bridge_unit_dir}/.pi_dc_bridge.service.$$.tmp"|
    assert content =~ ~S|trap 'rm -f "$unit_tmp"' EXIT INT TERM HUP|

    assert content =~
             ~S|install -m 644 "$unit_tmp" "${pi_dc_bridge_unit_dir}/pi_dc_bridge.service"|
  end

  test "install script reloads, enables and starts unless --no-start" do
    content = File.read!(@script)

    reload_idx = idx(content, "systemctl daemon-reload")
    enable_idx = idx(content, "systemctl enable pi_dc_bridge")
    no_start_idx = idx(content, ~S|if [ "$no_start" -eq 1 ]; then|)
    start_idx = idx(content, "systemctl start pi_dc_bridge")

    assert reload_idx < enable_idx
    assert enable_idx < no_start_idx
    assert no_start_idx < start_idx
    assert content =~ "was_stopped"
    assert content =~ "systemctl status pi_dc_bridge"
    assert content =~ "journalctl -u pi_dc_bridge"
  end

  test "install script --help exits 0 and rejects unknown/missing-value flags" do
    if System.find_executable("sh") do
      assert {output, 0} = System.cmd("sh", [@script, "--help"], stderr_to_stdout: true)
      assert output =~ "Usage"
      assert output =~ "--release"
      assert output =~ "--config"
      assert output =~ "--no-start"

      for var <- [
            "pi_dc_bridge_user",
            "pi_dc_bridge_group",
            "pi_dc_bridge_dir",
            "pi_dc_bridge_config",
            "pi_dc_bridge_env_file",
            "pi_dc_bridge_log",
            "pi_dc_bridge_unit_dir",
            "pi_dc_bridge_home"
          ] do
        assert output =~ var, "--help is missing env var #{var}"
      end

      assert {output, status} =
               System.cmd("sh", [@script, "--bogus"], stderr_to_stdout: true)

      assert status != 0
      assert output =~ "unknown flag"

      assert {_, status} = System.cmd("sh", [@script, "--release"], stderr_to_stdout: true)
      assert status != 0

      assert {_, status} = System.cmd("sh", [@script, "--config="], stderr_to_stdout: true)
      assert status != 0
    end
  end

  test "docs/linux.md leads with the script and keeps manual reference" do
    assert File.exists?(@docs)
    docs = File.read!(@docs)

    refute docs =~ "djinn"
    refute docs =~ "_pi_dc_bridge"

    # Primary path, in order.
    assert idx(docs, "MIX_ENV=prod mix release pi_dc_bridge") <
             idx(docs, "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json")

    for needle <- [
          "scripts/install-linux.sh",
          "--release",
          "--config",
          "--no-start",
          "--help",
          "pi_dc_bridge_user",
          "pi_dc_bridge_group",
          "pi_dc_bridge_dir",
          "pi_dc_bridge_config",
          "pi_dc_bridge_env_file",
          "pi_dc_bridge_log",
          "pi_dc_bridge_unit_dir",
          "pi_dc_bridge_home",
          "never overwrite",
          "systemctl status pi_dc_bridge",
          "journalctl -u pi_dc_bridge",
          "/health"
        ] do
      assert docs =~ needle, "docs/linux.md is missing: #{inspect(needle)}"
    end

    # Manual reference retained below the script-first sections.
    manual_idx = idx(docs, "## Manual reference")

    assert manual_idx >
             idx(docs, "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json")

    for needle <- [
          "SERVICE_USER=pi_dc_bridge",
          "SERVICE_GROUP=pi_dc_bridge",
          "CONFIG_SOURCE=\"$HOME/pi-dc-bridge-config.json\"",
          "install -d -m 700 -o \"$SERVICE_USER\" -g \"$SERVICE_GROUP\"",
          "if [ ! -f /etc/pi_dc_bridge/config.json ]; then install -m 600",
          "COOKIE=\"$(openssl rand -hex 32)\"",
          "[ -n \"$COOKIE\" ]",
          "( umask 077; printf 'RELEASE_COOKIE=%s\\n'",
          "grep -q '^RELEASE_COOKIE=.' /etc/pi_dc_bridge/pi_dc_bridge.env",
          "systemctl enable --now pi_dc_bridge",
          "only falls back to `releases/COOKIE`",
          "## Manual equivalent",
          "set -a; . /etc/pi_dc_bridge/pi_dc_bridge.env; set +a",
          "[ -n \"${RELEASE_COOKIE:-}\" ]",
          "RELEASE_DISTRIBUTION=none",
          "systemctl edit pi_dc_bridge",
          "ExecStop=-/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop"
        ] do
      assert docs =~ needle, "docs/linux.md manual reference is missing: #{inspect(needle)}"
    end

    # No distro package assumptions.
    for pkg <- ["apt-get", "apt install", "yum install", "dnf install", "apk add", "pacman -S"] do
      refute docs =~ pkg, "docs/linux.md must not assume distro packages: #{pkg}"
    end

    # Update section: rebuild + rerun the script, stop before copy.
    update = section_between(docs, "## Update")
    assert update =~ "MIX_ENV=prod mix release pi_dc_bridge"
    assert update =~ "scripts/install-linux.sh"
    assert update =~ "--no-start"

    assert idx(update, "systemctl stop pi_dc_bridge") <
             idx(update, "cp -a _build/prod/rel/pi_dc_bridge/.")

    assert idx(update, "cp -a _build/prod/rel/pi_dc_bridge/.") <
             idx(update, "systemctl start pi_dc_bridge")
  end

  test "README mentions the Linux installer near the systemd docs" do
    readme = File.read!(@readme)

    assert readme =~ "scripts/install-linux.sh"
    assert readme =~ "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json"
    assert readme =~ "[docs/linux.md](docs/linux.md)"
    assert readme =~ "pi_dc_bridge.env"
    refute readme =~ "djinn"
  end
end
