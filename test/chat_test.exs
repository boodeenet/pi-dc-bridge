defmodule PiDcBridge.ChatTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Chat, Telemetry, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("chat")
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

  defp start_stack(tmp, overrides \\ %{}) do
    cfg = TestHelpers.make_config(tmp, overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, router} = TestHelpers.start_router(cfg, dc)

    on_exit(fn ->
      TestHelpers.stop_all_chats()
      if Process.alive?(router), do: GenServer.stop(router)
      if Process.alive?(dc), do: GenServer.stop(dc)
    end)

    %{cfg: cfg, dc: dc, router: router}
  end

  defp inject(ctx, chat_id, msg_id, text, sender \\ "alice@example.org") do
    payload = TestHelpers.incoming(chat_id, msg_id, text, sender)
    TestHelpers.write_incoming(ctx.incoming, payload)
  end

  defp sent_messages(dc_log) do
    dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == "send_msg"))
    |> Enum.map(fn %{"params" => [_aid, chat_id, data]} -> {chat_id, data["text"]} end)
  end

  defp edits(dc_log) do
    dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == "send_edit_request"))
    |> Enum.map(fn %{"params" => [_aid, msg_id, text]} -> {msg_id, text} end)
  end

  defp chat_pid(chat_id) do
    case Registry.lookup(PiDcBridge.ChatRegistry, {:chat, chat_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp wait_chat_idle(chat_id, timeout \\ 4_000) do
    TestHelpers.wait_until(
      fn ->
        pid = chat_pid(chat_id)

        pid != nil and
          try do
            Chat.info(pid).status == :idle
          catch
            _, _ -> false
          end
      end,
      timeout
    )
  end

  test "replies to allowlisted messages and ignores others", ctx do
    start_stack(ctx.tmp)
    inject(ctx, 10, 201, "hi")

    TestHelpers.wait_for_log(
      ctx.dc_log,
      fn entries ->
        Enum.any?(entries, fn e ->
          e["method"] == "send_msg" and hd(tl(e["params"])) == 10 and
            List.last(e["params"])["text"] == "Echo: hi"
        end)
      end,
      5_000
    )

    assert chat_pid(10) != nil
    wait_chat_idle(10)

    inject(ctx, 11, 202, "let me in", "bob@example.org")

    TestHelpers.wait_for_log(ctx.dc_log, fn entries ->
      Enum.any?(entries, &(&1["method"] == "get_message" and List.last(&1["params"]) == 202))
    end)

    Process.sleep(150)
    assert chat_pid(11) == nil
    refute Enum.any?(sent_messages(ctx.dc_log), fn {chat_id, _} -> chat_id == 11 end)
  end

  test "/pwd and /cd are per chat", ctx do
    start_stack(ctx.tmp)
    sub = Path.join(TestHelpers.work_dir(ctx.tmp), "sub")
    File.mkdir_p!(sub)

    inject(ctx, 10, 301, "/pwd")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t =~ "cwd: " end)
    end)

    inject(ctx, 10, 302, "/cd sub")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "cwd: #{sub}" end)
    end)

    inject(ctx, 20, 303, "/pwd")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 20 and t =~ "cwd: " end)
    end)

    inject(ctx, 10, 304, "/pwd")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "cwd: #{sub}" end)
    end)

    pid10 = chat_pid(10)
    pid20 = chat_pid(20)
    assert Chat.info(pid10).cwd == sub
    assert Chat.info(pid20).cwd == TestHelpers.work_dir(ctx.tmp)

    inject(ctx, 10, 305, "/cd missing-dir")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and t =~ "bad path:"
      end)
    end)

    # Let the restarted pi in the new cwd boot before the test cleans up tmp.
    inject(ctx, 10, 306, "in sub")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
          c == 10 and t == "Echo: in sub"
        end)
      end,
      5_000
    )
  end

  test "queues messages while running when mode is queue", ctx do
    ctx =
      Map.merge(
        ctx,
        start_stack(ctx.tmp, %{"STEER_MODE" => "queue", "PROGRESS_DEBOUNCE_MS" => "2000"})
      )

    inject(ctx, 10, 401, "slow:250:first")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "prompt"))
    end)

    inject(ctx, 10, 402, "second")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Queued." end)
    end)

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Echo: second" end)
      end,
      5_000
    )

    messages = sent_messages(ctx.dc_log)
    first_index = Enum.find_index(messages, fn {c, t} -> c == 10 and t == "first" end)
    second_index = Enum.find_index(messages, fn {c, t} -> c == 10 and t == "Echo: second" end)
    assert first_index < second_index
  end

  test "steers running chats by default and supports per-chat follow_up mode", ctx do
    start_stack(ctx.tmp, %{"PROGRESS_DEBOUNCE_MS" => "2000"})

    inject(ctx, 10, 501, "slow:250:first")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "prompt"))
    end)

    inject(ctx, 10, 502, "interrupt now")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "steer" and &1["message"] == "interrupt now"))
    end)

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "first" end)
      end,
      5_000
    )

    wait_chat_idle(10)

    inject(ctx, 20, 503, "/mode follow_up")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 20 and t == "mode: follow_up" end)
    end)

    inject(ctx, 20, 504, "slow:250:second")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "prompt" and &1["message"] == "slow:250:second"))
    end)

    inject(ctx, 20, 505, "after it")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "follow_up" and &1["message"] == "after it"))
    end)

    assert Chat.info(chat_pid(10)).mode == "steer"
    assert Chat.info(chat_pid(20)).mode == "follow_up"
  end

  test "/abort maps to abort", ctx do
    start_stack(ctx.tmp, %{"PROGRESS_DEBOUNCE_MS" => "2000"})
    inject(ctx, 10, 601, "slow:400:first")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "prompt"))
    end)

    inject(ctx, 10, 602, "/abort")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "abort"))
    end)

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Aborted." end)
      end,
      5_000
    )

    wait_chat_idle(10)
  end

  test "/stop maps to clear_queue and clears the local queue", ctx do
    start_stack(ctx.tmp, %{"STEER_MODE" => "queue", "PROGRESS_DEBOUNCE_MS" => "2000"})

    inject(ctx, 30, 603, "slow:400:run")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "prompt" and &1["message"] == "slow:400:run"))
    end)

    inject(ctx, 30, 604, "stay queued")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 30 and t == "Queued." end)
    end)

    inject(ctx, 30, 605, "/stop")

    TestHelpers.wait_for_log(ctx.pi_log, fn entries ->
      Enum.any?(entries, &(&1["type"] == "clear_queue"))
    end)

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 30 and t == "queue cleared" end)
    end)

    wait_chat_idle(30, 5_000)
    Process.sleep(150)
    refute Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 30 and t =~ "stay queued" end)
  end

  test "a dead pi restarts only its own chat", ctx do
    start_stack(ctx.tmp)

    inject(ctx, 10, 701, "hi")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Echo: hi" end)
    end)

    wait_chat_idle(10)

    inject(ctx, 20, 702, "yo")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 20 and t == "Echo: yo" end)
    end)

    wait_chat_idle(20)

    pid10 = chat_pid(10)
    pid20 = chat_pid(20)
    pi10 = Chat.info(pid10).pi
    pi20 = Chat.info(pid20).pi

    inject(ctx, 10, 703, "crash")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
          c == 10 and t =~ "pi process exited"
        end)
      end,
      5_000
    )

    TestHelpers.wait_until!(
      fn ->
        info = Chat.info(pid10)
        info.pi != nil and info.pi != pi10 and info.status == :idle
      end,
      5_000
    )

    assert Chat.info(pid20).pi == pi20
    assert chat_pid(20) == pid20

    inject(ctx, 10, 704, "again")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Echo: again" end)
      end,
      5_000
    )

    inject(ctx, 20, 705, "ping")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 20 and t == "Echo: ping" end)
      end,
      5_000
    )
  end

  test "does not finalize an intermediate toolUse turn", ctx do
    start_stack(ctx.tmp, %{"PROGRESS_DEBOUNCE_MS" => "2000"})
    inject(ctx, 10, 1401, "tooluse")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "final" end)
      end,
      5_000
    )

    wait_chat_idle(10, 5_000)

    chat_messages = sent_messages(ctx.dc_log) |> Enum.filter(fn {c, _} -> c == 10 end)
    assert chat_messages == [{10, "final"}]
    assert edits(ctx.dc_log) == []
  end

  test "surfaces pi errors", ctx do
    start_stack(ctx.tmp)
    inject(ctx, 10, 801, "error")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
          c == 10 and t == "Error: boom: fake failure"
        end)
      end,
      5_000
    )
  end

  test "truncates long replies", ctx do
    start_stack(ctx.tmp, %{"MAX_REPLY_CHARS" => "25"})
    inject(ctx, 10, 901, "hello world this is long")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
          c == 10 and String.ends_with?(t, "(truncated)")
        end)
      end,
      5_000
    )

    {_chat, text} =
      Enum.find(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and String.ends_with?(t, "(truncated)")
      end)

    assert String.starts_with?(text, "Echo: hello world this is")
    refute text =~ "long"
  end

  test "progress updates rewrite one message on debounce and finalize it", ctx do
    start_stack(ctx.tmp, %{
      "PROGRESS_DEBOUNCE_MS" => "100",
      "PROGRESS_MIN_INTERVAL_MS" => "40"
    })

    inject(ctx, 10, 1001, "slow:500:hello")

    TestHelpers.wait_for_log(
      ctx.dc_log,
      fn entries ->
        Enum.any?(entries, fn e ->
          e["method"] == "send_msg" and hd(tl(e["params"])) == 10 and
            List.last(e["params"])["text"] == "he"
        end)
      end,
      5_000
    )

    TestHelpers.wait_for_log(
      ctx.dc_log,
      fn entries ->
        Enum.any?(entries, fn e ->
          e["method"] == "send_edit_request" and List.last(e["params"]) == "hello"
        end)
      end,
      5_000
    )

    wait_chat_idle(10, 5_000)

    messages = sent_messages(ctx.dc_log) |> Enum.filter(fn {c, _} -> c == 10 end)
    assert length(messages) == 1
    assert Enum.any?(edits(ctx.dc_log), fn {_id, text} -> text == "hello" end)
  end

  test "short runs skip progress updates", ctx do
    start_stack(ctx.tmp, %{"PROGRESS_DEBOUNCE_MS" => "500"})
    inject(ctx, 10, 1101, "hi")

    TestHelpers.wait_until!(
      fn ->
        Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Echo: hi" end)
      end,
      5_000
    )

    wait_chat_idle(10)
    Process.sleep(200)

    assert edits(ctx.dc_log) == []
    assert length(Enum.filter(sent_messages(ctx.dc_log), fn {c, _} -> c == 10 end)) == 1
  end

  test "progress includes tool call names", ctx do
    TestHelpers.put_env(%{"FAKE_PI_DELAY_MS" => "60"})

    start_stack(ctx.tmp, %{
      "PROGRESS_DEBOUNCE_MS" => "30",
      "PROGRESS_MIN_INTERVAL_MS" => "20"
    })

    inject(ctx, 10, 1201, "tool")

    TestHelpers.wait_for_log(
      ctx.dc_log,
      fn entries ->
        Enum.any?(entries, fn e ->
          e["method"] == "send_msg" and hd(tl(e["params"])) == 10 and
            String.contains?(List.last(e["params"])["text"], "Tools: bash")
        end)
      end,
      5_000
    )

    TestHelpers.wait_for_log(
      ctx.dc_log,
      fn entries ->
        Enum.any?(entries, fn e ->
          e["method"] == "send_edit_request" and List.last(e["params"]) == "tool done"
        end)
      end,
      5_000
    )
  end

  test "emits telemetry for run duration and failures", ctx do
    start_stack(ctx.tmp)
    test_pid = self()
    id = "test-#{System.unique_integer([:positive])}"

    :ok =
      Telemetry.attach(id, fn event, measurements, metadata ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end)

    on_exit(fn -> Telemetry.detach(id) end)

    inject(ctx, 10, 1301, "hi")

    assert_receive {:telemetry, [:pi_dc_bridge, :run, :start], _m, %{chat_id: 10}}, 3_000

    assert_receive {:telemetry, [:pi_dc_bridge, :run, :stop], %{duration_ms: duration},
                    %{chat_id: 10}},
                   3_000

    assert is_integer(duration) and duration >= 0
    wait_chat_idle(10)

    inject(ctx, 10, 1302, "error")

    assert_receive {:telemetry, [:pi_dc_bridge, :run, :failure], _m, metadata}, 3_000
    assert metadata.chat_id == 10
  end
end
