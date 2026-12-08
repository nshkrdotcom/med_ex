defmodule MedEx.StorageConformanceTest do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Store
  alias MedEx.Storage.Journal

  setup do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    fixture
  end

  test "bounded object range retains native path traversal failure", f do
    path = Path.join(f.dir, "not-a-directory")
    File.mkdir_p!(f.dir)
    File.write!(path, "data")

    assert {:error, {:read_failed, :enotdir}} =
             MedEx.Storage.Objects.read_range(Path.join(path, "child"), 0, 1, 8)
  end

  defp sealed(fixture) do
    {:ok, writer} = F.start(fixture)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    F.finish_and_verify(writer, fixture).recovered
  end

  test "independent golden chunks, index and PCM verify without generated expectations",
       f do
    source = Path.expand("../../med_core/test/fixtures/current_format/golden", __DIR__)

    source =
      if File.dir?(source), do: source, else: Path.join(__DIR__, "fixtures/current_format/golden")

    File.mkdir_p!(f.dir)
    File.chmod!(f.dir, 0o700)

    for name <- File.ls!(Path.join(source, "terminal-v4")),
        do: File.cp!(Path.join([source, "terminal-v4", name]), Path.join(f.dir, name))

    {:ok, spec} = Serialization.stream_spec(File.read!(Path.join(source, "descriptor.mej1")))
    {:ok, receipt} = MedEx.Receipt.parse(File.read!(Path.join(source, "receipt.mej1")))

    assert {:ok, recovered} =
             Store.recover(f.dir,
               stream: spec,
               fence: "fence-1",
               root_owner: f.root_owner,
               known_receipt: receipt
             )

    assert recovered.receipt == receipt and recovered.index.schema_version == 4 and
             recovered.sealed

    assert {:ok, ^receipt} = MedEx.Receipt.terminal_receipt(recovered.index, recovered, receipt)
    assert {:ok, index} = F.verified(recovered)
    expected = F.expected(recovered)
    assert {:ok, <<0, 1, 128>>} = Store.read_verified_segment(index, 0, expected)
    assert {:error, :segment_not_found} = Store.read_verified_segment(index, 1, expected)

    wrong = %{
      type: "identity",
      schema: "unsupported",
      stream: spec,
      fence: "fence-1",
      journal_id: "journal",
      predecessor: nil
    }

    {envelope, _} = Journal.envelope(1, Journal.zero(), wrong)

    preamble =
      Journal.preamble(1, %{fence: "fence-1", journal_id: "journal", stream_id: spec.stream_id})

    File.write!(Path.join(f.dir, "00000001.mec4"), [preamble, envelope])
    before = dir_inventory(f.dir)

    assert {:error, :identity_mismatch} =
             Store.recover(f.dir, stream: spec, fence: "fence-1", root_owner: f.root_owner)

    assert {:error, :identity_mismatch} =
             Store.reconcile_terminal(f.dir,
               stream: spec,
               fence: "fence-1",
               root_owner: f.root_owner
             )

    assert dir_inventory(f.dir) == before
  end

  test "recovery and reconciliation refuse internal or duplicate options without mutation", f do
    _prefix = sealed(f)
    before = dir_inventory(f.dir)
    test_pid = self()
    probe = fn _ -> send(test_pid, :unexpected_recovery_hook) end
    base = [stream: f.spec, fence: "f1", root_owner: f.root_owner]

    for bad <- [
          base ++ [storage: :not_allowed],
          base ++ [test_storage: :not_allowed],
          base ++ [fault_hook: probe],
          base ++ [_fault_hook: probe],
          base ++ [recovery_hook: probe],
          base ++ [fence: "dup"]
        ] do
      assert {:error, :invalid_recovery_options} = Store.recover(f.dir, bad)
      assert {:error, :invalid_recovery_options} = Store.reconcile_terminal(f.dir, bad)
      refute_received :unexpected_recovery_hook
      assert dir_inventory(f.dir) == before
    end
  end

  test "a chunk fold authenticates the preamble, every record and the exact sealed bytes", f do
    identity = %{fence: "f1", journal_id: "journal", stream_id: "audio"}
    preamble = Journal.preamble(1, identity)

    {first, hash} =
      Journal.envelope(1, Journal.zero(), %{
        schema: "medex.journal.v4",
        type: "identity",
        stream: f.spec,
        fence: "f1",
        journal_id: "journal",
        predecessor: nil
      })

    {second, _} =
      Journal.envelope(2, hash, %{
        schema: "medex.journal.v4",
        type: "terminal",
        status: "interrupted",
        reason: "source_finished"
      })

    bytes = IO.iodata_to_binary([preamble, first, second])
    path = Path.join(f.root, "00000001.mec4")
    File.write!(path, bytes)

    apply_record = fn record, generation, _, _, acc ->
      {:ok, [{generation, record["type"]} | acc]}
    end

    expected = %{ordinal: 1, previous: nil, identity: identity, allow_torn: false}

    assert {:ok, [{2, "terminal"}, {1, "identity"}], info} =
             Journal.fold(path, expected, [], apply_record)

    assert info.sha256 == Serialization.sha256(bytes) and info.end_offset == byte_size(bytes)
    assert info.generation == 2 and not info.torn_tail
    <<before::binary-size(100), byte, after_bytes::binary>> = bytes
    File.write!(path, <<before::binary, Bitwise.bxor(byte, 1), after_bytes::binary>>)
    assert {:error, :corrupt_chunk_preamble} = Journal.fold(path, expected, [], apply_record)
  end

  defp dir_inventory(dir) do
    dir
    |> File.ls!()
    |> Enum.sort()
    |> Map.new(fn name ->
      path = Path.join(dir, name)
      {name, Serialization.sha256(File.read!(path))}
    end)
  end

  test "read-only recovery reports absent index and explicit reconciliation installs once",
       f do
    prefix = sealed(f)
    index_path = Path.join(f.dir, prefix.index_digest <> ".index.mej1")
    bytes = File.read!(index_path)
    File.rm!(index_path)
    journal_path = Path.join(f.dir, "00000001.mec4")
    journal = File.read!(journal_path)
    assert {:ok, %{terminal_recorded: true, index_status: :absent, sealed: false}} = F.recover(f)
    refute File.exists?(index_path)
    assert File.read!(journal_path) == journal
    opts = [stream: f.spec, fence: "f1", root_owner: f.root_owner]
    assert {:ok, installed} = Store.reconcile_terminal(f.dir, opts)
    assert File.read!(index_path) == bytes
    assert {:ok, ^installed} = Store.reconcile_terminal(f.dir, opts)
    assert File.read!(journal_path) == journal
  end

  test "conflicting or corrupt immutable index is refused without overwrite", f do
    prefix = sealed(f)
    path = Path.join(f.dir, prefix.index_digest <> ".index.mej1")
    File.write!(path, "bad")
    assert {:error, _} = F.recover(f)

    assert {:error, _} =
             Store.reconcile_terminal(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner
             )

    assert File.read!(path) == "bad"
  end

  test "a partial tail is distinct from corrupt acknowledged bytes and unsupported layout", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", F.effect(1000))
    F.retire(writer)
    path = Path.join(f.dir, "00000001.mec4")
    original = File.read!(path)
    File.write!(path, "ME", [:append])
    assert {:ok, %{torn_tail: true, receipt: ^receipt}} = F.recover(f, known_receipt: receipt)
    assert File.read!(path) == original <> "ME"
    File.write!(path, original <> <<255, 254>>)
    assert {:error, :journal_header} = F.recover(f)
    <<head::binary-size(100), byte, rest::binary>> = original
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>)
    assert {:error, :corrupt_chunk_preamble} = F.recover(f)
    File.write!(path, original)
    File.write!(Path.join(f.dir, "unsupported-layout"), "preserved")
    assert {:error, :unsupported_storage_layout} = F.recover(f)
    assert File.read!(Path.join(f.dir, "unsupported-layout")) == "preserved"
  end

  test "bounded segment reads reject tamper, binding errors, symlinks and index replacement",
       f do
    prefix = sealed(f)
    {:ok, index} = F.verified(prefix)
    expected = F.expected(prefix)
    assert {:ok, bytes} = Store.read_verified_segment(index, 0, expected)
    assert bytes == F.frame(0).payload

    assert {:error, :unverified_segment} =
             Store.read_verified_segment(%{index | provenance: nil}, 0, expected)

    assert {:error, :unverified_segment} =
             Store.read_verified_segment(Map.put(index, :undeclared, true), 0, expected)

    assert {:error, _} =
             Store.read_verified_segment(index, 0, %{
               expected
               | descriptor_ref: String.duplicate("f", 64)
             })

    assert {:error, :segment_not_found} = Store.read_verified_segment(index, 1, expected)
    [segment] = prefix.index.segments
    path = Path.join(f.dir, Store.chunk_name(segment.chunk))
    chunk = File.read!(path)
    File.write!(path, :binary.copy(<<1>>, byte_size(chunk)))
    assert {:error, :invalid_chunk_payload} = Store.read_verified_segment(index, 0, expected)
    File.rm!(path)
    outside = Path.join(f.root, "untrusted")
    File.write!(outside, bytes)
    File.ln_s!(outside, path)
    assert {:error, :invalid_chunk_payload} = Store.read_verified_segment(index, 0, expected)
    File.rm!(path)
    File.write!(path, chunk)
    index_path = Path.join(f.dir, prefix.index_digest <> ".index.mej1")
    # Retain the original inode so the replacement cannot coincidentally reuse
    # it. Identical content is insufficient for reusing old file provenance.
    File.rename!(index_path, index_path <> ".old")
    File.cp!(index_path <> ".old", index_path)

    assert {:error, :verification_provenance_changed} =
             Store.read_verified_segment(index, 0, expected)

    assert {:ok, renewed} = F.verified(prefix)
    assert {:ok, ^bytes} = Store.read_verified_segment(renewed, 0, expected)
    GenServer.stop(f.root_owner)
    assert {:error, _} = Store.read_verified_segment(renewed, 0, expected)
  end

  test "logical budgets retain exact prefix at N-1/N/N+1 and reserve terminal bytes", f do
    for n <- [1, 2, 3] do
      local = %{f | dir: Path.join(f.root, "budget-#{n}")}
      {:ok, writer} = F.start(local, limits: %{frames: n})

      for sequence <- 0..(n - 1),
          do: assert({:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000))

      assert {:error, {:capacity, :frame_limit}} =
               StreamWriter.push(writer, "f1", F.frame(n), 1000)

      assert {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
      assert {:ok, terminal} = StreamWriter.interrupt(writer, "f1", "capacity", F.effect(5000))
      assert terminal.receipt.durable_sequence == n
      assert terminal.status == :interrupted
    end
  end

  test "index cap is enforced before allocation and segment provenance checks enlarged files",
       f do
    prefix = sealed(f)
    expected = F.expected(prefix)
    path = Path.join(f.dir, prefix.index_digest <> ".index.mej1")
    bytes = File.read!(path)
    size = byte_size(bytes)
    assert {:ok, verified} = Store.read_verified_index(f.dir, prefix.index_digest, expected, size)

    assert {:error, {:read_failed, :index_capacity}} =
             Store.read_verified_index(f.dir, prefix.index_digest, expected, size - 1)

    for cap <- [0, -1, nil, 1.0, MedEx.RecordingLimits.maximum().index_bytes + 1] do
      assert {:error, :unverified_index} =
               Store.read_verified_index(f.dir, prefix.index_digest, expected, cap)
    end

    File.write!(path, bytes <> " ")

    assert {:error, :verification_provenance_changed} =
             Store.read_verified_segment(verified, 0, expected)

    # Sparse growth exceeds the SDK ceiling without allocating or reading it.
    {:ok, fd} = :file.open(path, [:raw, :binary, :read, :write])
    {:ok, _} = :file.position(fd, MedEx.RecordingLimits.maximum().index_bytes)
    :ok = :file.write(fd, <<0>>)
    :ok = :file.close(fd)
    assert {:error, :invalid_index_file} = Store.read_verified_segment(verified, 0, expected)
    File.write!(path, <<>>)
    assert {:error, :invalid_index_file} = Store.read_verified_segment(verified, 0, expected)
  end

  test "N bounded segment reads reuse immutable index provenance without N journal scans", f do
    {:ok, writer} = F.start(f)

    for sequence <- 0..7 do
      assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000)
      assert {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect(1000))
    end

    terminal = F.finish_and_verify(writer, f)
    {:ok, index} = F.verified(terminal.recovered)
    expected = F.expected(terminal.recovered)
    # Bounded playback proves the requested payload against the sealed index.
    # Damage to the separate identity header makes a full recovery fail, while
    # avoiding any dependence on reading unrelated historical metadata here.
    path = Path.join(f.dir, "00000001.mec4")
    <<_, remaining::binary>> = File.read!(path)
    File.write!(path, <<0, remaining::binary>>)

    for sequence <- 0..7 do
      assert {:ok, bytes} = Store.read_verified_segment(index, sequence * 960, expected)
      assert bytes == F.frame(sequence).payload
    end

    assert {:error, :corrupt_chunk_preamble} = F.recover(f)
  end

  test "another OS root owner is denied and an absent owner cannot admit a writer", f do
    assert {:error, :root_in_use} = MedEx.TestRootOwner.start(f.root)
    GenServer.stop(f.root_owner)
    assert {:error, _} = F.start(f)
    refute File.exists?(f.dir)
  end

  test "permissions changed before checkpoint admission are rechecked before journal append", f do
    changed = :atomics.new(1, [])

    Process.put({StreamWriter, :fault_hook}, fn
      :before_checkpoint_admission ->
        if :atomics.add_get(changed, 1, 1) == 1, do: File.chmod!(f.root, 0o777)
        :ok

      _ ->
        :ok
    end)

    {:ok, writer} = F.start(f)
    {:ok, original} = StreamWriter.receipt(writer, "f1", 1000)
    journal = Path.join(f.dir, "00000001.mec4")
    before = File.read!(journal)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)

    assert {:error, {:not_committed, :ownership_lost_or_sealed}} =
             StreamWriter.checkpoint(writer, "f1", F.effect(1000))

    assert File.read!(journal) == before
    assert {:ok, observed} = StreamWriter.receipt(writer, "f1", 1000)
    assert observed == original
    File.chmod!(f.root, 0o700)
    assert {:ok, committed} = StreamWriter.checkpoint(writer, "f1", F.effect(1000))
    assert committed.durable_sample == 960
    F.retire(writer)
    assert {:ok, %{receipt: ^committed}} = F.recover(f)
  end

  test "active root loss before checkpoint halts its VM without appending", f do
    GenServer.stop(f.root_owner)
    capture_fixture = Path.join(__DIR__, "support/fixture_helper.exs")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    script = """
    Code.require_file(#{inspect(capture_fixture)})
    alias MedEx.CaptureFixture, as: F
    alias MedEx.StreamWriter
    root = #{inspect(f.root)}
    dir = #{inspect(f.dir)}
    {:ok, owner} = MedEx.TestRootOwner.start(root)
    Process.put({StreamWriter, :fault_hook}, fn
      :before_checkpoint_admission ->
        IO.puts("root_loss_before_checkpoint")
        GenServer.stop(owner)
      _ -> :ok
    end)
    {:ok, writer} = F.start(%{root_owner: owner, dir: dir, spec: F.spec()})
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:error, {:not_committed, :ownership_lost_or_sealed}} =
      StreamWriter.checkpoint(writer, "f1", F.effect(1000))
    _ = StreamWriter.retire(writer, "f1", 2000)
    System.halt(90)
    """

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", script],
        stderr_to_stdout: true
      )

    assert output =~ "root_loss_before_checkpoint"
    assert status == 1, output

    {:ok, replacement} = MedEx.TestRootOwner.start(f.root)
    on_exit(fn -> if Process.alive?(replacement), do: GenServer.stop(replacement) end)
    assert {:ok, recovered} = F.recover(%{f | root_owner: replacement})
    assert recovered.receipt.durable_sequence == 0
    assert recovered.receipt.durable_sample == 0
  end

  test "a pre-admission symlink replacement is denied despite the live owner token", f do
    moved = f.root <> "-moved"

    on_exit(fn ->
      if File.exists?(moved) do
        File.rm!(f.root)
        File.rename!(moved, f.root)
      end
    end)

    Process.put({StreamWriter, :fault_hook}, fn
      :before_checkpoint_admission ->
        File.rename!(f.root, moved)
        File.ln_s!(moved, f.root)

      _ ->
        :ok
    end)

    {:ok, writer} = F.start(f)
    journal = Path.join(f.dir, "00000001.mec4")
    before = File.read!(journal)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)

    assert {:error, {:not_committed, :ownership_lost_or_sealed}} =
             StreamWriter.checkpoint(writer, "f1", F.effect(1000))

    assert Process.alive?(f.root_owner)
    assert File.read!(journal) == before
    F.retire(writer)
    File.rm!(f.root)
    File.rename!(moved, f.root)
    assert {:ok, recovered} = F.recover(f)
    assert recovered.receipt.durable_sample == 0
  end

  test "recovery timeout retains the actual lock until its worker quiesces", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, durable} = StreamWriter.checkpoint(writer, "f1", F.effect(1000))
    F.retire(writer)
    {:ok, predecessor} = F.recover(f)
    test = self()

    recovery =
      Task.async(fn ->
        Process.put({Store, :recovery_hook}, fn :quiescence_acquired ->
          send(test, {:worker_locked, self()})

          receive do
            :release -> :ok
          end
        end)

        F.recover(f, timeout: 20)
      end)

    assert_receive {:worker_locked, worker}
    monitor = Process.monitor(worker)
    # The deadline passed, but neither the result nor the quiescence claim can
    # be returned until the actual worker has completed and exited.
    assert Task.yield(recovery, 60) == nil
    assert {:error, :writer_active} = F.recover(f)

    assert {:error, :writer_active} =
             Store.reconcile_terminal(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner
             )

    successor = %{f | dir: Path.join(f.root, "successor")}

    assert {:error, {:not_committed, :writer_active}} =
             F.start(successor, fence: "f2", predecessor: predecessor)

    send(worker, :release)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 2000
    assert {:error, {:read_failed, :timeout}} = Task.await(recovery, 2000)
    assert {:ok, %{receipt: ^durable}} = F.recover(f)
    assert {:ok, next} = F.start(successor, fence: "f2", predecessor: predecessor)
    F.retire(next, "f2")
  end

  test "closure preflight refuses the one-attempt three-generation budget before touching files",
       f do
    assert {:error, :insufficient_budget} = F.start(f, limits: %{generations: 3})
    refute File.exists?(f.dir)
    {:ok, plan} = MedEx.RecordingPlan.preflight(F.opts(f))

    for bytes <- [plan.identity_bytes + plan.closure_reserve_bytes - 1, plan.identity_bytes] do
      assert {:error, :insufficient_budget} = F.start(f, limits: %{journal_bytes: bytes})
      refute File.exists?(f.dir)
    end

    assert {:ok, writer} = F.start(f, limits: %{generations: 5})
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, committed} = StreamWriter.checkpoint(writer, "f1", F.effect())

    assert {:error, {:capacity, :journal_limit}} =
             StreamWriter.push(writer, "f1", F.frame(1), 1000)

    {:ok, terminal} = StreamWriter.finish(writer, "f1", F.effect())
    assert terminal.receipt.journal_generation == committed.journal_generation + 1
  end

  test "service-owned root below a sticky temporary ancestor is supported", _f do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "med-ex-root-" <> suffix)
    {:ok, guard} = MedEx.TestRootOwner.start(root)
    fixture = %{root: root, root_owner: guard, dir: Path.join(root, "f1"), spec: F.spec()}
    on_exit(fn -> F.cleanup(fixture) end)
    {:ok, writer} = F.start(fixture)
    assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    terminal = F.finish_and_verify(writer, fixture)
    assert {:ok, %{receipt: receipt}} = F.recover(fixture)
    assert terminal.receipt == receipt
  end
end

defmodule MedEx.IndexCapAdmissionTest do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.Storage.File, as: Store

  test "oversized index admission does not open or read the index" do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    {:ok, writer} = F.start(fixture)
    {:ok, _} = MedEx.StreamWriter.push(writer, "f1", F.frame(0), 1_000)
    prefix = F.finish_and_verify(writer, fixture).recovered
    path = Path.join(fixture.dir, prefix.index_digest <> ".index.mej1")
    cap = File.stat!(path).size - 1
    expected = F.expected(prefix)
    parent = self()

    worker =
      spawn(fn ->
        receive do
          :read ->
            send(
              parent,
              {:read_result,
               Store.read_verified_index(fixture.dir, prefix.index_digest, expected, cap)}
            )

            receive do
              :stop -> :ok
            end

          :stop ->
            :ok
        end
      end)

    functions = [{:file, :open, 2}, {:file, :read_file, 1}]
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      for function <- functions, do: 1 = :trace.function(session, function, true, [:local])
      1 = :trace.process(session, worker, true, [:call])
      send(worker, :read)
      assert_receive {:read_result, {:error, {:read_failed, :index_capacity}}}, 2_000
      delivered = :trace.delivered(session, worker)
      assert_receive {:trace_delivered, ^worker, ^delivered}
      characters = String.to_charlist(path)
      refute_received {:trace, ^worker, :call, {:file, :open, [^path, _]}}
      refute_received {:trace, ^worker, :call, {:file, :open, [^characters, _]}}
      refute_received {:trace, ^worker, :call, {:file, :read_file, [^path]}}
      refute_received {:trace, ^worker, :call, {:file, :read_file, [^characters]}}
    after
      :trace.session_destroy(session)
      send(worker, :stop)
    end
  end
end
