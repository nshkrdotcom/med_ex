defmodule MedEx.Storage.RootLockProtocolTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.RootLock

  test "all split boundaries accept exactly one complete lock response" do
    for split <- 0..5 do
      <<prefix::binary-size(^split), suffix::binary>> = "locked\n"
      assert {:more, ^prefix} = RootLock.handshake("", prefix)
      assert :ok = RootLock.handshake(prefix, suffix)
    end

    assert :ok = RootLock.handshake("", "locked\n")
  end

  test "reject malformed or excessive bytes, including an extra response" do
    for bytes <- ["lockeD\n", "locked\n\n", "locked\nlocked\n", "unexpected", <<255>>] do
      assert {:error, :root_lock_failed} = RootLock.handshake("", bytes)
    end

    assert {:error, :root_lock_failed} = RootLock.handshake("locked\n", "x")
  end
end
