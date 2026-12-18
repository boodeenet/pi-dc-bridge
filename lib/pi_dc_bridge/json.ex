defmodule PiDcBridge.Json do
  @moduledoc false

  def encode!(term) do
    term
    |> normalize()
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  def decode(binary) when is_binary(binary) do
    binary |> :json.decode() |> denull()
  end

  defp denull(:null), do: nil

  defp denull(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, denull(v)} end)
  end

  defp denull(list) when is_list(list), do: Enum.map(list, &denull/1)
  defp denull(value), do: value

  defp normalize(%_{} = struct), do: struct |> Map.from_struct() |> normalize()

  defp normalize(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), normalize(v)} end)
  end

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> normalize()
  defp normalize(nil), do: :null
  defp normalize(value) when is_boolean(value), do: value
  defp normalize(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize(value), do: value
end
