defmodule StandaloneOwner.RootOwnerTest do
  use ExUnit.Case, async: true

  test "root process death halts the VM while a detached authority consumer is alive" do
    assert {_, 1} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             Process.unlink(guard)
             parent = self()
             spawn(fn ->
               {:ok, _} = GenServer.call(guard, {:med_ex_root_ownership, root})
               send(parent, :worker_admitted)
               Process.sleep(:infinity)
             end)
             receive do :worker_admitted -> :ok after 1_000 -> System.halt(41) end
             Process.exit(guard, :kill)
             Process.sleep(1_000)
             System.halt(42)
             """)
  end

  test "replacing the trusted root fails closed even though the old lock is alive" do
    assert {_, 1} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             Process.unlink(guard)
             File.rename!(root, root <> ".old")
             File.mkdir!(root)
             File.chmod!(root, 0o700)
             GenServer.call(guard, {:med_ex_root_ownership, root})
             System.halt(42)
             """)
  end

  test "explicit close refuses a live authority consumer and releases only after normal exit" do
    assert {_, 0} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             {worker, monitor} = spawn_monitor(fn ->
               {:ok, _} = GenServer.call(guard, {:med_ex_root_ownership, root})
               send(parent, :worker_admitted)
               receive do :settled -> :ok end
             end)
             receive do :worker_admitted -> :ok after 1_000 -> System.halt(41) end
             {:error, :root_busy} = StandaloneOwner.RootOwner.stop(guard)
             send(worker, :settled)
             receive do {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok end
             close = fn close, remaining ->
               case StandaloneOwner.RootOwner.stop(guard) do
                 :ok -> :ok
                 {:error, :root_busy} when remaining > 0 -> Process.sleep(5); close.(close, remaining - 1)
                 _ -> System.halt(43)
               end
             end
             :ok = close.(close, 200)
             {:ok, successor} = StandaloneOwner.RootOwner.start_link(root)
             :ok = StandaloneOwner.RootOwner.stop(successor)
             """)
  end

  test "immutable read proof does not enlist a live reader for writable fail-stop" do
    assert {_, 0} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             {reader, monitor} = spawn_monitor(fn ->
               {:ok, _} = MedEx.Storage.RootAuthority.request_read(guard, root)
               send(parent, :reader_admitted)
               receive do :done -> :ok end
             end)
             receive do :reader_admitted -> :ok after 1_000 -> System.halt(41) end
             :ok = StandaloneOwner.RootOwner.stop(guard)
             send(reader, :done)
             receive do {:DOWN, ^monitor, :process, ^reader, :normal} -> :ok end
             """)
  end

  test "a process using both read and write authority keeps its write obligation" do
    assert {_, 0} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             spawn(fn ->
               {:ok, write} = MedEx.Storage.RootAuthority.request(guard, root)
               {:ok, ^write} = MedEx.Storage.RootAuthority.request_read(guard, root)
               send(parent, :both_admitted)
               Process.sleep(:infinity)
             end)
             receive do :both_admitted -> :ok after 1_000 -> System.halt(41) end
             {:error, :root_busy} = StandaloneOwner.RootOwner.stop(guard)
             System.halt(0)
             """)
  end

  test "an abnormal authority-consumer exit cannot justify graceful release" do
    assert {_, 0} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             {worker, monitor} = spawn_monitor(fn ->
               {:ok, _} = GenServer.call(guard, {:med_ex_root_ownership, root})
               send(parent, :worker_admitted)
               Process.sleep(:infinity)
             end)
             receive do :worker_admitted -> :ok after 1_000 -> System.halt(41) end
             Process.exit(worker, :kill)
             receive do {:DOWN, ^monitor, :process, ^worker, :killed} -> :ok end
             inspect_close = fn inspect_close, remaining ->
               case StandaloneOwner.RootOwner.stop(guard) do
                 {:error, :root_quiescence_unknown} -> :ok
                 {:error, :root_busy} when remaining > 0 -> Process.sleep(5); inspect_close.(inspect_close, remaining - 1)
                 _ -> System.halt(43)
               end
             end
             :ok = inspect_close.(inspect_close, 200)
             System.halt(0)
             """)
  end

  defp child(body) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "standalone-root-" <> suffix)
    source = Path.expand("../lib/root_owner.ex", __DIR__)
    executable = System.find_executable("elixir") || flunk("elixir executable is required")
    Code.ensure_loaded!(MedEx.Storage.EffectiveUID)
    sdk_ebin = MedEx.Storage.EffectiveUID |> :code.which() |> List.to_string() |> Path.dirname()

    try do
      System.cmd(
        executable,
        [
          "--erl",
          "+S 2:2",
          "-pa",
          sdk_ebin,
          "-r",
          source,
          "-e",
          "root = #{inspect(root)}\n" <> body
        ],
        stderr_to_stdout: true
      )
    after
      File.rm_rf!(root)
      File.rm_rf!(root <> ".old")
    end
  end
end
