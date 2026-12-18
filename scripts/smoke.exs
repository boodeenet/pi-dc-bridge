#!/usr/bin/env elixir

# Real-binary smoke test: drives deltachat-rpc-server and `pi --mode rpc`
# through the same client modules the bridge uses.
#
# Usage (from the project root):
#
#   SMOKE_CHAT_ID=42 DC_ADDR=... DC_PASSWORD=... \
#     DC_ALLOWLIST=... mix run scripts/smoke.exs
#
# Optional:
#   SMOKE_PROMPT="Reply with PONG"   prompt sent to pi
#   SMOKE_TIMEOUT_MS=60000
#
# It starts the real DC JSON-RPC server using the configured account, asks the
# real pi RPC process for a reply, sends that reply through the real Delta Chat
# account to SMOKE_CHAT_ID, then reads the message back to verify it landed.

defmodule Smoke do
  alias PiDcBridge.{Config, DCClient, PiClient}

  def main do
    cfg = Config.load!(argv: System.argv(), env: System.get_env())

    chat_id =
      case Integer.parse(System.get_env("SMOKE_CHAT_ID") || "") do
        {id, ""} -> id
        _ -> raise "SMOKE_CHAT_ID must be an integer chat id"
      end

    prompt = System.get_env("SMOKE_PROMPT") || "Reply with exactly: PONG"
    timeout = parse_int(System.get_env("SMOKE_TIMEOUT_MS"), 60_000)

    IO.puts("smoke: starting real deltachat-rpc-server")
    {:ok, dc} = DCClient.start_link(config: cfg, name: nil)
    account_id = DCClient.account_id(dc)
    IO.puts("smoke: deltachat account_id=#{account_id}")

    IO.puts("smoke: starting real pi --mode rpc in #{cfg.default_cwd}")

    {:ok, pi} =
      PiClient.start_link(
        bin: cfg.pi_bin,
        args: cfg.pi_args,
        cwd: cfg.default_cwd,
        owner: self()
      )

    :ok = PiClient.prompt(pi, prompt)
    reply = collect_reply(deadline(timeout), nil, "")
    reply = String.trim(reply || "")

    if reply == "" do
      raise "smoke: pi produced no reply"
    end

    IO.puts("smoke: pi replied #{inspect(String.slice(reply, 0, 120))}")

    {:ok, msg_id} = DCClient.send_message(dc, account_id, chat_id, reply)
    IO.puts("smoke: sent message_id=#{msg_id} to chat_id=#{chat_id}")

    {:ok, message} = DCClient.get_message(dc, account_id, msg_id)

    if message["text"] != reply do
      raise "smoke: message text mismatch after round trip"
    end

    IO.puts("SMOKE OK account_id=#{account_id} chat_id=#{chat_id} message_id=#{msg_id}")
    GenServer.stop(pi)
    GenServer.stop(dc)
  end

  defp deadline(timeout_ms), do: System.monotonic_time(:millisecond) + timeout_ms

  defp parse_int(nil, default), do: default

  defp parse_int(value, default) do
    case Integer.parse(value) do
      {n, _} -> n
      _ -> default
    end
  end

  defp collect_reply(deadline_ms, final_text, deltas) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      raise "smoke: timed out waiting for pi agent_settled"
    end

    receive do
      {:pi_event, %{"type" => "agent_settled"}} ->
        final_text || deltas

      {:pi_event, %{"type" => "message_end"} = event} ->
        text = PiClient.event_final_text(event)
        collect_reply(deadline_ms, text || final_text, deltas)

      {:pi_event, event} ->
        delta = PiClient.event_text_delta(event) || (PiClient.event_tool_name(event) && "")
        collect_reply(deadline_ms, final_text, deltas <> (delta || ""))

      {:pi_error, command, error} ->
        raise "smoke: pi #{command} failed: #{error}"

      {:pi_exit, status} ->
        raise "smoke: pi exited with status #{status}"

      _other ->
        collect_reply(deadline_ms, final_text, deltas)
    after
      remaining ->
        raise "smoke: timed out waiting for pi"
    end
  end
end

Smoke.main()
