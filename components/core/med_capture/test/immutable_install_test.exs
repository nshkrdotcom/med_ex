defmodule MedEx.ImmutableInstallTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.File, as: Store
  alias MedEx.Storage.Objects

  test "publication cut, exact retry and conflicting final" do
    dir = Path.join(System.tmp_dir!(), "immutable-install-" <> Objects.nonce())
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    name = "object.index.mej1"
    path = Path.join(dir, name)
    opts = [namespace: :index, max_bytes: 64]

    before_sync = fn
      :before_object_sync -> {:error, :injected}
      _ -> :ok
    end

    assert {:error, {:not_committed, :injected}} =
             Store.install_immutable(dir, name, "bytes", opts ++ [hook: before_sync])

    refute File.exists?(path)

    after_link = fn
      :after_object_link -> {:error, :injected}
      _ -> :ok
    end

    assert {:error, {:unknown, :injected}} =
             Store.install_immutable(dir, name, "bytes", opts ++ [hook: after_link])

    assert File.read!(path) == "bytes"
    assert :ok = Store.install_immutable(dir, name, "bytes", opts)
    assert {:error, :immutable_conflict} = Store.install_immutable(dir, name, "other", opts)
    assert File.read!(path) == "bytes"
    link = Path.join(dir, "link.index.mej1")
    File.ln_s!(path, link)

    assert {:error, :immutable_conflict} =
             Store.install_immutable(dir, "link.index.mej1", "bytes", opts)

    File.rm!(link)

    synced = "synced.index.mej1"

    after_directory_sync = fn
      :after_object_install -> {:error, :lost_after_sync}
      _ -> :ok
    end

    assert {:error, {:unknown, :lost_after_sync}} =
             Store.install_immutable(dir, synced, "bytes", opts ++ [hook: after_directory_sync])

    assert File.read!(Path.join(dir, synced)) == "bytes"
    assert :ok = Store.install_immutable(dir, synced, "bytes", opts)
    assert {:error, :immutable_conflict} = Store.install_immutable(dir, synced, "other", opts)
  end
end
