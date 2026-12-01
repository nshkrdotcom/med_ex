defmodule MedEx.Storage.File do
  @moduledoc """
  POSIX single-writer adapter. A host grants each attempt a distinct, trusted
  local directory. Reconciliation requires prior fencing and confirmed quiescence.
  Chunks and snapshots are installed exclusively and synced before journal ACKs.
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
    EffectiveUID,
    Journal,
    Objects,
    Preflight,
    Records,
    RecoveredPrefix,
    Transfer,
    Usage,
    VerifiedIndex
  }

  @journal "stream.mejournal"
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
    case open_locked(opts) do
      {:ok, handle, receipt} ->
        %Transfer{handle: handle, result: {:ok, receipt}}

      error ->
        release(dir)
        error
    end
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
         true <- ContractRules.id?(fence),
         :ok <- admit_before(opts[:admit_by]),
         :ok <- create_attempt_dir(dir, opts[:predecessor]),
         {:ok, old, imported} <-
           prepare_import(dir, spec, fence, opts[:predecessor], opts[:limits]),
         header =
           Serialization.to_map(%{
             type: "identity",
             schema: "medex.journal.v3",
             stream: spec,
             fence: fence,
             journal_id: opts[:_journal_id],
             predecessor: imported
           }),
         :ok <- admit_prepared_identity(opts[:predecessor], opts[:admit_by]),
         {:ok, fd} <- :file.open(Path.join(dir, @journal), [:raw, :binary, :write, :exclusive]) do
      s = %{
        dir: dir,
        fd: fd,
        hook: hook,
        view: reset(old, fence, header),
        offset: 0,
        ownership: opts[:ownership],
        retired: :atomics.new(1, []),
        limits: opts[:limits]
      }

      append_identity(s, header)
    else
      false -> {:error, {:not_committed, :invalid_fence}}
      {:ok, _} -> {:error, {:not_committed, :invalid_directory}}
      {:error, reason} -> {:error, {:not_committed, reason}}
    end
  end

  defp append_identity(s, header) do
    result =
      try do
        with {:ok, next, receipt} <- append(s, header, s.view),
             :ok <- Objects.sync_directory(s.dir),
             do: {:ok, next, receipt}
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

      _ ->
        close(s)
        result
    end
  end

  defp create_attempt_dir(_dir, %RecoveredPrefix{provenance: %{prepared_successor: _}}), do: :ok
  defp create_attempt_dir(dir, _), do: create_dir(dir)

  defp admit_prepared_identity(%RecoveredPrefix{provenance: %{prepared_successor: _}}, cutoff),
    do: admit_before(cutoff)

  defp admit_prepared_identity(_, _), do: :ok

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
        ancestor_receipts:
          if(predecessor, do: [predecessor.receipt | view.ancestor_receipts], else: [])
    }
  end

  defp typed_predecessor(raw) do
    {:ok, value} = Serialization.predecessor(raw)
    value
  end

  @doc "Prepare immutable successor dependencies outside host authority locks; publishes no journal identity."
  def prepare_successor(dir, opts) when is_binary(dir) and is_list(opts) do
    if preparation_options?(opts),
      do: prepare_successor_validated(dir, opts),
      else: {:error, :invalid_preparation_options}
  end

  def prepare_successor(_, _), do: {:error, :invalid_preparation_options}

  defp prepare_successor_validated(dir, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)

    if is_integer(timeout) and timeout in 1..300_000 and
         is_struct(opts[:predecessor], RecoveredPrefix) do
      bounded([timeout: timeout, _mode: :effect], fn ->
        prepare_successor_quiescent(dir, opts)
      end)
    else
      {:error, :invalid_preparation_options}
    end
  end

  defp prepare_successor_quiescent(dir, opts) do
    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         {:ok, plan} <- Preflight.run(opts),
         true <- acquire(dir) do
      try do
        prepare_successor_locked(dir, opts, ownership, plan.limits)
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
         false <- File.exists?(Path.join(dir, @journal)),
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
         {:ok, stamp} <- directory_stamp(dir) do
      prepared = %{
        dir: Path.expand(dir),
        fence: opts[:fence],
        stream: opts[:stream],
        root: ownership,
        stamp: stamp,
        view: view,
        imported: imported,
        journal_id: Objects.nonce(),
        token: make_ref()
      }

      prior = opts[:predecessor]

      {:ok, %{prior | provenance: Map.put(prior.provenance, :prepared_successor, prepared)}}
    else
      true -> {:error, :attempt_exists}
      error -> error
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
    with {:ok, %{type: :directory} = stat} <- File.lstat(dir) do
      {:ok, Map.take(stat, [:inode, :major_device, :minor_device, :mtime, :ctime, :uid, :mode])}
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
         true <- stamp == prepared.stamp do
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
         %RecoveredPrefix{artifact_dir: old, receipt: expected, provenance: provenance},
         limits
       ) do
    if Path.expand(dir) == Path.expand(old) or provenance[:scope] != :full_journal or
         not Receipt.exact_prefix?(expected, provenance[:receipt]) or
         not is_map(provenance[:prefixes]) or
         map_size(provenance[:prefixes]) >= limits.predecessor_depth or
         root_ownership(old, provenance[:root_owner]) !=
           {:ok,
            %{
              root: provenance[:root],
              owner: provenance[:root_owner],
              token: provenance[:root_token]
            }} do
      {:error, :predecessor_mismatch}
    else
      with_quiescence(old, fn -> copy_import(dir, spec, fence, old, expected) end)
    end
  end

  defp prepare_import(_, _, _, _, _), do: {:error, :invalid_predecessor}

  defp copy_import(dir, spec, fence, old, expected) do
    with {:ok, known} <- Receipt.parse(expected),
         true <- known.fence != fence and Path.expand(dir) != Path.expand(old),
         {:ok, view, size, _torn} <- read_journal(old, @journal, spec, known.fence, known, 0),
         true <- Receipt.exact_prefix?(known, Records.receipt(view)),
         true <-
           view.terminal not in [:finished, :failed] and
             map_size(view.prefixes) < @max_predecessors,
         :ok <- duplicate_objects(view, old, dir),
         {:ok, key} <- Objects.copy_prefix(Path.join(old, @journal), dir, size),
         imported = %{
           "prefix" => key,
           "size" => Integer.to_string(size),
           "receipt" => Serialization.to_map(Records.receipt(view))
         },
         :ok <- Objects.sync_directory(dir) do
      # These exact predecessor bytes and all logical occurrences were already
      # verified above. Copying links cannot trigger a second ancestor scan.
      {:ok, %{view | prefixes: Map.put(view.prefixes, key, size)}, imported}
    else
      false -> {:error, :predecessor_mismatch}
      error -> error
    end
  end

  defp duplicate_objects(view, old, dir) do
    objects =
      (Enum.map(view.segments, &{&1.key, &1.byte_size, &1.sha256}) ++
         Enum.map(view.prefixes, fn {key, size} -> {key, size, String.slice(key, 0, 64)} end))
      |> Enum.uniq()

    Enum.reduce_while(objects, :ok, fn {key, size, sha}, :ok ->
      destination = Path.join(dir, key)

      result =
        with :ok <- Objects.link(Path.join(old, key), destination, size, sha),
             do: sync_recovered(destination)

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @impl true
  def commit_batch(s, event, admit_by) do
    transfer_result(s, fn -> commit(s, event, admit_by) end)
  end

  defp commit(s, {:group, group}, admit_by) do
    with {:ok, record, bytes, segment} <- Records.assemble(group),
         {:ok, view} <- Records.commit_group(s.view, group, segment),
         :ok <- admit_current(s, admit_by),
         :ok <- Objects.install(s.dir, segment.key, bytes, s.hook, segment.sha256),
         do: append(s, record, view)
  end

  defp commit(s, {:gap, gap}, admit_by) do
    record = Serialization.to_map(%{type: "gap", gap: gap})

    with {:ok, view} <- Records.apply_record(s.view, record, nil),
         do: append(s, record, view, admit_by)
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

      _ ->
        %Transfer{handle: s, result: {:error, {:unknown, :invalid_storage_result}}}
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

  defp append(s, record, view, admit_by \\ nil) do
    gen = s.view.generation + 1
    {envelope, digest} = Journal.envelope(gen, s.view.digest, record)
    offset = s.offset + IO.iodata_length(envelope)

    with :ok <- ensure_current(s),
         true <-
           s.view.aggregate_journal_bytes + IO.iodata_length(envelope) <= s.limits.journal_bytes and
             s.view.aggregate_generations + 1 <= s.limits.generations and
             s.view.index_bytes + Records.index_growth(record, s.view.cursor.stream) <=
               s.limits.index_bytes,
         :ok <- admit_if_unstarted(admit_by),
         :ok <- s.hook.(:before_journal_append) do
      with :ok <- :file.write(s.fd, envelope),
           :ok <- s.hook.(:after_journal_append),
           :ok <- :file.sync(s.fd),
           :ok <- s.hook.(:after_journal_sync) do
        view = %{
          view
          | generation: gen,
            digest: digest,
            aggregate_generations: s.view.aggregate_generations + 1,
            aggregate_journal_bytes: s.view.aggregate_journal_bytes + IO.iodata_length(envelope),
            index_bytes: s.view.index_bytes + Records.index_growth(record, s.view.cursor.stream)
        }

        {:ok, %{s | view: view, offset: offset}, Records.receipt(view)}
      else
        {:error, reason} -> {:error, {:unknown, reason}}
      end
    else
      false -> {:error, {:not_committed, :journal_limit}}
      {:error, reason} -> {:error, {:not_committed, reason}}
    end
  catch
    {:invalid, reason} -> {:error, {:not_committed, reason}}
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
      predecessor_depth: map_size(s.view.prefixes)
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
  def close(s) do
    if :atomics.compare_exchange(s.retired, 1, 0, 1) == :ok do
      try do
        :file.close(s.fd)
      after
        release(s.dir)
      end
    else
      :ok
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
          %{type: "terminal", status: :failed, reason: "duplicate_conflict", conflict: facts}

        _ ->
          %{type: "terminal", status: terminal, reason: reason}
      end
      |> Serialization.to_map()

    with {:ok, view} <- Records.apply_record(s.view, record, nil),
         {:ok, committed, receipt} <- append(s, record, view, admit_by) do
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
    with {:ok, _} <- root_ownership(dir, opts[:root_owner]),
         {:ok, digest} when is_binary(digest) <-
           installed_index(dir, %{terminal: recovered.index.terminal}, recovered.index) do
      {:ok, %{recovered | index_digest: digest, sealed: true, index_status: :installed}}
    else
      {:ok, nil} -> {:error, :index_not_installed}
      error -> error
    end
  end

  defp install_index(dir, index, hook) do
    bytes = Serialization.bytes(index)
    digest = Serialization.sha256(bytes)
    Objects.install(dir, digest <> ".index.mej1", bytes, hook, digest)
  end

  @doc "Read a validated prefix and reconcile any previously acknowledged generation. Never truncates or appends."
  def recover(dir, opts), do: recovery_call(dir, opts, &recover_locked/2)

  @doc "Verify and establish surviving object/prefix barriers before journal and directory sync."
  def confirm_prefix(dir, opts), do: recovery_call(dir, opts, &confirm_locked/2)

  defp confirm_locked(dir, opts) do
    with {:ok, recovered} <- recover_locked(dir, opts),
         :ok <- confirm_barriers(dir, recovered, opts) do
      {:ok, %{recovered | provenance: Map.put(recovered.provenance, :durability, :confirmed)}}
    end
  end

  defp confirm_barriers(dir, recovered, opts) do
    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         true <- ownership.token == recovered.provenance.root_token,
         :ok <- sync_dependencies(dir, recovered.provenance),
         :ok <- Objects.sync_directory(dir),
         :ok <- sync_recovered(Path.join(dir, @journal)),
         :ok <- Objects.sync_directory(dir),
         {:ok, ^ownership} <- root_ownership(dir, opts[:root_owner]) do
      :ok
    else
      _ -> {:error, {:unknown, :durability_barrier_failed}}
    end
  end

  defp sync_dependencies(dir, provenance) do
    keys = Enum.map(provenance.segments, & &1.key) ++ Map.keys(provenance.prefixes)

    Enum.reduce_while(Enum.uniq(keys), :ok, fn key, :ok ->
      case sync_recovered(Path.join(dir, key)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  def recover_internal(dir, opts, acquired_hook) when is_function(acquired_hook, 1) do
    if recovery_options?(opts) do
      operation = fn dir, opts ->
        acquired_hook.(:quiescence_acquired)
        recover_locked(dir, opts)
      end

      bounded(Keyword.put(opts, :_mode, :read), fn -> recover_quiescent(dir, opts, operation) end)
    else
      {:error, :invalid_recovery_options}
    end
  end

  defp recovery_call(dir, opts, operation) when is_binary(dir) and is_list(opts) do
    if recovery_options?(opts) do
      mode = if operation == (&recover_locked/2), do: :read, else: :effect
      bounded(Keyword.put(opts, :_mode, mode), fn -> recover_quiescent(dir, opts, operation) end)
    else
      {:error, :invalid_recovery_options}
    end
  end

  defp recovery_call(_, _, _), do: {:error, :invalid_recovery_options}

  defp recovery_options?(opts) do
    Keyword.keyword?(opts) and recovery_keys?(opts) and
      is_integer(Keyword.get(opts, :timeout, 30_000)) and
      Keyword.get(opts, :timeout, 30_000) in 1..300_000 and required_recovery_keys?(opts)
  end

  defp recovery_keys?(opts) do
    keys = Keyword.keys(opts)

    Enum.all?(keys, &(&1 in [:stream, :fence, :root_owner, :known_receipt, :timeout])) and
      length(keys) == length(Enum.uniq(keys))
  end

  defp required_recovery_keys?(opts) do
    Keyword.has_key?(opts, :stream) and Keyword.has_key?(opts, :fence) and
      Keyword.has_key?(opts, :root_owner)
  end

  defp recover_quiescent(dir, opts, operation),
    do: with_quiescence(dir, fn -> operation.(dir, opts) end)

  defp bounded(opts, op) do
    # On deadline let a blocked OS operation finish under its original lock.
    # Discard the late result; timeout cannot establish cancellation.
    reply_to = :erlang.alias()
    token = make_ref()
    {worker, monitor} = spawn_monitor(fn -> send(reply_to, {token, op.()}) end)

    try do
      receive do
        {^token, result} -> result
        {:DOWN, ^monitor, :process, ^worker, reason} -> {:error, {:unknown, reason}}
      after
        Keyword.get(opts, :timeout, 30_000) ->
          if opts[:_mode] == :read,
            do: {:error, {:read_failed, :timeout}},
            else: {:error, {:unknown, :timeout}}
      end
    after
      :erlang.unalias(reply_to)
      Process.demonitor(monitor, [:flush])
    end
  end

  defp recover_locked(dir, opts) do
    stream = Keyword.fetch!(opts, :stream)
    fence = Keyword.fetch!(opts, :fence)

    with {:ok, ownership} <- root_ownership(dir, opts[:root_owner]),
         :ok <- StreamSpec.validate(stream),
         true <- ContractRules.id?(fence),
         :ok <- known_receipt(opts[:known_receipt]),
         {:ok, view, complete_size, torn} <-
           read_journal(dir, @journal, stream, fence, opts[:known_receipt], 0),
         index = Records.index(view),
         :ok <- validate_optional_index(index),
         {:ok, digest} <- installed_index(dir, view, index) do
      receipt = Records.receipt(view)

      {:ok,
       %RecoveredPrefix{
         artifact_dir: Path.expand(dir),
         stream: stream,
         fence: fence,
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
           prefixes: view.prefixes,
           journal_bytes: view.aggregate_journal_bytes,
           complete_journal_bytes: complete_size,
           aggregate_generations: view.aggregate_generations,
           raw_bytes: view.byte_total,
           frame_count: map_size(view.frames),
           span_count: view.span_count,
           index_bytes: view.index_bytes,
           segments: view.segments,
           durability: :unconfirmed
         }
       }}
    else
      false -> {:error, :invalid_fence}
      error -> error
    end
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
      try do
        :file.sync(fd)
      after
        :file.close(fd)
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

  defp read_journal(dir, key, spec, fence, known, depth, charged \\ 0, expected \\ nil) do
    path = Path.join(dir, key)

    with {:ok, %{type: :regular, size: file_size}} <- File.lstat(path),
         true <- file_size + charged <= RecordingLimits.maximum().journal_bytes do
      source = {dir, spec, fence, depth, charged + file_size, known}
      step = &replay_journal_record(source, &1, &2, &3, &4)

      case Journal.fold(path, {nil, is_nil(known)}, step, expected) do
        {:ok, {nil, _}, _, _} -> {:error, :missing_identity}
        {:ok, {_, false}, _, _} -> {:error, :unverified_receipt}
        {:ok, {state, true}, size, torn} -> {:ok, state, size, torn}
        error -> error
      end
    else
      false -> {:error, :aggregate_limit}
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

  defp replay_journal_record(
         {dir, spec, fence, depth, charged, known},
         record,
         gen,
         digest,
         {view, seen}
       ) do
    with {:ok, next} <-
           interpret(dir, spec, fence, record, gen, view, depth, charged),
         bytes = RecordingLimits.encoded_record_bytes(record),
         growth = Records.index_growth(record, spec),
         true <- next.aggregate_generations + 1 <= RecordingLimits.maximum().generations,
         true <-
           next.aggregate_journal_bytes + bytes <= RecordingLimits.maximum().journal_bytes,
         true <- next.index_bytes + growth <= RecordingLimits.maximum().index_bytes do
      next = %{
        next
        | generation: gen,
          digest: digest,
          aggregate_generations: next.aggregate_generations + 1,
          aggregate_journal_bytes: next.aggregate_journal_bytes + bytes,
          index_bytes: next.index_bytes + growth
      }

      matches = seen or Receipt.exact_prefix?(known, Records.receipt(next))
      {:ok, {next, matches}}
    else
      false -> {:error, :aggregate_limit}
      error -> error
    end
  end

  defp interpret(
         dir,
         spec,
         fence,
         %{
           "type" => "identity",
           "schema" => "medex.journal.v3",
           "stream" => stored,
           "fence" => fence,
           "journal_id" => id,
           "predecessor" => prev
         } = header,
         1,
         nil,
         depth,
         charged
       )
       when map_size(header) == 6 do
    with true <- ContractRules.id?(id) and stored == Serialization.to_map(spec),
         {:ok, old} <- load_import(dir, spec, fence, prev, depth, charged),
         true <- is_nil(prev) or prev["receipt"]["journal_id"] != id do
      {:ok, reset(old, fence, header)}
    else
      false -> {:error, :identity_mismatch}
      error -> error
    end
  end

  defp interpret(dir, _, _, record, gen, view, _, _) when gen > 1 and not is_nil(view),
    do: Records.apply_record(view, record, &read_segment(dir, &1))

  defp interpret(_, _, _, _, _, _, _, _), do: {:error, :identity_mismatch}

  defp load_import(_, spec, fence, nil, _, _), do: {:ok, Records.initial(spec, fence)}

  defp load_import(
         dir,
         spec,
         fence,
         %{"prefix" => key, "size" => count, "receipt" => raw} = imported,
         depth,
         charged
       )
       when depth < @max_predecessors and map_size(imported) == 3 do
    with <<hex::binary-size(64), ".prefix">> <- key,
         true <- ContractRules.digest?(hex),
         size = Serialization.integer!(count),
         true <- size >= 1 and size + charged <= RecordingLimits.maximum().journal_bytes,
         {:ok, known} <- Receipt.parse(raw),
         true <- known.fence != fence,
         {:ok, view, ^size, false} <-
           read_journal(dir, key, spec, known.fence, known, depth + 1, charged, {size, hex}),
         true <-
           Receipt.exact_prefix?(known, Records.receipt(view)) and
             view.terminal not in [:finished, :failed] do
      {:ok, %{view | prefixes: Map.put(view.prefixes, key, size)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_frozen_prefix}
    end
  end

  defp load_import(_, _, _, _, _, _), do: {:error, :invalid_predecessor}

  defp read_segment(dir, %SegmentRef{} = seg) do
    with :ok <- SegmentRef.validate(seg),
         true <- seg.key == seg.sha256 <> ".pcm",
         path = Path.join(dir, seg.key),
         {:ok, %{type: :regular, size: size}} when size == seg.byte_size <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        with {:ok, bytes} <- :file.read(fd, seg.byte_size + 1),
             true <-
               byte_size(bytes) == seg.byte_size and Serialization.sha256(bytes) == seg.sha256 do
          {:ok, bytes}
        else
          _ -> {:error, :invalid_object}
        end
      after
        :file.close(fd)
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_object}
    end
  end

  @doc "Load immutable index bytes once, bound to the expected trusted technical identity."
  def read_verified_index(dir, digest, expected)
      when is_map(expected) and map_size(expected) == 7 do
    with true <-
           ContractRules.digest?(digest) and expected[:index_digest] == digest,
         {:ok, ownership} <- root_ownership(dir, expected[:root_owner]),
         path = Path.join(dir, digest <> ".index.mej1"),
         {:ok, bytes, stamp} <- read_index_bytes(path),
         true <- Serialization.sha256(bytes) == digest,
         {:ok, map} <- CanonicalJSON.decode(bytes),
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
      false -> {:error, :unverified_index}
      error -> error
    end
  end

  def read_verified_index(_, _, _), do: {:error, :unverified_index}

  @doc "Read and verify exactly the requested indexed PCM bytes without replaying the journal."
  def read_verified_segment(%VerifiedIndex{} = verified, first_sample, expected)
      when map_size(verified) == 6 and is_map(verified.provenance) and is_map(verified.segments) and
             is_struct(verified.index, StreamIndex) and is_integer(first_sample) and
             first_sample >= 0 and
             first_sample <= 0xFFFFFFFFFFFFFFFF and is_map(expected) and map_size(expected) == 7 do
    verified_segment(verified, first_sample, expected)
  rescue
    _ in [ArgumentError, FunctionClauseError, KeyError, BadMapError] ->
      {:error, :unverified_segment}
  end

  def read_verified_segment(_, _, _), do: {:error, :unverified_segment}

  defp verified_segment(verified, first_sample, expected) do
    with true <-
           verified.index_digest == expected[:index_digest],
         true <-
           verified.provenance.scope == :immutable_index and map_size(verified.provenance) == 5,
         :ok <- index_identity(verified.index, expected),
         {:ok, owner} <- root_ownership(verified.artifact_dir, expected[:root_owner]),
         true <-
           {owner.root, owner.owner, owner.token} ==
             {verified.provenance.root, verified.provenance.root_owner,
              verified.provenance.root_token},
         {:ok, stamp} <-
           index_stamp(Path.join(verified.artifact_dir, verified.index_digest <> ".index.mej1")),
         true <- stamp == verified.provenance.index_stamp,
         {:ok, segment} <- Map.fetch(verified.segments, first_sample),
         {:ok, bytes} <- read_segment(verified.artifact_dir, segment) do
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

  defp read_index_bytes(path) do
    with {:ok, stamp} <- index_stamp(path),
         {:ok, fd} <- :file.open(path, [:raw, :binary, :read]) do
      try do
        with {:ok, bytes} <- :file.read(fd, stamp.size + 1),
             true <- byte_size(bytes) == stamp.size,
             {:ok, ^stamp} <- index_stamp(path) do
          {:ok, bytes, stamp}
        else
          _ -> {:error, :invalid_index_file}
        end
      after
        :file.close(fd)
      end
    end
  end

  defp index_stamp(path) do
    with {:ok, %{type: :regular, size: size} = stat} <- File.lstat(path),
         true <- size > 0 and size <= RecordingLimits.maximum().index_bytes do
      {:ok,
       Map.take(stat, [:size, :inode, :major_device, :minor_device, :mtime, :ctime, :uid, :mode])}
    else
      _ -> {:error, :invalid_index_file}
    end
  end

  defp admit_current(s, cutoff) do
    with :ok <- ensure_current(s), do: admit_before(cutoff)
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
         true <- is_nil(s.view.terminal) do
      :ok
    else
      _ -> {:error, :ownership_lost_or_sealed}
    end
  end

  defp root_ownership(dir, owner) when is_binary(dir) and is_pid(owner) do
    with true <- node(owner) == node() and Process.alive?(owner),
         {:ok, %{root: root, token: token}} <-
           GenServer.call(owner, {:med_ex_root_ownership, Path.expand(dir)}, 1_000),
         true <- is_binary(root) and Path.type(root) == :absolute and is_reference(token),
         true <- within_root?(Path.expand(dir), Path.expand(root)),
         {:ok, uid} <- EffectiveUID.resolve(),
         :ok <- trusted_root(root, uid),
         :ok <- check_ancestors(Path.expand(dir), uid) do
      {:ok, %{root: Path.expand(root), owner: owner, token: token}}
    else
      _ -> {:error, :untrusted_root}
    end
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, :root_owner_unavailable}
  end

  defp root_ownership(_, _), do: {:error, :root_owner_required}

  defp within_root?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp trusted_root(root, uid) do
    with {:ok, %{type: :directory, uid: ^uid, mode: mode}} <- File.lstat(root),
         true <- Bitwise.band(mode, 0o022) == 0 do
      :ok
    else
      _ -> {:error, :untrusted_root}
    end
  end

  defp check_ancestors(path, uid) do
    case File.lstat(path) do
      {:error, :enoent} ->
        check_ancestors(Path.dirname(path), uid)

      {:ok, %{type: :directory, uid: owner, mode: mode}} when owner == uid or owner == 0 ->
        # Sticky ancestors protect the owned next directory from replacement;
        # the granted root itself must pass the stricter trusted_root check.
        if Bitwise.band(mode, 0o022) == 0 or Bitwise.band(mode, 0o1000) != 0 do
          check_parent(path, uid)
        else
          {:error, :untrusted_root_permissions}
        end

      _ ->
        {:error, :untrusted_root_path}
    end
  end

  defp check_parent("/", _), do: :ok
  defp check_parent(path, uid), do: check_ancestors(Path.dirname(path), uid)
end
