defmodule PiDcBridge.PiClientTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{PiClient, TestHelpers}

  setup do
    Process.flag(:trap_exit, true)
    tmp = TestHelpers.tmp_dir("pi")
    on_exit(fn -> File.rm_rf(tmp) end)
    log = Path.join(tmp, "pi.log")
    TestHelpers.put_env(%{"FAKE_PI_LOG" => log, "FAKE_PI_DELAY_MS" => "5"})
    {:ok, tmp: tmp, log: log}
  end

  defp start_pi(tmp) do
    cwd = TestHelpers.work_dir(tmp)

    {:ok, pid} =
      PiClient.start_link(
        bin: TestHelpers.fake_pi_path(),
        args: ["--mode", "rpc"],
        cwd: cwd,
        owner: self()
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  defp collect_until_settled(timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_collect([], deadline)
  end

  defp do_collect(events, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      Enum.reverse(events)
    else
      receive do
        {:pi_event, %{"type" => "agent_settled"} = event} ->
          Enum.reverse([event | events])

        {:pi_event, event} ->
          do_collect([event | events], deadline)

        {:pi_response, _type, _data} ->
          do_collect(events, deadline)
      after
        remaining -> Enum.reverse(events)
      end
    end
  end

  test "streams text deltas, message_end, and agent_settled", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert :ok = PiClient.prompt(pid, "hello")

    events = collect_until_settled()
    assert Enum.any?(events, &(&1["type"] == "message_update"))
    assert Enum.any?(events, &(&1["type"] == "message_end"))
    assert List.last(events)["type"] == "agent_settled"

    deltas =
      events
      |> Enum.filter(&(&1["type"] == "message_update"))
      |> Enum.map(&(PiClient.event_text_delta(&1) || ""))
      |> Enum.join()

    assert deltas == "Echo: hello"

    end_event = Enum.find(events, &(&1["type"] == "message_end"))
    assert PiClient.event_final_text(end_event) == "Echo: hello"
  end

  test "ignores thinking and toolcall deltas", %{tmp: tmp} do
    _pid = start_pi(tmp)

    assert PiClient.event_text_delta(%{
             "type" => "message_update",
             "assistantMessageEvent" => %{"type" => "text_delta", "delta" => "hi"}
           }) == "hi"

    assert PiClient.event_text_delta(%{
             "type" => "message_update",
             "assistantMessageEvent" => %{"type" => "thinking_delta", "delta" => "secret"}
           }) in [nil, ""]

    assert PiClient.event_text_delta(%{
             "type" => "message_update",
             "assistantMessageEvent" => %{"type" => "toolcall_delta", "delta" => "{}"}
           }) in [nil, ""]

    assert PiClient.event_text_delta(%{
             "type" => "message_update",
             "assistantMessageEvent" => %{"type" => "thinking_delta", "delta" => "secret"},
             "message" => %{"content" => [%{"type" => "text", "text" => "should not leak"}]}
           }) == nil

    assert PiClient.event_text_delta(%{
             "type" => "message_update",
             "assistantMessageEvent" => %{"type" => "toolcall_delta", "delta" => "{}"},
             "message" => %{"content" => [%{"type" => "text", "text" => "should not leak"}]}
           }) == nil
  end

  test "command and port return errors after owner exit", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert is_port(PiClient.port(pid))
    GenServer.stop(pid)
    Process.sleep(50)
    assert {:error, _} = PiClient.command(pid, "prompt", %{"message" => "hi"})
    assert {:error, _} = PiClient.port(pid)
  end

  test "sends steer, follow_up, abort, and clear_queue commands", %{tmp: tmp, log: log} do
    pid = start_pi(tmp)
    assert :ok = PiClient.steer(pid, "steer me")
    assert :ok = PiClient.follow_up(pid, "follow me")
    assert :ok = PiClient.clear_queue(pid)
    assert :ok = PiClient.abort(pid)

    TestHelpers.wait_for_log(log, fn entries ->
      types = Enum.map(entries, & &1["type"])
      "steer" in types and "follow_up" in types and "abort" in types and "clear_queue" in types
    end)

    entries = TestHelpers.log_entries(log)
    steer = Enum.find(entries, &(&1["type"] == "steer"))
    assert steer["message"] == "steer me"
    follow = Enum.find(entries, &(&1["type"] == "follow_up"))
    assert follow["message"] == "follow me"
    assert Enum.any?(entries, &(&1["type"] == "clear_queue"))
    assert Enum.any?(entries, &(&1["type"] == "abort"))
  end

  test "prompt/steer/follow_up serialize images", %{tmp: tmp, log: log} do
    pid = start_pi(tmp)
    image = %{"type" => "image", "data" => Base.encode64("imgdata"), "mimeType" => "image/png"}
    assert :ok = PiClient.prompt(pid, "look", images: [image])
    assert :ok = PiClient.steer(pid, "steerlook", images: [image])
    assert :ok = PiClient.follow_up(pid, "follolook", images: [image])
    _ = collect_until_settled()

    TestHelpers.wait_for_log(log, fn entries ->
      types = Enum.map(entries, & &1["type"])
      "prompt" in types and "steer" in types and "follow_up" in types
    end)

    entries = TestHelpers.log_entries(log)

    for type <- ["prompt", "steer", "follow_up"] do
      entry = Enum.find(entries, &(&1["type"] == type and &1["images"]))
      assert entry != nil, "missing images for #{type}"
      assert entry["image_count"] == 1
      assert hd(entry["images"])["mimeType"] == "image/png"
      assert {:ok, "imgdata"} = Base.decode64(hd(entry["images"])["data"])
    end
  end

  test "surfaces stopReason and errorMessage", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert :ok = PiClient.prompt(pid, "error")

    events = collect_until_settled()
    end_event = Enum.find(events, &(&1["type"] == "message_end"))
    assert PiClient.event_stop_reason(end_event) == "error"
    assert PiClient.event_error_message(end_event) == "boom: fake failure"
    assert PiClient.event_final_text(end_event) == nil
  end

  test "unknown command surfaces pi error", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert :ok = PiClient.command(pid, "bogus", %{})
    assert_receive {:pi_error, "bogus", message}, 2_000
    assert message =~ "unknown command"
  end

  test "synchronous requests: new_session, get_state, set_model, get_available_models", %{
    tmp: tmp,
    log: log
  } do
    pid = start_pi(tmp)
    assert {:ok, %{"models" => models}} = PiClient.get_available_models(pid)
    assert Enum.map(models, & &1["id"]) == ["m1", "m2"]

    assert {:ok, state} = PiClient.get_state(pid)
    assert state["sessionId"]
    assert state["model"]["id"] == "m1"

    assert {:ok, model} = PiClient.set_model(pid, "test", "m2")
    assert model["provider"] == "test"
    assert model["id"] == "m2"

    assert {:ok, state2} = PiClient.get_state(pid)
    assert state2["model"]["id"] == "m2"

    assert {:ok, %{"cancelled" => false}} = PiClient.new_session(pid)

    # no owner pi_response/pi_error for synchronous requests
    refute_receive {:pi_response, _, _}, 100
    refute_receive {:pi_error, _, _}, 100

    TestHelpers.wait_until!(fn ->
      entries = TestHelpers.log_entries(log)

      Enum.any?(
        entries,
        &(&1["type"] == "set_model" and &1["provider"] == "test" and &1["modelId"] == "m2")
      ) and
        Enum.any?(entries, &(&1["type"] == "new_session")) and
        Enum.any?(entries, &(&1["type"] == "get_state")) and
        Enum.any?(entries, &(&1["type"] == "get_available_models"))
    end)
  end

  test "set_model error surfaces without owner pi_error", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert {:error, error} = PiClient.set_model(pid, "test", "missing")
    assert to_string(error) =~ "model not found"
    refute_receive {:pi_error, _, _}, 150
  end

  test "crash notifies owner with pi_exit", %{tmp: tmp} do
    pid = start_pi(tmp)
    assert :ok = PiClient.prompt(pid, "crash")
    assert_receive {:pi_exit, 1}, 2_000
    TestHelpers.wait_until!(fn -> not Process.alive?(pid) end)
  end
end
