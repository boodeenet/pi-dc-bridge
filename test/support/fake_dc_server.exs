#!/usr/bin/env elixir

# Fake deltachat-rpc-server for tests.
#
# Speaks LF/CR-stripped JSON-RPC on stdin/stdout and mimics the subset of the
# real API the bridge uses (including the zero-argument get_next_event long
# poll). Test control:
#
#   FAKE_DC_LOG           append each request as one JSON line
#   FAKE_DC_PRELOAD       JSON file with messages/contacts/chats/chat_contacts/config
#   FAKE_DC_INCOMING_DIR  directory polled for new event files
#   FAKE_DC_FAIL_METHODS  comma-separated methods that return an RPC error
#   FAKE_DC_DELAY_METHODS comma-separated methods delayed before handling
#   FAKE_DC_DELAY_MS      delay in ms for FAKE_DC_DELAY_METHODS
#   FAKE_DC_FAIL_FILE     file whose contents (comma-separated) replace
#                         FAKE_DC_FAIL_METHODS on each request

defmodule FakeDcServer do
  def main do
    :io.setopts(:standard_io, encoding: :latin1)
    Process.flag(:trap_exit, true)
    parent = self()
    spawn_link(fn -> stdin_loop(parent) end)

    preload = load_preload()

    state = %{
      next_account: 1,
      next_msg: 100,
      next_contact: nil,
      next_chat: nil,
      accounts: Map.new(preload["accounts"] || [], fn a -> {a["id"], a} end),
      messages: map_by_id(preload["messages"] || []),
      contacts: map_by_id(preload["contacts"] || []),
      chats: map_by_id(preload["chats"] || []),
      chat_contacts: Map.new(preload["chat_contacts"] || %{}, fn {k, v} -> {to_int(k), v} end),
      config: preload["config"] || %{},
      transports: preload["transports"] || %{},
      events: :queue.new(),
      poll_id: nil,
      log: System.get_env("FAKE_DC_LOG"),
      incoming_dir: System.get_env("FAKE_DC_INCOMING_DIR"),
      fail_methods:
        (System.get_env("FAKE_DC_FAIL_METHODS") || "")
        |> String.split(",", trim: true)
        |> MapSet.new(),
      delay_methods:
        (System.get_env("FAKE_DC_DELAY_METHODS") || "")
        |> String.split(",", trim: true)
        |> MapSet.new(),
      delay_ms: parse_delay(System.get_env("FAKE_DC_DELAY_MS")),
      fail_file: System.get_env("FAKE_DC_FAIL_FILE")
    }

    # Start with account id tracking if preload specifies one.
    next_account =
      case preload["next_account"] do
        n when is_integer(n) -> n
        _ -> max_next_account(state.accounts)
      end

    state = %{state | next_account: next_account}

    next_contact =
      case preload["next_contact"] do
        n when is_integer(n) -> n
        _ -> max_next_id(state.contacts, 10)
      end

    next_chat =
      case preload["next_chat"] do
        n when is_integer(n) -> n
        _ -> max_next_id(state.chats, 1000)
      end

    state = %{state | next_contact: next_contact, next_chat: next_chat}

    if is_binary(state.incoming_dir) do
      File.mkdir_p!(state.incoming_dir)
      Process.send_after(self(), :poll_dir, 30)
    end

    loop(state)
  end

  defp current_fail_methods(state) do
    case state.fail_file do
      path when is_binary(path) ->
        case File.read(path) do
          {:ok, contents} -> contents |> String.split(",", trim: true) |> MapSet.new()
          _ -> state.fail_methods
        end

      _ ->
        state.fail_methods
    end
  end

  defp parse_delay(nil), do: 0

  defp parse_delay(value) do
    case Integer.parse(value) do
      {n, _} when n > 0 -> n
      _ -> 0
    end
  end

  defp load_preload do
    case System.get_env("FAKE_DC_PRELOAD") do
      nil ->
        %{}

      path ->
        case File.read(path) do
          {:ok, binary} -> :json.decode(binary)
          _ -> %{}
        end
    end
  end

  defp map_by_id(list) do
    Map.new(list, fn item -> {item["id"], item} end)
  end

  defp max_next_account(accounts) do
    case Map.keys(accounts) do
      [] -> 1
      ids -> Enum.max(ids) + 1
    end
  end

  defp max_next_id(map, default) do
    case Map.keys(map) do
      [] -> default
      ids -> max(Enum.max(ids) + 1, default)
    end
  end

  defp to_int(value) when is_integer(value), do: value
  defp to_int(value) when is_binary(value), do: elem(Integer.parse(value), 0)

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

      :poll_dir ->
        state = ingest_incoming(state)
        state = flush_poll(state)
        Process.send_after(self(), :poll_dir, 30)
        loop(state)

      _other ->
        loop(state)
    end
  end

  defp handle_line("", state), do: state

  defp handle_line(line, state) do
    request =
      try do
        :json.decode(line)
      rescue
        _ -> nil
      end

    case request do
      %{"method" => method} = req ->
        log_request(state, method, req["params"] || [])

        if state.delay_ms > 0 and MapSet.member?(state.delay_methods, method) do
          Process.sleep(state.delay_ms)
        end

        fail_methods = current_fail_methods(state)

        if MapSet.member?(fail_methods, method) do
          reply(req["id"], :error, %{"code" => -32000, "message" => "fake failure"})
          state
        else
          handle_method(method, req["params"] || [], req["id"], state)
        end

      _ ->
        state
    end
  end

  defp handle_method("add_account", _params, id, state) do
    account_id = state.next_account

    state = %{
      state
      | next_account: account_id + 1,
        accounts: Map.put(state.accounts, account_id, %{"id" => account_id})
    }

    reply(id, :result, account_id)
    state
  end

  defp handle_method("remove_account", [account_id], id, state) do
    reply(id, :result, nil)
    %{state | accounts: Map.delete(state.accounts, account_id)}
  end

  defp handle_method("get_account_info", [account_id], id, state) do
    cond do
      Map.has_key?(state.accounts, account_id) or account_id > 0 ->
        reply(id, :result, %{"id" => account_id, "kind" => "Configured"})

      true ->
        reply(id, :error, %{"code" => -1, "message" => "no account #{account_id}"})
    end

    state
  end

  defp handle_method("add_or_update_transport", [_account_id, _param], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("import_backup", [_account_id, _path, _passphrase], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("select_account", [_account_id], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("start_io", [_account_id], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("stop_io", [_account_id], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("get_next_event", _params, id, state) do
    case :queue.out(state.events) do
      {{:value, event}, rest} ->
        reply(id, :result, event)
        %{state | events: rest}

      {:empty, _} ->
        %{state | poll_id: id}
    end
  end

  defp handle_method("get_message", [account_id, msg_id], id, state) do
    case Map.get(state.messages, msg_id) do
      nil ->
        reply(id, :error, %{
          "code" => -1,
          "message" => "Message Msg##{msg_id} does not exist for account #{account_id}"
        })

      message ->
        reply(id, :result, message)
    end

    state
  end

  defp handle_method("get_contact", [_account_id, contact_id], id, state) do
    contact =
      Map.get(state.contacts, contact_id) ||
        %{
          "id" => contact_id,
          "address" => "contact#{contact_id}@example.org",
          "name" => "Contact #{contact_id}",
          "displayName" => "Contact #{contact_id}",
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

    reply(id, :result, contact)
    state
  end

  defp handle_method("get_basic_chat_info", [_account_id, chat_id], id, state) do
    chat =
      Map.get(state.chats, chat_id) ||
        %{
          "id" => chat_id,
          "name" => "Chat #{chat_id}",
          "chatType" => "Single",
          "archived" => false,
          "color" => "#000000",
          "isContactRequest" => false,
          "isDeviceChat" => false,
          "isEncrypted" => true,
          "isMuted" => false,
          "isSelfTalk" => false,
          "isUnpromoted" => false,
          "pinned" => false
        }

    reply(id, :result, chat)
    state
  end

  defp handle_method("get_chat_contacts", [_account_id, chat_id], id, state) do
    contacts = Map.get(state.chat_contacts, chat_id) || [1, 42]
    reply(id, :result, contacts)
    state
  end

  defp handle_method("lookup_contact_id_by_addr", [_account_id, addr], id, state) do
    found =
      Enum.find_value(state.contacts, fn {contact_id, contact} ->
        if String.downcase(contact["address"] || "") == String.downcase(addr), do: contact_id
      end)

    reply(id, :result, found)
    state
  end

  defp handle_method("create_contact", [_account_id, email, name], id, state) do
    existing =
      Enum.find_value(state.contacts, fn {contact_id, contact} ->
        if String.downcase(contact["address"] || "") == String.downcase(email), do: contact_id
      end)

    case existing do
      contact_id when is_integer(contact_id) ->
        reply(id, :result, contact_id)
        state

      _ ->
        contact_id = state.next_contact
        contact_name = if is_binary(name), do: name, else: ""

        contact = %{
          "id" => contact_id,
          "address" => email,
          "name" => contact_name,
          "displayName" => contact_name,
          "isKeyContact" => false
        }

        state = %{
          state
          | next_contact: contact_id + 1,
            contacts: Map.put(state.contacts, contact_id, contact)
        }

        reply(id, :result, contact_id)
        state
    end
  end

  defp handle_method("get_chat_id_by_contact_id", [_account_id, contact_id], id, state) do
    found =
      Enum.find_value(state.chat_contacts, fn {chat_id, contacts} ->
        if contact_id in contacts, do: chat_id
      end)

    reply(id, :result, found)
    state
  end

  defp handle_method("get_chat_securejoin_qr_code", [_account_id, nil], id, state) do
    reply(id, :result, state.config["contact_qr"] || "delta://join/account")
    state
  end

  # JSON null decodes to :null in the fake, so match it as the nil chat id too.
  defp handle_method("get_chat_securejoin_qr_code", [_account_id, :null], id, state) do
    reply(id, :result, state.config["contact_qr"] || "delta://join/account")
    state
  end

  defp handle_method("get_chat_securejoin_qr_code", [_account_id, chat_id], id, state) do
    reply(id, :result, "delta://join/#{chat_id}")
    state
  end

  defp handle_method("create_group_chat", [_account_id, name, _protected], id, state) do
    chat_id = state.next_chat || 1000

    chat = %{
      "id" => chat_id,
      "name" => name,
      "chatType" => "Group",
      "archived" => false,
      "color" => "#000000",
      "isContactRequest" => false,
      "isDeviceChat" => false,
      "isEncrypted" => true,
      "isMuted" => false,
      "isSelfTalk" => false,
      "isUnpromoted" => true,
      "pinned" => false
    }

    state = %{
      state
      | next_chat: chat_id + 1,
        chats: Map.put(state.chats, chat_id, chat),
        chat_contacts: Map.put(state.chat_contacts, chat_id, [1])
    }

    reply(id, :result, chat_id)
    state
  end

  defp handle_method("add_contact_to_chat", [_account_id, chat_id, contact_id], id, state) do
    existing = Map.get(state.chat_contacts, chat_id, [1])
    updated = if contact_id in existing, do: existing, else: existing ++ [contact_id]
    state = %{state | chat_contacts: Map.put(state.chat_contacts, chat_id, updated)}
    reply(id, :result, nil)
    state
  end

  defp handle_method("delete_chat", [_account_id, chat_id], id, state) do
    state = %{
      state
      | chats: Map.delete(state.chats, chat_id),
        chat_contacts: Map.delete(state.chat_contacts, chat_id)
    }

    reply(id, :result, nil)
    state
  end

  defp handle_method("create_chat_by_contact_id", [_account_id, contact_id], id, state) do
    chat_id = 1000 + contact_id
    state = %{state | chat_contacts: Map.put(state.chat_contacts, chat_id, [1, contact_id])}
    reply(id, :result, chat_id)
    state
  end

  defp handle_method("download_full_message", [_account_id, msg_id], id, state) do
    if Map.has_key?(state.messages, msg_id) do
      reply(id, :result, nil)
    else
      reply(id, :error, %{"code" => -1, "message" => "Message Msg##{msg_id} does not exist"})
    end

    state
  end

  defp handle_method("save_msg_file", [_account_id, msg_id, path], id, state) do
    case Map.get(state.messages, msg_id) do
      nil ->
        reply(id, :error, %{"code" => -1, "message" => "Message Msg##{msg_id} does not exist"})
        state

      message ->
        cond do
          File.exists?(path) ->
            reply(id, :error, %{
              "code" => -1,
              "message" => "file already exists: #{path}"
            })

            state

          true ->
            content = file_content(message)
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, content)
            reply(id, :result, nil)
            state
        end
    end
  end

  defp handle_method(
         "get_message_ids",
         [_account_id, chat_id, _info_only, _add_daymarker],
         id,
         state
       ) do
    ids =
      state.messages
      |> Map.values()
      |> Enum.filter(&(&1["chatId"] == chat_id))
      |> Enum.map(& &1["id"])
      |> Enum.sort()

    reply(id, :result, ids)
    state
  end

  defp handle_method("send_msg", [_account_id, chat_id, data], id, state) do
    msg_id = state.next_msg
    text = (is_map(data) && data["text"]) || ""
    message = %{"id" => msg_id, "text" => text, "chatId" => chat_id, "fromId" => 1}

    message =
      if is_map(data) do
        message
        |> put_if_present(data, "file")
        |> put_if_present(data, "filename")
        |> put_if_present(data, "fileMime")
      else
        message
      end

    chats =
      case Map.get(state.chats, chat_id) do
        %{} = chat -> Map.put(state.chats, chat_id, Map.put(chat, "isUnpromoted", false))
        _ -> state.chats
      end

    state = %{
      state
      | next_msg: msg_id + 1,
        messages: Map.put(state.messages, msg_id, message),
        chats: chats
    }

    reply(id, :result, msg_id)
    state
  end

  defp handle_method("send_edit_request", [_account_id, msg_id, new_text], id, state) do
    if Map.has_key?(state.messages, msg_id) do
      message = Map.put(state.messages[msg_id], "text", new_text)
      state = %{state | messages: Map.put(state.messages, msg_id, message)}
      reply(id, :result, nil)
      state
    else
      reply(id, :error, %{"code" => -1, "message" => "Message Msg##{msg_id} does not exist"})
      state
    end
  end

  defp handle_method("markseen_msgs", [_account_id, _ids], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("add_transport_from_qr", [_account_id, _qr], id, state) do
    reply(id, :result, nil)
    state
  end

  defp handle_method("get_config", [_account_id, key], id, state) do
    reply(id, :result, Map.get(state.config, key))
    state
  end

  defp handle_method("list_transports", [account_id], id, state) do
    transports =
      Map.get(state.transports, account_id) ||
        Map.get(state.transports, to_string(account_id)) ||
        []

    reply(id, :result, transports)
    state
  end

  defp handle_method(method, _params, id, state) do
    reply(id, :error, %{"code" => -32601, "message" => "Method not found: #{method}"})
    state
  end

  defp file_content(message) do
    cond do
      is_binary(message["fileContentBase64"]) ->
        case Base.decode64(message["fileContentBase64"]) do
          {:ok, binary} -> binary
          _ -> ""
        end

      is_binary(message["fileContent"]) ->
        message["fileContent"]

      true ->
        ""
    end
  end

  defp put_if_present(map, source, key) do
    case source[key] do
      nil -> map
      value -> Map.put(map, key, value)
    end
  end

  defp ingest_incoming(state) do
    dir = state.incoming_dir

    if is_binary(dir) and File.dir?(dir) do
      dir
      |> File.ls!()
      # Only ingest complete `.json` files. Writers publish atomically via a
      # sibling `.tmp` file + rename (see TestHelpers.write_incoming/2), so a
      # `.tmp` file is still being written and must be ignored — reading and
      # deleting it here races the rename and can lose/crash ingestion.
      |> Enum.filter(&(String.ends_with?(&1, ".json") and not String.ends_with?(&1, ".tmp")))
      |> Enum.sort()
      |> Enum.reduce(state, fn name, acc ->
        path = Path.join(dir, name)

        case File.read(path) do
          {:ok, binary} ->
            File.rm(path)
            apply_control(acc, binary)

          _ ->
            acc
        end
      end)
    else
      state
    end
  end

  defp apply_control(state, binary) do
    payload = :json.decode(binary)

    state =
      state
      |> add_messages(payload["messages"])
      |> add_contacts(payload["contacts"])
      |> add_chats(payload["chats"])
      |> add_chat_contacts(payload["chat_contacts"])

    case payload["event"] do
      event when is_map(event) ->
        context_id = payload["contextId"] || 1
        enqueue_event(state, %{"contextId" => context_id, "event" => event})

      _ ->
        state
    end
  end

  defp add_messages(state, nil), do: state

  defp add_messages(state, messages) do
    Enum.reduce(messages, state, fn message, acc ->
      %{acc | messages: Map.put(acc.messages, message["id"], message)}
    end)
  end

  defp add_contacts(state, nil), do: state

  defp add_contacts(state, contacts) do
    Enum.reduce(contacts, state, fn contact, acc ->
      %{acc | contacts: Map.put(acc.contacts, contact["id"], contact)}
    end)
  end

  defp add_chats(state, nil), do: state

  defp add_chats(state, chats) do
    Enum.reduce(chats, state, fn chat, acc ->
      %{acc | chats: Map.put(acc.chats, chat["id"], chat)}
    end)
  end

  defp add_chat_contacts(state, nil), do: state

  defp add_chat_contacts(state, map) do
    Enum.reduce(map, state, fn {chat_id, contacts}, acc ->
      %{acc | chat_contacts: Map.put(acc.chat_contacts, to_int(chat_id), contacts)}
    end)
  end

  defp enqueue_event(state, event) do
    %{state | events: :queue.in(event, state.events)}
  end

  defp flush_poll(%{poll_id: nil} = state), do: state

  defp flush_poll(state) do
    case :queue.out(state.events) do
      {{:value, event}, rest} ->
        reply(state.poll_id, :result, event)
        %{state | events: rest, poll_id: nil}

      {:empty, _} ->
        state
    end
  end

  defp log_request(%{log: nil}, _method, _params), do: :ok

  defp log_request(%{log: path}, method, params) do
    line = encode(%{"method" => method, "params" => params})

    File.write!(path, line <> "\n", [:append])
    :ok
  end

  defp reply(id, :result, result) do
    write(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
  end

  defp reply(id, :error, error) do
    write(%{"jsonrpc" => "2.0", "id" => id, "error" => error})
  end

  defp write(object) do
    IO.binwrite(:stdio, encode(object) <> "\n")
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

FakeDcServer.main()
