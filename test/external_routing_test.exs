defmodule PiDcBridge.ExternalRoutingTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Inbox, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("external")
    on_exit(fn -> File.rm_rf(tmp) end)

    dc_log = Path.join(tmp, "dc.log")
    pi_log = Path.join(tmp, "pi.log")
    incoming = Path.join(tmp, "incoming")

    TestHelpers.put_env(%{
      "FAKE_DC_LOG" => dc_log,
      "FAKE_DC_INCOMING_DIR" => incoming,
      "FAKE_PI_LOG" => pi_log,
      "FAKE_PI_DELAY_MS" => "5"
    })

    {:ok, tmp: tmp, dc_log: dc_log, pi_log: pi_log, incoming: incoming}
  end

  defp start_stack(ctx, overrides \\ %{}, inbox_opts \\ []) do
    cfg = TestHelpers.make_config(ctx.tmp, overrides)
    {:ok, inbox} = Inbox.start_link(Keyword.merge([name: nil], inbox_opts))
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, router} = TestHelpers.start_router(cfg, dc, inbox: inbox)

    on_exit(fn ->
      TestHelpers.stop_all_chats()
      TestHelpers.stop_if_alive(router)
      TestHelpers.stop_if_alive(dc)
      TestHelpers.stop_if_alive(inbox)
    end)

    %{cfg: cfg, dc: dc, router: router, inbox: inbox}
  end

  defp inject(ctx, chat_id, msg_id, text, sender \\ "alice@example.org") do
    payload = TestHelpers.incoming(chat_id, msg_id, text, sender)
    TestHelpers.write_incoming(ctx.incoming, payload)
  end

  defp chat_pid(chat_id) do
    case Registry.lookup(PiDcBridge.ChatRegistry, {:chat, chat_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  test "routes external chat messages into the inbox without starting Chat or pi", ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_IDS" => "15"})

    inject(ctx, 15, 701, "hello from delta chat")

    TestHelpers.wait_until!(fn ->
      Inbox.fetch(stack.inbox, 15, 0).messages != []
    end)

    page = Inbox.fetch(stack.inbox, 15, 0)

    assert [%{seq: 1, msg_id: 701, text: "hello from delta chat", sender: "alice@example.org"}] =
             page.messages

    assert chat_pid(15) == nil
    assert DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "markseen_msgs"))
    end)

    assert Enum.any?(TestHelpers.log_entries(ctx.dc_log), fn entry ->
             entry["method"] == "markseen_msgs" and List.last(entry["params"]) == [701]
           end)

    refute File.exists?(ctx.pi_log)
  end

  test "external attachment gets feedback, is not pushed, and starts no Chat/pi", ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_IDS" => "15"})

    payload =
      TestHelpers.incoming(15, 730, "see attached", "alice@example.org",
        file: "/tmp/pic.png",
        filename: "pic.png",
        mime: "image/png",
        file_size: 3,
        file_content: "abc"
      )

    TestHelpers.write_incoming(ctx.incoming, payload)

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, fn e ->
        e["method"] == "send_msg" and hd(tl(e["params"])) == 15 and
          List.last(e["params"])["text"] == "attachments are not supported in external chats"
      end)
    end)

    Process.sleep(150)
    assert Inbox.fetch(stack.inbox, 15, 0).messages == []
    assert chat_pid(15) == nil
    assert DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []
    refute File.exists?(ctx.pi_log)

    assert Enum.any?(TestHelpers.log_entries(ctx.dc_log), fn e ->
             e["method"] == "markseen_msgs" and List.last(e["params"]) == [730]
           end)
  end

  test "router startup does not block on suspended DC and subscribes after resume", ctx do
    cfg = TestHelpers.make_config(ctx.tmp, %{"EXTERNAL_CHAT_IDS" => "15"})
    {:ok, inbox} = Inbox.start_link(name: nil)
    {:ok, dc} = TestHelpers.start_dc(cfg)

    on_exit(fn ->
      TestHelpers.stop_all_chats()
      TestHelpers.stop_if_alive(dc)
      TestHelpers.stop_if_alive(inbox)
    end)

    :sys.suspend(dc)
    task = Task.async(fn -> TestHelpers.start_router(cfg, dc, inbox: inbox) end)
    assert {:ok, router} = Task.await(task, 1_000)
    on_exit(fn -> TestHelpers.stop_if_alive(router) end)
    :sys.resume(dc)

    inject(ctx, 15, 790, "after resume")

    TestHelpers.wait_until!(fn ->
      Enum.map(Inbox.fetch(inbox, 15, 0).messages, & &1.text) == ["after resume"]
    end)
  end

  test "runtime registered external targets route to inbox without config", ctx do
    stack = start_stack(ctx)

    :ok = Inbox.register(stack.inbox, {:chat_id, 25})
    inject(ctx, 25, 751, "runtime id")

    TestHelpers.wait_until!(fn ->
      Enum.map(Inbox.fetch(stack.inbox, 25, 0).messages, & &1.text) == ["runtime id"]
    end)

    assert chat_pid(25) == nil

    :ok = Inbox.register(stack.inbox, {:address, "alice@example.org"})
    inject(ctx, 26, 752, "runtime address", "ALICE@example.org")

    TestHelpers.wait_until!(fn ->
      Enum.map(Inbox.fetch(stack.inbox, 26, 0).messages, & &1.text) == ["runtime address"]
    end)

    assert chat_pid(26) == nil
    assert DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []
    refute File.exists?(ctx.pi_log)
  end

  test "expired runtime registration falls back to normal Chat and pi", ctx do
    stack = start_stack(ctx, %{}, registration_ttl_ms: 60)

    :ok = Inbox.register(stack.inbox, {:chat_id, 27})
    Process.sleep(90)
    refute Inbox.registered_external?(stack.inbox, 27, nil)

    inject(ctx, 27, 753, "after expiry")

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, fn e ->
        e["method"] == "send_msg" and hd(tl(e["params"])) == 27 and
          List.last(e["params"])["text"] == "Echo: after expiry"
      end)
    end)

    assert chat_pid(27) != nil
    assert Inbox.fetch(stack.inbox, 27, 0).messages == []
  end

  test "normal chat ids still start Chat and pi while external ids stay inbox-only", ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_IDS" => "15"})

    inject(ctx, 15, 702, "external")
    inject(ctx, 10, 703, "normal")

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, fn e ->
        e["method"] == "send_msg" and hd(tl(e["params"])) == 10 and
          List.last(e["params"])["text"] == "Echo: normal"
      end)
    end)

    assert chat_pid(10) != nil
    assert chat_pid(15) == nil

    TestHelpers.wait_until!(fn ->
      Enum.map(Inbox.fetch(stack.inbox, 15, 0).messages, & &1.text) == ["external"]
    end)

    assert chat_pid(15) == nil
  end

  test "routes by sender external address regardless of chat id, without Chat/pi", ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_ADDRESSES" => "Alice@Example.ORG"})

    inject(ctx, 16, 711, "hello by address", "ALICE@example.org")

    TestHelpers.wait_until!(fn ->
      Inbox.fetch(stack.inbox, 16, 0).messages != []
    end)

    page = Inbox.fetch(stack.inbox, 16, 0)

    assert [%{seq: 1, msg_id: 711, text: "hello by address", sender: "alice@example.org"}] =
             page.messages

    assert page.chat_id == 16
    assert chat_pid(16) == nil
    assert DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []
    refute File.exists?(ctx.pi_log)

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "markseen_msgs"))
    end)
  end

  test "external address does not bypass the allowlist", ctx do
    # bob is configured as external by address but is not allowlisted.
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_ADDRESSES" => "bob@example.org"})

    inject(ctx, 17, 712, "from bob", "bob@example.org")

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "get_message"))
    end)

    Process.sleep(150)
    assert Inbox.fetch(stack.inbox, 17, 0).messages == []
    refute Enum.any?(TestHelpers.log_entries(ctx.dc_log), &(&1["method"] == "markseen_msgs"))
    assert chat_pid(17) == nil
    refute File.exists?(ctx.pi_log)
  end

  defp sent_texts(ctx, chat_id) do
    ctx.dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(fn e -> e["method"] == "send_msg" and hd(tl(e["params"])) == chat_id end)
    |> Enum.map(fn e -> List.last(e["params"])["text"] end)
  end

  test "single queue: plain text, /sessions and @foo are ordinary pushed text with no notices",
       ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_IDS" => "30"})
    :ok = Inbox.register(stack.inbox, {:chat_id, 30})

    inject(ctx, 30, 801, "hello plain")
    inject(ctx, 30, 802, "/sessions")
    inject(ctx, 30, 803, "@foo some text")
    inject(ctx, 30, 804, "@work hello work")

    TestHelpers.wait_until!(fn ->
      length(Inbox.fetch(stack.inbox, 30, 0).messages) == 4
    end)

    page = Inbox.fetch(stack.inbox, 30, 0)
    refute Map.has_key?(page, :session)

    assert Enum.map(page.messages, & &1.text) ==
             ["hello plain", "/sessions", "@foo some text", "@work hello work"]

    assert Enum.map(page.messages, & &1.seq) == [1, 2, 3, 4]
    assert chat_pid(30) == nil
    assert DynamicSupervisor.which_children(PiDcBridge.ChatSupervisor) == []
    refute File.exists?(ctx.pi_log)

    Process.sleep(120)
    assert sent_texts(ctx, 30) == []
  end

  test "non-allowlisted messages for external chat ids are ignored", ctx do
    stack = start_stack(ctx, %{"EXTERNAL_CHAT_IDS" => "15"})

    inject(ctx, 15, 704, "from bob", "bob@example.org")

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "get_message"))
    end)

    Process.sleep(150)
    assert Inbox.fetch(stack.inbox, 15, 0).messages == []
    refute Enum.any?(TestHelpers.log_entries(ctx.dc_log), &(&1["method"] == "markseen_msgs"))
    assert chat_pid(15) == nil
  end
end
