#!/usr/bin/env elixir

# Fake `pi --mode rpc` for tests.
#
# Emits JSONL events and responds to commands with correlated responses.
# Message text may select scenarios:
#   slow:<ms>:<text>  stream text with a delay between chunks
#   streamonly:<ms>:<text> stream text, then an empty (non-text) message_end
#   toolonlyretry     tool-only run with a pause before agent_settled
#   tool              emit a tool_execution_start before the text
#   toolonly          tool start, no text, empty message_end
#   error             emit message_end with stopReason "error"
#   crash             exit abruptly to test chat-local restart
#
# Test control: FAKE_PI_LOG records every command as JSON, with the process cwd.

defmodule FakePi do
  def main do
    :io.setopts(:standard_io, encoding: :latin1)
    Process.flag(:trap_exit, true)
    parent = self()
    writer = spawn_link(fn -> writer_loop() end)
    spawn_link(fn -> stdin_loop(parent) end)

    state = %{
      writer: writer,
      log: System.get_env("FAKE_PI_LOG"),
      delay: parse_int(System.get_env("FAKE_PI_DELAY_MS"), 20),
      model: %{"provider" => "test", "id" => "m1", "name" => "Test Model"},
      session_counter: 1,
      session_id: "fake-session-1",
      session_file: "fake-session-1.jsonl",
      session_name: "Fake Session",
      message_count: 0
    }

    loop(state)
  end

  defp parse_int(nil, default), do: default

  defp parse_int(value, default) do
    case Integer.parse(value) do
      {int, _} -> int
      _ -> default
    end
  end

  defp writer_loop do
    receive do
      {:out, object} ->
        IO.binwrite(:stdio, encode(object) <> "\n")
        writer_loop()
    end
  end

  defp stdin_loop(parent) do
    case IO.binread(:stdio, :line) do
      :eof ->
        send(parent, :stdin_eof)

      {:error, _} ->
        send(parent, :stdin_eof)

      line ->
        send(parent, {:line, line})
        stdin_loop(parent)
    end
  end

  defp loop(state) do
    receive do
      {:line, line} ->
        state = handle_line(String.trim(line), state)
        loop(state)

      :stdin_eof ->
        :ok

      _other ->
        loop(state)
    end
  end

  defp handle_line("", state), do: state

  defp handle_line(line, state) do
    command =
      try do
        :json.decode(line)
      rescue
        _ -> nil
      end

    case command do
      %{"type" => type} = command ->
        log_command(state, command)
        handle_command(type, command, state)

      _ ->
        state
    end
  end

  defp models do
    [
      %{"provider" => "test", "id" => "m1", "name" => "Test Model"},
      %{"provider" => "test", "id" => "m2", "name" => "Test Model 2"}
    ]
  end

  defp handle_command("prompt", %{"id" => id, "message" => message}, state) do
    respond(state, id, "prompt", %{"disposition" => "started"})
    spawn(fn -> run_prompt(message, state.writer, state.delay) end)
    %{state | message_count: state.message_count + 1}
  end

  defp handle_command("new_session", %{"id" => id}, state) do
    respond(state, id, "new_session", %{"cancelled" => false})
    counter = state.session_counter + 1

    %{
      state
      | session_counter: counter,
        session_id: "fake-session-#{counter}",
        session_file: "fake-session-#{counter}.jsonl",
        message_count: 0
    }
  end

  defp handle_command("get_state", %{"id" => id}, state) do
    respond(state, id, "get_state", %{
      "model" => state.model,
      "sessionId" => state.session_id,
      "sessionFile" => state.session_file,
      "sessionName" => state.session_name,
      "messageCount" => state.message_count,
      "isStreaming" => false,
      "steeringMode" => "steer",
      "followUpMode" => "follow_up"
    })

    state
  end

  defp handle_command("get_available_models", %{"id" => id}, state) do
    respond(state, id, "get_available_models", %{"models" => models()})
    state
  end

  defp handle_command(
         "set_model",
         %{"id" => id, "provider" => provider, "modelId" => model_id},
         state
       ) do
    if model_id == "missing" do
      respond(state, id, "set_model", nil, false, "model not found")
      state
    else
      name =
        Enum.find_value(models(), &(&1["id"] == model_id and &1["name"])) || "Model #{model_id}"

      model = %{"provider" => provider, "id" => model_id, "name" => name}
      respond(state, id, "set_model", model)
      %{state | model: model}
    end
  end

  defp handle_command("steer", %{"id" => id, "message" => message}, state) do
    respond(state, id, "steer", %{"disposition" => "steered"})
    emit(state.writer, %{"type" => "steer_ack", "message" => message})
    state
  end

  defp handle_command("follow_up", %{"id" => id, "message" => message}, state) do
    respond(state, id, "follow_up", %{"disposition" => "queued"})
    emit(state.writer, %{"type" => "follow_up_ack", "message" => message})
    state
  end

  defp handle_command("abort", %{"id" => id}, state) do
    respond(state, id, "abort")

    emit(state.writer, %{
      "type" => "message_end",
      "message" => %{
        "role" => "assistant",
        "content" => [],
        "stopReason" => "aborted",
        "errorMessage" => nil
      }
    })

    emit(state.writer, %{"type" => "agent_settled", "aborted" => true})
    state
  end

  defp handle_command("clear_queue", %{"id" => id}, state) do
    respond(state, id, "clear_queue", [])
    state
  end

  defp handle_command(type, %{"id" => id}, state) do
    respond(state, id, type, nil, false, "unknown command #{type}")
    state
  end

  defp run_prompt("crash" <> _, _writer, _delay) do
    System.halt(1)
  end

  defp run_prompt("slow:" <> rest, writer, _delay) do
    [delay_text, text] = String.split(rest, ":", parts: 2)
    delay = parse_int(delay_text, 500)
    text = text || ""
    {first, second} = split_half(text)
    emit_delta(writer, first)
    Process.sleep(delay)
    emit_delta(writer, second)
    emit_message_end(writer, text, "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("streamonly:" <> rest, writer, _delay) do
    [delay_text, text] = String.split(rest, ":", parts: 2)
    delay = parse_int(delay_text, 500)
    text = text || ""
    {first, second} = split_half(text)
    emit_delta(writer, first)
    Process.sleep(delay)
    emit_delta(writer, second)
    # No text-bearing message_end: Chat must fall back to its buffer.
    emit_message_end(writer, "", "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("toolonlyretry", writer, delay) do
    emit(writer, %{
      "type" => "tool_execution_start",
      "toolName" => "bash",
      "args" => %{"command" => "echo hi"}
    })

    Process.sleep(delay)
    emit_message_end(writer, "", "stop", nil)
    # Pause so a failed "Done." edit at message_end can be observed (and
    # un-failed) before agent_settled retries finalization.
    Process.sleep(500)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("tool", writer, delay) do
    emit(writer, %{
      "type" => "tool_execution_start",
      "toolName" => "bash",
      "args" => %{"command" => "echo hi"}
    })

    Process.sleep(delay)
    emit_delta(writer, "tool ")
    Process.sleep(delay)
    emit_delta(writer, "done")
    emit_message_end(writer, "tool done", "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("toolonly", writer, delay) do
    emit(writer, %{
      "type" => "tool_execution_start",
      "toolName" => "bash",
      "args" => %{"command" => "echo hi"}
    })

    Process.sleep(delay)
    emit_message_end(writer, "", "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("tooluse", writer, _delay) do
    emit(writer, %{
      "type" => "message_update",
      "assistantMessageEvent" => %{"type" => "thinking_delta", "delta" => "SECRET THINKING"}
    })

    emit_delta(writer, "intermediate ")
    emit_tooluse_end(writer)
    Process.sleep(20)
    emit(writer, %{"type" => "tool_execution_start", "toolName" => "bash"})
    emit_delta(writer, "final")
    emit_message_end(writer, "final", "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt("error", writer, _delay) do
    emit_message_end(writer, "", "error", "boom: fake failure")
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp run_prompt(message, writer, delay) do
    text = "Echo: " <> message
    {first, second} = split_half(text)
    emit_delta(writer, first)
    Process.sleep(delay)
    emit_delta(writer, second)
    emit_message_end(writer, text, "stop", nil)
    emit(writer, %{"type" => "agent_settled", "aborted" => false})
  end

  defp split_half(text) do
    size = String.length(text)
    half = div(size, 2)
    {String.slice(text, 0, half), String.slice(text, half, size)}
  end

  defp emit_delta(_writer, ""), do: :ok

  defp emit_delta(writer, delta) do
    emit(writer, %{
      "type" => "message_update",
      "assistantMessageEvent" => %{"type" => "text_delta", "delta" => delta},
      "message" => %{
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => delta}]
      }
    })
  end

  defp emit_tooluse_end(writer) do
    emit(writer, %{
      "type" => "message_end",
      "message" => %{
        "role" => "assistant",
        "content" => [
          %{"type" => "thinking", "thinking" => "SECRET THINKING"},
          %{"type" => "text", "text" => "intermediate "},
          %{"type" => "toolCall", "name" => "bash"}
        ],
        "stopReason" => "toolUse",
        "errorMessage" => nil
      }
    })
  end

  defp emit_message_end(writer, text, stop_reason, error_message) do
    message = %{
      "role" => "assistant",
      "content" => if(text == "", do: [], else: [%{"type" => "text", "text" => text}]),
      "stopReason" => stop_reason,
      "errorMessage" => error_message
    }

    emit(writer, %{"type" => "message_end", "message" => message})
  end

  defp respond(state, id, command, data \\ nil, success \\ true, error \\ nil) do
    base = %{"id" => id, "type" => "response", "command" => command, "success" => success}

    object =
      cond do
        not success -> Map.put(base, "error", error)
        is_nil(data) -> base
        true -> Map.put(base, "data", data)
      end

    emit(state.writer, object)
  end

  defp emit(writer, object), do: send(writer, {:out, object})

  defp log_command(%{log: nil}, _command), do: :ok

  defp log_command(%{log: path}, command) do
    images = command["images"] || []

    entry =
      command
      |> Map.put("cwd", File.cwd!())
      |> Map.put("image_count", if(is_list(images), do: length(images), else: 0))

    File.write!(path, encode(entry) <> "\n", [:append])
    :ok
  end

  defp encode(term) do
    term
    |> normalize()
    |> :json.encode()
    |> IO.iodata_to_binary()
  end

  defp normalize(nil), do: :null

  defp normalize(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), normalize(v)} end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(value), do: value
end

FakePi.main()
