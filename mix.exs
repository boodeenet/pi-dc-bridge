defmodule PiDcBridge.MixProject do
  use Mix.Project

  def project do
    [
      app: :pi_dc_bridge,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: [],
      elixirc_paths: elixirc_paths(Mix.env()),
      releases: releases(),
      aliases: aliases()
    ]
  end

  defp aliases do
    [
      dialyzer: [&compile_for_dialyzer/1, &run_dialyzer_script/1]
    ]
  end

  defp compile_for_dialyzer(args) do
    unless dialyzer_help_requested?(args) do
      Mix.Task.run("compile")
    end

    :ok
  end

  defp dialyzer_help_requested?(args) do
    Enum.any?(args, &(&1 in ["-h", "--help"]))
  end

  defp run_dialyzer_script(args) do
    args =
      case args do
        ["--" | rest] -> rest
        other -> other
      end

    script = Path.join(__DIR__, "scripts/dialyzer.sh")

    case System.cmd("sh", [script | args], stderr_to_stdout: true, cd: __DIR__) do
      {output, 0} ->
        IO.write(output)
        :ok

      {output, status} ->
        IO.write(output)
        exit({:shutdown, status})
    end
  rescue
    error ->
      Mix.shell().error(
        "mix dialyzer: failed to run scripts/dialyzer.sh: #{Exception.message(error)}"
      )

      exit({:shutdown, 1})
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {PiDcBridge.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp releases do
    [
      pi_dc_bridge: [
        include_executables_for: [:unix],
        overlays: ["rel/overlays"],
        steps: [:assemble, :tar]
      ]
    ]
  end
end
