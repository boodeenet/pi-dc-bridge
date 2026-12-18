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
      releases: releases()
    ]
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
