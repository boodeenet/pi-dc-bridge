defmodule PiDcBridge.LogRotationTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.TestHelpers

  test "logger_std_h rotates by size and caps archives" do
    tmp = TestHelpers.tmp_dir("rotation")
    path = Path.join(tmp, "bridge.log")
    id = :pi_dc_bridge_rotation_test

    on_exit(fn ->
      _ = :logger.remove_handler(id)
      File.rm_rf(tmp)
    end)

    assert :ok =
             :logger.add_handler(id, :logger_std_h, %{
               level: :info,
               config: %{
                 file: String.to_charlist(path),
                 max_no_bytes: 512,
                 max_no_files: 2
               }
             })

    log_batch = fn count ->
      for _ <- 1..count do
        :logger.info(String.duplicate("x", 120))
      end
    end

    log_batch.(30)
    :logger_std_h.filesync(id)

    rotated = wait_for_file(path <> ".0")
    files = Path.wildcard(path <> "*")
    assert rotated, "expected archive to exist, files: #{inspect(files)}"

    assert File.exists?(path)
    assert File.exists?(path <> ".0")
    assert File.exists?(path <> ".1")
    refute File.exists?(path <> ".2")
    assert length(Path.wildcard(Path.join(tmp, "bridge.log*"))) <= 3

    # Keep logging after archives exist; the cap must still hold.
    log_batch.(30)
    :logger_std_h.filesync(id)

    assert wait_for_file(path <> ".0")
    refute File.exists?(path <> ".2")
    assert length(Path.wildcard(Path.join(tmp, "bridge.log*"))) <= 3
  end

  defp wait_for_file(path, attempts \\ 50) do
    Enum.reduce_while(1..attempts, false, fn _, _acc ->
      if File.exists?(path) do
        {:halt, true}
      else
        Process.sleep(20)
        {:cont, false}
      end
    end)
  end
end
