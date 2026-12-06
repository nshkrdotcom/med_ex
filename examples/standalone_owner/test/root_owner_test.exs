defmodule StandaloneOwner.RootOwnerTest do
  use ExUnit.Case, async: true

  test "root process death halts the VM while a detached authority consumer is alive" do
    assert {_, 1} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             Process.unlink(guard)
             parent = self()
             spawn(fn ->
               {:ok, proof} = MedEx.Storage.RootAuthority.request(guard, root)
               {:ok, _} = MedEx.Storage.RootAuthority.begin_consumer(guard, root, proof, :write)
               send(parent, :worker_admitted)
               Process.sleep(:infinity)
             end)
             receive do :worker_admitted -> :ok after 1_000 -> System.halt(41) end
             Process.exit(guard, :kill)
             Process.sleep(1_000)
             System.halt(42)
             """)
  end

  test "active guardian and actual lock helper loss stop the service domain" do
    for failure <- [
          "Process.exit(state.guardian, :kill)",
          ~s|System.cmd("kill", ["-TERM", Integer.to_string(pid)])|
        ] do
      root = fresh_root()

      try do
        assert {output, 1} =
                 run_child(root, """
                 {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
                 state = :sys.get_state(guard)
                 {:ok, proof} = MedEx.Storage.RootAuthority.request(guard, root)
                 {:ok, _scope} = MedEx.Storage.RootAuthority.begin_consumer(guard, root, proof, :write)
                 {:os_pid, pid} = Port.info(state.port, :os_pid)
                 IO.puts("ACTIVE_HELPER=" <> Integer.to_string(pid))
                 #{failure}
                 Process.sleep(2_000)
                 System.halt(42)
                 """)

        [_, pid] = Regex.run(~r/ACTIVE_HELPER=(\d+)/, output)

        assert {_, 0} =
                 System.cmd("flock", ["-w", "5", Path.join(root, ".capture-root.lock"), "true"])

        assert helper_retired?(pid, 100)
      after
        File.rm_rf!(root)
      end
    end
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

  test "explicit close refuses a live consumer and releases only after checked completion" do
    assert {_, 0} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             {worker, monitor} = spawn_monitor(fn ->
               {:ok, proof} = MedEx.Storage.RootAuthority.request(guard, root)
               {:ok, scope} = MedEx.Storage.RootAuthority.begin_consumer(guard, root, proof, :write)
               send(parent, :worker_admitted)
               receive do :settled -> MedEx.Storage.RootAuthority.finish_consumer(guard, scope, :completed) end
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
               {:ok, _} = MedEx.Storage.RootAuthority.request(guard, root)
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
               {:ok, _} = MedEx.Storage.RootAuthority.begin_consumer(guard, root, write, :write)
               {:ok, ^write} = MedEx.Storage.RootAuthority.request(guard, root)
               send(parent, :both_admitted)
               Process.sleep(:infinity)
             end)
             receive do :both_admitted -> :ok after 1_000 -> System.halt(41) end
             {:error, :root_busy} = StandaloneOwner.RootOwner.stop(guard)
             System.halt(0)
             """)
  end

  test "even a normal exit without explicit retirement halts the domain" do
    assert {_, 1} =
             child("""
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             parent = self()
             spawn(fn ->
               {:ok, proof} = MedEx.Storage.RootAuthority.request(guard, root)
               {:ok, _} = MedEx.Storage.RootAuthority.begin_consumer(guard, root, proof, :read)
               send(parent, :worker_admitted)
             end)
             receive do :worker_admitted -> :ok after 1_000 -> System.halt(41) end
             Process.sleep(1_000)
             System.halt(42)
             """)
  end

  test "killed live writer stops its domain and a cold successor retains the ACK" do
    root = fresh_root()
    on_exit(fn -> File.rm_rf!(root) end)

    {output, 1} =
      run_child(root, """
      {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
      {:ok, state} = StandaloneOwner.open(Path.join(root, "local-1"), guard)
      {:ok, pending} = StandaloneOwner.stage(state, StandaloneOwner.frame(state.stream, 0, <<1::256>>))
      {:ok, ready} = StandaloneOwner.settle(pending)
      1 = ready.receipt.durable_sequence
      IO.puts("ACK:" <> Base.encode64(MedEx.Serialization.bytes(ready.receipt)))
      Process.unlink(ready.writer)
      Process.exit(ready.writer, :kill)
      Process.sleep(5_000)
      System.halt(42)
      """)

    assert [_, encoded] = Regex.run(~r/^ACK:([A-Za-z0-9+\/=]+)$/m, output)
    receipt = Base.decode64!(encoded)
    previous = Path.join([root, "local-1", "00000001.mec4"])
    original = File.read!(previous)

    # Require the actual lock to become available; no deletion or replacement
    # of the old inode. A stalled helper makes this test fail.
    assert {_, 0} =
             System.cmd("flock", ["-w", "5", Path.join(root, ".capture-root.lock"), "true"])

    assert {output, 0} =
             run_child(root, """
             {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
             {:ok, spec} = StandaloneOwner.descriptor()
             {:ok, known} = MedEx.Receipt.parse(#{inspect(receipt)})
             {:ok, recovered} = MedEx.Storage.File.recover(Path.join(root, "local-1"),
               stream: spec, fence: "local-1", root_owner: guard, known_receipt: known)
             true = recovered.receipt == known
             {:ok, next} = StandaloneOwner.open_successor(Path.join(root, "local-2"), guard,
               Path.join(root, "local-1"), "local-1", known, fence: "local-2")
             {:ok, pending} = StandaloneOwner.stage(next, StandaloneOwner.frame(spec, 1, <<2::256>>))
             {:ok, final} = StandaloneOwner.close(pending)
             2 = final.receipt.durable_sequence
             ["local-1", "local-2"] = Enum.map(final.index.segments, & &1.fence)
             :ok = StandaloneOwner.RootOwner.stop(guard)
             IO.puts("SUCCESSOR_VERIFIED")
             """)

    assert String.contains?(output, "SUCCESSOR_VERIFIED")
    assert File.read!(previous) == original
  end

  defp helper_retired?(pid, attempts) do
    cond do
      not File.exists?("/proc/" <> pid) ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        helper_retired?(pid, attempts - 1)
    end
  end

  defp fresh_root do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    Path.join(System.tmp_dir!(), "standalone-root-" <> suffix)
  end

  defp child(body) do
    root = fresh_root()

    try do
      run_child(root, body)
    after
      File.rm_rf!(root)
      File.rm_rf!(root <> ".old")
    end
  end

  defp run_child(root, body) do
    source = Path.expand("../lib/root_owner.ex", __DIR__)
    recipe = Path.expand("../lib/standalone_owner.ex", __DIR__)
    executable = System.find_executable("elixir") || flunk("elixir executable is required")
    Code.ensure_loaded!(MedEx.Storage.EffectiveUID)
    sdk_ebin = MedEx.Storage.EffectiveUID |> :code.which() |> List.to_string() |> Path.dirname()

    System.cmd(
      executable,
      [
        "--erl",
        "+S 2:2",
        "-pa",
        sdk_ebin,
        "-r",
        source,
        "-r",
        recipe,
        "-e",
        "root = #{inspect(root)}\n" <> body
      ],
      stderr_to_stdout: true
    )
  end
end
