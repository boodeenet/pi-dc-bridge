defmodule PiDcBridge.BootstrapTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PiDcBridge.{Bootstrap, DCClient, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("bootstrap")
    on_exit(fn -> File.rm_rf(tmp) end)
    log = Path.join(tmp, "dc.log")
    TestHelpers.put_env(%{"FAKE_DC_LOG" => log})
    {:ok, tmp: tmp, log: log}
  end

  defp calls(log, method) do
    log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == method))
  end

  test "sends a first message to allowlisted addresses and skips numeric chat ids", %{
    tmp: tmp,
    log: log
  } do
    cfg = TestHelpers.make_config(tmp, %{"DC_ALLOWLIST" => "Alice@Example.org,42"})
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    captured =
      capture_log([level: :info], fn ->
        assert Bootstrap.run(cfg, dc) == :ok
      end)

    assert [%{"params" => [1, "alice@example.org", nil]}] = calls(log, "create_contact")
    assert [%{"params" => [1, 10]}] = calls(log, "create_chat_by_contact_id")
    assert [%{"params" => [1, 1010, false, false]}] = calls(log, "get_message_ids")

    assert [%{"params" => [1, 1010, %{"text" => text}]}] = calls(log, "send_msg")
    assert text =~ "pi-dc-bridge"

    assert captured =~
             "deltachat bootstrap first message sent address=alice@example.org chat_id=1010"

    refute captured =~ "supersecret"

    # Running again finds the existing contact, chat and message and does not send again.
    assert Bootstrap.run(cfg, dc) == :ok
    assert length(calls(log, "create_contact")) == 1
    assert length(calls(log, "create_chat_by_contact_id")) == 1
    assert length(calls(log, "send_msg")) == 1
    assert length(calls(log, "get_message_ids")) == 2
  end

  test "reuses an existing contact without a DM chat and sends once", %{tmp: tmp, log: log} do
    preload = Path.join(tmp, "existing-contact.json")

    File.write!(
      preload,
      PiDcBridge.Json.encode!(%{
        "contacts" => [
          %{
            "id" => 42,
            "address" => "alice@example.org",
            "name" => "Alice",
            "isKeyContact" => false
          }
        ]
      })
    )

    TestHelpers.put_env(%{"FAKE_DC_PRELOAD" => preload})
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    assert Bootstrap.run(cfg, dc) == :ok

    assert calls(log, "create_contact") == []
    assert [%{"params" => [1, 42]}] = calls(log, "create_chat_by_contact_id")
    assert [%{"params" => [1, 1042, %{"text" => text}]}] = calls(log, "send_msg")
    assert text =~ "pi-dc-bridge"
  end

  test "ignores Delta Chat info messages when checking for user messages", %{
    tmp: tmp,
    log: log
  } do
    preload = Path.join(tmp, "info-only-chat.json")

    File.write!(
      preload,
      PiDcBridge.Json.encode!(%{
        "contacts" => [
          %{
            "id" => 42,
            "address" => "alice@example.org",
            "name" => "Alice",
            "isKeyContact" => false
          }
        ],
        "chat_contacts" => %{"1042" => [1, 42]},
        "messages" => [
          %{
            "id" => 15,
            "chatId" => 1042,
            "fromId" => 1,
            "text" => "Messages are end-to-end encrypted.",
            "isInfo" => true
          }
        ]
      })
    )

    TestHelpers.put_env(%{"FAKE_DC_PRELOAD" => preload})
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    assert Bootstrap.run(cfg, dc) == :ok

    assert calls(log, "create_contact") == []
    assert calls(log, "create_chat_by_contact_id") == []
    assert [%{"params" => [1, 1042, false, false]}] = calls(log, "get_message_ids")
    assert [%{"params" => [1, 15]}] = calls(log, "get_message")
    assert [%{"params" => [1, 1042, %{"text" => text}]}] = calls(log, "send_msg")
    assert text =~ "pi-dc-bridge"
  end

  test "logs token-free failures per address and continues", %{tmp: tmp, log: log} do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "send_msg"})
    cfg = TestHelpers.make_config(tmp, %{"DC_ALLOWLIST" => "alice@example.org,bob@example.org"})
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    captured =
      capture_log([level: :info], fn ->
        assert Bootstrap.run(cfg, dc) == :ok
      end)

    assert captured =~ "deltachat bootstrap failed address=alice@example.org step=send_msg"
    assert captured =~ "deltachat bootstrap failed address=bob@example.org step=send_msg"
    refute captured =~ "supersecret"
    assert length(calls(log, "create_contact")) == 2
    assert length(calls(log, "send_msg")) == 2
  end

  test "runs once as a temporary GenServer child and stops normally", %{tmp: tmp, log: log} do
    cfg = TestHelpers.make_config(tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    assert DCClient.account_id(dc) == 1

    assert Bootstrap.child_spec(config: cfg, name: nil).restart == :temporary

    {:ok, pid} = Bootstrap.start_link(config: cfg, dc: dc, name: nil)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 3_000
    assert length(calls(log, "send_msg")) == 1
  end
end
