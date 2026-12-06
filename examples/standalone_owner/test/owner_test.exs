defmodule StandaloneOwnerTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.File, as: Store
  alias MedEx.StreamWriter

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "standalone-" <> suffix)
    test = self()

    keeper =
      spawn(fn ->
        {:ok, guard} = StandaloneOwner.RootOwner.start_link(root)
        send(test, {:root_owner, guard})

        receive do
          {:close_root, requester} ->
            result = close_root(guard, System.monotonic_time(:millisecond) + 5_000)
            send(requester, {:root_closed, self(), result})
            # A failed test must preserve an uncertain lock until this VM exits.
            if result != :ok, do: Process.sleep(:infinity)
        end
      end)

    assert_receive {:root_owner, guard}

    on_exit(fn ->
      send(keeper, {:close_root, self()})
      assert_receive {:root_closed, ^keeper, :ok}, 6_000
      File.rm_rf!(root)
    end)

    %{root: root, guard: guard}
  end

  test "pressure settles synchronously and a stale timer cannot checkpoint the next group", f do
    {:ok, state} =
      StandaloneOwner.open(Path.join(f.root, "local-1"), f.guard,
        pending_frames: 2,
        interval_ms: 10_000
      )

    frame = fn n -> StandaloneOwner.frame(state.stream, n, :binary.copy(<<0>>, 32)) end
    {:ok, one} = StandaloneOwner.stage(state, frame.(0))
    {_, old, deadline} = one.timer
    {:ok, same} = StandaloneOwner.timer(one, old)
    assert elem(same.timer, 2) == deadline
    {:ok, two} = StandaloneOwner.stage(same, frame.(1))
    assert two.timer == nil and two.receipt.durable_sequence == 2
    {:ok, three} = StandaloneOwner.stage(two, frame.(2))
    {:ok, ignored} = StandaloneOwner.timer(three, old)
    assert ignored == three and ignored.receipt.durable_sequence == 2
    {:ok, verified} = StandaloneOwner.close(ignored)
    assert verified.sealed and verified.receipt.durable_sequence == 3
  end

  test "pure schedule refusal leaves the owned root usable", f do
    dir = Path.join(f.root, "local-1")
    assert {:error, :invalid_interval} = StandaloneOwner.open(dir, f.guard, interval_ms: 0)
    refute File.exists?(dir)
    assert :sys.get_state(f.guard).consumers == %{}
    assert {:ok, state} = StandaloneOwner.open(dir, f.guard)

    assert {:ok, state} =
             StandaloneOwner.stage(state, StandaloneOwner.frame(state.stream, 0, <<0::256>>))

    assert {:ok, _} = StandaloneOwner.close(state)
  end

  test "oldest deadline causes explicit timer checkpoint without a fresh source record", f do
    {:ok, state} = StandaloneOwner.open(Path.join(f.root, "local-1"), f.guard, interval_ms: 20)

    {:ok, pending} =
      StandaloneOwner.stage(
        state,
        StandaloneOwner.frame(state.stream, 0, :binary.copy(<<0>>, 32))
      )

    receive do
      {:owner_checkpoint, token} ->
        {:ok, settled} = StandaloneOwner.timer(pending, token)
        assert settled.receipt.durable_sequence == 1
        assert {:ok, _} = StandaloneOwner.close(settled)
    after
      1000 -> flunk("owner timer did not arrive")
    end
  end

  test "owner death drops stage; explicit confirmation and successor replay preserve source", f do
    test = self()
    dir = Path.join(f.root, "local-1")

    owner =
      spawn(fn ->
        {:ok, state} = StandaloneOwner.open(dir, f.guard)

        {:ok, pending} =
          StandaloneOwner.stage(
            state,
            StandaloneOwner.frame(state.stream, 0, :binary.copy(<<0>>, 32))
          )

        send(test, {:pending, pending.writer, pending.stream})

        receive do
          :stop_owner -> :ok
        end
      end)

    assert_receive {:pending, writer, spec}
    monitor = Process.monitor(writer)
    send(owner, :stop_owner)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}
    {:ok, prefix} = Store.confirm_prefix(dir, stream: spec, fence: "local-1", root_owner: f.guard)
    assert prefix.receipt.durable_sequence == 0 and prefix.index == nil

    {:ok, next} =
      StandaloneOwner.open_successor(
        Path.join(f.root, "local-2"),
        f.guard,
        dir,
        "local-1",
        prefix.receipt,
        fence: "local-2"
      )

    frame = StandaloneOwner.frame(spec, 0, :binary.copy(<<1>>, 32))
    {:ok, staged} = StandaloneOwner.stage(next, frame)
    {:ok, reset} = StandaloneOwner.discard(staged)
    assert {:ok, %{pending_operations: 0}} = StreamWriter.stats(reset.writer, reset.fence, 1000)
    {:ok, replayed} = StandaloneOwner.stage(reset, frame)
    assert {:ok, verified} = StandaloneOwner.close(replayed)
    assert verified.receipt.durable_sequence == 1
  end

  test "quiescent handoff retains exact chunk references without copying history", f do
    directory = Path.join(f.root, "local-1")
    {:ok, state} = StandaloneOwner.open(directory, f.guard, interval_ms: 10_000)
    frame = StandaloneOwner.frame(state.stream, 0, :binary.copy(<<1>>, 32))
    {:ok, staged} = StandaloneOwner.stage(state, frame)
    {:ok, ready} = StandaloneOwner.settle(staged)
    {:ok, prefix} = StreamWriter.retire_with_prefix(ready.writer, ready.fence, 5_000)
    :ok = StandaloneOwner.stop(ready)
    assert prefix.receipt == ready.receipt
    assert prefix.provenance.durability == :confirmed

    {:ok, confirmed} =
      Store.confirm_prefix(directory,
        stream: ready.stream,
        fence: ready.fence,
        root_owner: f.guard,
        known_receipt: ready.receipt,
        verified_prefix: prefix
      )

    target = Path.join(f.root, "local-2")

    {:ok, prepared} =
      Store.prepare_successor(target,
        stream: ready.stream,
        fence: "local-2",
        root_owner: f.guard,
        predecessor: confirmed
      )

    assert File.ls!(target) == []
    {:ok, next} = StandaloneOwner.open(target, f.guard, fence: "local-2", predecessor: prepared)

    {:ok, staged} =
      StandaloneOwner.stage(
        next,
        StandaloneOwner.frame(next.stream, 1, :binary.copy(<<2>>, 32))
      )

    {:ok, verified} = StandaloneOwner.close(staged)
    assert verified.index.schema_version == 4
    assert Enum.map(verified.index.segments, & &1.fence) == ["local-1", "local-2"]
    assert verified.receipt.durable_sequence == 2
    assert File.exists?(Path.join(directory, "00000001.mec4"))
    assert length(Path.wildcard(Path.join(target, "*.mec4"))) == 1
  end

  test "sparse event-only use validates exact decimal and raw bytes without a writer" do
    {:ok, spec} = StandaloneOwner.descriptor()
    {:ok, bytes} = StandaloneOwner.event_only(spec, <<0, 255>>)
    assert {:ok, event} = MedEx.Serialization.measurement(bytes)
    assert event.raw == {:bytes, <<0, 255>>}
    assert event.metrics["value"] == {:value, 125, -2, :unknown}
  end

  defp close_root(guard, deadline) do
    case StandaloneOwner.RootOwner.stop(guard) do
      {:error, :root_busy} = busy ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(5)
          close_root(guard, deadline)
        else
          busy
        end

      result ->
        result
    end
  end
end
