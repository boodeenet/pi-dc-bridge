defmodule PiDcBridge.InstallScriptTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.TestHelpers

  @script Path.expand("../scripts/install-freebsd.sh", __DIR__)
  @alias_script Path.expand("../scripts/freebsd_install.sh", __DIR__)

  test "install script exists, is executable and passes sh -n" do
    assert File.exists?(@script)
    assert File.stat!(@script).mode |> Bitwise.band(0o111) != 0
    # Alias named in the milestone task; resolves to the same script.
    assert File.exists?(@alias_script)
    assert File.read!(@alias_script) == File.read!(@script)

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end

  test "install script is POSIX sh with idempotent, neutral defaults" do
    content = File.read!(@script)

    assert String.starts_with?(content, "#!/bin/sh")
    assert content =~ "set -eu"
    refute content =~ "djinn"
    refute content =~ "[["
    refute content =~ "rsync"

    # Env-overridable defaults mirroring the rc.d variables.
    assert content =~ ~s(pi_dc_bridge_user="${pi_dc_bridge_user:-_pi_dc_bridge}")
    assert content =~ ~s(pi_dc_bridge_dir="${pi_dc_bridge_dir:-/usr/local/pi_dc_bridge}")
    assert content =~ "pi_dc_bridge_config:-/usr/local/etc/pi_dc_bridge/config.json"
    assert content =~ "pi_dc_bridge_cookie_file:-/usr/local/etc/pi_dc_bridge/cookie"
    assert content =~ "pi_dc_bridge_log:-/var/log/pi_dc_bridge/bridge.log"
    assert content =~ ~s(pi_dc_bridge_env="${pi_dc_bridge_env:-}")
    assert content =~ "_build/prod/rel/pi_dc_bridge"

    # Flags.
    assert content =~ "--release"
    assert content =~ "--config"
    assert content =~ "--no-start"
    assert content =~ "--help"

    # Symlinked log path is refused in preflight, before any mutation.
    assert content =~ ~s(if [ -L "${pi_dc_bridge_log}" ]; then)
    assert content =~ "error: log path must not be a symlink:"
    assert content =~ "exit 1"

    symlink_pos = :binary.match(content, ~s([ -L "${pi_dc_bridge_log}" ])) |> elem(0)
    pw_pos = :binary.match(content, "pw useradd") |> elem(0)
    assert symlink_pos < pw_pos

    # Release validation before anything is changed.
    assert content =~ ~s([ ! -f "${release_dir}/bin/pi_dc_bridge" ])
    assert content =~ ~s([ ! -f "${release_dir}/etc/rc.d/pi_dc_bridge" ])

    # Idempotent service user: pw only when id -u fails.
    assert content =~ ~s(id -u "${pi_dc_bridge_user}")
    assert content =~ "pw useradd -n \"${pi_dc_bridge_user}\""
    assert content =~ "/sbin/nologin"

    # Directories, release copy and rc.d install.
    assert content =~ "mkdir -p"
    assert content =~ ~s(cp -a "${release_dir}/." "${pi_dc_bridge_dir}/")

    assert content =~
             ~s(install -m 755 "${pi_dc_bridge_dir}/etc/rc.d/pi_dc_bridge" /usr/local/etc/rc.d/pi_dc_bridge)

    assert content =~ ~s("${pi_dc_bridge_dir}/accounts")
    assert content =~ ~s("${pi_dc_bridge_dir}/data")

    # Config installed only when missing (600), otherwise untouched.
    assert content =~ ~s(if [ ! -f "${pi_dc_bridge_config}" ])
    assert content =~ "install -m 600"

    # Cookie created only when missing; existing cookie preserved.
    assert content =~ ~s(if [ ! -f "${pi_dc_bridge_cookie_file}" ])
    assert content =~ ~s(openssl rand -hex 32 > "${pi_dc_bridge_cookie_file}")
    assert content =~ "chmod 600"

    # Release COOKIE copied with the release is tightened to 0600.
    assert content =~ ~s([ -f "${pi_dc_bridge_dir}/releases/COOKIE" ])
    assert content =~ ~s(chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE")

    cp_pos =
      :binary.match(content, ~s(cp -a "${release_dir}/." "${pi_dc_bridge_dir}/")) |> elem(0)

    cookie_pos =
      :binary.match(content, ~s(chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE")) |> elem(0)

    assert cookie_pos > cp_pos

    # Ownership/permissions on service-owned paths only.
    assert content =~ ~s(chown -R "${pi_dc_bridge_user}" "${pi_dc_bridge_dir}")
    assert content =~ "chmod 700"
    assert content =~ "chmod 600"

    # A running service is stopped before the release copy so binaries in
    # use are not overwritten (cp: Text file busy), and restarted after.
    stop_pos = :binary.match(content, "service pi_dc_bridge stop") |> elem(0)
    assert stop_pos < cp_pos
    assert content =~ "was_stopped"
    assert content =~ "installation failed; attempting to restart pi_dc_bridge"
    assert content =~ "--no-start: stopping active pi_dc_bridge service"
    assert content =~ "was left stopped for this update (--no-start)"

    # rc.conf + optional start.
    assert content =~ "sysrc pi_dc_bridge_enable=YES"
    assert content =~ ~s(sysrc "pi_dc_bridge_dir=${pi_dc_bridge_dir}")
    assert content =~ ~s(sysrc "pi_dc_bridge_config=${pi_dc_bridge_config}")
    assert content =~ ~s(sysrc "pi_dc_bridge_cookie_file=${pi_dc_bridge_cookie_file}")
    assert content =~ ~s(sysrc "pi_dc_bridge_log=${pi_dc_bridge_log}")
    assert content =~ "pi_dc_bridge_env"
    assert content =~ "service pi_dc_bridge start"
    assert content =~ "service pi_dc_bridge status"
    # Release rebuild hints use --overwrite so rerunning the build replaces
    # an existing release directory.
    assert content =~ "MIX_ENV=prod mix release pi_dc_bridge --overwrite"
    assert content =~ "build it first: MIX_ENV=prod mix release pi_dc_bridge --overwrite"
  end

  defp make_stub(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  defp build_stubs(tmp) do
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    log = Path.join(tmp, "calls.log")
    running = Path.join(tmp, "running")
    fail_cp = Path.join(tmp, "fail-cp")

    preamble = ~s|printf '%s %s\\n' "$(basename "$0")" "$*" >> "${STUB_LOG}"\n|

    for name <- ~w(id pw mkdir install touch chmod chown sysrc) do
      body = if name == "id", do: preamble <> "exit 1\n", else: preamble <> "exit 0\n"
      make_stub(bin, name, body)
    end

    make_stub(bin, "openssl", preamble <> "echo deadbeef\n")

    make_stub(
      bin,
      "cp",
      preamble <> ~s(if [ -f "${STUB_FAIL_CP}" ]; then exit 1; fi\nexit 0\n)
    )

    make_stub(bin, "service", """
    #{preamble}case "$*" in
      *" status") [ -f "${STUB_RUNNING}" ] && exit 0 || exit 1 ;;
      *" stop")
        if [ -n "${STUB_STOP_FAIL:-}" ]; then exit 1; fi
        rm -f "${STUB_RUNNING}"
        exit 0
        ;;
      *" start") : > "${STUB_RUNNING}"; exit 0 ;;
    esac
    exit 0
    """)

    release = Path.join(tmp, "release")
    File.mkdir_p!(Path.join([release, "bin"]))
    File.mkdir_p!(Path.join([release, "etc", "rc.d"]))
    File.write!(Path.join([release, "bin", "pi_dc_bridge"]), "")
    File.write!(Path.join([release, "etc", "rc.d", "pi_dc_bridge"]), "")
    cfg = Path.join(tmp, "config.json")
    File.write!(cfg, "{}")
    File.mkdir_p!(Path.join(tmp, "etc"))
    File.mkdir_p!(Path.join(tmp, "installed"))

    %{
      bin: bin,
      log: log,
      running: running,
      fail_cp: fail_cp,
      release: release,
      cfg: cfg,
      dir: Path.join(tmp, "installed"),
      etc: Path.join(tmp, "etc"),
      log_file: Path.join(tmp, "bridge.log"),
      pidfile: Path.join(tmp, "service.pid")
    }
  end

  defp run_install(s, args, extra_env \\ []) do
    env =
      [
        {"PATH", "#{s.bin}:/usr/bin:/bin"},
        {"STUB_LOG", s.log},
        {"STUB_RUNNING", s.running},
        {"STUB_FAIL_CP", s.fail_cp},
        {"pi_dc_bridge_dir", s.dir},
        {"pi_dc_bridge_config", Path.join(s.etc, "config.json")},
        {"pi_dc_bridge_cookie_file", Path.join(s.etc, "cookie")},
        {"pi_dc_bridge_log", s.log_file},
        {"pi_dc_bridge_pidfile", s.pidfile},
        {"pi_dc_bridge_stop_steps", "2"}
      ] ++ extra_env

    System.cmd(
      "sh",
      [@script, "--release", s.release, "--config", s.cfg | args],
      env: env,
      stderr_to_stdout: true
    )
  end

  defp calls(s) do
    case File.read(s.log) do
      {:ok, content} -> String.split(content, "\n", trim: true)
      {:error, _} -> []
    end
  end

  test "stops a running service before copying the release and manages restart" do
    if System.find_executable("sh") do
      tmp = TestHelpers.tmp_dir("freebsd-install")
      on_exit(fn -> File.rm_rf(tmp) end)
      s = build_stubs(tmp)

      # Active service: stop before cp, start after cp.
      File.write!(s.running, "")
      {_out, status} = run_install(s, [])
      assert status == 0
      list = calls(s)
      stop_i = Enum.find_index(list, &(&1 =~ "service pi_dc_bridge stop"))
      cp_i = Enum.find_index(list, &String.starts_with?(&1, "cp "))
      start_i = Enum.find_index(list, &(&1 =~ "service pi_dc_bridge start"))
      assert stop_i && cp_i && start_i
      assert stop_i < cp_i
      assert cp_i < start_i

      # --no-start with an active service: stopped and left stopped.
      File.write!(s.running, "")
      File.rm(s.log)
      {out, status} = run_install(s, ["--no-start"])
      assert status == 0
      list = calls(s)
      assert Enum.any?(list, &(&1 =~ "service pi_dc_bridge stop"))
      refute Enum.any?(list, &(&1 =~ "service pi_dc_bridge start"))
      assert out =~ "was left stopped"

      # Fresh install (not running): no stop call, service started.
      File.rm(s.running)
      File.rm(s.log)
      {_out, status} = run_install(s, [])
      assert status == 0
      list = calls(s)
      refute Enum.any?(list, &(&1 =~ "service pi_dc_bridge stop"))
      assert Enum.any?(list, &(&1 =~ "service pi_dc_bridge start"))

      # Failure after stopping an active service: restart attempted.
      File.write!(s.running, "")
      File.write!(s.fail_cp, "")
      File.rm(s.log)
      {out, status} = run_install(s, [])
      assert status != 0
      list = calls(s)
      assert Enum.any?(list, &(&1 =~ "service pi_dc_bridge stop"))
      assert Enum.any?(list, &(&1 =~ "service pi_dc_bridge start"))
      assert out =~ "attempting to restart"

      # Stop fails while the service stays up: error and no restart attempt.
      File.write!(s.running, "")
      File.rm(s.fail_cp)
      File.rm(s.log)
      {out, status} = run_install(s, [], [{"STUB_STOP_FAIL", "1"}])
      assert status != 0
      list = calls(s)
      assert out =~ "service stop exited 1"
      refute Enum.any?(list, &(&1 =~ "service pi_dc_bridge start"))
    end
  end

  test "install script --help exits 0 and rejects unknown flags" do
    if System.find_executable("sh") do
      assert {output, 0} = System.cmd("sh", [@script, "--help"], stderr_to_stdout: true)
      assert output =~ "Usage"
      assert output =~ "--release"
      assert output =~ "--config"
      assert output =~ "--no-start"
      assert output =~ "pi_dc_bridge_env"
      assert output =~ "MIX_ENV=prod mix release pi_dc_bridge --overwrite"

      assert {output, status} =
               System.cmd("sh", [@script, "--bogus"], stderr_to_stdout: true)

      assert status != 0
      assert output =~ "unknown flag"
    end
  end
end
