defmodule PiDcBridge.PortEnv do
  @moduledoc """
  Environment overrides for child ports.

  An Elixir release prepends its own `erts/bin` and `bin` directories to PATH
  and exports `RELEASE_*` variables. Child executables (and test scripts run
  through `elixir`) should not inherit those, otherwise `erl` can resolve to
  the release runtime without a matching boot file.

  Bridge credentials and pi extension settings are removed from the child
  environment as well: `pi` (and any shell it runs) must not be able to read
  `DC_PASSWORD`, `SEND_CONTROL_TOKEN` or the bridge extension token.
  """

  @secret_vars ~w(DC_PASSWORD DC_ACCOUNT_QR DC_BACKUP SEND_CONTROL_TOKEN PI_DC_CONFIG)
  @secret_prefixes ~w(DELTACHAT_BRIDGE_ PI_DC_BRIDGE_)

  @spec for_child(map()) :: [{charlist(), charlist() | false}]
  def for_child(env \\ System.get_env()) do
    root = Map.get(env, "RELEASE_ROOT")
    path = Map.get(env, "PATH") || ""

    filtered_path =
      if root do
        path
        |> String.split(":")
        |> Enum.reject(&String.starts_with?(&1, root))
        |> Enum.join(":")
      else
        path
      end

    removed_vars =
      env
      |> Map.keys()
      |> Enum.filter(&removed?(&1, root))
      |> Enum.map(&{String.to_charlist(&1), false})

    removed_vars ++ [{String.to_charlist("PATH"), String.to_charlist(filtered_path)}]
  end

  defp removed?(key, root) do
    key in @secret_vars or
      Enum.any?(@secret_prefixes, &String.starts_with?(key, &1)) or
      (root != nil and String.starts_with?(key, "RELEASE_"))
  end
end
