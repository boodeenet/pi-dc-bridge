defmodule PiDcBridge.InboxTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Inbox, Json, SendControl, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("inbox")
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, tmp: tmp}
  end

  defp start_inbox(opts \\ []) do
    {:ok, inbox} = Inbox.start_link(Keyword.merge([name: nil], opts))

    on_exit(fn ->
      if Process.alive?(inbox), do: GenServer.stop(inbox)
    end)

    inbox
  end

  defp start_control(ctx, inbox, overrides \\ %{}) do
    port = TestHelpers.free_port()

    overrides =
      Map.merge(
        %{"SEND_CONTROL_PORT" => to_string(port), "DC_ALLOWLIST" => "alice@example.org"},
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, overrides)
    {:ok, control} = SendControl.start_link(config: cfg, dc: nil, inbox: inbox, name: nil)

    on_exit(fn ->
      if Process.alive?(control), do: GenServer.stop(control)
    end)

    %{cfg: cfg, control: control, port: port}
  end

  defp get_inbox(port, chat_id, after_seq, headers \\ []) do
    path = "/inbox?chat_id=#{chat_id}&after=#{after_seq}"
    {status, body} = TestHelpers.http_request(port, "GET", path, "", headers)
    {status, Json.decode(body)}
  end

  defp get_inbox_raw(port, path, headers \\ []) do
    {status, body} = TestHelpers.http_request(port, "GET", path, "", headers)
    {status, Json.decode(body)}
  end

  defp get_inbox_address(port, address, after_seq, headers \\ []) do
    encoded = URI.encode_query(%{"address" => address})
    get_inbox_raw(port, "/inbox?#{encoded}&after=#{after_seq}", headers)
  end

  # Start control backed by the fake DC server with preloaded contacts/chats:
  # alice (55) has single chat 10; carol (66) is a known contact with no chat.
  defp start_control_with_dc(ctx, inbox, overrides) do
    dc_log = Path.join(ctx.tmp, "inbox-dc-#{System.unique_integer([:positive])}.log")
    preload = Path.join(ctx.tmp, "inbox-preload-#{System.unique_integer([:positive])}.json")

    File.write!(
      preload,
      Json.encode!(%{
        "contacts" => [
          %{"id" => 55, "address" => "alice@example.org", "name" => "Alice"},
          %{"id" => 66, "address" => "carol@example.org", "name" => "Carol"}
        ],
        "chat_contacts" => %{"10" => [1, 55]}
      })
    )

    TestHelpers.put_env(%{"FAKE_DC_LOG" => dc_log, "FAKE_DC_PRELOAD" => preload})

    port = TestHelpers.free_port()

    overrides =
      Map.merge(
        %{
          "SEND_CONTROL_PORT" => to_string(port),
          "DC_ALLOWLIST" => "alice@example.org,carol@example.org"
        },
        overrides
      )

    cfg = TestHelpers.make_config(ctx.tmp, overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, control} = SendControl.start_link(config: cfg, dc: dc, inbox: inbox, name: nil)

    on_exit(fn ->
      if Process.alive?(control), do: GenServer.stop(control)
      if Process.alive?(dc), do: GenServer.stop(dc)
    end)

    %{cfg: cfg, dc: dc, control: control, port: port, dc_log: dc_log}
  end

  defp dc_methods(dc_log), do: Enum.map(TestHelpers.log_entries(dc_log), & &1["method"])

  test "bounded inbox orders by sequence and filters after" do
    inbox = start_inbox(max_messages: 2)

    assert {:ok, %{seq: 1}} = Inbox.push(inbox, 10, %{msg_id: 101, text: "one", sender: "a@x"})
    assert {:ok, %{seq: 2}} = Inbox.push(inbox, 10, %{msg_id: 102, text: "two", sender: "a@x"})
    assert {:ok, %{seq: 3}} = Inbox.push(inbox, 20, %{msg_id: 201, text: "other", sender: "b@x"})
    assert {:ok, %{seq: 4}} = Inbox.push(inbox, 10, %{msg_id: 103, text: "three", sender: "a@x"})

    page = Inbox.fetch(inbox, 10, 0)
    assert page.chat_id == 10
    assert page.epoch == Inbox.epoch(inbox)
    assert Enum.map(page.messages, & &1.seq) == [2, 4]
    assert Enum.map(page.messages, & &1.msg_id) == [102, 103]
    assert Enum.map(page.messages, & &1.text) == ["two", "three"]
    assert Enum.map(page.messages, & &1.sender) == ["a@x", "a@x"]

    assert Enum.map(Inbox.fetch(inbox, 10, 2).messages, & &1.seq) == [4]
    assert Inbox.fetch(inbox, 10, 4).messages == []
    assert Enum.map(Inbox.fetch(inbox, 20, 0).messages, & &1.seq) == [3]
    assert Inbox.fetch(inbox, 99, 0).messages == []
  end

  test "registers and unregisters runtime external chat ids and addresses" do
    inbox = start_inbox()

    refute Inbox.registered_external?(inbox, 10, "alice@example.org")
    assert :ok = Inbox.register(inbox, {:chat_id, 10})
    assert :ok = Inbox.register(inbox, {:address, " Alice@Example.ORG "})
    assert Inbox.registered_external?(inbox, 10, nil)
    assert Inbox.registered_external?(inbox, "10", nil)
    assert Inbox.registered_external?(inbox, nil, "alice@example.org")
    assert Inbox.registered_external?(inbox, 99, "ALICE@example.org")
    refute Inbox.registered_external?(inbox, 99, "bob@example.org")
    refute Inbox.registered_external?(inbox, nil, nil)
    assert {:error, :invalid_address} = Inbox.register(inbox, {:address, "  "})
    assert {:error, :invalid_target} = Inbox.register(inbox, :bogus)

    assert :ok = Inbox.unregister(inbox, {:chat_id, 10})
    refute Inbox.registered_external?(inbox, 10, nil)
    assert Inbox.registered_external?(inbox, nil, "alice@example.org")

    assert :ok = Inbox.unregister(inbox, {:address, "Alice@Example.ORG"})
    refute Inbox.registered_external?(inbox, nil, "alice@example.org")
    assert :ok = Inbox.unregister(inbox, {:chat_id, 10})
    assert {:error, :invalid_address} = Inbox.unregister(inbox, {:address, "  "})
    assert {:error, :invalid_target} = Inbox.unregister(inbox, :bogus)
  end

  test "runtime registrations expire, refresh, persist mode 0600 and clear on unregister", ctx do
    path = Path.join(ctx.tmp, "external_registrations.json")

    inbox =
      start_inbox(
        storage_path: path,
        registration_ttl_ms: 80,
        persist_interval_ms: 0
      )

    assert :ok = Inbox.register(inbox, {:chat_id, 15})
    assert :ok = Inbox.register(inbox, {:address, "Alice@Example.ORG"})
    assert File.exists?(path)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Path.wildcard(Path.join(Path.dirname(path), ".tmp.*")) == []
    assert Path.wildcard(path <> ".tmp.*") == []

    Process.sleep(40)
    assert :ok = Inbox.register(inbox, {:chat_id, 15})
    Process.sleep(50)

    assert Inbox.registered_external?(inbox, 15, nil)
    refute Inbox.registered_external?(inbox, nil, "alice@example.org")

    GenServer.stop(inbox)

    inbox2 =
      start_inbox(
        storage_path: path,
        registration_ttl_ms: 5_000,
        persist_interval_ms: 0
      )

    assert Inbox.registered_external?(inbox2, 15, nil)
    refute Inbox.registered_external?(inbox2, nil, "alice@example.org")

    assert :ok = Inbox.unregister(inbox2, {:chat_id, 15})
    refute Inbox.registered_external?(inbox2, 15, nil)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Path.wildcard(path <> ".tmp.*") == []
    assert :ok = Inbox.register(inbox2, {:chat_id, 15})
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Path.wildcard(path <> ".tmp.*") == []
    assert :ok = Inbox.unregister(inbox2, {:chat_id, 15})
    GenServer.stop(inbox2)

    inbox3 =
      start_inbox(
        storage_path: path,
        registration_ttl_ms: 5_000,
        persist_interval_ms: 0
      )

    refute Inbox.registered_external?(inbox3, 15, nil)
  end

  test "two inbox instances have different epochs" do
    a = start_inbox()
    b = start_inbox()
    assert Inbox.epoch(a) != Inbox.epoch(b)
    assert Inbox.epoch(a) == Inbox.epoch(a)
  end

  test "HTTP GET /inbox returns epoch, messages and enforces token", ctx do
    inbox = start_inbox(max_messages: 3)
    c = start_control(ctx, inbox, %{"SEND_CONTROL_TOKEN" => "tok123"})

    Inbox.push(inbox, 10, %{msg_id: 501, text: "hi", sender: "alice@example.org"})
    Inbox.push(inbox, 10, %{msg_id: 502, text: "there", sender: "alice@example.org"})
    Inbox.push(inbox, 10, %{msg_id: 503, text: "lost", sender: "alice@example.org"})
    Inbox.push(inbox, 10, %{msg_id: 504, text: "last", sender: "alice@example.org"})

    {status, _} = get_inbox(c.port, 10, 0)
    assert status == 401

    {status, _} = get_inbox(c.port, 10, 0, [{"authorization", "Bearer wrong"}])
    assert status == 401

    {status, body} =
      get_inbox(c.port, 10, 0, [{"authorization", "Bearer tok123"}])

    assert status == 200
    assert body["chat_id"] == 10
    assert body["epoch"] == Inbox.epoch(inbox)

    assert Enum.map(body["messages"], & &1["seq"]) == [2, 3, 4]

    assert Enum.map(body["messages"], & &1["msg_id"]) == [502, 503, 504]
    assert Enum.map(body["messages"], & &1["text"]) == ["there", "lost", "last"]
    assert Enum.all?(body["messages"], &(&1["sender"] == "alice@example.org"))

    {status, body} =
      get_inbox(c.port, 10, 3, [{"x-bridge-token", "tok123"}])

    assert status == 200
    assert Enum.map(body["messages"], & &1["seq"]) == [4]

    {status, body} = get_inbox(c.port, 20, 0, [{"authorization", "Bearer tok123"}])
    assert status == 200
    assert body["messages"] == []
    refute inspect(body) =~ "tok123"
  end

  test "HTTP GET /inbox by address resolves existing chat and never creates one", ctx do
    inbox = start_inbox()
    c = start_control_with_dc(ctx, inbox, %{"SEND_CONTROL_TOKEN" => "tok123"})

    Inbox.push(inbox, 10, %{msg_id: 601, text: "hi alice", sender: "alice@example.org"})

    # Auth is enforced for address polling too.
    {status, _} = get_inbox_address(c.port, "alice@example.org", 0)
    assert status == 401

    {status, body} =
      get_inbox_address(c.port, "Alice@Example.ORG", 0, [{"authorization", "Bearer tok123"}])

    assert status == 200
    assert body["chat_id"] == 10
    assert body["epoch"] == Inbox.epoch(inbox)
    assert [%{"seq" => 1, "msg_id" => 601, "text" => "hi alice"}] = body["messages"]

    # Cursor works by address as well.
    {status, body} =
      get_inbox_address(c.port, "alice@example.org", 1, [{"authorization", "Bearer tok123"}])

    assert status == 200
    assert body["chat_id"] == 10
    assert body["messages"] == []

    # Known contact without a chat yet: 200 with chat_id null, no chat created.
    {status, body} =
      get_inbox_address(c.port, "carol@example.org", 0, [{"authorization", "Bearer tok123"}])

    assert status == 200
    assert body["chat_id"] == nil
    assert body["epoch"] == Inbox.epoch(inbox)
    assert body["messages"] == []

    # Unknown address: same null shape.
    {status, body} =
      get_inbox_address(c.port, "nobody@example.org", 0, [{"authorization", "Bearer tok123"}])

    assert status == 200
    assert body["chat_id"] == nil
    assert body["messages"] == []

    TestHelpers.wait_until!(fn -> "lookup_contact_id_by_addr" in dc_methods(c.dc_log) end)
    refute "create_chat_by_contact_id" in dc_methods(c.dc_log)
  end

  test "HTTP GET /inbox by address with no dc yet returns null chat_id", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox)

    {status, body} = get_inbox_address(c.port, "alice@example.org", 0)
    assert status == 200
    assert body["chat_id"] == nil
    assert body["epoch"] == Inbox.epoch(inbox)
    assert body["messages"] == []
  end

  test "HTTP GET /inbox validates address parameters", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox)

    for path <- [
          "/inbox?chat_id=10&address=alice%40example.org&after=0",
          "/inbox?address=&after=0",
          "/inbox?address=notanaddress&after=0",
          "/inbox?address=alice%40example.org",
          "/inbox?address=alice%40example.org&after=abc",
          "/inbox?address=alice%40example.org&after=-1",
          "/inbox?after=0"
        ] do
      {status, body} = get_inbox_raw(c.port, path)
      assert status == 400, "expected 400 for #{path}, got #{status}: #{inspect(body)}"
      assert body["ok"] == false
      assert is_binary(body["error"])
    end
  end

  test "HTTP POST /inbox/register registers targets, enforces auth and validates", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox, %{"SEND_CONTROL_TOKEN" => "tok-reg"})

    post_register = fn payload, headers ->
      body = if is_binary(payload), do: payload, else: Json.encode!(payload)

      {status, response_body} =
        TestHelpers.http_request(c.port, "POST", "/inbox/register", body, headers)

      {status, Json.decode(response_body)}
    end

    auth = [{"authorization", "Bearer tok-reg"}]

    {status, _} = post_register.(%{"chat_id" => 10}, [])
    assert status == 401

    {status, _} = post_register.(%{"chat_id" => 10}, [{"authorization", "Bearer wrong"}])
    assert status == 401

    {status, body} = post_register.(%{"chat_id" => 15}, auth)
    assert status == 200
    assert body == %{"ok" => true, "chat_id" => 15, "session" => "default"}
    assert Inbox.registered_external?(inbox, 15, nil)

    {status, body} = post_register.(%{"address" => " Alice@Example.ORG "}, auth)
    assert status == 200
    assert body == %{"ok" => true, "address" => "alice@example.org", "session" => "default"}
    assert Inbox.registered_external?(inbox, nil, "alice@example.org")

    for payload <- [
          %{"chat_id" => 10, "address" => "alice@example.org"},
          %{},
          %{"chat_id" => "abc"},
          %{"chat_id" => 0},
          %{"address" => ""},
          %{"address" => "not-an-address"}
        ] do
      {status, response} = post_register.(payload, auth)
      assert status == 400, "expected 400 for #{inspect(payload)}, got #{status}"
      assert response["ok"] == false
      assert is_binary(response["error"])
    end

    {status, _} = post_register.("{not json", auth)
    assert status == 400

    {status, _} = post_register.(%{"chat_id" => 16}, [])
    assert status == 401

    {status, _} = TestHelpers.http_request(c.port, "GET", "/inbox/register", "", auth)
    assert status == 404

    refute inspect(Inbox.fetch(inbox, 10, 0)) =~ "tok-reg"
  end

  test "HTTP POST /inbox/unregister removes targets, enforces auth and validates", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox, %{"SEND_CONTROL_TOKEN" => "tok-unreg"})

    post_unregister = fn payload, headers ->
      body = Json.encode!(payload)

      {status, response_body} =
        TestHelpers.http_request(c.port, "POST", "/inbox/unregister", body, headers)

      {status, Json.decode(response_body)}
    end

    auth = [{"authorization", "Bearer tok-unreg"}]

    assert :ok = Inbox.register(inbox, {:chat_id, 15})
    assert :ok = Inbox.register(inbox, {:address, "alice@example.org"})

    {status, _} = post_unregister.(%{"chat_id" => 15}, [])
    assert status == 401

    {status, body} = post_unregister.(%{"chat_id" => 15}, auth)
    assert status == 200
    assert body == %{"ok" => true, "chat_id" => 15, "session" => "default"}
    refute Inbox.registered_external?(inbox, 15, nil)
    assert Inbox.registered_external?(inbox, nil, "alice@example.org")

    {status, body} = post_unregister.(%{"address" => " Alice@Example.ORG "}, auth)
    assert status == 200
    assert body == %{"ok" => true, "address" => "alice@example.org", "session" => "default"}
    refute Inbox.registered_external?(inbox, nil, "alice@example.org")

    for payload <- [
          %{"chat_id" => 10, "address" => "alice@example.org"},
          %{},
          %{"chat_id" => "abc"},
          %{"chat_id" => 0},
          %{"address" => ""},
          %{"address" => "not-an-address"}
        ] do
      {status, response} = post_unregister.(payload, auth)
      assert status == 400, "expected 400 for #{inspect(payload)}, got #{status}"
      assert response["ok"] == false
      assert is_binary(response["error"])
    end

    {status, _} = post_unregister.(%{"chat_id" => 16}, [])
    assert status == 401

    {status, _} = TestHelpers.http_request(c.port, "GET", "/inbox/unregister", "", auth)
    assert status == 404
  end

  test "HTTP GET /inbox validates parameters and keeps health/send working", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox)

    for path <- [
          "/inbox",
          "/inbox?chat_id=10",
          "/inbox?after=0",
          "/inbox?chat_id=&after=0",
          "/inbox?chat_id=abc&after=0",
          "/inbox?chat_id=10&after=abc",
          "/inbox?chat_id=10&after=-1",
          "/inbox?chat_id=0&after=0"
        ] do
      {status, body} = TestHelpers.http_request(c.port, "GET", path, "", [])
      decoded = Json.decode(body)
      assert status == 400, "expected 400 for #{path}, got #{status}: #{body}"
      assert decoded["ok"] == false
      assert is_binary(decoded["error"])
    end

    {status, body} = TestHelpers.http_request(c.port, "GET", "/health", "", [])
    assert status == 200
    assert Json.decode(body)["ok"] == true

    {status, _} = TestHelpers.http_request(c.port, "POST", "/inbox", "{}", [])
    assert status == 404

    {status, _} = TestHelpers.http_request(c.port, "GET", "/nope", "", [])
    assert status == 404
  end

  test "queues are isolated per session with global monotonic seq" do
    inbox = start_inbox()

    assert {:ok, %{seq: 1}} =
             Inbox.push(inbox, 10, %{msg_id: 1, text: "default one", sender: "a@x"})

    assert {:ok, %{seq: 2}} =
             Inbox.push(inbox, 10, %{msg_id: 2, text: "work one", sender: "a@x"}, "work")

    assert {:ok, %{seq: 3}} =
             Inbox.push(inbox, 10, %{msg_id: 3, text: "work two", sender: "a@x"}, " Work ")

    assert {:error, :invalid_session} =
             Inbox.push(inbox, 10, %{msg_id: 4, text: "bad", sender: "a@x"}, "bad name!")

    default_page = Inbox.fetch(inbox, 10, 0)
    assert default_page.session == "default"
    assert Enum.map(default_page.messages, & &1.text) == ["default one"]

    work_page = Inbox.fetch(inbox, 10, 0, "work")
    assert work_page.session == "work"
    assert work_page.chat_id == 10
    assert Enum.map(work_page.messages, & &1.seq) == [2, 3]
    assert Enum.map(work_page.messages, & &1.text) == ["work one", "work two"]
    assert Enum.map(Inbox.fetch(inbox, 10, 2, "work").messages, & &1.text) == ["work two"]
    assert Inbox.fetch(inbox, 10, 0, "other").messages == []
  end

  test "registrations are per session including expiry and active_sessions" do
    inbox = start_inbox(registration_ttl_ms: 80)

    assert :ok = Inbox.register(inbox, {:chat_id, 10})
    assert :ok = Inbox.register(inbox, {:chat_id, 10}, "work")
    assert :ok = Inbox.register(inbox, {:address, "alice@example.org"}, "other")

    assert Inbox.registered_external?(inbox, 10, nil)
    assert Inbox.registered_external?(inbox, 10, nil, "work")
    assert Inbox.registered_external?(inbox, 10, nil, "default")
    refute Inbox.registered_external?(inbox, 10, nil, "other")
    assert Inbox.registered_external?(inbox, nil, "alice@example.org", "other")
    refute Inbox.registered_external?(inbox, nil, "alice@example.org", "work")
    refute Inbox.registered_external?(inbox, 10, nil, "bad name!")

    assert Inbox.active_sessions(inbox, 10, "alice@example.org") == ["default", "other", "work"]
    assert Inbox.active_sessions(inbox, 10, nil) == ["default", "work"]
    assert Inbox.active_sessions(inbox, nil, "alice@example.org") == ["other"]
    assert Inbox.active_sessions(inbox, 99, "bob@example.org") == []

    assert {:error, :invalid_session} = Inbox.register(inbox, {:chat_id, 10}, "bad name!")
    assert {:error, :invalid_session} = Inbox.unregister(inbox, {:chat_id, 10}, "bad name!")

    assert :ok = Inbox.unregister(inbox, {:chat_id, 10}, "work")
    refute Inbox.registered_external?(inbox, 10, nil, "work")
    assert Inbox.registered_external?(inbox, 10, nil, "default")
    assert Inbox.active_sessions(inbox, 10, nil) == ["default"]

    # Refresh only default; work/other expire on their own TTLs.
    Process.sleep(50)
    assert :ok = Inbox.register(inbox, {:chat_id, 10})
    Process.sleep(50)
    assert Inbox.registered_external?(inbox, 10, nil, "default")
    refute Inbox.registered_external?(inbox, nil, "alice@example.org", "other")
    assert Inbox.active_sessions(inbox, 10, "alice@example.org") == ["default"]
  end

  test "persistence writes v2 per-session shape mode 0600 and reloads", ctx do
    path = Path.join(ctx.tmp, "external_registrations_v2.json")

    inbox = start_inbox(storage_path: path, persist_interval_ms: 0)
    assert :ok = Inbox.register(inbox, {:chat_id, 15}, "work")
    assert :ok = Inbox.register(inbox, {:chat_id, 15})
    assert :ok = Inbox.register(inbox, {:address, "alice@example.org"}, "work")

    decoded = path |> File.read!() |> Json.decode()
    assert decoded["version"] == 2
    assert Map.keys(decoded["chat_ids"]["15"]) |> Enum.sort() == ["default", "work"]
    assert is_integer(decoded["chat_ids"]["15"]["work"])
    assert Map.has_key?(decoded["addresses"]["alice@example.org"], "work")
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

    GenServer.stop(inbox)

    inbox2 = start_inbox(storage_path: path, persist_interval_ms: 0)
    assert Inbox.registered_external?(inbox2, 15, nil, "work")
    assert Inbox.registered_external?(inbox2, 15, nil, "default")
    assert Inbox.active_sessions(inbox2, 15, "alice@example.org") == ["default", "work"]

    assert :ok = Inbox.unregister(inbox2, {:chat_id, 15}, "work")
    refute Inbox.registered_external?(inbox2, 15, nil, "work")
    assert Inbox.registered_external?(inbox2, 15, nil, "default")
  end

  test "legacy persistence format migrates to default session and rewrites v2", ctx do
    path = Path.join(ctx.tmp, "external_registrations_legacy.json")
    future = System.system_time(:millisecond) + 60_000

    File.write!(
      path,
      Json.encode!(%{
        "addresses" => %{"alice@example.org" => future},
        "chat_ids" => %{"16" => future, "17" => %{"work" => future, "bad name!" => future}}
      })
    )

    inbox = start_inbox(storage_path: path, persist_interval_ms: 0)
    assert Inbox.registered_external?(inbox, nil, "alice@example.org", "default")
    assert Inbox.registered_external?(inbox, 16, nil, "default")
    assert Inbox.registered_external?(inbox, 17, nil, "work")
    refute Inbox.registered_external?(inbox, 17, nil, "default")
    assert Inbox.active_sessions(inbox, 17, "alice@example.org") == ["default", "work"]

    # Any persist (even an idempotent unregister) rewrites the file as v2.
    assert :ok = Inbox.unregister(inbox, {:chat_id, 99}, "work")
    decoded = path |> File.read!() |> Json.decode()
    assert decoded["version"] == 2
    assert decoded["chat_ids"]["16"]["default"] == future
    assert decoded["addresses"]["alice@example.org"]["default"] == future
    refute inspect(decoded) =~ "bad name"
  end

  test "re-registering after expiry force-persists immediately", ctx do
    path = Path.join(ctx.tmp, "external_registrations_reregister.json")

    # Long persist interval: only a forced persist (a registration that did
    # not exist after pruning expired entries) writes the file promptly.
    inbox =
      start_inbox(
        storage_path: path,
        registration_ttl_ms: 80,
        persist_interval_ms: 60_000
      )

    assert :ok = Inbox.register(inbox, {:chat_id, 15}, "work")

    first_expiry = Json.decode(File.read!(path))["chat_ids"]["15"]["work"]

    assert is_integer(first_expiry)

    Process.sleep(110)
    refute Inbox.registered_external?(inbox, 15, nil, "work")

    # The expired entry still sits in the file with its old expiry; the
    # re-registration must rewrite it now, not after the persist interval.
    assert :ok = Inbox.register(inbox, {:chat_id, 15}, "work")
    assert Inbox.registered_external?(inbox, 15, nil, "work")

    second_expiry = Json.decode(File.read!(path))["chat_ids"]["15"]["work"]

    assert second_expiry > first_expiry
  end

  test "unknown persistence version is ignored safely", ctx do
    path = Path.join(ctx.tmp, "external_registrations_unknown.json")
    future = System.system_time(:millisecond) + 60_000

    File.write!(
      path,
      Json.encode!(%{"version" => 99, "chat_ids" => %{"16" => future}, "addresses" => %{}})
    )

    inbox = start_inbox(storage_path: path, persist_interval_ms: 0)
    refute Inbox.registered_external?(inbox, 16, nil)
    assert Inbox.active_sessions(inbox, 16, nil) == []
  end

  test "HTTP session params echo/default and invalid session is 400 everywhere", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox)

    post = fn path, payload ->
      {status, body} =
        TestHelpers.http_request(c.port, "POST", path, Json.encode!(payload), [])

      {status, Json.decode(body)}
    end

    assert {200, body} = post.("/inbox/register", %{"chat_id" => 15, "session" => " Work "})
    assert body == %{"ok" => true, "chat_id" => 15, "session" => "work"}
    assert Inbox.registered_external?(inbox, 15, nil, "work")
    refute Inbox.registered_external?(inbox, 15, nil, "default")

    assert {200, body} = post.("/inbox/register", %{"address" => "alice@example.org"})
    assert body["session"] == "default"

    Inbox.push(inbox, 10, %{msg_id: 1, text: "legacy", sender: "alice@example.org"})
    Inbox.push(inbox, 10, %{msg_id: 2, text: "work msg", sender: "alice@example.org"}, "work")

    assert {200, body} = get_inbox_raw(c.port, "/inbox?chat_id=10&after=0")
    assert body["session"] == "default"
    assert Enum.map(body["messages"], & &1["text"]) == ["legacy"]

    assert {200, body} = get_inbox_raw(c.port, "/inbox?chat_id=10&after=0&session=work")
    assert body["session"] == "work"
    assert Enum.map(body["messages"], & &1["text"]) == ["work msg"]

    # By-address null-chat response carries the session (default or explicit).
    assert {200, body} =
             get_inbox_address(c.port, "alice@example.org", 0)

    assert body["chat_id"] == nil
    assert body["session"] == "default"

    assert {200, body} =
             get_inbox_raw(c.port, "/inbox?address=alice%40example.org&after=0&session=work")

    assert body["chat_id"] == nil
    assert body["session"] == "work"

    for {path, payload} <- [
          {"/inbox/register", %{"chat_id" => 15, "session" => "bad name!"}},
          {"/inbox/register", %{"chat_id" => 15, "session" => ""}},
          {"/inbox/register", %{"chat_id" => 15, "session" => 42}},
          {"/inbox/unregister", %{"chat_id" => 15, "session" => "bad name!"}},
          {"/inbox/unregister", %{"chat_id" => 15, "session" => "  "}}
        ] do
      assert {400, body} = post.(path, payload)
      assert body == %{"ok" => false, "error" => "invalid session"}
    end

    for path <- [
          "/inbox?chat_id=10&after=0&session=",
          "/inbox?chat_id=10&after=0&session=bad%20name!",
          "/inbox?address=alice%40example.org&after=0&session=bad%20name!"
        ] do
      assert {400, body} = get_inbox_raw(c.port, path)
      assert body == %{"ok" => false, "error" => "invalid session"}
    end

    assert {200, body} = post.("/inbox/unregister", %{"chat_id" => 15, "session" => "work"})
    assert body == %{"ok" => true, "chat_id" => 15, "session" => "work"}
    refute Inbox.registered_external?(inbox, 15, nil, "work")
  end

  test "explicit null session is 400 on register, inbox and send", ctx do
    inbox = start_inbox()
    c = start_control(ctx, inbox)

    # `session: null` in JSON is an explicit (invalid) value, not the legacy
    # absent key, so every session-aware endpoint rejects it.
    for {method, path, payload} <- [
          {"POST", "/inbox/register", %{"chat_id" => 15, "session" => nil}},
          {"POST", "/inbox/unregister", %{"chat_id" => 15, "session" => nil}},
          {"POST", "/send", %{"chat_id" => 15, "text" => "hi", "session" => nil}}
        ] do
      {status, body} =
        TestHelpers.http_request(c.port, method, path, Json.encode!(payload), [])

      assert status == 400, "expected 400 for #{path} session=null, got #{status}"
      assert Json.decode(body) == %{"ok" => false, "error" => "invalid session"}
    end

    refute Inbox.registered_external?(inbox, 15, nil, "default")

    # Query-string inbox: an explicitly present but empty `session=` is the
    # query equivalent of an explicit invalid value (never legacy-absent).
    assert {400, body} = get_inbox_raw(c.port, "/inbox?chat_id=10&after=0&session=")
    assert body == %{"ok" => false, "error" => "invalid session"}

    # Absent session stays legacy on the same endpoints.
    {status, raw} =
      TestHelpers.http_request(
        c.port,
        "POST",
        "/inbox/register",
        Json.encode!(%{"chat_id" => 15}),
        []
      )

    assert status == 200
    assert Json.decode(raw) == %{"ok" => true, "chat_id" => 15, "session" => "default"}
  end
end
