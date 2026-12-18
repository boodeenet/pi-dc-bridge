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
