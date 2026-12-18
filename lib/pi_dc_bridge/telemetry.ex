defmodule PiDcBridge.Telemetry do
  @moduledoc """
  Tiny local telemetry bus.

  Events follow the usual `execute(event, measurements, metadata)` shape:

    * `[:pi_dc_bridge, :run, :start]`
    * `[:pi_dc_bridge, :run, :stop]`
    * `[:pi_dc_bridge, :run, :failure]`
    * `[:pi_dc_bridge, :dc, :error]`
    * `[:pi_dc_bridge, :send, :outbound]`

  OTP telemetry is optional; this keeps the bridge dependency-free while still
  giving introspection code a stable event surface.
  """

  use GenServer

  @table :pi_dc_bridge_telemetry_handlers

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def attach(id, fun) when is_function(fun, 3) do
    ensure_table()

    case :ets.lookup(@table, id) do
      [] ->
        :ets.insert(@table, {id, fun})
        :ok

      _ ->
        {:error, :already_exists}
    end
  end

  def detach(id) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, id)
    :ok
  end

  def execute(event, measurements \\ %{}, metadata \\ %{}) do
    if :ets.whereis(@table) != :undefined do
      :ets.tab2list(@table)
      |> Enum.each(fn {_id, fun} ->
        try do
          fun.(event, measurements, metadata)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end)
    end

    :ok
  end

  @impl true
  def init(_) do
    ensure_table()
    {:ok, %{}}
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> @table
        end

      _ ->
        @table
    end
  end
end
