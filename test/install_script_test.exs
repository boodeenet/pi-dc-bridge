defmodule PiDcBridge.InstallScriptTest do
  use ExUnit.Case, async: false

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
