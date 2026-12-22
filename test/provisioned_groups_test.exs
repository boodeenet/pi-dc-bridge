defmodule PiDcBridge.ProvisionedGroupsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PiDcBridge.{Config, Inbox, Json, ProvisionedGroups, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("provisioned-groups")
    on_exit(fn -> File.rm_rf(tmp) end)

    dc_log = Path.join(tmp, "dc.log")
    incoming = Path.join(tmp, "incoming")
    preload = Path.join(tmp, "preload.json")
    fail_file = Path.join(tmp, "fail.txt")
    File.write!(fail_file, "")

    File.write!(
      preload,
      Json.encode!(%{
        "contacts" => [%{"id" => 55, "address" => "alice@example.org", "name" => "Alice"}],
        "chats" => [%{"id" => 10, "chatType" => "Single", "name" => "Alice"}],
        "chat_contacts" => %{"10" => [1, 55]}
      })
    )

    TestHelpers.put_env(%{
      "FAKE_DC_LOG" => dc_log,
      "FAKE_DC_INCOMING_DIR" => incoming,
      "FAKE_DC_PRELOAD" => preload,
      "FAKE_DC_FAIL_FILE" => fail_file
    })

    {:ok, tmp: tmp, dc_log: dc_log, fail_file: fail_file}
  end

  defp start_clock(initial) do
    {:ok, agent} = Agent.start_link(fn -> initial end)
    on_exit(fn -> TestHelpers.stop_if_alive(agent) end)
    clock = fn -> Agent.get(agent, & &1) end
    {agent, clock}
  end

  defp set_clock(agent, value), do: Agent.update(agent, fn _ -> value end)

  defp start_pg(opts) do
    {:ok, pg} = ProvisionedGroups.start_link(Keyword.merge([name: nil], opts))

    on_exit(fn -> TestHelpers.stop_if_alive(pg) end)
    pg
  end

  defp start_dc(ctx) do
    cfg = TestHelpers.make_config(ctx.tmp)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    on_exit(fn -> TestHelpers.stop_if_alive(dc) end)
    {cfg, dc}
  end

  defp wait_until(fun, attempts \\ 60) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(50)
        wait_until(fun, attempts - 1)
    end
  end

  defp dc_delete_params(ctx) do
    ctx.dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == "delete_chat"))
    |> Enum.map(& &1["params"])
  end

  test "track/touch/tracked?/last_activity only affect tracked ids", ctx do
    {clock_agent, clock} = start_clock(1_000)
    path = Path.join(ctx.tmp, "pg.json")
    pg = start_pg(storage_path: path, ttl_ms: 10_000, clock: clock, persist_interval_ms: 0)

    refute ProvisionedGroups.tracked?(pg, 100)
    assert ProvisionedGroups.last_activity(pg, 100) == nil

    # touch is a no-op for untracked ids
    assert :ok = ProvisionedGroups.touch(pg, 100)
    refute ProvisionedGroups.tracked?(pg, 100)

    # invalid ids ignored
    assert :ok = ProvisionedGroups.track(pg, 0)
    assert :ok = ProvisionedGroups.track(pg, -5)
    refute ProvisionedGroups.tracked?(pg, 0)

    assert :ok = ProvisionedGroups.track(pg, 100)
    assert ProvisionedGroups.tracked?(pg, 100)
    assert ProvisionedGroups.last_activity(pg, 100) == 1_000
    refute ProvisionedGroups.tracked?(pg, 101)

    set_clock(clock_agent, 2_500)
    assert :ok = ProvisionedGroups.touch(pg, 100)
    assert ProvisionedGroups.last_activity(pg, 100) == 2_500

    # touch on untracked id does not create it
    assert :ok = ProvisionedGroups.touch(pg, 101)
    refute ProvisionedGroups.tracked?(pg, 101)
    assert ProvisionedGroups.last_activity(pg, 101) == nil

    # track refreshes activity
    set_clock(clock_agent, 3_000)
    assert :ok = ProvisionedGroups.track(pg, 100)
    assert ProvisionedGroups.last_activity(pg, 100) == 3_000
  end

  test "persistence under data_dir: mode 0600, no secrets, survives restart; remove persists",
       ctx do
    {clock_agent, clock} = start_clock(5_000)
    cfg = TestHelpers.make_config(ctx.tmp)
    path = Path.join(cfg.data_dir, "provisioned_groups.json")

    pg =
      start_pg(
        config: cfg,
        clock: clock,
        persist_interval_ms: 0
      )

    assert :ok = ProvisionedGroups.track(pg, 100)
    assert :ok = ProvisionedGroups.track(pg, 200)
    assert File.exists?(path)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Path.wildcard(path <> ".tmp.*") == []

    decoded = path |> File.read!() |> Json.decode()
    assert decoded["version"] == 1
    assert decoded["groups"] == %{"100" => 5_000, "200" => 5_000}
    assert decoded["pruned"] == %{}
    raw = File.read!(path)
    refute raw =~ "supersecret"
    refute raw =~ "password"
    refute raw =~ "token"

    set_clock(clock_agent, 6_000)
    assert :ok = ProvisionedGroups.touch(pg, 100)
    TestHelpers.stop_if_alive(pg)

    pg2 = start_pg(config: cfg, clock: clock, persist_interval_ms: 0)
    assert ProvisionedGroups.tracked?(pg2, 100)
    assert ProvisionedGroups.last_activity(pg2, 100) == 6_000
    assert ProvisionedGroups.tracked?(pg2, 200)

    assert :ok = ProvisionedGroups.remove(pg2, 100)
    refute ProvisionedGroups.tracked?(pg2, 100)
    decoded2 = path |> File.read!() |> Json.decode()
    refute Map.has_key?(decoded2["groups"], "100")
    assert Map.has_key?(decoded2["groups"], "200")

    TestHelpers.stop_if_alive(pg2)
    pg3 = start_pg(config: cfg, clock: clock, persist_interval_ms: 0)
    refute ProvisionedGroups.tracked?(pg3, 100)
    assert ProvisionedGroups.tracked?(pg3, 200)
  end

  test "malformed, wrong-version, invalid-entry and expired store content loads safely", ctx do
    {_agent, clock} = start_clock(10_000)

    for {label, content} <- [
          {"malformed", "{not json"},
          {"non-map", "[]"},
          {"wrong-version", Json.encode!(%{"version" => 99, "groups" => %{"1" => 9_999}})}
        ] do
      path = Path.join(ctx.tmp, "pg-#{label}.json")
      File.write!(path, content)
      pg = start_pg(storage_path: path, ttl_ms: 60_000, clock: clock)
      refute ProvisionedGroups.tracked?(pg, 1), label
      refute ProvisionedGroups.pruned?(pg, 1), label
      TestHelpers.stop_if_alive(pg)
    end

    # Invalid entries ignored individually; valid kept.
    path = Path.join(ctx.tmp, "pg-invalid.json")

    File.write!(
      path,
      Json.encode!(%{
        "version" => 1,
        "groups" => %{
          "abc" => 9_000,
          "12" => "x",
          "13" => 9_500,
          "-5" => 9_000,
          "0" => 9_000,
          "14" => 9_000
        },
        "pruned" => %{"bad" => 1, "20" => 9_900, "21" => "x"}
      })
    )

    pg = start_pg(storage_path: path, ttl_ms: 60_000, clock: clock)
    assert ProvisionedGroups.tracked?(pg, 13)
    assert ProvisionedGroups.tracked?(pg, 14)
    refute ProvisionedGroups.tracked?(pg, 12)
    refute ProvisionedGroups.tracked?(pg, 0)
    assert ProvisionedGroups.pruned?(pg, 20)
    refute ProvisionedGroups.pruned?(pg, 21)
    TestHelpers.stop_if_alive(pg)

    # Expired entries retained on load so the first sweep prunes them
    # (boundary == ttl kept too).
    path2 = Path.join(ctx.tmp, "pg-expired.json")

    File.write!(
      path2,
      Json.encode!(%{
        "version" => 1,
        "groups" => %{"30" => 8_999, "31" => 9_000, "32" => 9_999},
        "pruned" => %{"40" => 1}
      })
    )

    pg2 = start_pg(storage_path: path2, ttl_ms: 1_000, clock: clock)
    assert ProvisionedGroups.tracked?(pg2, 30)
    assert ProvisionedGroups.tracked?(pg2, 31)
    assert ProvisionedGroups.tracked?(pg2, 32)
    assert ProvisionedGroups.pruned?(pg2, 40)
  end

  test "sweep_now at TTL boundary prunes, cleans inbox, tombstones, logs once, persists", ctx do
    {_cfg, dc} = start_dc(ctx)
    {:ok, inbox} = Inbox.start_link(name: nil)
    on_exit(fn -> TestHelpers.stop_if_alive(inbox) end)

    {clock_agent, clock} = start_clock(1_000)
    ttl = 1_000
    path = Path.join(ctx.tmp, "pg-sweep.json")

    pg =
      start_pg(
        storage_path: path,
        ttl_ms: ttl,
        dc: dc,
        inbox: inbox,
        clock: clock,
        persist_interval_ms: 0
      )

    assert :ok = ProvisionedGroups.track(pg, 777)
    assert :ok = Inbox.register(inbox, {:chat_id, 777})
    assert {:ok, _} = Inbox.push(inbox, 777, %{msg_id: 1, text: "hi", sender: "a@x"})
    assert {:ok, _} = Inbox.push(inbox, 778, %{msg_id: 2, text: "other", sender: "a@x"})

    # Boundary: now - last == ttl stays active.
    set_clock(clock_agent, 1_000 + ttl)
    assert %{pruned: [], failed: []} = ProvisionedGroups.sweep_now(pg)
    assert ProvisionedGroups.tracked?(pg, 777)
    assert dc_delete_params(ctx) == []

    # One ms past: pruned.
    set_clock(clock_agent, 1_000 + ttl + 1)

    log =
      capture_log([level: :info], fn ->
        assert %{pruned: [777], failed: []} = ProvisionedGroups.sweep_now(pg)
      end)

    assert log =~ "pruned inactive provisioned group chat_id=777"
    assert length(String.split(log, "pruned inactive provisioned group chat_id=777")) == 2
    refute log =~ "supersecret"

    assert dc_delete_params(ctx) == [[1, 777]]
    assert Inbox.fetch(inbox, 777, 0).messages == []
    refute Inbox.registered_external?(inbox, 777, nil)
    assert [%{text: "other"}] = Inbox.fetch(inbox, 778, 0).messages
    refute ProvisionedGroups.tracked?(pg, 777)
    assert ProvisionedGroups.pruned?(pg, 777)
    assert ProvisionedGroups.last_activity(pg, 777) == nil

    decoded = path |> File.read!() |> Json.decode()
    assert decoded["pruned"]["777"] == 1_000 + ttl + 1
    refute Map.has_key?(decoded["groups"], "777")

    # Re-tracking clears the tombstone.
    assert :ok = ProvisionedGroups.track(pg, 777)
    refute ProvisionedGroups.pruned?(pg, 777)
    assert ProvisionedGroups.tracked?(pg, 777)

    # Tombstone persists across restart (track a pruned id, prune again,
    # restart, still pruned).
    set_clock(clock_agent, 1_000 + 2 * ttl + 100)
    assert %{pruned: [777]} = ProvisionedGroups.sweep_now(pg)
    TestHelpers.stop_if_alive(pg)

    pg2 =
      start_pg(
        storage_path: path,
        ttl_ms: ttl,
        dc: dc,
        inbox: inbox,
        clock: clock,
        persist_interval_ms: 0
      )

    assert ProvisionedGroups.pruned?(pg2, 777)
    refute ProvisionedGroups.tracked?(pg2, 777)
  end

  test "ttl_ms 0 disables pruning and sweeper", ctx do
    {_cfg, dc} = start_dc(ctx)
    {clock_agent, clock} = start_clock(0)

    pg =
      start_pg(
        storage_path: Path.join(ctx.tmp, "pg0.json"),
        ttl_ms: 0,
        dc: dc,
        clock: clock,
        persist_interval_ms: 0
      )

    assert :ok = ProvisionedGroups.track(pg, 555)
    set_clock(clock_agent, 999_999_999)
    assert %{pruned: [], failed: []} = ProvisionedGroups.sweep_now(pg)
    assert ProvisionedGroups.tracked?(pg, 555)
    assert dc_delete_params(ctx) == []
    assert ProvisionedGroups.sweep_interval_ms(0) == 0
  end

  test "sweep_interval_ms bounded by 1 hour, quarter TTL, and a 1s floor" do
    for ttl <- [4_000, 3_600_000, 604_800_000, 10_000_000_000] do
      interval = ProvisionedGroups.sweep_interval_ms(ttl)
      assert interval <= 3_600_000, "ttl #{ttl}"
      assert interval <= div(ttl, 4), "ttl #{ttl}: #{interval}"
      assert interval >= 1_000
    end

    # Small TTLs floor at 1s instead of busy-looping every millisecond.
    for ttl <- [1, 2, 3, 4, 1_000] do
      assert ProvisionedGroups.sweep_interval_ms(ttl) == 1_000, "ttl #{ttl}"
    end

    assert ProvisionedGroups.sweep_interval_ms(604_800_000) == 3_600_000
  end

  test "transient delete failure keeps entry, throttled warning, retry succeeds", ctx do
    {_cfg, dc} = start_dc(ctx)
    {clock_agent, clock} = start_clock(1_000)
    path = Path.join(ctx.tmp, "pg-fail.json")

    pg =
      start_pg(storage_path: path, ttl_ms: 1_000, dc: dc, clock: clock, persist_interval_ms: 0)

    assert :ok = ProvisionedGroups.track(pg, 888)
    set_clock(clock_agent, 5_000)

    File.write!(ctx.fail_file, "delete_chat")

    log1 =
      capture_log([level: :warning], fn ->
        assert %{pruned: [], failed: [888]} = ProvisionedGroups.sweep_now(pg)
        assert %{pruned: [], failed: [888]} = ProvisionedGroups.sweep_now(pg)
        assert %{pruned: [], failed: [888]} = ProvisionedGroups.sweep_now(pg)
      end)

    assert length(String.split(log1, "failed to prune inactive group chat_id=888; will retry")) ==
             2

    refute log1 =~ "supersecret"
    refute log1 =~ "fake failure"
    assert ProvisionedGroups.tracked?(pg, 888)
    refute ProvisionedGroups.pruned?(pg, 888)

    # Throttle window follows the (floored) sweep interval as the
    # clock advances: no new warning inside it, one after it.
    set_clock(clock_agent, 5_000 + 999)

    log_mid =
      capture_log([level: :warning], fn ->
        assert %{failed: [888]} = ProvisionedGroups.sweep_now(pg)
      end)

    refute log_mid =~ "failed to prune"

    set_clock(clock_agent, 5_000 + 1_000)

    log_late =
      capture_log([level: :warning], fn ->
        assert %{failed: [888]} = ProvisionedGroups.sweep_now(pg)
      end)

    assert log_late =~ "failed to prune inactive group chat_id=888; will retry"

    File.write!(ctx.fail_file, "")

    log2 =
      capture_log([level: :info], fn ->
        assert %{pruned: [888], failed: []} = ProvisionedGroups.sweep_now(pg)
      end)

    assert log2 =~ "pruned inactive provisioned group chat_id=888"
    refute ProvisionedGroups.tracked?(pg, 888)
    assert ProvisionedGroups.pruned?(pg, 888)
  end

  test "touch prevents pruning; periodic timer sweeps without sweep_now", ctx do
    {_cfg, dc} = start_dc(ctx)
    {clock_agent, clock} = start_clock(1_000)
    ttl = 1_000
    path = Path.join(ctx.tmp, "pg-touch.json")

    pg =
      start_pg(
        storage_path: path,
        ttl_ms: ttl,
        dc: dc,
        clock: clock,
        persist_interval_ms: 0
      )

    assert :ok = ProvisionedGroups.track(pg, 601)
    set_clock(clock_agent, 1_900)
    assert :ok = ProvisionedGroups.touch(pg, 601)
    # Past the original expiry, but not idle longer than TTL since touch.
    set_clock(clock_agent, 2_500)
    assert %{pruned: [], failed: []} = ProvisionedGroups.sweep_now(pg)
    assert ProvisionedGroups.tracked?(pg, 601)
    assert dc_delete_params(ctx) == []

    # Periodic timer (1s floor for this TTL) prunes once the clock
    # passes touch + TTL, without any sweep_now call.
    set_clock(clock_agent, 1_900 + ttl + 1)
    wait_until(fn -> ProvisionedGroups.pruned?(pg, 601) end)
    refute ProvisionedGroups.tracked?(pg, 601)
    assert dc_delete_params(ctx) == [[1, 601]]
  end

  test "expired-on-load entries are pruned by the first sweep, not dropped", ctx do
    {_cfg, dc} = start_dc(ctx)
    {_agent, clock} = start_clock(10_000)
    path = Path.join(ctx.tmp, "pg-expired-sweep.json")

    File.write!(
      path,
      Json.encode!(%{
        "version" => 1,
        "groups" => %{"702" => 1_000, "703" => 9_999},
        "pruned" => %{}
      })
    )

    pg =
      start_pg(storage_path: path, ttl_ms: 1_000, dc: dc, clock: clock, persist_interval_ms: 0)

    wait_until(fn -> ProvisionedGroups.pruned?(pg, 702) end)
    refute ProvisionedGroups.tracked?(pg, 702)
    assert ProvisionedGroups.tracked?(pg, 703)
    assert dc_delete_params(ctx) == [[1, 702]]
  end

  test "tombstone retention GC, future timestamp clamping, negative dropped", ctx do
    {_agent, clock} = start_clock(10_000)
    path = Path.join(ctx.tmp, "pg-tombstone.json")
    retention = ProvisionedGroups.tombstone_retention_ms(1_000)
    assert retention == 604_800_000

    File.write!(
      path,
      Json.encode!(%{
        "version" => 1,
        "groups" => %{"801" => 20_000, "802" => -5},
        "pruned" => %{
          "901" => 10_000 - retention - 1,
          "902" => 9_500,
          "903" => 20_000,
          "904" => -1
        }
      })
    )

    pg = start_pg(storage_path: path, ttl_ms: 1_000, clock: clock, persist_interval_ms: 0)
    assert ProvisionedGroups.last_activity(pg, 801) == 10_000
    refute ProvisionedGroups.tracked?(pg, 802)
    refute ProvisionedGroups.pruned?(pg, 901)
    assert ProvisionedGroups.pruned?(pg, 902)
    assert ProvisionedGroups.pruned?(pg, 903)
    refute ProvisionedGroups.pruned?(pg, 904)
  end

  test "persist failure after delete keeps dirty state and retries next sweep", ctx do
    {_cfg, dc} = start_dc(ctx)
    {clock_agent, clock} = start_clock(1_000)
    dir = Path.join(ctx.tmp, "pg-dirty")
    path = Path.join(dir, "store.json")

    pg =
      start_pg(storage_path: path, ttl_ms: 1_000, dc: dc, clock: clock, persist_interval_ms: 0)

    assert :ok = ProvisionedGroups.track(pg, 950)
    assert File.exists?(path)

    # Block persistence: replace the directory with a regular file.
    File.rm_rf!(dir)
    File.write!(dir, "blocked")
    set_clock(clock_agent, 5_000)

    log =
      capture_log([level: :warning], fn ->
        assert %{pruned: [950]} = ProvisionedGroups.sweep_now(pg)
      end)

    assert log =~ "could not persist provisioned groups"
    assert ProvisionedGroups.pruned?(pg, 950)

    # Unblock; the next sweep retries the persist even with nothing
    # left to prune, so the tombstone reaches disk.
    File.rm!(dir)
    File.mkdir_p!(dir)
    assert %{pruned: [], failed: []} = ProvisionedGroups.sweep_now(pg)
    decoded = path |> File.read!() |> Json.decode()
    assert decoded["pruned"]["950"] == 5_000
  end

  test "tracker traps exits so terminate/2 runs on supervisor shutdown" do
    {_agent, clock} = start_clock(0)
    pg = start_pg(storage_path: nil, ttl_ms: 0, clock: clock)
    assert {:trap_exit, true} = Process.info(pg, :trap_exit)
  end

  test "config-derived ttl and storage path via Config struct", ctx do
    cfg = TestHelpers.make_config(ctx.tmp, %{"GROUP_TTL_MS" => "1234"})
    assert %Config{group_ttl_ms: 1234} = cfg
    {_agent, clock} = start_clock(0)
    pg = start_pg(config: cfg, clock: clock, persist_interval_ms: 0)
    assert :ok = ProvisionedGroups.track(pg, 42)
    assert File.exists?(Path.join(cfg.data_dir, "provisioned_groups.json"))
  end
end
