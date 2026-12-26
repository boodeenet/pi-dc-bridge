defmodule PiDcBridge.PortEnvTest do
  use ExUnit.Case, async: true

  alias PiDcBridge.PortEnv

  defp child_env(env) do
    env
    |> PortEnv.for_child()
    |> Enum.reduce(env, fn {key, value}, acc ->
      key = to_string(key)

      case value do
        false -> Map.delete(acc, key)
        chars -> Map.put(acc, key, to_string(chars))
      end
    end)
  end

  test "strips bridge credentials and pi extension settings from child env" do
    env = %{
      "PATH" => "/usr/bin",
      "DC_PASSWORD" => "pw-secret",
      "DC_ACCOUNT_QR" => "DCACCOUNT:https://example.org/#secret",
      "DC_BACKUP" => "/home/user/backup.tar",
      "SEND_CONTROL_TOKEN" => "tok-secret",
      "PI_DC_CONFIG" => "/home/user/config.json",
      "DELTACHAT_BRIDGE_TOKEN" => "ext-token",
      "DELTACHAT_BRIDGE_URL" => "http://127.0.0.1:4567",
      "DELTACHAT_BRIDGE_STATE" => "/home/user/state.json",
      "PI_DC_BRIDGE_TOKEN" => "alias-token",
      "DC_ADDR" => "bridge@example.org",
      "HOME" => "/home/user"
    }

    child = child_env(env)

    refute Map.has_key?(child, "DC_PASSWORD")
    refute Map.has_key?(child, "DC_ACCOUNT_QR")
    refute Map.has_key?(child, "DC_BACKUP")
    refute Map.has_key?(child, "SEND_CONTROL_TOKEN")
    refute Map.has_key?(child, "PI_DC_CONFIG")
    refute Map.has_key?(child, "DELTACHAT_BRIDGE_TOKEN")
    refute Map.has_key?(child, "DELTACHAT_BRIDGE_URL")
    refute Map.has_key?(child, "DELTACHAT_BRIDGE_STATE")
    refute Map.has_key?(child, "PI_DC_BRIDGE_TOKEN")

    assert child["DC_ADDR"] == "bridge@example.org"
    assert child["HOME"] == "/home/user"
    assert child["PATH"] == "/usr/bin"
  end

  test "strips RELEASE_* and release root from PATH when running from a release" do
    env = %{
      "PATH" => "/opt/app/erts/bin:/opt/app/bin:/usr/bin",
      "RELEASE_ROOT" => "/opt/app",
      "RELEASE_COOKIE" => "cookie-secret",
      "RELEASE_NODE" => "pi_dc_bridge@127.0.0.1"
    }

    child = child_env(env)

    refute Map.has_key?(child, "RELEASE_COOKIE")
    refute Map.has_key?(child, "RELEASE_NODE")
    assert child["PATH"] == "/usr/bin"
  end

  test "keeps RELEASE_* variables when not running from a release" do
    env = %{"PATH" => "/usr/bin", "RELEASE_NODE" => "custom"}

    child = child_env(env)

    assert child["RELEASE_NODE"] == "custom"
  end
end
