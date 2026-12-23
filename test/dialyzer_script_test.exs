defmodule PiDcBridge.DialyzerScriptTest do
  use ExUnit.Case, async: true

  alias PiDcBridge.TestHelpers

  @script Path.expand("../scripts/dialyzer.sh", __DIR__)
  @mix_exs Path.expand("../mix.exs", __DIR__)
  @readme Path.expand("../README.md", __DIR__)

  test "dialyzer script exists, is executable and passes sh -n" do
    assert File.exists?(@script)
    assert File.stat!(@script).mode |> Bitwise.band(0o111) != 0
    assert File.read!(@script) |> String.starts_with?("#!/bin/sh")

    if System.find_executable("sh") do
      assert {_, 0} = System.cmd("sh", ["-n", @script])
    end
  end

  test "dialyzer script --help exits 0 and mentions --rebuild-plt; unknown args are rejected" do
    if System.find_executable("sh") do
      assert {output, 0} = System.cmd("sh", [@script, "--help"], stderr_to_stdout: true)
      assert output =~ "--rebuild-plt"
      assert output =~ "Usage"

      assert {output, status} =
               System.cmd("sh", [@script, "--bogus"], stderr_to_stdout: true)

      # 64 (EX_USAGE) distinguishes usage errors from Dialyzer warnings (2).
      assert status == 64
      assert output =~ "unknown argument"
    end
  end

  test "mix.exs exposes a dialyzer alias that compiles then runs the script" do
    content = File.read!(@mix_exs)
    assert content =~ "aliases:"
    assert content =~ "dialyzer:"
    assert content =~ "compile_for_dialyzer"
    assert content =~ "run_dialyzer_script"
    assert content =~ ~r/Mix\.Task\.run\(\s*"compile"\s*\)/
    assert content =~ "scripts/dialyzer.sh"
    # Help requests skip compilation.
    assert content =~ "dialyzer_help_requested?"
    assert content =~ ~s("-h")
    assert content =~ ~s("--help")
  end

  test "dialyzer script uses a versioned cached PLT and the MIX_ENV ebin path" do
    content = File.read!(@script)
    assert content =~ "_build/dialyzer"
    assert content =~ "elixir_version"
    assert content =~ "otp_version"
    assert content =~ "System.version"
    assert content =~ "otp_release"
    assert content =~ "system_info(version)"
    assert content =~ "erts_version"
    assert content =~ "ERL_LIBS"
    assert content =~ ~r/_build\/\$\{MIX_ENV:-dev\}\/lib\/pi_dc_bridge\/ebin/
    assert content =~ "pi_dc_bridge_elixir-*.plt"
    assert content =~ "--build_plt"

    assert content =~
             ~r/--apps\s+erts\s+kernel\s+stdlib\s+crypto\s+elixir\s+logger\s+compiler\s+syntax_tools/
  end

  test "dialyzer script prunes old/stale PLTs only after successful analysis and sets tmp-cleanup traps" do
    content = File.read!(@script)

    assert content =~ "prune_old_plts"
    assert content =~ "pi_dc_bridge_elixir-*.plt.tmp."
    assert content =~ ~r/trap\s+cleanup_tmp_plt\s+0\b/
    assert content =~ "cleanup_tmp_plt"

    # Stale temp PLTs are pruned only when their owning PID is not
    # alive: numeric suffix after `.tmp.` is extracted, non-numeric
    # suffixes are skipped, and a live PID (`kill -0`) is left alone
    # so a concurrent build is never deleted mid-write.
    assert content =~ ~r/##\*\.tmp\./
    assert content =~ ~r/\[!0-9\]/
    assert content =~ ~r/kill\s+-0\s+/
    # EPERM-safe fallback: ps still sees another user's live process.
    assert content =~ ~r/ps\s+-p\s+/

    # The prune call (a line containing only `prune_old_plts`, matched
    # whitespace-tolerantly) must come after the analysis invocation,
    # so a failed build/analysis never prunes the previously cached PLT.
    analysis_pos =
      Regex.run(~r/dialyzer\s+--plt/, content, return: :index) |> hd() |> elem(0)

    prune_call_pos =
      Regex.run(~r/^\s*prune_old_plts\s*$/m, content, return: :index) |> hd() |> elem(0)

    assert prune_call_pos > analysis_pos
  end

  test "runs with stub tools: prunes old/dead PLTs, keeps current/live/non-numeric, propagates status" do
    if System.find_executable("sh") do
      tmp = TestHelpers.tmp_dir("dialyzer-script")
      on_exit(fn -> File.rm_rf(tmp) end)

      bin = Path.join(tmp, "bin")
      File.mkdir_p!(bin)

      write_stub = fn name, body ->
        path = Path.join(bin, name)
        File.write!(path, body)
        File.chmod!(path, 0o755)
        path
      end

      write_stub.("elixir", """
      #!/bin/sh
      case "$*" in
        *lib_dir*) echo "/stub/elixir/lib/elixir" ;;
        *System.version*) echo "1.17.0" ;;
        *) echo "unexpected elixir args: $*" >&2; exit 99 ;;
      esac
      """)

      write_stub.("erl", """
      #!/bin/sh
      case "$*" in
        *otp_release*) echo "27" ;;
        *version*) echo "15.0" ;;
        *) echo "unexpected erl args: $*" >&2; exit 99 ;;
      esac
      """)

      write_stub.("dialyzer", """
      #!/bin/sh
      exit "${FAKE_DIALYZER_EXIT:-0}"
      """)

      plt_dir = Path.join(tmp, "_build/dialyzer")
      File.mkdir_p!(plt_dir)
      ebin = Path.join([tmp, "_build/dev/lib/pi_dc_bridge/ebin"])
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "fake.beam"), "beam")

      current = "pi_dc_bridge_elixir-1.17.0_otp-27_erts-15.0.plt"
      old = "pi_dc_bridge_elixir-1.16.0_otp-26_erts-14.0.plt"
      stale_tmp = "#{current}.tmp.#{dead_pid()}"
      live_tmp = "#{current}.tmp.#{System.pid()}"
      non_numeric_tmp = "#{current}.tmp.notapid"

      for name <- [current, old, stale_tmp, live_tmp, non_numeric_tmp] do
        File.write!(Path.join(plt_dir, name), "plt")
      end

      run = fn dialyzer_exit ->
        env = [
          {"PATH", bin <> ":" <> (System.get_env("PATH") || "")},
          {"MIX_ENV", "dev"},
          {"FAKE_DIALYZER_EXIT", Integer.to_string(dialyzer_exit)}
        ]

        System.cmd("sh", [@script], cd: tmp, env: env, stderr_to_stdout: true)
      end

      # Analysis warnings (2) propagate and still prune: old PLT and
      # dead-PID temp are removed; current, live-PID, and non-numeric
      # temp PLTs are kept.
      assert {_output, 2} = run.(2)
      assert File.exists?(Path.join(plt_dir, current))
      refute File.exists?(Path.join(plt_dir, old))
      refute File.exists?(Path.join(plt_dir, stale_tmp))
      assert File.exists?(Path.join(plt_dir, live_tmp))
      assert File.exists?(Path.join(plt_dir, non_numeric_tmp))

      # A failed analysis propagates its status and does not prune.
      File.write!(Path.join(plt_dir, old), "plt")
      assert {_output, 7} = run.(7)
      assert File.exists?(Path.join(plt_dir, old))
      assert File.exists?(Path.join(plt_dir, current))
    end
  end

  # OS pid of a process that has already exited: start `cat` (it blocks
  # on stdin, so its pid is stable to read), capture its pid, kill it,
  # and wait for the port exit before returning the now-dead pid.
  defp dead_pid do
    cat = System.find_executable("cat") || raise "dead_pid helper: cat not found on PATH"
    kill = System.find_executable("kill") || raise "dead_pid helper: kill not found on PATH"
    port = Port.open({:spawn_executable, cat}, [:exit_status])
    os_pid = Port.info(port)[:os_pid] || raise "dead_pid helper: no os_pid for cat port"
    {_, 0} = System.cmd(kill, [Integer.to_string(os_pid)])

    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      1_000 -> raise "dead_pid helper: cat did not exit"
    end

    os_pid
  end

  test "README Development documents mix dialyzer and --rebuild-plt" do
    readme = File.read!(@readme)
    assert readme =~ "### Dialyzer"
    assert readme =~ "[Dialyzer](#dialyzer)"
    assert readme =~ "mix dialyzer"
    assert readme =~ "mix dialyzer -- --rebuild-plt"
    assert readme =~ "_build/dialyzer"
  end
end
