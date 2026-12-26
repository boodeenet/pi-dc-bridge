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
    assert msg =~ "PATH"
    assert msg =~ "pi_dc_bridge_env"
    assert msg =~ "/etc/pi_dc_bridge/pi_dc_bridge.env"
    assert msg =~ "systemd"
    assert msg =~ "current environment"

    assert {:error, msg} =
             Config.load([], Map.put(base, "DEFAULT_CWD", Path.join(tmp, "no-dir")))

    assert msg =~ "bad path: cwd"

    not_dir = Path.join(tmp, "file")
    File.write!(not_dir, "x")

    assert {:error, msg} = Config.load([], Map.put(base, "DATA_DIR", not_dir))
    assert msg =~ "bad path: data dir"
  end

  test "missing bare-name executable error mentions PATH, pi_dc_bridge_env and systemd env", %{
    tmp: tmp
  } do
    base = TestHelpers.base_env(tmp)

    assert {:error, msg} =
             Config.load(
               [],
               base
               |> Map.put("PI_BIN", "definitely-not-a-real-pi")
               |> Map.put("PATH", "/nonexistent")
             )

    assert msg =~
             "bad path: pi executable not found or not executable: definitely-not-a-real-pi"

    assert msg =~ "not found on PATH"
    assert msg =~ "PATH"
    assert msg =~ "pi_dc_bridge_env"
    assert msg =~ "/etc/pi_dc_bridge/pi_dc_bridge.env"
    assert msg =~ "systemd"
    assert msg =~ "current environment"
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
    assert {:error, msg} = Config.load(["--account-qr"], env)
    assert msg =~ "missing value for flag --account-qr"
  end

  test "unknown flags are rejected without echoing the value", %{tmp: tmp} do
    env = TestHelpers.base_env(tmp)
    assert {:error, msg} = Config.load(["--bogus", "sentinel-value"], env)
    assert msg =~ "unknown flag --bogus"
    refute msg =~ "sentinel-value"

    assert {:error, msg} = Config.load(["--bogus=sentinel-value"], env)
    assert msg =~ "unknown flag --bogus"
    refute msg =~ "sentinel-value"

    assert {:error, msg} = Config.load(["--no-bogus", "x"], env)
    assert msg =~ "unknown flag --no-bogus"
  end

  test "all documented flags still parse", %{tmp: tmp} do
    env = TestHelpers.base_env(tmp)
    backup = Path.join(tmp, "flags.backup")
    File.write!(backup, "backup")
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "flags.json")
    assert :ok = Config.write_file(config_path, %{"addr" => "bridge@example.org"})

    # Each flag individually (with a valid value) must be accepted; account_qr
    # and backup are exercised against an env without password/addr conflicts
    # by using fresh loads below where needed.
    flag_values = [
      {"--config", config_path},
      {"--addr", "flag@example.org"},
      {"--password", "flagpass"},
      {"--backup", backup},
      {"--allowlist", "alice@example.org"},
      {"--allow", "alice@example.org"},
      {"--data-dir", Path.join(tmp, "flag-data")},
      {"--dc-server", TestHelpers.fake_dc_path()},
      {"--pi", TestHelpers.fake_pi_path()},
      {"--pi-args", "--mode rpc"},
      {"--cwd", work},
      {"--progress-debounce-ms", "150"},
      {"--progress-min-interval-ms", "50"},
      {"--max-reply-chars", "4000"},
      {"--max-attachment-bytes", "1024"},
      {"--steer-mode", "steer"},
      {"--send-control-port", "0"},
      {"--send-control-bind", "127.0.0.1"},
      {"--send-control-token", "flagtok"},
      {"--metrics-port", "0"},
      {"--metrics-bind", "127.0.0.1"},
      {"--log-level", "warning"},
      {"--log-max-no-bytes", "1048576"},
      {"--log-max-bytes", "1048576"},
      {"--log-max-no-files", "3"},
      {"--log-max-files", "3"},
      {"--group-ttl-ms", "1000"},
      {"--commands", "/help"},
      {"--chats", "{}"},
      {"--external-chat-ids", "42"},
      {"--external-chat-addresses", "alice@example.org"}
    ]

    for {flag, value} <- flag_values do
      # Space-separated values starting with "--" (only --pi-args here) are
      # treated as a missing value by the pre-existing parser; the = form
      # is the supported spelling for those.
      unless String.starts_with?(value, "--") do
        assert {:ok, _cfg} = Config.load([flag, value], env),
               "expected #{flag} to parse, got error"
      end

      assert {:ok, _cfg} = Config.load(["#{flag}=#{value}"], env),
             "expected #{flag}=... to parse"
    end

    # Boolean-style and account_qr flags.
    assert {:ok, cfg} = Config.load(["--ack"], env)
    assert cfg.ack_enabled == true
    assert {:ok, cfg} = Config.load(["--no-ack"], env)
    assert cfg.ack_enabled == false

    qr_env =
      env
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")

    assert {:ok, cfg} =
             Config.load(["--account-qr", "DCACCOUNT:flag"], qr_env)

    assert cfg.account_qr == "DCACCOUNT:flag"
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

  test "log rotation defaults", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    assert cfg.log_max_no_bytes == 5_242_880
    assert cfg.log_max_no_files == 5
  end

  test "log rotation config precedence", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    config_path = Path.join(tmp, "log-rotation.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "log_max_no_bytes" => 111_111,
               "log_max_no_files" => 2
             })

    env =
      base
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
      |> Map.put("PI_DC_CONFIG", config_path)

    # JSON only
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.log_max_no_bytes == 111_111
    assert cfg.log_max_no_files == 2

    # env beats JSON
    env_override =
      env
      |> Map.put("LOG_MAX_NO_BYTES", "222222")
      |> Map.put("LOG_MAX_NO_FILES", "3")

    assert {:ok, cfg} = Config.load([], env_override)
    assert cfg.log_max_no_bytes == 222_222
    assert cfg.log_max_no_files == 3

    # flags beat env
    assert {:ok, cfg} =
             Config.load(
               ["--log-max-no-bytes", "333333", "--log-max-no-files", "4"],
               env_override
             )

    assert cfg.log_max_no_bytes == 333_333
    assert cfg.log_max_no_files == 4

    # short aliases work as fallbacks
    assert {:ok, cfg} =
             Config.load(
               ["--log-max-bytes=444444", "--log-max-files=1"],
               base
               |> Map.put("LOG_MAX_BYTES", "555555")
               |> Map.put("LOG_MAX_FILES", "6")
             )

    assert cfg.log_max_no_bytes == 444_444
    assert cfg.log_max_no_files == 1

    assert {:ok, cfg} =
             Config.load(
               [],
               base
               |> Map.put("LOG_MAX_BYTES", "555555")
               |> Map.put("LOG_MAX_FILES", "6")
             )

    assert cfg.log_max_no_bytes == 555_555
    assert cfg.log_max_no_files == 6
  end

  test "invalid log rotation values rejected", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for bad <- ["0", "-1", "nope", "1.5", "infinity"] do
      assert {:error, msg} = Config.load([], Map.put(base, "LOG_MAX_NO_BYTES", bad))
      assert msg =~ "invalid log max no bytes", "for #{bad}: #{msg}"
    end

    for bad <- ["-1", "nope", "1.5"] do
      assert {:error, msg} = Config.load([], Map.put(base, "LOG_MAX_NO_FILES", bad))
      assert msg =~ "invalid log max no files", "for #{bad}: #{msg}"
    end

    # 0 files is valid: rotate but keep no archives
    assert {:ok, cfg} = Config.load([], Map.put(base, "LOG_MAX_NO_FILES", "0"))
    assert cfg.log_max_no_files == 0

    config_path = Path.join(tmp, "bad-log-rotation.json")
    work = TestHelpers.work_dir(tmp)

    env =
      base
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD"])
      |> Map.put("PI_DC_CONFIG", config_path)

    check = fn extra, needle ->
      assert :ok =
               Config.write_file(
                 config_path,
                 %{
                   "addr" => "bridge@example.org",
                   "password" => "x",
                   "allowlist" => "alice@example.org",
                   "default_cwd" => work
                 }
                 |> Map.merge(extra)
               )

      assert {:error, msg} = Config.load([], env)
      assert msg =~ needle, "for #{inspect(extra)}: #{msg}"
    end

    check.(%{"log_max_no_bytes" => 0}, "invalid log max no bytes: must be greater than 0")
    check.(%{"log_max_no_files" => -1}, "invalid log max no files: must not be negative")
  end

  test "logger handler config includes rotation settings", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    assert {:ok, cfg} = Config.load([], base)

    assert Config.logger_handler_config(cfg, "/tmp/bridge.log") == %{
             file: ~c"/tmp/bridge.log",
             max_no_bytes: 5_242_880,
             max_no_files: 5
           }

    env =
      base
      |> Map.put("LOG_MAX_NO_BYTES", "1000")
      |> Map.put("LOG_MAX_NO_FILES", "2")

    assert {:ok, cfg} = Config.load([], env)

    assert Config.logger_handler_config(cfg, "/tmp/bridge.log") == %{
             file: ~c"/tmp/bridge.log",
             max_no_bytes: 1000,
             max_no_files: 2
           }
  end

  test "group_ttl_ms defaults to 604800000 (7 days)", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    assert cfg.group_ttl_ms == 604_800_000
  end

  test "group_ttl_ms precedence CLI > env > file > default, and 0 accepted", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)
    config_path = Path.join(tmp, "group-ttl.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "group_ttl_ms" => 111_111
             })

    env =
      base
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "GROUP_TTL_MS"])
      |> Map.put("PI_DC_CONFIG", config_path)

    # file only
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.group_ttl_ms == 111_111

    # env beats file
    env2 = Map.put(env, "GROUP_TTL_MS", "222222")
    assert {:ok, cfg} = Config.load([], env2)
    assert cfg.group_ttl_ms == 222_222

    # CLI beats env
    assert {:ok, cfg} = Config.load(["--group-ttl-ms", "333333"], env2)
    assert cfg.group_ttl_ms == 333_333

    # 0 disables pruning and is accepted from every source
    assert {:ok, cfg} = Config.load([], Map.put(base, "GROUP_TTL_MS", "0"))
    assert cfg.group_ttl_ms == 0
    assert {:ok, cfg} = Config.load(["--group-ttl-ms", "0"], env2)
    assert cfg.group_ttl_ms == 0
  end

  test "invalid group_ttl_ms rejected from env, file and flag; 0 not rejected", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for bad <- ["abc", "-1", "1.5"] do
      assert {:error, msg} = Config.load([], Map.put(base, "GROUP_TTL_MS", bad))
      assert msg =~ "invalid group ttl", "env #{bad}: #{msg}"

      assert {:error, msg} = Config.load(["--group-ttl-ms", bad], base)
      assert msg =~ "invalid group ttl", "flag #{bad}: #{msg}"
    end

    assert {:error, msg} = Config.load([], Map.put(base, "GROUP_TTL_MS", "-1"))
    assert msg =~ "must not be negative"

    config_path = Path.join(tmp, "bad-group-ttl.json")
    work = TestHelpers.work_dir(tmp)

    env =
      base
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "GROUP_TTL_MS"])
      |> Map.put("PI_DC_CONFIG", config_path)

    for bad <- ["abc", -1] do
      assert :ok =
               Config.write_file(config_path, %{
                 "addr" => "bridge@example.org",
                 "password" => "x",
                 "allowlist" => "alice@example.org",
                 "default_cwd" => work,
                 "group_ttl_ms" => bad
               })

      assert {:error, msg} = Config.load([], env)
      assert msg =~ "invalid group ttl", "file #{inspect(bad)}: #{msg}"
    end

    # 0 in file is accepted
    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "group_ttl_ms" => 0
             })

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.group_ttl_ms == 0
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

  test "parses external_chat_addresses from env, flag and config file", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    assert {:ok, cfg} = Config.load([], base)
    assert cfg.external_chat_addresses == []
    refute Config.external_chat_address?(cfg, "alice@example.org")
    refute Config.external_chat?(cfg, 42, "alice@example.org")

    assert {:ok, cfg} =
             Config.load(
               [],
               Map.put(
                 base,
                 "EXTERNAL_CHAT_ADDRESSES",
                 " Alice@Example.ORG, bob@example.org\nalice@example.org "
               )
             )

    assert cfg.external_chat_addresses == ["alice@example.org", "bob@example.org"]
    assert Config.external_chat_address?(cfg, "ALICE@example.org")
    assert Config.external_chat_address?(cfg, " bob@example.org ")
    refute Config.external_chat_address?(cfg, "carol@example.org")
    refute Config.external_chat_address?(cfg, nil)
    refute Config.external_chat?(cfg, nil, nil)
    assert Config.external_chat?(cfg, nil, "alice@example.org")

    # JSON-list string (env/flag) is accepted too.
    assert {:ok, cfg} =
             Config.load(
               [],
               Map.put(
                 base,
                 "EXTERNAL_CHAT_ADDRESSES",
                 "[\"Carol@Example.org\", \"dan@example.org\"]"
               )
             )

    assert cfg.external_chat_addresses == ["carol@example.org", "dan@example.org"]

    # Flag beats env.
    assert {:ok, cfg} =
             Config.load(
               ["--external-chat-addresses", "flag@example.org"],
               Map.put(base, "EXTERNAL_CHAT_ADDRESSES", "env@example.org")
             )

    assert cfg.external_chat_addresses == ["flag@example.org"]
    assert Config.external_chat?(cfg, nil, "Flag@Example.Org")

    # Config-file list (with case/dedup normalization) and kebab precedence path.
    config_path = Path.join(tmp, "external-addr.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "external_chat_addresses" => [
                 "File@Example.org",
                 "file@example.org",
                 "other@example.org"
               ]
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "EXTERNAL_CHAT_ADDRESSES"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.external_chat_addresses == ["file@example.org", "other@example.org"]

    # Combined predicate: numeric id still matches independently.
    assert {:ok, cfg} =
             Config.load(
               ["--external-chat-addresses", "alice@example.org", "--external-chat-ids", "42"],
               base
             )

    assert Config.external_chat?(cfg, 42, "bob@example.org")
    assert Config.external_chat?(cfg, 99, "alice@example.org")
    refute Config.external_chat?(cfg, 99, "bob@example.org")
  end

  test "rejects invalid external_chat_addresses entries", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for bad <- [
          "not-an-address",
          "alice@example.org,nope",
          "@example.org",
          "alice@",
          "a b@example.org",
          "42"
        ] do
      assert {:error, msg} =
               Config.load([], Map.put(base, "EXTERNAL_CHAT_ADDRESSES", bad)),
             "expected error for #{inspect(bad)}"

      assert msg =~ "invalid external chat address:", "for #{bad}: #{msg}"
    end

    config_path = Path.join(tmp, "bad-external-addr.json")
    work = TestHelpers.work_dir(tmp)

    for bad <- [["alice@example.org", "nope"], [42], [%{"a" => 1}]] do
      assert :ok =
               Config.write_file(config_path, %{
                 "addr" => "bridge@example.org",
                 "password" => "x",
                 "allowlist" => "alice@example.org",
                 "default_cwd" => work,
                 "external_chat_addresses" => bad
               })

      env =
        TestHelpers.base_env(tmp)
        |> Map.drop([
          "DC_ADDR",
          "DC_PASSWORD",
          "DC_ALLOWLIST",
          "DEFAULT_CWD",
          "EXTERNAL_CHAT_ADDRESSES"
        ])
        |> Map.put("PI_DC_CONFIG", config_path)

      assert {:error, msg} = Config.load([], env), "expected error for #{inspect(bad)}"
      assert msg =~ "invalid external chat address:"
    end
  end

  test "legacy dc.send_control_* keys are lifted under flat keys", %{tmp: tmp} do
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "legacy-send-control.json")

    legacy = %{
      "dc" => %{
        "addr" => "legacy@example.org",
        "password" => "pw",
        "send_control_port" => 4571,
        "send_control_bind" => "127.0.0.1",
        "send_control_token" => "legacytok"
      },
      "allow" => ["alice@example.org"],
      "projectCwd" => work,
      "piBin" => TestHelpers.fake_pi_path()
    }

    assert :ok = Config.write_file(config_path, legacy)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "PI_BIN",
        "SEND_CONTROL_PORT",
        "SEND_CONTROL_BIND",
        "SEND_CONTROL_TOKEN"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.send_control_port == 4571
    assert cfg.send_control_bind == "127.0.0.1"
    assert cfg.send_control_token == "legacytok"
    assert cfg.external_chat_addresses == []

    # Flat snake_case keys win over legacy dc.* keys.
    flat = Map.merge(legacy, %{"send_control_port" => 4572, "send_control_token" => "flattok"})
    assert :ok = Config.write_file(config_path, flat)
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.send_control_port == 4572
    assert cfg.send_control_token == "flattok"
    assert cfg.send_control_bind == "127.0.0.1"
  end

  test "chat lookup does not create atoms for numeric keys", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    key = "987654319"
    _ = Config.chat_settings(cfg, 987_654_319, nil)
    assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
  end

  test "--ack flag enables ack overriding env false", %{tmp: tmp} do
    env = Map.put(TestHelpers.base_env(tmp), "ACK_ENABLED", "false")
    assert {:ok, cfg} = Config.load(["--ack"], env)
    assert cfg.ack_enabled == true
    assert {:ok, cfg} = Config.load(["--no-ack"], Map.put(env, "ACK_ENABLED", "true"))
    assert cfg.ack_enabled == false
  end

  test "send_control_bind is validated from env and flag", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    assert {:error, msg} =
             Config.load([], Map.put(base, "SEND_CONTROL_BIND", "not-an-ip"))

    assert msg =~ "invalid send control bind"

    assert {:ok, cfg} = Config.load([], Map.put(base, "SEND_CONTROL_BIND", "0.0.0.0"))
    assert cfg.send_control_bind == "0.0.0.0"

    assert {:error, msg} = Config.load(["--send-control-bind", "not-an-ip"], base)
    assert msg =~ "invalid send control bind"

    assert {:ok, cfg} = Config.load(["--send-control-bind", "0.0.0.0"], base)
    assert cfg.send_control_bind == "0.0.0.0"
  end

  test "non-positive external chat ids are rejected from env, flag, list and JSON", %{tmp: tmp} do
    base = TestHelpers.base_env(tmp)

    for value <- ["0", "-1", "-5", "42,0"] do
      assert {:error, msg} =
               Config.load([], Map.put(base, "EXTERNAL_CHAT_IDS", value)),
             "expected rejection for env #{value}"

      assert msg =~ "invalid external chat id"
    end

    assert {:error, msg} = Config.load(["--external-chat-ids", "0"], base)
    assert msg =~ "invalid external chat id"

    config_path = Path.join(tmp, "bad-ext-ids.json")

    for bad <- [[0], [-1], ["0"], ["-5"], 0, -2] do
      assert :ok =
               Config.write_file(config_path, %{
                 "addr" => "bridge@example.org",
                 "password" => "secret",
                 "allowlist" => "alice@example.org",
                 "external_chat_ids" => bad
               })

      env =
        base
        |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "EXTERNAL_CHAT_IDS"])
        |> Map.put("PI_DC_CONFIG", config_path)

      assert {:error, msg} = Config.load([], env), "expected rejection for JSON #{inspect(bad)}"
      assert msg =~ "invalid external chat id"
    end

    assert {:ok, cfg} =
             Config.load([], Map.put(base, "EXTERNAL_CHAT_IDS", "42,42,43"))

    assert cfg.external_chat_ids == [42, 43]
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

  test "allowlisted_addresses filters numeric ids, normalizes, dedupes, rejects non-addresses" do
    cfg = %Config{
      allowlist: [
        " Alice@Example.ORG ",
        "42",
        "alice@example.org",
        "not-an-address",
        "a@b@c",
        "@example.org",
        "bob@",
        "bad addr@example.org",
        "7",
        "carol@example.org"
      ]
    }

    assert Config.allowlisted_addresses(cfg) == ["alice@example.org", "carol@example.org"]
    assert Config.valid_address?("a@example.org")
    refute Config.valid_address?("42")
    refute Config.valid_address?("a@@example.org")
    refute Config.valid_address?("a b@example.org")
    refute Config.valid_address?(nil)
  end

  test "account_qr satisfies credentials and makes addr optional", %{tmp: tmp} do
    qr = "DCACCOUNT:https://example.org/#qr-secret-token"

    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")
      |> Map.put("DC_ACCOUNT_QR", qr)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == qr
    assert cfg.addr == nil

    for variant <- [
          "dcaccount:https://example.org/#qr-secret-token",
          "dcLogin:https://example.org/#qr-secret-token"
        ] do
      env2 = Map.put(env, "DC_ACCOUNT_QR", variant)
      assert {:ok, cfg} = Config.load([], env2)
      assert cfg.account_qr == variant
      assert cfg.addr == nil
    end

    env_with_addr =
      env
      |> Map.put("DC_ADDR", "bridge@example.org")

    assert {:ok, cfg} = Config.load([], env_with_addr)
    assert cfg.account_qr == qr
    assert cfg.addr == "bridge@example.org"
  end

  test "account_qr precedence CLI > env > file > default with blank fallthrough", %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    assert cfg.account_qr == nil

    config_path = Path.join(tmp, "account-qr.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "account_qr" => "DCACCOUNT:file",
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    file_env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")
      |> Map.delete("DC_ACCOUNT_QR")
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], file_env)
    assert cfg.account_qr == "DCACCOUNT:file"

    env_env = Map.put(file_env, "DC_ACCOUNT_QR", "DCACCOUNT:env")
    assert {:ok, cfg} = Config.load([], env_env)
    assert cfg.account_qr == "DCACCOUNT:env"

    blank_env = Map.put(file_env, "DC_ACCOUNT_QR", "")
    assert {:ok, cfg} = Config.load([], blank_env)
    assert cfg.account_qr == "DCACCOUNT:file"

    assert {:ok, cfg} = Config.load(["--account-qr", "DCACCOUNT:cli"], env_env)
    assert cfg.account_qr == "DCACCOUNT:cli"

    assert {:ok, cfg} = Config.load(["--account-qr=DCACCOUNT:cli2"], env_env)
    assert cfg.account_qr == "DCACCOUNT:cli2"
  end

  test "account_qr rejects invalid prefixes without echoing the token", %{tmp: tmp} do
    base =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")

    for bad <- [
          "https://example.org/#qr-secret-token",
          "DCACCOUNT",
          "DCLOGIN"
        ] do
      assert {:error, msg} = Config.load([], Map.put(base, "DC_ACCOUNT_QR", bad)),
             "expected error for #{inspect(bad)}"

      assert msg =~ "invalid account_qr", "for #{bad}: #{msg}"
      refute msg =~ "qr-secret-token"
    end
  end

  test "account_qr cannot be combined with password or backup", %{tmp: tmp} do
    qr = "DCACCOUNT:https://example.org/#qr-secret-token"

    env = Map.put(TestHelpers.base_env(tmp), "DC_ACCOUNT_QR", qr)
    assert {:error, msg} = Config.load([], env)
    assert msg =~ "cannot be combined"
    refute msg =~ "qr-secret-token"

    backup = Path.join(tmp, "qr-backup.backup")
    File.write!(backup, "backup")

    env2 =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_PASSWORD")
      |> Map.put("DC_BACKUP", backup)
      |> Map.put("DC_ACCOUNT_QR", qr)

    assert {:error, msg} = Config.load([], env2)
    assert msg =~ "cannot be combined"
    refute msg =~ "qr-secret-token"
  end

  test "account_qr is redacted in inspect output", %{tmp: tmp} do
    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")
      |> Map.put("DC_ACCOUNT_QR", "DCACCOUNT:https://example.org/#qr-secret-token")

    assert {:ok, cfg} = Config.load([], env)
    inspected = inspect(cfg)
    refute inspected =~ "qr-secret-token"
    assert inspected =~ "***"
    assert Config.redact(cfg).account_qr == "***"
  end

  test "account_qr non-string from config file returns validation error instead of crashing",
       %{tmp: tmp} do
    config_path = Path.join(tmp, "account-qr-non-string.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => 123
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "DC_ACCOUNT_QR"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:error, msg} = Config.load([], env)
    assert msg =~ "invalid account_qr: expected a string"
    refute msg =~ "123"
  end

  test "whitespace-only account_qr is treated as absent", %{tmp: tmp} do
    config_path = Path.join(tmp, "account-qr-whitespace.json")
    work = TestHelpers.work_dir(tmp)

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_BACKUP",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "DC_ACCOUNT_QR"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    # addr set but no password/backup: whitespace QR counts as absent.
    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => "   "
             })

    assert {:error, msg} = Config.load([], env)
    assert msg =~ "missing password or backup"

    # no addr: whitespace QR does not make addr optional.
    assert :ok =
             Config.write_file(config_path, %{
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => "   "
             })

    assert {:error, msg} = Config.load([], env)
    assert msg =~ "missing addr"

    # with password present it loads with account_qr normalized to nil.
    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => "   "
             })

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == nil
  end

  test "legacy dc.account_qr alias is lifted when flat key absent", %{tmp: tmp} do
    config_path = Path.join(tmp, "legacy-account-qr.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "dc" => %{"account_qr" => "DCACCOUNT:legacy"},
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")
      |> Map.delete("DC_ACCOUNT_QR")
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == "DCACCOUNT:legacy"

    assert :ok =
             Config.write_file(config_path, %{
               "dc" => %{"account_qr" => "DCACCOUNT:legacy"},
               "account_qr" => "DCACCOUNT:flat",
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == "DCACCOUNT:flat"
  end

  test "whitespace-only values fall through across CLI, env, and file sources", %{tmp: tmp} do
    config_path = Path.join(tmp, "whitespace-fallthrough.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "file@example.org",
               "password" => "filepass",
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    file_env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "DC_ACCOUNT_QR"])
      |> Map.put("PI_DC_CONFIG", config_path)

    # Whitespace-only CLI --addr falls through to env.
    env_env = Map.put(file_env, "DC_ADDR", "env@example.org")
    assert {:ok, cfg} = Config.load(["--addr", "   "], env_env)
    assert cfg.addr == "env@example.org"

    # Whitespace-only env DC_ADDR falls through to file.
    ws_env = Map.put(file_env, "DC_ADDR", "   ")
    assert {:ok, cfg} = Config.load([], ws_env)
    assert cfg.addr == "file@example.org"

    # Whitespace-only env account_qr falls through to file value. (File has
    # a password, which cannot combine with a QR, so use a QR-only file.)
    assert :ok =
             Config.write_file(config_path, %{
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => "DCACCOUNT:file"
             })

    qr_env = Map.put(file_env, "DC_ACCOUNT_QR", "   ")
    assert {:ok, cfg} = Config.load([], qr_env)
    assert cfg.account_qr == "DCACCOUNT:file"

    # Whitespace-only file account_qr resolves to nil (password present).
    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "account_qr" => "   "
             })

    assert {:ok, cfg} = Config.load([], file_env)
    assert cfg.account_qr == nil
  end

  test "whitespace-only send_control_token resolves to nil", %{tmp: tmp} do
    config_path = Path.join(tmp, "whitespace-token.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "send_control_token" => "   "
             })

    file_env =
      TestHelpers.base_env(tmp)
      |> Map.drop(["DC_ADDR", "DC_PASSWORD", "DC_ALLOWLIST", "DEFAULT_CWD", "SEND_CONTROL_TOKEN"])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], file_env)
    assert cfg.send_control_token == nil

    # Whitespace-only env token also falls through to nil (not the file-less default "").
    env = Map.put(TestHelpers.base_env(tmp), "SEND_CONTROL_TOKEN", "   ")
    assert {:ok, cfg} = Config.load([], env)
    assert cfg.send_control_token == nil
  end

  test "legacy dc.account_qr alias is lifted when flat key is whitespace-only", %{tmp: tmp} do
    config_path = Path.join(tmp, "legacy-qr-whitespace.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "dc" => %{"account_qr" => "DCACCOUNT:legacy"},
               "account_qr" => "   ",
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.delete("DC_ADDR")
      |> Map.delete("DC_PASSWORD")
      |> Map.delete("DC_ACCOUNT_QR")
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == "DCACCOUNT:legacy"

    # Flat non-blank still wins over the legacy alias.
    assert :ok =
             Config.write_file(config_path, %{
               "dc" => %{"account_qr" => "DCACCOUNT:legacy"},
               "account_qr" => "DCACCOUNT:flat",
               "allowlist" => "alice@example.org",
               "default_cwd" => work
             })

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.account_qr == "DCACCOUNT:flat"
  end

  test "non-binary file values are preserved (false, lists, integers)", %{tmp: tmp} do
    config_path = Path.join(tmp, "non-binary-values.json")
    work = TestHelpers.work_dir(tmp)

    assert :ok =
             Config.write_file(config_path, %{
               "addr" => "bridge@example.org",
               "password" => "x",
               "allowlist" => "alice@example.org",
               "default_cwd" => work,
               "ack_enabled" => false,
               "pi_args" => ["--mode", "rpc"],
               "send_control_port" => 4568
             })

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop([
        "DC_ADDR",
        "DC_PASSWORD",
        "DC_ALLOWLIST",
        "DEFAULT_CWD",
        "ACK_ENABLED",
        "PI_ARGS",
        "SEND_CONTROL_PORT"
      ])
      |> Map.put("PI_DC_CONFIG", config_path)

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.ack_enabled == false
    assert cfg.pi_args == ["--mode", "rpc"]
    assert cfg.send_control_port == 4568
  end

  test "malformed JSON values return token-free errors instead of crashing", %{tmp: tmp} do
    work = TestHelpers.work_dir(tmp)
    config_path = Path.join(tmp, "malformed.json")

    base_file = %{
      "addr" => "bridge@example.org",
      "password" => "x",
      "allowlist" => "alice@example.org",
      "default_cwd" => work,
      "data_dir" => Path.join(tmp, "data"),
      "dc_server" => TestHelpers.fake_dc_path(),
      "pi_bin" => TestHelpers.fake_pi_path()
    }

    drop_keys = [
      "DC_ADDR",
      "DC_PASSWORD",
      "DC_BACKUP",
      "DC_ACCOUNT_QR",
      "DC_ALLOWLIST",
      "DATA_DIR",
      "DC_SERVER",
      "PI_BIN",
      "PI_ARGS",
      "DEFAULT_CWD",
      "STEER_MODE",
      "LOG_LEVEL",
      "SEND_CONTROL_TOKEN"
    ]

    env =
      TestHelpers.base_env(tmp)
      |> Map.drop(drop_keys)
      |> Map.put("PI_DC_CONFIG", config_path)

    cases = [
      {%{"allowlist" => 123}, "invalid allowlist"},
      {%{"allowlist" => %{"a" => 1}}, "invalid allowlist"},
      {%{"allowlist" => ["alice@example.org", %{"a" => 1}]}, "invalid allowlist"},
      {%{"allowlist" => [true]}, "invalid allowlist"},
      {%{"allowlist" => [nil]}, "invalid allowlist"},
      {%{"allowlist" => [1.5]}, "invalid allowlist"},
      {%{"allowlist" => [["alice@example.org"]]}, "invalid allowlist"},
      {%{"pi_args" => 123}, "invalid pi_args"},
      {%{"pi_args" => %{"a" => 1}}, "invalid pi_args"},
      {%{"pi_args" => ["--mode", 123]}, "invalid pi_args"},
      {%{"pi_args" => ["--mode", %{"a" => 1}]}, "invalid pi_args"},
      {%{"piArgs" => ["--model", 123]}, "invalid pi_args"},
      {%{"piArgs" => 123}, "invalid pi_args"},
      {%{"piArgs" => true}, "invalid pi_args"},
      {%{"piArgs" => %{"a" => 1}}, "invalid pi_args"},
      {%{"addr" => 123}, "invalid addr: expected a string"},
      {%{"addr" => %{"a" => 1}}, "invalid addr: expected a string"},
      {%{"password" => 123}, "invalid password: expected a string"},
      {%{"password" => true}, "invalid password: expected a string"},
      {%{"backup" => 123}, "invalid backup: expected a string"},
      {%{"backup" => ["x"]}, "invalid backup: expected a string"},
      {%{"send_control_token" => 123}, "invalid send control token: expected a string"},
      {%{"send_control_token" => %{"a" => 1}}, "invalid send control token: expected a string"},
      {%{"commands" => ["/help", 123]}, "invalid command:"},
      {%{"commands" => ["/help", %{"a" => 1}]}, "invalid command:"},
      {%{"commands" => ["/help", ["/pwd"]]}, "invalid command:"},
      {%{"commands" => ["/help", 1.5]}, "invalid command:"},
      {%{"chats" => %{"42" => %{"cwd" => 123}}}, "invalid chat 42 cwd"},
      {%{"chats" => %{"42" => %{"cwd" => %{"a" => 1}}}}, "invalid chat 42 cwd"},
      {%{"chats" => %{"42" => %{"mode" => 123}}}, "invalid chat 42 mode"},
      {%{"chats" => %{"42" => %{"mode" => ["steer"]}}}, "invalid chat 42 mode"},
      {%{"chats" => %{"42" => %{"commands" => [123]}}}, "invalid chat 42 command:"},
      {%{"chats" => %{"42" => %{"commands" => 123}}}, "invalid chat 42 command:"},
      {%{"data_dir" => 123}, "invalid data dir: expected a string"},
      {%{"data_dir" => %{"a" => 1}}, "invalid data dir: expected a string"},
      {%{"default_cwd" => 123}, "invalid default cwd: expected a string"},
      {%{"default_cwd" => %{"a" => 1}}, "invalid default cwd: expected a string"},
      {%{"steer_mode" => ["steer"]}, "invalid steer mode: expected a string"},
      {%{"steer_mode" => 123}, "invalid steer mode: expected a string"},
      {%{"log_level" => 123}, "invalid log level: expected a string"},
      {%{"log_level" => true}, "invalid log level: expected a string"},
      {%{"dc_server" => true}, "invalid dc server: expected a string"},
      {%{"dc_server" => 123}, "invalid dc server: expected a string"},
      {%{"pi_bin" => 1.5}, "invalid pi bin: expected a string"},
      {%{"pi_bin" => %{"a" => 1}}, "invalid pi bin: expected a string"}
    ]

    for {extra, needle} <- cases do
      assert :ok = Config.write_file(config_path, Map.merge(base_file, extra))

      assert {:error, msg} = Config.load([], env),
             "expected error for #{inspect(extra)}"

      assert msg =~ needle,
             "for #{inspect(extra)}: expected #{inspect(needle)} in #{inspect(msg)}"
    end

    # Integer allowlist elements are chat ids and remain valid.
    assert :ok =
             Config.write_file(
               config_path,
               Map.merge(base_file, %{"allowlist" => ["alice@example.org", 42]})
             )

    assert {:ok, cfg} = Config.load([], env)
    assert cfg.allowlist == ["alice@example.org", "42"]
  end

  test "write_file with %Config{} writes valid JSON 0600; directory target errors and leaves no temp",
       %{tmp: tmp} do
    assert {:ok, cfg} = Config.load([], TestHelpers.base_env(tmp))
    path = Path.join(tmp, "struct-config.json")
    assert :ok = Config.write_file(path, cfg)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    decoded = path |> File.read!() |> PiDcBridge.Json.decode()
    assert decoded["addr"] == "bridge@example.org"
    assert decoded["password"] == "supersecret"
    assert decoded["steer_mode"] == "steer"

    dir_target = Path.join(tmp, "target-dir")
    File.mkdir_p!(dir_target)

    assert {:error, msg} =
             Config.write_file(dir_target, %{"addr" => "bridge@example.org"})

    assert msg =~ "bad path: cannot write config file:"
    refute msg =~ "could not remove temporary file"
    assert File.dir?(dir_target)
    assert Path.wildcard(Path.join(tmp, "*.tmp.*")) == []
    assert Path.wildcard(Path.join(dir_target, "*.tmp.*")) == []
  end

  test "write_file encode failure creates no temp file and emits no removal note", %{tmp: tmp} do
    path = Path.join(tmp, "unencodable.json")

    assert {:error, msg} = Config.write_file(path, %{"value" => self()})
    assert msg =~ "bad path: cannot write config file:"
    refute msg =~ "could not remove temporary file"
    refute File.exists?(path)
    assert Path.wildcard(Path.join(tmp, "*.tmp.*")) == []
  end

  test "warns when the config file is group or world accessible, never on 0600", %{tmp: tmp} do
    path = Path.join(tmp, "perm.json")
    File.write!(path, "{}")
    File.chmod!(path, 0o644)

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        assert {:ok, %{}} = Config.load_file(path)
      end)

    assert log =~ "accessible by other users"

    File.chmod!(path, 0o600)

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        assert {:ok, %{}} = Config.load_file(path)
      end)

    refute log =~ "accessible by other users"
  end

  test "Config.redact redacts string-keyed and atom-keyed maps without adding keys" do
    string_map = %{
      "password" => "pw-sentinel-secret",
      "send_control_token" => "tok-sentinel-secret",
      "account_qr" => "qr-sentinel-secret",
      "backup" => "/home/sentinel/backup-secret.tar",
      "addr" => "bridge@example.org"
    }

    redacted = Config.redact(string_map)
    assert redacted["password"] == "***"
    assert redacted["send_control_token"] == "***"
    assert redacted["account_qr"] == "***"
    assert redacted["backup"] == "***"
    assert redacted["addr"] == "bridge@example.org"
    refute Map.has_key?(redacted, :password)
    refute Map.has_key?(redacted, :send_control_token)
    refute Map.has_key?(redacted, :account_qr)
    refute Map.has_key?(redacted, :backup)
    assert Enum.sort(Map.keys(redacted)) == Enum.sort(Map.keys(string_map))
    refute inspect(redacted) =~ "pw-sentinel-secret"
    refute inspect(redacted) =~ "tok-sentinel-secret"
    refute inspect(redacted) =~ "qr-sentinel-secret"
    refute inspect(redacted) =~ "backup-secret.tar"

    assert Config.redact(%{"password" => "", "send_control_token" => nil}) == %{
             "password" => nil,
             "send_control_token" => nil
           }

    assert Config.redact(%{password: "pw-sentinel-secret"}) == %{password: "***"}

    struct_redacted =
      Config.redact(%Config{
        password: "pw-sentinel-secret",
        send_control_token: "tok-sentinel-secret",
        account_qr: "qr-sentinel-secret"
      })

    assert struct_redacted.password == "***"
    assert struct_redacted.send_control_token == "***"
    assert struct_redacted.account_qr == "***"
  end

  test "Config.log_level maps validated strings explicitly with safe fallback" do
    for {level, expected} <- [
          {"debug", :debug},
          {"info", :info},
          {"notice", :notice},
          {"warning", :warning},
          {"error", :error},
          {"critical", :critical},
          {"WARNING", :warning}
        ] do
      assert Config.log_level(%Config{log_level: level}) == expected,
             "for #{inspect(level)}"
    end

    assert Config.log_level(%Config{log_level: "bogus"}) == :info
    assert Config.log_level(%Config{log_level: nil}) == :info
    assert Config.log_level(%Config{log_level: :warning}) == :warning
    assert Config.log_level(%Config{log_level: :something_else}) == :info
  end

  test "allowlisted_addresses from loaded config excludes numeric entries" do
    # Loaded config allowlist is already normalized; helper must still filter.
    cfg = %Config{allowlist: ["alice@example.org", "42"]}
    assert Config.allowlisted_addresses(cfg) == ["alice@example.org"]
    assert Config.allowlisted_addresses(%Config{allowlist: ["42"]}) == []
  end
end
