defmodule PiDcBridge.Chat do
  @moduledoc """
  One process per Delta Chat chat. Owns the chat's pi port, working
  directory, queue and run state (`idle`, `running`, `settling`).
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Attachment, DCClient, PiClient, Telemetry}

  @commands ~w(/cd /pwd /abort /stop /mode /new /model /status /help)

  @command_descriptions %{
    "/cd" => "change working directory",
    "/pwd" => "show working directory",
    "/abort" => "abort current run",
    "/stop" => "clear queue",
    "/mode" => "set steering mode (steer|follow_up|queue)",
    "/new" => "start a new session",
    "/model" => "list or set model",
    "/status" => "show chat and session status",
    "/help" => "show this help"
  }

  # Public API ---------------------------------------------------------------

  def start_link(opts) do
    chat_id = Keyword.fetch!(opts, :chat_id)
    registry = Keyword.get(opts, :registry)

    name =
      if registry do
        {:via, Registry, {registry, {:chat, chat_id}}}
      else
        nil
      end

    if name do
      GenServer.start_link(__MODULE__, opts, name: name)
    else
      GenServer.start_link(__MODULE__, opts)
    end
  end

  def info(pid), do: GenServer.call(pid, :info)

  def deliver(pid, message), do: send(pid, {:incoming_message, message})

  # GenServer -----------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    config = Keyword.fetch!(opts, :config)

    settings =
      Keyword.get(opts, :settings) ||
        %{
          cwd: config.default_cwd,
          mode: config.steer_mode,
          commands: Map.get(config, :commands) || @commands
        }

    state = %{
      chat_id: Keyword.fetch!(opts, :chat_id),
      account_id: Keyword.fetch!(opts, :account_id),
      config: config,
      dc: Keyword.get(opts, :dc, DCClient),
      cwd: fetch_setting(settings, :cwd, config.default_cwd),
      mode: fetch_setting(settings, :mode, config.steer_mode),
      allowed_commands:
        fetch_setting(settings, :commands, Map.get(config, :commands) || @commands),
      model: nil,
      session_info: nil,
      status: :idle,
      queue: :queue.new(),
      run: nil,
      pi: nil,
      shutting_down: false
    }

    case start_pi(state) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state) do
    info = %{
      chat_id: state.chat_id,
      cwd: state.cwd,
      mode: state.mode,
      status: state.status,
      pi: state.pi,
      queue_len: :queue.len(state.queue),
      model: state.model,
      commands: allowed_commands(state),
      allowed_commands: allowed_commands(state),
      session: state.session_info,
      progress_msg_id: state.run && state.run.progress_msg_id
    }

    {:reply, info, state}
  end

  # Incoming chat messages ----------------------------------------------------

  @impl true
  def handle_info({:incoming_message, message}, state) do
    text = String.trim(message["text"] || "")

    state =
      cond do
        Attachment.attachment?(message) and String.starts_with?(text, "/") ->
          reply(state, "commands do not accept attachments")

        Attachment.attachment?(message) ->
          handle_attachment_message(text, message, state)

        text == "" ->
          state

        String.starts_with?(text, "/") ->
          handle_command(text, state)

        true ->
          handle_user_text(text, message["id"], nil, state)
      end

    {:noreply, state}
  end

  # pi events -----------------------------------------------------------------

  def handle_info({:pi_event, %{"type" => "message_update"} = event}, state) do
    state =
      if state.run && state.status == :running do
        run = state.run
        delta = PiClient.event_text_delta(event) || ""
        tool = PiClient.event_tool_name(event)

        {buffer, truncated} =
          append_buffer(run.buffer, delta, state.config.max_reply_chars)

        run = %{
          run
          | buffer: buffer,
            buffer_truncated: Map.get(run, :buffer_truncated, false) or truncated,
            tool_names: add_tool(run.tool_names, tool)
        }

        state = put_run(state, run)
        maybe_schedule_progress(state)
      else
        state
      end

    {:noreply, state}
  end

  def handle_info({:pi_event, %{"type" => "message_end"} = event}, state) do
    role = get_in(event, ["message", "role"])

    state =
      if state.run && state.status == :running && role in [nil, "assistant"] do
        handle_message_end(event, state)
      else
        state
      end

    {:noreply, state}
  end

  def handle_info({:pi_event, %{"type" => "agent_settled"} = event}, state) do
    state = handle_agent_settled(event, state)
    {:noreply, state}
  end

  def handle_info({:pi_event, %{"type" => type} = event}, state)
      when type in ["tool_execution_start", "tool_start", "tool_call"] do
    state =
      if state.run && state.status == :running do
        tool = PiClient.event_tool_name(event)
        run = %{state.run | tool_names: add_tool(state.run.tool_names, tool)}
        state |> put_run(run) |> maybe_schedule_progress()
      else
        state
      end

    {:noreply, state}
  end

  def handle_info({:pi_event, _event}, state), do: {:noreply, state}

  def handle_info({:pi_error, type, error}, state) do
    Logger.warning(
      "pi command error chat_id=#{state.chat_id} command=#{type} error=#{inspect(error)}"
    )

    state =
      if (state.run && state.status in [:running, :settling]) and type == "prompt" do
        state = reply(state, "pi error: #{error}")

        Telemetry.execute([:pi_dc_bridge, :run, :failure], %{}, %{
          chat_id: state.chat_id,
          reason: to_string(error),
          command: type
        })

        state = %{state | status: :idle, run: nil}
        start_next_from_queue(state)
      else
        reply(state, "pi error (#{type}): #{error}")
      end

    {:noreply, state}
  end

  def handle_info({:pi_response, _type, _data}, state), do: {:noreply, state}

  def handle_info({:pi_exit, status}, state) do
    Logger.debug("pi exit notification chat_id=#{state.chat_id} status=#{status}")
    {:noreply, state}
  end

  # Progress timer ------------------------------------------------------------

  def handle_info({:progress_tick, ref}, state) do
    if state.run && state.run.ref == ref && state.status == :running &&
         not state.run.final_reply_sent do
      run = %{state.run | timer: nil}
      state = put_run(state, run)
      state = update_progress(state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  # pi process died -----------------------------------------------------------

  def handle_info({:EXIT, pid, reason}, %{pi: pid} = state) do
    Logger.error("pi process exited chat_id=#{state.chat_id} reason=#{inspect(reason)}")

    state =
      if state.status in [:running, :settling] do
        Telemetry.execute([:pi_dc_bridge, :run, :failure], %{}, %{
          chat_id: state.chat_id,
          reason: "pi_exited: #{inspect(reason)}"
        })

        reply(state, "pi process exited; restarting chat")
      else
        state
      end

    state = %{state | pi: nil, status: :idle, run: nil}
    state = restart_pi_or_retry(state)
    {:noreply, start_next_from_queue(state)}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(:restart_pi, state) do
    state =
      if state.pi == nil do
        restart_pi_or_retry(state)
      else
        state
      end

    state =
      if state.pi != nil and state.status == :idle and :queue.len(state.queue) > 0 do
        start_next_from_queue(state)
      else
        state
      end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    stop_pi(state)
    :ok
  end

  # Commands ------------------------------------------------------------------

  defp handle_command(text, state) do
    {command, rest} =
      case String.split(text, ~r/\s+/, parts: 2) do
        [cmd, arg] -> {String.downcase(cmd), String.trim(arg)}
        [cmd] -> {String.downcase(cmd), ""}
      end

    allowed = allowed_commands(state)

    cond do
      command not in @commands ->
        reply(state, "unknown command: #{command} (supported: #{Enum.join(allowed, ", ")})")

      command not in allowed ->
        reply(
          state,
          "command not allowed in this chat: #{command} (supported: #{Enum.join(allowed, ", ")})"
        )

      true ->
        dispatch_command(command, rest, state)
    end
  end

  defp dispatch_command(command, rest, state) do
    case command do
      "/cd" ->
        trimmed = String.trim(rest)

        cond do
          trimmed == "" ->
            reply(state, "usage: /cd <path>")

          state.status != :idle ->
            reply(state, "cannot /cd while running")

          true ->
            new_cwd = Path.expand(trimmed, state.cwd)

            if File.dir?(new_cwd) do
              state = stop_pi(state)
              state = %{state | cwd: new_cwd}
              state = restart_pi_or_retry(state)
              reply(state, "cwd: #{new_cwd}")
            else
              reply(state, "bad path: #{new_cwd}")
            end
        end

      "/pwd" ->
        reply(state, "cwd: #{state.cwd}")

      "/abort" ->
        if state.status in [:running, :settling] do
          _ = PiClient.abort(state.pi)
          reply(state, "abort requested")
        else
          reply(state, "nothing to abort")
        end

      "/stop" ->
        state = %{state | queue: :queue.new()}
        _ = if state.pi, do: PiClient.clear_queue(state.pi)
        reply(state, "queue cleared")

      "/mode" ->
        mode = String.downcase(rest)

        if mode in ~w(steer follow_up queue) do
          reply(%{state | mode: mode}, "mode: #{mode}")
        else
          reply(state, "usage: /mode steer|follow_up|queue")
        end

      "/new" ->
        handle_new(state)

      "/model" ->
        handle_model(rest, state)

      "/status" ->
        handle_status(state)

      "/help" ->
        reply(state, help_text(state))

      _ ->
        reply(
          state,
          "unknown command: #{command} (supported: #{Enum.join(allowed_commands(state), ", ")})"
        )
    end
  end

  defp allowed_commands(state) do
    case Map.get(state, :allowed_commands) do
      commands when is_list(commands) -> commands
      _ -> Map.get(state.config, :commands) || @commands
    end
  end

  defp fetch_setting(settings, key, default) when is_map(settings) do
    cond do
      Map.has_key?(settings, key) and not is_nil(Map.get(settings, key)) ->
        Map.get(settings, key)

      Map.has_key?(settings, to_string(key)) and not is_nil(Map.get(settings, to_string(key))) ->
        Map.get(settings, to_string(key))

      true ->
        default
    end
  end

  defp fetch_setting(_settings, _key, default), do: default

  defp help_text(state) do
    allowed_commands(state)
    |> Enum.filter(&(&1 in @commands))
    |> Enum.map(fn cmd -> "#{cmd} - #{@command_descriptions[cmd]}" end)
    |> case do
      [] -> "no commands available"
      lines -> Enum.join(lines, "\n")
    end
  end

  defp ensure_pi(state) do
    if state.pi && Process.alive?(state.pi) do
      state
    else
      %{state | pi: nil} |> restart_pi_or_retry()
    end
  end

  defp safe_request(fun) do
    try do
      fun.()
    rescue
      error -> {:error, Exception.message(error)}
    catch
      :exit, reason -> {:error, reason}
    end
  end

  defp format_error(error) when is_binary(error), do: error
  defp format_error(:timeout), do: "timeout"
  defp format_error(error) when is_atom(error), do: Atom.to_string(error)
  defp format_error({:timeout, _}), do: "timeout"
  defp format_error(error), do: inspect(error)

  defp model_label(nil), do: "unset"
  defp model_label(model) when is_binary(model), do: model

  defp model_label(model) when is_map(model) do
    provider = model["provider"] || model[:provider] || model["providerId"] || model[:providerId]
    id = model["id"] || model[:id] || model["modelId"] || model[:modelId]
    if provider && id, do: "#{provider}/#{id}", else: inspect(model)
  end

  defp model_label(other), do: inspect(other)

  defp handle_new(state) do
    if state.status in [:running, :settling] or state.run != nil do
      reply(state, "cannot /new while running")
    else
      state = ensure_pi(state)

      result =
        if state.pi,
          do: safe_request(fn -> PiClient.new_session(state.pi) end),
          else: {:error, "pi unavailable"}

      case result do
        {:ok, %{"cancelled" => true}} ->
          reply(state, "new session cancelled")

        {:ok, _data} ->
          reply(%{state | session_info: nil}, "new session started")

        {:error, error} ->
          reply(state, "pi error (new_session): #{format_error(error)}")

        other ->
          reply(state, "pi error (new_session): #{format_error(other)}")
      end
    end
  end

  defp handle_model(rest, state) do
    args = String.split(rest, ~r/\s+/, trim: true)

    case args do
      [] ->
        state = ensure_pi(state)

        result =
          if state.pi,
            do: safe_request(fn -> PiClient.get_available_models(state.pi) end),
            else: {:error, "pi unavailable"}

        case result do
          {:ok, data} ->
            reply(state, format_models(data))

          {:error, error} ->
            reply(state, "pi error (get_available_models): #{format_error(error)}")

          other ->
            reply(state, "pi error (get_available_models): #{format_error(other)}")
        end

      [provider, model_id] ->
        state = ensure_pi(state)

        result =
          if state.pi,
            do: safe_request(fn -> PiClient.set_model(state.pi, provider, model_id) end),
            else: {:error, "pi unavailable"}

        case result do
          {:ok, data} ->
            model = normalize_model(data, provider, model_id)
            reply(%{state | model: model}, "model: #{provider}/#{model_id}")

          {:error, error} ->
            reply(state, "pi error (set_model): #{format_error(error)}")

          other ->
            reply(state, "pi error (set_model): #{format_error(other)}")
        end

      _ ->
        reply(state, "usage: /model [<provider> <modelId>]")
    end
  end

  defp normalize_model(data, provider, model_id) when is_map(data) do
    %{"provider" => provider, "id" => model_id}
    |> Map.merge(%{"name" => data["name"] || data[:name]})
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp normalize_model(_data, provider, model_id), do: %{"provider" => provider, "id" => model_id}

  defp format_models(%{"models" => models}) when is_list(models), do: format_models(models)

  defp format_models(models) when is_list(models) do
    lines =
      Enum.flat_map(models, fn
        model when is_map(model) ->
          provider = model["provider"] || model[:provider] || model["providerId"]
          id = model["id"] || model[:id] || model["modelId"]

          cond do
            provider && id -> ["#{provider}/#{id}"]
            id -> [to_string(id)]
            true -> []
          end

        model when is_binary(model) ->
          [model]

        _ ->
          []
      end)

    case lines do
      [] -> "no models available"
      _ -> Enum.join(lines, "\n")
    end
  end

  defp format_models(_), do: "no models available"

  defp handle_status(state) do
    {session_lines, pi_status, state} = session_status(state)

    lines =
      [
        "chat_id: #{state.chat_id}",
        "cwd: #{state.cwd}",
        "mode: #{state.mode}",
        "status: #{state.status}",
        "pi_status: #{pi_status}",
        "model: #{model_label(state.model)}",
        "queue_len: #{:queue.len(state.queue)}"
      ] ++ session_lines

    reply(state, Enum.join(lines, "\n"))
  end

  defp session_status(state) do
    if state.pi && Process.alive?(state.pi) do
      case safe_request(fn -> PiClient.get_state(state.pi, 2_000) end) do
        {:ok, data} when is_map(data) ->
          pi_status = if data["isStreaming"] == true, do: "running", else: to_string(state.status)

          lines =
            [
              session_line("sessionId", data["sessionId"]),
              session_line("sessionFile", data["sessionFile"]),
              session_line("sessionName", data["sessionName"]),
              session_line("messageCount", data["messageCount"])
            ]
            |> Enum.reject(&is_nil/1)

          lines = if lines == [], do: ["session: unavailable (no session info)"], else: lines
          {lines, pi_status, %{state | session_info: data}}

        {:ok, _} ->
          {["session: unavailable (no session info)"], to_string(state.status), state}

        {:error, error} ->
          {["session: unavailable (#{format_error(error)})"], to_string(state.status), state}

        other ->
          {["session: unavailable (#{format_error(other)})"], to_string(state.status), state}
      end
    else
      {["session: unavailable (pi unavailable)"], to_string(state.status), state}
    end
  end

  defp session_line(_key, nil), do: nil
  defp session_line(key, value), do: "#{key}: #{value}"

  defp apply_model(state) do
    pi = Map.get(state, :pi)

    if is_pid(pi) and Process.alive?(pi) do
      model = Map.get(state, :model)

      if is_map(model) do
        provider = model["provider"] || model[:provider]

        model_id =
          model["id"] || model[:id] || model["modelId"] || model[:modelId]

        if provider && model_id do
          case safe_request(fn -> PiClient.set_model(pi, provider, model_id) end) do
            {:ok, _} ->
              :ok

            {:error, error} ->
              Logger.warning(
                "could not reapply model chat_id=#{state.chat_id} model=#{provider}/#{model_id}: #{inspect(error)}"
              )

            other ->
              Logger.warning(
                "could not reapply model chat_id=#{state.chat_id}: #{inspect(other)}"
              )
          end
        end
      end
    end

    state
  end

  defp handle_attachment_message(text, message, state) do
    case Attachment.store(state.config, state.dc, state.account_id, state.chat_id, message) do
      {:ok, attachment} ->
        handle_user_text(text, message["id"], attachment, state)

      {:error, {:too_large, bytes, max}} ->
        reply(state, "attachment too large: #{bytes} bytes (max #{max} bytes)")

      {:error, reason} ->
        Logger.warning(
          "attachment download failed chat_id=#{state.chat_id} msg_id=#{message["id"]}: #{inspect(reason)}"
        )

        reply(state, "attachment download failed: #{format_error(reason)}")
    end
  end

  # User text -----------------------------------------------------------------

  defp build_prompt(text, nil), do: {:ok, text, []}

  defp build_prompt(text, attachment) do
    effective = Attachment.append_path(text, attachment.path)

    if attachment.image? do
      case Attachment.image_content(attachment) do
        {:ok, image} -> {:ok, effective, [images: [image]]}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, effective, []}
    end
  end

  defp handle_user_text(text, msg_id, attachment, %{status: :idle} = state) do
    start_run(state, text, msg_id, attachment)
  end

  defp handle_user_text(text, msg_id, attachment, state) do
    case build_prompt(text, attachment) do
      {:error, reason} ->
        reply(state, "attachment download failed: #{format_error(reason)}")

      {:ok, effective, opts} ->
        case state.mode do
          "queue" ->
            state = %{state | queue: :queue.in({text, msg_id, attachment}, state.queue)}
            if state.config.ack_enabled, do: reply(state, "Queued."), else: state

          "follow_up" ->
            case PiClient.follow_up(state.pi, effective, opts) do
              :ok -> state
              {:error, reason} -> reply(state, "pi error: #{inspect(reason)}")
            end

          _steer ->
            case PiClient.steer(state.pi, effective, opts) do
              :ok -> state
              {:error, reason} -> reply(state, "pi error: #{inspect(reason)}")
            end
        end
    end
  end

  # Run lifecycle -------------------------------------------------------------

  defp start_run(state, text, msg_id, attachment) do
    case build_prompt(text, attachment) do
      {:error, reason} ->
        reply(state, "attachment download failed: #{format_error(reason)}")

      {:ok, effective_text, prompt_opts} ->
        do_start_run(state, text, msg_id, attachment, effective_text, prompt_opts)
    end
  end

  defp do_start_run(state, orig_text, msg_id, attachment, text, prompt_opts) do
    state =
      if state.pi == nil do
        restart_pi_or_retry(state)
      else
        state
      end

    if state.pi == nil do
      Logger.warning("pi process unavailable chat_id=#{state.chat_id}; preserving queued message")

      %{state | status: :idle, queue: :queue.in_r({orig_text, msg_id, attachment}, state.queue)}
    else
      ref = make_ref()

      run = %{
        ref: ref,
        started_at: now_ms(),
        buffer: "",
        buffer_truncated: false,
        final_text: nil,
        tool_names: [],
        progress_msg_id: nil,
        last_progress_text: nil,
        last_edit_at: nil,
        timer: nil,
        finalized: false,
        final_reply_sent: false,
        final_msg_id: nil,
        stop_reason: nil,
        error_message: nil
      }

      Telemetry.execute([:pi_dc_bridge, :run, :start], %{}, %{chat_id: state.chat_id})
      state = %{state | status: :running, run: run}

      case PiClient.prompt(state.pi, text, prompt_opts) do
        :ok ->
          state

        {:error, reason} ->
          Logger.error("pi prompt failed chat_id=#{state.chat_id}: #{inspect(reason)}")

          Telemetry.execute([:pi_dc_bridge, :run, :failure], %{}, %{
            chat_id: state.chat_id,
            reason: inspect(reason)
          })

          state = reply(state, "pi error: #{inspect(reason)}")
          state = %{state | status: :idle, run: nil}
          start_next_from_queue(state)
      end
    end
  end

  defp handle_message_end(event, state) do
    run = state.run
    stop_reason = PiClient.event_stop_reason(event)
    error_message = PiClient.event_error_message(event)

    if stop_reason == "toolUse" and is_nil(error_message) do
      # Intermediate assistant turn: pi is calling tools and the run continues.
      state
    else
      final_text = PiClient.event_final_text(event)
      final_text = if is_binary(final_text) and final_text != "", do: final_text, else: run.buffer

      run = %{
        run
        | final_text: final_text,
          stop_reason: stop_reason || run.stop_reason,
          error_message: error_message || run.error_message
      }

      state = put_run(state, run)
      state = finalize_reply(state)
      %{state | status: :settling}
    end
  end

  defp handle_agent_settled(event, state) do
    state =
      case state.run do
        nil ->
          state

        run ->
          run =
            if event["aborted"] == true and is_nil(run.stop_reason) do
              %{run | stop_reason: "aborted"}
            else
              run
            end

          state = put_run(state, run)

          if run.final_reply_sent do
            state
          else
            finalize_reply(state)
          end
      end

    if run = state.run do
      duration = now_ms() - run.started_at

      Telemetry.execute(
        [:pi_dc_bridge, :run, :stop],
        %{duration_ms: duration},
        %{chat_id: state.chat_id, stop_reason: run.stop_reason}
      )

      if run.stop_reason == "error" or is_binary(run.error_message) do
        Telemetry.execute([:pi_dc_bridge, :run, :failure], %{duration_ms: duration}, %{
          chat_id: state.chat_id,
          reason: run.error_message || "error",
          stop_reason: run.stop_reason
        })
      end
    end

    state = %{state | status: :idle, run: nil}
    start_next_from_queue(state)
  end

  defp finalize_reply(%{run: nil} = state), do: state

  defp finalize_reply(%{run: run} = state) do
    if run.final_reply_sent do
      state
    else
      stop_reason = run.stop_reason
      error_message = run.error_message

      text =
        cond do
          is_binary(error_message) and String.trim(error_message) != "" ->
            "Error: #{error_message}"

          stop_reason == "error" ->
            "Error: pi run failed"

          stop_reason == "aborted" ->
            "Aborted."

          true ->
            run.final_text || run.buffer
        end

      text = String.trim(text || "")

      # Fallback buffer keeps only the head once capped; surface the same
      # truncation marker truncate/2 would add for an over-long final text.
      text =
        if Map.get(run, :buffer_truncated, false) and text != "" and
             text == String.trim(run.buffer || "") and
             not String.ends_with?(text, "(truncated)") do
          text <> "\n… (truncated)"
        else
          text
        end

      run =
        if text == "" do
          if run.progress_msg_id do
            case edit_text(state, run.progress_msg_id, "Done.") do
              :ok ->
                %{
                  run
                  | final_reply_sent: true,
                    finalized: true,
                    final_msg_id: run.progress_msg_id
                }

              {:error, reason} ->
                Logger.error(
                  "could not edit empty final progress chat_id=#{state.chat_id}: #{inspect(reason)}"
                )

                # Not sent: leave final_reply_sent/finalized false so the
                # agent_settled finalization can retry the edit.
                run
            end
          else
            %{run | final_reply_sent: true, finalized: true}
          end
        else
          truncated = truncate(state.config, text)

          case deliver_final(state, run, truncated) do
            {:ok, msg_id} ->
              %{run | final_reply_sent: true, finalized: true, final_msg_id: msg_id}

            {:error, reason} ->
              Logger.error(
                "could not send final reply chat_id=#{state.chat_id}: #{inspect(reason)}"
              )

              %{run | final_reply_sent: true, finalized: true}
          end
        end

      put_run(state, run)
    end
  end

  defp deliver_final(state, %{progress_msg_id: nil}, text) do
    send_text(state, text)
  end

  defp deliver_final(state, %{progress_msg_id: msg_id, last_progress_text: last}, text) do
    if last == text do
      {:ok, msg_id}
    else
      case edit_text(state, msg_id, text) do
        :ok -> {:ok, msg_id}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp start_next_from_queue(state) do
    case :queue.out(state.queue) do
      {{:value, {text, msg_id, attachment}}, rest} ->
        %{state | queue: rest}
        |> start_run(text, msg_id, attachment)

      {{:value, {text, msg_id}}, rest} ->
        %{state | queue: rest}
        |> start_run(text, msg_id, nil)

      {:empty, _} ->
        state
    end
  end

  # Progress ------------------------------------------------------------------

  defp maybe_schedule_progress(%{run: nil} = state), do: state
  defp maybe_schedule_progress(%{status: status} = state) when status != :running, do: state
  defp maybe_schedule_progress(%{run: %{final_reply_sent: true}} = state), do: state

  defp maybe_schedule_progress(state) do
    run = state.run

    cond do
      run.timer != nil ->
        state

      run.progress_msg_id == nil ->
        delay = state.config.progress_debounce_ms
        timer = Process.send_after(self(), {:progress_tick, run.ref}, delay)
        put_run(state, %{run | timer: timer})

      true ->
        elapsed = now_ms() - (run.last_edit_at || 0)
        delay = max(state.config.progress_min_interval_ms - elapsed, 0)
        timer = Process.send_after(self(), {:progress_tick, run.ref}, delay)
        put_run(state, %{run | timer: timer})
    end
  end

  defp update_progress(%{run: nil} = state), do: state

  defp update_progress(state) do
    run = state.run
    text = progress_text(state.config, run)

    cond do
      text == "" ->
        state

      text == run.last_progress_text ->
        state

      run.progress_msg_id == nil ->
        case send_text(state, text) do
          {:ok, msg_id} ->
            put_run(state, %{
              run
              | progress_msg_id: msg_id,
                last_progress_text: text,
                last_edit_at: now_ms()
            })

          {:error, reason} ->
            Logger.warning("progress send failed chat_id=#{state.chat_id}: #{inspect(reason)}")
            state
        end

      true ->
        case edit_text(state, run.progress_msg_id, text) do
          :ok ->
            put_run(state, %{
              run
              | last_progress_text: text,
                last_edit_at: now_ms()
            })

          {:error, reason} ->
            Logger.warning("progress edit failed chat_id=#{state.chat_id}: #{inspect(reason)}")
            state
        end
    end
  end

  defp progress_text(config, run) do
    tools =
      run.tool_names
      |> Enum.reject(&is_nil/1)
      |> Enum.reverse()
      |> Enum.uniq()

    text = String.trim(run.buffer)

    parts =
      []
      |> then(fn parts ->
        if tools == [], do: parts, else: ["Tools: " <> Enum.join(tools, ", ") | parts]
      end)
      |> then(fn parts -> if text == "", do: parts, else: parts ++ [text] end)

    case parts do
      [] ->
        ""

      parts ->
        joined = Enum.join(parts, "\n\n")

        joined =
          if Map.get(run, :buffer_truncated, false) and text != "" and
               not String.ends_with?(joined, "(truncated)") do
            joined <> "\n… (truncated)"
          else
            joined
          end

        truncate(config, joined)
    end
  end

  # pi process management -----------------------------------------------------

  defp start_pi(state) do
    opts = [
      bin: state.config.pi_bin,
      args: state.config.pi_args,
      cwd: state.cwd,
      owner: self()
    ]

    case PiClient.start_link(opts) do
      {:ok, pid} -> {:ok, %{state | pi: pid}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp restart_pi_or_retry(state) do
    case start_pi(state) do
      {:ok, state} ->
        apply_model(state)

      {:error, reason} ->
        Logger.error("could not start pi chat_id=#{state.chat_id}: #{inspect(reason)}")
        Process.send_after(self(), :restart_pi, 1_000)
        %{state | pi: nil}
    end
  end

  defp stop_pi(state) do
    pid = state.pi
    state = %{state | pi: nil}

    if is_pid(pid) and Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        _, _ -> :ok
      end
    end

    state
  end

  # DC helpers ----------------------------------------------------------------

  defp reply(state, text) do
    case send_text(state, truncate(state.config, text)) do
      {:ok, _id} ->
        state

      {:error, reason} ->
        Logger.warning("could not send chat reply chat_id=#{state.chat_id}: #{inspect(reason)}")
        state
    end
  end

  defp send_text(state, text) do
    DCClient.send_message(state.dc, state.account_id, state.chat_id, text)
  end

  defp edit_text(state, msg_id, text) do
    case DCClient.send_edit_request(state.dc, state.account_id, msg_id, text) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Misc ----------------------------------------------------------------------

  defp add_tool(tools, nil), do: tools
  defp add_tool(tools, name) when is_binary(name) and name != "", do: [name | tools]
  defp add_tool(tools, _), do: tools

  defp put_run(state, run), do: %{state | run: run}

  # Keeps the head of the stream (not the tail) so a long run's final
  # fallback reply starts with the beginning of the answer. Returns
  # {buffer, truncated?}; the caller ORs the flag into the run so the
  # final/progress text can carry the truncation marker.
  defp append_buffer(buffer, delta, max) when is_integer(max) and max > 0 do
    combined = buffer <> delta

    if String.length(combined) > max do
      {String.slice(combined, 0, max), true}
    else
      {combined, false}
    end
  end

  defp append_buffer(buffer, delta, _max), do: {buffer <> delta, false}

  defp truncate(config, text) do
    max = config.max_reply_chars

    if String.length(text) > max do
      String.slice(text, 0, max) <> "\n… (truncated)"
    else
      text
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
