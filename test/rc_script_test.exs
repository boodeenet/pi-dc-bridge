defmodule PiDcBridge.RcScriptTest do
  use ExUnit.Case, async: false

  @script Path.expand("../rel/overlays/etc/rc.d/pi_dc_bridge", __DIR__)

  test "defines service commands before run_rc_command and uses neutral user" do
    content = File.read!(@script)
    run_pos = :binary.match(content, ~s(run_rc_command "$1")) |> elem(0)

    for fun <-
          ~w(pi_dc_bridge_start pi_dc_bridge_stop pi_dc_bridge_wait_stopped pi_dc_bridge_status) do
      pos = content |> :binary.match("#{fun}()") |> elem(0)
      assert pos < run_pos, "#{fun} must be defined before run_rc_command"
    end

    refute content =~ "djinn"
    assert content =~ ~s(pi_dc_bridge_user:="_pi_dc_bridge")
    assert content =~ ~s(: ${pi_dc_bridge_stop_timeout:=15})
    assert content =~ ~s(extra_commands="status")

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end

  test "stop waits for exit with TERM/KILL fallback and pidfile cleanup" do
    content = File.read!(@script)
    stop = function_body(content, "pi_dc_bridge_stop")
    wait = function_body(content, "pi_dc_bridge_wait_stopped")
    start = function_body(content, "pi_dc_bridge_start")

    # Stop tries the graceful RPC path first, then TERM fallback, then waits.
    assert stop =~ ~s(bin/pi_dc_bridge" stop)
    assert stop =~ "pi_dc_bridge_wait_stopped"
    assert stop =~ "rpc_ok"

    # Stop RPC applies the same env (incl. custom RELEASE_NODE) as start.
    assert stop =~ ~s(${pi_dc_bridge_env})
    assert stop =~ "RELEASE_NODE"
    assert stop =~ "RELEASE_COOKIE"
    assert start =~ ~s(${pi_dc_bridge_env})

    # Early stdout/stderr goes to the log via daemon(8) -o.
    assert start =~ ~s(-o "${pi_dc_bridge_log}")

    # A symlinked log path is refused before mkdir/touch/chown of the log.
    assert start =~ ~s(if [ -L "${pi_dc_bridge_log}" ]; then)
    assert start =~ "must not be a symlink"
    assert start =~ "return 1"

    # Wait polls the captured pid in bounded 0.2s steps, then TERM, then KILL.
    assert wait =~ ~s(kill -0 "${pid}")
    assert wait =~ "sleep 0.2"
    assert wait =~ "sleep 1"
    assert wait =~ "pi_dc_bridge_stop_timeout"
    assert wait =~ ~s(kill -TERM "${pid}")
    assert wait =~ ~s(kill -KILL "${pid}")
    assert wait =~ ~s(rm -f "${pidfile}")

    # Restrictive umask is set before log paths are checked in start.
    assert start =~ "umask 077"
    umask_pos = :binary.match(start, "umask 077") |> elem(0)
    logdir_pos = :binary.match(start, "log directory") |> elem(0)
    assert umask_pos < logdir_pos
    symlink_pos = :binary.match(start, ~s([ -L "${pi_dc_bridge_log}" ])) |> elem(0)
    assert symlink_pos < logdir_pos

    # Start cleans a stale/invalid pidfile before daemon(8), but a live pid
    # is a hard stop, never removed.
    assert start =~ ~s(rm -f "${pidfile}")
    assert start =~ "already running as pid"
    rm_pos = :binary.match(start, ~s(rm -f "${pidfile}")) |> elem(0)
    daemon_pos = :binary.match(start, ~s(-p "${pidfile}")) |> elem(0)
    assert rm_pos < daemon_pos
  end

  test "pid values are validated before any kill (invalid-kill safety)" do
    content = File.read!(@script)

    for fun <- ~w(pi_dc_bridge_start pi_dc_bridge_stop pi_dc_bridge_wait_stopped) do
      body = function_body(content, fun)
      assert body =~ "*[!0-9]*", "#{fun} must guard against empty/non-numeric pid"
      refute body =~ ~s(kill "$(cat), "#{fun} must not kill unvalidated pidfile content"
    end

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end

  test "exports the cookie instead of passing it in argv and never chowns the log as root" do
    content = File.read!(@script)

    assert content =~ "export RELEASE_COOKIE RELEASE_NODE"
    refute content =~ ~r/env \\\n\t\tRELEASE_COOKIE/
    refute content =~ ~s(touch "${pi_dc_bridge_log}")
    refute content =~ ~s(chown "${pi_dc_bridge_user}" "${pi_dc_bridge_log}")
    assert content =~ "log directory"
    assert content =~ "is missing; create it owned by"
    assert content =~ "must be owned by"
    refute content =~ "daemon(8) and Logger create"
  end

  defp function_body(content, name) do
    start = content |> :binary.match("#{name}()") |> elem(0)
    rest = binary_part(content, start, byte_size(content) - start)
    end_pos = rest |> :binary.match("\n}") |> elem(0)
    binary_part(rest, 0, end_pos + 2)
  end
end
