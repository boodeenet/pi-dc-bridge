defmodule PiDcBridge.RcScriptTest do
  use ExUnit.Case, async: false

  @script Path.expand("../rel/overlays/etc/rc.d/pi_dc_bridge", __DIR__)

  test "defines service commands before run_rc_command and uses neutral user" do
    content = File.read!(@script)
    run_pos = :binary.match(content, ~s(run_rc_command "$1")) |> elem(0)

    for fun <- ~w(pi_dc_bridge_start pi_dc_bridge_stop pi_dc_bridge_status) do
      pos = content |> :binary.match("#{fun}()") |> elem(0)
      assert pos < run_pos, "#{fun} must be defined before run_rc_command"
    end

    refute content =~ "djinn"
    assert content =~ ~s(pi_dc_bridge_user:="_pi_dc_bridge")

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end
end
