defmodule MedEx.Storage.RootLockProtocolTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.{EffectiveUID, Objects, RootLock}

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

  test "a prepared cancellation and active release reap the exact helper before reuse" do
    root = Path.join(System.tmp_dir!(), "root-lock-" <> Objects.nonce())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    path = Path.join(root, "lock")
    {:ok, uid} = EffectiveUID.resolve()
    assert {:ok, identity} = RootLock.ensure_file(path, uid)

    for operation <- [:cancel, :release] do
      assert {:ok, guardian, monitor, port, tag} = RootLock.prepare(path)
      assert {:os_pid, pid} = Port.info(port, :os_pid)
      assert {_, 1} = System.cmd("flock", ["-n", path, "true"])
      assert {:error, :root_in_use} = RootLock.prepare(path)

      if operation == :release, do: assert(:ok = RootLock.activate(guardian, monitor, tag))
      assert :ok = apply(RootLock, operation, [guardian, monitor, tag])
      refute File.exists?("/proc/#{pid}")
      assert {_, 0} = System.cmd("flock", ["-n", path, "true"])
      assert {:ok, ^identity} = RootLock.file_identity(path, uid)
    end
  end

  test "lock inode installation never adopts a symlink or replaces an existing inode" do
    root = Path.join(System.tmp_dir!(), "root-lock-" <> Objects.nonce())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, uid} = EffectiveUID.resolve()
    target = Path.join(root, "target")
    path = Path.join(root, "lock")
    File.write!(target, "unchanged")
    File.ln_s!(target, path)
    assert {:error, :untrusted_lock_file} = RootLock.ensure_file(path, uid)
    assert File.read!(target) == "unchanged"
    File.rm!(path)
    assert {:ok, identity} = RootLock.ensure_file(path, uid)
    assert {:ok, ^identity} = RootLock.ensure_file(path, uid)
  end

  test "concurrent ensure_file callers converge on one lock inode" do
    root = Path.join(System.tmp_dir!(), "root-lock-race-" <> Objects.nonce())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, uid} = EffectiveUID.resolve()
    path = Path.join(root, "lock")

    results =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> RootLock.ensure_file(path, uid) end) end)
      |> Task.await_many(5_000)

    identities = Enum.map(results, fn {:ok, id} -> id end)
    assert length(Enum.uniq(identities)) == 1
    assert {:ok, hd(identities)} == RootLock.file_identity(path, uid)
    assert File.ls!(root) == ["lock"]
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "existing lock does not authorize removal of another staging inode" do
    root = Path.join(System.tmp_dir!(), "root-lock-stage-" <> Objects.nonce())
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, uid} = EffectiveUID.resolve()
    path = Path.join(root, "lock")
    stage = path <> ".tmp." <> Objects.nonce()
    File.write!(stage, "other initializer")
    assert {:ok, identity} = RootLock.ensure_file(path, uid)
    assert {:ok, ^identity} = RootLock.ensure_file(path, uid)
    assert File.read!(stage) == "other initializer"
    assert Enum.sort(File.ls!(root)) == Enum.sort(["lock", Path.basename(stage)])
  end

  test "failed publication and cleanup barriers retain the appropriate lock evidence" do
    {:ok, uid} = EffectiveUID.resolve()

    source_path = RootLock.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
    source = File.read!(source_path)

    io_error = "#{inspect(__MODULE__)}.injected_io_error()"

    for {suffix, operation, replacement, published?, staged?} <- [
          {Link, "File.ln(tmp, path)", io_error, false, true},
          {PublishSync, "Objects.sync_directory(Path.dirname(path)), do: remove_stage(tmp)",
           io_error <> ", do: remove_stage(tmp)", true, true},
          {Remove, "File.rm(tmp)", io_error, true, true},
          {RemoveSync, "Objects.sync_directory(Path.dirname(tmp))", io_error, true, false}
        ] do
      root = Path.join(System.tmp_dir!(), "root-lock-barrier-" <> Objects.nonce())
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      path = Path.join(root, "lock")
      foreign = path <> ".tmp.foreign"
      File.write!(foreign, "foreign")

      module = Module.concat(__MODULE__, suffix)

      assert [_] = :binary.matches(source, operation)

      instrumented =
        source
        |> String.replace(
          "defmodule MedEx.Storage.RootLock do",
          "defmodule #{inspect(module)} do"
        )
        |> String.replace(operation, replacement)

      # Compile a separate module so async tests never observe altered SDK code.
      assert [{^module, _}] = Code.compile_string(instrumented, source_path)
      assert {:error, :eio} = module.ensure_file(path, uid)
      assert File.exists?(path) == published?
      assert File.read!(foreign) == "foreign"

      stages = Path.wildcard(path <> ".tmp.*") -- [foreign]
      assert length(stages) == 1 == staged?

      if published? do
        assert {:ok, id} = RootLock.file_identity(path, uid)

        for stage <- stages do
          assert {:ok, ^id} = RootLock.file_identity(stage, uid)
        end

        assert {:ok, ^id} = RootLock.ensure_file(path, uid)
        assert Path.wildcard(path <> ".tmp.*") -- [foreign] == stages
      end
    end
  end

  def injected_io_error, do: {:error, :eio}
end
