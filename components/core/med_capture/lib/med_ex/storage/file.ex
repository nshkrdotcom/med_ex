defmodule MedEx.Storage.File do
  @moduledoc """
  POSIX single-writer adapter. A host grants each attempt a distinct, trusted
  local directory. Reconciliation requires prior fencing and confirmed quiescence.
  Revision-4 records contain metadata and native payload in one bounded append.
  Old fences are read-only. A successor references exact verified chunk boundaries;
  it never copies historical waveform bytes or creates per-checkpoint files.
  """
  @behaviour MedEx.Storage
  alias MedEx.{
    CanonicalJSON,
    ContractRules,
    Receipt,
    RecordingLimits,
    SegmentRef,
    Serialization,
    StreamIndex,
    StreamSpec
  }

  alias MedEx.Storage.{
    Journal,
    Objects,
    Preflight,
    Records,
    RecoveredPrefix,
    RootAuthority,
    Transfer,
    Usage,
    VerifiedIndex
  }

  @maximum_index_bytes RecordingLimits.maximum().index_bytes
  @first_chunk "00000001.mec4"
  @max_predecessors RecordingLimits.maximum().predecessor_depth

  @impl true
  def open(opts) do
    dir = Keyword.fetch!(opts, :artifact_dir)
    journal_id = prepared_journal_id(opts[:predecessor]) || Objects.nonce()

    with {:ok, plan} <- Preflight.run(Keyword.put(opts, :journal_id, journal_id)),
         {:ok, ownership} <- root_ownership(dir, opts[:root_owner]) do
      open_owned(
        dir,
        opts
        |> Keyword.put(:ownership, ownership)
        |> Keyword.put(:limits, plan.limits)
        |> Keyword.put(:_journal_id, journal_id)
      )
    else
      {:error, reason} -> {:error, {:not_committed, reason}}
    end
  end

  defp open_owned(dir, opts) do
    if acquire(dir) do
      open_acquired(dir, opts)
    else
      {:error, {:not_committed, :writer_active}}
    end
  end

  defp open_acquired(dir, opts) do
    owner = opts[:root_owner]
    proof = Map.take(opts[:ownership], [:root, :token])

    case RootAuthority.begin_consumer(owner, dir, proof, :write) do
      {:ok, scope} ->
        case open_locked(opts) do
          {:ok, handle, receipt} ->
            %Transfer{handle: Map.put(handle, :scope, scope), result: {:ok, receipt}}

          error ->
            release(dir)
            :ok = RootAuthority.finish_consumer(owner, scope, :retired_unknown)
            error
        end

      {:error, reason} ->
        release(dir)
        {:error, {:not_committed, reason}}
    end
  rescue
    # An exception after an FD was acquired but before its handle escaped is
    # not proof of physical retirement.
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  # This lock coordinates peers of this SDK on one BEAM only. Cross-VM
  # admission, process-death confirmation and fencing remain host obligations.
  defp acquire(dir), do: :global.set_lock({{__MODULE__, Path.expand(dir)}, self()}, [node()], 0)
  defp release(dir), do: :global.del_lock({{__MODULE__, Path.expand(dir)}, self()}, [node()])

  defp with_quiescence(dir, op) do
    if acquire(dir) do
      try do
        op.()
      after
        release(dir)
      end
    else
      {:error, :writer_active}
    end
  end

  defp open_locked(opts) do
    spec = Keyword.fetch!(opts, :stream)
    dir = Keyword.fetch!(opts, :artifact_dir)
    fence = Keyword.fetch!(opts, :fence)
    hook = Keyword.get(opts, :_fault_hook, fn _ -> :ok end)

    with :ok <- StreamSpec.validate(spec),
         true <- ContractRules.path_id?(fence),
         {:ok, old, imported} <-
           prepare_import(dir, spec, fence, opts[:predecessor], opts[:limits]),
         header =
           Serialization.to_map(Preflight.identity(spec, fence, opts[:_journal_id], imported)),
         identity = %{fence: fence, journal_id: opts[:_journal_id], stream_id: spec.stream_id},
         preamble = Journal.preamble(1, identity),
         encoded_identity = Journal.envelope(1, Journal.zero(), header),
         view = reset(old, fence, header),
         hash = :crypto.hash_init(:sha256),
         retired = :atomics.new(1, []),
         :ok <- admit_before(opts[:admit_by]),
         :ok <- create_dir(dir),
         {:ok, []} <- File.ls(dir),
         :ok <- hook.(:before_chunk_create),
         {:ok, fd} <-
           :file.open(Path.join(dir, @first_chunk), [:raw, :binary, :write, :exclusive]) do
      state = %{
        dir: dir,
        fd: fd,
        hook: hook,
        view: view,
        offset: 0,
        chunk: 1,
        chunk_hash: hash,
        chunk_identity: nil,
        unproved_close_fds: [],
        preamble_bytes: byte_size(preamble),
        identity: identity,
        ownership: opts[:ownership],
        retired: retired,
        limits: opts[:limits]
      }

      open_identity(state, header, preamble, encoded_identity)
    else
      false -> {:error, {:not_committed, :invalid_fence}}
      {:ok, _} -> {:error, {:not_committed, :attempt_exists}}
      {:error, reason} -> {:error, {:not_committed, reason}}
    end
  end

  defp open_identity(state, header, preamble, encoded_identity) do
    result =
      try do
        with {:ok, state} <- write_preamble(state, preamble),
             do: append(state, header, <<>>, fn view, _ -> {:ok, view} end, nil, encoded_identity)
      rescue
        error ->
          MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
          {:error, {:unknown, :storage_exception}}
      catch
        kind, reason ->
          MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
          {:error, {:unknown, :storage_exception}}
      end

    case result do
      {:ok, _, _} ->
        result

      %Transfer{handle: current, result: error} ->
        :ok = checked_open_cleanup(current)
        error

      error ->
        :ok = checked_open_cleanup(state)
        error
    end
  end

  defp write_preamble(state, bytes) do
    with :ok <- :file.write(state.fd, bytes),
         {:ok, offset} when offset == byte_size(bytes) <- :file.position(state.fd, :cur),
         :ok <- state.hook.(:before_chunk_file_sync),
         :ok <- :file.sync(state.fd),
         :ok <- state.hook.(:after_chunk_preamble_sync),
         :ok <- state.hook.(:before_chunk_directory_sync),
         :ok <- Objects.sync_directory(state.dir),
         :ok <- state.hook.(:after_chunk_directory_sync),
         {:ok, stamp} <- native_chunk_stamp(state, byte_size(bytes)) do
      view = %{
        state.view
        | aggregate_journal_bytes: state.view.aggregate_journal_bytes + byte_size(bytes)
      }

      {:ok,
       %{
         state
         | offset: byte_size(bytes),
           view: view,
           chunk_identity: chunk_identity(stamp),
           chunk_hash: :crypto.hash_update(:crypto.hash_init(:sha256), bytes)
       }}
    else
      {:error, reason} -> {:error, {:unknown, reason}}
      _ -> {:error, {:unknown, :short_write}}
    end
  rescue
    error ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  catch
    kind, reason ->
      MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  end

  defp create_dir(dir) do
    with :ok <- ensure_dir(dir),
         {:ok, %{type: :directory}} <- File.lstat(dir),
         do: Objects.sync_directory(Path.dirname(dir))
  end

  defp ensure_dir(dir) do
    case File.mkdir(dir) do
      :ok ->
        File.chmod(dir, 0o700)

      {:error, :eexist} ->
        :ok

      {:error, :enoent} ->
        with :ok <- create_dir(Path.dirname(dir)), do: ensure_dir(dir)

      error ->
        error
    end
  end

  defp reset(view, fence, header) do
    predecessor = typed_predecessor(header["predecessor"])

    %{
      view
      | fence: fence,
        journal_id: header["journal_id"],
        generation: 0,
        digest: Journal.zero(),
        terminal: nil,
        terminal_reason: nil,
        predecessor: predecessor,
        chunk: 1,
        end_offset: 0,
        boundaries: %{},
        ancestor_receipts:
          if(predecessor, do: [predecessor.receipt | view.ancestor_receipts], else: [])
    }
  end

  defp typed_predecessor(raw) do
    {:ok, value} = Serialization.predecessor(raw)
    value
  end

  @doc "Prepare a bounded predecessor reference outside SQL; never copies historical data."
  def prepare_successor(dir, opts) when is_binary(dir) and is_list(opts) do
    if preparation_options?(opts),
      do: prepare_successor_validated(dir, opts),
      else: {:error, :invalid_preparation_options}
  end

  def prepare_successor(_, _), do: {:error, :invalid_preparation_options}

  defp prepare_successor_validated(dir, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    admit_by = opts[:admit_by]

    if is_integer(timeout) and timeout in 1..300_000 and
         (is_nil(admit_by) or is_integer(admit_by)) and
         is_struct(opts[:predecessor], RecoveredPrefix) do
      deadline = admit_by || System.monotonic_time(:millisecond) + timeout

      prepare_before_deadline(dir, opts, timeout, deadline)
    else
      {:error, :invalid_preparation_options}
    end
  end

  defp prepare_before_deadline(dir, opts, timeout, deadline) do
    prepare = fn -> prepare_under_scope(dir, opts, deadline) end

    with :ok <- before_preparation_deadline(deadline) do
      case bounded([timeout: timeout, _mode: :effect], prepare) do
        {:error, {:unknown, :timeout}} -> {:error, {:retired_unknown, :timeout}}
        result -> result
      end
    end
  end

  defp prepare_under_scope(dir, opts, deadline) do
    with_physical_scope(dir, opts[:root_owner], :write, fn ->
      prepare_successor_quiescent(dir, opts, deadline)
    end)
  end

  defp before_preparation_deadline(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :admission_expired}
  end

  defp prepare_successor_quiescent(dir, opts, deadline) do
    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         {:ok, plan} <- Preflight.run(opts),
         true <- acquire(dir) do
      try do
        with :ok <- before_preparation_deadline(deadline),
             do: prepare_successor_locked(dir, opts, ownership, plan.limits)
      after
        release(dir)
      end
    else
      false -> {:error, :writer_active}
      error -> error
    end
  end

  defp prepare_successor_locked(dir, opts, ownership, limits) do
    with :ok <- create_dir(dir),
         {:ok, entries} <- File.ls(dir),
         :ok <- if(entries == [], do: :ok, else: {:error, :attempt_exists}),
         {:ok, view, imported} <-
           prepare_import(
             dir,
             opts[:stream],
             opts[:fence],
             opts[:predecessor],
             limits
           ),
         :ok <- Objects.sync_directory(dir),
         {:ok, ^ownership} <- root_ownership(dir, opts[:root_owner]),
         {:ok, stamp} <- directory_stamp(dir),
         {:ok, source_stamps} <-
           directory_stamps(
             opts[:predecessor].artifact_dir,
             opts[:predecessor].fence,
             view.chunks
           ) do
      prepared = %{
        dir: Path.expand(dir),
        fence: opts[:fence],
        stream: opts[:stream],
        root: ownership,
        stamp: stamp,
        view: view,
        imported: imported,
        source_dir: opts[:predecessor].artifact_dir,
        source_stamps: source_stamps,
        journal_id: Objects.nonce(),
        token: make_ref()
      }

      prior = opts[:predecessor]

      {:ok, %{prior | provenance: Map.put(prior.provenance, :prepared_successor, prepared)}}
    else
      {:ok, _} -> {:error, {:retired_unknown, :root_ownership_lost}}
      {:error, reason} -> {:error, {:retired_unknown, reason}}
    end
  end

  defp preparation_options?(opts) do
    allowed = [
      :owner,
      :stream,
      :fence,
      :artifact_dir,
      :root_owner,
      :limits,
      :predecessor,
      :terminal_only,
      :admit_by,
      :wait_until,
      :timeout
    ]

    Keyword.keyword?(opts) and length(opts) == length(Enum.uniq_by(opts, &elem(&1, 0))) and
      Enum.all?(Keyword.keys(opts), &(&1 in allowed))
  end

  defp prepared_journal_id(%RecoveredPrefix{
         provenance: %{prepared_successor: %{journal_id: id}}
       }),
       do: id

  defp prepared_journal_id(_), do: nil

  defp directory_stamp(dir) do
    with {:ok, %{type: :directory} = stat} <- File.lstat(dir, time: :posix),
         {:ok, change_stamp} <- Objects.change_stamp(dir) do
      {:ok, {Objects.file_stamp(stat), change_stamp}}
    end
  end

  defp prepare_import(
         dir,
         spec,
         fence,
         %RecoveredPrefix{receipt: receipt, provenance: %{prepared_successor: prepared}},
         _limits
       ) do
    with true <- is_reference(prepared.token),
         true <-
           {Path.expand(dir), spec, fence} == {prepared.dir, prepared.stream, prepared.fence},
         true <- Receipt.exact_prefix?(receipt, Records.receipt(prepared.view)),
         {:ok, root} <- root_ownership(dir, prepared.root.owner),
         true <- root == prepared.root,
         {:ok, stamp} <- directory_stamp(dir),
         true <- stamp == prepared.stamp,
         true <-
           same_chunks?(
             prepared.source_dir,
             receipt.fence,
             prepared.view.chunks,
             prepared.source_stamps
           ) do
      {:ok, prepared.view, prepared.imported}
    else
      _ -> {:error, :stale_prepared_successor}
    end
  end

  defp prepare_import(_dir, spec, fence, nil, _limits),
    do: {:ok, Records.initial(spec, fence), nil}

  defp prepare_import(
         dir,
         spec,
         fence,
         %RecoveredPrefix{artifact_dir: old, receipt: expected, provenance: provenance} = prefix,
         limits
       ) do
    with true <-
           Path.dirname(Path.expand(dir)) == Path.dirname(Path.expand(old)) and
             Path.basename(old) == expected.fence and Path.expand(dir) != Path.expand(old) and
             fence != expected.fence and provenance[:scope] == :full_journal,
         true <- Receipt.exact_prefix?(expected, provenance[:receipt]),
         true <-
           is_map(provenance[:attempts]) and
             map_size(provenance.attempts) < limits.predecessor_depth,
         {:ok, ownership} <- root_ownership(dir, provenance[:root_owner]),
         true <- ownership.token == provenance[:root_token] do
      opts = [
        stream: spec,
        fence: expected.fence,
        root_owner: ownership.owner,
        known_receipt: expected,
        verified_prefix: prefix
      ]

      with_quiescence(old, fn -> import_confirmed(old, opts, expected) end)
    else
      false -> {:error, :predecessor_mismatch}
      error -> error
    end
  end

  defp prepare_import(_, _, _, _, _), do: {:error, :invalid_predecessor}

  defp import_confirmed(old, opts, expected) do
    with {:ok, verified} <- confirm_locked(old, opts),
         true <- Receipt.exact_prefix?(expected, verified.receipt),
         true <- not verified.terminal_recorded or verified.index.terminal == :interrupted do
      view = verified.provenance.view

      imported = %{
        fence: expected.fence,
        journal_id: expected.journal_id,
        chunk: verified.provenance.chunk,
        end_offset: verified.provenance.end_offset,
        receipt: expected
      }

      {:ok, %{view | attempts: Map.put(view.attempts, expected.fence, imported)},
       Serialization.to_map(imported)}
    else
      false -> {:error, :predecessor_mismatch}
      error -> error
    end
  end

  @impl true
  def commit_batch(s, event, admit_by) do
    transfer_result(s, fn -> commit(s, event, admit_by) end)
  end

  defp commit(s, {:group, group}, admit_by) do
    with {:ok, record, payload, _} <- Records.assemble(group) do
      append(
        s,
        record,
        payload,
        fn view, position ->
          Records.commit_group(view, group, Records.segment(record, position))
        end,
        admit_by
      )
    end
  end

  defp commit(s, {:gap, gap}, admit_by) do
    record = Serialization.to_map(%{schema: "medex.journal.v4", type: "gap", gap: gap})
    append(s, record, <<>>, &Records.apply_record(&1, record, &2), admit_by)
  end

  defp commit(_, _, _), do: {:error, {:not_committed, :invalid_batch}}

  defp transfer_result(s, operation) do
    case operation.() do
      %Transfer{} = transfer ->
        transfer

      {:ok, next, value} ->
        %Transfer{handle: next, result: {:ok, value}}

      {:error, {kind, _} = reason} when kind in [:not_committed, :unknown] ->
        %Transfer{handle: s, result: {:error, reason}}

      {:error, reason} ->
        %Transfer{handle: s, result: {:error, {:not_committed, reason}}}
    end
  rescue
    error ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      %Transfer{handle: s, result: {:error, {:unknown, :storage_exception}}}
  catch
    kind, reason ->
      MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
      %Transfer{handle: s, result: {:error, {:unknown, :storage_exception}}}
  end

  defp append(s, record, payload, apply_record, admit_by, encoded_record \\ nil) do
    generation = s.view.generation + 1

    {envelope, digest} =
      encoded_record ||
        Journal.envelope(generation, s.view.digest, record, payload)

    encoded = IO.iodata_length(envelope)
    roll? = s.offset + encoded > s.limits.chunk_bytes
    offset = if roll?, do: s.preamble_bytes, else: s.offset
    chunk = s.chunk + if(roll?, do: 1, else: 0)
    metadata_bytes = encoded - byte_size(payload)
    roll_bytes = if roll?, do: s.preamble_bytes, else: 0

    position = %{
      fence: s.view.fence,
      chunk: chunk,
      record_offset: offset,
      payload_offset: offset + 84 + byte_size(Serialization.bytes(record)),
      payload: payload
    }

    with true <- encoded + s.preamble_bytes <= s.limits.chunk_bytes and chunk <= 99_999_999,
         {:ok, view} <- apply_record.(s.view, position),
         segment = record_segment(record, view),
         growth = Records.index_growth(record, s.view.cursor.stream, segment),
         true <- append_fits?(s, metadata_bytes + roll_bytes, growth),
         :ok <- checkpoint_hook(s, record),
         :ok <- ensure_current(s),
         :ok <- admit_if_unstarted(admit_by) do
      case maybe_roll(s, roll?) do
        {:ok, current} ->
          append_admitted(current, envelope, view, generation, digest, metadata_bytes, growth)

        %Transfer{} = failed ->
          failed
      end
    else
      false -> {:error, {:not_committed, :journal_limit}}
      {:error, reason} -> {:error, {:not_committed, reason}}
    end
  catch
    {:invalid, reason} -> {:error, {:not_committed, reason}}
  end

  defp record_segment(%{"type" => "group"}, view), do: hd(view.segments)
  defp record_segment(_, _), do: nil

  defp append_fits?(s, metadata_bytes, growth) do
    s.view.aggregate_journal_bytes + metadata_bytes <= s.limits.journal_bytes and
      s.view.aggregate_generations + 1 <= s.limits.generations and
      s.view.index_bytes + growth <= s.limits.index_bytes
  end

  defp checkpoint_hook(s, %{"type" => type}) when type in ["group", "gap"],
    do: s.hook.(:before_checkpoint_admission)

  defp checkpoint_hook(_, _), do: :ok

  defp maybe_roll(s, false), do: {:ok, s}

  defp maybe_roll(s, true) do
    case boundary_chunk_info(s) do
      {:ok, sealed} ->
        preamble = Journal.preamble(s.chunk + 1, s.identity, sealed)
        path = Path.join(s.dir, Journal.chunk_name(s.chunk + 1))

        with :ok <- s.hook.(:before_chunk_create),
             {:ok, fd} <- :file.open(path, [:raw, :binary, :write, :exclusive]) do
          next = %{
            s
            | fd: fd,
              chunk: s.chunk + 1,
              offset: 0,
              chunk_identity: nil,
              view: %{s.view | chunks: Map.put(s.view.chunks, {s.view.fence, s.chunk}, sealed)}
          }

          install_roll(s, next, preamble)
        else
          {:error, reason} -> %Transfer{handle: s, result: {:error, {:unknown, reason}}}
        end

      {:error, :chunk_changed} ->
        %Transfer{handle: s, result: {:error, {:not_committed, :chunk_changed}}}
    end
  end

  defp install_roll(previous, next, preamble) do
    # Once the new descriptor exists, all exits must retain or retire it.
    # An outer rescue only knows the previous handle.
    case rollover_preamble(next, preamble) do
      {:ok, written} ->
        case close_rollover_fd(previous) do
          :ok ->
            {:ok, written}

          {:error, reason} ->
            %Transfer{
              handle: %{written | unproved_close_fds: [previous.fd | written.unproved_close_fds]},
              result: {:error, {:unknown, {:rollover_close, reason}}}
            }
        end

      {:error, reason} ->
        case close_rollover_fd(next) do
          :ok ->
            %Transfer{handle: previous, result: {:error, reason}}

          {:error, close_reason} ->
            %Transfer{
              handle: %{previous | unproved_close_fds: [next.fd | previous.unproved_close_fds]},
              result: {:error, {:unknown, {:rollover_close, close_reason}}}
            }
        end
    end
  end

  defp rollover_preamble(next, preamble) do
    write_preamble(next, preamble)
  rescue
    error ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  catch
    kind, reason ->
      MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  end

  # Keep the old descriptor obligation in the returned handle even if the
  # close result is lost. A later close of the current descriptor cannot prove
  # an earlier close; only whole-domain retirement can clear that uncertainty.
  defp close_rollover_fd(s) do
    with :ok <- checked_fd_close(s.fd), do: s.hook.(:after_rollover_close)
  rescue
    _ -> {:error, :close_unknown}
  catch
    _, _ -> {:error, :close_unknown}
  end

  defp append_admitted(s, envelope, view, generation, digest, metadata_bytes, growth) do
    end_offset = s.offset + IO.iodata_length(envelope)

    with :ok <- s.hook.(:before_journal_append),
         :ok <- :file.write(s.fd, envelope),
         {:ok, ^end_offset} <- :file.position(s.fd, :cur),
         :ok <- s.hook.(:after_journal_append),
         :ok <- s.hook.(:before_journal_sync),
         :ok <- :file.sync(s.fd),
         :ok <- s.hook.(:after_journal_sync),
         {:ok, _stamp} <- native_chunk_stamp(s, end_offset) do
      view = %{
        view
        | generation: generation,
          digest: digest,
          chunk: s.chunk,
          end_offset: end_offset,
          aggregate_generations: s.view.aggregate_generations + 1,
          aggregate_journal_bytes: s.view.aggregate_journal_bytes + metadata_bytes,
          index_bytes: s.view.index_bytes + growth,
          chunks: s.view.chunks
      }

      view = remember_boundary(view)

      {:ok,
       %{
         s
         | view: view,
           offset: end_offset,
           chunk_hash: :crypto.hash_update(s.chunk_hash, envelope)
       }, Records.receipt(view)}
    else
      {:error, reason} -> %Transfer{handle: s, result: {:error, {:unknown, reason}}}
      _ -> %Transfer{handle: s, result: {:error, {:unknown, :short_write}}}
    end
  rescue
    error ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      %Transfer{handle: s, result: {:error, {:unknown, :storage_exception}}}
  catch
    kind, reason ->
      MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
      %Transfer{handle: s, result: {:error, {:unknown, :storage_exception}}}
  end

  defp remember_boundary(view) do
    boundary =
      {view.digest, view.cursor.next_sequence, view.cursor.next_sample, view.chunk,
       view.end_offset}

    %{view | boundaries: Map.put(view.boundaries, view.generation, boundary)}
  end

  # Per-checkpoint checks are native only. Same-size payload mutation is
  # detected at the next checked boundary, not by filesystem timestamps.
  defp native_chunk_stamp(s, expected_size) do
    path = Path.join(s.dir, Journal.chunk_name(s.chunk))

    with {:ok, %{type: :regular, size: ^expected_size} = stat} <-
           File.lstat(path, time: :posix),
         {:ok, record} <- :file.read_file_info(s.fd, time: :posix),
         stamp = Objects.file_stamp(stat),
         true <- Objects.file_stamp(File.Stat.from_record(record)) == stamp,
         true <- is_nil(s.chunk_identity) or chunk_identity(stamp) == s.chunk_identity do
      {:ok, stamp}
    else
      {:error, reason} -> {:error, {:read_failed, reason}}
      _ -> {:error, :chunk_changed}
    end
  end

  defp chunk_identity(stamp),
    do: Map.take(stamp, [:type, :major_device, :minor_device, :inode, :uid, :mode])

  defp unchanged_current_chunk(s) do
    case native_chunk_stamp(s, s.offset) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp boundary_chunk_info(s) do
    path = Path.join(s.dir, Journal.chunk_name(s.chunk))
    expected = :crypto.hash_final(s.chunk_hash)

    with true <- s.offset in 1..16_777_216,
         {:ok, ownership} <- root_ownership(s.dir, s.ownership.owner),
         true <- ownership == s.ownership,
         :ok <- current_offset(s),
         {:ok, stamp} <- native_chunk_stamp(s, s.offset),
         :ok <- verify_boundary_bytes(path, stamp, expected),
         {:ok, ^stamp} <- native_chunk_stamp(s, s.offset),
         {:ok, change_stamp} <- Objects.change_stamp(path),
         {:ok, ^stamp} <- native_chunk_stamp(s, s.offset) do
      {:ok,
       %{
         ordinal: s.chunk,
         size: s.offset,
         generation: s.view.generation,
         digest: s.view.digest,
         sha256: Base.encode16(expected, case: :lower),
         stamp: stamp,
         change_stamp: change_stamp,
         preamble_bytes: s.preamble_bytes
       }}
    else
      {:error, :chunk_changed} = error -> error
      {:error, {:read_failed, _}} = error -> error
      {:error, reason} -> {:error, {:read_failed, reason}}
      _ -> {:error, :chunk_changed}
    end
  end

  defp verify_boundary_bytes(path, stamp, expected) do
    with {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      result =
        try do
          with {:ok, record} <- :file.read_file_info(fd, time: :posix),
               true <- Objects.file_stamp(File.Stat.from_record(record)) == stamp,
               {:ok, ^expected} <- hash_exact(fd, stamp.size, :crypto.hash_init(:sha256)),
               {:ok, after_record} <- :file.read_file_info(fd, time: :posix),
               true <- Objects.file_stamp(File.Stat.from_record(after_record)) == stamp do
            :ok
          else
            {:error, :chunk_changed} = error -> error
            {:error, {:read_failed, _}} = error -> error
            {:error, reason} -> {:error, {:read_failed, reason}}
            _ -> {:error, :chunk_changed}
          end
        rescue
          _ -> {:error, {:read_failed, :boundary_read_exception}}
        catch
          _, _ -> {:error, {:read_failed, :boundary_read_exception}}
        end

      case checked_fd_close(fd) do
        :ok -> result
        # A read FD is also an actual physical obligation; do not return
        # a successful retirement while its close remains unproved.
        {:error, _} -> System.halt(1)
      end
    end
  end

  defp hash_exact(fd, 0, hash) do
    case :file.read(fd, 1) do
      :eof -> {:ok, :crypto.hash_final(hash)}
      {:error, reason} -> {:error, {:read_failed, reason}}
      _ -> {:error, :chunk_changed}
    end
  end

  defp hash_exact(fd, remaining, hash) do
    size = min(remaining, 65_536)

    case :file.read(fd, size) do
      {:ok, bytes} when byte_size(bytes) == size ->
        hash_exact(fd, remaining - size, :crypto.hash_update(hash, bytes))

      {:error, reason} ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :chunk_changed}
    end
  end

  @impl true
  def usage(s),
    do: %Usage{
      raw_bytes: s.view.byte_total,
      frame_count: map_size(s.view.frames),
      span_count: s.view.span_count,
      journal_bytes: s.view.aggregate_journal_bytes,
      journal_generation: s.view.generation,
      aggregate_generations: s.view.aggregate_generations,
      index_bytes: s.view.index_bytes,
      predecessor_depth: map_size(s.view.attempts),
      chunk_offset: s.offset,
      preamble_bytes: s.preamble_bytes
    }

  @impl true
  def lookup(s, family, key) do
    index = if family == :frame, do: s.view.frames, else: s.view.gap_ids

    case Map.fetch(index, key) do
      :error -> :missing
      found -> found
    end
  end

  @impl true
  def close(s), do: close(s, :retired_unknown)

  defp close(s, outcome) do
    # 0=open, 1=closing, 2=closed, 3=close_unknown. Repeated calls must
    # never turn an earlier ambiguous close into a successful retirement.
    case :atomics.compare_exchange(s.retired, 1, 0, 1) do
      :ok ->
        retire_descriptor(s, outcome)

      2 ->
        :ok

      _ ->
        {:error, :close_unknown}
    end
  end

  defp retire_descriptor(s, outcome) do
    case checked_fd_close(s.fd) do
      :ok when s.unproved_close_fds == [] ->
        release(s.dir)

        # During opening cleanup the scope is still owned by open_acquired/2.
        if Map.has_key?(s, :scope),
          do: RootAuthority.finish_consumer(s.ownership.owner, s.scope, outcome)

        :atomics.put(s.retired, 1, 2)
        :ok

      _ ->
        :atomics.put(s.retired, 1, 3)
        {:error, :close_unknown}
    end
  end

  defp checked_fd_close(fd) do
    :file.close(fd)
  rescue
    _ -> {:error, :close_unknown}
  catch
    _, _ -> {:error, :close_unknown}
  end

  defp checked_open_cleanup(s) do
    case close(s) do
      :ok -> :ok
      {:error, _} -> System.halt(1)
    end
  end

  @doc false
  def retire(s) do
    proof = boundary_chunk_info(s)

    outcome = if match?({:ok, _}, proof), do: :completed, else: :retired_unknown

    case close(s, outcome) do
      :ok ->
        case proof do
          {:ok, _} -> :ok
          {:error, :chunk_changed} = error -> error
          {:error, reason} -> {:error, {:retired_unknown, reason}}
        end

      error ->
        error
    end
  end

  @impl true
  def seal(s, terminal, reason, admit_by) do
    transfer_result(s, fn -> seal_current(s, terminal, reason, admit_by) end)
  end

  defp seal_current(s, terminal, reason, admit_by) do
    record =
      case {terminal, reason} do
        {:failed, %{conflict: facts}} ->
          %{
            schema: "medex.journal.v4",
            type: "terminal",
            status: :failed,
            reason: "duplicate_conflict",
            conflict: facts
          }

        _ ->
          %{schema: "medex.journal.v4", type: "terminal", status: terminal, reason: reason}
      end
      |> Serialization.to_map()

    with {:ok, committed, receipt} <-
           append(s, record, <<>>, &Records.apply_record(&1, record, &2), admit_by) do
      {:ok, committed,
       %MedEx.Closed{
         receipt: receipt,
         status: terminal,
         reason: if(is_map(reason), do: "duplicate_conflict", else: reason)
       }}
    end
  end

  @doc "Install only the exact immutable index of a quiescent, verified terminal journal."
  def reconcile_terminal(dir, opts), do: recovery_call(dir, opts, &reconcile_locked/2)

  defp reconcile_locked(dir, opts) do
    with {:ok, result} <- recover_locked(dir, opts),
         true <- result.terminal_recorded,
         :ok <- confirm_barriers(dir, result, opts),
         {:ok, _} <- root_ownership(dir, opts[:root_owner]) do
      install_reconciled_index(dir, opts, result)
    else
      false -> {:error, :missing_terminal}
      error -> error
    end
  end

  defp install_reconciled_index(dir, opts, %{index_status: :installed} = result),
    do: verify_installed_index(dir, opts, result)

  defp install_reconciled_index(dir, opts, result) do
    # A failed or late result after installation starts cannot rule out publication.
    with :ok <- install_index(dir, result.index, fn _ -> :ok end),
         {:ok, verified} <- verify_installed_index(dir, opts, result),
         true <- verified.index_status == :installed do
      {:ok, verified}
    else
      {:error, reason} -> {:error, {:unknown, reason}}
      _ -> {:error, {:unknown, :index_not_verified}}
    end
  end

  defp verify_installed_index(dir, opts, recovered) do
    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         {:ok, verified} <-
           recovered_value(
             dir,
             recovered.provenance.view,
             ownership,
             recovered.torn_tail,
             :confirmed
           ),
         true <- verified.sealed do
      {:ok, verified}
    else
      false -> {:error, :index_not_installed}
      error -> error
    end
  end

  defp install_index(dir, index, hook) do
    bytes = Serialization.bytes(index)
    digest = Serialization.sha256(bytes)

    install_immutable(dir, digest <> ".index.mej1", bytes,
      namespace: :index,
      max_bytes: @maximum_index_bytes,
      hook: hook
    )
  end

  @doc """
  Read a validated prefix and reconcile any previously acknowledged generation.
  Never truncates or appends.
  """
  def recover(dir, opts), do: recovery_call(dir, opts, &recover_locked/2)

  @doc """
  Confirm a quiescent validated prefix. A continuously verified same-root handoff
  needs no historical payload reread or sync.
  """
  def confirm_prefix(dir, opts), do: recovery_call(dir, opts, &confirm_locked/2)

  defp confirm_locked(dir, opts) do
    with {:ok, recovered} <- recover_locked(dir, opts),
         :ok <- confirm_barriers(dir, recovered, opts) do
      {:ok, %{recovered | provenance: Map.put(recovered.provenance, :durability, :confirmed)}}
    end
  end

  defp confirm_barriers(_dir, %{provenance: %{durability: :confirmed}}, _opts), do: :ok

  defp confirm_barriers(dir, recovered, opts) do
    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         true <- ownership.token == recovered.provenance.root_token,
         :ok <- sync_chunks(dir, recovered.fence, recovered.provenance.chunks),
         {:ok, ^ownership} <- root_ownership(dir, opts[:root_owner]) do
      :ok
    else
      _ -> {:error, {:unknown, :durability_barrier_failed}}
    end
  end

  defp sync_chunks(dir, own_fence, chunks) do
    Enum.reduce_while(chunks, :ok, fn {{fence, ordinal}, _}, :ok ->
      attempt = attempt_path(dir, own_fence, fence)

      result =
        with :ok <- sync_recovered(Path.join(attempt, Journal.chunk_name(ordinal))),
             do: Objects.sync_directory(attempt)

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  def retire_with_prefix(s) do
    proof =
      with :ok <- ensure_current(s),
           {:ok, info} <- boundary_chunk_info(s) do
        view = %{s.view | chunks: Map.put(s.view.chunks, {s.view.fence, s.chunk}, info)}
        recovered_value(s.dir, view, s.ownership, false, :confirmed)
      end

    outcome = if match?({:ok, _}, proof), do: :completed, else: :retired_unknown

    case close(s, outcome) do
      :ok ->
        case proof do
          {:ok, _} -> proof
          {:error, :chunk_changed} = error -> error
          {:error, reason} -> {:error, {:retired_unknown, reason}}
        end

      error ->
        error
    end
  end

  @doc false
  def recover_internal(dir, opts, acquired_hook) when is_function(acquired_hook, 1) do
    if recovery_options?(opts) do
      operation = &recover_after_hook(&1, &2, acquired_hook)

      bounded(Keyword.put(opts, :_mode, :read), fn ->
        recover_under_scope(dir, opts, operation, :read)
      end)
    else
      {:error, :invalid_recovery_options}
    end
  end

  defp recover_after_hook(dir, opts, hook) do
    with :ok <- pre_read_hook(hook), do: recover_locked(dir, opts)
  end

  defp pre_read_hook(hook) do
    hook.(:quiescence_acquired)
    :ok
  catch
    :exit, reason -> {:error, {:unknown, reason}}
  end

  defp recovery_call(dir, opts, operation) when is_binary(dir) and is_list(opts) do
    if recovery_options?(opts) do
      mode = if operation == (&recover_locked/2), do: :read, else: :effect

      bounded(Keyword.put(opts, :_mode, mode), fn ->
        recover_under_scope(dir, opts, operation, scope_mode(mode, opts))
      end)
    else
      {:error, :invalid_recovery_options}
    end
  end

  defp recovery_call(_, _, _), do: {:error, :invalid_recovery_options}

  defp recover_under_scope(dir, opts, operation, mode) do
    with_physical_scope(dir, opts[:root_owner], mode, fn ->
      recover_quiescent(dir, opts, operation)
    end)
  end

  defp recovery_options?(opts) do
    Keyword.keyword?(opts) and recovery_keys?(opts) and
      is_integer(Keyword.get(opts, :timeout, 30_000)) and
      Keyword.get(opts, :timeout, 30_000) in 1..300_000 and
      (is_nil(opts[:maintenance_claim]) or is_reference(opts[:maintenance_claim])) and
      required_recovery_keys?(opts)
  end

  defp recovery_keys?(opts) do
    keys = Keyword.keys(opts)

    allowed = [
      :stream,
      :fence,
      :root_owner,
      :known_receipt,
      :timeout,
      :verified_prefix,
      :maintenance_claim
    ]

    Enum.all?(keys, &(&1 in allowed)) and length(keys) == length(Enum.uniq(keys))
  end

  defp required_recovery_keys?(opts) do
    Keyword.has_key?(opts, :stream) and Keyword.has_key?(opts, :fence) and
      Keyword.has_key?(opts, :root_owner)
  end

  defp recover_quiescent(dir, opts, operation),
    do: with_quiescence(dir, fn -> operation.(dir, opts) end)

  # An exclusive host maintenance owner can delegate only its read scope to the
  # bounded worker. It cannot use a claim to authorize writes.
  defp scope_mode(:read, opts) do
    case opts[:maintenance_claim] do
      nil -> :read
      claim when is_reference(claim) -> {:read, claim}
    end
  end

  defp scope_mode(:effect, _opts), do: :write

  # The operation itself must check every close. Do not finish in an `after`
  # clause: an exception escaping an operation is not positive retirement proof.
  defp with_physical_scope(dir, owner, mode, op) do
    with {:ok, proof} <- RootAuthority.request(owner, dir),
         {:ok, scope} <- RootAuthority.begin_consumer(owner, dir, proof, mode) do
      result = op.()

      outcome =
        if mode == :read or match?({:read, _}, mode) or match?({:ok, _}, result),
          do: :completed,
          else: :retired_unknown

      :ok = RootAuthority.finish_consumer(owner, scope, outcome)
      result
    end
  rescue
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  defp bounded(opts, op) do
    # The result alone is not worker retirement. The caller may not return a
    # timeout while an operation or its cleanup is still in flight.
    reply_to = :erlang.alias()
    token = make_ref()
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        Process.put(:med_ex_scope_parent, parent)
        send(reply_to, {token, op.()})
      end)

    cutoff = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 30_000)
    retirement_cutoff = cutoff + 30_000

    try do
      receive do
        {^token, result} ->
          :ok = await_bounded_retirement(worker, monitor, retirement_cutoff)
          if System.monotonic_time(:millisecond) < cutoff, do: result, else: bounded_timeout(opts)

        {:DOWN, ^monitor, :process, ^worker, _reason} ->
          # No completion proof from the operation, regardless of exit reason.
          System.halt(1)
      after
        max(0, cutoff - System.monotonic_time(:millisecond)) ->
          receive do
            {^token, _late_result} ->
              :ok = await_bounded_retirement(worker, monitor, retirement_cutoff)
              bounded_timeout(opts)

            {:DOWN, ^monitor, :process, ^worker, _reason} ->
              System.halt(1)
          after
            max(0, retirement_cutoff - System.monotonic_time(:millisecond)) -> System.halt(1)
          end
      end
    after
      :erlang.unalias(reply_to)
      Process.demonitor(monitor, [:flush])
    end
  end

  defp await_bounded_retirement(worker, monitor, cutoff) do
    receive do
      {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
      {:DOWN, ^monitor, :process, ^worker, _reason} -> System.halt(1)
    after
      max(0, cutoff - System.monotonic_time(:millisecond)) -> System.halt(1)
    end
  end

  defp bounded_timeout(opts) do
    if opts[:_mode] == :read,
      do: {:error, {:read_failed, :timeout}},
      else: {:error, {:unknown, :timeout}}
  end

  defp recover_locked(dir, opts) do
    case reusable_prefix(dir, opts) do
      {:ok, prefix} -> {:ok, prefix}
      :cold -> recover_cold(dir, opts)
    end
  end

  defp reusable_prefix(dir, opts) do
    with %RecoveredPrefix{provenance: p} = prefix <- opts[:verified_prefix],
         true <-
           p[:scope] == :full_journal and p[:durability] == :confirmed and
             is_reference(p[:reuse_token]) and not prefix.torn_tail,
         true <-
           {Path.expand(dir), opts[:stream], opts[:fence]} ==
             {prefix.artifact_dir, prefix.stream, prefix.fence},
         {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         true <-
           {ownership.root, ownership.owner, ownership.token} ==
             {p[:root], p[:root_owner], p[:root_token]},
         true <- Receipt.exact_prefix?(prefix.receipt, Records.receipt(p.view)),
         :ok <- verify_known(p.view, opts[:known_receipt]),
         true <- same_chunks?(dir, prefix.fence, p.chunks, p.directory_stamps) do
      {:ok, prefix}
    else
      _ -> :cold
    end
  end

  defp same_chunks?(dir, own_fence, chunks, directories) do
    paths =
      Enum.map(directories, fn {fence, {native, change}} ->
        {attempt_path(dir, own_fence, fence), native, change}
      end) ++
        Enum.map(chunks, fn {{fence, ordinal}, info} ->
          path = Path.join(attempt_path(dir, own_fence, fence), Journal.chunk_name(ordinal))
          {path, info.stamp, info.change_stamp}
        end)

    with {:ok, actual} <- Objects.change_stamps(Enum.map(paths, &elem(&1, 0))),
         true <- actual == Enum.map(paths, &elem(&1, 2)) do
      Enum.all?(paths, &same_native_stamp?/1)
    else
      _ -> false
    end
  end

  defp same_native_stamp?({path, stamp, _}) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> Objects.file_stamp(stat) == stamp
      _ -> false
    end
  end

  defp recover_cold(dir, opts) do
    stream = Keyword.fetch!(opts, :stream)
    fence = Keyword.fetch!(opts, :fence)

    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         :ok <- StreamSpec.validate(stream),
         true <- ContractRules.path_id?(fence),
         :ok <- known_receipt(opts[:known_receipt]),
         {:ok, view, torn} <-
           read_journal(dir, stream, fence, opts[:known_receipt], 0, [], opts[:root_owner]) do
      recovered_value(dir, view, ownership, torn, :unconfirmed)
    else
      false -> {:error, :invalid_fence}
      error -> error
    end
  end

  defp recovered_value(dir, view, ownership, torn, durability) do
    index = Records.index(view)

    with :ok <- validate_optional_index(index),
         {:ok, digest} <- installed_index(dir, view, index),
         {:ok, stamps} <- directory_stamps(dir, view.fence, view.chunks) do
      receipt = Records.receipt(view)

      {:ok,
       %RecoveredPrefix{
         artifact_dir: Path.expand(dir),
         stream: view.cursor.stream,
         fence: view.fence,
         cursor: view.cursor,
         index: index,
         receipt: receipt,
         index_digest: digest,
         torn_tail: torn,
         sealed: not is_nil(digest),
         terminal_recorded: not is_nil(view.terminal),
         index_status: if(is_nil(digest), do: :absent, else: :installed),
         provenance: %{
           scope: :full_journal,
           receipt: receipt,
           root: ownership.root,
           root_owner: ownership.owner,
           root_token: ownership.token,
           predecessor: view.predecessor,
           ancestor_receipts: view.ancestor_receipts,
           attempts: view.attempts,
           chunks: view.chunks,
           chunk: view.chunk,
           end_offset: view.end_offset,
           journal_bytes: view.aggregate_journal_bytes,
           aggregate_generations: view.aggregate_generations,
           raw_bytes: view.byte_total,
           frame_count: map_size(view.frames),
           span_count: view.span_count,
           index_bytes: view.index_bytes,
           segments: view.segments,
           view: view,
           directory_stamps: stamps,
           durability: durability,
           reuse_token: ownership.token
         }
       }}
    end
  end

  defp directory_stamps(dir, own_fence, chunks) do
    chunks
    |> Map.keys()
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn fence, {:ok, acc} ->
      case directory_stamp(attempt_path(dir, own_fence, fence)) do
        {:ok, stamp} -> {:cont, {:ok, Map.put(acc, fence, stamp)}}
        error -> {:halt, error}
      end
    end)
  end

  defp known_receipt(nil), do: :ok

  defp known_receipt(receipt) do
    case Receipt.parse(receipt) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_receipt}
    end
  end

  defp validate_optional_index(nil), do: :ok
  defp validate_optional_index(index), do: StreamIndex.validate(index)

  defp sync_recovered(path) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:raw, :read]) do
      result =
        try do
          :file.sync(fd)
        catch
          _, _ -> {:error, :sync_unknown}
        end

      case checked_fd_close(fd) do
        :ok -> result
        _ -> System.halt(1)
      end
    end
  end

  defp installed_index(dir, %{terminal: nil}, _) do
    with {:ok, names} <- File.ls(dir) do
      if Enum.any?(names, &String.ends_with?(&1, ".index.mej1")),
        do: {:error, :conflicting_index},
        else: {:ok, nil}
    end
  end

  defp installed_index(dir, _, index) do
    bytes = Serialization.bytes(index)
    hash = Serialization.sha256(bytes)

    with {:ok, names} <- File.ls(dir),
         true <-
           Enum.all?(names, fn name ->
             not String.ends_with?(name, ".index.mej1") or name == hash <> ".index.mej1"
           end) do
      case Objects.verify(Path.join(dir, hash <> ".index.mej1"), byte_size(bytes), hash) do
        :ok -> {:ok, hash}
        {:error, :enoent} -> {:ok, nil}
        error -> error
      end
    else
      false -> {:error, :conflicting_index}
      error -> error
    end
  end

  defp read_journal(dir, spec, fence, known, depth, visited, owner, bound \\ nil) do
    with true <- depth <= @max_predecessors and fence not in visited,
         {:ok, _} <- read_root_ownership(dir, owner),
         {:ok, names} <- chunk_names(dir),
         true <- is_nil(bound) or bound.chunk <= length(names),
         selected = if(bound, do: Enum.take(names, bound.chunk), else: names),
         source = {dir, spec, fence, depth, [fence | visited], owner},
         {:ok, view, torn} <- scan_chunks(selected, source, bound, nil, nil, false),
         :ok <- verify_known(view, known) do
      {:ok, view, torn}
    else
      false -> {:error, :invalid_predecessor}
      error -> error
    end
  rescue
    error in [
      ArgumentError,
      FunctionClauseError,
      KeyError,
      Protocol.UndefinedError,
      BadMapError,
      ArithmeticError
    ] ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      {:error, :invalid_journal_record}
  end

  defp chunk_names(dir) do
    with {:ok, names} <- File.ls(dir),
         :ok <-
           if(length(names) <= RecordingLimits.maximum().generations + 3,
             do: :ok,
             else: {:error, :artifact_inventory_capacity}
           ),
         true <- Enum.all?(names, &current_name?/1) do
      chunks = Enum.filter(names, &Regex.match?(~r/\A[0-9]{8}\.mec4\z/, &1)) |> Enum.sort()

      cond do
        chunks == [] ->
          {:error, :enoent}

        chunks != Enum.map(1..length(chunks), &Journal.chunk_name/1) ->
          {:error, :missing_chunk}

        true ->
          {:ok, chunks}
      end
    else
      false -> {:error, :unsupported_storage_layout}
      {:error, reason} when reason in [:enoent, :artifact_inventory_capacity] -> {:error, reason}
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp current_name?(name),
    do:
      Regex.match?(~r/\A[0-9]{8}\.mec4\z/, name) or
        Regex.match?(~r/\A[0-9a-f]{64}\.index\.mej1\z/, name) or
        Regex.match?(~r/\A\.[A-Za-z0-9_-]+\.part\z/, name)

  defp scan_chunks([], _, _, nil, _, _), do: {:error, :missing_identity}
  defp scan_chunks([], _, _, view, _, torn), do: {:ok, view, torn}

  defp scan_chunks([name | rest], {dir, spec, fence, _, _, _} = source, bound, view, previous, _) do
    ordinal = if previous, do: previous.ordinal + 1, else: 1

    expected = %{
      ordinal: ordinal,
      previous: previous,
      identity: %{fence: fence, stream_id: spec.stream_id, journal_id: view && view.journal_id},
      allow_torn: final_unbounded_chunk?(rest, bound),
      end_offset: last_offset(bound, ordinal)
    }

    step = fn record, generation, digest, position, state ->
      replay_record(source, record, generation, digest, position, state)
    end

    case Journal.fold(Path.join(dir, name), expected, view, step) do
      {:ok, nil, _} ->
        {:error, :missing_identity}

      {:ok, %{terminal: terminal}, %{torn_preamble: true}} when not is_nil(terminal) ->
        {:error, :record_after_terminal}

      {:ok, prior, %{torn_preamble: true}} ->
        if rest == [], do: {:ok, prior, true}, else: {:error, :corrupt_chunk_preamble}

      {:ok, next, info} ->
        scan_after_chunk(rest, source, bound, next, info)

      error ->
        error
    end
  end

  defp final_unbounded_chunk?([], nil), do: true
  defp final_unbounded_chunk?(_, _), do: false

  defp last_offset(%{chunk: ordinal, end_offset: offset}, ordinal), do: offset
  defp last_offset(_, _), do: nil

  defp scan_after_chunk(rest, {_, _, fence, _, _, _} = source, bound, view, info) do
    bytes = view.aggregate_journal_bytes + info.preamble_bytes
    torn = info.torn_tail or info.empty

    cond do
      bytes > RecordingLimits.maximum().journal_bytes ->
        {:error, :aggregate_limit}

      terminal_tail?(view, torn) ->
        {:error, :record_after_terminal}

      info.empty and rest != [] ->
        {:error, :empty_interior_chunk}

      info.torn_tail and rest != [] ->
        {:error, :journal_header}

      true ->
        chunks = Map.put(view.chunks, {fence, info.ordinal}, info)
        next = %{view | chunks: chunks, aggregate_journal_bytes: bytes}
        scan_chunks(rest, source, bound, next, info, torn)
    end
  end

  defp terminal_tail?(%{terminal: nil}, _), do: false
  defp terminal_tail?(_, torn), do: torn

  defp replay_record(source, record, generation, digest, position, view) do
    {_dir, spec, _fence, _depth, _visited, _owner} = source

    with {:ok, next} <- interpret(source, record, generation, view, position),
         bytes = 116 + position.metadata_bytes,
         segment = if(record["type"] == "group", do: hd(next.segments), else: nil),
         growth = Records.index_growth(record, spec, segment),
         maximum = RecordingLimits.maximum(),
         true <-
           next.aggregate_generations + 1 <= maximum.generations and
             next.aggregate_journal_bytes + bytes <= maximum.journal_bytes and
             next.index_bytes + growth <= maximum.index_bytes do
      next = %{
        next
        | generation: generation,
          digest: digest,
          chunk: position.chunk,
          end_offset: position.record_offset + position.encoded_bytes,
          aggregate_generations: next.aggregate_generations + 1,
          aggregate_journal_bytes: next.aggregate_journal_bytes + bytes,
          index_bytes: next.index_bytes + growth
      }

      {:ok, remember_boundary(next)}
    else
      false -> {:error, :aggregate_limit}
      error -> error
    end
  end

  defp interpret(
         {dir, spec, fence, depth, visited, owner},
         %{
           "type" => "identity",
           "schema" => "medex.journal.v4",
           "stream" => stored,
           "fence" => fence,
           "journal_id" => id,
           "predecessor" => prior
         } = header,
         1,
         nil,
         position
       )
       when map_size(header) == 6 do
    with true <-
           ContractRules.id?(id) and stored == Serialization.to_map(spec) and
             position.preamble["journal_id"] == id,
         {:ok, old} <- load_import(dir, spec, fence, prior, depth, visited, owner),
         true <-
           Enum.all?(old.ancestor_receipts, &(&1.journal_id != id)) and
             (is_nil(prior) or prior["journal_id"] != id) do
      {:ok, reset(old, fence, header)}
    else
      false -> {:error, :identity_mismatch}
      error -> error
    end
  end

  defp interpret(_, record, generation, view, position) when generation > 1 and not is_nil(view),
    do: Records.apply_record(view, record, position)

  defp interpret(_, _, _, _, _), do: {:error, :identity_mismatch}

  defp load_import(_, spec, fence, nil, _, _, _), do: {:ok, Records.initial(spec, fence)}

  defp load_import(dir, spec, fence, raw, depth, visited, owner) when depth < @max_predecessors do
    with {:ok, prior} when not is_nil(prior) <- Serialization.predecessor(raw),
         true <- prior.fence != fence and prior.fence not in visited,
         old_dir = Path.join(Path.dirname(dir), prior.fence),
         {:ok, view, false} <-
           read_journal(
             old_dir,
             spec,
             prior.fence,
             prior.receipt,
             depth + 1,
             visited,
             owner,
             prior
           ),
         true <-
           Receipt.exact_prefix?(prior.receipt, Records.receipt(view)) and
             view.journal_id == prior.journal_id and
             {view.chunk, view.end_offset} == {prior.chunk, prior.end_offset} and
             view.terminal not in [:finished, :failed] do
      {:ok, %{view | attempts: Map.put(view.attempts, prior.fence, prior)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_predecessor}
    end
  end

  defp load_import(_, _, _, _, _, _, _), do: {:error, :invalid_predecessor}

  defp verify_known(_view, nil), do: :ok

  defp verify_known(view, known) do
    with {:ok, receipt} <- Receipt.parse(known),
         :ok <-
           Receipt.validate_identity(receipt, %{
             stream_id: view.cursor.stream.stream_id,
             source_epoch: view.cursor.stream.source_epoch,
             descriptor_ref: view.cursor.stream.descriptor_ref,
             fence: view.fence,
             journal_id: view.journal_id
           }) do
      verify_boundary(view, receipt)
    else
      _ -> {:error, :unverified_receipt}
    end
  end

  defp verify_boundary(view, receipt) do
    case Map.get(view.boundaries, receipt.journal_generation) do
      {digest, sequence, sample, _, _}
      when digest == receipt.journal_digest and sequence == receipt.durable_sequence and
             sample == receipt.durable_sample ->
        :ok

      _ ->
        if receipt.journal_generation > view.generation,
          do: {:error, :missing_committed_record},
          else: {:error, :unverified_receipt}
    end
  end

  defp attempt_path(dir, own_fence, fence) when own_fence == fence, do: dir
  defp attempt_path(dir, _, fence), do: Path.join(Path.dirname(dir), fence)

  @doc false
  def chunk_name(ordinal), do: Journal.chunk_name(ordinal)

  @doc false
  def segment_path(dir, %SegmentRef{} = segment) do
    with :ok <- SegmentRef.validate(segment) do
      {:ok,
       Path.join(
         attempt_path(dir, Path.basename(dir), segment.fence),
         Journal.chunk_name(segment.chunk)
       )}
    end
  end

  def segment_path(_, _), do: {:error, :invalid_segment}

  defp read_segment(dir, own_fence, %SegmentRef{} = segment, root_owner) do
    with :ok <- SegmentRef.validate(segment),
         attempt = attempt_path(dir, own_fence, segment.fence),
         {:ok, _} <- read_root_ownership(attempt, root_owner),
         path = Path.join(attempt, Journal.chunk_name(segment.chunk)),
         {:ok, bytes} <-
           Objects.read_range(
             path,
             segment.payload_offset,
             segment.byte_size,
             RecordingLimits.maximum().chunk_bytes
           ),
         true <- Serialization.sha256(bytes) == segment.sha256 do
      {:ok, bytes}
    else
      false -> {:error, :invalid_chunk_payload}
      error -> error
    end
  end

  @doc "Load verified immutable index bytes within the caller's explicit byte budget."
  def read_verified_index(dir, digest, expected, max_bytes)
      when is_map(expected) and map_size(expected) == 7 and is_integer(max_bytes) and
             max_bytes in 1..@maximum_index_bytes do
    with_physical_scope(dir, expected[:root_owner], :read, fn ->
      read_index_scoped(dir, digest, expected, max_bytes)
    end)
  end

  def read_verified_index(_, _, _, _), do: {:error, :unverified_index}

  defp read_index_scoped(dir, digest, expected, max_bytes) do
    with true <-
           ContractRules.digest?(digest) and expected[:index_digest] == digest,
         {:ok, ownership} <- read_root_ownership(dir, expected[:root_owner]),
         path = Path.join(dir, digest <> ".index.mej1"),
         {:ok, bytes, stamp} <- read_index_bytes(path, max_bytes),
         true <- Serialization.sha256(bytes) == digest,
         {:ok, map} <-
           CanonicalJSON.decode_evidence(bytes, CanonicalJSON.limits(max_bytes, 64_000_000)),
         {:ok, index} <- Serialization.stream_index(map),
         true <- Serialization.bytes(index) == bytes,
         :ok <- index_identity(index, expected) do
      {:ok,
       %VerifiedIndex{
         artifact_dir: Path.expand(dir),
         index: index,
         index_digest: digest,
         segments: Map.new(index.segments, &{&1.first_sample, &1}),
         provenance: %{
           scope: :immutable_index,
           root: ownership.root,
           root_owner: ownership.owner,
           root_token: ownership.token,
           index_stamp: stamp
         }
       }}
    else
      {:error, :mej1_capacity} -> {:error, {:read_failed, :mej1_capacity}}
      false -> {:error, :unverified_index}
      error -> error
    end
  end

  @doc """
  Verify the sealed single-fence chunk layout, not its interior records or
  payloads. The host must establish eligibility from the promoted manifest and
  all retained SQL attempts. Returns no receipt, prefix, or reclamation proof.
  """
  def inspect_sealed_layout(dir, %VerifiedIndex{} = verified, raw_receipt, owner) do
    with {:ok, receipt} <- Receipt.parse(raw_receipt),
         :ok <- StreamIndex.validate(verified.index),
         true <-
           verified.artifact_dir == dir and verified.index.predecessor == nil and
             verified.index.terminal in [:finished, :interrupted],
         :ok <-
           Receipt.validate_identity(receipt, %{
             stream_id: verified.index.stream.stream_id,
             source_epoch: verified.index.stream.source_epoch,
             descriptor_ref: verified.index.stream.descriptor_ref,
             fence: verified.index.fence,
             journal_id: verified.index.journal_id
           }),
         true <-
           {receipt.journal_generation, receipt.journal_digest, receipt.durable_sequence,
            receipt.durable_sample} ==
             {verified.index.journal_generation, verified.index.journal_digest,
              verified.index.next_sequence, verified.index.next_sample},
         true <- verified.index_digest == Serialization.digest(verified.index) do
      sealed_layout_under_scope(dir, verified, receipt, owner)
    else
      _ -> {:error, :unverified_sealed_layout}
    end
  end

  def inspect_sealed_layout(_, _, _, _), do: {:error, :unverified_sealed_layout}

  defp sealed_layout_under_scope(dir, verified, receipt, owner) do
    with_physical_scope(dir, owner, :read, fn ->
      with_quiescence(dir, fn -> sealed_layout(dir, verified, receipt, owner) end)
    end)
  end

  defp sealed_layout(dir, verified, receipt, owner) do
    index = verified.index
    provenance = verified.provenance

    expected = %{
      fence: index.fence,
      stream_id: index.stream.stream_id,
      journal_id: index.journal_id
    }

    first = Preflight.identity(index.stream, index.fence, index.journal_id, nil)

    terminal = %{
      schema: "medex.journal.v4",
      type: "terminal",
      status: index.terminal,
      reason: index.terminal_reason
    }

    with {:ok, ownership} <- root_ownership(dir, owner),
         true <-
           provenance.scope == :immutable_index and provenance.root == ownership.root and
             provenance.root_owner == owner and provenance.root_token == ownership.token,
         {:ok, names} <- chunk_names(dir),
         :ok <- sealed_index_namespace(dir, verified),
         {:ok, chunks} <-
           layout_chunks(
             dir,
             names,
             expected,
             first,
             {receipt.journal_generation, receipt.journal_digest, terminal}
           ),
         :ok <- layout_extents(index, chunks),
         {:ok, ^names} <- chunk_names(dir),
         :ok <- sealed_index_namespace(dir, verified),
         {:ok, ^ownership} <- root_ownership(dir, owner) do
      :ok
    else
      {:error, {:read_failed, _}} = error -> error
      {:error, :artifact_inventory_capacity} = error -> error
      _ -> {:error, :unverified_sealed_layout}
    end
  end

  defp sealed_index_namespace(dir, verified) do
    name = verified.index_digest <> ".index.mej1"

    with {:ok, names} <- sealed_names(dir),
         :ok <- verify_sealed_entries(dir, names, name),
         {:ok, stamp} <- index_stamp(Path.join(dir, name), @maximum_index_bytes),
         true <- stamp == verified.provenance.index_stamp do
      :ok
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :unverified_sealed_layout}
    end
  end

  defp verify_sealed_entries(dir, names, name) do
    Enum.reduce_while(names, :ok, fn entry, :ok ->
      case sealed_entry?(dir, entry, name) do
        true -> {:cont, :ok}
        false -> {:halt, {:error, :unverified_sealed_layout}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp sealed_names(dir) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names}
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp sealed_entry?(dir, entry, name) do
    case File.lstat(Path.join(dir, entry)) do
      {:ok, %{type: :regular, size: size}} ->
        cond do
          String.ends_with?(entry, ".mec4") -> size in 1..16_777_216
          entry == name -> size in 1..@maximum_index_bytes
          Regex.match?(~r/\A\.[A-Za-z0-9_-]+\.part\z/, entry) -> size <= @maximum_index_bytes
          true -> false
        end

      {:error, reason} ->
        {:error, {:read_failed, reason}}

      _ ->
        false
    end
  end

  defp layout_chunks(dir, names, identity, first, terminal) do
    count = length(names)
    {generation, _, _} = terminal

    result =
      Enum.reduce_while(Enum.with_index(names, 1), {:ok, %{}, nil, 0}, fn {name, ordinal},
                                                                          {:ok, chunks, prior,
                                                                           prior_generation} ->
        first_record = if ordinal == 1, do: first, else: nil
        final_record = if ordinal == count, do: terminal, else: nil

        with {:ok, chunk} <-
               Journal.layout_chunk(
                 Path.join(dir, name),
                 ordinal,
                 identity,
                 first_record,
                 final_record
               ),
             true <- layout_link?(chunk.previous, prior, prior_generation, generation) do
          {:cont, {:ok, Map.put(chunks, ordinal, chunk), chunk, chunk.previous.generation}}
        else
          {:error, {:read_failed, _}} = error -> {:halt, error}
          _ -> {:halt, {:error, :unverified_sealed_layout}}
        end
      end)

    case result do
      {:ok, chunks, _, _} -> {:ok, chunks}
      error -> error
    end
  end

  defp layout_link?(previous, nil, _, _), do: previous == Journal.origin()

  defp layout_link?(previous, prior, prior_generation, terminal_generation) do
    previous.ordinal == prior.ordinal and previous.size == prior.size and
      previous.digest == prior.trailer and previous.generation > prior_generation and
      previous.generation < terminal_generation and ContractRules.digest?(previous.sha256) and
      layout_generation_fits?(previous.generation, prior, prior_generation)
  end

  # The prior SHA and generation are declarations, not full replay evidence.
  # Even a checksummed declaration cannot fit more records than the actual
  # previous chunk permits. Account for the authenticated identity separately.
  defp layout_generation_fits?(generation, prior, prior_generation) do
    identity_count = if prior.ordinal == 1, do: 1, else: 0
    unknown_count = generation - prior_generation - identity_count
    available = prior.size - prior.first_record_end

    unknown_count >= 0 and
      (unknown_count > 0 or available == 0) and
      unknown_count <= div(available, 117)
  end

  defp layout_extents(index, chunks) do
    result =
      Enum.reduce_while(index.segments, {0, 0}, fn segment, {prior_chunk, prior_end} ->
        chunk = Map.get(chunks, segment.chunk)
        ending = segment.payload_offset + segment.byte_size + 32

        if valid_extent?(chunk, index, segment, ending, prior_chunk, prior_end) do
          {:cont, {segment.chunk, ending}}
        else
          {:halt, {:error, :unverified_sealed_layout}}
        end
      end)

    case result do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  defp valid_extent?(chunk, index, segment, ending, prior_chunk, prior_end) do
    not is_nil(chunk) and SegmentRef.validate(segment) == :ok and segment.fence == index.fence and
      segment.descriptor_ref == index.stream.descriptor_ref and
      segment.record_offset >= chunk.first_record_end and ending <= chunk.record_end and
      (segment.chunk > prior_chunk or
         (segment.chunk == prior_chunk and segment.record_offset >= prior_end))
  end

  @doc "Read and verify the requested indexed native bytes without replaying the journal."
  def read_verified_segment(%VerifiedIndex{} = verified, first_sample, expected)
      when map_size(verified) == 6 and is_map(verified.provenance) and
             is_map(verified.segments) and is_struct(verified.index, StreamIndex) and
             is_integer(first_sample) and first_sample in 0..0xFFFFFFFFFFFFFFFF and
             is_map(expected) and map_size(expected) == 7 do
    with_physical_scope(verified.artifact_dir, expected[:root_owner], :read, fn ->
      try do
        verified_segment(verified, first_sample, expected)
      rescue
        _ in [ArgumentError, FunctionClauseError, KeyError, BadMapError] ->
          {:error, :unverified_segment}
      end
    end)
  end

  def read_verified_segment(_, _, _), do: {:error, :unverified_segment}

  defp verified_segment(verified, first_sample, expected) do
    with true <-
           verified.index_digest == expected[:index_digest],
         true <-
           verified.provenance.scope == :immutable_index and map_size(verified.provenance) == 5,
         :ok <- index_identity(verified.index, expected),
         {:ok, owner} <- read_root_ownership(verified.artifact_dir, expected[:root_owner]),
         true <-
           {owner.root, owner.owner, owner.token} ==
             {verified.provenance.root, verified.provenance.root_owner,
              verified.provenance.root_token},
         {:ok, stamp} <-
           index_stamp(
             Path.join(verified.artifact_dir, verified.index_digest <> ".index.mej1"),
             RecordingLimits.maximum().index_bytes
           ),
         true <- stamp == verified.provenance.index_stamp,
         {:ok, segment} <- Map.fetch(verified.segments, first_sample),
         {:ok, bytes} <-
           read_segment(
             verified.artifact_dir,
             verified.index.fence,
             segment,
             expected[:root_owner]
           ) do
      {:ok, bytes}
    else
      false -> {:error, :verification_provenance_changed}
      :error -> {:error, :segment_not_found}
      error -> error
    end
  end

  defp index_identity(index, expected) do
    required = [:stream_id, :source_epoch, :descriptor_ref, :fence, :journal_id]

    actual = %{
      stream_id: index.stream.stream_id,
      source_epoch: index.stream.source_epoch,
      descriptor_ref: index.stream.descriptor_ref,
      fence: index.fence,
      journal_id: index.journal_id
    }

    if Enum.all?(required, &(Map.fetch(expected, &1) == Map.fetch(actual, &1))),
      do: :ok,
      else: {:error, :index_identity}
  end

  @doc """
  Publish exact immutable bytes in an already trusted, exclusively owned directory.
  The caller supplies the format-specific byte bound and staging namespace.
  Success includes a checked file close and the final directory barrier. A
  conflicting existing object is never replaced. Unknown outcomes require
  reconciliation under the existing root custody policy.
  """
  @spec install_immutable(binary(), binary(), binary(), keyword()) :: :ok | {:error, term()}
  def install_immutable(dir, name, bytes, opts), do: Objects.install(dir, name, bytes, opts)

  @doc "Sync a local directory entry table after atomic file installation."
  @spec sync_directory(binary()) :: :ok | {:error, term()}
  def sync_directory(dir) when is_binary(dir), do: Objects.sync_directory(dir)
  def sync_directory(_), do: {:error, :invalid_directory}

  @doc """
  Read a bounded regular file in a trusted directory and verify consistent
  POSIX identity across the initial `lstat`, pre-read `fstat`, bounded `size + 1`
  read, post-read `fstat`, and final pathname `lstat`.
  """
  @spec read_bounded_regular_file(binary(), pos_integer()) ::
          {:ok, binary(), map()} | {:error, :invalid_regular_file | {:read_failed, term()}}
  def read_bounded_regular_file(path, max_bytes)
      when is_binary(path) and is_integer(max_bytes) and max_bytes > 0,
      do: Objects.read_bounded_regular_file(path, max_bytes)

  def read_bounded_regular_file(_, _), do: {:error, :invalid_regular_file}

  defp read_index_bytes(path, max_bytes) do
    with {:ok, %{native: native, change: before}} <- index_stamp(path, max_bytes),
         {:ok, bytes, ^native} <- Objects.read_bounded_regular_file(path, max_bytes),
         {:ok, ^before} <- Objects.change_stamp(path) do
      {:ok, bytes, %{native: native, change: before}}
    else
      {:error, :invalid_regular_file} -> {:error, :invalid_index_file}
      {:error, _} = error -> error
      _ -> {:error, :invalid_index_file}
    end
  end

  defp index_stamp(path, max_bytes) do
    with {:ok, native} <- Objects.regular_file_stamp(path, @maximum_index_bytes),
         true <- native.size <= max_bytes,
         {:ok, change} <- Objects.change_stamp(path) do
      {:ok, %{native: native, change: change}}
    else
      false -> {:error, {:read_failed, :index_capacity}}
      {:error, :invalid_regular_file} -> {:error, :invalid_index_file}
      {:error, _} = error -> error
    end
  end

  defp admit_if_unstarted(nil), do: :ok
  defp admit_if_unstarted(cutoff), do: admit_before(cutoff)

  defp admit_before(cutoff) when is_integer(cutoff) do
    if System.monotonic_time(:millisecond) < cutoff, do: :ok, else: {:error, :expired}
  end

  defp admit_before(_), do: {:error, :invalid_effect_options}

  defp ensure_current(s) do
    with true <- :atomics.get(s.retired, 1) == 0,
         {:ok, current} <- root_ownership(s.dir, s.ownership.owner),
         true <- current == s.ownership,
         true <- is_nil(s.view.terminal),
         :ok <- unchanged_current_chunk(s),
         :ok <- current_offset(s) do
      :ok
    else
      {:error, :chunk_changed} = error -> error
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :ownership_lost_or_sealed}
    end
  end

  defp current_offset(s) do
    case :file.position(s.fd, :cur) do
      {:ok, offset} when offset == s.offset -> :ok
      _ -> {:error, :chunk_changed}
    end
  end

  defp root_ownership(dir, owner) do
    with {:ok, proof} <- RootAuthority.request(owner, dir),
         do: {:ok, Map.put(proof, :owner, owner)}
  end

  defp read_root_ownership(dir, owner), do: root_ownership(dir, owner)
end
