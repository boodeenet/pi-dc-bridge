defmodule PiDcBridge.TestHelpersTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.TestHelpers

  test "stop_if_alive/1 stops a live GenServer and is idempotent" do
    {:ok, pid} = Agent.start_link(fn -> :ok end)

    assert :ok = TestHelpers.stop_if_alive(pid)
    refute Process.alive?(pid)

    # Already stopped: a plain GenServer.stop/1 here would exit (the flaky
    # on_exit failure this helper exists to prevent); calling again is fine.
    assert :ok = TestHelpers.stop_if_alive(pid)
  end

  test "stop_if_alive/1 tolerates dead pids and nil" do
    pid = spawn(fn -> :ok end)
    TestHelpers.wait_until!(fn -> not Process.alive?(pid) end)

    assert :ok = TestHelpers.stop_if_alive(pid)
    assert :ok = TestHelpers.stop_if_alive(nil)
  end
end
