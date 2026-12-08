defmodule MedEx.StorageV4Test do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{Receipt, Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Store
  alias MedEx.Storage.{Journal, Preflight, Records}

  setup do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    fixture
  end

  defp golden do
    path = Path.expand("../../med_core/test/fixtures/current_format/golden", __DIR__)
    if File.dir?(path), do: path, else: Path.join(__DIR__, "fixtures/current_format/golden")
  end

  defp descriptor,
    do:
      golden()
      |> Path.join("descriptor.mej1")
      |> File.read!()
      |> Serialization.stream_spec()

  defp fixture(f, name) do
    dir = Path.join(f.root, name)
    parent = Path.dirname(dir)
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o700)

    for path <- File.cp_r!(Path.join(golden(), name), dir), File.dir?(path) do
      File.chmod!(path, 0o700)
    end

    dir
  end

  test "the worked two-frame record matches independent bytes, digest and derived range" do
    raw = File.read!(Path.join(golden(), "worked-group-v4.mec4"))
    vector = File.read!(Path.join(golden(), "worked-group-v4.json")) |> JSON.decode!()
    payload = <<1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0>>

    {encoded, digest} =
      Journal.envelope(2, vector["previous_digest"], vector["metadata"], payload)

    assert IO.iodata_to_binary(encoded) == raw
    assert byte_size(raw) == 912
    assert byte_size(Serialization.bytes(vector["metadata"])) == 780
    assert digest == "795594ff41d778ff5c7809a622ad1e90691489ea623f908ddccd22852aed83e1"
    assert {:ok, expected} = Serialization.segment_ref(vector["segment"])

    assert Records.segment(vector["metadata"], %{
             fence: "f_vec_01",
             chunk: 1,
             record_offset: 1024,
             payload_offset: 1888
           }) == expected
  end

  test "a valid record checksum cannot admit noncanonical metadata", f do
    {:ok, writer} = F.start(f)
    {:ok, receipt} = StreamWriter.receipt(writer, "f1", 1_000)
    F.retire(writer)

    metadata = ~s( {"type":"gap"})
    previous = Base.decode16!(receipt.journal_digest, case: :lower)
    header = <<"MEC4", byte_size(metadata)::32, 0::32, 2::64, previous::binary>>
    check = :crypto.hash(:sha256, ["medex.chunk.header.v4", 0, header])
    digest = :crypto.hash(:sha256, ["medex.chunk.record.v4", 0, header, check, metadata])
    File.write!(Path.join(f.dir, "00000001.mec4"), [header, check, metadata, digest], [:append])

    assert {:error, :invalid_mej1} = F.recover(f, known_receipt: receipt)
  end

  test "real-descriptor chunks, rollover and durable conflict recover independently", f do
    {:ok, spec} = descriptor()

    for name <- ["terminal-v4", "rollover-v4", "conflict-v4"] do
      dir = fixture(f, name)

      assert {:ok, prefix} =
               Store.recover(dir, stream: spec, fence: "fence-1", root_owner: f.root_owner)

      assert prefix.sealed and prefix.index.schema_version == 4
      assert {:ok, index} = F.verified(prefix)
      assert {:ok, <<0, 1, 128>>} = Store.read_verified_segment(index, 0, F.expected(prefix))

      if name == "conflict-v4" do
        assert prefix.index.terminal == :failed
        assert prefix.index.terminal_reason == "duplicate_conflict"
        assert [%{code: :duplicate_conflict, event_ids: ["0"]}] = prefix.index.spans
      end

      assert {:ok, receipt} = Receipt.terminal_receipt(prefix.index, prefix, prefix.receipt)
      assert receipt == prefix.receipt
    end
  end

  test "sealed layout proves the terminal boundary but not interior payload bytes", f do
    {:ok, spec} = descriptor()

    for name <- ["terminal-v4", "rollover-v4"] do
      dir = fixture(f, name)
      opts = [stream: spec, fence: "fence-1", root_owner: f.root_owner]
      assert {:ok, prefix} = Store.recover(dir, opts)
      assert {:ok, index} = F.verified(prefix)
      assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

      segment = hd(prefix.index.segments)
      path = Path.join(dir, Journal.chunk_name(segment.chunk))
      bytes = File.read!(path)
      offset = segment.payload_offset
      <<head::binary-size(^offset), byte, tail::binary>> = bytes
      File.write!(path, [head, <<Bitwise.bxor(byte, 1)>>, tail])

      assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

      assert {:error, _} =
               Store.read_verified_segment(index, segment.first_sample, F.expected(prefix))

      assert {:error, _} = Store.recover(dir, opts)
      File.write!(path, bytes)

      last = Path.wildcard(Path.join(dir, "*.mec4")) |> Enum.sort() |> List.last()
      original = File.read!(last)
      File.write!(last, <<0>>, [:append])
      assert {:error, _} = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)
      File.write!(last, original)
      assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)
      File.rm!(last)
      assert {:error, _} = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)
    end
  end

  test "layout rejects malformed chunk namespace, links and anchors", f do
    {:ok, spec} = descriptor()
    dir = fixture(f, "rollover-v4")
    opts = [stream: spec, fence: "fence-1", root_owner: f.root_owner]
    assert {:ok, prefix} = Store.recover(dir, opts)
    assert {:ok, index} = F.verified(prefix)
    first = Path.join(dir, Journal.chunk_name(1))
    last = Path.join(dir, Journal.chunk_name(2))
    first_bytes = File.read!(first)
    last_bytes = File.read!(last)
    layout = fn -> Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner) end
    assert :ok = layout.()

    for {path, bytes, offset} <- [
          {first, first_bytes, 0},
          {first, first_bytes, 96},
          {first, first_bytes, 128},
          {first, first_bytes, byte_size(first_bytes) - 1},
          {last, last_bytes, 8},
          {last, last_bytes, byte_size(last_bytes) - 33}
        ] do
      <<head::binary-size(^offset), byte, tail::binary>> = bytes
      File.write!(path, [head, <<Bitwise.bxor(byte, 1)>>, tail])
      assert {:error, :unverified_sealed_layout} = layout.()
      File.write!(path, bytes)
      assert :ok = layout.()
    end

    wrong = Path.join(dir, Journal.chunk_name(3))
    File.rename!(first, wrong)
    assert {:error, :unverified_sealed_layout} = layout.()
    File.rename!(wrong, first)

    target = Path.join(f.root, "detached-chunk")
    File.rename!(first, target)
    File.ln_s!(target, first)
    assert {:error, :unverified_sealed_layout} = layout.()
    File.rm!(first)
    File.rename!(target, first)
    assert :ok = layout.()
  end

  test "adjacent identity and terminal anchors must have an exact chain", f do
    identity = %{fence: "f1", stream_id: f.spec.stream_id, journal_id: "journal"}
    record = Preflight.identity(f.spec, "f1", "journal", nil)

    terminal = %{
      schema: "medex.journal.v4",
      type: "terminal",
      status: :interrupted,
      reason: "source_interrupted"
    }

    preamble = Journal.preamble(1, identity)
    {first, first_digest} = Journal.envelope(1, Journal.zero(), record)
    path = Path.join(f.root, "anchor.mec4")

    for {generation, prior, valid?} <- [
          {2, first_digest, true},
          {2, Journal.zero(), false},
          {3, first_digest, false}
        ] do
      {last, digest} = Journal.envelope(generation, prior, terminal)
      File.write!(path, [preamble, first, last])
      result = Journal.layout_chunk(path, 1, identity, record, {generation, digest, terminal})

      if valid?,
        do: assert({:ok, _} = result),
        else: assert({:error, :sealed_layout_changed} = result)
    end
  end

  test "layout rejects a terminal generation that cannot fit in the interior extent", f do
    identity = %{fence: "f1", stream_id: f.spec.stream_id, journal_id: "journal"}
    record = Preflight.identity(f.spec, "f1", "journal", nil)

    terminal = %{
      schema: "medex.journal.v4",
      type: "terminal",
      status: :interrupted,
      reason: "source_interrupted"
    }

    preamble = Journal.preamble(1, identity)
    {first, first_digest} = Journal.envelope(1, Journal.zero(), record)
    {last, digest} = Journal.envelope(3, first_digest, terminal)
    path = Path.join(f.root, "impossible-gap.mec4")
    # The terminal and identity anchors are individually authentic, but there
    # is not enough room for the intervening generation, even at the minimum
    # possible MEC4 envelope size.
    File.write!(path, [preamble, first, :binary.copy(<<0>>, 116), last])

    assert {:error, :sealed_layout_changed} =
             Journal.layout_chunk(path, 1, identity, record, {3, digest, terminal})
  end

  test "sealed layout rejects predecessor chains, failed terminals, receipt mismatches, bad extents, stray files and lost custody",
       f do
    {:ok, spec} = descriptor()

    # Ineligible: predecessor chain (successor-v4)
    succ_parent = fixture(f, "successor-v4")
    succ_dir = Path.join(succ_parent, "f_next")

    assert {:ok, succ_prefix} =
             Store.recover(succ_dir, stream: spec, fence: "f_next", root_owner: f.root_owner)

    assert {:ok, succ_index} = F.verified(succ_prefix)

    assert {:error, :unverified_sealed_layout} =
             Store.inspect_sealed_layout(succ_dir, succ_index, succ_prefix.receipt, f.root_owner)

    # Ineligible: failed terminal (conflict-v4)
    conflict_dir = fixture(f, "conflict-v4")

    assert {:ok, conflict_prefix} =
             Store.recover(conflict_dir,
               stream: spec,
               fence: "fence-1",
               root_owner: f.root_owner
             )

    assert {:ok, conflict_index} = F.verified(conflict_prefix)

    assert {:error, :unverified_sealed_layout} =
             Store.inspect_sealed_layout(
               conflict_dir,
               conflict_index,
               conflict_prefix.receipt,
               f.root_owner
             )

    # Mismatched receipt fields, bad extents, stray files, truncated/0-byte chunk, lost custody
    dir = fixture(f, "terminal-v4")
    opts = [stream: spec, fence: "fence-1", root_owner: f.root_owner]
    assert {:ok, prefix} = Store.recover(dir, opts)
    assert {:ok, index} = F.verified(prefix)
    assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

    for bad_receipt <- [
          %{prefix.receipt | journal_generation: prefix.receipt.journal_generation + 1},
          %{prefix.receipt | durable_sequence: prefix.receipt.durable_sequence + 1},
          %{prefix.receipt | durable_sample: prefix.receipt.durable_sample + 1},
          %{prefix.receipt | journal_digest: :binary.copy(<<0>>, 32)}
        ] do
      assert {:error, :unverified_sealed_layout} =
               Store.inspect_sealed_layout(dir, index, bad_receipt, f.root_owner)
    end

    # Bad segment extents (out-of-bounds payload, overlapping/out-of-order)
    seg = hd(index.index.segments)

    bad_extent_index =
      put_in(index.index.segments, [%{seg | byte_size: seg.byte_size + 1_000_000}])

    assert {:error, :unverified_sealed_layout} =
             Store.inspect_sealed_layout(
               dir,
               %{index | index: bad_extent_index},
               prefix.receipt,
               f.root_owner
             )

    # Stray file in directory
    stray = Path.join(dir, "stray.tmp")
    File.write!(stray, "x")

    assert {:error, :unverified_sealed_layout} =
             Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

    File.rm!(stray)
    assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

    # Truncated preamble / 0-byte chunk
    chunk = Path.join(dir, Journal.chunk_name(1))
    original = File.read!(chunk)

    for bad_bytes <- [<<>>, binary_part(original, 0, 64)] do
      File.write!(chunk, bad_bytes)

      assert {:error, :unverified_sealed_layout} =
               Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)
    end

    File.write!(chunk, original)
    assert :ok = Store.inspect_sealed_layout(dir, index, prefix.receipt, f.root_owner)

    # Custody check: dead root owner
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}

    assert {:error, _} = Store.inspect_sealed_layout(dir, index, prefix.receipt, dead)
  end

  test "cold successor resolves exact sibling fence without historical copies", f do
    {:ok, spec} = descriptor()
    parent = fixture(f, "successor-v4")
    dir = Path.join(parent, "f_next")

    assert {:ok, prefix} =
             Store.recover(dir, stream: spec, fence: "f_next", root_owner: f.root_owner)

    assert prefix.index.predecessor.fence == "f_prior"
    assert prefix.index.predecessor.chunk == 1
    assert length(prefix.provenance.ancestor_receipts) == 1
    assert {:ok, index} = F.verified(prefix)

    for sample <- [0, 1] do
      assert {:ok, <<0, 1, 128>>} =
               Store.read_verified_segment(index, sample, F.expected(prefix))
    end

    File.rm!(Path.join([parent, "f_prior", "00000001.mec4"]))

    assert {:error, _} =
             Store.recover(dir, stream: spec, fence: "f_next", root_owner: f.root_owner)
  end

  test "failed arbitrary reason is rejected by the same shared negative vector", f do
    {:ok, spec} = descriptor()
    dir = fixture(f, "negative-v4/failed-arbitrary")

    assert {:error, :invalid_terminal} =
             Store.recover(dir, stream: spec, fence: "fence-1", root_owner: f.root_owner)
  end

  test "rolls consume no receipt generation or source coordinate", f do
    limits = %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1}
    {:ok, writer} = F.start(f, limits: limits)

    assert open_chunk_paths(f.dir) == [Path.join(f.dir, "00000001.mec4")]

    for sequence <- 0..7 do
      assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000)
      assert {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", F.effect())
      assert receipt.journal_generation == sequence + 2
      assert receipt.durable_sequence == sequence + 1
      # Inspect the real BEAM descriptors while the writer is still alive.
      # Rollover must close every predecessor, not just drop its state entry.
      assert Process.alive?(writer)
      assert open_chunk_paths(f.dir) == [Enum.max(Path.wildcard(Path.join(f.dir, "*.mec4")))]
    end

    terminal = F.finish_and_verify(writer, f)
    assert open_chunk_paths(f.dir) == []
    assert terminal.receipt.journal_generation == 10
    assert length(File.ls!(f.dir)) < 8
    assert Enum.max(Enum.map(terminal.index.segments, & &1.chunk)) > 1

    for path <- Path.wildcard(Path.join(f.dir, "*.mec4")),
        do: assert(File.stat!(path).size <= 8192)

    assert {:ok, index} = F.verified(terminal.recovered)

    for sequence <- 0..7 do
      assert {:ok, bytes} =
               Store.read_verified_segment(index, sequence * 960, F.expected(terminal.recovered))

      assert bytes == F.frame(sequence).payload
    end
  end

  test "lost rollover close proof retains the previous FD and cannot be upgraded", f do
    assert_unretired_scope(f, fn ->
      hook = fn
        :after_rollover_close -> {:error, :lost_close_proof}
        _ -> :ok
      end

      limits = %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1}

      %MedEx.Storage.Transfer{handle: initial, result: {:ok, _}} =
        Store.open(F.opts(f, limits: limits, _fault_hook: hook))

      last =
        Enum.reduce(0..1, initial, fn sequence, handle ->
          frame = F.frame(sequence)
          group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))

          assert %MedEx.Storage.Transfer{handle: current, result: {:ok, _}} =
                   Store.commit_batch(handle, {:group, group}, F.effect().admit_by)

          current
        end)

      frame = F.frame(2)
      group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))

      assert %MedEx.Storage.Transfer{
               handle: current,
               result: {:error, {:unknown, {:rollover_close, :lost_close_proof}}}
             } = Store.commit_batch(last, {:group, group}, F.effect().admit_by)

      assert current.fd != last.fd
      assert current.unproved_close_fds == [last.fd]
      assert Store.usage(current).journal_generation == Store.usage(last).journal_generation
      # The hook loses the proof AFTER a real close. Even if the OS shows no
      # old descriptor, the exact unresolved scope must not be discharged.
      assert open_chunk_paths(f.dir) == [Path.join(f.dir, "00000002.mec4")]
      assert {:error, :close_unknown} = Store.close(current)
      assert open_chunk_paths(f.dir) == []
      assert map_size(:sys.get_state(f.root_owner).scopes) == 1
      assert {:error, :close_unknown} = Store.close(current)
    end)
  end

  test "exception after new preamble retains an unproved new descriptor", f do
    assert_unretired_scope(f, fn ->
      armed = :atomics.new(1, [])

      hook = fn
        :after_chunk_preamble_sync ->
          if :atomics.get(armed, 1) == 1, do: raise("preamble fault"), else: :ok

        :after_rollover_close ->
          {:error, :lost_close_proof}

        _ ->
          :ok
      end

      limits = %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1}

      %MedEx.Storage.Transfer{handle: initial, result: {:ok, _}} =
        Store.open(F.opts(f, limits: limits, _fault_hook: hook))

      last =
        Enum.reduce(0..1, initial, fn sequence, handle ->
          frame = F.frame(sequence)
          group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))

          assert %MedEx.Storage.Transfer{handle: current, result: {:ok, _}} =
                   Store.commit_batch(handle, {:group, group}, F.effect().admit_by)

          current
        end)

      :atomics.put(armed, 1, 1)
      frame = F.frame(2)
      group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))

      assert %MedEx.Storage.Transfer{
               handle: current,
               result: {:error, {:unknown, {:rollover_close, :lost_close_proof}}}
             } = Store.commit_batch(last, {:group, group}, F.effect().admit_by)

      assert current.fd == last.fd
      assert [new_fd] = current.unproved_close_fds
      refute new_fd == last.fd
      assert Store.usage(current).journal_generation == Store.usage(last).journal_generation
      assert {:error, :close_unknown} = Store.close(current)
      assert {:error, :close_unknown} = Store.close(current)
    end)
  end

  # Each test has its own private directory. Other async fixtures cannot
  # satisfy the positive observation or affect the empty-set assertion.
  defp open_chunk_paths(dir) do
    for fd <- File.ls!("/proc/self/fd"),
        {:ok, path} <- [File.read_link(Path.join("/proc/self/fd", fd))],
        String.starts_with?(path, dir <> "/"),
        String.ends_with?(path, ".mec4") or String.ends_with?(path, ".mec4 (deleted)"),
        do: path
  end

  defp assert_unretired_scope(f, run) do
    owner = f.root_owner
    monitor = Process.monitor(owner)
    run |> Task.async() |> Task.await()
    assert_receive {:DOWN, ^monitor, :process, ^owner, {:unretired_scope, :normal}}, 2_000
  end

  test "synced empty roll, failed recovery retry and fresh fence retain one prefix", f do
    armed = :atomics.new(1, [])

    hook = fn
      :after_chunk_preamble_sync ->
        if :atomics.get(armed, 1) == 1, do: {:error, :crash_after_roll}, else: :ok

      _ ->
        :ok
    end

    opts = F.opts(f, limits: %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1})
    {:ok, writer} = StreamWriter.start_link_internal(opts, Store, hook)

    for sequence <- 0..1 do
      {:ok, _} = StreamWriter.push(writer, "f1", F.frame(sequence), 1000)
      {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    end

    {:ok, before} = StreamWriter.receipt(writer, "f1", 1000)
    :atomics.put(armed, 1, 1)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(2), 1000)
    monitor = Process.monitor(writer)

    assert {:error, {:unknown, :crash_after_roll}} =
             StreamWriter.checkpoint(writer, "f1", F.effect())

    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    assert {:ok, prefix} = F.recover(f, known_receipt: before)
    assert prefix.receipt == before and prefix.provenance.chunk == 1
    assert prefix.torn_tail
    empty_path = Path.join(f.dir, "00000002.mec4")
    empty_bytes = File.read!(empty_path)
    assert <<"MEH4", _::binary>> = empty_bytes
    expected = [stream: f.spec, fence: "f1", root_owner: f.root_owner, known_receipt: before]

    assert {:error, {:unknown, _}} =
             Store.recover_internal(f.dir, expected, fn :quiescence_acquired ->
               exit(:second_crash)
             end)

    assert File.read!(empty_path) == empty_bytes
    assert {:ok, again} = F.recover(f, known_receipt: before)
    assert again.receipt == before

    missing = %{
      before
      | journal_generation: before.journal_generation + 1,
        journal_digest: String.duplicate("f", 64)
    }

    assert {:error, :missing_committed_record} = F.recover(f, known_receipt: missing)

    assert {:error, :missing_committed_record} =
             F.recover(f, known_receipt: Serialization.bytes(missing))

    assert {:error, {:not_committed, :attempt_exists}} = F.start(f)
    next = %{f | dir: Path.join(f.root, "f2")}
    assert {:ok, successor} = F.start(next, fence: "f2", predecessor: again)

    assert {:error, {:not_committed, :writer_active}} =
             F.start(next, fence: "f2", predecessor: again)

    assert {:ok, _} = StreamWriter.push(successor, "f2", F.frame(2), 1000)
    assert {:ok, advanced} = StreamWriter.checkpoint(successor, "f2", F.effect())
    assert advanced.journal_generation == 2 and advanced.durable_sequence == 3
    F.retire(successor, "f2")
    assert {:ok, recovered} = F.recover(next, fence: "f2", known_receipt: advanced)
    assert recovered.receipt == advanced
    assert File.read!(empty_path) == empty_bytes
  end

  test "complete corrupt rollover fails while truncated unpublished preamble is preserved", f do
    {:ok, spec} = descriptor()
    dir = fixture(f, "empty-roll-v4")
    path = Path.join(dir, "00000002.mec4")
    complete = File.read!(path)
    opts = [stream: spec, fence: "fence-1", root_owner: f.root_owner]
    assert {:ok, prefix} = Store.recover(dir, opts)
    assert prefix.receipt.journal_generation == 2 and prefix.provenance.chunk == 1
    File.write!(path, binary_part(complete, 0, 100))
    assert {:ok, torn} = Store.recover(dir, opts ++ [known_receipt: prefix.receipt])
    assert torn.receipt == prefix.receipt and torn.torn_tail
    <<head::binary-size(100), byte, tail::binary>> = complete
    corrupt = <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>
    File.write!(path, corrupt)
    assert {:error, :corrupt_chunk_preamble} = Store.recover(dir, opts)
    assert File.read!(path) == corrupt
  end

  test "same-size earlier payload damage invalidates a hot handoff and cold recovery", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", F.effect())
    assert {:ok, prefix} = StreamWriter.retire_with_prefix(writer, "f1", 2000)
    [segment] = prefix.provenance.segments
    path = Path.join(f.dir, "00000001.mec4")
    original = File.read!(path)
    offset = segment.payload_offset
    <<head::binary-size(^offset), byte, tail::binary>> = original
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)
    assert File.stat!(path).size == byte_size(original)

    opts = [
      stream: f.spec,
      fence: "f1",
      root_owner: f.root_owner,
      known_receipt: receipt,
      verified_prefix: prefix
    ]

    assert {:error, :journal_digest} = Store.confirm_prefix(f.dir, opts)
    assert {:error, :journal_digest} = F.recover(f, known_receipt: receipt)
  end

  test "a fresh root incarnation invalidates the hot token but preserves cold evidence", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    {:ok, prefix} = StreamWriter.retire_with_prefix(writer, "f1", 2000)
    :sys.replace_state(f.root_owner, &%{&1 | token: make_ref()})

    assert {:ok, recovered} =
             Store.confirm_prefix(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner,
               known_receipt: prefix.receipt,
               verified_prefix: prefix
             )

    assert recovered.receipt == prefix.receipt
    refute recovered.provenance.root_token == prefix.provenance.root_token
  end

  test "a completed append with failed sync is unknown until explicit confirmation", f do
    armed = :atomics.new(1, [])

    hook = fn
      :before_journal_sync ->
        if :atomics.get(armed, 1) == 1, do: {:error, :file_sync_failed}, else: :ok

      _ ->
        :ok
    end

    {:ok, writer} = StreamWriter.start_link_internal(F.opts(f), Store, hook)
    {:ok, before} = StreamWriter.receipt(writer, "f1", 1000)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    :atomics.put(armed, 1, 1)
    monitor = Process.monitor(writer)

    assert {:error, {:unknown, :file_sync_failed}} =
             StreamWriter.checkpoint(writer, "f1", F.effect())

    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    assert {:ok, surviving} = F.recover(f, known_receipt: before)
    assert surviving.receipt.journal_generation == 2
    assert surviving.provenance.durability == :unconfirmed

    assert {:ok, confirmed} =
             Store.confirm_prefix(f.dir,
               stream: f.spec,
               fence: "f1",
               root_owner: f.root_owner,
               known_receipt: before,
               verified_prefix: surviving
             )

    assert confirmed.provenance.durability == :confirmed
    assert confirmed.receipt == surviving.receipt
  end

  test "preamble file and directory barrier failures never publish identity", f do
    for boundary <- [:before_chunk_file_sync, :before_chunk_directory_sync] do
      local = %{f | dir: Path.join(f.root, Atom.to_string(boundary))}
      hook = fn stage -> if stage == boundary, do: {:error, :barrier_failed}, else: :ok end

      assert {:error, {:unknown, {:open, writer, :barrier_failed}}} =
               StreamWriter.start_link_internal(F.opts(local), Store, hook)

      monitor = Process.monitor(writer)
      assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 2000
      path = Path.join(local.dir, "00000001.mec4")
      bytes = File.read!(path)
      assert <<"MEH4", _::binary>> = bytes
      assert {:error, :missing_identity} = F.recover(local)
      assert File.read!(path) == bytes
    end
  end

  test "displaced descriptor refuses before writing", f do
    %MedEx.Storage.Transfer{handle: handle, result: {:ok, before}} = Store.open(F.opts(f))
    path = Path.join(f.dir, "00000001.mec4")
    original = File.read!(path)
    frame = F.frame(0)
    group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))
    {:ok, _} = :file.position(handle.fd, handle.offset + 1)

    assert %MedEx.Storage.Transfer{result: {:error, {:not_committed, :chunk_changed}}} =
             Store.commit_batch(handle, {:group, group}, F.effect().admit_by)

    assert File.read!(path) == original
    assert Store.usage(handle).journal_generation == before.journal_generation
    assert :ok = Store.close(handle)
    assert {:ok, _} = F.recover(f, known_receipt: before)
  end

  test "an incorrect physical append extent is detected before issuing a receipt", f do
    key = make_ref()

    hook = fn
      :before_journal_append ->
        case Process.get(key) do
          nil ->
            :ok

          {fd, offset} ->
            {:ok, _} = :file.position(fd, offset + 1)
            :ok
        end

      _ ->
        :ok
    end

    %MedEx.Storage.Transfer{handle: handle, result: {:ok, before}} =
      Store.open(F.opts(f, _fault_hook: hook))

    original = File.read!(Path.join(f.dir, "00000001.mec4"))
    frame = F.frame(0)
    group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))
    Process.put(key, {handle.fd, handle.offset})

    try do
      assert %MedEx.Storage.Transfer{handle: current, result: {:error, {:unknown, :short_write}}} =
               Store.commit_batch(handle, {:group, group}, F.effect().admit_by)

      assert Store.usage(current).journal_generation == before.journal_generation
      assert :ok = Store.close(current)
      actual = File.read!(Path.join(f.dir, "00000001.mec4"))
      assert binary_part(actual, 0, byte_size(original)) == original
      assert {:error, :journal_header} = F.recover(f, known_receipt: before)
    after
      Process.delete(key)
    end
  end

  test "same-size mutation before an intermediate checkpoint fails at rollover without creating a successor chunk",
       f do
    limits = %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1}
    {:ok, writer} = F.start(f, limits: limits)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1_000)
    {:ok, first} = StreamWriter.checkpoint(writer, "f1", F.effect())
    path = Path.join(f.dir, "00000001.mec4")
    stat_before = File.stat!(path, time: :posix)
    bytes = File.read!(path)
    pos = byte_size(bytes) - 33
    <<head::binary-size(^pos), byte, tail::binary>> = bytes
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)
    File.touch!(path, stat_before.mtime)

    # H1: intermediate checkpoint does not rehash the full active chunk; rollover catches it
    # and refuses to create chunk 2.
    result =
      Enum.reduce_while(1..12, :ok, fn idx, _ ->
        {:ok, _} = StreamWriter.push(writer, "f1", F.frame(idx), 1_000 + idx)

        case StreamWriter.checkpoint(writer, "f1", F.effect()) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    assert {:error, {:not_committed, :chunk_changed}} = result
    refute File.exists?(Path.join(f.dir, "00000002.mec4"))
    monitor = Process.monitor(writer)
    assert {:error, :chunk_changed} = StreamWriter.retire_with_prefix(writer, "f1", 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2_000
    assert {:error, :journal_digest} = F.recover(f, known_receipt: first)
  end

  test "rolling active chunk hash matches exact file SHA-256 across multiple checkpoints and rollover",
       f do
    limits = %{chunk_bytes: 8192, pending_bytes: 1920, pending_frames: 1}
    {:ok, writer} = F.start(f, limits: limits)

    for seq <- 0..5 do
      assert {:ok, _} = StreamWriter.push(writer, "f1", F.frame(seq), 1_000 + seq)
      assert {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    end

    terminal = F.finish_and_verify(writer, f)
    assert terminal.receipt.journal_generation == 8

    for chunk <- Path.wildcard(Path.join(f.dir, "*.mec4")) do
      assert File.stat!(chunk).size <= 8192
    end

    assert {:ok, index} = F.verified(terminal.recovered)
    assert :ok = Store.inspect_sealed_layout(f.dir, index, terminal.receipt, f.root_owner)
  end

  test "post-sync chunk replacement is detected before issuing a receipt", f do
    key = make_ref()
    path = Path.join(f.dir, "00000001.mec4")

    hook = fn
      :after_journal_sync ->
        if Process.get(key) do
          replacement = Path.join(f.dir, "00000001.mec4.replaced")
          File.write!(replacement, File.read!(path))
          File.rename!(replacement, path)
        end

        :ok

      _ ->
        :ok
    end

    %MedEx.Storage.Transfer{handle: handle, result: {:ok, before}} =
      Store.open(F.opts(f, _fault_hook: hook))

    frame = F.frame(0)
    group = Records.stage_frame(Records.empty_group(), frame, Records.frame_metadata(frame))
    Process.put(key, true)

    try do
      assert %MedEx.Storage.Transfer{
               handle: current,
               result: {:error, {:unknown, :chunk_changed}}
             } = Store.commit_batch(handle, {:group, group}, F.effect().admit_by)

      assert Store.usage(current).journal_generation == before.journal_generation
      assert :ok = Store.close(current)
    after
      Process.delete(key)
    end
  end

  for retire <- [:retire, :retire_with_prefix] do
    test "same-size damage before #{retire} retires the scope but proves no valid view", f do
      {:ok, writer} = F.start(f)
      {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
      {:ok, receipt} = StreamWriter.checkpoint(writer, "f1", F.effect())
      path = Path.join(f.dir, "00000001.mec4")
      bytes = File.read!(path)
      size = byte_size(bytes) - 33
      <<head::binary-size(^size), byte, tail::binary>> = bytes
      File.write!(path, <<head::binary, Bitwise.bxor(byte, 1), tail::binary>>)
      assert open_chunk_paths(f.dir) == [path]
      monitor = Process.monitor(writer)

      assert {:error, :chunk_changed} =
               apply(StreamWriter, unquote(retire), [writer, "f1", 2000])

      assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
      assert open_chunk_paths(f.dir) == []
      assert :sys.get_state(f.root_owner).scopes == %{}
      assert {:error, :journal_digest} = F.recover(f, known_receipt: receipt)
      assert open_chunk_paths(f.dir) == []
    end
  end

  test "missing boundary file returns typed read failure only after checked retirement", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    File.rm!(Path.join(f.dir, "00000001.mec4"))
    monitor = Process.monitor(writer)

    assert {:error, {:retired_unknown, {:read_failed, :enoent}}} =
             StreamWriter.retire(writer, "f1", 2000)

    assert_receive {:DOWN, ^monitor, :process, ^writer, :normal}, 2000
    assert :sys.get_state(f.root_owner).scopes == %{}
  end

  test "terminal bytes forbid a torn or empty physical suffix", f do
    {:ok, spec} = descriptor()
    dir = fixture(f, "terminal-v4")
    path = Path.join(dir, "00000001.mec4")
    original = File.read!(path)
    opts = [stream: spec, fence: "fence-1", root_owner: f.root_owner]
    {:ok, prefix} = Store.recover(dir, opts)
    File.write!(path, "ME", [:append])
    assert {:error, :record_after_terminal} = Store.recover(dir, opts)
    assert File.read!(path) == original <> "ME"

    File.write!(path, original)

    preamble =
      Journal.preamble(
        2,
        %{fence: prefix.fence, journal_id: prefix.receipt.journal_id, stream_id: spec.stream_id},
        %{
          ordinal: 1,
          size: byte_size(original),
          sha256: Serialization.sha256(original),
          generation: prefix.receipt.journal_generation,
          digest: prefix.receipt.journal_digest
        }
      )

    tail = Path.join(dir, "00000002.mec4")
    File.write!(tail, preamble)
    assert {:error, :record_after_terminal} = Store.recover(dir, opts)
    assert File.read!(path) == original and File.read!(tail) == preamble
  end

  test "a predecessor cannot cross the trusted stream root", f do
    {:ok, writer} = F.start(f)
    {:ok, _} = StreamWriter.push(writer, "f1", F.frame(0), 1000)
    {:ok, _} = StreamWriter.checkpoint(writer, "f1", F.effect())
    {:ok, prefix} = StreamWriter.retire_with_prefix(writer, "f1", 2000)
    other = F.root()
    on_exit(fn -> F.cleanup(other) end)
    target = %{other | dir: Path.join(other.root, "f2")}

    assert {:error, {:not_committed, :predecessor_mismatch}} =
             F.start(target, fence: "f2", predecessor: prefix)

    refute File.exists?(target.dir)
    assert {:ok, recovered} = F.recover(f, known_receipt: prefix.receipt)
    assert recovered.receipt == prefix.receipt
  end
end
