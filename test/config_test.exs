defmodule PiDcBridge.ConfigTest do
  use ExUnit.Case, async: false

  alias PiDcBridge.Config
  alias PiDcBridge.TestHelpers

  setup do
    tmp = TestHelpers.tmp_dir("config")
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, tmp: tmp}
  end

  test "missing addr gives a specific error", %{tmp: tmp} do
    env = TestHelpers.base_env(tmp) |> Map.delete("DC_ADDR")
    assert {:error, message} = Config.load([], env)
    assert message =~ "missing addr"
  end

  test "missing password or backup gives a specific error", %{tmp: tmp} do
    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_PASSWORD")
      |> Map.delete("DC_BACKUP")

    assert {:error, message} = Config.load([], env)
    assert message =~ "missing password or backup"
  end

  test "bad paths are rejected with specific messages", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    assert {:error, msg} =
             Config.load([], Map.put(base, "DC_BACKUP", Path.join(tmp, "no.backup")))

    assert msg =~ "bad path: backup file not found"

    assert {:error, msg} =
             Config.load([], Map.put(base, "DC_SERVER", Path.join(tmp, "no-dc")))

    assert msg =~ "bad path: deltachat-rpc-server executable"

    assert {:error, msg} =
             Config.load([], Map.put(base, "PI_BIN", Path.join(tmp, "no-pi")))

    assert msg =~ "bad path: pi executable"

    assert {:error, msg} =
             Config.load([], Map.put(base, "DEFAULT_CWD", Path.join(tmp, "no-dir")))

    assert msg =~ "bad path: cwd"

    not_dir = Path.join(tmp, "file")
    File.write!(not_dir, "x")

    assert {:error, msg} = Config.load([], Map.put(base, "DATA_DIR", not_dir))
    assert msg =~ "bad path: data dir"
  end

  test "empty allowlist is rejected", %{tmp: tmp} do
    env = Map.put(TestHelpers.base_env(tmp), "DC_ALLOWLIST", " , \n ")
    assert {:error, message} = Config.load([], env)
    assert message =~ "empty allowlist"
  end

  test "invalid steer mode and port are rejected", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    assert {:error, msg} = Config.load([], Map.put(base, "STEER_MODE", "bogus"))
    assert msg =~ "invalid steer mode"

    assert {:error, msg} = Config.load([], Map.put(base, "SEND_CONTROL_PORT", "99999"))
    assert msg =~ "invalid send control port"
  end

  test "flags beat environment and config file", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    file_cfg = %{
      "addr" => "file@example.org",
      "password" => "filepass",
      "allowlist" => "file@example.org",
      "steer_mode" => "queue"
    }

    config_path = Path.join(tmp, "config.json")

    env_without_addr =
      base
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_ALLOWLIST")
      |> Map.delete("STEER_MODE")
      |> Map.put("PI_DC_CONFIG", config_path)

    assert :ok = Config.write_file(config_path, file_cfg)

    assert {:ok, cfg} = Config.load([], env_without_addr)
    assert cfg.addr == "file@example.org"
    assert cfg.allowlist == ["file@example.org"]
    assert cfg.steer_mode == "queue"
    assert File.stat!(config_path).mode |> Bitwise.band(0o777) == 0o600

    env_override =
      base
      |> Map.put("DC_ADDR", "env@example.org")
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env_override)
    assert cfg.addr == "env@example.org"

    assert {:ok, cfg} = Config.load(["--addr", "flag@example.org"], env_override)
    assert cfg.addr == "flag@example.org"
  end

  test "malformed flags are rejected", %{tmp: tmp} do
    env = TestHelpers.base_env(tmp)
    assert {:error, msg} = Config.load(["--addr"], env)
    assert msg =~ "missing value for flag --addr"
    assert {:error, msg} = Config.load(["--addr", "--allow", "x"], env)
    assert msg =~ "missing value for flag --addr"
    assert {:error, msg} = Config.load(["stray"], env)
    assert msg =~ "invalid argument"
  end

  test "secrets are redacted in inspect output", %{tmp: tmp} do
    env =
      TestHelpers.base_env(tmp)
      |> Map.put("SEND_CONTROL_TOKEN", "tok-123")

    assert {:ok, cfg} = Config.load([], env)
    inspected = inspect(cfg)
    refute inspected =~ "supersecret"
    refute inspected =~ "tok-123"
    assert inspected =~ "***"
  end

  test "accepts legacy Node bridge config shape as aliases", %{tmp: tmp} do
    backup = Path.join(tmp, "legacy.backup")
    File.write!(backup, "backup")
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "legacy-config.json")

    legacy = %{
      "dc" => %{"addr" => "legacy@example.org", "backup" => backup},
      "allow" => ["alice@example.org"],
      "projectCwd" => work,
      "piBin" => TestHelpers.fake_pi_path(),
      "piArgs" => ["--model", "test/model"],
      "ack" => false,
      "maxReplyChars" => 1234,
      "runTimeoutMs" => 0
    }

    assert :ok = Config.write_file(config_path, legacy)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_BACKUP",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "PI_BIN",
        "MAX_REPLY_CHARS",
        "ACK_ENABLED"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.addr == "legacy@example.org"
    assert cfg.password == nil
    assert cfg.backup == backup
    assert cfg.allowlist == ["alice@example.org"]
    assert cfg.default_cwd == work
    assert cfg.pi_bin == TestHelpers.fake_pi_path()
    assert cfg.pi_args == ["--mode", "rpc", "--model", "test/model"]
    assert cfg.ack_enabled == false
    assert cfg.max_reply_chars == 1234

    # Flat documented keys still win over legacy aliases.
    flat =
      Map.merge(legacy, %{
        "addr" => "flat@example.org",
        "ack_enabled" => true,
        "pi_args" => ["--no-tools"]
      })

    assert :ok = Config.write_file(config_path, flat)
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.addr == "flat@example.org"
    assert cfg.ack_enabled == true
    assert cfg.pi_args == ["--no-tools"]
  end

  test "parses commands and chats and resolves precedence", %{tmp: tmp} do
    work = TestHelpers.work_dir(tmp)
    group = Path.join(tmp, "group")
    alice_work = Path.join(tmp, "alice-work")
    File.mkdir_p!(group)
    File.mkdir_p!(alice_work)
    config_path = Path.join(tmp, "m8.json")

    file_cfg = %{
      "addr" => "bridge@example.org",
      "password" => "secret",
      "allowlist" => "alice@example.org",
      "default_cwd" => work,
      "steer_mode" => "steer",
      "commands" => [
        "/cd",
        "/pwd",
        "/abort",
        "/stop",
        "/mode",
        "/new",
        "/model",
        "/status",
        "/help"
      ],
      "chats" => %{
        "42" => %{
          "cwd" => group,
          "mode" => "queue",
          "commands" => ["/pwd", "/mode", "/abort", "/stop", "/help"]
        },
        "Alice@Example.ORG" => %{"cwd" => alice_work, "mode" => "follow_up"}
      }
    }

    assert :ok = Config.write_file(config_path, file_cfg)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "STEER_MODE"])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)

    assert cfg.commands == [
             "/cd",
             "/pwd",
             "/abort",
             "/stop",
             "/mode",
             "/new",
             "/model",
             "/status",
             "/help"
           ]

    assert cfg.chats["42"].cwd == group
    assert cfg.chats["42"].mode == "queue"
    assert cfg.chats["42"].commands == ["/pwd", "/mode", "/abort", "/stop", "/help"]
    assert cfg.chats["alice@example.org"].cwd == alice_work

    # numeric id wins over address
    s = Config.chat_settings(cfg, 42, "alice@example.org")
    assert s.cwd == group
    assert s.mode == "queue"
    assert s.commands == ["/pwd", "/mode", "/abort", "/stop", "/help"]

    # address entry, commands fall back to global
    s2 = Config.chat_settings(cfg, 7, "ALICE@example.org")
    assert s2.cwd == alice_work
    assert s2.mode == "follow_up"
    assert s2.commands == cfg.commands

    # defaults
    s3 = Config.chat_settings(cfg, 99, "bob@example.org")
    assert s3.cwd == work
    assert s3.mode == "steer"
    assert s3.commands == cfg.commands

    inspected = inspect(cfg)
    refute inspected =~ "secret"
  end

  test "defaults commands to all and chats to empty", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))

    assert cfg.commands == [
             "/cd",
             "/pwd",
             "/abort",
             "/stop",
             "/mode",
             "/new",
             "/model",
             "/status",
             "/help"
           ]

    assert cfg.chats == %{}
  end

  test "commands accept comma string and deduplicate", %{tmp: tmp} do
    config_path = Path.join(tmp, "cmds.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "commands" => "/PWD, /help\n/pwd , /HELP"
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.commands == ["/pwd", "/help"]
  end

  test "rejects invalid commands and chats", %{tmp: tmp} do
    work = TestHelpers.work_dir(tmp)

    base_file = %{
      "addr" => "bridge@example.org",
      "password" => "x",
      "allowlist" => "alice@example.org",
      "default_cwd" => work
    }

    config_path = Path.join(tmp, "bad.json")

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
      |> Map.put("PI_DC_CONFIG", config_path)

    check = fn extra, needle ->
      assert :ok = Config.write_file(config_path, Map.merge(base_file, extra))
      assert {:error, msg} = Config.load([], env)
      assert msg =~ needle, "expected #{inspect(needle)} in #{inspect(msg)}"
    end

    check.(%{"commands" => ["bogus"]}, "invalid command: bogus")
    check.(%{"commands" => ["/bogus"]}, "invalid command: /bogus")
    check.(%{"commands" => ["/cd", "bogus"]}, "expected one of")
    check.(%{"commands" => ""}, "invalid command: empty")
    check.(%{"commands" => []}, "invalid command: empty")
    check.(%{"chats" => ["42"]}, "invalid chats: expected an object")
    check.(%{"chats" => %{"not-a-key" => %{"mode" => "queue"}}}, "invalid chat key: not-a-key")

    check.(
      %{"chats" => %{"42" => %{"cwd" => Path.join(tmp, "missing-dir")}}},
      "bad path: chat 42 cwd is not a directory"
    )

    check.(%{"chats" => %{"42" => %{"mode" => "bogus"}}}, "invalid chat 42 mode:")

    check.(
      %{"commands" => ["/pwd"], "chats" => %{"42" => %{"commands" => ["/new"]}}},
      "invalid chat 42 command: /new is not allowed by global commands"
    )

    check.(
      %{"chats" => %{"42" => %{"bogus" => 1}}},
      "invalid chat config for 42: unknown key bogus"
    )

    check.(%{"chats" => %{"42" => "nope"}}, "invalid chat config for 42")
  end

  test "legacy shape still loads with M8 defaults", %{tmp: tmp} do
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "legacy2.json")

    legacy = %{
      "dc" => %{"addr" => "legacy@example.org", "password" => "pw"},
      "allow" => ["alice@example.org"],
      "projectCwd" => work,
      "piBin" => TestHelpers.fake_pi_path(),
      "runTimeoutMs" => 0
    }

    assert :ok = Config.write_file(config_path, legacy)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "PI_BIN"])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.commands == Config.all_commands()
    assert cfg.chats == %{}
  end

  test "max_attachment_bytes defaults and precedence", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    assert {:ok, cfg} = Config.load([], base)
    assert cfg.max_attachment_bytes == 10 * 1024 * 1024

    config_path = Path.join(tmp, "maxatt.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "max_attachment_bytes" => 111,
               "maxAttachmentBytes" => 222
             })

    env =
      base
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "MAX_ATTACHMENT_BYTES"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.max_attachment_bytes == 111

    # legacy alias alone
    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "maxAttachmentBytes" => 333
             })

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.max_attachment_bytes == 333

    env_override = Map.put(env, "MAX_ATTACHMENT_BYTES", "444")
    assert {:ok, cfg} = Config.load([], env_override)
    assert cfg.max_attachment_bytes == 444

    assert {:ok, cfg} = Config.load(["--max-attachment-bytes", "555"], env_override)
    assert cfg.max_attachment_bytes == 555
  end

  test "invalid max_attachment_bytes rejected", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for bad <- ["0", "-1", "nope", "1.5"] do
      assert {:error, msg} = Config.load([], Map.put(base, "MAX_ATTACHMENT_BYTES", bad))
      assert msg =~ "invalid max attachment bytes", "for #{bad}: #{msg}"
    end

    # JSON number 0 also rejected
    config_path = Path.join(tmp, "badatt.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "max_attachment_bytes" => 0
             })

    env =
      base
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "MAX_ATTACHMENT_BYTES"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:error, msg} = Config.load([], env)
    assert msg =~ "invalid max attachment bytes: must be greater than 0"
  end

  test "metrics_port and metrics_bind defaults", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    assert cfg.metrics_port == 0
    assert cfg.metrics_bind == "127.0.0.1"
  end

  test "metrics config from flags, env and JSON with flag > env > JSON precedence", %{tmp: tmp} do
    config_path = Path.join(tmp, "metrics.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "metrics_port" => 9101,
               "metrics_bind" => "127.0.0.1"
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "METRICS_PORT"])
      |> Map.put("PI_DC_CONFIG", config_path)

    # JSON only
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.metrics_port == 9101
    assert cfg.metrics_bind == "127.0.0.1"

    # env beats JSON
    env2 =
      env
      |> Map.put("METRICS_PORT", "9102")
      |> Map.put("METRICS_BIND", "0.0.0.0")

    assert {:ok, cfg} = Config.load([], env2)
    assert cfg.metrics_port == 9102
    assert cfg.metrics_bind == "0.0.0.0"

    # flag beats env
    assert {:ok, cfg} =
             Config.load(["--metrics-port", "9103", "--metrics-bind", "127.0.0.1"], env2)

    assert cfg.metrics_port == 9103
    assert cfg.metrics_bind == "127.0.0.1"
  end

  test "invalid metrics port and bind are rejected", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for bad <- ["nope", "-1", "65536", "1.5"] do
      assert {:error, msg} = Config.load([], Map.put(base, "METRICS_PORT", bad)),
             "expected error for #{inspect(bad)}"

      assert msg =~ "invalid metrics port", "for #{bad}: #{msg}"
    end

    assert {:error, msg} =
             Config.load([], Map.put(base, "METRICS_PORT", "-5"))

    assert msg =~ "invalid metrics port"

    assert {:error, msg} =
             Config.load([], Map.put(base, "METRICS_BIND", "not-an-ip"))

    assert msg =~ "invalid metrics bind"

    assert {:ok, cfg} = Config.load([], Map.put(base, "METRICS_BIND", "0.0.0.0"))
    assert cfg.metrics_bind == "0.0.0.0"
    assert cfg.metrics_port == 0
  end

  test "legacy Node config shape still loads with metrics defaults intact", %{tmp: tmp} do
    backup = Path.join(tmp, "legacy-metrics.backup")
    File.write!(backup, "backup")
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "legacy-metrics.json")

    legacy = %{
      "dc" => %{"addr" => "legacy@example.org", "backup" => backup},
      "allow" => ["alice@example.org"],
      "projectCwd" => work,
      "piBin" => TestHelpers.fake_pi_path(),
      "piArgs" => ["--model", "test/model"],
      "ack" => false,
      "maxReplyChars" => 1234,
      "runTimeoutMs" => 0
    }

    assert :ok = Config.write_file(config_path, legacy)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_BACKUP",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "PI_BIN",
        "MAX_REPLY_CHARS",
        "ACK_ENABLED",
        "METRICS_PORT"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.addr == "legacy@example.org"
    assert cfg.metrics_port == 0
    assert cfg.metrics_bind == "127.0.0.1"
  end

  test "parses external_chat_ids from env, flag and config file", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    assert {:ok, cfg} = Config.load([], base)
    assert cfg.external_chat_ids == []
    refute Config.external_chat_id?(cfg, 42)

    assert {:ok, cfg} =
             Config.load([], Map.put(base, "EXTERNAL_CHAT_IDS", " 42, 43\n42 "))

    assert cfg.external_chat_ids == [42, 43]
    assert Config.external_chat_id?(cfg, 42)
    assert Config.external_chat_id?(cfg, "43")
    refute Config.external_chat_id?(cfg, 44)

    assert {:ok, cfg} =
             Config.load(["--external-chat-ids", "7,8"], Map.put(base, "EXTERNAL_CHAT_IDS", "42"))

    assert cfg.external_chat_ids == [7, 8]

    config_path = Path.join(tmp, "external.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "external_chat_ids" => ["9", 10]
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.external_chat_ids == [9, 10]
  end

  test "rejects non-integer external_chat_ids", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    config_path = Path.join(tmp, "bad-external.json")
    work = TestHelpers.work_dir(tmp)

    assert {:error, msg} =
             Config.load([], Map.put(base, "EXTERNAL_CHAT_IDS", "42,abc"))

    assert msg =~ "invalid external chat id"
    assert msg =~ "abc"

    assert {:error, msg} =
             Config.load([], Map.put(base, "EXTERNAL_CHAT_IDS", "42,4.5"))

    assert msg =~ "invalid external chat id"

    for bad <- [["42", "nope"], ["nope"], [1.5], %{"a" => 1}] do
      assert :ok =
               Config.write_file(config_path, %{
                 "addr" => "bridge@example.org",
                 "password" => "x",
                 "allowlist" => "alice@example.org",
                 "default_cwd" => work,
                 "external_chat_ids" => bad
               })

      env =
        TestHelpers.base_env(tmp)
        |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
        |> Map.put("PI_DC_CONFIG", config_path)

      assert {:error, msg} = Config.load([], env), "expected error for #{inspect(bad)}"
      assert msg =~ "invalid external chat"
    end
  end

  test "legacy Node config shape still loads with empty external_chat_ids", %{tmp: tmp} do
    backup = Path.join(tmp, "legacy-external.backup")
    File.write!(backup, "backup")
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "legacy-external.json")

    legacy = %{
      "dc" => %{"addr" => "legacy@example.org", "backup" => backup},
      "allow" => ["alice@example.org"],
      "projectCwd" => work,
      "piBin" => TestHelpers.fake_pi_path(),
      "runTimeoutMs" => 0
    }

    assert :ok = Config.write_file(config_path, legacy)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_BACKUP",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "PI_BIN"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.external_chat_ids == []
  end

  test "backup satisfies credentials without password", %{tmp: tmp} do
    backup = Path.join(tmp, "backup.tar")
    File.write!(backup, "backup")

    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_PASSWORD")
      |> Map.put("DC_BACKUP", backup)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.backup == backup
    assert cfg.password == nil
  end
end
