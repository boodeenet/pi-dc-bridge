defmodule PiDcBridge.AttachmentTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.{Attachment, Chat, TestHelpers}

  setup do
    tmp = TestHelpers.tmp_dir("attach")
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

  test "destination skips a path taken by a dangling symlink", %{tmp: tmp} do
    cfg = %{data_dir: tmp}
    dir = Path.join([tmp, "attachments", "chat_7"])
    File.mkdir_p!(dir)
    File.ln_s!(Path.join(dir, "missing-target"), Path.join(dir, "1_report.txt"))

    dest = Attachment.destination(cfg, 7, 1, "report.txt")
    assert String.ends_with?(dest, "1_report.txt.1")
  end

  defp start_stack(tmp, overrides \\ %{}) do
    cfg = TestHelpers.make_config(tmp, overrides)
    {:ok, dc} = TestHelpers.start_dc(cfg)
    {:ok, router} = TestHelpers.start_router(cfg, dc)

    on_exit(fn ->
      TestHelpers.stop_all_chats()
      TestHelpers.stop_if_alive(router)
      TestHelpers.stop_if_alive(dc)
    end)

    %{cfg: cfg, dc: dc, router: router}
  end

  defp inject(ctx, chat_id, msg_id, text, opts \\ []) do
    payload =
      TestHelpers.incoming(chat_id, msg_id, text, "alice@example.org", opts)

    TestHelpers.write_incoming(ctx.incoming, payload)
  end

  defp sent_messages(dc_log) do
    dc_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["method"] == "send_msg"))
    |> Enum.map(fn %{"params" => [_aid, chat_id, data]} -> {chat_id, data["text"]} end)
  end

  defp pi_prompts(pi_log, type) do
    pi_log
    |> TestHelpers.log_entries()
    |> Enum.filter(&(&1["type"] == type))
  end

  defp chat_pid(chat_id) do
    case Registry.lookup(PiDcBridge.ChatRegistry, {:chat, chat_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  test "sanitize_filename strips traversal and unsafe chars" do
    assert Attachment.sanitize_filename("../../etc/passwd") == "passwd"
    assert Attachment.sanitize_filename("..\\..\\evil.txt") == "evil.txt"
    assert Attachment.sanitize_filename("") == "attachment"
    assert Attachment.sanitize_filename("..") == "attachment"
    assert Attachment.sanitize_filename("my file!.png") == "my_file_.png"
    refute String.contains?(Attachment.sanitize_filename("../../etc/passwd"), "/")
    refute String.contains?(Attachment.sanitize_filename("..\\..\\evil.txt"), "..")
    long = Attachment.sanitize_filename(String.duplicate("a", 150) <> ".txt")
    assert String.length(long) <= 100
    assert String.ends_with?(long, ".txt")
  end

  test "inbound non-image with empty caption is stored and path forwarded, no images", ctx do
    stack = start_stack(ctx.tmp)

    inject(ctx, 10, 3001, "",
      file: "blob1",
      filename: "notes.txt",
      mime: "text/plain",
      file_content: "hello file"
    )

    expected =
      Path.join([
        stack.cfg.data_dir,
        "attachments",
        "chat_10",
        "3001_notes.txt"
      ])

    TestHelpers.wait_until!(fn -> File.exists?(expected) end, 5_000)
    assert File.read!(expected) == "hello file"

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["message"] =~ expected))
    end)

    prompt = Enum.find(pi_prompts(ctx.pi_log, "prompt"), &(&1["message"] =~ expected))
    assert prompt != nil
    assert prompt["images"] in [nil, []]
    assert prompt["image_count"] == 0

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and t =~ "Echo:" and t =~ expected
      end)
    end)
  end

  test "inbound image with empty caption sends base64 image to pi", ctx do
    start_stack(ctx.tmp)
    bytes = <<137, 80, 78, 71, 1, 2, 3>>
    b64 = Base.encode64(bytes)

    inject(ctx, 10, 3002, "",
      file: "blob2",
      filename: "pic.png",
      mime: "image/png",
      file_content_base64: b64
    )

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["images"] != nil))
    end)

    prompt = Enum.find(pi_prompts(ctx.pi_log, "prompt"), &(&1["images"] != nil))
    assert prompt["image_count"] == 1
    [image] = prompt["images"]
    assert image["type"] == "image"
    assert image["mimeType"] == "image/png"
    assert {:ok, ^bytes} = Base.decode64(image["data"])
    assert prompt["message"] =~ "Attachment saved at:"
    assert prompt["message"] =~ "3002_pic.png"
  end

  test "traversal filename is stored inside chat attachment dir", ctx do
    stack = start_stack(ctx.tmp)

    inject(ctx, 10, 3003, "look",
      file: "blob3",
      filename: "../../etc/passwd",
      mime: "text/plain",
      file_content: "traversed"
    )

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["message"] =~ "Attachment saved at:"))
    end)

    prompt = Enum.find(pi_prompts(ctx.pi_log, "prompt"), &(&1["message"] =~ "3003_"))

    path =
      prompt["message"] |> String.split("Attachment saved at: ") |> List.last() |> String.trim()

    dir = Path.join([stack.cfg.data_dir, "attachments", "chat_10"])
    assert String.starts_with?(path, Path.expand(dir) <> "/")
    assert File.read!(path) == "traversed"
    assert prompt["message"] =~ "look"
  end

  test "oversize attachment is rejected in chat and not stored or forwarded", ctx do
    stack = start_stack(ctx.tmp, %{"MAX_ATTACHMENT_BYTES" => "5"})

    inject(ctx, 10, 3004, "",
      file: "blob4",
      filename: "big.txt",
      mime: "text/plain",
      file_content: "123456789"
    )

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and t =~ "attachment too large: 9 bytes (max 5 bytes)"
      end)
    end)

    Process.sleep(150)
    dir = Path.join([stack.cfg.data_dir, "attachments", "chat_10"])
    assert not File.exists?(Path.join(dir, "3004_big.txt"))
    assert pi_prompts(ctx.pi_log, "prompt") == []
  end

  test "download failure replies clearly and chat stays alive", ctx do
    TestHelpers.put_env(%{"FAKE_DC_FAIL_METHODS" => "download_full_message"})
    start_stack(ctx.tmp)

    inject(ctx, 10, 3005, "",
      file: "blob5",
      filename: "x.txt",
      mime: "text/plain",
      file_content: "data"
    )

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and t =~ "attachment download failed:"
      end)
    end)

    assert chat_pid(10) != nil
    assert Process.alive?(chat_pid(10))

    inject(ctx, 10, 3006, "after failure")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Echo: after failure" end)
    end)
  end

  test "caption plus non-image forwards both text and path", ctx do
    start_stack(ctx.tmp)

    inject(ctx, 10, 3007, "see attached",
      file: "blob7",
      filename: "doc.txt",
      mime: "text/plain",
      file_content: "docdata"
    )

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["message"] =~ "see attached"))
    end)

    prompt = Enum.find(pi_prompts(ctx.pi_log, "prompt"), &(&1["message"] =~ "see attached"))
    assert prompt["message"] =~ "Attachment saved at:"
    assert prompt["message"] =~ "3007_doc.txt"
  end

  test "commands do not accept attachments", ctx do
    stack = start_stack(ctx.tmp)

    inject(ctx, 10, 3008, "/pwd",
      file: "blob8",
      filename: "x.txt",
      mime: "text/plain",
      file_content: "data"
    )

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} ->
        c == 10 and t == "commands do not accept attachments"
      end)
    end)

    Process.sleep(100)
    assert pi_prompts(ctx.pi_log, "prompt") == []
    dir = Path.join([stack.cfg.data_dir, "attachments", "chat_10"])
    refute File.exists?(Path.join(dir, "3008_x.txt"))
  end

  test "queued image is forwarded after queue drains", ctx do
    start_stack(ctx.tmp, %{
      "STEER_MODE" => "queue",
      "PROGRESS_DEBOUNCE_MS" => "2000"
    })

    inject(ctx, 10, 3009, "slow:300:first")

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["message"] == "slow:300:first"))
    end)

    bytes = "queued-image-bytes"
    b64 = Base.encode64(bytes)

    inject(ctx, 10, 3010, "queued pic",
      file: "blob10",
      filename: "q.png",
      mime: "image/png",
      file_content_base64: b64
    )

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 10 and t == "Queued." end)
    end)

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, fn e ->
        e["type"] == "prompt" and e["message"] =~ "queued pic" and e["images"] != nil
      end)
    end)

    prompt =
      Enum.find(
        pi_prompts(ctx.pi_log, "prompt"),
        &(&1["message"] =~ "queued pic")
      )

    assert prompt["image_count"] == 1
    assert {:ok, ^bytes} = Base.decode64(hd(prompt["images"])["data"])
    assert prompt["message"] =~ "3010_q.png"
  end

  test "steer and follow_up with images include images and path", ctx do
    start_stack(ctx.tmp, %{"PROGRESS_DEBOUNCE_MS" => "2000"})

    # steer (default) on chat 10
    inject(ctx, 10, 3011, "slow:600:first")

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt"))
    end)

    inject(ctx, 10, 3012, "steer pic",
      file: "blob12",
      filename: "s.png",
      mime: "image/png",
      file_content_base64: Base.encode64("steer-bytes")
    )

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "steer" and &1["images"] != nil))
    end)

    steer = Enum.find(pi_prompts(ctx.pi_log, "steer"), &(&1["images"] != nil))
    assert steer["message"] =~ "steer pic"
    assert steer["message"] =~ "3012_s.png"
    assert hd(steer["images"])["mimeType"] == "image/png"
    assert {:ok, "steer-bytes"} = Base.decode64(hd(steer["images"])["data"])

    # wait idle then follow_up on chat 20
    TestHelpers.wait_until!(fn ->
      pid = chat_pid(10)
      pid && Chat.info(pid).status == :idle
    end)

    inject(ctx, 20, 3013, "/mode follow_up")

    TestHelpers.wait_until!(fn ->
      Enum.any?(sent_messages(ctx.dc_log), fn {c, t} -> c == 20 and t == "mode: follow_up" end)
    end)

    inject(ctx, 20, 3014, "slow:600:second")

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "prompt" and &1["message"] == "slow:600:second"))
    end)

    inject(ctx, 20, 3015, "follow pic",
      file: "blob15",
      filename: "f.png",
      mime: "image/png",
      file_content_base64: Base.encode64("follow-bytes")
    )

    TestHelpers.wait_for_log(ctx.pi_log, fn es ->
      Enum.any?(es, &(&1["type"] == "follow_up" and &1["images"] != nil))
    end)

    fu = Enum.find(pi_prompts(ctx.pi_log, "follow_up"), &(&1["images"] != nil))
    assert fu["message"] =~ "3015_f.png"
    assert {:ok, "follow-bytes"} = Base.decode64(hd(fu["images"])["data"])
  end
end
