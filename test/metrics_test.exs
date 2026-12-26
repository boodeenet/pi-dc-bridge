defmodule PiDcBridge.MetricsTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Metrics, Telemetry, TestHelpers}

  @metric_names [
    "pi_dc_bridge_run_started_total",
    "pi_dc_bridge_run_completed_total",
    "pi_dc_bridge_run_duration_ms_sum",
    "pi_dc_bridge_run_duration_ms_count",
    "pi_dc_bridge_run_failed_total",
    "pi_dc_bridge_outbound_sends_total",
    "pi_dc_bridge_outbound_chars_total",
    "pi_dc_bridge_outbound_bytes_total",
    "pi_dc_bridge_dc_errors_total"
  ]

  setup do
    tmp = TestHelpers.tmp_dir("metrics")
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, tmp: tmp}
  end

  defp start_metrics(ctx, overrides \\ %{}) do
    port = TestHelpers.free_port()

    env_overrides =
      Map.merge(
        %{"METRICS_PORT" => to_string(port), "METRICS_BIND" => "127.0.0.1"},
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, env_overrides)
    {:ok, pid} = Metrics.start_link(config: cfg, name: nil)

    on_exit(fn ->
      TestHelpers.stop_if_alive(pid)
    end)

    %{cfg: cfg, pid: pid, port: Metrics.port(pid)}
  end

  defp scrape(port) do
    {status, headers, body} = TestHelpers.http_request_full(port, "GET", "/metrics")
    {status, headers, body}
  end

  defp metric_value(body, name) do
    body
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case String.split(line, " ") do
        [^name, value] -> String.to_integer(value)
        _ -> nil
      end
    end)
  end

  test "warns when bound to a non-loopback address", ctx do
    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        start_metrics(ctx, %{"METRICS_BIND" => "0.0.0.0"})
      end)

    assert log =~ "non-loopback"
    assert log =~ "0.0.0.0"

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        start_metrics(ctx, %{"METRICS_BIND" => "127.0.0.1"})
      end)

    refute log =~ "non-loopback"
  end

  test "metrics_port 0 disables listener", ctx do
    cfg = TestHelpers.make_config(ctx.tmp, %{"METRICS_PORT" => "0"})
    {:ok, pid} = Metrics.start_link(config: cfg, name: nil)
    on_exit(fn -> TestHelpers.stop_if_alive(pid) end)

    assert Metrics.port(pid) == nil

    state = :sys.get_state(pid)
    assert state.port == nil
    assert state.lsock == nil
  end

  test "GET /metrics returns 200, exact content-type, all metrics at 0 in stable order", ctx do
    %{port: port, pid: pid} = start_metrics(ctx)
    assert is_integer(port)

    {status, headers, body} = scrape(port)
    assert status == 200
    assert headers["content-type"] == "text/plain; version=0.0.4; charset=utf-8"

    for name <- @metric_names do
      assert body =~ "# HELP #{name} ", "missing HELP for #{name} in #{inspect(body)}"
      assert body =~ "# TYPE #{name} counter\n"
      assert metric_value(body, name) == 0, "expected #{name} at 0 in #{inspect(body)}"
    end

    # Stable order of value lines
    value_lines =
      body
      |> String.split("\n")
      |> Enum.filter(&(&1 != "" and not String.starts_with?(&1, "#")))

    assert Enum.map(value_lines, fn line -> line |> String.split(" ") |> hd() end) ==
             @metric_names

    assert String.ends_with?(body, "\n")
    refute String.ends_with?(body, "\n\n")

    # POST /metrics and GET /other are 404
    {status2, _h2, _b2} = TestHelpers.http_request_full(port, "POST", "/metrics", "")
    assert status2 == 404

    {status3, _h3, _b3} = TestHelpers.http_request_full(port, "GET", "/other")
    assert status3 == 404

    assert Process.alive?(pid)
  end

  test "increments counters from telemetry and ignores unknown events", ctx do
    %{port: port} = start_metrics(ctx)

    Telemetry.execute([:pi_dc_bridge, :run, :start], %{}, %{chat_id: 1})
    Telemetry.execute([:pi_dc_bridge, :run, :stop], %{duration_ms: 25}, %{chat_id: 1})
    Telemetry.execute([:pi_dc_bridge, :run, :failure], %{}, %{chat_id: 1})

    Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{chars: 5, bytes: 7}, %{
      chat_id: 1
    })

    Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{chars: 2, bytes: 0}, %{
      chat_id: 1
    })

    Telemetry.execute([:pi_dc_bridge, :dc, :error], %{}, %{method: "get_next_event"})
    Telemetry.execute([:pi_dc_bridge, :unknown, :event], %{chars: 999}, %{})

    TestHelpers.wait_until!(fn ->
      {200, _h, body} = scrape(port)

      metric_value(body, "pi_dc_bridge_run_started_total") == 1 and
        metric_value(body, "pi_dc_bridge_dc_errors_total") == 1
    end)

    {status, _headers, body} = scrape(port)
    assert status == 200
    assert metric_value(body, "pi_dc_bridge_run_started_total") == 1
    assert metric_value(body, "pi_dc_bridge_run_completed_total") == 1
    assert metric_value(body, "pi_dc_bridge_run_duration_ms_sum") == 25
    assert metric_value(body, "pi_dc_bridge_run_duration_ms_count") == 1
    assert metric_value(body, "pi_dc_bridge_run_failed_total") == 1
    assert metric_value(body, "pi_dc_bridge_outbound_sends_total") == 2
    assert metric_value(body, "pi_dc_bridge_outbound_chars_total") == 7
    assert metric_value(body, "pi_dc_bridge_outbound_bytes_total") == 7
    assert metric_value(body, "pi_dc_bridge_dc_errors_total") == 1
  end

  test "malformed measurements do not crash and default to 0", ctx do
    %{port: port, pid: pid} = start_metrics(ctx)

    Telemetry.execute([:pi_dc_bridge, :run, :stop], %{}, %{})

    Telemetry.execute([:pi_dc_bridge, :run, :stop], %{duration_ms: "bogus"}, %{})

    Telemetry.execute([:pi_dc_bridge, :run, :stop], %{duration_ms: -10}, %{})

    Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{}, %{})

    Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{chars: "x", bytes: nil}, %{})

    Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{chars: -3, bytes: 1.5}, %{})

    assert Process.alive?(pid)

    {status, _headers, body} = scrape(port)
    assert status == 200
    # run stop counts still increment, duration contributions default to 0
    assert metric_value(body, "pi_dc_bridge_run_completed_total") == 3
    assert metric_value(body, "pi_dc_bridge_run_duration_ms_sum") == 0
    assert metric_value(body, "pi_dc_bridge_run_duration_ms_count") == 3
    assert metric_value(body, "pi_dc_bridge_outbound_sends_total") == 3
    assert metric_value(body, "pi_dc_bridge_outbound_chars_total") == 0
    assert metric_value(body, "pi_dc_bridge_outbound_bytes_total") == 0
    assert Process.alive?(pid)
  end

  test "stopping Metrics then executing telemetry does not crash caller", ctx do
    %{pid: pid} = start_metrics(ctx)
    ref = Process.monitor(pid)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000

    assert :ok = Telemetry.execute([:pi_dc_bridge, :run, :start], %{}, %{})
    assert :ok = Telemetry.execute([:pi_dc_bridge, :send, :outbound], %{chars: 1, bytes: 1}, %{})
    assert Process.alive?(self())
  end

  test "oversized request without header terminator returns 413", ctx do
    %{port: port, pid: pid} = start_metrics(ctx)

    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    response =
      try do
        oversized = "GET /metrics HTTP/1.1\r\n" <> String.duplicate("x", 70_000)
        :ok = :gen_tcp.send(sock, oversized)

        read_all = fn read_all, acc ->
          case :gen_tcp.recv(sock, 0, 2_000) do
            {:ok, data} -> read_all.(read_all, acc <> data)
            {:error, _} -> acc
          end
        end

        read_all.(read_all, "")
      after
        :gen_tcp.close(sock)
      end

    assert response =~ "HTTP/1.1 413 Payload Too Large"
    [_headers, body] = String.split(response, "\r\n\r\n", parts: 2)
    assert body == "request too large\n"
    _ = :sys.get_state(pid)

    {status, _headers, _body} = scrape(port)
    assert status == 200
  end

  test "garbage/partial HTTP request does not kill accept loop", ctx do
    %{port: port, pid: pid} = start_metrics(ctx)

    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    :ok = :gen_tcp.send(sock, "garbage not http\r\n\r\n")
    # Best effort read; response may be 400 or connection accepted then closed.
    _ = :gen_tcp.recv(sock, 0, 1_000)
    :gen_tcp.close(sock)

    {:ok, sock2} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    :ok = :gen_tcp.send(sock2, "partial")
    :gen_tcp.close(sock2)

    assert Process.alive?(pid)

    TestHelpers.wait_until!(fn ->
      case scrape(port) do
        {200, _, _} -> true
        _ -> false
      end
    end)

    {status, headers, body} = scrape(port)
    assert status == 200
    assert headers["content-type"] == "text/plain; version=0.0.4; charset=utf-8"
    assert body =~ "pi_dc_bridge_run_started_total 0\n"
    assert Process.alive?(pid)
  end
end
