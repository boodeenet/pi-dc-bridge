defmodule PiDcBridge.ExtensionTest do
  use ExUnit.Case, async: false

  # The smoke test is dominated by fixed wall-clock lock waits and
  # takes ~65s locally; 120s leaves headroom without masking hangs.
  @tag timeout: 120_000
  test "extension isolated smoke test passes" do
    case System.find_executable("node") do
      nil ->
        :ok

      node ->
        script = Path.expand("scripts/extension_smoke.mjs", File.cwd!())

        {output, status} =
          System.cmd(node, [script], stderr_to_stdout: true, cd: File.cwd!())

        assert status == 0, "extension smoke test failed:\n#{output}"
        assert output =~ "extension smoke test passed"
    end
  end
end
