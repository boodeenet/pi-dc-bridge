defmodule PiDcBridge.SendControlTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Json, SendControl, Telemetry, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("send-control")
    on_exit(fn -> File.rm_rf(tmp) end)

    dc_log = Path.join(tmp, "dc.log")
    incoming = Path.join(tmp, "incoming")
    preload = Path.join(tmp, "preload.json")

    preload_data = %{
      "contacts" => [
        %{"id" => 55, "address" => "alice@example.org", "name" => "Alice"},
        %{"id" => 77, "address" => "bob@example.org", "name" => "Bob"}
      ],
      "chats" => [
        %{"id" => 10, "chatType" => "Single", "name" => "Alice"},
        %{"id" => 20, "chatType" => "Group", "name" => "Group chat"},
        %{"id" => 40, "chatType" => "single", "name" => "Alice lowercase"}
      ],
      "chat_contacts" => %{"10" => [1, 55], "20" => [1, 55, 77], "40" => [1, 55]}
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
      if Process.alive?(control), do: GenServer.stop(control)
      if Process.alive?(dc), do: GenServer.stop(dc)
    end)

    %{cfg: cfg, dc: dc, control: control, port: port}
  end

  defp post_send(port, payload, headers \\ []) do
    body = if is_binary(payload), do: payload, else: Json.encode!(payload)
    {status, response_body} = TestHelpers.http_request(port, "POST", "/send", body, headers)
    {status, Json.decode(response_body)}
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

  test "rejects address-derived group chat but keeps numeric allowlist group", ctx do
    # alice is allowlisted only; chat 20 is a group (preload chatType Group)
    # whose contacts include alice, so address-derived allowlisting must fail.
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

  test "session prefixes non-empty text before truncation and telemetry", ctx do
    s = start_control(ctx, %{"MAX_REPLY_CHARS" => "10"})
    test_pid = self()
    id = "send-session-#{System.unique_integer([:positive])}"

    :ok =
      Telemetry.attach(id, fn event, measurements, metadata ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end)

    on_exit(fn -> Telemetry.detach(id) end)

    {status, response} =
      post_send(s.port, %{
        "chat_id" => 10,
        "text" => String.duplicate("a", 50),
        "session" => " Work "
      })

    assert status == 200
    assert response["session"] == "work"

    TestHelpers.wait_until!(fn -> send_msgs(ctx.dc_log) != [] end)
    [[1, 10, %{"text" => sent_text}]] = send_msgs(ctx.dc_log)
    # Prefix is inserted before truncation, so truncation cuts the prefixed text.
    assert sent_text ==
             String.slice("[work] " <> String.duplicate("a", 50), 0, 10) <> "\n\u2026 (truncated)"

    assert String.starts_with?(sent_text, "[work] aaa")

    assert_receive {:telemetry, [:pi_dc_bridge, :send, :outbound], %{chars: chars}, _meta},
                   2_000

    assert chars == String.length(sent_text)
  end

  test "session prefix is omitted without session, present for explicit default, absent for file-only",
       ctx do
    s = start_control(ctx)
    path = Path.join(ctx.tmp, "note.txt")
    File.write!(path, "data")

    {200, resp} = post_send(s.port, %{"chat_id" => 10, "text" => "plain"})
    refute Map.has_key?(resp, "session")

    {200, resp} =
      post_send(s.port, %{"chat_id" => 10, "text" => "tagged", "session" => "default"})

    assert resp["session"] == "default"

    {200, resp} = post_send(s.port, %{"chat_id" => 10, "file" => path, "session" => "work"})
    assert resp["session"] == "work"
    assert resp["filename"] == "note.txt"

    {200, _resp} =
      post_send(s.port, %{
        "chat_id" => 10,
        "text" => "with file",
        "file" => path,
        "session" => "work"
      })

    # Whitespace-only text on a file-only send stays untagged.
    {200, resp} =
      post_send(s.port, %{
        "chat_id" => 10,
        "text" => "   ",
        "file" => path,
        "session" => "work"
      })

    assert resp["session"] == "work"

    TestHelpers.wait_until!(fn -> length(send_msgs(ctx.dc_log)) >= 5 end)

    assert send_msgs(ctx.dc_log) == [
             [1, 10, %{"text" => "plain"}],
             [1, 10, %{"text" => "[default] tagged"}],
             [1, 10, %{"text" => "", "file" => path, "filename" => "note.txt"}],
             [1, 10, %{"text" => "[work] with file", "file" => path, "filename" => "note.txt"}],
             [1, 10, %{"text" => "   ", "file" => path, "filename" => "note.txt"}]
           ]
  end

  test "invalid session on /send is 400 and sends nothing", ctx do
    s = start_control(ctx)

    # `nil` encodes as JSON `null`: an explicit null is invalid, unlike an
    # absent `session` key (legacy, covered by the tagging test above).
    for session <- ["", "   ", "bad name!", String.duplicate("a", 33), 42, true, nil] do
      {status, response} =
        post_send(s.port, %{"chat_id" => 10, "text" => "hi", "session" => session})

      assert status == 400, "expected 400 for session=#{inspect(session)}"
      assert response == %{"ok" => false, "error" => "invalid session"}
    end

    assert send_msgs(ctx.dc_log) == []
  end
end
