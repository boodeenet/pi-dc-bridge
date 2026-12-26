defmodule PiDcBridge.LinuxInstallScriptTest do
  use ExUnit.Case, async: false

  @script Path.expand("../scripts/install-linux.sh", __DIR__)
  @alias_script Path.expand("../scripts/linux_install.sh", __DIR__)
  @docs Path.expand("../docs/linux.md", __DIR__)
  @readme Path.expand("../README.md", __DIR__)
  @unit_overlay Path.expand(
                  "../rel/overlays/etc/systemd/system/pi_dc_bridge.service",
                  __DIR__
                )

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
    # bash [[ ]] test (grep [[:space:]] is fine)
    refute content =~ ~r/\[\[\s/
    refute content =~ "rsync"
    refute content =~ "bash"
    refute content =~ ~r/(^|\s)sed\s+-/
    refute content =~ ~r/^\s*local\s/

    # Env-overridable defaults matching the bundled unit. The group
    # defaults to the (possibly overridden) user.
    assert content =~ ~S|pi_dc_bridge_user="${pi_dc_bridge_user:-pi_dc_bridge}"|
    assert content =~ ~S|pi_dc_bridge_group="${pi_dc_bridge_group:-${pi_dc_bridge_user}}"|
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
    # --flag=VALUE documented; values starting with '-' are rejected.
    assert content =~ "--flag=VALUE"
    assert content =~ "--config requires a value not starting with '-'"
    assert content =~ "--release requires a value not starting with '-'"
    assert content =~ "sudo env pi_dc_bridge_user=svc"
  end

  test "install script validates before any mutation, in order" do
    content = File.read!(@script)

    root_idx = idx(content, ~S|[ "$(id -u)" -eq 0 ]|)
    systemd_idx = idx(content, ~S|[ -d "${pi_dc_bridge_systemd_dir:-/run/systemd/system}" ]|)
    systemctl_idx = idx(content, "command -v systemctl >/dev/null 2>&1")
    user_name_idx = idx(content, ~S|validate_account_name "pi_dc_bridge_user"|)
    dir_path_idx = idx(content, ~S|validate_absolute_path "pi_dc_bridge_dir"|)
    reserved_idx = idx(content, ~S|validate_not_reserved "pi_dc_bridge_dir"|)
    release_bin_idx = idx(content, ~S|[ ! -f "${release_dir}/bin/pi_dc_bridge" ]|)

    release_unit_idx =
      idx(content, ~S|[ ! -f "${release_dir}/etc/systemd/system/pi_dc_bridge.service" ]|)

    self_copy_idx = idx(content, "release_canonical=")
    install_dir_idx = idx(content, "refusing to use non-empty install directory")

    config_idx =
      idx(content, ~S|[ ! -f "${pi_dc_bridge_config}" ] && [ ! -f "${config_source}" ]|)

    cookie_idx = idx(content, ~S|validate_cookie_file "${pi_dc_bridge_env_file}"|)
    group_tool_idx = idx(content, "command -v groupadd")
    user_tool_idx = idx(content, "command -v useradd")
    group_idx = idx(content, "groupadd --system")
    user_idx = idx(content, "useradd --system")
    stop_idx = idx(content, "systemctl stop pi_dc_bridge")
    copy_idx = idx(content, ~S|cp -Rp "${release_dir}/." "${pi_dc_bridge_dir}/"|)

    assert root_idx < systemd_idx
    assert systemd_idx < systemctl_idx
    assert systemctl_idx < user_name_idx
    assert user_name_idx < dir_path_idx
    assert dir_path_idx < reserved_idx
    assert reserved_idx < release_bin_idx
    assert release_bin_idx < release_unit_idx
    assert release_unit_idx < self_copy_idx
    assert self_copy_idx < install_dir_idx
    assert install_dir_idx < config_idx
    assert config_idx < cookie_idx
    assert cookie_idx < group_tool_idx
    assert group_tool_idx < user_tool_idx
    assert user_tool_idx < group_idx
    assert group_idx < user_idx
    assert user_idx < stop_idx
    assert stop_idx < copy_idx

    # Release hints, openssl only needed when creating the env file.
    assert content =~ "MIX_ENV=prod mix release pi_dc_bridge --overwrite"
    assert content =~ "elif ! command -v openssl >/dev/null 2>&1"
    assert content =~ "command -v nologin"
    assert content =~ "/sbin/nologin"
    assert content =~ "/bin/false"

    # Reserved dirs, self-copy and unsafe-template characters.
    for needle <- [
          "/|/etc|/var|/var/log|/var/lib|/usr|/usr/local|/opt|/srv|/home|/tmp|/run|/root|/bin|/sbin|/lib|/lib64|/boot|/mnt|/media|/dev|/proc|/sys",
          "must not be a reserved system directory",
          "must not equal or be inside the install directory",
          ~S|install_canonical="$(canonical_path "$pi_dc_bridge_dir")"|
        ] do
      assert content =~ needle, "installer is missing: #{inspect(needle)}"
    end
  end

  test "install script is idempotent for user, dirs, config and cookie" do
    content = File.read!(@script)

    # Group/user existence via getent with /etc/group|passwd grep
    # fallbacks (never id -g / id -u <user>); created only when missing.
    assert content =~ ~S|getent group "$pi_dc_bridge_group"|
    assert content =~ ~S|getent passwd "$pi_dc_bridge_user"|
    assert content =~ ~S|grep -q "^${pi_dc_bridge_group}:" /etc/group|
    assert content =~ ~S|grep -q "^${pi_dc_bridge_user}:" /etc/passwd|
    refute content =~ ~S|id -g "$pi_dc_bridge_group"|
    refute content =~ ~S|id -u "$pi_dc_bridge_user"|
    assert content =~ "if ! group_exists && ! command -v groupadd"
    assert content =~ "if ! user_exists && ! command -v useradd"
    assert content =~ ~S|groupadd --system "$pi_dc_bridge_group"|

    assert content =~
             ~S|useradd --system --gid "$pi_dc_bridge_group" --create-home --home-dir "$pi_dc_bridge_home" --shell "$nologin" "$pi_dc_bridge_user"|

    # Only a newly created home is chmod'ed 0700.
    assert content =~ ~S|chmod 700 "$pi_dc_bridge_home"|

    for line <- String.split(content, "\n") do
      refute String.contains?(line, "chown") and String.contains?(line, "pi_dc_bridge_home"),
             "must not chown the service home: #{inspect(line)}"

      # The cookie env file stays root-owned; it is never chown'ed.
      refute String.contains?(line, "chown") and String.contains?(line, "pi_dc_bridge_env_file"),
             "must not chown the env file away from root: #{inspect(line)}"
    end

    # A running service is stopped (guarded) before files change.
    assert content =~ "systemctl is-active --quiet pi_dc_bridge"
    assert content =~ "was_stopped"
    assert content =~ "was_stopped=1"

    # ensure_dir creates only missing dirs and leaves existing alone;
    # config/env dir root-owned 0750 root:$group, unit dir 0755.
    assert content =~ "ensure_dir() {"
    assert content =~ ~S|install -d -m "$2" -o "$3" -g "$4" "$1"|
    assert content =~ ~S|ensure_dir "$config_dir" 0750 root "$pi_dc_bridge_group"|
    assert content =~ ~S|ensure_dir "$env_dir" 0750 root "$pi_dc_bridge_group"|
    assert content =~ ~S|ensure_dir "$log_dir" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"|
    assert content =~ ~S|ensure_dir "$pi_dc_bridge_unit_dir" 0755 root root|

    assert content =~
             ~S|ensure_dir "${pi_dc_bridge_dir}/accounts" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"|

    assert content =~
             ~S|ensure_dir "${pi_dc_bridge_dir}/data" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"|

    # Existing config/env/unit dirs are never chmod'ed/widened.
    refute content =~ ~S|chmod 700 "$config_dir"|
    refute content =~ ~S|chmod 700 "$env_dir"|
    refute content =~ ~S|chmod 755 "$pi_dc_bridge_unit_dir"|

    # Config installed only when missing (600), otherwise untouched.
    assert content =~ ~S|if [ ! -f "${pi_dc_bridge_config}" ]; then|

    assert content =~
             ~S|install -m 600 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "${config_source}" "${pi_dc_bridge_config}"|

    # Cookie env file created only when missing (root-owned, umask
    # 077); validation uses the last RELEASE_COOKIE assignment and is
    # repeated after creation.
    assert content =~ ~S|if [ ! -f "${pi_dc_bridge_env_file}" ]; then|
    assert content =~ ~S|cookie="$(openssl rand -hex 32)"|
    assert content =~ ~S|[ -n "$cookie" ]|
    assert content =~ "(umask 077;"
    assert content =~ "printf 'RELEASE_COOKIE=%s"
    assert content =~ ~S|chmod 600 "${pi_dc_bridge_env_file}"|
    assert content =~ ~S|grep '^RELEASE_COOKIE=' "$_cookie_file"|
    assert content =~ "tail -n 1"
    assert content =~ "add RELEASE_COOKIE=<value>"
    assert content =~ "or remove the file"
    assert content =~ ~S|validate_cookie_file "${pi_dc_bridge_env_file}"|

    # Log file created 0600 in the dedicated service log dir.
    assert content =~ ~S|install -m 600 /dev/null "${pi_dc_bridge_log}"|

    # Portable copy; destination never deleted.
    assert content =~ ~S|cp -Rp "${release_dir}/." "${pi_dc_bridge_dir}/"|
    refute content =~ ~S|cp -a "${release_dir}/."|

    # Ownership/permissions only after the copy was validated as a
    # release dir, including the release COOKIE fallback file.
    copy_idx = idx(content, ~S|cp -Rp "${release_dir}/." "${pi_dc_bridge_dir}/"|)
    validated_idx = idx(content, "install directory is not a pi_dc_bridge release")

    chown_r_idx =
      idx(content, ~S|chown -R "$pi_dc_bridge_user:$pi_dc_bridge_group" "$pi_dc_bridge_dir"|)

    assert copy_idx < validated_idx
    assert validated_idx < chown_r_idx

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

    # Unsafe (whitespace/control/%/quote/backslash) template values
    # are rejected during validation, so printf needs no escaping.
    assert content =~ "has_unsafe_chars()"
    assert content =~ ~S|grep -q '[[:space:]%"]'|
    assert content =~ "*\\\\*) return 0"

    # Temp file in the unit dir, cleaned up via EXIT trap, installed 644.
    assert content =~ ~S|unit_tmp="${pi_dc_bridge_unit_dir}/.pi_dc_bridge.service.$$.tmp"|
    assert content =~ ~S|trap 'on_exit' EXIT|

    assert content =~
             ~S|install -m 644 "$unit_tmp" "${pi_dc_bridge_unit_dir}/pi_dc_bridge.service"|
  end

  test "install script traps signals and recovers a stopped service on failure" do
    content = File.read!(@script)

    assert content =~ "trap 'exit 130' INT"
    assert content =~ "trap 'exit 143' TERM"
    assert content =~ "trap 'exit 129' HUP"
    assert content =~ ~S|exit "$_status"|
    assert content =~ "recover with: systemctl start pi_dc_bridge"
    assert content =~ ~S|[ "$no_start" -eq 0 ]|
  end

  test "install script reloads, enables and starts unless --no-start" do
    content = File.read!(@script)

    reload_idx = idx(content, "systemctl daemon-reload")
    enable_idx = idx(content, "systemctl enable pi_dc_bridge")
    # The EXIT-trap recovery near the top also mentions systemctl
    # start, so scope the start/--no-start ordering to the tail.
    tail = binary_part(content, reload_idx, byte_size(content) - reload_idx)
    no_start_idx = idx(tail, ~S|if [ "$no_start" -eq 1 ]; then|)
    start_idx = idx(tail, "systemctl start pi_dc_bridge")

    assert reload_idx < enable_idx
    assert enable_idx < reload_idx + no_start_idx
    assert no_start_idx < start_idx
    assert content =~ "was_stopped"
    assert content =~ "systemctl status pi_dc_bridge"
    assert content =~ "journalctl -u pi_dc_bridge"
    assert content =~ "sudo tail -f"
    # --no-start semantics are stated in usage and before stopping.
    assert content =~ "stops an active service before updating files and leaves it"
    assert content =~ "left stopped"
  end

  test "install script --help exits 0 and rejects unknown/missing-value flags" do
    if System.find_executable("sh") do
      assert {output, 0} = System.cmd("sh", [@script, "--help"], stderr_to_stdout: true)
      assert output =~ "Usage"
      assert output =~ "--release"
      assert output =~ "--config"
      assert output =~ "--no-start"
      assert output =~ "--flag=VALUE"
      assert output =~ "sudo env pi_dc_bridge_user="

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

      # Flag values starting with '-' are rejected (--config --no-start).
      assert {output, status} =
               System.cmd("sh", [@script, "--config", "--no-start"], stderr_to_stdout: true)

      assert status != 0
      assert output =~ "not starting with"

      assert {_, status} =
               System.cmd("sh", [@script, "--release", "--no-start"], stderr_to_stdout: true)

      assert status != 0
    end
  end

  # --- behavioral harness (PATH stubs + temp env-overridden paths) ---

  defp mode_of(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

  defp write_exe!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  defp harness do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "pi_dc_bridge_install_test_#{:erlang.unique_integer([:positive])}"
      )

    stub_bin = Path.join(tmp, "bin")
    state = Path.join(tmp, "state")
    File.mkdir_p!(stub_bin)
    File.mkdir_p!(state)
    log_file = Path.join(tmp, "calls.log")
    File.write!(log_file, "")

    real_cp = System.find_executable("cp") || "/bin/cp"
    real_chmod = System.find_executable("chmod") || "/bin/chmod"

    write_exe!(Path.join(stub_bin, "id"), """
    #!/bin/sh
    printf 'id %s\\n' "$*" >> "$STUB_LOG"
    if [ "${1:-}" = "-u" ]; then printf '%s\\n' "${STUB_ID_U:-0}"; exit 0; fi
    exit 0
    """)

    write_exe!(Path.join(stub_bin, "systemctl"), """
    #!/bin/sh
    printf 'systemctl %s\\n' "$*" >> "$STUB_LOG"
    case "$1" in
      is-active) if [ -f "$STUB_STATE/active" ]; then exit 0; else exit 1; fi ;;
      stop) rm -f "$STUB_STATE/active"; exit 0 ;;
      start) if [ "${STUB_SYSTEMCTL_START_FAIL:-}" = "1" ]; then exit 1; fi; exit 0 ;;
      *) exit 0 ;;
    esac
    """)

    write_exe!(Path.join(stub_bin, "getent"), """
    #!/bin/sh
    printf 'getent %s\\n' "$*" >> "$STUB_LOG"
    if [ "$1" = "group" ]; then
      if [ "$(cat "$STUB_STATE/group_exists" 2>/dev/null || echo 0)" = "1" ]; then exit 0; else exit 1; fi
    fi
    if [ "$1" = "passwd" ]; then
      if [ "$(cat "$STUB_STATE/user_exists" 2>/dev/null || echo 0)" = "1" ]; then exit 0; else exit 1; fi
    fi
    exit 1
    """)

    write_exe!(Path.join(stub_bin, "groupadd"), """
    #!/bin/sh
    printf 'groupadd %s\\n' "$*" >> "$STUB_LOG"
    exit 0
    """)

    write_exe!(Path.join(stub_bin, "useradd"), """
    #!/bin/sh
    printf 'useradd %s\\n' "$*" >> "$STUB_LOG"
    while [ $# -gt 0 ]; do
      if [ "$1" = "--home-dir" ]; then mkdir -p "$2"; fi
      shift
    done
    exit 0
    """)

    write_exe!(Path.join(stub_bin, "openssl"), """
    #!/bin/sh
    printf 'openssl %s\\n' "$*" >> "$STUB_LOG"
    printf 'stubcookie0123456789abcdef\\n'
    exit 0
    """)

    write_exe!(Path.join(stub_bin, "chown"), """
    #!/bin/sh
    printf 'chown %s\\n' "$*" >> "$STUB_LOG"
    if [ "${STUB_CHOWN_FAIL:-}" = "1" ]; then exit 1; fi
    exit 0
    """)

    write_exe!(Path.join(stub_bin, "chmod"), """
    #!/bin/sh
    printf 'chmod %s\\n' "$*" >> "$STUB_LOG"
    exec #{real_chmod} "$@"
    """)

    write_exe!(Path.join(stub_bin, "cp"), """
    #!/bin/sh
    printf 'cp %s\\n' "$*" >> "$STUB_LOG"
    if [ "${STUB_CP_FAIL:-}" = "1" ]; then exit 3; fi
    exec #{real_cp} "$@"
    """)

    # install stub: logs -o/-g owners, then creates dirs/files with
    # the requested mode using the real binaries.
    write_exe!(Path.join(stub_bin, "install"), """
    #!/bin/sh
    printf 'install %s\\n' "$*" >> "$STUB_LOG"
    dirs=""; mode=""; targets=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -d) dirs=1; shift ;;
        -m) mode="$2"; shift 2 ;;
        -o) shift 2 ;;
        -g) shift 2 ;;
        -*) shift ;;
        *) targets="$targets $1"; shift ;;
      esac
    done
    if [ -n "$dirs" ]; then
      set -- $targets
      for d in "$@"; do
        [ -n "$d" ] || continue
        mkdir -p "$d"
        if [ -n "$mode" ]; then #{real_chmod} "$mode" "$d"; fi
      done
    else
      set -- $targets
      src="$1"; dest="$2"
      mkdir -p "$(dirname "$dest")"
      #{real_cp} "$src" "$dest"
      if [ -n "$mode" ]; then #{real_chmod} "$mode" "$dest"; fi
    fi
    exit 0
    """)

    release = Path.join(tmp, "src_release")
    File.mkdir_p!(Path.join([release, "bin"]))
    File.write!(Path.join([release, "bin", "pi_dc_bridge"]), "#!/bin/sh\necho stub\n")
    File.chmod!(Path.join([release, "bin", "pi_dc_bridge"]), 0o755)
    unit_rel_dir = Path.join([release, "etc", "systemd", "system"])
    File.mkdir_p!(unit_rel_dir)

    File.write!(
      Path.join(unit_rel_dir, "pi_dc_bridge.service"),
      File.read!(@unit_overlay)
    )

    File.mkdir_p!(Path.join([release, "releases"]))
    File.write!(Path.join([release, "releases", "COOKIE"]), "release-cookie\n")

    config_source = Path.join(tmp, "source-config.json")
    File.write!(config_source, "new-config\n")

    systemd_running = Path.join(tmp, "systemd_running")
    File.mkdir_p!(systemd_running)

    %{
      tmp: tmp,
      stub_bin: stub_bin,
      state: state,
      log_file: log_file,
      release: release,
      config_source: config_source,
      install_dir: Path.join(tmp, "install"),
      etc_dir: Path.join(tmp, "etc"),
      config: Path.join(tmp, "etc/config.json"),
      env_file: Path.join(tmp, "etc/pi_dc_bridge.env"),
      log_dir: Path.join(tmp, "logdir"),
      log: Path.join(tmp, "logdir/bridge.log"),
      unit_dir: Path.join(tmp, "systemd"),
      home: Path.join(tmp, "home"),
      systemd_running: systemd_running
    }
  end

  defp run_script(h, extra_env \\ [], extra_args \\ [], release_override \\ nil) do
    defaults = %{
      "PATH" => h.stub_bin <> ":" <> System.get_env("PATH", ""),
      "STUB_LOG" => h.log_file,
      "STUB_STATE" => h.state,
      "STUB_ID_U" => "0",
      "pi_dc_bridge_user" => "svcuser",
      "pi_dc_bridge_dir" => h.install_dir,
      "pi_dc_bridge_config" => h.config,
      "pi_dc_bridge_env_file" => h.env_file,
      "pi_dc_bridge_log" => h.log,
      "pi_dc_bridge_unit_dir" => h.unit_dir,
      "pi_dc_bridge_home" => h.home,
      "pi_dc_bridge_systemd_dir" => h.systemd_running
    }

    env = defaults |> Map.merge(Map.new(extra_env)) |> Map.to_list()
    args = extra_args ++ ["--release", release_override || h.release, "--config", h.config_source]
    System.cmd("sh", [@script | args], env: env, stderr_to_stdout: true)
  end

  defp calls(h), do: File.read!(h.log_file)

  defp set_active(h), do: File.write!(Path.join(h.state, "active"), "")

  defp set_accounts_exist(h), do: File.write!(Path.join(h.state, "group_exists"), "1")

  defp set_users_exist(h), do: File.write!(Path.join(h.state, "user_exists"), "1")

  test "behavioral: fresh install stops before copy, templates unit, starts last" do
    h = harness()
    set_active(h)
    # group_exists/user_exists absent => creation path; group defaults
    # to the user (svcuser) when pi_dc_bridge_group is unset.

    assert {output, 0} = run_script(h)
    assert output =~ "pi_dc_bridge installed"

    log = calls(h)
    assert log =~ "getent group svcuser"
    assert log =~ "getent passwd svcuser"
    assert log =~ "groupadd --system svcuser"
    assert log =~ "--gid svcuser"
    assert log =~ "--home-dir #{h.home}"
    assert idx(log, "groupadd --system svcuser") < idx(log, "useradd --system")
    assert idx(log, "useradd --system") < idx(log, "systemctl stop pi_dc_bridge")
    assert idx(log, "systemctl stop pi_dc_bridge") < idx(log, "cp -Rp")
    assert idx(log, "systemctl daemon-reload") < idx(log, "systemctl enable pi_dc_bridge")

    assert idx(log, "systemctl enable pi_dc_bridge") <
             idx(log, "systemctl start pi_dc_bridge")

    # Config/env dirs created root-owned 0750 via install stub.
    assert log =~ "install -d -m 0750 -o root -g svcuser #{h.etc_dir}"

    # Rendered unit carries the overridden user/group/paths.
    unit = File.read!(Path.join([h.unit_dir, "pi_dc_bridge.service"]))
    assert unit =~ "User=svcuser"
    assert unit =~ "Group=svcuser"
    assert unit =~ "WorkingDirectory=#{h.install_dir}"
    assert unit =~ "Environment=PI_DC_CONFIG=#{h.config}"
    assert unit =~ "Environment=LOG_FILE=#{h.log}"
    assert unit =~ "EnvironmentFile=#{h.env_file}"
    assert unit =~ "ExecStart=#{h.install_dir}/bin/pi_dc_bridge start"
    assert unit =~ "ExecStop=-#{h.install_dir}/bin/pi_dc_bridge stop"

    # Files installed/created with expected contents and modes.
    assert File.read!(h.config) == "new-config\n"
    assert mode_of(h.config) == 0o600
    assert File.read!(h.env_file) == "RELEASE_COOKIE=stubcookie0123456789abcdef\n"
    assert mode_of(h.env_file) == 0o600
    assert mode_of(h.etc_dir) == 0o750
    assert mode_of(h.install_dir) == 0o700
    assert mode_of(Path.join([h.install_dir, "accounts"])) == 0o700
    assert mode_of(Path.join([h.install_dir, "data"])) == 0o700
    assert mode_of(h.log_dir) == 0o700
    assert File.exists?(h.log)
    assert mode_of(h.log) == 0o600
    assert mode_of(h.home) == 0o700
    assert mode_of(Path.join([h.install_dir, "releases", "COOKIE"])) == 0o600

    # The env file is never chown'ed away from root.
    for line <- String.split(log, "\n") do
      refute String.contains?(line, "chown") and String.contains?(line, "pi_dc_bridge.env"),
             "env file must stay root-owned: #{inspect(line)}"
    end

    File.rm_rf!(h.tmp)
  end

  test "behavioral: --no-start leaves a stopped service stopped and preserves existing files" do
    h = harness()
    set_active(h)
    set_accounts_exist(h)
    set_users_exist(h)

    # Pre-existing release install with preserved accounts/data.
    File.mkdir_p!(Path.join([h.install_dir, "bin"]))
    File.write!(Path.join([h.install_dir, "bin", "pi_dc_bridge"]), "old-binary\n")
    File.mkdir_p!(Path.join([h.install_dir, "accounts"]))
    File.write!(Path.join([h.install_dir, "accounts", "keep.txt"]), "keep-account\n")
    File.mkdir_p!(Path.join([h.install_dir, "data"]))
    File.write!(Path.join([h.install_dir, "data", "keep.txt"]), "keep-data\n")

    # Pre-existing config dir (0755) must be left alone; existing
    # config and env (last cookie assignment valid) are preserved.
    File.mkdir_p!(h.etc_dir)
    File.chmod!(h.etc_dir, 0o755)
    File.write!(h.config, "old-config\n")
    File.write!(h.env_file, "RELEASE_COOKIE=\nRELEASE_COOKIE=validcookie\n")

    # Pre-existing unit dir with a narrower mode is not widened.
    File.mkdir_p!(h.unit_dir)
    File.chmod!(h.unit_dir, 0o750)

    assert {output, 0} = run_script(h, [], ["--no-start"])
    assert output =~ "left stopped"

    log = calls(h)
    assert idx(log, "systemctl stop pi_dc_bridge") < idx(log, "cp -Rp")
    assert log =~ "systemctl daemon-reload"
    assert log =~ "systemctl enable pi_dc_bridge"
    refute log =~ "systemctl start pi_dc_bridge"
    # Existing accounts: no creation, no home creation/repair.
    refute log =~ "groupadd"
    refute log =~ "useradd"
    refute File.exists?(h.home)

    assert File.read!(Path.join([h.install_dir, "accounts", "keep.txt"])) == "keep-account\n"
    assert File.read!(Path.join([h.install_dir, "data", "keep.txt"])) == "keep-data\n"
    assert File.read!(h.config) == "old-config\n"
    assert File.read!(h.env_file) == "RELEASE_COOKIE=\nRELEASE_COOKIE=validcookie\n"
    assert mode_of(h.etc_dir) == 0o755
    assert mode_of(h.unit_dir) == 0o750

    File.rm_rf!(h.tmp)
  end

  test "behavioral: failure after stopping attempts restart and keeps original status" do
    h = harness()
    set_active(h)
    set_accounts_exist(h)
    set_users_exist(h)

    assert {output, status} =
             run_script(h, [
               {"STUB_CP_FAIL", "1"},
               {"STUB_SYSTEMCTL_START_FAIL", "1"}
             ])

    # cp stub exits 3; the EXIT trap must not swallow that status even
    # though its recovery `systemctl start` also fails.
    assert status == 3
    assert output =~ "recover with: systemctl start pi_dc_bridge"

    log = calls(h)
    assert idx(log, "systemctl stop pi_dc_bridge") < idx(log, "cp -Rp")
    assert idx(log, "cp -Rp") < idx(log, "systemctl start pi_dc_bridge")

    File.rm_rf!(h.tmp)
  end

  test "behavioral: preflight rejects non-root, non-systemd, reserved/relative/unsafe paths and bad cookie before mutation" do
    scenarios = [
      {"non-root", [{"STUB_ID_U", "1000"}], nil, "must run as root"},
      {"non-systemd", [{"pi_dc_bridge_systemd_dir", "/nonexistent-pi-dc-bridge-systemd"}], nil,
       "systemd does not appear to be running"}
    ]

    for {name, extra_env, _release, needle} <- scenarios do
      h = harness()
      {output, status} = run_script(h, extra_env)
      assert status != 0, "#{name} must fail"
      assert output =~ needle, "#{name}: #{inspect(output)}"
      log = calls(h)
      refute log =~ "cp -Rp", "#{name} must not copy before preflight"
      refute log =~ "groupadd", "#{name} must not mutate accounts"
      refute log =~ "systemctl stop", "#{name} must not stop the service"
      File.rm_rf!(h.tmp)
    end

    for {name, overrides} <- [
          {"reserved install dir", %{"pi_dc_bridge_dir" => "/etc"}},
          {"relative install dir", %{"pi_dc_bridge_dir" => "relative/path"}},
          {"empty-ish unit dir", %{"pi_dc_bridge_unit_dir" => "relative/systemd"}},
          {"percent in install dir", %{"pi_dc_bridge_dir" => "/tmp/bad%dir"}}
        ] do
      h = harness()

      {output, status} =
        run_script(h, Map.to_list(overrides))

      assert status != 0, "#{name} must fail"
      assert output =~ "error:", "#{name}: #{inspect(output)}"
      log = calls(h)
      refute log =~ "cp -Rp", "#{name} must not copy before preflight"
      refute log =~ "groupadd", "#{name} must not mutate accounts"
      refute log =~ "systemctl stop", "#{name} must not stop the service"
      File.rm_rf!(h.tmp)
    end

    # Bad cookie: last assignment empty (despite an earlier good one).
    h = harness()
    File.mkdir_p!(h.etc_dir)
    File.write!(h.env_file, "RELEASE_COOKIE=goodcookie\nRELEASE_COOKIE=\n")
    {output, status} = run_script(h)
    assert status != 0
    assert output =~ "add RELEASE_COOKIE=<value>"
    assert output =~ "or remove the file"
    log = calls(h)
    refute log =~ "cp -Rp"
    refute log =~ "groupadd"
    refute log =~ "systemctl stop"
    File.rm_rf!(h.tmp)
  end

  test "behavioral: release inside the install dir is rejected before mutation" do
    h = harness()
    nested = Path.join([h.install_dir, "subrelease"])
    File.mkdir_p!(Path.join([nested, "bin"]))
    File.write!(Path.join([nested, "bin", "pi_dc_bridge"]), "x\n")
    unit_rel_dir = Path.join([nested, "etc", "systemd", "system"])
    File.mkdir_p!(unit_rel_dir)
    File.write!(Path.join(unit_rel_dir, "pi_dc_bridge.service"), File.read!(@unit_overlay))

    {output, status} = run_script(h, [], [], nested)
    assert status != 0
    assert output =~ "must not equal or be inside"
    refute calls(h) =~ "cp -Rp"
    File.rm_rf!(h.tmp)
  end

  test "docs/linux.md leads with the script and keeps manual reference" do
    assert File.exists?(@docs)
    docs = File.read!(@docs)

    refute docs =~ "djinn"
    refute docs =~ "_pi_dc_bridge"

    # Primary path, in order.
    assert idx(docs, "MIX_ENV=prod mix release pi_dc_bridge --overwrite") <
             idx(docs, "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json")

    for needle <- [
          "scripts/install-linux.sh",
          "sudo env pi_dc_bridge_user=",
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
          "/health",
          # --no-start stops an active service and leaves it stopped.
          "stops an active service before updating and leaves it stopped",
          # Missing accounts/homes only; existing ones untouched.
          "creates the service group/user and home only when they are",
          "existing accounts and homes are untouched",
          "cannot repair a pre-existing missing home",
          # Root-owned config/env dir, service-owned files/dirs.
          "root-owned\n`0750` (`root:$group`)",
          "service-owned config file `0600`",
          "`root:root` env file `0600`",
          "release, log, `accounts/` and"
        ] do
      assert docs =~ needle, "docs/linux.md is missing: #{inspect(needle)}"
    end

    # Flags table defaults.
    assert docs =~ "| `--config PATH` | `config.json` |"
    assert docs =~ "| `--no-start` | | Install/enable only; stops an active service"

    # Manual reference retained below the script-first sections.
    manual_idx = idx(docs, "## Manual reference")

    assert manual_idx >
             idx(docs, "sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json")

    for needle <- [
          "SERVICE_USER=pi_dc_bridge",
          "SERVICE_GROUP=pi_dc_bridge",
          "CONFIG_SOURCE=\"$HOME/pi-dc-bridge-config.json\"",
          "install -d -m 750 -o root -g \"$SERVICE_GROUP\" /etc/pi_dc_bridge",
          "install -d -m 700 -o \"$SERVICE_USER\" -g \"$SERVICE_GROUP\"",
          "if [ ! -f /etc/pi_dc_bridge/config.json ]; then install -m 600",
          "COOKIE=\"$(openssl rand -hex 32)\"",
          "[ -n \"$COOKIE\" ]",
          "( umask 077; printf 'RELEASE_COOKIE=%s\\n'",
          "grep '^RELEASE_COOKIE=' /etc/pi_dc_bridge/pi_dc_bridge.env | tail -n 1",
          "add RELEASE_COOKIE=<value> as the last assignment or remove the file",
          "systemctl enable --now pi_dc_bridge",
          "only falls back to `releases/COOKIE`",
          "## Manual equivalent",
          "set -a; . /etc/pi_dc_bridge/pi_dc_bridge.env; set +a",
          "[ -n \"${RELEASE_COOKIE:-}\" ]",
          "runuser -u \"$SERVICE_USER\" -- env",
          "su -s /bin/sh",
          "RELEASE_DISTRIBUTION=none",
          "systemctl edit pi_dc_bridge",
          "ExecStop=-/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop",
          "sudo tail -f /var/log/pi_dc_bridge/bridge.log",
          "are overwritten on the next script rerun"
        ] do
      assert docs =~ needle, "docs/linux.md manual reference is missing: #{inspect(needle)}"
    end

    # getent-based manual existence checks with grep fallbacks.
    assert docs =~
             ~S(getent group "$SERVICE_GROUP" >/dev/null 2>&1 || grep -q "^${SERVICE_GROUP}:" /etc/group)

    assert docs =~
             ~S(getent passwd "$SERVICE_USER" >/dev/null 2>&1 || grep -q "^${SERVICE_USER}:" /etc/passwd)

    # No distro package assumptions.
    for pkg <- ["apt-get", "apt install", "yum install", "dnf install", "apk add", "pacman -S"] do
      refute docs =~ pkg, "docs/linux.md must not assume distro packages: #{pkg}"
    end

    # Update section: rebuild + rerun the script, stop before copy.
    update = section_between(docs, "## Update")
    assert update =~ "MIX_ENV=prod mix release pi_dc_bridge --overwrite"
    assert update =~ "scripts/install-linux.sh"
    assert update =~ "--no-start"
    assert update =~ "restarts a previously stopped service"

    assert idx(update, "systemctl stop pi_dc_bridge") <
             idx(update, "cp -Rp _build/prod/rel/pi_dc_bridge/.")

    assert idx(update, "cp -Rp _build/prod/rel/pi_dc_bridge/.") <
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
