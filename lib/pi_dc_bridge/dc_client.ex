defmodule PiDcBridge.DCClient do
  @moduledoc """
  Owns the `deltachat-rpc-server` port and serializes requests through one
  GenServer. All JSON-RPC traffic, including the `get_next_event` long poll,
  goes through this process so the Delta Chat account lock lives in one place.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Json, PortEnv, Telemetry}

  @default_timeout 30_000

  # Public API ---------------------------------------------------------------

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    if name do
      GenServer.start_link(__MODULE__, opts, name: name)
    else
      GenServer.start_link(__MODULE__, opts)
    end
  end

  @spec call(GenServer.server(), String.t(), list(), timeout()) ::
          {:ok, term()} | {:error, term()}
  def call(client \\ __MODULE__, method, params \\ [], timeout \\ @default_timeout) do
    try do
      GenServer.call(client, {:request, method, params}, timeout)
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def subscribe(client \\ __MODULE__) do
    try do
      GenServer.call(client, {:subscribe, self()})
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def subscribe_async(client \\ __MODULE__, pid \\ nil) do
    try do
      GenServer.cast(client, {:subscribe, pid || self()})
    catch
      :exit, _reason -> :ok
    end
  end

  def unsubscribe(client \\ __MODULE__) do
    try do
      GenServer.call(client, {:unsubscribe, self()})
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def account_id(client \\ __MODULE__) do
    try do
      GenServer.call(client, :account_id)
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def send_message(client \\ __MODULE__, account_id, chat_id, text, opts \\ []) do
    data = %{"text" => text}

    data =
      case Keyword.get(opts, :file) do
        nil -> data
        file -> Map.put(data, "file", file)
      end

    data =
      case Keyword.get(opts, :filename) do
        nil -> data
        filename -> Map.put(data, "filename", filename)
      end

    call(client, "send_msg", [account_id, chat_id, data])
  end

  def download_full_message(client \\ __MODULE__, account_id, msg_id) do
    call(client, "download_full_message", [account_id, msg_id])
  end

  def save_msg_file(client \\ __MODULE__, account_id, msg_id, path) do
    call(client, "save_msg_file", [account_id, msg_id, path])
  end

  def send_edit_request(client \\ __MODULE__, account_id, msg_id, text) do
    call(client, "send_edit_request", [account_id, msg_id, text])
  end

  def get_message(client \\ __MODULE__, account_id, msg_id) do
    call(client, "get_message", [account_id, msg_id])
  end

  def get_contact(client \\ __MODULE__, account_id, contact_id) do
    call(client, "get_contact", [account_id, contact_id])
  end

  def get_basic_chat_info(client \\ __MODULE__, account_id, chat_id) do
    call(client, "get_basic_chat_info", [account_id, chat_id])
  end

  def get_chat_contacts(client \\ __MODULE__, account_id, chat_id) do
    call(client, "get_chat_contacts", [account_id, chat_id])
  end

  def lookup_contact_id_by_addr(client \\ __MODULE__, account_id, addr) do
    call(client, "lookup_contact_id_by_addr", [account_id, addr])
  end

  def get_chat_id_by_contact_id(client \\ __MODULE__, account_id, contact_id) do
    call(client, "get_chat_id_by_contact_id", [account_id, contact_id])
  end

  def get_chat_securejoin_qr_code(client \\ __MODULE__, account_id, chat_id) do
    call(client, "get_chat_securejoin_qr_code", [account_id, chat_id])
  end

  def create_group_chat(client \\ __MODULE__, account_id, name, protected? \\ false) do
    call(client, "create_group_chat", [account_id, name, protected?])
  end

  def add_contact_to_chat(client \\ __MODULE__, account_id, chat_id, contact_id) do
    call(client, "add_contact_to_chat", [account_id, chat_id, contact_id])
  end

  def delete_chat(client \\ __MODULE__, account_id, chat_id) do
    call(client, "delete_chat", [account_id, chat_id])
  end

  def markseen(client \\ __MODULE__, account_id, msg_ids) do
    call(client, "markseen_msgs", [account_id, List.wrap(msg_ids)])
  end

  # GenServer -----------------------------------------------------------------

  @impl true
  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    args = Keyword.get(opts, :args, [])
    env = Keyword.get(opts, :env, PortEnv.for_child())

    with {:ok, path} <- resolve_executable(config.dc_server),
         {:ok, port} <- open_port(path, args, env) do
      state = %{
        config: config,
        port: port,
        buffer: "",
        next_id: 1,
        pending: %{},
        busy: false,
        queue: :queue.new(),
        account_id: nil,
        subscribers: MapSet.new(),
        stopping: false,
        poll_backoff_ms: 250,
        poll_timer: nil
      }

      {:ok, state, {:continue, :setup}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:setup, state) do
    try do
      {account_id, state} = setup_account(state)
      state = %{state | account_id: account_id}
      state = log_account_contact_qr(state, account_id)
      state = start_poll(state)
      Logger.info("deltachat rpc server ready account_id=#{account_id}")
      {:noreply, state}
    rescue
      error ->
        Logger.error("deltachat setup failed: #{Exception.message(error)}")
        {:stop, {:dc_setup_failed, Exception.message(error)}, state}
    end
  end

  @impl true
  def handle_call({:request, method, params}, from, state) do
    if state.busy or :queue.len(state.queue) > 0 do
      {:noreply, %{state | queue: :queue.in({from, method, params}, state.queue)}}
    else
      state = send_call(state, method, params, from)
      {:noreply, state}
    end
  end

  def handle_call({:subscribe, pid}, _from, state) do
    {:reply, :ok, %{state | subscribers: MapSet.put(state.subscribers, pid)}}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    {:reply, :ok, %{state | subscribers: MapSet.delete(state.subscribers, pid)}}
  end

  def handle_call(:account_id, _from, state), do: {:reply, state.account_id, state}

  @impl true
  def handle_cast({:subscribe, pid}, state) when is_pid(pid) do
    {:noreply, %{state | subscribers: MapSet.put(state.subscribers, pid)}}
  end

  def handle_cast(_other, state), do: {:noreply, state}

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    state = %{state | buffer: state.buffer <> data}
    {lines, rest} = split_lines(state.buffer)
    state = %{state | buffer: rest}

    state =
      Enum.reduce(lines, state, fn line, acc ->
        handle_line(strip_cr(line), acc)
      end)

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("deltachat rpc server exited status=#{status}")
    state = fail_pending_and_queue(state, {:error, {:dc_exited, status}})
    {:stop, {:dc_port_exited, status}, state}
  end

  def handle_info(:poll_retry, state) do
    state = %{state | poll_timer: nil}

    if state.stopping or
         Enum.any?(state.pending, fn {_id, entry} -> entry.kind == :poll end) do
      {:noreply, state}
    else
      {:noreply, send_poll(state)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp fail_pending_and_queue(state, reply) do
    Enum.each(state.pending, fn
      {_id, %{kind: :call, from: from}} -> GenServer.reply(from, reply)
      _ -> :ok
    end)

    Enum.each(:queue.to_list(state.queue), fn
      {from, _method, _params} -> GenServer.reply(from, reply)
      _ -> :ok
    end)

    %{state | pending: %{}, queue: :queue.new(), busy: false}
  end

  @impl true
  def terminate(_reason, state) do
    _ = fail_pending_and_queue(state, {:error, :dc_stopped})

    if state.port && Port.info(state.port) do
      try do
        Port.close(state.port)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  # Setup ---------------------------------------------------------------------

  defp setup_account(state) do
    config = state.config
    account_file = Path.join(config.data_dir, "account.id")
    File.mkdir_p!(config.data_dir)

    existing = read_account_id(account_file)

    case existing do
      id when is_integer(id) ->
        case raw_call(state, "get_account_info", [id]) do
          {{:ok, _info}, state} ->
            state = select_and_start(state, id)
            {id, state}

          {_error, state} ->
            Logger.warning(
              "deltachat existing account check failed account_id=#{id}; creating new account"
            )

            create_account(state, account_file)
        end

      _ ->
        create_account(state, account_file)
    end
  end

  defp create_account(state, account_file) do
    {account_id, state} = raw_call!(state, "add_account", [])

    # Everything after add_account is wrapped so a failure deletes only
    # this newly created account (never a pre-existing account.id one,
    # which never reaches create_account) and never writes account.id.
    # Cleanup failures are logged token-free and never mask the original
    # exception, which is re-raised unchanged; handle_continue(:setup)
    # turns it into {:stop, {:dc_setup_failed, message}} and relies on
    # supervisor restart intensity to terminate the app after repeated
    # failures instead of looping forever.
    try do
      provision_and_start(state, account_id, account_file)
    rescue
      error ->
        cleanup_account(state, account_id)
        reraise error, __STACKTRACE__
    end
  end

  defp provision_and_start(state, account_id, account_file) do
    config = state.config

    state =
      if present?(config.password) do
        {_result, state} =
          raw_call!(state, "add_or_update_transport", [
            account_id,
            %{"addr" => config.addr, "password" => config.password}
          ])

        state
      else
        state
      end

    state =
      if present?(config.backup) do
        {_result, state} =
          raw_call!(state, "import_backup", [
            account_id,
            Path.expand(config.backup),
            nil
          ])

        state
      else
        state
      end

    state =
      if present?(config.account_qr) do
        configure_from_qr(state, account_id)
      else
        state
      end

    state = select_and_start(state, account_id)
    write_account_id(account_file, account_id)
    {account_id, state}
  end

  defp configure_from_qr(state, account_id) do
    qr = state.config.account_qr |> String.trim()

    state =
      case raw_call(state, "add_transport_from_qr", [account_id, qr]) do
        {{:ok, _result}, state} -> state
        {{:error, reason}, _state} -> raise rpc_failure_message("add_transport_from_qr", reason)
      end

    {addr, state} =
      case raw_call(state, "list_transports", [account_id]) do
        {{:ok, transports}, state} ->
          {configured_addr(transports, state.config), state}

        {{:error, reason}, _state} ->
          raise rpc_failure_message("list_transports", reason)
      end

    Logger.info("deltachat account configured addr=#{addr}")
    state
  end

  defp configured_addr(transports, config) when is_list(transports) do
    transport_addr =
      Enum.find_value(transports, fn
        %{"addr" => addr} when is_binary(addr) ->
          case String.trim(addr) do
            "" -> nil
            trimmed -> trimmed
          end

        _ ->
          nil
      end)

    cond do
      transport_addr -> transport_addr
      present?(config.addr) -> String.trim(config.addr)
      true -> "unknown"
    end
  end

  defp configured_addr(_transports, config) do
    if present?(config.addr), do: String.trim(config.addr), else: "unknown"
  end

  defp log_account_contact_qr(state, account_id) do
    case raw_call(state, "get_chat_securejoin_qr_code", [account_id, nil]) do
      {{:ok, qr}, state} when is_binary(qr) and qr != "" ->
        Logger.info("deltachat account contact securejoin qr=#{qr}")
        state

      {{:ok, _other}, state} ->
        Logger.warning("deltachat account contact securejoin qr unavailable")
        state

      {{:error, _reason}, state} ->
        Logger.warning("deltachat account contact securejoin qr unavailable")
        state
    end
  end

  defp rpc_failure_message(method, {:rpc_error, code, _message}) when is_integer(code) do
    "deltachat #{method} failed (rpc_error code=#{code})"
  end

  defp rpc_failure_message(method, {:rpc_error, code}) when is_integer(code) do
    "deltachat #{method} failed (rpc_error code=#{code})"
  end

  defp rpc_failure_message(method, _reason) do
    "deltachat #{method} failed"
  end

  # Best-effort deletion of a newly created account whose provisioning
  # failed. Never raises and never logs account secrets/tokens.
  defp cleanup_account(state, account_id) do
    case raw_call(state, "remove_account", [account_id]) do
      {{:ok, _result}, _state} -> :ok
      {{:error, _reason}, _state} -> log_cleanup_failure()
    end
  rescue
    _ -> log_cleanup_failure()
  catch
    _, _ -> log_cleanup_failure()
  end

  defp log_cleanup_failure do
    Logger.warning("deltachat setup cleanup remove_account failed")
    :ok
  end

  defp select_and_start(state, account_id) do
    {_result, state} = raw_call!(state, "select_account", [account_id])
    {_result, state} = raw_call!(state, "start_io", [account_id])
    state
  end

  defp read_account_id(path) do
    with {:ok, binary} <- File.read(path),
         {id, ""} <- Integer.parse(String.trim(binary)) do
      id
    else
      _ -> nil
    end
  end

  # Exclusive temp file, chmod before writing, then rename. Avoids
  # following an existing file or symlink in the data directory.
  defp write_account_id(path, id), do: write_account_id(path, id, 5)

  defp write_account_id(path, id, attempts) when attempts > 0 do
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

    case File.open(tmp, [:write, :binary, :exclusive]) do
      {:ok, fd} ->
        result =
          try do
            with :ok <- File.chmod(tmp, 0o600),
                 :ok <- IO.binwrite(fd, "#{id}\n") do
              :ok
            end
          rescue
            error -> {:error, Exception.message(error)}
          catch
            kind, reason -> {:error, {kind, reason}}
          after
            File.close(fd)
          end

        case result do
          :ok ->
            case File.rename(tmp, path) do
              :ok ->
                :ok

              {:error, reason} ->
                File.rm(tmp)
                raise File.Error, reason: reason, action: "rename", path: path
            end

          {:error, reason} ->
            File.rm(tmp)
            raise RuntimeError, message: "could not write #{tmp}: #{failure_detail(reason)}"
        end

      {:error, :eexist} ->
        write_account_id(path, id, attempts - 1)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "open", path: tmp
    end
  end

  defp write_account_id(path, _id, 0) do
    raise File.Error, reason: :eexist, action: "create temp file next to", path: path
  end

  defp failure_detail(reason) when is_binary(reason), do: reason
  defp failure_detail(reason), do: inspect(reason)

  # Poll loop -----------------------------------------------------------------

  defp start_poll(state) do
    send_poll(state)
  end

  defp send_poll(state) do
    if state.poll_timer, do: Process.cancel_timer(state.poll_timer)

    state = %{state | poll_timer: nil}

    if Enum.any?(state.pending, fn {_id, entry} -> entry.kind == :poll end) do
      state
    else
      {id, state} = put_request(state)
      write_request(state.port, id, "get_next_event", [])
      %{state | pending: Map.put(state.pending, id, %{kind: :poll})}
    end
  end

  defp schedule_poll_retry(state) do
    if state.poll_timer, do: Process.cancel_timer(state.poll_timer)
    backoff = Map.get(state, :poll_backoff_ms, 250)
    timer = Process.send_after(self(), :poll_retry, backoff)
    %{state | poll_timer: timer, poll_backoff_ms: min(backoff * 2, 5_000)}
  end

  # Normal serialized calls ----------------------------------------------------

  defp send_call(state, method, params, from) do
    {id, state} = put_request(state)
    write_request(state.port, id, method, params)
    state = %{state | pending: Map.put(state.pending, id, %{kind: :call, from: from})}
    %{state | busy: true}
  end

  defp drain_queue(%{queue: queue} = state) do
    case :queue.out(queue) do
      {{:value, {from, method, params}}, rest} ->
        state = %{state | queue: rest}
        state = send_call(state, method, params, from)
        state

      {:empty, _} ->
        %{state | busy: false}
    end
  end

  # Port plumbing --------------------------------------------------------------

  defp put_request(state) do
    id = state.next_id
    {id, %{state | next_id: id + 1}}
  end

  defp write_request(port, id, method, params) do
    payload =
      Json.encode!(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => method,
        "params" => params
      })

    true = Port.command(port, payload <> "\n")
    :ok
  end

  defp handle_line("", state), do: state

  defp handle_line(line, state) do
    case decode_line(line) do
      {:ok, %{"id" => id} = message} when is_integer(id) ->
        handle_response(id, message, state)

      {:ok, _message} ->
        state

      {:error, reason} ->
        Logger.warning("ignoring invalid deltachat rpc line: #{inspect(reason)}")
        state
    end
  end

  defp handle_response(id, message, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {%{kind: :poll}, pending} ->
        state = %{state | pending: pending}

        state =
          if Map.has_key?(message, "result") do
            broadcast_event(state, Map.fetch!(message, "result"))
            %{state | poll_backoff_ms: 250}
          else
            log_dc_error("get_next_event", message["error"])
            Telemetry.execute([:pi_dc_bridge, :dc, :error], %{}, %{method: "get_next_event"})
            state
          end

        # Keep the long poll alive unless the process is stopping. Errors
        # back off instead of tight-looping; successes re-poll immediately.
        cond do
          state.stopping -> state
          Map.has_key?(message, "result") -> send_poll(state)
          true -> schedule_poll_retry(state)
        end

      {%{kind: :call, from: from}, pending} ->
        reply =
          cond do
            Map.has_key?(message, "result") -> {:ok, Map.fetch!(message, "result")}
            Map.has_key?(message, "error") -> {:error, normalize_error(message["error"])}
            true -> {:error, :invalid_response}
          end

        GenServer.reply(from, reply)
        state = %{state | pending: pending, busy: false}
        drain_queue(state)
    end
  end

  defp broadcast_event(state, event) do
    Enum.each(state.subscribers, fn pid ->
      if Process.alive?(pid), do: send(pid, {:dc_event, event})
    end)

    state
  end

  defp decode_line(line) do
    {:ok, Json.decode(line)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp normalize_error(%{"code" => code, "message" => message}), do: {:rpc_error, code, message}
  defp normalize_error(other), do: {:rpc_error, other}

  defp log_dc_error(method, error) do
    Logger.warning("deltachat rpc error method=#{method} error=#{inspect(error)}")
  end

  # Blocking raw call used only during setup, before normal traffic starts. ----

  defp raw_call!(state, method, params) do
    case raw_call(state, method, params) do
      {{:ok, result}, state} -> {result, state}
      {{:error, reason}, _state} -> raise rpc_failure_message(method, reason)
    end
  end

  defp raw_call(state, method, params) do
    {id, state} = put_request(state)
    write_request(state.port, id, method, params)
    deadline = System.monotonic_time(:millisecond) + @default_timeout
    raw_wait(state, id, deadline)
  end

  defp raw_wait(state, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {{:error, :timeout}, state}
    else
      receive do
        {port, {:data, data}} when port == state.port ->
          state = %{state | buffer: state.buffer <> data}
          {lines, rest} = split_lines(state.buffer)
          raw_handle_lines(lines, rest, state, id, deadline)

        {port, {:exit_status, status}} when port == state.port ->
          {{:error, {:dc_exited, status}}, state}
      after
        remaining ->
          {{:error, :timeout}, state}
      end
    end
  end

  defp raw_handle_lines([], rest, state, id, deadline) do
    raw_wait(%{state | buffer: rest}, id, deadline)
  end

  defp raw_handle_lines([line | more], rest, state, id, deadline) do
    line = strip_cr(line)

    case decode_line(line) do
      {:ok, %{"id" => ^id} = message} ->
        remaining_buffer =
          case more do
            [] -> rest
            _ -> Enum.join(more, "\n") <> "\n" <> rest
          end

        state = %{state | buffer: remaining_buffer}

        result =
          cond do
            Map.has_key?(message, "result") -> {:ok, Map.fetch!(message, "result")}
            Map.has_key?(message, "error") -> {:error, normalize_error(message["error"])}
            true -> {:error, :invalid_response}
          end

        {result, state}

      _ ->
        raw_handle_lines(more, rest, state, id, deadline)
    end
  end

  # Framing helpers ------------------------------------------------------------

  defp split_lines(buffer) do
    parts = String.split(buffer, "\n")

    if String.ends_with?(buffer, "\n") do
      {Enum.drop(parts, -1), ""}
    else
      {Enum.drop(parts, -1), List.last(parts) || ""}
    end
  end

  defp strip_cr(line), do: String.trim_trailing(line, "\r")

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp resolve_executable(value) do
    path = to_string(value)

    resolved =
      if String.contains?(path, "/") do
        Path.expand(path)
      else
        System.find_executable(path)
      end

    if resolved do
      {:ok, resolved}
    else
      {:error, {:executable_not_found, path}}
    end
  end

  defp open_port(path, args, env) do
    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      {:args, args},
      {:env, env}
    ]

    {:ok, Port.open({:spawn_executable, String.to_charlist(path)}, opts)}
  rescue
    error -> {:error, {:port_open_failed, Exception.message(error)}}
  end
end
