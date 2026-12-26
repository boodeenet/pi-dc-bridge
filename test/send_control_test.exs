defmodule PiDcBridge.SendControlTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Inbox, Json, ProvisionedGroups, SendControl, Telemetry, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("send-control")
    on_exit(fn -> File.rm_rf(tmp) end)

    dc_log = Path.join(tmp, "dc.log")
    incoming = Path.join(tmp, "incoming")
    preload = Path.join(tmp, "preload.json")

    preload_data = %{
      "contacts" => [
        # No isKeyContact field: treated as addable (older-core behavior).
        %{"id" => 55, "address" => "alice@example.org", "name" => "Alice"},
        %{"id" => 77, "address" => "bob@example.org", "name" => "Bob", "isKeyContact" => false},
        %{"id" => 88, "address" => "", "name" => "Empty"},
        %{"id" => 89, "name" => "NoAddress"}
      ],
      "chats" => [
        %{"id" => 10, "chatType" => "Single", "name" => "Alice"},
        %{"id" => 20, "chatType" => "Group", "name" => "Group chat"},
        %{"id" => 40, "chatType" => "single", "name" => "Alice lowercase"},
        %{"id" => 21, "chatType" => "Group", "name" => "All allowed group"},
        %{"id" => 22, "chatType" => "Group", "name" => "Empty group"},
        %{"id" => 23, "chatType" => "MailingList", "name" => "Mailing list"},
        %{"id" => 24, "chatType" => "Broadcast", "name" => "Broadcast"},
        %{"id" => 25, "chatType" => "SomethingElse", "name" => "Unknown type"},
        %{"id" => 26, "name" => "Missing type"},
        %{"id" => 27, "chatType" => "Group", "name" => "Empty member address"},
        %{"id" => 28, "chatType" => "Group", "name" => "Missing member address"},
        %{"id" => 29, "chatType" => "VerifiedGroup", "name" => "Verified group"}
      ],
      "chat_contacts" => %{
        "10" => [1, 55],
        "20" => [1, 55, 77],
        "40" => [1, 55],
        "21" => [1, 55, 77],
        "22" => [1],
        "23" => [1, 55],
        "24" => [1, 55],
        "25" => [1, 55],
        "26" => [1, 55],
        "27" => [1, 88],
        "28" => [1, 89],
        "29" => [1, 55]
      }
    }

    File.write!(preload, Json.encode!(preload_data))

    TestHelpers.put_env(%{
      "FAKE_DC_LOG" => dc_log,
      "FAKE_DC_INCOMING_DIR" => incoming,
      "FAKE_DC_PRELOAD" => preload
    })

    {:ok, tmp: tmp, dc_log: dc_log, incoming: incoming}
  end

  defp start_control(ctx, overrides \\ %{}) do
    port = TestHelpers.free_port()

    env_overrides =
      Map.merge(
        %{
          "SEND_CONTROL_PORT" => to_string(port),
          "DC_ALLOWLIST" => "alice@example.org"
        },
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, env_overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, control} = SendControl.start_link(config: cfg, dc: dc, name: nil)

    on_exit(fn ->
      TestHelpers.stop_if_alive(control)
      TestHelpers.stop_if_alive(dc)
    end)

    %{cfg: cfg, dc: dc, control: control, port: port}
  end

  defp start_control_with_inbox(ctx, overrides \\ %{}) do
    port = TestHelpers.free_port()
    {:ok, inbox} = Inbox.start_link(name: nil)
    on_exit(fn -> TestHelpers.stop_if_alive(inbox) end)

    env_overrides =
      Map.merge(
        %{
          "SEND_CONTROL_PORT" => to_string(port),
          "DC_ALLOWLIST" => "alice@example.org"
        },
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, env_overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, control} = SendControl.start_link(config: cfg, dc: dc, inbox: inbox, name: nil)

    on_exit(fn ->
      TestHelpers.stop_if_alive(control)
      TestHelpers.stop_if_alive(dc)
    end)

    %{cfg: cfg, dc: dc, control: control, port: port, inbox: inbox}
  end

  defp start_control_with_pg(ctx, overrides \\ %{}) do
    port = TestHelpers.free_port()
    {:ok, inbox} = Inbox.start_link(name: nil)
    on_exit(fn -> TestHelpers.stop_if_alive(inbox) end)

    {:ok, clock_agent} = Agent.start_link(fn -> 1_000 end)
    on_exit(fn -> TestHelpers.stop_if_alive(clock_agent) end)
    clock = fn -> Agent.get(clock_agent, & &1) end

    env_overrides =
      Map.merge(
        %{
          "SEND_CONTROL_PORT" => to_string(port),
          "DC_ALLOWLIST" => "alice@example.org"
        },
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, env_overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)

    {:ok, pg} =
      ProvisionedGroups.start_link(
        name: nil,
        storage_path: Path.join(ctx.tmp, "pg-send-control.json"),
        ttl_ms: 1_000,
        dc: dc,
        inbox: inbox,
        clock: clock,
        persist_interval_ms: 0
      )

    on_exit(fn -> TestHelpers.stop_if_alive(pg) end)

    {:ok, control} =
      SendControl.start_link(config: cfg, dc: dc, inbox: inbox, provisioned_groups: pg, name: nil)

    on_exit(fn ->
      TestHelpers.stop_if_alive(control)
      TestHelpers.stop_if_alive(dc)
    end)

    %{
      cfg: cfg,
      dc: dc,
      control: control,
      port: port,
      inbox: inbox,
      pg: pg,
      clock_agent: clock_agent
    }
  end

  defp set_pg_clock(s, value), do: Agent.update(s.clock_agent, fn _ -> value end)

  defp with_json_content_type(headers) do
    if Enum.any?(headers, fn {k, _v} -> String.downcase(k) == "content-type" end) do
      headers
    else
      [{"content-type", "application/json"} | headers]
    end
  end

  defp post_sessions(port, payload, headers \\ []) do
    body = if is_binary(payload), do: payload, else: Json.encode!(payload)

    {status, response_body} =
      TestHelpers.http_request(port, "POST", "/sessions", body, with_json_content_type(headers))

    {status, Json.decode(response_body)}
  end

  defp dc_entries(ctx, method) do
    ctx.dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == method))
  end

  defp first_logged_chat_id(ctx, method) do
    entry =
      Enum.find(dc_entries(ctx, method), fn
        %{"params" => [_account_id, chat_id | _rest]} -> not is_nil(chat_id)
        _ -> false
      end)

    [1, chat_id | _rest] = entry["params"]
    chat_id
  end

  defp post_send(port, payload, headers \\ []) do
    body = if is_binary(payload), do: payload, else: Json.encode!(payload)

    {status, response_body} =
      TestHelpers.http_request(port, "POST", "/send", body, with_json_content_type(headers))

    {status, Json.decode(response_body)}
  end

  defp raw_http(port, request) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    :ok = :gen_tcp.send(sock, request)
    response = raw_read_all(sock, "")
    :gen_tcp.close(sock)
    response
  end

  defp raw_read_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, data} -> raw_read_all(sock, acc <> data)
      _ -> acc
    end
  end

  defp raw_status(response) do
    [_version, status | _] =
      response |> String.split("\r\n", parts: 2) |> hd() |> String.split(" ")

    String.to_integer(status)
  end

  defp send_msgs(dc_log) do
    dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == "send_msg"))
    |> Enum.map(& &1["params"])
  end

  test "sends to allowlisted single chat and allowlisted address", ctx do
    s = start_control(ctx)

    {status, response} = post_send(s.port, %{"chat_id" => 10, "text" => "hello control"})
    assert status == 200
    assert response["ok"] == true
    assert response["chat_id"] == 10
    assert is_integer(response["message_id"])

    {status, response2} =
      post_send(s.port, %{"address" => "alice@example.org", "text" => "via address"})

    assert status == 200
    assert response2["ok"] == true
    assert response2["chat_id"] == 10

    TestHelpers.wait_until!(fn -> length(send_msgs(ctx.dc_log)) >= 2 end)

    assert send_msgs(ctx.dc_log) == [
             [1, 10, %{"text" => "hello control"}],
             [1, 10, %{"text" => "via address"}]
           ]
  end

  test "rejects groups, non-allowlisted addresses, and unknown contacts", ctx do
    s =
      start_control(ctx, %{
        "DC_ALLOWLIST" => "alice@example.org,carol@example.org"
      })

    {status, response} = post_send(s.port, %{"chat_id" => 20, "text" => "group"})
    assert status == 403
    assert response["ok"] == false

    {status, _} = post_send(s.port, %{"address" => "bob@example.org", "text" => "bob"})
    assert status == 403

    {status, _} = post_send(s.port, %{"chat_id" => 30, "text" => "unknown"})
    assert status == 403

    {status, response} = post_send(s.port, %{"address" => "carol@example.org", "text" => "carol"})
    assert status == 404
    assert response["error"] =~ "unknown contact"

    assert send_msgs(ctx.dc_log) == []
  end

  test "denies MailingList/Broadcast/unknown/missing chatType for /send", ctx do
    s = start_control(ctx)

    for chat_id <- [23, 24, 25, 26] do
      {status, response} = post_send(s.port, %{"chat_id" => chat_id, "text" => "denied type"})

      assert status == 403,
             "expected 403 for chat #{chat_id}, got #{status}: #{inspect(response)}"

      assert response["ok"] == false
    end

    assert send_msgs(ctx.dc_log) == []
  end

  test "accepts VerifiedGroup chatType for /send", ctx do
    s = start_control(ctx)
    {status, response} = post_send(s.port, %{"chat_id" => 29, "text" => "verified hello"})
    assert status == 200, inspect(response)
    assert response["chat_id"] == 29
  end

  test "group member with empty or missing address is denied for /send", ctx do
    s = start_control(ctx)

    for chat_id <- [27, 28] do
      {status, _} = post_send(s.port, %{"chat_id" => chat_id, "text" => "bad member"})
      assert status == 403, "expected 403 for chat #{chat_id}"
    end

    assert send_msgs(ctx.dc_log) == []
  end

  test "/send denies when get_contact or get_chat_contacts RPC fails", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_contact"})
    s = start_control(ctx)
    {status, _} = post_send(s.port, %{"chat_id" => 10, "text" => "rpc fail"})
    assert status == 403
    assert send_msgs(ctx.dc_log) == []
  end

  test "/send denies when get_chat_contacts RPC fails", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_chat_contacts"})
    s = start_control(ctx)
    {status, _} = post_send(s.port, %{"chat_id" => 20, "text" => "rpc fail"})
    assert status == 403
    assert send_msgs(ctx.dc_log) == []
  end

  test "accepts lowercase single chatType from get_basic_chat_info", ctx do
    s = start_control(ctx)

    {status, response} = post_send(s.port, %{"chat_id" => 40, "text" => "lowercase single"})
    assert status == 200
    assert response["ok"] == true
    assert response["chat_id"] == 40
  end

  test "rejects ambiguous target with both chat_id and address", ctx do
    s = start_control(ctx)

    {status, response} =
      post_send(s.port, %{"chat_id" => 10, "address" => "alice@example.org", "text" => "hi"})

    assert status == 400
    assert response["error"] =~ "ambiguous target"
    assert send_msgs(ctx.dc_log) == []
  end

  test "rejects group chat with a non-allowlisted member", ctx do
    # alice is allowlisted only; chat 20 is a group whose contacts include
    # bob (not allowlisted), so group authorization must fail.
    s = start_control(ctx)
    {status, _} = post_send(s.port, %{"chat_id" => 20, "text" => "group"})
    assert status == 403
  end

  test "outbound text is truncated to max_reply_chars with bounded telemetry chars", ctx do
    s = start_control(ctx, %{"MAX_REPLY_CHARS" => "10"})
    test_pid = self()
    id = "send-truncate-#{System.unique_integer([:positive])}"

    :ok =
      Telemetry.attach(id, fn event, measurements, metadata ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end)

    on_exit(fn -> Telemetry.detach(id) end)

    long = String.duplicate("a", 50)
    {status, _} = post_send(s.port, %{"chat_id" => 10, "text" => long})
    assert status == 200

    TestHelpers.wait_until!(fn -> send_msgs(ctx.dc_log) != [] end)
    [[1, 10, %{"text" => sent_text}]] = send_msgs(ctx.dc_log)
    assert String.ends_with?(sent_text, "(truncated)")
    assert String.starts_with?(sent_text, String.duplicate("a", 10))
    assert sent_text == String.duplicate("a", 10) <> "\n\u2026 (truncated)"

    assert_receive {:telemetry, [:pi_dc_bridge, :send, :outbound], %{chars: chars}, _meta},
                   2_000

    assert chars == String.length(sent_text)
  end

  test "/health is unauthenticated when token configured while /send requires auth", ctx do
    s = start_control(ctx, %{"SEND_CONTROL_TOKEN" => "sekret-token"})

    {status, body} = TestHelpers.http_request(s.port, "GET", "/health", "", [])
    assert status == 200
    assert Json.decode(body)["ok"] == true

    {status, _} = post_send(s.port, %{"chat_id" => 10, "text" => "no auth"})
    assert status == 401
  end

  test "warns on token-free non-loopback bind, but not with a token or on loopback", ctx do
    # Config.load rejects this combination now, so build the struct directly
    # to keep the listener-side warning covered.
    s = start_control(ctx, %{})

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        insecure = %{
          s.cfg
          | send_control_bind: "0.0.0.0",
            send_control_token: nil,
            send_control_port: TestHelpers.free_port()
        }

        {:ok, control} = SendControl.start_link(config: insecure, dc: s.dc, name: nil)
        on_exit(fn -> TestHelpers.stop_if_alive(control) end)
      end)

    assert log =~ "non-loopback"
    assert log =~ "send_control_token"
    assert log =~ "0.0.0.0"

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        start_control(ctx, %{
          "SEND_CONTROL_BIND" => "0.0.0.0",
          "SEND_CONTROL_TOKEN" => "sekret-token"
        })
      end)

    refute log =~ "non-loopback"

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        start_control(ctx, %{"SEND_CONTROL_BIND" => "127.0.0.1"})
      end)

    refute log =~ "non-loopback"
    refute log =~ "send_control_token"
  end

  test "non-loopback control bind without a token is rejected by config", ctx do
    port = TestHelpers.free_port()
    env = TestHelpers.base_env(ctx.tmp, %{"SEND_CONTROL_PORT" => to_string(port)})
    env = Map.delete(env, "SEND_CONTROL_TOKEN")
    env = Map.put(env, "SEND_CONTROL_BIND", "0.0.0.0")

    assert {:error, message} = PiDcBridge.Config.load([], env)
    assert message =~ "non-loopback"
    assert message =~ "SEND_CONTROL_TOKEN"
  end

  test "numeric allowlist entry permits that chat id directly", ctx do
    s = start_control(ctx, %{"DC_ALLOWLIST" => "20"})

    {status, response} = post_send(s.port, %{"chat_id" => 20, "text" => "allowed group"})
    assert status == 200
    assert response["chat_id"] == 20

    TestHelpers.wait_until!(fn ->
      send_msgs(ctx.dc_log) == [[1, 20, %{"text" => "allowed group"}]]
    end)
  end

  test "token authentication is enforced when configured", ctx do
    s = start_control(ctx, %{"SEND_CONTROL_TOKEN" => "sekret-token"})

    {status, _} = post_send(s.port, %{"chat_id" => 10, "text" => "no auth"})
    assert status == 401

    {status, _} =
      post_send(s.port, %{"chat_id" => 10, "text" => "bad auth"}, [
        {"authorization", "Bearer wrong"}
      ])

    assert status == 401

    {status, response} =
      post_send(s.port, %{"chat_id" => 10, "text" => "header auth"}, [
        {"x-bridge-token", "sekret-token"}
      ])

    assert status == 200
    refute Json.encode!(response) =~ "sekret-token"

    {status, _} =
      post_send(s.port, %{"chat_id" => 10, "text" => "bearer auth"}, [
        {"authorization", "Bearer sekret-token"}
      ])

    assert status == 200
    refute File.read!(ctx.dc_log) =~ "sekret-token"
  end

  test "validates requests and exposes health", ctx do
    s = start_control(ctx)

    {status, body} = TestHelpers.http_request(s.port, "GET", "/health", "", [])
    assert status == 200
    assert Json.decode(body)["ok"] == true

    {status, _} = post_send(s.port, "{not json")
    assert status == 400

    {status, _} = post_send(s.port, %{"chat_id" => 10})
    assert status == 400

    {status, _} = post_send(s.port, %{"text" => "hello"})
    assert status == 400

    {status, _} = post_send(s.port, %{"chat_id" => "abc", "text" => "hello"})
    assert status == 400

    {status, _} = TestHelpers.http_request(s.port, "GET", "/nope", "", [])
    assert status == 404
  end

  test "POST mutations require JSON content-type and reject Origin when no token is set", ctx do
    s = start_control(ctx)
    payload = %{"chat_id" => 10, "text" => "csrf probe"}

    for ct <- ["text/plain", "application/x-www-form-urlencoded"] do
      {status, response} =
        post_send(s.port, payload, [{"content-type", ct}])

      assert status == 415, "expected 415 for #{ct}, got #{status}: #{inspect(response)}"
      assert response == %{"ok" => false, "error" => "content-type must be application/json"}
    end

    # No content-type header at all (bypass the helper default).
    {status, body} =
      TestHelpers.http_request(s.port, "POST", "/send", Json.encode!(payload), [])

    assert status == 415
    assert Json.decode(body)["error"] =~ "content-type"

    # Origin present (any non-empty value) is rejected even with JSON.
    {status, response} =
      post_send(s.port, payload, [{"origin", "http://evil.example"}])

    assert status == 403
    assert response == %{"ok" => false, "error" => "cross-origin request not allowed"}

    # Content-type parameters are allowed.
    {status, _} =
      post_send(s.port, payload, [{"content-type", "application/json; charset=utf-8"}])

    assert status == 200

    # Empty Origin is not a cross-origin signal.
    {status, _} = post_send(s.port, payload, [{"origin", ""}])
    assert status == 200

    # control_send.sh-shaped request (JSON content-type, bearer when set)
    # must be accepted; here with no token configured.
    {status, _} =
      TestHelpers.http_request(s.port, "POST", "/send", Json.encode!(payload), [
        {"content-type", "application/json"}
      ])

    assert status == 200
  end

  test "POST mutation guards run before token auth, and 401 still wins after guards pass", ctx do
    s = start_control(ctx, %{"SEND_CONTROL_TOKEN" => "sekret-token"})
    payload = %{"chat_id" => 10, "text" => "guarded"}

    # Wrong content-type beats auth.
    {status, _} = post_send(s.port, payload, [{"content-type", "text/plain"}])
    assert status == 415

    # Origin beats auth.
    {status, _} = post_send(s.port, payload, [{"origin", "http://evil.example"}])
    assert status == 403

    # Valid JSON content-type (helper default) with wrong/no auth -> 401.
    {status, _} = post_send(s.port, payload)
    assert status == 401

    {status, _} =
      post_send(s.port, payload, [{"authorization", "Bearer wrong"}])

    assert status == 401
  end

  test "strict content-length parsing rejects junk/negative and oversized values", ctx do
    s = start_control(ctx)

    for {cl, expected} <- [{"10abc", 400}, {"-1", 400}, {"99999999", 413}] do
      request =
        "POST /send HTTP/1.1\r\nhost: 127.0.0.1\r\n" <>
          "content-type: application/json\r\n" <>
          "content-length: #{cl}\r\nconnection: close\r\n\r\n" <>
          "{}"

      response = raw_http(s.port, request)
      status = raw_status(response)

      assert status == expected,
             "content-length #{inspect(cl)}: expected #{expected}, got #{status}: #{response}"

      assert response =~ "application/json"
    end

    # A well-formed numeric content-length still works.
    body = Json.encode!(%{"chat_id" => 10, "text" => "cl ok"})

    request =
      "POST /send HTTP/1.1\r\nhost: 127.0.0.1\r\n" <>
        "content-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
        body

    assert raw_status(raw_http(s.port, request)) == 200
  end

  test "oversized header request without terminator returns 413 and closes socket", ctx do
    s = start_control(ctx)

    # No \r\n\r\n terminator and well over the 64 KiB header cap: the
    # server must still deliver its 413 response (not RST-discard it
    # behind unread request bytes) and then close the socket, which
    # is what lets raw_read_all terminate.
    request =
      "POST /send HTTP/1.1\r\nhost: 127.0.0.1\r\n" <>
        "content-type: application/json\r\n" <>
        "x-pad: " <> String.duplicate("x", 70_000)

    response = raw_http(s.port, request)
    assert raw_status(response) == 413
    assert response =~ "request too large"
    assert response =~ "application/json"

    # The listener must still serve afterwards.
    {status, body} = TestHelpers.http_request(s.port, "GET", "/health", "", [])
    assert status == 200
    assert Json.decode(body)["ok"] == true
  end

  test "file send with and without text succeeds", ctx do
    s = start_control(ctx)
    path = Path.join(ctx.tmp, "report.txt")
    File.write!(path, "data123")

    {status, response} = post_send(s.port, %{"chat_id" => 10, "file" => path})
    assert status == 200, inspect(response)
    assert response["ok"] == true
    assert response["filename"] == "report.txt"
    assert response["bytes"] == 7
    assert is_integer(response["message_id"])

    {status, response2} =
      post_send(s.port, %{"chat_id" => 10, "text" => "see file", "file" => path})

    assert status == 200
    assert response2["filename"] == "report.txt"

    TestHelpers.wait_until!(fn -> length(send_msgs(ctx.dc_log)) >= 2 end)

    assert send_msgs(ctx.dc_log) == [
             [1, 10, %{"text" => "", "file" => path, "filename" => "report.txt"}],
             [1, 10, %{"text" => "see file", "file" => path, "filename" => "report.txt"}]
           ]
  end

  test "file send rejects relative, missing, directory, unreadable, oversize and non-allowlisted",
       ctx do
    s = start_control(ctx, %{"MAX_ATTACHMENT_BYTES" => "5"})

    {status, resp} = post_send(s.port, %{"chat_id" => 10, "file" => "relative.txt"})
    assert status == 400
    assert resp["error"] =~ "absolute"

    {status, _} =
      post_send(s.port, %{"chat_id" => 10, "file" => Path.join(ctx.tmp, "missing.txt")})

    assert status == 400

    {status, _} = post_send(s.port, %{"chat_id" => 10, "file" => ctx.tmp})
    assert status == 400

    big = Path.join(ctx.tmp, "big.txt")
    File.write!(big, "123456")
    {status, resp} = post_send(s.port, %{"chat_id" => 10, "file" => big})
    assert status == 413
    assert resp["error"] =~ "max_attachment_bytes"

    unreadable = Path.join(ctx.tmp, "secret.txt")
    File.write!(unreadable, "x")
    File.chmod!(unreadable, 0o000)

    {status, _} = post_send(s.port, %{"chat_id" => 10, "file" => unreadable})
    File.chmod!(unreadable, 0o644)
    assert status == 400

    small = Path.join(ctx.tmp, "ok.txt")
    File.write!(small, "hi")
    {status, _} = post_send(s.port, %{"chat_id" => 20, "file" => small})
    assert status == 403

    assert send_msgs(ctx.dc_log) == []
  end

  test "file send telemetry and log contain metadata without token or contents", ctx do
    require Logger
    s = start_control(ctx, %{"SEND_CONTROL_TOKEN" => "topsecret2"})
    test_pid = self()
    id = "send-file-test-#{System.unique_integer([:positive])}"

    :ok =
      Telemetry.attach(id, fn event, measurements, metadata ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end)

    on_exit(fn -> Telemetry.detach(id) end)

    path = Path.join(ctx.tmp, "photo.png")
    File.write!(path, "PNGCONTENT")

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        {200, _} =
          post_send(s.port, %{"chat_id" => 10, "text" => "hi", "file" => path}, [
            {"x-bridge-token", "topsecret2"}
          ])
      end)

    assert_receive {:telemetry, [:pi_dc_bridge, :send, :outbound], %{chars: 2, bytes: 10},
                    metadata},
                   2_000

    assert metadata.chat_id == 10
    assert metadata.source == :send_control
    assert metadata.filename == "photo.png"
    assert is_integer(metadata.message_id)
    refute inspect(metadata) =~ "topsecret2"
    refute inspect(metadata) =~ "PNGCONTENT"
    refute inspect(metadata) =~ path

    if log != "" do
      assert log =~ "filename=photo.png"
      assert log =~ "bytes=10"
      assert log =~ "message_id="
      refute log =~ "topsecret2"
      refute log =~ "PNGCONTENT"
    end
  end

  test "emits outbound telemetry without secrets", ctx do
    s = start_control(ctx, %{"SEND_CONTROL_TOKEN" => "topsecret"})
    test_pid = self()
    id = "send-test-#{System.unique_integer([:positive])}"

    :ok =
      Telemetry.attach(id, fn event, measurements, metadata ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end)

    on_exit(fn -> Telemetry.detach(id) end)

    {200, _} =
      post_send(s.port, %{"chat_id" => 10, "text" => "hello"}, [
        {"x-bridge-token", "topsecret"}
      ])

    assert_receive {:telemetry, [:pi_dc_bridge, :send, :outbound], %{chars: 5, bytes: 0},
                    metadata},
                   2_000

    assert metadata.chat_id == 10
    assert metadata.source == :send_control
    refute inspect(metadata) =~ "topsecret"
  end

  test "fully allowlisted group sends succeed; session keys are ignored untagged", ctx do
    s = start_control(ctx, %{"DC_ALLOWLIST" => "alice@example.org,bob@example.org"})

    {status, response} =
      post_send(s.port, %{"chat_id" => 21, "text" => "hello group", "session" => "bad name!"})

    assert status == 200, inspect(response)
    assert response["chat_id"] == 21
    refute Map.has_key?(response, "session")

    TestHelpers.wait_until!(fn -> send_msgs(ctx.dc_log) != [] end)
    assert send_msgs(ctx.dc_log) == [[1, 21, %{"text" => "hello group"}]]
  end

  test "empty group (no non-self members) is rejected for /send", ctx do
    s = start_control(ctx, %{"DC_ALLOWLIST" => "alice@example.org,bob@example.org"})
    {status, _} = post_send(s.port, %{"chat_id" => 22, "text" => "anyone?"})
    assert status == 403
    assert send_msgs(ctx.dc_log) == []
  end

  test "session key on /send does not tag text or add response fields", ctx do
    s = start_control(ctx)

    for payload <- [
          %{"chat_id" => 10, "text" => "plain", "session" => "work"},
          %{"chat_id" => 10, "text" => "null session", "session" => nil},
          %{"chat_id" => 10, "text" => "bad session", "session" => "bad name!"}
        ] do
      {status, response} = post_send(s.port, payload)
      assert status == 200, inspect(response)
      refute Map.has_key?(response, "session")
    end

    TestHelpers.wait_until!(fn -> length(send_msgs(ctx.dc_log)) >= 3 end)

    assert send_msgs(ctx.dc_log) == [
             [1, 10, %{"text" => "plain"}],
             [1, 10, %{"text" => "null session"}],
             [1, 10, %{"text" => "bad session"}]
           ]
  end

  test "POST /sessions creates group with default and custom names, registers and welcomes",
       ctx do
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org,carol@example.org"})

    {status, response} = post_sessions(s.port, %{})
    assert status == 200, inspect(response)
    assert response["ok"] == true
    assert response["name"] == "pi"
    chat_id = response["chat_id"]
    assert is_integer(chat_id) and chat_id > 0
    assert Inbox.registered_external?(s.inbox, chat_id, nil)

    # Existing alice contact (no isKeyContact field) is added; missing carol
    # is never created (modern core rejects address-only contacts in
    # encrypted groups) and instead joins via the returned QR code.
    assert dc_entries(ctx, "create_contact") == []
    assert response["join_qr"] == "delta://join/#{chat_id}"

    assert Enum.map(dc_entries(ctx, "create_group_chat"), & &1["params"]) == [[1, "pi", false]]

    add_params = Enum.map(dc_entries(ctx, "add_contact_to_chat"), & &1["params"])
    assert add_params == [[1, chat_id, 55]]

    group_qr_params =
      ctx
      |> dc_entries("get_chat_securejoin_qr_code")
      |> Enum.map(& &1["params"])
      |> Enum.reject(&(&1 == [1, nil]))

    assert group_qr_params == [[1, chat_id]]

    TestHelpers.wait_until!(fn -> send_msgs(ctx.dc_log) != [] end)
    [[1, ^chat_id, %{"text" => welcome}]] = send_msgs(ctx.dc_log)
    assert welcome =~ "pi"

    # Trimmed custom name.
    {status, response2} = post_sessions(s.port, %{"name" => "  My Project  "})
    assert status == 200
    assert response2["name"] == "My Project"
    assert response2["chat_id"] != chat_id
    assert Inbox.registered_external?(s.inbox, response2["chat_id"], nil)

    # Explicit null name defaults to "pi".
    {status, response3} = post_sessions(s.port, %{"name" => nil})
    assert status == 200
    assert response3["name"] == "pi"
  end

  test "POST /sessions validates name, allowlisted addresses and auth", ctx do
    s = start_control_with_inbox(ctx, %{"SEND_CONTROL_TOKEN" => "sekret"})

    for payload <- [
          %{"name" => ""},
          %{"name" => "   "},
          %{"name" => String.duplicate("a", 65)},
          %{"name" => "bad\x00name"},
          %{"name" => "bad\x1fname"},
          %{"name" => "bad\x7fname"},
          %{"name" => "a\tb"},
          %{"name" => 42},
          %{"name" => true}
        ] do
      {status, response} = post_sessions(s.port, payload, [{"x-bridge-token", "sekret"}])
      assert status == 400, "expected 400 for #{inspect(payload)}, got #{status}"
      assert response == %{"ok" => false, "error" => "invalid name"}
    end

    {status, _} = post_sessions(s.port, %{"name" => "ok"})
    assert status == 401

    {status, response} =
      post_sessions(s.port, %{"name" => String.duplicate("a", 64)}, [
        {"x-bridge-token", "sekret"}
      ])

    assert status == 200, inspect(response)
  end

  test "POST /sessions with numeric-only allowlist returns 400 no allowlisted address", ctx do
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "42"})
    {status, response} = post_sessions(s.port, %{})
    assert status == 400
    assert response == %{"ok" => false, "error" => "no allowlisted address"}
  end

  test "POST /sessions skips non-key contacts and returns join_qr", ctx do
    s =
      start_control_with_inbox(ctx, %{
        "DC_ALLOWLIST" => "bob@example.org,carol@example.org"
      })

    {status, response} = post_sessions(s.port, %{"name" => "invite only"})
    assert status == 200, inspect(response)
    chat_id = response["chat_id"]
    assert response["join_qr"] == "delta://join/#{chat_id}"
    assert Inbox.registered_external?(s.inbox, chat_id, nil)
    # Bob exists but isKeyContact=false; carol does not exist: neither added,
    # and no contact is created.
    assert dc_entries(ctx, "create_contact") == []
    assert dc_entries(ctx, "add_contact_to_chat") == []

    TestHelpers.wait_until!(fn -> send_msgs(ctx.dc_log) != [] end)
    [[1, ^chat_id, %{"text" => welcome}]] = send_msgs(ctx.dc_log)
    assert welcome =~ "invite only"
  end

  test "POST /sessions with no existing contact returns join_qr", ctx do
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "carol@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "carol only"})
    assert status == 200, inspect(response)
    assert response["join_qr"] == "delta://join/#{response["chat_id"]}"
    assert dc_entries(ctx, "create_contact") == []
    assert dc_entries(ctx, "add_contact_to_chat") == []
  end

  test "POST /sessions QR failure with no addable contact returns 500 and deletes the group",
       ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_chat_securejoin_qr_code"})
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "carol@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "no invite"})
    assert status == 500
    assert response == %{"ok" => false, "error" => "group invite unavailable"}
    chat_id = first_logged_chat_id(ctx, "get_chat_securejoin_qr_code")
    assert Enum.map(dc_entries(ctx, "delete_chat"), & &1["params"]) == [[1, chat_id]]
  end

  test "POST /sessions QR failure with an addable contact still returns 200 without join_qr",
       ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_chat_securejoin_qr_code"})
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "alice only"})
    assert status == 200, inspect(response)
    assert response["ok"] == true
    refute Map.has_key?(response, "join_qr")

    assert Enum.map(dc_entries(ctx, "add_contact_to_chat"), & &1["params"]) == [
             [1, response["chat_id"], 55]
           ]

    assert dc_entries(ctx, "delete_chat") == []
  end

  test "POST /sessions welcome failure deletes the created group", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "send_msg"})
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "welcome boom"})
    assert status == 500
    assert response == %{"ok" => false, "error" => "send failed"}
    chat_id = first_logged_chat_id(ctx, "get_chat_securejoin_qr_code")
    assert Enum.map(dc_entries(ctx, "delete_chat"), & &1["params"]) == [[1, chat_id]]
    refute Inbox.registered_external?(s.inbox, chat_id, nil)
  end

  test "POST /sessions register failure deletes the created group after welcome", ctx do
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    TestHelpers.stop_if_alive(s.inbox)
    {status, response} = post_sessions(s.port, %{"name" => "register boom"})
    assert status == 500
    assert response == %{"ok" => false, "error" => "inbox unavailable"}
    chat_id = first_logged_chat_id(ctx, "add_contact_to_chat")
    assert Enum.map(dc_entries(ctx, "delete_chat"), & &1["params"]) == [[1, chat_id]]
    # Welcome/promote runs before registration in the new order.
    assert Enum.map(send_msgs(ctx.dc_log), fn [1, id, _data] -> id end) == [chat_id]
  end

  test "POST /sessions get_contact RPC failure returns 500 before creating a group", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_contact"})
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "contact boom"})
    assert status == 500
    assert response == %{"ok" => false, "error" => "deltachat account not ready"}
    assert dc_entries(ctx, "create_group_chat") == []
    assert dc_entries(ctx, "delete_chat") == []
  end

  test "POST /sessions lookup RPC failure returns 500 before creating a group", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "lookup_contact_id_by_addr"})
    s = start_control_with_inbox(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "lookup boom"})
    assert status == 500
    assert response == %{"ok" => false, "error" => "deltachat account not ready"}
    assert dc_entries(ctx, "create_group_chat") == []
  end

  test "POST /sessions RPC failure returns 500", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "create_group_chat"})
    s = start_control_with_inbox(ctx)
    {status, response} = post_sessions(s.port, %{"name" => "boom"})
    assert status == 500
    assert response["ok"] == false
  end

  test "POST /sessions tracks only the created chat id", ctx do
    s = start_control_with_pg(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "tracked group"})
    assert status == 200, inspect(response)
    chat_id = response["chat_id"]
    assert ProvisionedGroups.tracked?(s.pg, chat_id)
    assert ProvisionedGroups.last_activity(s.pg, chat_id) == 1_000
    # Preloaded / human / allowlist chats are never tracked.
    for other <- [10, 20, 21, 40] do
      refute ProvisionedGroups.tracked?(s.pg, other)
    end

    decoded = Path.join(ctx.tmp, "pg-send-control.json") |> File.read!() |> Json.decode()
    assert decoded["groups"] == %{to_string(chat_id) => 1_000}
  end

  test "POST /sessions failed provisioning rollback removes tracking entry", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "send_msg"})
    s = start_control_with_pg(ctx, %{"DC_ALLOWLIST" => "alice@example.org"})
    {status, response} = post_sessions(s.port, %{"name" => "rollback group"})
    assert status == 500, inspect(response)
    chat_id = first_logged_chat_id(ctx, "get_chat_securejoin_qr_code")
    assert Enum.map(dc_entries(ctx, "delete_chat"), & &1["params"]) == [[1, chat_id]]
    refute ProvisionedGroups.tracked?(s.pg, chat_id)
    refute ProvisionedGroups.pruned?(s.pg, chat_id)

    decoded = Path.join(ctx.tmp, "pg-send-control.json") |> File.read!() |> Json.decode()
    refute Map.has_key?(decoded["groups"], to_string(chat_id))
    refute Map.has_key?(decoded["pruned"], to_string(chat_id))
  end

  test "activity touches from inbox/register/unregister/send update only tracked ids", ctx do
    s = start_control_with_pg(ctx)
    assert :ok = ProvisionedGroups.track(s.pg, 10)
    assert ProvisionedGroups.last_activity(s.pg, 10) == 1_000

    # GET /inbox?chat_id=
    set_pg_clock(s, 2_000)
    {status, _} = TestHelpers.http_request(s.port, "GET", "/inbox?chat_id=10&after=0")
    assert status == 200
    assert ProvisionedGroups.last_activity(s.pg, 10) == 2_000

    # GET /inbox?address= resolving to tracked chat 10 also touches
    set_pg_clock(s, 2_500)
    encoded = URI.encode_query(%{"address" => "alice@example.org"})
    {status, body} = TestHelpers.http_request(s.port, "GET", "/inbox?#{encoded}&after=0")
    assert status == 200
    assert Json.decode(body)["chat_id"] == 10
    assert ProvisionedGroups.last_activity(s.pg, 10) == 2_500

    # POST /inbox/register
    set_pg_clock(s, 3_000)

    {status, _} =
      TestHelpers.http_request(
        s.port,
        "POST",
        "/inbox/register",
        Json.encode!(%{"chat_id" => 10}),
        [{"content-type", "application/json"}]
      )

    assert status == 200
    assert ProvisionedGroups.last_activity(s.pg, 10) == 3_000

    # POST /inbox/unregister
    set_pg_clock(s, 4_000)

    {status, _} =
      TestHelpers.http_request(
        s.port,
        "POST",
        "/inbox/unregister",
        Json.encode!(%{"chat_id" => 10}),
        [{"content-type", "application/json"}]
      )

    assert status == 200
    assert ProvisionedGroups.last_activity(s.pg, 10) == 4_000

    # POST /send (chat_id form)
    set_pg_clock(s, 5_000)
    {status, _} = post_send(s.port, %{"chat_id" => 10, "text" => "touch via send"})
    assert status == 200
    assert ProvisionedGroups.last_activity(s.pg, 10) == 5_000

    # POST /send (address form resolves to 10)
    set_pg_clock(s, 5_500)
    {status, _} = post_send(s.port, %{"address" => "alice@example.org", "text" => "touch addr"})
    assert status == 200
    assert ProvisionedGroups.last_activity(s.pg, 10) == 5_500

    # Untracked id stays untracked through every endpoint.
    set_pg_clock(s, 9_999)
    {status, _} = TestHelpers.http_request(s.port, "GET", "/inbox?chat_id=999&after=0")
    assert status == 200

    {status, _} =
      TestHelpers.http_request(
        s.port,
        "POST",
        "/inbox/register",
        Json.encode!(%{"chat_id" => 999}),
        [{"content-type", "application/json"}]
      )

    assert status == 200
    refute ProvisionedGroups.tracked?(s.pg, 999)
    assert ProvisionedGroups.last_activity(s.pg, 999) == nil
  end

  test "GET /inbox pruned signal only for pruned chat_id form", ctx do
    s = start_control_with_pg(ctx)

    # Prune a tracked id via the sweeper (fake DC delete_chat succeeds).
    assert :ok = ProvisionedGroups.track(s.pg, 8_888)
    set_pg_clock(s, 10_000)
    assert %{pruned: [8_888], failed: []} = ProvisionedGroups.sweep_now(s.pg)
    # Track 10 only now so it is active (and its fake-DC chat untouched).
    assert :ok = ProvisionedGroups.track(s.pg, 10)
    assert ProvisionedGroups.pruned?(s.pg, 8_888)

    {status, body} = TestHelpers.http_request(s.port, "GET", "/inbox?chat_id=8888&after=0")
    assert status == 200
    decoded = Json.decode(body)
    assert decoded["pruned"] == true
    assert decoded["chat_id"] == 8_888
    assert decoded["messages"] == []

    # Active tracked id: no pruned key.
    {status, body} = TestHelpers.http_request(s.port, "GET", "/inbox?chat_id=10&after=0")
    assert status == 200
    refute Map.has_key?(Json.decode(body), "pruned")

    # Never-registered id: no pruned key.
    {status, body} = TestHelpers.http_request(s.port, "GET", "/inbox?chat_id=424242&after=0")
    assert status == 200
    refute Map.has_key?(Json.decode(body), "pruned")

    # Address form: no pruned key even though it resolves to a chat.
    encoded = URI.encode_query(%{"address" => "alice@example.org"})
    {status, body} = TestHelpers.http_request(s.port, "GET", "/inbox?#{encoded}&after=0")
    assert status == 200
    assert Json.decode(body)["chat_id"] == 10
    refute Map.has_key?(Json.decode(body), "pruned")
  end

  test "rejects requests whose Host header is not localhost or an IP literal", ctx do
    s = start_control(ctx)

    {status, _body} =
      TestHelpers.http_request(s.port, "GET", "/health", "", [{"host", "evil.example"}])

    assert status == 403

    {status, _body} =
      TestHelpers.http_request(s.port, "GET", "/health", "", [{"host", "localhost:4567"}])

    assert status == 200

    {status, _body} =
      TestHelpers.http_request(s.port, "GET", "/health", "", [{"host", "[::1]:4567"}])

    assert status == 200
  end

  test "file send rejects '..' traversal and junk after a bracketed host", ctx do
    s = start_control(ctx)
    real = Path.join(ctx.tmp, "real2.txt")
    File.write!(real, "data123")

    {status, response} =
      post_send(s.port, %{"chat_id" => 10, "file" => Path.join(ctx.tmp, "sub/../real2.txt")})

    assert status == 400
    assert response["error"] =~ ".."

    {status, _body} =
      TestHelpers.http_request(s.port, "GET", "/health", "", [{"host", "[::1]evil.example"}])

    assert status == 403
  end

  test "file send rejects paths containing a symlink", ctx do
    s = start_control(ctx)
    real = Path.join(ctx.tmp, "real.txt")
    File.write!(real, "data123")
    link = Path.join(ctx.tmp, "link.txt")
    File.ln_s!(real, link)

    {status, response} = post_send(s.port, %{"chat_id" => 10, "file" => link})
    assert status == 400
    assert response["error"] =~ "symlink"

    dir_link = Path.join(ctx.tmp, "dir-link")
    File.ln_s!(ctx.tmp, dir_link)
    nested = Path.join(dir_link, "real.txt")

    {status, response} = post_send(s.port, %{"chat_id" => 10, "file" => nested})
    assert status == 400
    assert response["error"] =~ "symlink"
  end
end
