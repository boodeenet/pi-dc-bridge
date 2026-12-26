defmodule PiDcBridge.ExtensionTest do
  use ExUnit.Case, async: false

  # The smoke test includes fixed wall-clock lock/restart waits and takes
  # ~100s locally; 240s leaves headroom without masking hangs.
  @tag timeout: 240_000
  test "extension isolated smoke test passes" do
    case System.find_executable("node") do
      nil ->
        if System.get_env("ALLOW_MISSING_NODE") == "1" do
          :ok
        else
          flunk(
            "node executable not found on PATH; extension smoke test requires node " <>
              "(set ALLOW_MISSING_NODE=1 to skip explicitly)"
          )
        end

      node ->
        script = Path.expand("scripts/extension_smoke.mjs", File.cwd!())

        {output, status} =
          System.cmd(node, [script], stderr_to_stdout: true, cd: File.cwd!())

        assert status == 0, "extension smoke test failed:\n#{output}"
        assert output =~ "extension smoke test passed"
    end
  end
end
