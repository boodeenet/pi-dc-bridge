defmodule PiDcBridge.ControlSendScriptTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Json, TestHelpers}

  @script Path.expand("../scripts/control_send.sh", __DIR__)

  setup do
    tmp = TestHelpers.tmp_dir("control-send")
    on_exit(fn -> File.rm_rf(tmp) end)
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    args_file = Path.join(tmp, "curl-args.txt")

    fake_curl = Path.join(bin, "curl")

    File.write!(fake_curl, """
    #!/bin/sh
    for a in "$@"; do printf '%s\\n' "$a" >> #{args_file}; done
    """)

    File.chmod!(fake_curl, 0o755)
    {:ok, tmp: tmp, bin: bin, args_file: args_file}
  end

  defp run_script(ctx, args, token) do
    path = ctx.bin <> ":" <> (System.get_env("PATH") || "")

    env = [{"PATH", path}]

    env =
      if token do
        [{"SEND_CONTROL_TOKEN", token} | env]
      else
        [{"SEND_CONTROL_TOKEN", ""} | env]
      end

    System.cmd("sh", [@script | args], env: env, stderr_to_stdout: true)
  end

  defp curl_args(ctx) do
    ctx.args_file |> File.read!() |> String.split("\n", trim: true)
  end

  defp body_arg(ctx) do
    args = curl_args(ctx)
    idx = Enum.find_index(args, &(&1 == "-d"))
    Enum.at(args, idx + 1)
  end

  test "script passes sh -n" do
    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end

    assert File.stat!(@script).mode |> Bitwise.band(0o111) != 0
  end

  test "sends JSON content-type, bearer token, url, and round-trippable escaped body", ctx do
    tricky =
      "quote \" backslash \\ newline\ntab\tcr\rend backspace\b formfeed\f" <>
        <<0x01, 0x0B, 0x1F>>

    {output, status} = run_script(ctx, ["4567", "42", tricky], "tok-123")
    assert status == 0, output

    args = curl_args(ctx)
    assert "content-type: application/json" in args
    assert "authorization: Bearer tok-123" in args
    assert "http://127.0.0.1:4567/send" in args

    decoded = Json.decode(body_arg(ctx))
    assert decoded == %{"chat_id" => 42, "text" => tricky}
  end

  test "preserves trailing newlines in text", ctx do
    tricky = "line1\nline2\n"
    {_output, status} = run_script(ctx, ["4567", "7", tricky], nil)
    assert status == 0
    assert Json.decode(body_arg(ctx)) == %{"chat_id" => 7, "text" => tricky}
  end

  test "omits bearer header when no token is set", ctx do
    {_output, status} = run_script(ctx, ["4567", "42", "hello"], nil)
    assert status == 0
    args = curl_args(ctx)
    assert "content-type: application/json" in args
    refute Enum.any?(args, &String.starts_with?(&1, "authorization:"))
  end

  test "non-numeric chat_id exits non-zero without calling curl", ctx do
    for bad <- ["42x", "x42", "4 2", "-1", "1.5"] do
      File.rm(ctx.args_file)
      {output, status} = run_script(ctx, ["4567", bad, "hello"], "tok")
      assert status != 0, "expected failure for chat_id #{inspect(bad)}"
      assert output =~ "chat_id"
      refute File.exists?(ctx.args_file), "curl must not be called for #{inspect(bad)}"
    end
  end

  test "token containing CR or LF is rejected before curl is called", ctx do
    for bad_token <- ["tok\nen", "tok\ren", "tok\n"] do
      File.rm(ctx.args_file)
      {output, status} = run_script(ctx, ["4567", "42", "hello"], bad_token)
      assert status != 0, "expected failure for token #{inspect(bad_token)}"
      assert output =~ "SEND_CONTROL_TOKEN"
      refute File.exists?(ctx.args_file)
    end
  end
end
