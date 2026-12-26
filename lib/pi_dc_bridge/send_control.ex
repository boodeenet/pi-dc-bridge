defmodule PiDcBridge.SendControl do
  @moduledoc """
  Local outbound send control path.

  A tiny HTTP server bound to loopback by default. It reuses the running
  Delta Chat connection through `DCClient`, validates the target against the
  allowlist, and never accepts arbitrary recipients.
  """

  use GenServer
  require Logger

  alias PiDcBridge.{Config, DCClient, Inbox, Json, ProvisionedGroups, Telemetry}

  @max_request_bytes 64 * 1024
  @max_drain_bytes 1024 * 1024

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
    dc = Keyword.get(opts, :dc, DCClient)
    inbox = Keyword.get(opts, :inbox, Inbox)
    # No tracker by default (tests may omit it); production wiring in
    # Application passes ProvisionedGroups explicitly. A non-nil but
    # unreachable tracker is surfaced by track_group/2 instead of
    # silently leaking an untracked group.
    provisioned_groups = Keyword.get(opts, :provisioned_groups)

    state = %{
      config: config,
      dc: dc,
      inbox: inbox,
      provisioned_groups: provisioned_groups,
      lsock: nil,
      port: nil
    }

    if config.send_control_port <= 0 do
      {:ok, state}
    else
      case listen(config) do
        {:ok, lsock, port} ->
          maybe_warn_no_token_non_loopback(config, port)
          spawn_link(fn -> accept_loop(lsock, dc, config, inbox, provisioned_groups) end)
          {:ok, %{state | lsock: lsock, port: port}}

        {:error, reason} ->
          {:stop, {:send_control_listen_failed, reason}}
      end
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  def terminate(_reason, state) do
    if state.lsock do
      try do
        :gen_tcp.close(state.lsock)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  # Listener ------------------------------------------------------------------

  defp listen(config) do
    with {:ok, ip} <- parse_bind(config.send_control_bind) do
      opts = [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: ip,
        backlog: 32
      ]

      case :gen_tcp.listen(config.send_control_port, opts) do
        {:ok, lsock} ->
          {:ok, port} = :inet.port(lsock)
          {:ok, lsock, port}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp parse_bind(bind) do
    case :inet.parse_address(String.to_charlist(bind)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> {:error, {:bad_bind_address, bind}}
    end
  end

  # A token-free control listener on a non-loopback address is reachable
  # by anyone who can reach the port; warn once at startup (authorization
  # behavior itself is unchanged).
  defp maybe_warn_no_token_non_loopback(config, port) when is_integer(port) and port > 0 do
    bind = Map.get(config, :send_control_bind, "127.0.0.1") || "127.0.0.1"
    token = Map.get(config, :send_control_token)

    if not Config.loopback_bind?(bind) and token_blank?(token) do
      Logger.warning(
        "send control listening on non-loopback address #{bind}:#{port} without a send_control_token; anyone who can reach it can use the control API"
      )
    end

    :ok
  end

  defp maybe_warn_no_token_non_loopback(_config, _port), do: :ok

  # Match authorize/2 exactly: only nil and "" mean unauthenticated, so a
  # whitespace-only (or otherwise non-empty) token in a manually built
  # config must not trigger a warning claiming there is no token.
  defp token_blank?(nil), do: true
  defp token_blank?(""), do: true
  defp token_blank?(_token), do: false

  defp accept_loop(lsock, dc, config, inbox, pg) do
    case :gen_tcp.accept(lsock) do
      {:ok, sock} ->
        spawn(fn -> handle_connection(sock, dc, config, inbox, pg) end)
        accept_loop(lsock, dc, config, inbox, pg)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(lsock, dc, config, inbox, pg)
    end
  end

  # HTTP ----------------------------------------------------------------------

  defp handle_connection(sock, dc, config, inbox, pg) do
    try do
      case read_request(sock) do
        {:ok, method, path, headers, body} ->
          {status, response} =
            with :ok <- validate_host(headers) do
              dispatch(method, path, headers, body, dc, config, inbox, pg)
            else
              {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
            end

          send_response(sock, status, response)

        {:error, status, message} ->
          send_response(sock, status, %{"ok" => false, "error" => message})
      end
    catch
      _kind, _reason ->
        try do
          send_response(sock, 500, %{"ok" => false, "error" => "internal error"})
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

  defp read_request(sock) do
    with {:ok, data} <- read_until_headers(sock, "") do
      [header_part, body_part] = String.split(data, "\r\n\r\n", parts: 2)
      [request_line | header_lines] = String.split(header_part, "\r\n")

      case String.split(request_line, " ", parts: 3) do
        [method, path, _version] ->
          headers = parse_headers(header_lines)

          with {:ok, content_length} <- parse_content_length(headers),
               {:ok, body} <- read_body(sock, body_part, content_length) do
            {:ok, method, path, headers, body}
          end

        _ ->
          {:error, 400, "malformed request line"}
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

  # Reject requests whose Host header is a DNS name other than localhost:
  # a browser page on another origin can otherwise reach a loopback
  # listener via DNS rebinding. IP literals and localhost names are accepted.
  defp validate_host(headers) do
    case headers["host"] do
      host when is_binary(host) ->
        if host_allowed?(host), do: :ok, else: {:error, 403, "host not allowed"}

      _ ->
        {:error, 400, "missing host header"}
    end
  end

  defp host_allowed?(host) do
    host = host |> String.trim() |> String.downcase()

    if Regex.match?(~r/[\x00-\x20\x7f]/, host) do
      false
    else
      hostname = host_name(host)
      hostname = String.trim_trailing(hostname, ".")

      hostname != "" and not String.starts_with?(hostname, ".") and
        (hostname == "localhost" or
           String.ends_with?(hostname, ".localhost") or
           ip_literal?(hostname))
    end
  end

  # Returns the host part of a Host header value, or "" when the value is
  # malformed (e.g. junk after a bracketed IPv6 address).
  defp host_name(host) do
    cond do
      String.starts_with?(host, "[") ->
        case String.split(host, "]", parts: 2) do
          [name, ""] -> name <> "]"
          [name, rest] -> if Regex.match?(~r/\A:\d+\z/, rest), do: name <> "]", else: ""
          _ -> ""
        end

      String.contains?(host, ":") ->
        case String.split(host, ":") do
          [name, port] -> if Regex.match?(~r/\A\d+\z/, port), do: name, else: ""
          # Bare IPv6 literal (multiple colons, no brackets).
          _parts -> host
        end

      true ->
        host
    end
  end

  defp ip_literal?(hostname) do
    trimmed = hostname |> String.trim_leading("[") |> String.trim_trailing("]")

    case :inet.parse_address(String.to_charlist(trimmed)) do
      {:ok, _ip} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp parse_headers(lines) do
    Enum.reduce(lines, %{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [key, value] ->
          Map.put(acc, key |> String.trim() |> String.downcase(), String.trim(value))

        _ ->
          acc
      end
    end)
  end

  defp parse_content_length(headers) do
    case Integer.parse(headers["content-length"] || "0") do
      {n, ""} when n >= 0 and n <= @max_request_bytes -> {:ok, n}
      {n, ""} when n > @max_request_bytes -> {:error, 413, "request too large"}
      _ -> {:error, 400, "invalid content-length"}
    end
  end

  defp read_body(_sock, body, length) when byte_size(body) >= length do
    {:ok, binary_part(body, 0, length)}
  end

  defp read_body(sock, body, length) do
    case :gen_tcp.recv(sock, length - byte_size(body), 5_000) do
      {:ok, data} -> read_body(sock, body <> data, length)
      {:error, _} -> {:error, 400, "incomplete body"}
    end
  end

  defp send_response(sock, status, body_map) do
    body = Json.encode!(body_map)
    reason = reason_phrase(status)

    response =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
        "content-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\n" <>
        "connection: close\r\n\r\n" <>
        body

    :gen_tcp.send(sock, response)
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(413), do: "Payload Too Large"
  defp reason_phrase(415), do: "Unsupported Media Type"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(_), do: "Error"

  # Dispatch ------------------------------------------------------------------

  defp dispatch("GET", "/health", _headers, _body, _dc, _config, _inbox, _pg) do
    {200, %{"ok" => true}}
  end

  defp dispatch("GET", "/inbox", headers, _body, dc, config, inbox, pg) do
    handle_inbox_query("", headers, dc, config, inbox, pg)
  end

  defp dispatch("GET", "/inbox?" <> query, headers, _body, dc, config, inbox, pg) do
    handle_inbox_query(query, headers, dc, config, inbox, pg)
  end

  defp dispatch("POST", "/inbox/register", headers, body, _dc, config, inbox, pg) do
    with :ok <- authorize_mutation(headers, config),
         {:ok, payload} <- decode_payload(body),
         {:ok, target} <- parse_register_target(payload),
         :ok <- register_external(inbox, target) do
      case target do
        {:chat_id, chat_id} -> touch_group(pg, chat_id)
        _ -> :ok
      end

      {200, target_response(target)}
    else
      {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
    end
  end

  defp dispatch("POST", "/inbox/unregister", headers, body, _dc, config, inbox, pg) do
    with :ok <- authorize_mutation(headers, config),
         {:ok, payload} <- decode_payload(body),
         {:ok, target} <- parse_register_target(payload),
         :ok <- unregister_external(inbox, target) do
      case target do
        {:chat_id, chat_id} -> touch_group(pg, chat_id)
        _ -> :ok
      end

      {200, target_response(target)}
    else
      {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
    end
  end

  defp dispatch("POST", "/sessions", headers, body, dc, config, inbox, pg) do
    with :ok <- authorize_mutation(headers, config),
         {:ok, payload} <- decode_payload(body),
         {:ok, name} <- parse_group_name(payload),
         {:ok, chat_id, join_qr} <- create_group_session(dc, config, inbox, pg, name) do
      response = %{"ok" => true, "chat_id" => chat_id, "name" => name}
      response = if join_qr, do: Map.put(response, "join_qr", join_qr), else: response
      {200, response}
    else
      {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
    end
  end

  defp dispatch("POST", "/send", headers, body, dc, config, _inbox, pg) do
    with :ok <- authorize_mutation(headers, config),
         {:ok, payload} <- decode_payload(body),
         {:ok, text, file_info} <- validate_send(payload, config),
         text = truncate_send_text(text, config),
         {:ok, chat_id} <- resolve_target(payload, dc, config),
         {:ok, msg_id} <- send_message(dc, chat_id, text, file_info, config) do
      touch_group(pg, chat_id)
      response = %{"ok" => true, "chat_id" => chat_id, "message_id" => msg_id}

      response =
        if file_info do
          response
          |> Map.put("filename", file_info.filename)
          |> Map.put("bytes", file_info.bytes)
        else
          response
        end

      {200, response}
    else
      {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
    end
  end

  defp dispatch(_method, _path, _headers, _body, _dc, _config, _inbox, _pg) do
    {404, %{"ok" => false, "error" => "not found"}}
  end

  defp handle_inbox_query(query, headers, dc, config, inbox, pg) do
    with :ok <- authorize(headers, config),
         {:ok, params} <- parse_query(query),
         {:ok, target} <- parse_inbox_target(params),
         {:ok, after_seq} <- parse_after_param(params),
         {:ok, response} <- fetch_inbox(inbox, dc, target, after_seq, pg) do
      response =
        case target do
          {:chat_id, chat_id} ->
            if pruned_chat?(pg, chat_id),
              do: Map.put(response, "pruned", true),
              else: response

          _ ->
            response
        end

      {200, response}
    else
      {:error, status, message} -> {status, %{"ok" => false, "error" => message}}
    end
  end

  # Exactly one of chat_id or address must be supplied.
  defp parse_inbox_target(params) do
    has_chat_id = Map.has_key?(params, "chat_id")
    has_address = Map.has_key?(params, "address")

    cond do
      has_chat_id and has_address ->
        {:error, 400, "ambiguous inbox target: specify exactly one of chat_id or address"}

      has_chat_id ->
        case parse_chat_id_param(params) do
          {:ok, chat_id} -> {:ok, {:chat_id, chat_id}}
          {:error, status, message} -> {:error, status, message}
        end

      has_address ->
        case parse_address_param(Map.get(params, "address")) do
          {:ok, address} -> {:ok, {:address, address}}
          {:error, status, message} -> {:error, status, message}
        end

      true ->
        {:error, 400, "missing chat_id or address"}
    end
  end

  defp parse_address_param(value) when is_binary(value) do
    address = value |> String.trim() |> String.downcase()

    if valid_inbox_address?(address) do
      {:ok, address}
    else
      {:error, 400, "invalid address"}
    end
  end

  defp parse_address_param(_value), do: {:error, 400, "invalid address"}

  defp valid_inbox_address?(address), do: Config.valid_address?(address)

  defp parse_query(""), do: {:ok, %{}}

  defp parse_query(query) do
    {:ok, URI.decode_query(query)}
  rescue
    _ -> {:error, 400, "invalid query"}
  end

  defp parse_chat_id_param(params) do
    case Map.get(params, "chat_id") do
      nil -> {:error, 400, "missing chat_id"}
      value -> parse_chat_id_value(value)
    end
  end

  defp parse_chat_id_value(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_chat_id_value(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {id, ""} when id > 0 -> {:ok, id}
      _ -> {:error, 400, "invalid chat_id"}
    end
  end

  defp parse_chat_id_value(_value), do: {:error, 400, "invalid chat_id"}

  defp parse_register_target(payload) do
    has_chat_id = Map.has_key?(payload, "chat_id")
    has_address = Map.has_key?(payload, "address")

    cond do
      has_chat_id and has_address ->
        {:error, 400, "ambiguous target: specify exactly one of chat_id or address"}

      has_chat_id ->
        case parse_chat_id_value(Map.get(payload, "chat_id")) do
          {:ok, chat_id} -> {:ok, {:chat_id, chat_id}}
          {:error, _status, _message} = error -> error
        end

      has_address ->
        case parse_address_param(Map.get(payload, "address")) do
          {:ok, address} -> {:ok, {:address, address}}
          {:error, _status, _message} = error -> error
        end

      true ->
        {:error, 400, "missing chat_id or address"}
    end
  end

  defp target_response({:chat_id, chat_id}),
    do: %{"ok" => true, "chat_id" => chat_id}

  defp target_response({:address, address}),
    do: %{"ok" => true, "address" => address}

  defp parse_group_name(payload) do
    case Map.fetch(payload, "name") do
      :error ->
        {:ok, "pi"}

      {:ok, nil} ->
        {:ok, "pi"}

      {:ok, value} when is_binary(value) ->
        trimmed = String.trim(value)

        cond do
          trimmed == "" -> {:error, 400, "invalid name"}
          String.length(trimmed) > 64 -> {:error, 400, "invalid name"}
          Regex.match?(~r/[\x00-\x1f\x7f]/, trimmed) -> {:error, 400, "invalid name"}
          true -> {:ok, trimmed}
        end

      {:ok, _value} ->
        {:error, 400, "invalid name"}
    end
  end

  defp create_group_session(dc, config, inbox, pg, name) do
    addresses = Config.allowlisted_addresses(config)

    if addresses == [] do
      {:error, 400, "no allowlisted address"}
    else
      with {:ok, account_id} <- current_account(dc),
           {:ok, contact_ids} <- resolve_addable_contacts(dc, account_id, addresses) do
        case create_group(dc, account_id, name) do
          {:ok, chat_id} ->
            # Track only after provisioning succeeds: tracking earlier
            # would let the TTL sweeper delete the group mid-provisioning
            # (and a failed provision must leave no tracking entry).
            case provision_group(dc, inbox, pg, account_id, chat_id, contact_ids, name) do
              {:ok, _chat_id, _join_qr} = ok ->
                case track_group(pg, chat_id) do
                  :ok ->
                    ok

                  {:error, _status, _message} = error ->
                    Logger.warning(
                      "could not track provisioned group chat_id=#{chat_id}; cleaning up"
                    )

                    cleanup_created_group(dc, inbox, pg, account_id, chat_id, true)
                    error
                end

              {:error, _status, _message} = error ->
                error
            end

          {:error, _status, _message} = error ->
            error
        end
      end
    end
  end

  # Steps after group creation, in order: add contacts -> QR -> invite
  # availability check -> send welcome/promote -> register inbox -> respond.
  # Any failure after the group exists triggers best-effort cleanup of the
  # created group before the 500 is returned, so no orphaned group (or TTL
  # inbox registration for it) is left behind.
  defp provision_group(dc, inbox, pg, account_id, chat_id, contact_ids, name) do
    {result, registered?} =
      try do
        provision_group_steps(dc, inbox, account_id, chat_id, contact_ids, name)
      rescue
        _ -> {{:error, 500, "deltachat account not ready"}, false}
      catch
        _kind, _reason -> {{:error, 500, "deltachat account not ready"}, false}
      end

    case result do
      {:ok, _chat_id, _join_qr} = ok ->
        ok

      {:error, _status, _message} = error ->
        cleanup_created_group(dc, inbox, pg, account_id, chat_id, registered?)
        error
    end
  end

  defp provision_group_steps(dc, inbox, account_id, chat_id, contact_ids, name) do
    with :ok <- add_contacts_to_group(dc, account_id, chat_id, contact_ids),
         join_qr <- group_join_qr(dc, account_id, chat_id),
         :ok <- ensure_invite_available(contact_ids, join_qr),
         :ok <- send_welcome(dc, account_id, chat_id, name) do
      case register_group_inbox(inbox, chat_id) do
        :ok -> {{:ok, chat_id, join_qr}, true}
        {:error, _status, _message} = error -> {error, false}
      end
    else
      {:error, _status, _message} = error -> {error, false}
    end
  end

  defp cleanup_created_group(dc, inbox, pg, account_id, chat_id, registered?) do
    remove_group(pg, chat_id)

    if registered? do
      try do
        Inbox.unregister(inbox, {:chat_id, chat_id})
      catch
        _kind, _reason -> :ok
      end
    end

    try do
      DCClient.delete_chat(dc, account_id, chat_id)
    catch
      _kind, _reason -> :ok
    end

    :ok
  rescue
    _ -> :ok
  end

  # Modern Delta Chat core only allows key-contacts in encrypted groups;
  # contacts freshly created by address are not key-contacts and adding them
  # fails. So never create contacts here: look up allowlisted addresses,
  # keep existing contacts that are key-contacts (or whose `isKeyContact`
  # field is absent, for older cores), and skip missing/non-key contacts.
  # Skipped members can join via the returned SecureJoin QR code, or become
  # key-contacts first by exchanging a 1:1 message with the bot.
  defp resolve_addable_contacts(dc, account_id, addresses) do
    addresses
    |> Enum.reduce_while({:ok, []}, fn address, {:ok, acc} ->
      case DCClient.lookup_contact_id_by_addr(dc, account_id, address) do
        {:ok, id} when is_integer(id) and id > 0 ->
          case addable_contact?(dc, account_id, id) do
            {:ok, true} -> {:cont, {:ok, acc ++ [id]}}
            {:ok, false} -> {:cont, {:ok, acc}}
            {:error, _status, _message} = error -> {:halt, error}
          end

        {:ok, _missing} ->
          {:cont, {:ok, acc}}

        {:error, _reason} ->
          {:halt, {:error, 500, "deltachat account not ready"}}
      end
    end)
  end

  # A get_contact RPC error is an explicit failure (halt 500 by the
  # caller), not a silently skipped contact. Missing contacts are already
  # skipped at lookup; an existing non-key contact returns {:ok, false}.
  defp addable_contact?(dc, account_id, contact_id) do
    case DCClient.get_contact(dc, account_id, contact_id) do
      {:ok, %{} = contact} -> {:ok, Map.get(contact, "isKeyContact") != false}
      _ -> {:error, 500, "deltachat account not ready"}
    end
  end

  defp group_join_qr(dc, account_id, chat_id) do
    case DCClient.get_chat_securejoin_qr_code(dc, account_id, chat_id) do
      {:ok, qr} when is_binary(qr) ->
        if String.trim(qr) == "", do: nil, else: qr

      _ ->
        nil
    end
  end

  # With at least one addable member a QR failure is non-fatal (the group is
  # already usable); with none, the QR is the only invite path, so failing
  # to generate one makes the provisioning request fail.
  defp ensure_invite_available([], nil), do: {:error, 500, "group invite unavailable"}
  defp ensure_invite_available(_contact_ids, _join_qr), do: :ok

  defp create_group(dc, account_id, name) do
    case DCClient.create_group_chat(dc, account_id, name, false) do
      {:ok, id} when is_integer(id) and id > 0 -> {:ok, id}
      _ -> {:error, 500, "deltachat account not ready"}
    end
  end

  defp add_contacts_to_group(dc, account_id, chat_id, contact_ids) do
    Enum.reduce_while(contact_ids, :ok, fn contact_id, :ok ->
      case DCClient.add_contact_to_chat(dc, account_id, chat_id, contact_id) do
        {:ok, _result} -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, 500, "deltachat account not ready"}}
      end
    end)
  rescue
    _ -> {:error, 500, "deltachat account not ready"}
  end

  defp register_group_inbox(inbox, chat_id) do
    try do
      case Inbox.register(inbox, {:chat_id, chat_id}) do
        :ok -> :ok
        _ -> {:error, 500, "inbox unavailable"}
      end
    catch
      _kind, _reason -> {:error, 500, "inbox unavailable"}
    end
  end

  defp send_welcome(dc, account_id, chat_id, name) do
    text = "Welcome to #{name}. Messages here go to this pi session."

    case DCClient.send_message(dc, account_id, chat_id, text) do
      {:ok, _msg_id} -> :ok
      _ -> {:error, 500, "send failed"}
    end
  end

  defp register_external(inbox, target) do
    try do
      case Inbox.register(inbox, target) do
        :ok -> :ok
        {:error, _reason} -> {:error, 400, "invalid target"}
      end
    catch
      _kind, _reason -> {:error, 500, "inbox unavailable"}
    end
  end

  defp unregister_external(inbox, target) do
    try do
      case Inbox.unregister(inbox, target) do
        :ok -> :ok
        {:error, _reason} -> {:error, 400, "invalid target"}
      end
    catch
      _kind, _reason -> {:error, 500, "inbox unavailable"}
    end
  end

  # ProvisionedGroups helpers: safe no-ops when no tracker is running
  # (existing tests start SendControl without one).
  defp track_group(nil, _chat_id), do: :ok

  defp track_group(pg, chat_id) do
    case ProvisionedGroups.track_checked(pg, chat_id) do
      :ok -> :ok
      {:error, :unavailable} -> {:error, 500, "provisioned group tracking unavailable"}
    end
  rescue
    _ -> {:error, 500, "provisioned group tracking unavailable"}
  end

  defp touch_group(nil, _chat_id), do: :ok

  defp touch_group(pg, chat_id) do
    try do
      ProvisionedGroups.touch(pg, chat_id)
    rescue
      _ -> :ok
    catch
      _kind, _reason -> :ok
    end
  end

  defp remove_group(nil, _chat_id), do: :ok

  defp remove_group(pg, chat_id) do
    try do
      ProvisionedGroups.remove(pg, chat_id)
    rescue
      _ -> :ok
    catch
      _kind, _reason -> :ok
    end
  end

  defp pruned_chat?(nil, _chat_id), do: false

  defp pruned_chat?(pg, chat_id) do
    try do
      ProvisionedGroups.pruned?(pg, chat_id) == true
    rescue
      _ -> false
    catch
      _kind, _reason -> false
    end
  end

  defp parse_after_param(params) do
    case Map.get(params, "after") do
      nil ->
        {:error, 400, "missing after"}

      value ->
        case Integer.parse(String.trim(value)) do
          {seq, ""} when seq >= 0 -> {:ok, seq}
          _ -> {:error, 400, "invalid after"}
        end
    end
  end

  defp fetch_inbox(inbox, _dc, {:chat_id, chat_id}, after_seq, pg) do
    try do
      response = Inbox.fetch(inbox, chat_id, after_seq)
      touch_group(pg, chat_id)
      {:ok, response}
    catch
      _kind, _reason -> {:error, 500, "inbox unavailable"}
    end
  end

  defp fetch_inbox(inbox, dc, {:address, address}, after_seq, pg) do
    # Existing-only resolution: polling by address must never create a chat
    # (only /send may). Before any contact/chat exists for the address we
    # return a null chat_id with an empty page so clients can keep polling.
    case resolve_existing_chat_id(dc, address) do
      nil ->
        try do
          {:ok, %{chat_id: nil, epoch: Inbox.epoch(inbox), messages: []}}
        catch
          _kind, _reason -> {:error, 500, "inbox unavailable"}
        end

      chat_id ->
        fetch_inbox(inbox, dc, {:chat_id, chat_id}, after_seq, pg)
    end
  end

  defp resolve_existing_chat_id(nil, _address), do: nil

  defp resolve_existing_chat_id(dc, address) do
    with {:ok, account_id} when is_integer(account_id) <-
           safe_dc(fn -> DCClient.account_id(dc) end),
         {:ok, contact_id} when is_integer(contact_id) and contact_id > 0 <-
           safe_dc(fn -> DCClient.lookup_contact_id_by_addr(dc, account_id, address) end),
         {:ok, chat_id} when is_integer(chat_id) and chat_id > 0 <-
           safe_dc(fn -> DCClient.get_chat_id_by_contact_id(dc, account_id, contact_id) end) do
      chat_id
    else
      _ -> nil
    end
  end

  defp safe_dc(fun) do
    try do
      case fun.() do
        {:ok, result} -> {:ok, result}
        {:error, _reason} = error -> error
        result -> {:ok, result}
      end
    catch
      _kind, _reason -> {:error, :unavailable}
    end
  end

  # CSRF hardening for mutations: browsers cannot send a JSON content-type
  # without a CORS preflight, and they always send Origin on cross-origin
  # POSTs. Requiring JSON content-type and rejecting Origin therefore blocks
  # browser "simple request" CSRF even when no send_control_token is
  # configured, while non-browser clients (curl, the pi extension) are
  # unaffected.
  defp authorize_mutation(headers, config) do
    with :ok <- reject_cross_origin(headers),
         :ok <- require_json_content_type(headers) do
      authorize(headers, config)
    end
  end

  defp reject_cross_origin(headers) do
    case headers["origin"] do
      origin when is_binary(origin) and origin != "" ->
        {:error, 403, "cross-origin request not allowed"}

      _ ->
        :ok
    end
  end

  defp require_json_content_type(headers) do
    media_type =
      (headers["content-type"] || "")
      |> String.split(";", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    if media_type == "application/json" do
      :ok
    else
      {:error, 415, "content-type must be application/json"}
    end
  end

  defp authorize(headers, %Config{send_control_token: token})
       when token in [nil, ""] do
    _ = headers
    :ok
  end

  defp authorize(headers, %Config{send_control_token: token}) do
    auth = headers["authorization"] || ""
    header_token = headers["x-bridge-token"] || ""

    bearer_token =
      case auth do
        "Bearer " <> presented -> presented
        _ -> ""
      end

    cond do
      secure_compare(bearer_token, token) -> :ok
      secure_compare(header_token, token) -> :ok
      true -> {:error, 401, "unauthorized"}
    end
  end

  # Compare fixed-length digests so neither the token length nor a mismatch
  # position leaks through timing.
  defp secure_compare(a, b) when is_binary(a) and is_binary(b) do
    :crypto.hash_equals(:crypto.hash(:sha256, a), :crypto.hash(:sha256, b))
  end

  defp secure_compare(_, _), do: false

  defp decode_payload(body) do
    case Json.decode(body) do
      map when is_map(map) -> {:ok, map}
      _ -> {:error, 400, "expected a JSON object"}
    end
  rescue
    _ -> {:error, 400, "invalid JSON"}
  end

  defp validate_send(payload, config) do
    text = payload["text"]
    file = payload["file"]

    cond do
      not is_nil(text) and not is_binary(text) ->
        {:error, 400, "invalid text"}

      is_nil(file) ->
        if is_binary(text) and String.trim(text) != "" do
          {:ok, text, nil}
        else
          {:error, 400, "missing text"}
        end

      true ->
        validate_file(file, text || "", config)
    end
  end

  defp validate_file(file, text, config) when is_binary(file) do
    max = Map.get(config, :max_attachment_bytes) || 10 * 1024 * 1024
    expanded = Path.expand(file)

    cond do
      Path.type(file) != :absolute ->
        {:error, 400, "file must be an absolute path"}

      ".." in Path.split(file) ->
        {:error, 400, "file must not contain '..': #{file}"}

      symlink_in_path?(expanded) ->
        {:error, 400, "file must not contain a symlink: #{file}"}

      true ->
        case File.lstat(expanded) do
          {:ok, %File.Stat{type: :regular, size: size}} ->
            cond do
              size > max ->
                {:error, 413, "file exceeds max_attachment_bytes"}

              not readable?(expanded) ->
                {:error, 400, "file is not readable: #{file}"}

              true ->
                {:ok, text, %{path: expanded, filename: Path.basename(expanded), bytes: size}}
            end

          {:ok, _other} ->
            {:error, 400, "file is not a regular file: #{file}"}

          {:error, _} ->
            {:error, 400, "file not found: #{file}"}
        end
    end
  end

  defp validate_file(_file, _text, _config), do: {:error, 400, "invalid file"}

  # lstat every component so a symlink anywhere in the path is rejected
  # (File.stat would follow it and could exfiltrate the link target).
  defp symlink_in_path?(expanded) do
    expanded
    |> Path.split()
    |> Enum.reduce_while("/", fn part, acc ->
      path = Path.join(acc, part)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, :symlink}
        {:ok, _stat} -> {:cont, path}
        {:error, _reason} -> {:halt, :done}
      end
    end)
    |> Kernel.==(:symlink)
  end

  defp readable?(path) do
    case File.open(path, [:read]) do
      {:ok, device} ->
        File.close(device)
        true

      _ ->
        false
    end
  end

  defp truncate_send_text(text, config) when is_binary(text) do
    max = Map.get(config, :max_reply_chars) || 4000

    if String.length(text) > max do
      String.slice(text, 0, max) <> "\n\u2026 (truncated)"
    else
      text
    end
  end

  defp truncate_send_text(text, _config), do: text

  defp resolve_target(payload, dc, config) do
    cond do
      not is_nil(payload["chat_id"]) and not is_nil(payload["address"]) ->
        {:error, 400, "ambiguous target: specify exactly one of chat_id or address"}

      not is_nil(payload["chat_id"]) ->
        resolve_chat_id(payload["chat_id"], dc, config)

      is_binary(payload["address"]) ->
        resolve_address(payload["address"], dc, config)

      true ->
        {:error, 400, "missing chat_id or address"}
    end
  end

  defp resolve_chat_id(chat_id, dc, config) when is_integer(chat_id) do
    allowed =
      Config.allowlisted_chat_id?(config, chat_id) or
        chat_address_allowlisted?(dc, chat_id, config)

    if allowed do
      {:ok, chat_id}
    else
      {:error, 403, "target chat is not allowlisted"}
    end
  end

  defp resolve_chat_id(chat_id, dc, config) when is_binary(chat_id) do
    case Integer.parse(String.trim(chat_id)) do
      {id, ""} -> resolve_chat_id(id, dc, config)
      _ -> {:error, 400, "invalid chat_id"}
    end
  end

  defp resolve_chat_id(_chat_id, _dc, _config), do: {:error, 400, "invalid chat_id"}

  defp resolve_address(address, dc, config) when is_binary(address) do
    addr = String.downcase(String.trim(address))

    cond do
      addr == "" ->
        {:error, 400, "invalid address"}

      not Config.allowlisted?(config, addr) ->
        {:error, 403, "target address is not allowlisted"}

      true ->
        with {:ok, account_id} <- current_account(dc),
             {:ok, contact_id} <- lookup_contact(dc, account_id, addr),
             {:ok, chat_id} <- contact_chat_id(dc, account_id, contact_id) do
          {:ok, chat_id}
        end
    end
  end

  defp resolve_address(_address, _dc, _config), do: {:error, 400, "invalid address"}

  # Authorization for a chat-id /send target beyond the numeric allowlist:
  # only Single/Group/VerifiedGroup chats (case-insensitive) can qualify;
  # every other or missing chatType (MailingList, Broadcast, unknown, ...)
  # is denied.
  # - Single chats: exactly one non-self contact whose address is allowlisted.
  # - Group/VerifiedGroup chats: at least one non-self member and every
  #   non-self member's address non-empty and allowlisted. Any
  #   missing/non-allowlisted member or RPC failure denies.
  defp chat_address_allowlisted?(dc, chat_id, config) do
    with {:ok, account_id} <- current_account(dc),
         {:ok, %{"chatType" => chat_type}} <-
           DCClient.get_basic_chat_info(dc, account_id, chat_id),
         true <- is_binary(chat_type),
         {:ok, contact_ids} <- DCClient.get_chat_contacts(dc, account_id, chat_id),
         ids when is_list(ids) <- contact_ids do
      member_ids = Enum.reject(ids, &(&1 == 1))
      normalized_type = String.downcase(chat_type)
      single? = normalized_type == "single"
      allowed_type? = normalized_type in ["single", "group", "verifiedgroup"]

      cond do
        not allowed_type? ->
          false

        single? and length(member_ids) != 1 ->
          false

        member_ids == [] ->
          false

        true ->
          Enum.all?(member_ids, fn contact_id ->
            case DCClient.get_contact(dc, account_id, contact_id) do
              {:ok, %{"address" => address}} when is_binary(address) ->
                String.trim(address) != "" and Config.allowlisted?(config, address)

              _ ->
                false
            end
          end)
      end
    else
      _ -> false
    end
  end

  defp current_account(dc) do
    case DCClient.account_id(dc) do
      id when is_integer(id) -> {:ok, id}
      _ -> {:error, 500, "deltachat account not ready"}
    end
  end

  defp lookup_contact(dc, account_id, addr) do
    case DCClient.lookup_contact_id_by_addr(dc, account_id, addr) do
      {:ok, id} when is_integer(id) and id > 0 -> {:ok, id}
      _ -> {:error, 404, "unknown contact address"}
    end
  end

  defp contact_chat_id(dc, account_id, contact_id) do
    case DCClient.get_chat_id_by_contact_id(dc, account_id, contact_id) do
      {:ok, id} when is_integer(id) and id > 0 ->
        {:ok, id}

      _ ->
        case DCClient.call(dc, "create_chat_by_contact_id", [account_id, contact_id]) do
          {:ok, id} when is_integer(id) -> {:ok, id}
          _ -> {:error, 404, "no chat for contact address"}
        end
    end
  end

  defp log_safe(value) when is_binary(value) do
    String.replace(value, ~r/[\x00-\x1f\x7f]/, "_")
  end

  defp send_message(dc, chat_id, text, file_info, _config) do
    with {:ok, account_id} <- current_account(dc) do
      opts =
        if file_info, do: [file: file_info.path, filename: file_info.filename], else: []

      bytes = if file_info, do: file_info.bytes, else: 0

      case DCClient.send_message(dc, account_id, chat_id, text, opts) do
        {:ok, msg_id} ->
          if file_info do
            Logger.info(
              "outbound send control chat_id=#{chat_id} message_id=#{msg_id} chars=#{String.length(text)} filename=#{log_safe(file_info.filename)} bytes=#{bytes}"
            )
          else
            Logger.info(
              "outbound send control chat_id=#{chat_id} message_id=#{msg_id} chars=#{String.length(text)}"
            )
          end

          metadata = %{chat_id: chat_id, message_id: msg_id, source: :send_control}

          metadata =
            if file_info,
              do: Map.put(metadata, :filename, log_safe(file_info.filename)),
              else: metadata

          Telemetry.execute(
            [:pi_dc_bridge, :send, :outbound],
            %{chars: String.length(text), bytes: bytes},
            metadata
          )

          {:ok, msg_id}

        {:error, reason} ->
          Logger.warning("outbound send control failed chat_id=#{chat_id}: #{inspect(reason)}")
          {:error, 500, "send failed"}
      end
    end
  end
end
