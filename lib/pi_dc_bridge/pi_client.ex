defmodule PiDcBridge.PiClient do
  @moduledoc """
  Port wrapper around `pi --mode rpc`.

  Commands and events are JSON lines. Responses are correlated by the
  command id, and events are forwarded to the owning process as
  `{:pi_event, map}`.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Json, PortEnv}

  @default_timeout 5_000

  # Public API ---------------------------------------------------------------

  def start_link(opts) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  # `opts` may include `images: [%{"type" => "image", "data" => base64, "mimeType" => mime}]`,
  # emitted as the `"images"` field on prompt/steer/follow_up commands.
  def prompt(client, message, opts \\ []) do
    command(client, "prompt", Map.merge(%{"message" => message}, image_opts(opts)))
  end

  def steer(client, message, opts \\ []) do
    command(client, "steer", Map.merge(%{"message" => message}, image_opts(opts)))
  end

  def follow_up(client, message, opts \\ []) do
    command(client, "follow_up", Map.merge(%{"message" => message}, image_opts(opts)))
  end

  defp image_opts(opts) do
    opts
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  @doc "Build pi `images` opts from attachment maps (see `Attachment.image_content/1`)."
  def image_opts_from_attachments(attachments) when is_list(attachments) do
    images =
      Enum.flat_map(attachments, fn att ->
        case PiDcBridge.Attachment.image_content(att) do
          {:ok, image} -> [image]
          _ -> []
        end
      end)

    if images == [], do: [], else: [images: images]
  end

  def abort(client), do: command(client, "abort", %{})
  def clear_queue(client), do: command(client, "clear_queue", %{})

  def new_session(client, timeout \\ @default_timeout),
    do: request(client, "new_session", %{}, timeout)

  def get_state(client, timeout \\ @default_timeout),
    do: request(client, "get_state", %{}, timeout)

  def get_available_models(client, timeout \\ @default_timeout),
    do: request(client, "get_available_models", %{}, timeout)

  def set_model(client, provider, model_id, timeout \\ @default_timeout) do
    request(
      client,
      "set_model",
      %{"provider" => to_string(provider), "modelId" => to_string(model_id)},
      timeout
    )
  end

  def request(client, type, payload \\ %{}, timeout \\ @default_timeout) do
    try do
      GenServer.call(client, {:request, type, payload, timeout}, timeout + 1_000)
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def command(client, type, payload \\ %{}, timeout \\ @default_timeout) do
    try do
      GenServer.call(client, {:command, type, payload}, timeout)
    catch
      :exit, reason -> {:error, reason}
    end
  end

  def port(client) do
    try do
      GenServer.call(client, :port)
    catch
      :exit, reason -> {:error, reason}
    end
  end

  # Event helpers ------------------------------------------------------------

  def event_text_delta(%{"type" => "message_update"} = event) do
    case event do
      %{"assistantMessageEvent" => %{"type" => "text_delta", "delta" => delta}}
      when is_binary(delta) ->
        delta

      _ ->
        nil
    end
  end

  def event_text_delta(_), do: nil

  def event_final_text(%{"type" => "message_end", "message" => message}) do
    stop_reason = message["stopReason"]

    if message["role"] in [nil, "assistant"] and stop_reason not in ["error", "aborted"] do
      message_text(message)
    else
      nil
    end
  end

  def event_final_text(%{"type" => "message_end", "text" => text}) when is_binary(text), do: text
  def event_final_text(_), do: nil

  def event_stop_reason(%{"type" => "message_end", "message" => message}),
    do: message["stopReason"]

  def event_stop_reason(%{"type" => "message_end", "stopReason" => reason}), do: reason
  def event_stop_reason(_), do: nil

  def event_error_message(%{"type" => "message_end", "message" => message}) do
    message["errorMessage"] || message["error"]
  end

  def event_error_message(%{"type" => "message_end"} = event), do: event["errorMessage"]
  def event_error_message(_), do: nil

  def event_tool_name(%{"type" => type} = event)
      when type in ["tool_execution_start", "tool_start", "tool_call"] do
    event["toolName"] || event["name"] || event["tool"]
  end

  def event_tool_name(%{"type" => "message_update"} = event) do
    case event["assistantMessageEvent"] do
      %{"type" => t} = inner when t in ["toolcall_start", "toolcall_delta"] ->
        inner["toolName"] || inner["name"] ||
          get_in(inner, ["partial", "content", Access.at(0), "name"])

      _ ->
        nil
    end
  end

  def event_tool_name(_), do: nil

  def message_text(%{"text" => text}) when is_binary(text), do: text

  def message_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"text" => text} when is_binary(text) -> text
      text when is_binary(text) -> text
      _ -> ""
    end)
    |> IO.iodata_to_binary()
  end

  def message_text(_), do: ""

  # GenServer -----------------------------------------------------------------

  @impl true
  def init(opts) do
    bin = Keyword.fetch!(opts, :bin)
    args = Keyword.get(opts, :args, ["--mode", "rpc"])
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    owner = Keyword.get(opts, :owner, self())

    with {:ok, path} <- resolve_executable(bin),
         {:ok, port} <- open_port(path, args, cwd, PortEnv.for_child()) do
      {:ok,
       %{
         port: port,
         buffer: "",
         next_id: 1,
         pending: %{},
         owner: owner,
         bin: path,
         args: args,
         cwd: cwd
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:command, type, payload}, _from, state) do
    id = "req_#{state.next_id}"
    state = %{state | next_id: state.next_id + 1}

    command =
      payload
      |> Map.new()
      |> Map.put("type", type)
      |> Map.put("id", id)

    case safe_port_command(state.port, Json.encode!(command) <> "\n") do
      :ok ->
        state = %{state | pending: Map.put(state.pending, id, %{type: type, reply_to: :owner})}
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:request, type, payload, timeout}, from, state) do
    id = "req_#{state.next_id}"
    state = %{state | next_id: state.next_id + 1}

    command =
      payload
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("type", type)
      |> Map.put("id", id)

    case safe_port_command(state.port, Json.encode!(command) <> "\n") do
      :ok ->
        Process.send_after(self(), {:request_timeout, id}, timeout)

        state = %{
          state
          | pending: Map.put(state.pending, id, %{type: type, reply_to: {:from, from}})
        }

        {:noreply, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:port, _from, state), do: {:reply, state.port, state}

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

  def handle_info({:request_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {%{reply_to: {:from, from}}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending: pending}}

      {_entry, _pending} ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("pi rpc process exited status=#{status}")
    send(state.owner, {:pi_exit, status})
    state = fail_pending(state, {:error, {:pi_exited, status}})
    {:stop, {:pi_exited, status}, state}
  end


  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = fail_pending(state, {:error, :pi_stopped})

    if state.port && Port.info(state.port) do
      try do
        Port.close(state.port)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  # Internals -----------------------------------------------------------------

  defp fail_pending(state, reply) do
    Enum.each(state.pending, fn
      {_id, %{reply_to: {:from, from}}} -> GenServer.reply(from, reply)
      _ -> :ok
    end)

    %{state | pending: %{}}
  end


  defp handle_line("", state), do: state

  defp handle_line(line, state) do
    case decode_line(line) do
      {:ok, %{"type" => "response"} = message} ->
        handle_response(message, state)

      {:ok, event} ->
        send(state.owner, {:pi_event, event})
        state

      {:error, reason} ->
        Logger.debug("ignoring invalid pi rpc line: #{inspect(reason)}")
        state
    end
  end

  defp handle_response(message, state) do
    id = message["id"]

    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {%{type: type} = entry, pending} ->
        state = %{state | pending: pending}

        case Map.get(entry, :reply_to, :owner) do
          {:from, from} ->
            if message["success"] == false do
              GenServer.reply(from, {:error, message["error"] || "pi command failed"})
            else
              GenServer.reply(from, {:ok, message["data"]})
            end

          _ ->
            if message["success"] == false do
              error = message["error"] || "pi command failed"
              send(state.owner, {:pi_error, type, error})
            else
              send(state.owner, {:pi_response, type, message["data"]})
            end
        end

        state
    end
  end

  defp decode_line(line) do
    {:ok, Json.decode(line)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp safe_port_command(port, data) do
    true = Port.command(port, data)
    :ok
  rescue
    error -> {:error, {:port_command_failed, Exception.message(error)}}
  end

  defp split_lines(buffer) do
    parts = String.split(buffer, "\n")

    if String.ends_with?(buffer, "\n") do
      {Enum.drop(parts, -1), ""}
    else
      {Enum.drop(parts, -1), List.last(parts) || ""}
    end
  end

  defp strip_cr(line), do: String.trim_trailing(line, "\r")

  defp resolve_executable(value) do
    path = to_string(value)

    resolved =
      if String.contains?(path, "/") do
        Path.expand(path)
      else
        System.find_executable(path)
      end

    if resolved, do: {:ok, resolved}, else: {:error, {:executable_not_found, path}}
  end

  defp open_port(path, args, cwd, env) do
    {:ok,
     Port.open(
       {:spawn_executable, String.to_charlist(path)},
       [:binary, :exit_status, :use_stdio, {:args, args}, {:cd, cwd}, {:env, env}]
     )}
  rescue
    error -> {:error, {:port_open_failed, Exception.message(error)}}
  end
end
