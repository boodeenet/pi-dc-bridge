defmodule PiDcBridge.SessionTest do
  use ExUnit.Case, async: true

  alias PiDcBridge.Session

  test "default is the legacy session name" do
    assert Session.default() == "default"
    assert Session.normalize(nil) == {:ok, "default"}
    assert Session.normalize("") == {:ok, "default"}
    assert Session.normalize("  \t ") == {:ok, "default"}
  end

  test "normalize trims, lowercases and validates" do
    assert Session.normalize(" Work ") == {:ok, "work"}
    assert Session.normalize("WORK-1.x_y") == {:ok, "work-1.x_y"}
    assert Session.normalize(String.duplicate("a", 32)) == {:ok, String.duplicate("a", 32)}
  end

  test "normalize rejects invalid names and non-strings" do
    assert Session.normalize(String.duplicate("a", 33)) == :error
    assert Session.normalize("bad name!") == :error
    assert Session.normalize("bad/name") == :error
    assert Session.normalize("bad@name") == :error
    assert Session.normalize(42) == :error
    assert Session.normalize(:work) == :error
    assert Session.normalize(["work"]) == :error
  end

  test "valid?/1 checks the raw name pattern" do
    assert Session.valid?("work")
    assert Session.valid?(" Work ")
    assert Session.valid?(String.duplicate("a", 32))
    refute Session.valid?(nil)
    refute Session.valid?("")
    refute Session.valid?("   ")
    refute Session.valid?(String.duplicate("a", 33))
    refute Session.valid?("bad name!")
    refute Session.valid?(42)
  end

  test "parse_optional treats absent as legacy nil and blank/invalid as error" do
    assert Session.parse_optional(nil) == {:ok, nil}
    assert Session.parse_optional(" Work ") == {:ok, "work"}
    assert Session.parse_optional("default") == {:ok, "default"}
    assert Session.parse_optional("") == :error
    assert Session.parse_optional("   ") == :error
    assert Session.parse_optional("bad name!") == :error
    assert Session.parse_optional(String.duplicate("a", 33)) == :error
    assert Session.parse_optional(42) == :error
  end
end
