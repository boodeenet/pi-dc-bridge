defmodule PiDcBridge.DCClientTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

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
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)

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

  test "fake dc server ignores partial .tmp incoming files", %{tmp: tmp, incoming: incoming} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    :ok = DCClient.subscribe(dc)

    # A writer still publishing (`.tmp` before its atomic rename) must be
    # ignored, not ingested/deleted — let the fake poll the directory a few
    # times, then confirm the complete file still ingests normally.
    File.mkdir_p!(incoming)
    partial = Path.join(incoming, "event-999999.json.tmp")
    File.write!(partial, "{partial")
    Process.sleep(200)
    assert File.exists?(partial)

    TestHelpers.write_incoming(
      incoming,
      TestHelpers.incoming(10, 601, "hello", "alice@example.org")
      |> Map.put("contextId", 1)
    )

    assert_receive {:dc_event, %{"event" => %{"kind" => "IncomingMsg", "msgId" => 601}}}, 3_000
  end

  test "reuses existing account on restart", %{tmp: tmp, log: log} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    assert DCClient.account_id(dc) == 1
    GenServer.stop(dc)
    Process.sleep(100)

    {:ok, dc2} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc2) end)
    assert DCClient.account_id(dc2) == 1

    entries = TestHelpers.log_entries(log)
    add_accounts = Enum.count(entries, &(&1["method"] == "add_account"))
    assert add_accounts == 1
    start_ios = Enum.count(entries, &(&1["method"] == "start_io"))
    assert start_ios == 2

    contact_qr_calls =
      Enum.count(entries, fn entry ->
        entry["method"] == "get_chat_securejoin_qr_code" and entry["params"] == [1, nil]
      end)

    assert contact_qr_calls == 2
  end

  test "logs contact securejoin QR for password-created account", %{tmp: tmp} do
    cfg = TestHelpers.make_config(tmp)

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        assert DCClient.account_id(dc) == 1
      end)

    assert captured =~ "deltachat account contact securejoin qr=delta://join/account"
    refute captured =~ "supersecret"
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
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    TestHelpers.wait_for_log(log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "import_backup"))
    end)

    entries = TestHelpers.log_entries(log)
    refute Enum.any?(entries, &(&1["method"] == "add_or_update_transport"))

    import = Enum.find(entries, &(&1["method"] == "import_backup"))
    assert import["params"] == [1, backup, nil]
  end

  test "download_full_message, save_msg_file and send_message with file", %{tmp: tmp, log: log} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)

    assert {:ok, msg_id} =
             DCClient.send_message(dc, 1, 10, "with file",
               file: "/tmp/out.txt",
               filename: "out.txt"
             )

    TestHelpers.wait_until!(fn ->
      Enum.any?(TestHelpers.log_entries(log), fn e ->
        e["method"] == "send_msg" and
          e["params"] == [
            1,
            10,
            %{"text" => "with file", "file" => "/tmp/out.txt", "filename" => "out.txt"}
          ]
      end)
    end)

    assert {:ok, nil} = DCClient.download_full_message(dc, 1, msg_id)

    dest = Path.join(tmp, "saved.bin")
    assert {:ok, nil} = DCClient.save_msg_file(dc, 1, msg_id, dest)
    assert File.exists?(dest)

    # real save_msg_file fails if destination exists; fake mirrors it
    assert {:error, {:rpc_error, _code, msg}} = DCClient.save_msg_file(dc, 1, msg_id, dest)
    assert msg =~ "already exists"

    assert {:error, _} = DCClient.download_full_message(dc, 1, 999_999)

    TestHelpers.wait_until!(fn ->
      entries = TestHelpers.log_entries(log)

      Enum.any?(
        entries,
        &(&1["method"] == "download_full_message" and &1["params"] == [1, msg_id])
      ) and
        Enum.any?(
          entries,
          &(&1["method"] == "save_msg_file" and &1["params"] == [1, msg_id, dest])
        )
    end)
  end

  test "call after DC stop returns error tuple", %{tmp: tmp} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    assert DCClient.account_id(dc) == 1
    GenServer.stop(dc)
    Process.sleep(50)
    assert {:error, _} = DCClient.call(dc, "get_message", [1, 1])
    assert {:error, _} = DCClient.account_id(dc)
    assert {:error, _} = DCClient.subscribe(dc)
    assert {:error, _} = DCClient.unsubscribe(dc)
    assert :ok = DCClient.subscribe_async(dc, self())
  end

  test "pending and queued callers both receive errors when DC stops", %{tmp: tmp, log: log} do
    TestHelpers.put_env(%{
      "FAKE_DC_DELAY_METHODS" => "send_msg",
      "FAKE_DC_DELAY_MS" => "800"
    })

    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    assert DCClient.account_id(dc) == 1

    t1 = Task.async(fn -> DCClient.send_message(dc, 1, 10, "first") end)

    TestHelpers.wait_until!(fn ->
      Enum.any?(TestHelpers.log_entries(log), &(&1["method"] == "send_msg"))
    end)

    t2 = Task.async(fn -> DCClient.send_message(dc, 1, 10, "second") end)

    TestHelpers.wait_until!(fn -> :queue.len(:sys.get_state(dc).queue) == 1 end)

    GenServer.stop(dc)

    assert {:error, _} = Task.await(t1, 3_000)
    assert {:error, _} = Task.await(t2, 3_000)
  end

  test "poll errors back off instead of tight looping and recover", %{
    tmp: tmp,
    log: log,
    incoming: incoming
  } do
    fail_file = Path.join(tmp, "fail-methods.txt")
    File.write!(fail_file, "get_next_event")
    TestHelpers.put_env(%{"FAKE_DC_FAIL_FILE" => fail_file})

    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1
    :ok = DCClient.subscribe(dc)

    Process.sleep(1_100)

    count =
      Enum.count(TestHelpers.log_entries(log), &(&1["method"] == "get_next_event"))

    assert count >= 2
    assert count < 10, "expected bounded poll retries, got #{count}"

    File.write!(fail_file, "")

    payload =
      TestHelpers.incoming(10, 601, "recovered", "alice@example.org")
      |> Map.put("contextId", 1)

    TestHelpers.write_incoming(incoming, payload)

    assert_receive {:dc_event, %{"event" => %{"kind" => "IncomingMsg", "msgId" => 601}}},
                   6_000
  end

  test "returns RPC errors to caller", %{tmp: tmp} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "get_message"})
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)

    assert {:error, {:rpc_error, -32000, "fake failure"}} = DCClient.get_message(dc, 1, 999)
  end

  test "create_group_chat, add_contact_to_chat and get_chat_securejoin_qr_code RPCs",
       %{tmp: tmp, log: log} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)

    contact_id = 42

    assert {:ok, chat_id} = DCClient.create_group_chat(dc, 1, "Team", false)
    assert is_integer(chat_id) and chat_id > 0

    assert {:ok, %{"chatType" => "Group", "name" => "Team"}} =
             DCClient.get_basic_chat_info(dc, 1, chat_id)

    assert {:ok, _} = DCClient.add_contact_to_chat(dc, 1, chat_id, contact_id)
    assert {:ok, contacts} = DCClient.get_chat_contacts(dc, 1, chat_id)
    assert 1 in contacts and contact_id in contacts

    assert {:ok, qr} = DCClient.get_chat_securejoin_qr_code(dc, 1, chat_id)
    assert qr == "delta://join/#{chat_id}"

    assert {:ok, _} = DCClient.delete_chat(dc, 1, chat_id)

    TestHelpers.wait_until!(fn ->
      entries = TestHelpers.log_entries(log)

      Enum.any?(
        entries,
        &(&1["method"] == "create_group_chat" and &1["params"] == [1, "Team", false])
      ) and
        Enum.any?(
          entries,
          &(&1["method"] == "add_contact_to_chat" and &1["params"] == [1, chat_id, contact_id])
        ) and
        Enum.any?(
          entries,
          &(&1["method"] == "get_chat_securejoin_qr_code" and
              &1["params"] == [1, chat_id])
        ) and
        Enum.any?(
          entries,
          &(&1["method"] == "delete_chat" and &1["params"] == [1, chat_id])
        )
    end)
  end

  test "provisions account from account_qr and logs address and contact QR", %{
    tmp: tmp,
    log: log
  } do
    qr = "DCACCOUNT:https://example.org/#qr-secret-token"
    preload = qr_preload(tmp)
    TestHelpers.put_env(%{"FAKE_DC_PRELOAD" => preload})

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => qr
      })

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        send(self(), {:qr_dc, dc})
        assert DCClient.account_id(dc) == 1
      end)

    assert_received {:qr_dc, dc}
    assert Process.alive?(dc)

    TestHelpers.wait_for_log(log, fn entries ->
      methods = Enum.map(entries, & &1["method"])

      "get_chat_securejoin_qr_code" in methods and "get_next_event" in methods
    end)

    entries = TestHelpers.log_entries(log)
    methods = Enum.map(entries, & &1["method"])

    expected_order = [
      "add_account",
      "add_transport_from_qr",
      "list_transports",
      "select_account",
      "start_io",
      "get_chat_securejoin_qr_code"
    ]

    indices = Enum.map(expected_order, fn method -> Enum.find_index(methods, &(&1 == method)) end)
    assert Enum.all?(indices, &is_integer/1)
    assert indices == Enum.sort(indices)

    assert Enum.find(entries, &(&1["method"] == "add_transport_from_qr"))["params"] == [1, qr]
    assert Enum.find(entries, &(&1["method"] == "list_transports"))["params"] == [1]
    assert Enum.find(entries, &(&1["method"] == "select_account"))["params"] == [1]
    assert Enum.find(entries, &(&1["method"] == "start_io"))["params"] == [1]

    assert Enum.find(entries, &(&1["method"] == "get_chat_securejoin_qr_code"))["params"] ==
             [1, nil]

    refute Enum.any?(entries, &(&1["method"] == "add_or_update_transport"))
    refute Enum.any?(entries, &(&1["method"] == "import_backup"))

    account_file = Path.join(cfg.data_dir, "account.id")
    assert File.read!(account_file) |> String.trim() == "1"
    assert File.stat!(account_file).mode |> Bitwise.band(0o777) == 0o600

    assert captured =~ "deltachat account configured addr=qr-bridge@example.org"
    assert captured =~ "deltachat account contact securejoin qr=delta://join/contact-qr"
    refute captured =~ "qr-secret-token"
  end

  test "account_qr startup succeeds when contact securejoin QR is unavailable", %{
    tmp: tmp,
    log: log
  } do
    preload = qr_preload(tmp)

    TestHelpers.put_env(%{
      "FAKE_DC_FAIL_METHODS" => "get_chat_securejoin_qr_code",
      "FAKE_DC_PRELOAD" => preload
    })

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#qr-secret-token"
      })

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        send(self(), {:qr_dc, dc})
        assert DCClient.account_id(dc) == 1
      end)

    assert_received {:qr_dc, dc}
    assert Process.alive?(dc)
    assert File.exists?(Path.join(cfg.data_dir, "account.id"))

    assert TestHelpers.wait_for_log(log, fn entries ->
             Enum.any?(entries, &(&1["method"] == "get_next_event"))
           end)

    assert captured =~ "deltachat account contact securejoin qr unavailable"
    refute captured =~ "qr-secret-token"
    assert Process.alive?(dc)
  end

  test "account_qr setup failure is token-free, cleans up, and does not persist account.id",
       %{tmp: tmp, log: log} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "add_transport_from_qr"})

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#qr-secret-token"
      })

    Process.flag(:trap_exit, true)

    captured =
      capture_log([level: :info], fn ->
        {:ok, pid} = TestHelpers.start_dc(cfg)
        send(self(), {:qr_dc_pid, pid})
      end)

    assert_received {:qr_dc_pid, pid}
    assert_receive {:EXIT, ^pid, {:dc_setup_failed, message}}, 3_000
    assert message =~ "add_transport_from_qr"
    refute message =~ "qr-secret-token"
    refute captured =~ "qr-secret-token"
    refute File.exists?(Path.join(cfg.data_dir, "account.id"))

    TestHelpers.wait_for_log(log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "remove_account"))
    end)

    entries = TestHelpers.log_entries(log)
    remove = Enum.find(entries, &(&1["method"] == "remove_account"))
    assert remove["params"] == [1]
    transport_idx = Enum.find_index(entries, &(&1["method"] == "add_transport_from_qr"))
    remove_idx = Enum.find_index(entries, &(&1["method"] == "remove_account"))
    assert remove_idx > transport_idx
  end

  test "remove_account cleanup failure preserves the original setup error token-free",
       %{tmp: tmp} do
    TestHelpers.put_env(%{
      "FAKE_DC_FAIL_METHODS" => "add_transport_from_qr,remove_account"
    })

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#qr-secret-token"
      })

    Process.flag(:trap_exit, true)

    captured =
      capture_log([level: :info], fn ->
        {:ok, pid} = TestHelpers.start_dc(cfg)
        send(self(), {:qr_dc_pid, pid})
        assert_receive {:EXIT, ^pid, {:dc_setup_failed, cleanup_message}}, 3_000
        send(self(), {:cleanup_message, cleanup_message})
      end)

    assert_received {:qr_dc_pid, _pid}
    assert_received {:cleanup_message, message}
    assert message =~ "add_transport_from_qr"
    refute message =~ "qr-secret-token"
    refute message =~ "remove_account"
    refute captured =~ "qr-secret-token"
    assert captured =~ "deltachat setup cleanup remove_account failed"
    refute File.exists?(Path.join(cfg.data_dir, "account.id"))
  end

  test "list_transports failure after add_transport_from_qr fails setup token-free and removes the new account",
       %{tmp: tmp, log: log} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "list_transports"})

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#qr-secret-token"
      })

    Process.flag(:trap_exit, true)

    captured =
      capture_log([level: :info], fn ->
        {:ok, pid} = TestHelpers.start_dc(cfg)
        send(self(), {:qr_dc_pid, pid})
      end)

    assert_received {:qr_dc_pid, pid}
    assert_receive {:EXIT, ^pid, {:dc_setup_failed, message}}, 3_000
    assert message =~ "list_transports"
    refute message =~ "qr-secret-token"
    refute captured =~ "qr-secret-token"
    refute File.exists?(Path.join(cfg.data_dir, "account.id"))

    entries = TestHelpers.log_entries(log)
    methods = Enum.map(entries, & &1["method"])
    assert "add_transport_from_qr" in methods
    assert "remove_account" in methods

    assert Enum.find_index(methods, &(&1 == "remove_account")) >
             Enum.find_index(methods, &(&1 == "add_transport_from_qr"))
  end

  test "empty contact securejoin QR logs unavailable but startup succeeds", %{
    tmp: tmp,
    log: log
  } do
    preload = Path.join(tmp, "empty-contact-qr-preload.json")

    File.write!(
      preload,
      PiDcBridge.Json.encode!(%{
        "config" => %{"contact_qr" => ""},
        "transports" => %{
          "1" => [%{"addr" => "qr-bridge@example.org", "password" => "fake-password"}]
        }
      })
    )

    TestHelpers.put_env(%{"FAKE_DC_PRELOAD" => preload})

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_ADDR" => nil,
        "DC_PASSWORD" => nil,
        "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#qr-secret-token"
      })

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        send(self(), {:qr_dc, dc})
        assert DCClient.account_id(dc) == 1
      end)

    assert_received {:qr_dc, dc}
    assert Process.alive?(dc)
    assert File.read!(Path.join(cfg.data_dir, "account.id")) |> String.trim() == "1"

    assert TestHelpers.wait_for_log(log, fn entries ->
             Enum.any?(entries, &(&1["method"] == "get_next_event"))
           end)

    assert captured =~ "deltachat account contact securejoin qr unavailable"
    refute captured =~ "qr-secret-token"
    refute Enum.any?(TestHelpers.log_entries(log), &(&1["method"] == "remove_account"))
  end

  test "password and backup both set provision in order without QR transport RPCs", %{
    tmp: tmp,
    log: log
  } do
    backup = Path.join(tmp, "both.backup")
    File.write!(backup, "not a real backup")

    cfg =
      TestHelpers.make_config(tmp, %{
        "DC_BACKUP" => backup
      })

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        send(self(), {:both_dc, dc})
        assert DCClient.account_id(dc) == 1
      end)

    assert_received {:both_dc, dc}
    assert Process.alive?(dc)
    assert File.read!(Path.join(cfg.data_dir, "account.id")) |> String.trim() == "1"

    TestHelpers.wait_for_log(log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "start_io"))
    end)

    methods =
      TestHelpers.log_entries(log)
      |> Enum.map(& &1["method"])
      |> Enum.filter(
        &(&1 in [
            "add_account",
            "add_or_update_transport",
            "import_backup",
            "select_account",
            "start_io",
            "add_transport_from_qr",
            "list_transports"
          ])
      )

    assert methods == [
             "add_account",
             "add_or_update_transport",
             "import_backup",
             "select_account",
             "start_io"
           ]

    refute captured =~ "supersecret"
  end

  test "existing account.id failing get_account_info warns and persists the new account",
       %{tmp: tmp, log: log} do
    preload = Path.join(tmp, "existing-fail-preload.json")
    File.write!(preload, PiDcBridge.Json.encode!(%{"next_account" => 9}))

    TestHelpers.put_env(%{
      "FAKE_DC_FAIL_METHODS" => "get_account_info",
      "FAKE_DC_PRELOAD" => preload
    })

    cfg = TestHelpers.make_config(tmp)
    File.mkdir_p!(cfg.data_dir)
    File.write!(Path.join(cfg.data_dir, "account.id"), "5\n")

    captured =
      capture_log([level: :info], fn ->
        {:ok, dc} = TestHelpers.start_dc(cfg)
        on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
        send(self(), {:existing_dc, dc})
        assert DCClient.account_id(dc) == 9
      end)

    assert_received {:existing_dc, dc}
    assert Process.alive?(dc)
    assert captured =~ "deltachat existing account check failed account_id=5"
    assert File.read!(Path.join(cfg.data_dir, "account.id")) |> String.trim() == "9"

    entries = TestHelpers.log_entries(log)
    assert Enum.count(entries, &(&1["method"] == "add_account")) == 1
    assert Enum.count(entries, &(&1["method"] == "remove_account")) == 0
    refute captured =~ "supersecret"
  end

  test "select_account failure fails setup token-free and deletes the newly created account",
       %{tmp: tmp, log: log} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "select_account"})
    cfg = TestHelpers.make_config(tmp)
    Process.flag(:trap_exit, true)

    captured =
      capture_log([level: :info], fn ->
        {:ok, pid} = TestHelpers.start_dc(cfg)
        send(self(), {:select_dc_pid, pid})
      end)

    assert_received {:select_dc_pid, pid}
    assert_receive {:EXIT, ^pid, {:dc_setup_failed, message}}, 3_000
    assert message =~ "select_account"
    refute message =~ "supersecret"
    refute captured =~ "supersecret"
    refute File.exists?(Path.join(cfg.data_dir, "account.id"))

    TestHelpers.wait_for_log(log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "remove_account"))
    end)
  end

  defp qr_preload(tmp) do
    preload = Path.join(tmp, "qr-preload-#{System.unique_integer([:positive])}.json")

    File.write!(
      preload,
      PiDcBridge.Json.encode!(%{
        "config" => %{"contact_qr" => "delta://join/contact-qr"},
        "transports" => %{
          "1" => [%{"addr" => "qr-bridge@example.org", "password" => "fake-password"}]
        }
      })
    )

    preload
  end
end
