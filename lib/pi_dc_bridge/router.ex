defmodule PiDcBridge.Router do
  @moduledoc """
  Routes incoming Delta Chat events to per-chat processes.

  One chat process exists per chat id. Chat processes live under a
  `DynamicSupervisor` and are registered by chat id.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Attachment, Chat, Config, DCClient, Inbox, Session}

  @session_prefix_regex ~r/\A@([A-Za-z0-9._-]{1,32})\s+(\S.*)\z/s

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    dc = Keyword.get(opts, :dc, DCClient)
    registry = Keyword.get(opts, :registry, PiDcBridge.ChatRegistry)
    supervisor = Keyword.get(opts, :supervisor, PiDcBridge.ChatSupervisor)
    inbox = Keyword.get(opts, :inbox, Inbox)

    state = %{
      config: config,
      dc: dc,
      registry: registry,
      supervisor: supervisor,
      inbox: inbox,
      dc_pid: resolve_pid(dc),
      dc_monitor_ref: nil
    }

    state = subscribe(state)

    state =
      if state.dc_pid do
        maybe_monitor(state, state.dc_pid)
      else
        Process.send_after(self(), :resubscribe, 200)
        state
      end

    {:ok, state}
  end

  @impl true
  def handle_info({:dc_event, %{"event" => %{"kind" => "IncomingMsg"} = event} = envelope}, state) do
    account_id =
      case envelope["contextId"] do
        id when is_integer(id) -> id
        _ -> DCClient.account_id(state.dc)
      end

    chat_id = event["chatId"]
    msg_id = event["msgId"]

    if is_integer(account_id) do
      handle_incoming(state, account_id, chat_id, msg_id)
    else
      Logger.warning(
        "skipping incoming message chat_id=#{inspect(chat_id)} msg_id=#{inspect(msg_id)}: unavailable account_id=#{inspect(account_id)}"
      )
    end

    {:noreply, state}
  end

  def handle_info({:dc_event, %{"event" => %{"kind" => "Error", "msg" => msg}}}, state) do
    Logger.warning("deltachat error event: #{msg}")
    {:noreply, state}
  end

  def handle_info({:dc_event, _event}, state), do: {:noreply, state}

  def handle_info(:resubscribe, state) do
    pid = resolve_pid(state.dc)
    previous_pid = state.dc_pid
    state = %{state | dc_pid: pid}
    state = subscribe(state)

    state =
      cond do
        is_nil(pid) ->
          Process.send_after(self(), :resubscribe, 500)

          if state.dc_monitor_ref,
            do: Process.demonitor(state.dc_monitor_ref, [:flush])

          %{state | dc_monitor_ref: nil}

        pid == previous_pid and state.dc_monitor_ref != nil ->
          state

        true ->
          maybe_monitor(state, pid)
      end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    if state.dc_pid == pid or state.dc_monitor_ref == ref do
      Process.send_after(self(), :resubscribe, 100)
      {:noreply, %{state | dc_pid: nil, dc_monitor_ref: nil}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp subscribe(state) do
    pid = resolve_pid(state.dc) || state.dc_pid

    if pid do
      DCClient.subscribe_async(pid, self())
      %{state | dc_pid: pid}
    else
      # Still try by configured name/pid; cast is a no-op if unavailable and
      # :resubscribe will retry when the DC process appears.
      DCClient.subscribe_async(state.dc, self())
      state
    end
  end

  defp maybe_monitor(%{dc_monitor_ref: ref, dc_pid: pid} = state, pid) when not is_nil(ref) do
    state
  end

  defp maybe_monitor(state, pid) when is_pid(pid) do
    if state.dc_monitor_ref do
      Process.demonitor(state.dc_monitor_ref, [:flush])
    end

    %{state | dc_pid: pid, dc_monitor_ref: Process.monitor(pid)}
  end

  defp maybe_monitor(state, _pid), do: state

  defp handle_incoming(state, account_id, chat_id, msg_id) do
    case DCClient.get_message(state.dc, account_id, msg_id) do
      {:ok, message} ->
        process_message(state, account_id, chat_id, message)

      {:error, reason} ->
        Logger.warning(
          "could not fetch incoming message chat_id=#{chat_id} msg_id=#{msg_id}: #{inspect(reason)}"
        )
    end
  end

  defp process_message(state, account_id, chat_id, message) do
    text = message["text"] || ""
    is_info = message["isInfo"] == true
    has_attachment = Attachment.attachment?(message)

    if is_info or (String.trim(text) == "" and not has_attachment) do
      :ok
    else
      address = sender_address(state, account_id, message)

      allowed =
        Config.allowlisted?(state.config, address) or
          Config.allowlisted_chat_id?(state.config, chat_id)

      if allowed do
        DCClient.markseen(state.dc, account_id, [message["id"]])

        if Config.external_chat?(state.config, chat_id, address) or
             Inbox.registered_external?(state.inbox, chat_id, address) do
          if has_attachment do
            case DCClient.send_message(
                   state.dc,
                   account_id,
                   chat_id,
                   "attachments are not supported in external chats"
                 ) do
              {:ok, _} ->
                :ok

              {:error, reason} ->
                Logger.warning(
                  "could not send external attachment feedback chat_id=#{chat_id}: #{inspect(reason)}"
                )
            end
          else
            route_external(state, account_id, chat_id, message, address)
          end
        else
          settings = Config.chat_settings(state.config, chat_id, address)

          case ensure_chat(state, account_id, chat_id, settings) do
            {:ok, pid} ->
              send(pid, {:incoming_message, Map.put(message, "chatId", chat_id)})

            {:error, reason} ->
              Logger.error("could not start chat process chat_id=#{chat_id}: #{inspect(reason)}")
          end
        end
      else
        Logger.info("ignoring message from non-allowlisted sender in chat_id=#{chat_id}")
      end
    end
  end

  defp route_external(state, account_id, chat_id, message, address) do
    active = active_sessions(state, chat_id, address)
    text = String.trim_trailing(message["text"] || "")

    cond do
      text == "/sessions" ->
        send_external_notice(
          state,
          account_id,
          chat_id,
          "Active sessions: " <> session_list(active)
        )

      true ->
        route_external_text(state, account_id, chat_id, message, address, active, text)
    end
  end

  defp route_external_text(state, account_id, chat_id, message, address, active, text) do
    case Regex.run(@session_prefix_regex, text) do
      [_, name, body] ->
        candidate = String.downcase(name)

        if candidate in active do
          push_external(state, chat_id, message, address, candidate, String.trim_leading(body))
        else
          send_external_notice(
            state,
            account_id,
            chat_id,
            unknown_session_text(candidate, active)
          )
        end

      _no_prefix_match ->
        route_external_unprefixed(state, account_id, chat_id, message, address, active, text)
    end
  end

  defp route_external_unprefixed(state, account_id, chat_id, message, address, active, text) do
    cond do
      String.starts_with?(text, "@") ->
        token = text |> String.split(~r/\s+/, parts: 2) |> List.first()
        candidate = token |> String.replace_prefix("@", "") |> String.downcase()

        cond do
          candidate == "" ->
            send_external_notice(state, account_id, chat_id, "Usage: @<session> <text>")

          Session.valid?(candidate) and candidate in active ->
            send_external_notice(state, account_id, chat_id, "Usage: @<session> <text>")

          true ->
            send_external_notice(
              state,
              account_id,
              chat_id,
              unknown_session_text(candidate, active)
            )
        end

      length(active) == 1 ->
        push_external(state, chat_id, message, address, List.first(active), text)

      active == [] ->
        send_external_notice(
          state,
          account_id,
          chat_id,
          "No active sessions. Prefix messages with @<session> <text> or send /sessions."
        )

      true ->
        send_external_notice(
          state,
          account_id,
          chat_id,
          "Multiple active sessions: #{Enum.join(active, ", ")}. Prefix messages with @<session> <text>."
        )
    end
  end

  defp active_sessions(state, chat_id, address) do
    sessions =
      try do
        Inbox.active_sessions(state.inbox, chat_id, address)
      catch
        _kind, _reason -> []
      end

    # Static config is only a fallback: `default` is synthesised when no
    # runtime session is registered for this chat/address. Once any runtime
    # session exists, only those sessions are active.
    sessions =
      if sessions == [] and Config.external_chat?(state.config, chat_id, address) do
        [Session.default()]
      else
        sessions
      end

    sessions |> Enum.uniq() |> Enum.sort()
  end

  defp session_list([]), do: "none"
  defp session_list(sessions), do: Enum.join(sessions, ", ")

  defp unknown_session_text(candidate, active) do
    "Unknown session \"#{candidate}\". Active sessions: #{session_list(active)}."
  end

  defp send_external_notice(state, account_id, chat_id, text) do
    try do
      case DCClient.send_message(state.dc, account_id, chat_id, text) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("could not send external notice chat_id=#{chat_id}: #{inspect(reason)}")
      end
    catch
      kind, reason ->
        Logger.warning(
          "could not send external notice chat_id=#{chat_id}: #{inspect({kind, reason})}"
        )
    end
  end

  defp push_external(state, chat_id, message, address, session, text) do
    entry = %{
      msg_id: message["id"],
      text: text,
      sender: address || ""
    }

    try do
      case Inbox.push(state.inbox, chat_id, entry, session) do
        {:ok, _stored} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "could not push message to external inbox chat_id=#{chat_id}: #{inspect(reason)}"
          )
      end
    catch
      kind, reason ->
        Logger.warning(
          "could not push message to external inbox chat_id=#{chat_id}: #{inspect({kind, reason})}"
        )
    end
  end

  defp sender_address(state, account_id, message) do
    case get_in(message, ["sender", "address"]) do
      address when is_binary(address) and address != "" ->
        String.downcase(String.trim(address))

      _ ->
        from_id = message["fromId"]

        if is_integer(from_id) do
          case DCClient.get_contact(state.dc, account_id, from_id) do
            {:ok, %{"address" => address}} when is_binary(address) ->
              String.downcase(String.trim(address))

            _ ->
              nil
          end
        else
          nil
        end
    end
  end

  defp ensure_chat(state, account_id, chat_id, settings) do
    key = {:chat, chat_id}

    case Registry.lookup(state.registry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        opts = [
          chat_id: chat_id,
          account_id: account_id,
          config: state.config,
          dc: state.dc,
          registry: state.registry,
          settings: settings
        ]

        case DynamicSupervisor.start_child(state.supervisor, {Chat, opts}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp resolve_pid(pid) when is_pid(pid), do: pid
  defp resolve_pid(name) when is_atom(name), do: Process.whereis(name)
  defp resolve_pid(_), do: nil
end
