defmodule PiDcBridge.DCClientTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{DCClient, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("dc")
    on_exit(fn -> File.rm_rf(tmp) end)
    log = Path.join(tmp, "dc.log")
    incoming = Path.join(tmp, "incoming")
    TestHelpers.put_env(%{"FAKE_DC_LOG" => log, "FAKE_DC_INCOMING_DIR" => incoming})
    {:ok, tmp: tmp, log: log, incoming: incoming}
  end

  test "sets up account, serializes calls, and polls events", %{
    tmp: tmp,
    log: log,
    incoming: incoming
  } do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> if Process.alive?(dc), do: GenServer.stop(dc) end)

    assert DCClient.account_id(dc) == 1

    TestHelpers.wait_for_log(log, fn entries ->
      methods = Enum.map(entries, & &1["method"])
      "add_account" in methods and "start_io" in methods and "get_next_event" in methods
    end)

    entries = TestHelpers.log_entries(log)

    transport =
      Enum.find(entries, fn e -> e["method"] == "add_or_update_transport" end)

    assert transport["params"] == [
             1,
             %{"addr" => "bridge@example.org", "password" => "supersecret"}
           ]

    assert Enum.any?(entries, &(&1["method"] == "start_io" and &1["params"] == [1]))

    account_file = Path.join(cfg.data_dir, "account.id")
    assert File.read!(account_file) |> String.trim() == "1"
    assert File.stat!(account_file).mode |> Bitwise.band(0o777) == 0o600

    :ok = DCClient.subscribe(dc)

    payload =
      TestHelpers.incoming(10, 501, "hello", "alice@example.org")
      |> Map.put("contextId", 1)

    TestHelpers.write_incoming(incoming, payload)

    assert_receive {:dc_event,
                    %{
                      "contextId" => 1,
                      "event" => %{"kind" => "IncomingMsg", "chatId" => 10, "msgId" => 501}
                    }},
                   3_000

    # The poll loop continues after an event.
    TestHelpers.write_incoming(
      incoming,
      TestHelpers.incoming(10, 502, "again", "alice@example.org")
    )

    assert_receive {:dc_event, %{"event" => %{"kind" => "IncomingMsg", "msgId" => 502}}}, 3_000

    # Concurrent callers are serialized through the GenServer and all get replies.
    tasks =
      for i <- 1..10 do
        Task.async(fn -> DCClient.send_message(dc, 1, 10, "msg #{i}") end)
      end

    results = Enum.map(tasks, &Task.await(&1, 3_000))
    ids = Enum.map(results, fn {:ok, id} -> id end)
    assert length(ids) == 10
    assert Enum.uniq(ids) == ids
  end

  test "reuses existing account on restart", %{tmp: tmp, log: log} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    assert DCClient.account_id(dc) == 1
    GenServer.stop(dc)
    Process.sleep(100)

    {:ok, dc2} = TestHelpers.start_dc(cfg)
    on_exit(fn -> if Process.alive?(dc2), do: GenServer.stop(dc2) end)
    assert DCClient.account_id(dc2) == 1

    entries = TestHelpers.log_entries(log)
    add_accounts = Enum.count(entries, &(&1["method"] == "add_account"))
    assert add_accounts == 1
    start_ios = Enum.count(entries, &(&1["method"] == "start_io"))
    assert start_ios == 2
  end

  test "imports backup when backup is configured", %{tmp: tmp, log: log} do
    backup = Path.join(tmp, "profile.backup")
    File.write!(backup, "not a real backup")

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_PASSWORD" => nil,
        "DC_BACKUP" => backup
      })

    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> if Process.alive?(dc), do: GenServer.stop(dc) end)
    assert DCClient.account_id(dc) == 1

    TestHelpers.wait_for_log(log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "import_backup"))
    end)

    entries = TestHelpers.log_entries(log)
    refute Enum.any?(entries, &(&1["method"] == "add_or_update_transport"))

    import = Enum.find(entries, &(&1["method"] == "import_backup"))
    assert import["params"] == [1, backup, nil]
  end

  test "returns RPC errors to caller", %{tmp: tmp} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_message"})
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> if Process.alive?(dc), do: GenServer.stop(dc) end)

    assert {:error, {:rpc_error, -32000, "fake failure"}} = DCClient.get_message(dc, 1, 999)
  end
end
