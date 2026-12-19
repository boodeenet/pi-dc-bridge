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
end
