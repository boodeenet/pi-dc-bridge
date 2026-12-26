defmodule PiDcBridge.Metrics do
  @moduledoc """
  Prometheus metrics endpoint on a loopback listener.

  A supervised GenServer fed by `PiDcBridge.Telemetry` events. Counters live
  in a private ETS table updated synchronously (directly, never via
  `GenServer.call`) from emitter processes, so the telemetry handler cannot
  deadlock. Scraping `/metrics` renders the fixed counter table in stable
  order. When `metrics_port` is `0` no listener is opened and no telemetry
  handler is attached.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Config, Telemetry}

  @max_request_bytes 64 * 1024
  @max_drain_bytes 1024 * 1024

  # {key, help text} in stable render order. Keys are atoms; names are
  # rendered via Atom.to_string/1.
  @metrics [
    run_started_total: "Total number of pi runs started.",
    run_completed_total: "Total number of pi runs completed.",
    run_duration_ms_sum: "Sum of pi run durations in milliseconds.",
    run_duration_ms_count: "Number of pi runs with a recorded duration.",
    run_failed_total: "Total number of pi runs that failed.",
    outbound_sends_total: "Total number of outbound messages sent.",
    outbound_chars_total: "Total number of outbound characters sent.",
    outbound_bytes_total: "Total number of outbound attachment bytes sent.",
    dc_errors_total: "Total number of Delta Chat errors."
  ]

  defp metric_names do
    Enum.map(@metrics, fn {key, _help} ->
      {"pi_dc_bridge_" <> Atom.to_string(key), key}
    end)
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  def port(server \\ __MODULE__), do: GenServer.call(server, :port)

  @impl true
  def init(opts) do
    config = Keyword.fetch!(opts, :config)

    state = %{config: config, lsock: nil, port: nil, tid: nil, handler_id: nil}

    if metrics_port(config) <= 0 do
      {:ok, %{state | port: nil, lsock: nil}}
    else
      tid = :ets.new(:pi_dc_bridge_metrics, [:public, :set])

      for {key, _help} <- @metrics do
        :ets.insert(tid, {key, 0})
      end

      case listen(config) do
        {:ok, lsock, port} ->
          maybe_warn_non_loopback(metrics_bind(config), port)
          handler_id = {__MODULE__, self()}
          pid = self()

          handler = fn event, measurements, _metadata ->
            handle_telemetry_event(pid, tid, event, measurements)
          end

          :ok = Telemetry.attach(handler_id, handler)
          spawn_link(fn -> accept_loop(lsock, pid) end)
          {:ok, %{state | lsock: lsock, port: port, tid: tid, handler_id: handler_id}}

        {:error, reason} ->
          try do
            :ets.delete(tid)
          rescue
            _ -> :ok
          end

          {:stop, {:metrics_listen_failed, reason}}
      end
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:render, _from, state) do
    {:reply, render(state.tid), state}
  end

  @impl true
  def terminate(_reason, state) do
    if state[:lsock] do
      try do
        :gen_tcp.close(state.lsock)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    if state[:handler_id] do
      try do
        Telemetry.detach(state.handler_id)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    if state[:tid] do
      try do
        if :ets.info(state.tid) != :undefined, do: :ets.delete(state.tid)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  # Config helpers ------------------------------------------------------------

  defp metrics_port(config) do
    case Map.get(config, :metrics_port, 0) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp metrics_bind(config) do
    case Map.get(config, :metrics_bind, "127.0.0.1") do
      bind when is_binary(bind) -> bind
      nil -> "127.0.0.1"
      other -> to_string(other)
    end
  end

  # Telemetry -----------------------------------------------------------------

  defp handle_telemetry_event(pid, tid, event, measurements) do
    try do
      if Process.alive?(pid) do
        apply_event(tid, event, measurements)
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  defp apply_event(tid, [:pi_dc_bridge, :run, :start], _measurements) do
    inc(tid, :run_started_total, 1)
  end

  defp apply_event(tid, [:pi_dc_bridge, :run, :stop], measurements) do
    inc(tid, :run_completed_total, 1)
    inc(tid, :run_duration_ms_sum, sanitize(measure(measurements, :duration_ms)))
    inc(tid, :run_duration_ms_count, 1)
  end

  defp apply_event(tid, [:pi_dc_bridge, :run, :failure], _measurements) do
    inc(tid, :run_failed_total, 1)
  end

  defp apply_event(tid, [:pi_dc_bridge, :send, :outbound], measurements) do
    inc(tid, :outbound_sends_total, 1)
    inc(tid, :outbound_chars_total, sanitize(measure(measurements, :chars)))
    inc(tid, :outbound_bytes_total, sanitize(measure(measurements, :bytes)))
  end

  defp apply_event(tid, [:pi_dc_bridge, :dc, :error], _measurements) do
    inc(tid, :dc_errors_total, 1)
  end

  defp apply_event(_tid, _event, _measurements), do: :ok

  defp measure(measurements, key) when is_map(measurements), do: Map.get(measurements, key)
  defp measure(_measurements, _key), do: nil

  defp sanitize(value) when is_integer(value) and value >= 0, do: value
  defp sanitize(_value), do: 0

  defp inc(tid, key, delta) do
    try do
      :ets.update_counter(tid, key, delta)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  # Rendering -----------------------------------------------------------------

  defp render(tid) do
    body =
      Enum.map_join(metric_names(), fn {name, key} ->
        value = counter_value(tid, key)

        "# HELP #{name} #{help_text(key)}\n" <>
          "# TYPE #{name} counter\n" <>
          "#{name} #{value}\n"
      end)

    # Single trailing newline: map_join already ends each block with \n,
    # so the body ends with exactly one \n.
    body
  end

  defp help_text(key), do: Keyword.fetch!(@metrics, key)

  defp counter_value(nil, _key), do: 0

  defp counter_value(tid, key) do
    case :ets.lookup(tid, key) do
      [{^key, value}] when is_integer(value) -> value
      _ -> 0
    end
  rescue
    _ -> 0
  catch
    _, _ -> 0
  end

  # Listener ------------------------------------------------------------------

  defp listen(config) do
    with {:ok, ip} <- parse_bind(metrics_bind(config)) do
      opts = [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: ip,
        backlog: 32
      ]

      case :gen_tcp.listen(metrics_port(config), opts) do
        {:ok, lsock} ->
          {:ok, port} = :inet.port(lsock)
          {:ok, lsock, port}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The metrics endpoint has no authentication; warn when it is reachable
  # from other hosts.
  defp maybe_warn_non_loopback(bind, port) do
    if not Config.loopback_bind?(bind) do
      Logger.warning(
        "metrics endpoint listening on non-loopback address #{bind}:#{port} without authentication"
      )
    end

    :ok
  end

  defp parse_bind(bind) do
    case :inet.parse_address(String.to_charlist(bind)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> {:error, {:bad_bind_address, bind}}
    end
  end

  defp accept_loop(lsock, pid) do
    try do
      case :gen_tcp.accept(lsock) do
        {:ok, sock} ->
          spawn(fn -> handle_connection(sock, pid) end)
          accept_loop(lsock, pid)

        {:error, :closed} ->
          :ok

        {:error, _reason} ->
          accept_loop(lsock, pid)
      end
    rescue
      _ ->
        Process.sleep(10)
        accept_loop(lsock, pid)
    catch
      _, _ ->
        Process.sleep(10)
        accept_loop(lsock, pid)
    end
  end

  # HTTP ----------------------------------------------------------------------

  defp handle_connection(sock, pid) do
    try do
      case read_request(sock) do
        {:ok, method, path} ->
          {status, content_type, body} = dispatch(method, path, pid)
          send_response(sock, status, content_type, body)

        {:error, status, message} ->
          send_response(sock, status, "text/plain; charset=utf-8", message <> "\n")
      end
    rescue
      _ ->
        try do
          send_response(sock, 500, "text/plain; charset=utf-8", "internal error\n")
        catch
          _, _ -> :ok
        end
    catch
      _, _ ->
        try do
          send_response(sock, 500, "text/plain; charset=utf-8", "internal error\n")
        catch
          _, _ -> :ok
        end
    after
      try do
        drain_pending_request(sock)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end

      try do
        :gen_tcp.close(sock)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end
  end

  # Drain any pending request bytes (bounded) before close so closing
  # does not RST before the response is delivered. A short recv timeout
  # (rather than 0) keeps draining while a client is still sending.
  # This runs on every path, including error responses (400/413/415/etc.).
  defp drain_pending_request(sock), do: drain_pending_request(sock, @max_drain_bytes)

  defp drain_pending_request(_sock, remaining) when remaining <= 0, do: :ok

  defp drain_pending_request(sock, remaining) do
    case :gen_tcp.recv(sock, 0, 10) do
      {:ok, data} -> drain_pending_request(sock, remaining - byte_size(data))
      {:error, _reason} -> :ok
    end
  end

  defp dispatch("GET", "/metrics", pid) do
    body =
      try do
        GenServer.call(pid, :render)
      catch
        _, _ -> render(nil)
      end

    {200, "text/plain; version=0.0.4; charset=utf-8", body}
  end

  defp dispatch(_method, _path, _pid) do
    {404, "text/plain; charset=utf-8", "not found\n"}
  end

  defp read_request(sock) do
    with {:ok, data} <- read_until_headers(sock, "") do
      [header_part | _] = String.split(data, "\r\n\r\n", parts: 2)
      [request_line | _header_lines] = String.split(header_part, "\r\n")

      case String.split(request_line, " ", parts: 3) do
        [method, path, _version] -> {:ok, method, path}
        _ -> {:error, 400, "malformed request line"}
      end
    end
  end

  defp read_until_headers(sock, acc) do
    if byte_size(acc) > @max_request_bytes do
      {:error, 413, "request too large"}
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, data} ->
          next = acc <> data

          if String.contains?(next, "\r\n\r\n") do
            {:ok, next}
          else
            read_until_headers(sock, next)
          end

        {:error, _reason} ->
          {:error, 400, "incomplete request"}
      end
    end
  end

  defp send_response(sock, status, content_type, body) do
    reason = reason_phrase(status)

    response =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
        "content-type: #{content_type}\r\n" <>
        "content-length: #{byte_size(body)}\r\n" <>
        "connection: close\r\n\r\n" <>
        body

    _ =
      try do
        :gen_tcp.send(sock, response)
      catch
        _, _ -> :ok
      end

    :ok
  end

  @reason_phrases %{
    200 => "OK",
    400 => "Bad Request",
    404 => "Not Found",
    413 => "Payload Too Large",
    500 => "Internal Server Error"
  }

  defp reason_phrase(status), do: Map.get(@reason_phrases, status, "Error")
end
