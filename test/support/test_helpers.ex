defmodule PiDcBridge.TestHelpers do
  @moduledoc false

  alias PiDcBridge.{Config, DCClient, Router}

  @support_dir Path.expand(".", __DIR__)
  @fake_dc Path.join(@support_dir, "fake_dc_server.exs")
  @fake_pi Path.join(@support_dir, "fake_pi.exs")

  def fake_dc_path, do: @fake_dc
  def fake_pi_path, do: @fake_pi

  def tmp_dir(prefix \\ "bridge-test") do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(dir)
    dir
  end

  def work_dir(tmp) do
    dir = Path.join(tmp, "work")
    File.mkdir_p!(dir)
    dir
  end

  def base_env(tmp, overrides \\ %{}) do
    Map.merge(
      %{
        "DC_ADDR" => "bridge@example.org",
        "DC_PASSWORD" => "supersecret",
        "DC_ALLOWLIST" => "alice@example.org",
        "DATA_DIR" => Path.join(tmp, "data"),
        "DC_SERVER" => @fake_dc,
        "PI_BIN" => @fake_pi,
        "DEFAULT_CWD" => work_dir(tmp),
        "SEND_CONTROL_PORT" => "0",
        "METRICS_PORT" => "0",
        "PROGRESS_DEBOUNCE_MS" => "120",
        "PROGRESS_MIN_INTERVAL_MS" => "40",
        "MAX_REPLY_CHARS" => "4000",
        "STEER_MODE" => "steer",
        "LOG_LEVEL" => "warning"
      },
      overrides
    )
  end

  def make_config(tmp, overrides \\ %{}, argv \\ []) do
    env = base_env(tmp, overrides)
    {:ok, cfg} = Config.load(argv, env)
    cfg
  end

  def start_dc(cfg, opts \\ []) do
    DCClient.start_link(Keyword.merge([config: cfg, name: nil], opts))
  end

  def start_router(cfg, dc, opts \\ []) do
    Router.start_link(
      Keyword.merge(
        [
          config: cfg,
          dc: dc,
          registry: PiDcBridge.ChatRegistry,
          supervisor: PiDcBridge.ChatSupervisor,
          name: nil
        ],
        opts
      )
    )
  end

  # Safe GenServer stop for `on_exit` cleanup: the linked test process may
  # already be dying (or dead) by the time cleanup runs, in which case a
  # plain `GenServer.stop/1` exits from `:sys.terminate` and fails the test
  # in `on_exit`. Swallow that exit and treat it as already stopped.
  def stop_if_alive(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  def stop_if_alive(_pid), do: :ok

  def stop_all_chats do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) do
      try do
        DynamicSupervisor.terminate_child(PiDcBridge.ChatSupervisor, pid)
      catch
        _, _ -> :ok
      end
    end

    wait_until(fn ->
      DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []
    end)

    :ok
  end

  def log_entries(nil), do: []

  def log_entries(path) do
    case File.read(path) do
      {:ok, binary} ->
        binary
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          try do
            [PiDcBridge.Json.decode(line)]
          rescue
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  def wait_until(fun, timeout \\ 4_000, interval \\ 20) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline, interval)
  end

  defp do_wait(fun, deadline, interval) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(interval)
        do_wait(fun, deadline, interval)
      end
    end
  end

  def wait_until!(fun, timeout \\ 4_000) do
    unless wait_until(fun, timeout) do
      raise "condition not met within #{timeout}ms"
    end

    :ok
  end

  def wait_for_log(path, fun, timeout \\ 4_000) do
    wait_until(fn -> fun.(log_entries(path)) end, timeout)
  end

  def write_incoming(dir, payload) do
    File.mkdir_p!(dir)

    # Zero-padding to 20 digits preserves lexicographic order for
    # monotonic unique integer values (practical bound).
    seq =
      System.unique_integer([:positive, :monotonic])
      |> Integer.to_string()
      |> String.pad_leading(20, "0")

    name = "event-#{seq}.json"
    path = Path.join(dir, name)
    tmp = path <> ".tmp"
    data = :json.encode(payload) |> IO.iodata_to_binary()
    File.write!(tmp, data)
    File.rename!(tmp, path)
    path
  end

  def incoming(chat_id, msg_id, text, sender_address, opts \\ []) do
    from_id = Keyword.get(opts, :from_id, 42)

    sender = %{
      "id" => from_id,
      "address" => sender_address,
      "name" => "Sender",
      "displayName" => "Sender",
      "authName" => "",
      "color" => "#000000",
      "e2eeAvail" => true,
      "freshness" => "Fresh",
      "isBlocked" => false,
      "isBot" => false,
      "isKeyContact" => false,
      "lastSeen" => 0,
      "status" => ""
    }

    message = %{
      "id" => msg_id,
      "chatId" => chat_id,
      "fromId" => from_id,
      "text" => text,
      "sender" => sender,
      "isInfo" => false,
      "role" => "user"
    }

    message = put_opt(message, "file", Keyword.get(opts, :file))
    message = put_opt(message, "filename", Keyword.get(opts, :filename))
    message = put_opt(message, "fileMime", Keyword.get(opts, :mime))
    message = put_opt(message, "fileSize", Keyword.get(opts, :file_size))

    message =
      cond do
        Keyword.has_key?(opts, :file_content_base64) ->
          Map.put(message, "fileContentBase64", Keyword.get(opts, :file_content_base64))

        Keyword.has_key?(opts, :file_content) ->
          Map.put(message, "fileContent", Keyword.get(opts, :file_content))

        true ->
          message
      end

    %{
      "contextId" => 1,
      "event" => %{"kind" => "IncomingMsg", "chatId" => chat_id, "msgId" => msg_id},
      "messages" => [message],
      "contacts" => [sender]
    }
  end

  defp put_opt(map, _key, nil), do: map
  defp put_opt(map, key, value), do: Map.put(map, key, value)

  def free_port do
    {:ok, lsock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(lsock)
    :gen_tcp.close(lsock)
    port
  end

  def http_request_full(port, method, path, body \\ "", headers \\ []) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    header_lines =
      headers
      |> Enum.map(fn {k, v} -> "#{k}: #{v}\r\n" end)
      |> Enum.join()

    request =
      "#{method} #{path} HTTP/1.1\r\n" <>
        "host: 127.0.0.1\r\n" <>
        header_lines <>
        "content-length: #{byte_size(body)}\r\n" <>
        "connection: close\r\n\r\n" <>
        body

    :ok = :gen_tcp.send(sock, request)
    response = read_all(sock, "")
    :gen_tcp.close(sock)

    [header_part, body_part] = String.split(response, "\r\n\r\n", parts: 2)
    [status_line | header_lines] = String.split(header_part || "", "\r\n")
    [_version, status | _] = String.split(status_line, " ")

    headers_map =
      Enum.reduce(header_lines, %{}, fn line, acc ->
        case String.split(line, ":", parts: 2) do
          [key, value] ->
            Map.put(acc, key |> String.trim() |> String.downcase(), String.trim(value))

          _ ->
            acc
        end
      end)

    {String.to_integer(status), headers_map, body_part || ""}
  end

  def http_request(port, method, path, body \\ "", headers \\ []) do
    {status, _headers, body} = http_request_full(port, method, path, body, headers)
    {status, body}
  end

  defp read_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, data} -> read_all(sock, acc <> data)
      {:error, :closed} -> acc
      {:error, _} -> acc
    end
  end

  def put_env(overrides) do
    previous =
      Map.new(overrides, fn {k, _} -> {k, System.get_env(k)} end)

    Enum.each(overrides, fn {k, v} ->
      if is_nil(v), do: System.delete_env(k), else: System.put_env(k, v)
    end)

    on_exit = fn ->
      Enum.each(previous, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end

    ExUnit.Callbacks.on_exit(on_exit)
  end
end
