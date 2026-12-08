defmodule MedEx.StreamWriterTest do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{Closed, IntegritySpan, Receipt, Staged, StreamWriter}
  alias MedEx.Storage.File, as: Store

  setup do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    fixture
  end

  test "staging, duplicate, full buffer and conflict are filesystem-pure", f do
    {:ok, writer} = F.start(f, limits: %{pending_frames: 2})
    {:ok, initial} = StreamWriter.receipt(writer, "f1", 1000)
    before = inventory(f.dir)

    assert {:error, :not_owner} =
             Task.async(fn -> StreamWriter.push(writer, "f1", F.frame(0), 1000) end)
             |> Task.await()

    assert {:error, :stale_fence} = StreamWriter.checkpoint(writer, "stale", F.effect())

    assert {:ok, %Staged{classification: :fresh, accepted_sequence: 1}} =
             StreamWriter.push(writer, "f1", F.frame(0), 1000)

    assert {:ok, %Staged{classification: :staged_duplicate}} =
             StreamWriter.push(writer, "f1", F.frame(0), 1000)

    assert {:ok, %Staged{pressure?: true}} = StreamWriter.push(writer, "f1", F.frame(1), 1000)
    assert {:error, :checkpoint_required} = StreamWriter.push(writer, "f1", F.frame(2), 1000)
    assert {:error, :checkpoint_required} = StreamWriter.finish(writer, "f1", F.effect())
    assert {:ok, ^initial} = StreamWriter.receipt(writer, "f1", 1000)
    assert inventory(f.dir) == before
    assert {:ok, committed} = StreamWriter.checkpoint(writer, "f1", F.effect())
    assert committed.journal_generation == initial.journal_generation + 1
    assert {committed.durable_sequence, committed.durable_sample} == {2, 1920}

    assert {:ok, %Staged{classification: :committed_duplicate, pending_operations: 0}} =
             StreamWriter.push(writer, "f1", F.frame(0), 1000)

    after_commit = inventory(f.dir)
    assert {:ok, ^committed} = StreamWriter.checkpoint(writer, "f1", F.effect())
    assert inventory(f.dir) == after_commit

    assert {:ok, %{oldest_pending_mono: nil, oldest_pending_age_ms: nil}} =
             StreamWriter.stats(writer, "f1", 1000)

    assert {:ok, %Closed{} = closed} = StreamWriter.finish(writer, "f1", F.effect())
    assert closed.receipt.journal_generation == committed.journal_generation + 1
    assert {:ok, ^closed} = StreamWriter.finish(writer, "f1", F.effect())

    assert {:error, :terminal_conflict} =
             StreamWriter.interrupt(writer, "f1", "other_reason", F.effect())

    assert {:ok, prefix} = F.recover(f)
    assert prefix.terminal_recorded and not prefix.sealed and prefix.index_status == :absent

    assert {:ok, verified} =
             Store.reconcile_terminal(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner,
               known_receipt: closed.receipt
             )

    assert verified.sealed
    assert {:ok, index} = F.verified(verified)
    assert {:ok, bytes} = Store.read_verified_segment(index, 0, F.expected(verified))
    assert bytes == F.frame(0).payload <> F.frame(1).payload
  end

  test "staging owns only the bounded payload, including slices of larger transport batches", f do
    {:ok, writer} = F.start(f)
    frame = F.frame(0)
    batch = frame.payload <> :binary.copy(<<7>>, 1_048_576)
    payload = binary_part(batch, 0, byte_size(frame.payload))
    assert :binary.referenced_byte_size(payload) > byte_size(payload)

    assert {:ok, %Staged{pending_bytes: 1920}} =
             StreamWriter.push(writer, "f1", %{frame | payload: payload}, 1000)

    %{group: %{frames: [stored], first: first, last: last}} = :sys.get_state(writer)

    for retained <- [stored, first, last] do
      assert retained.payload == frame.payload
      assert :binary.referenced_byte_size(retained.payload) == byte_size(retained.payload)
    end

    terminal = F.finish_and_verify(writer, f)
    assert {:ok, index} = F.verified(terminal.recovered)
    assert {:ok, bytes} = Store.read_verified_segment(index, 0, F.expected(terminal.recovered))
    assert bytes == frame.payload
  end

  test "sample-only gap stages alone; discard resets A and never D", f do
    {:ok, writer} = F.start(f)

    gap = %{
      id: "gap1",
      first_sequence: 0,
      next_sequence: 0,
      irreversible: true,
      span: %IntegritySpan{
        stream_id: "audio",
        source_epoch: 0,
        code: :source_gap,
        source: "device",
        first_sample: 0,
        end_sample: 20
      }
    }

    assert {:ok, %Staged{accepted_sequence: 0, accepted_sample: 20, pressure?: true}} =
             StreamWriter.record_gap(writer, "f1", gap, 1000)

    assert {:ok, %Staged{classification: :staged_duplicate}} =
             StreamWriter.record_gap(writer, "f1", gap, 1000)

    assert {:error, :checkpoint_required} = StreamWriter.push(writer, "f1", F.frame(0, 20), 1000)
    assert {:ok, %{durable_sample: 0}} = StreamWriter.discard(writer, "f1", 1000)
    assert {:ok, %Staged{accepted_sample: 20}} = StreamWriter.record_gap(writer, "f1", gap, 1000)

    assert {:ok, %{durable_sequence: 0, durable_sample: 20}} =
             StreamWriter.checkpoint(writer, "f1", F.effect())

    assert {:ok, %Staged{classification: :committed_duplicate}} =
             StreamWriter.record_gap(writer, "f1", gap, 1000)

    assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0, 20), 1000)
    terminal = F.finish_and_verify(writer, f)
    assert terminal.index.gaps == [gap]
  end

  test "volatile conflict never invents a stored comparison; durable conflict has a witness",
       f do
    for durable? <- [false, true] do
      local = %{f | dir: Path.join(f.root, "conflict-#{durable?}")}
      {:ok, writer} = F.start(local)
      {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
      if durable?, do: assert({:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect()))
      before = inventory(local.dir)
      bad = %{F.frame(0) | payload: :binary.copy(<<1, 0>>, 960)}
      assert {:error, :duplicate_conflict} = StreamWriter.push(writer, "f1", bad, 1000)
      assert inventory(local.dir) == before
      assert {:error, :duplicate_conflict} = StreamWriter.checkpoint(writer, "f1", F.effect())
      assert {:ok, _} = StreamWriter.discard(writer, "f1", 1000)
      assert {:error, :duplicate_conflict} = StreamWriter.push(writer, "f1", F.frame(1), 1000)

      assert {:ok, %Closed{status: :failed} = closed} =
               StreamWriter.fail_conflict(writer, "f1", F.effect())

      assert {:ok, ^closed} = StreamWriter.fail_conflict(writer, "f1", F.effect())
      assert closed.receipt.durable_sequence == if(durable?, do: 1, else: 0)

      assert closed.reason ==
               if(durable?, do: "duplicate_conflict", else: "volatile_duplicate_conflict")

      assert {:ok, prefix} = F.recover(local)
      assert length(prefix.index.spans) == if(durable?, do: 1, else: 0)
    end
  end

  test "owner death discards stage; closed resources precede successor recovery", f do
    test = self()

    owner =
      spawn(fn ->
        {:ok, writer} = F.start(f)
        {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
        send(test, {:writer, writer})

        receive do
          :exit -> :ok
        end
      end)

    assert_receive {:writer, writer}
    monitor = Process.monitor(writer)
    send(owner, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}
    assert {:ok, prefix} = F.recover(f)
    assert prefix.receipt.durable_sequence == 0 and prefix.index == nil
    refute prefix.terminal_recorded
  end

  test "known nonadmission leaves PID usable; expired admitted wait retires without caller kill",
       f do
    test = self()
    barrier = :atomics.new(1, [])

    hook = fn
      :before_journal_append ->
        if :atomics.get(barrier, 1) == 1 do
          send(test, {:admitted, self()})

          receive do
            :release -> :ok
          end
        else
          :ok
        end

      _ ->
        :ok
    end

    {:ok, writer} = StreamWriter.start_link_internal(F.opts(f), Store, hook)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    past = System.monotonic_time(:millisecond) - 1

    assert {:error, {:not_committed, :expired}} =
             StreamWriter.checkpoint(writer, "f1", %{admit_by: past, wait_until: past})

    assert Process.alive?(writer)
    :atomics.put(barrier, 1, 1)
    monitor = Process.monitor(writer)

    assert {:error, {:unknown, :writer_call_failed}} =
             StreamWriter.checkpoint(writer, "f1", F.effect(500))

    assert_receive {:admitted, ^writer}
    assert Process.alive?(writer)
    assert {:error, :writer_active} = F.recover(f)
    send(writer, :release)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    assert {:ok, prefix} = F.recover(f)
    assert prefix.receipt.durable_sequence == 1
  end

  test "storage exception reports its origin without disclosing the payload or changing outcome",
       f do
    secret = "private-storage-failure-payload"
    armed = :atomics.new(1, [])

    hook = fn stage ->
      if stage == :before_journal_append and :atomics.get(armed, 1) == 1,
        do: raise(ArgumentError, secret)

      :ok
    end

    {:ok, writer} = StreamWriter.start_link_internal(F.opts(f), Store, hook)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    monitor = Process.monitor(writer)
    :atomics.put(armed, 1, 1)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:unknown, :storage_exception}} =
                 StreamWriter.checkpoint(writer, "f1", F.effect())

        assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
      end)

    assert log =~ "medex_storage_failure kind=error reason=ArgumentError"
    assert log =~ "MedEx.Storage.File.append"
    refute log =~ secret
    assert {:ok, prefix} = F.recover(f)
    assert prefix.receipt.durable_sequence == 0
  end

  test "effect admitted before cutoff may succeed during the separate outcome wait", f do
    counter = :atomics.new(1, [])

    hook = fn stage ->
      if stage == :before_journal_append and :atomics.get(counter, 1) == 1, do: Process.sleep(30)
      :ok
    end

    {:ok, writer} = StreamWriter.start_link_internal(F.opts(f), Store, hook)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    :atomics.put(counter, 1, 1)
    now = System.monotonic_time(:millisecond)

    assert {:ok, receipt} =
             StreamWriter.checkpoint(writer, "f1", %{admit_by: now + 20, wait_until: now + 1000})

    assert receipt.durable_sequence == 1
    assert Process.alive?(writer)
    F.retire(writer)
  end

  test "abnormal owner death cannot interrupt an admitted effect's resource lifetime", f do
    test = self()
    armed = :atomics.new(1, [])

    hook = fn
      :before_journal_append ->
        if :atomics.get(armed, 1) == 1 do
          send(test, {:admitted_owner_effect, self()})

          receive do
            :release -> :ok
          end
        else
          :ok
        end

      _ ->
        :ok
    end

    owner =
      spawn(fn ->
        {:ok, writer} = StreamWriter.start_link_internal(F.opts(f), Store, hook)
        {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
        send(test, {:owned_writer, writer})
        :atomics.put(armed, 1, 1)
        StreamWriter.checkpoint(writer, "f1", F.effect(2000))
      end)

    assert_receive {:owned_writer, writer}
    assert_receive {:admitted_owner_effect, ^writer}
    monitor = Process.monitor(writer)
    Process.exit(owner, :kill)
    assert {:error, :writer_active} = F.recover(f)
    assert Process.alive?(writer)
    send(writer, :release)
    assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 2000
    assert {:ok, prefix} = F.recover(f)
    assert prefix.receipt.durable_sequence == 1
  end

  test "recovery retains the exact imported receipt at every journal boundary", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, first} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)
    {:ok, prefix} = F.recover(f)

    {last, receipts} =
      Enum.reduce(["f2", "f3"], {prefix, [first]}, fn fence, {prior, receipts} ->
        next = %{f | dir: Path.join(f.root, fence)}
        {:ok, writer} = F.start(next, fence: fence, predecessor: prior)
        {:ok, receipt} = StreamWriter.receipt(writer, fence, 1000)
        F.retire(writer, fence)
        {:ok, recovered} = F.recover(next, fence: fence)
        {recovered, [receipt | receipts]}
      end)

    [_current, second, ^first] = receipts
    assert last.provenance.ancestor_receipts == [second, first]
  end

  test "prepared successor binds immutable receipt, root incarnation and destination", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, durable} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)
    {:ok, prefix} = F.recover(f, known_receipt: durable)
    next = %{f | dir: Path.join(f.root, "successor")}

    occupied = %{f | dir: Path.join(f.root, "occupied-successor")}
    File.mkdir!(occupied.dir)
    File.chmod!(occupied.dir, 0o700)
    marker = Path.join(occupied.dir, "retained")
    File.write!(marker, "evidence")

    assert {:error, {:retired_unknown, :attempt_exists}} =
             Store.prepare_successor(
               occupied.dir,
               F.opts(occupied, fence: "f2", predecessor: prefix)
             )

    assert File.read!(marker) == "evidence"

    {:ok, prepared} =
      Store.prepare_successor(next.dir, F.opts(next, fence: "f2", predecessor: prefix))

    refute File.exists?(Path.join(next.dir, "00000001.mec4"))
    assert {:error, _} = F.start(next, fence: "wrong", predecessor: prepared)
    assert {:ok, successor} = F.start(next, fence: "f2", predecessor: prepared)
    assert {:ok, receipt} = StreamWriter.receipt(successor, "f2", 1000)
    assert receipt.durable_sample == durable.durable_sample and receipt.journal_generation == 1
    assert receipt.journal_id != durable.journal_id
    assert {:ok, _} = StreamWriter.push(successor, "f2", F.frame(1), 1000)
    terminal = F.finish_and_verify(successor, next, "f2")
    assert terminal.receipt.durable_sample == 1920
    assert {:ok, ^durable} = Receipt.parse(durable)
  end

  test "prepared successor invalidates on destination replacement or root incarnation change",
       f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, durable} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)
    {:ok, prefix} = F.recover(f, known_receipt: durable)
    changed = %{f | dir: Path.join(f.root, "changed-destination")}

    {:ok, prepared} =
      Store.prepare_successor(changed.dir, F.opts(changed, fence: "f2", predecessor: prefix))

    moved = changed.dir <> "-original"
    File.rename!(changed.dir, moved)
    File.cp_r!(moved, changed.dir)
    File.chmod!(changed.dir, 0o700)

    assert {:error, {:not_committed, :stale_prepared_successor}} =
             F.start(changed, fence: "f2", predecessor: prepared)

    refute File.exists?(Path.join(changed.dir, "00000001.mec4"))

    renewed = %{f | dir: Path.join(f.root, "new-incarnation")}

    {:ok, prepared} =
      Store.prepare_successor(renewed.dir, F.opts(renewed, fence: "f3", predecessor: prefix))

    :sys.replace_state(f.root_owner, &%{&1 | token: make_ref()})

    assert {:error, {:not_committed, :stale_prepared_successor}} =
             F.start(renewed, fence: "f3", predecessor: prepared)

    refute File.exists?(Path.join(renewed.dir, "00000001.mec4"))
  end

  test "lost admission after preparation publishes no identity and preserves unreachable files",
       f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)
    {:ok, prefix} = F.recover(f)
    next = %{f | dir: Path.join(f.root, "unpublished")}

    {:ok, prepared} =
      Store.prepare_successor(next.dir, F.opts(next, fence: "f2", predecessor: prefix))

    before = inventory(next.dir)
    assert map_size(before) == 0
    past = System.monotonic_time(:millisecond) - 1

    assert {:error, {:not_committed, _}} =
             F.start(next,
               fence: "f2",
               predecessor: prepared,
               admit_by: past,
               wait_until: past + 1000
             )

    assert inventory(next.dir) == before
    refute File.exists?(Path.join(next.dir, "00000001.mec4"))
  end

  test "source admission reserves five generations and terminal-only consumes final two", f do
    assert {:error, :insufficient_budget} =
             MedEx.RecordingPlan.preflight(F.opts(f, limits: %{generations: 4}))

    refute File.exists?(f.dir)
    {:ok, writer} = F.start(f, limits: %{generations: 5})
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    F.retire(writer)
    {:ok, prefix} = F.recover(f)
    next = %{f | dir: Path.join(f.root, "terminal-only")}

    assert {:error, :insufficient_budget} =
             F.start(next, fence: "f2", predecessor: prefix, limits: %{generations: 5})

    assert {:ok, successor} =
             F.start(next,
               fence: "f2",
               predecessor: prefix,
               terminal_only: true,
               limits: %{generations: 5}
             )

    assert {:error, :terminal_only} = StreamWriter.push(successor, "f2", F.frame(1), 1000)
    assert {:error, :terminal_only} = StreamWriter.finish(successor, "f2", F.effect())
    assert {:ok, closed} = StreamWriter.interrupt(successor, "f2", "unknown_tail", F.effect())
    assert closed.receipt.durable_sequence == 1
    assert {:ok, ^closed} = StreamWriter.interrupt(successor, "f2", "unknown_tail", F.effect())

    assert {:error, :terminal_conflict} =
             StreamWriter.interrupt(successor, "f2", "different", F.effect())
  end

  defp inventory(dir),
    do: Map.new(File.ls!(dir), fn name -> {name, File.read!(Path.join(dir, name))} end)
end
