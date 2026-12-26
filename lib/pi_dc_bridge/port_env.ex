defmodule PiDcBridge.PortEnv do
  @moduledoc """
  Environment overrides for child ports.

  An Elixir release prepends its own `erts/bin` and `bin` directories to PATH
  and exports `RELEASE_*` variables. Child executables (and test scripts run
  through `elixir`) should not inherit those, otherwise `erl` can resolve to
  the release runtime without a matching boot file.
  """

  @spec for_child() :: [{charlist(), charlist() | false}]
  def for_child do
    root = System.get_env("RELEASE_ROOT")
    path = System.get_env("PATH") || ""

    filtered_path =
      if root do
        path
        |> String.split(":")
        |> Enum.reject(&String.starts_with?(&1, root))
        |> Enum.join(":")
      else
        path
      end

    release_vars =
      if root do
        System.get_env()
        |> Map.keys()
        |> Enum.filter(&String.starts_with?(&1, "RELEASE_"))
        |> Enum.map(&{String.to_charlist(&1), false})
      else
        []
      end

    release_vars ++ [{String.to_charlist("PATH"), String.to_charlist(filtered_path)}]
  end
end
