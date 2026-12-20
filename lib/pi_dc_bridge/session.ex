defmodule PiDcBridge.Session do
  @moduledoc """
  Named external session identifiers.

  A session name is trimmed, lowercased, and must match
  `[a-z0-9._-]{1,32}`. The legacy unnamed session is `"default"`.
  """

  @default "default"
  @pattern ~r/\A[a-z0-9._-]{1,32}\z/

  def default, do: @default

  @spec pattern() :: Regex.t()
  def pattern, do: @pattern

  @spec normalize(term()) :: {:ok, String.t()} | :error
  def normalize(nil), do: {:ok, @default}

  def normalize(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    cond do
      normalized == "" -> {:ok, @default}
      Regex.match?(@pattern, normalized) -> {:ok, normalized}
      true -> :error
    end
  end

  def normalize(_value), do: :error

  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    normalized != "" and Regex.match?(@pattern, normalized)
  end

  def valid?(_value), do: false

  @doc """
  Parse an optional explicit `session` parameter.

  Absent (`nil`) stays `nil` so callers can apply their own legacy default
  (Inbox uses `"default"`; `/send` applies no tag). A present but blank or
  otherwise invalid value is `:error`.
  """
  @spec parse_optional(term()) :: {:ok, String.t() | nil} | :error
  def parse_optional(nil), do: {:ok, nil}

  def parse_optional(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if normalized != "" and Regex.match?(@pattern, normalized) do
      {:ok, normalized}
    else
      :error
    end
  end

  def parse_optional(_value), do: :error
end
