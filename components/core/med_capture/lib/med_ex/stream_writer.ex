defmodule MedEx.StreamWriter do
  @moduledoc """
  One temporary process, owner, immutable descriptor and volatile staging group.
  Staging never performs storage effects. Owners explicitly checkpoint, discard,
  close and verify. Effect admission and outcome waiting have separate absolute
  monotonic deadlines. A submitted timeout permanently retires this PID; only
  retirement/monitoring and quiescent recovery may follow it.
  """
  use GenServer, restart: :temporary

  alias MedEx.{
    Closed,
    ContractRules,
    Receipt,
    RecordingLimits,
    RecordingPlan,
    Serialization,
    Staged,
    StreamCursor
  }

  alias MedEx.Storage.{File, Preflight, Records, RecoveredPrefix, Transfer, Usage}

  def start_link(opts), do: start_link_internal(opts, File, nil)

  @doc false
  def start_link_internal(opts, storage, hook) when is_list(opts) do
    with true <- RecordingPlan.valid_options?(opts),
         {:ok, deadline} <- effect_options(Keyword.take(opts, [:admit_by, :wait_until])),
         true <- now() < deadline.admit_by,
         true <-
           local_owner?(opts[:owner]) and local_owner?(opts[:root_owner]) and
             is_binary(opts[:artifact_dir]),
         {:ok, plan} <- Preflight.run(opts),
         {:ok, pid} <- GenServer.start_link(__MODULE__, {opts, storage, hook, plan, self()}) do
      case submitted(pid, opts[:fence], :open, Map.put(deadline, :kind, :effect)) do
        {:ok, _receipt} ->
          {:ok, pid}

        {:error, {:unknown, reason}} ->
          {:error, {:unknown, {:open, pid, reason}}}

        {:error, {:not_committed, :expired}} = error ->
          GenServer.cast(pid, {:invalidate, opts[:owner], opts[:fence]})
          error

        error ->
          error
      end
    else
      false -> {:error, {:not_committed, :invalid_or_expired_writer_options}}
      {:error, _} = error -> error
    end
  end

  def start_link_internal(_, _, _), do: {:error, :invalid_options}

  def push(pid, fence, frame, timeout),
    do: local_call(pid, fence, {:push, frame}, timeout, :stage)

  def record_gap(pid, fence, gap, timeout),
    do: local_call(pid, fence, {:gap, gap}, timeout, :stage)

  def discard(pid, fence, timeout), do: local_call(pid, fence, :discard, timeout, :stage)
  def receipt(pid, fence, timeout), do: local_call(pid, fence, :receipt, timeout, :read)
  def stats(pid, fence, timeout), do: local_call(pid, fence, :stats, timeout, :read)
  def checkpoint(pid, fence, opts), do: effect_call(pid, fence, :checkpoint, opts)
  def finish(pid, fence, opts), do: effect_call(pid, fence, :finish, opts)
  def interrupt(pid, fence, reason, opts), do: effect_call(pid, fence, {:interrupt, reason}, opts)
  def fail_conflict(pid, fence, opts), do: effect_call(pid, fence, :fail_conflict, opts)

  def retire(pid, fence, timeout) when is_pid(pid) and is_integer(timeout) and timeout > 0 do
    GenServer.call(pid, {fence, :retire}, timeout)
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, {:unknown, :retirement_unavailable}}
  end

  def retire(_, _, _), do: {:error, :invalid_call}

  @doc "Retire after admitted I/O and return the exact continuously verified durable view."
  def retire_with_prefix(pid, fence, timeout)
      when is_pid(pid) and is_integer(timeout) and timeout > 0 do
    GenServer.call(pid, {fence, :retire_with_prefix}, timeout)
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, {:unknown, :retirement_unavailable}}
  end

  def retire_with_prefix(_, _, _), do: {:error, :invalid_call}

  defp local_call(pid, fence, request, timeout, kind)
       when is_pid(pid) and is_integer(timeout) and timeout > 0 do
    cutoff = now() + timeout
    authorize_and_submit(pid, fence, request, %{admit_by: cutoff, wait_until: cutoff, kind: kind})
  end

  defp local_call(_, _, _, _, _), do: {:error, :invalid_call}

  defp effect_call(pid, fence, request, opts) when is_pid(pid) do
    with {:ok, deadlines} <- effect_options(opts),
         do: authorize_and_submit(pid, fence, request, Map.put(deadlines, :kind, :effect))
  end

  defp effect_call(_, _, _, _), do: {:error, :invalid_call}

  defp effect_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and length(opts) == 2,
      do: effect_options(Map.new(opts)),
      else: {:error, :invalid_effect_options}
  end

  defp effect_options(%{admit_by: admission, wait_until: outcome} = opts)
       when map_size(opts) == 2 and is_integer(admission) and is_integer(outcome) and
              outcome >= admission,
       do: {:ok, opts}

  defp effect_options(_), do: {:error, :invalid_effect_options}

  defp authorize_and_submit(pid, fence, request, deadlines) do
    remaining = deadlines.admit_by - now()

    if remaining > 0 do
      case authorize(pid, fence, deadlines.admit_by, remaining) do
        :ok -> submitted(pid, fence, request, deadlines)
        error -> error
      end
    else
      {:error, {:not_committed, :expired}}
    end
  end

  defp authorize(pid, fence, cutoff, timeout) do
    GenServer.call(pid, {fence, :authorize, cutoff}, timeout)
  catch
    :exit, reason ->
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      {:error, {:not_committed, :writer_authorization_unavailable}}
  end

  defp submitted(pid, fence, request, deadlines) do
    remaining = deadlines.wait_until - now()

    if remaining > 0 do
      GenServer.call(pid, {fence, request, deadlines}, remaining)
    else
      {:error, {:not_committed, :expired}}
    end
  catch
    :exit, reason ->
      # This message queues behind any admitted physical effect. No caller kills
      # the writer or assumes that an OS operation was cancelled by its timeout.
      GenServer.cast(pid, {:invalidate, self(), fence})
      MedEx.Storage.report_failure(:exit, reason, __STACKTRACE__)
      unknown(deadlines.kind, :writer_call_failed)
  end

  defp unknown(:stage, reason), do: {:error, {:staging_unknown, reason}}
  defp unknown(:read, reason), do: {:error, {:read_failed, reason}}
  defp unknown(_, reason), do: {:error, {:unknown, reason}}
  defp now, do: System.monotonic_time(:millisecond)
  defp local_owner?(pid), do: is_pid(pid) and node(pid) == node() and Process.alive?(pid)

  @impl true
  def init({opts, storage, hook, plan, starter}) do
    # Linked owner/supervisor exits must queue behind an admitted effect, then
    # run terminate/2. A link signal is never cancellation of an OS operation.
    Process.flag(:trap_exit, true)
    {:ok, cursor} = StreamCursor.new(opts[:stream])

    {:ok,
     %{
       owner: opts[:owner],
       starter: starter,
       monitor: Process.monitor(opts[:owner]),
       root_owner: opts[:root_owner],
       root_monitor: Process.monitor(opts[:root_owner]),
       fence: opts[:fence],
       opts: opts,
       hook: hook,
       storage: storage,
       adapter: nil,
       durable: nil,
       cursor: cursor,
       limits: plan.limits,
       reserve: plan.reserve,
       terminal_only: plan.terminal_only,
       group: Records.empty_group(),
       oldest: nil,
       conflict: nil,
       closed: nil,
       lifecycle: :opening,
       peak_count: 0,
       peak_bytes: 0,
       usage: nil
     }}
  end

  @impl true
  def handle_call(
        {fence, :open, deadlines},
        {starter, _},
        %{starter: starter, fence: fence, lifecycle: :opening} = s
      ) do
    if now() < deadlines.admit_by and local_owner?(s.owner) and local_owner?(s.root_owner) do
      opts = Keyword.put(s.opts, :limits, s.limits)
      opts = if is_function(s.hook, 1), do: Keyword.put(opts, :_fault_hook, s.hook), else: opts
      result = safely(fn -> s.storage.open(opts) end)
      answer = adopt_open(s, result)
      complete(answer, deadlines)
    else
      {:stop, :normal, {:error, {:not_committed, :expired}}, s}
    end
  end

  def handle_call(_, {caller, _}, s) when caller != s.owner, do: {:reply, {:error, :not_owner}, s}

  def handle_call({fence, _, _}, _, s) when fence != s.fence,
    do: {:reply, {:error, :stale_fence}, s}

  def handle_call({fence, _}, _, s) when fence != s.fence, do: {:reply, {:error, :stale_fence}, s}

  def handle_call({_, :retire_with_prefix}, _, %{lifecycle: :live, storage: File} = s) do
    case safely(fn -> File.retire_with_prefix(s.adapter) end) do
      {:ok, prefix} -> {:stop, :normal, {:ok, prefix}, %{s | adapter: nil}}
      {:error, :chunk_changed} = error -> {:stop, :normal, error, %{s | adapter: nil}}
      {:error, {:retired_unknown, _}} = error -> {:stop, :normal, error, %{s | adapter: nil}}
      error -> {:stop, :normal, error, s}
    end
  end

  def handle_call({_, :retire_with_prefix}, _, s),
    do: {:reply, {:error, :not_live}, s}

  def handle_call({_, :retire}, _, %{storage: File, adapter: adapter} = s)
      when not is_nil(adapter) do
    case safely(fn -> File.retire(adapter) end) do
      :ok ->
        {:stop, :normal, :ok, %{s | adapter: nil}}

      {:error, :chunk_changed} ->
        {:stop, :normal, {:error, :chunk_changed}, %{s | adapter: nil}}

      {:error, {:retired_unknown, _}} = error ->
        {:stop, :normal, error, %{s | adapter: nil}}

      _ ->
        {:stop, :normal, {:error, {:unknown, :close_failed}}, s}
    end
  end

  def handle_call({_, :retire}, _, s) do
    case close_adapter(s) do
      {:ok, next} -> {:stop, :normal, :ok, next}
      {:error, next} -> {:stop, :normal, {:error, {:unknown, :close_failed}}, next}
    end
  end

  def handle_call({_, :authorize, cutoff}, _, s) when is_integer(cutoff) do
    result =
      cond do
        now() >= cutoff -> {:error, {:not_committed, :expired}}
        s.lifecycle not in [:live, :closed] -> {:error, :retired}
        not local_owner?(s.root_owner) -> {:error, :ownership_lost}
        true -> :ok
      end

    {:reply, result, s}
  end

  def handle_call(
        {_, request, %{admit_by: admission, wait_until: wait, kind: _} = deadlines},
        _,
        s
      )
      when is_integer(admission) and is_integer(wait) and wait >= admission do
    cond do
      s.lifecycle not in [:live, :closed] ->
        {:reply, {:error, :retired}, s}

      now() >= admission ->
        {:reply, {:error, {:not_committed, :expired}}, s}

      not local_owner?(s.owner) or not local_owner?(s.root_owner) ->
        {:stop, :normal, {:error, :ownership_lost}, s}

      true ->
        complete(dispatch(request, Map.put(s, :effect_admit_by, admission)), deadlines)
    end
  end

  def handle_call(_, _, s), do: {:reply, {:error, :invalid_operation}, s}

  defp adopt_open(s, %Transfer{handle: handle} = transfer) do
    adopted = %{s | adapter: handle}

    with {:ok, raw} <- Map.get(transfer, :result),
         {:ok, receipt} <- Receipt.parse(raw),
         :ok <-
           Receipt.validate_identity(receipt, %{
             stream_id: s.cursor.stream.stream_id,
             source_epoch: s.cursor.stream.source_epoch,
             descriptor_ref: s.cursor.stream.descriptor_ref,
             fence: s.fence
           }),
         :ok <- initial_prefix(receipt, s.opts[:predecessor]),
         %Usage{} = usage <- safely(fn -> s.storage.usage(handle) end),
         true <- Usage.valid?(usage) do
      next = %{
        adopted
        | durable: receipt,
          lifecycle: :live,
          usage: usage,
          cursor: %{
            s.cursor
            | next_sequence: receipt.durable_sequence,
              next_sample: receipt.durable_sample
          }
      }

      # A resumed open may carry a complete recovered index and prepared view.
      # Storage now owns the adopted view; startup inputs must not retain a
      # second history snapshot for the rest of the writer's lifetime.
      {:reply, {:ok, receipt}, Map.drop(next, [:opts, :hook, :starter])}
    else
      _ -> {:stop, :normal, {:error, {:unknown, :invalid_storage_open}}, adopted}
    end
  end

  defp adopt_open(s, {:error, reason}), do: {:stop, :normal, {:error, reason}, s}
  defp adopt_open(s, _), do: {:stop, :normal, {:error, {:unknown, :invalid_storage_open}}, s}

  defp initial_prefix(%{journal_generation: 1, durable_sequence: 0, durable_sample: 0}, nil),
    do: :ok

  defp initial_prefix(receipt, %RecoveredPrefix{} = prefix),
    do:
      Receipt.handoff(prefix.receipt, receipt, %{
        previous: prefix.receipt,
        successor: receipt,
        authority: :verified_storage,
        authenticated: true,
        quiescent: true,
        imported: prefix
      })

  defp initial_prefix(_, _), do: {:error, :invalid_initial_receipt}

  defp complete({:reply, result, s}, deadlines) do
    if now() >= deadlines.wait_until,
      do: {:stop, :normal, unknown(deadlines.kind, :outcome_deadline), s},
      else: {:reply, result, s}
  end

  defp complete({:stop, _, _, _} = result, _), do: result

  defp dispatch(:receipt, s), do: {:reply, {:ok, s.durable}, s}

  defp dispatch(:stats, s) do
    stage = staged(s, :fresh)

    snapshot =
      Map.merge(Map.from_struct(s.usage), Map.from_struct(stage))
      |> Map.merge(%{
        pending_frames: if(s.group.kind == :frames, do: s.group.count, else: 0),
        oldest_pending_age_ms: if(is_nil(s.oldest), do: nil, else: max(0, now() - s.oldest)),
        peak_pending_frames: s.peak_count,
        peak_pending_bytes: s.peak_bytes,
        limits: s.limits,
        lifecycle: s.lifecycle,
        conflict?: not is_nil(s.conflict)
      })

    {:reply, {:ok, snapshot}, s}
  end

  defp dispatch(:finish, %{closed: %Closed{status: :finished} = closed} = s),
    do: {:reply, {:ok, closed}, s}

  defp dispatch(
         {:interrupt, reason},
         %{closed: %Closed{status: :interrupted, reason: reason} = closed} = s
       ),
       do: {:reply, {:ok, closed}, s}

  defp dispatch(:fail_conflict, %{closed: %Closed{status: :failed} = closed} = s),
    do: {:reply, {:ok, closed}, s}

  defp dispatch(request, %{lifecycle: :closed} = s) when request in [:finish, :fail_conflict],
    do: {:reply, {:error, :terminal_conflict}, s}

  defp dispatch({:interrupt, _}, %{lifecycle: :closed} = s),
    do: {:reply, {:error, :terminal_conflict}, s}

  defp dispatch(_, %{lifecycle: :closed} = s), do: {:reply, {:error, :closed}, s}
  defp dispatch(:discard, s), do: {:reply, {:ok, s.durable}, reset_stage(s)}
  defp dispatch(:fail_conflict, %{conflict: nil} = s), do: {:reply, {:error, :no_conflict}, s}

  defp dispatch(:fail_conflict, s) do
    reason =
      if s.conflict.durable,
        do: %{conflict: Map.drop(s.conflict, [:durable])},
        else: "volatile_duplicate_conflict"

    seal(reset_stage(s), :failed, reason)
  end

  defp dispatch(_, %{conflict: conflict} = s) when not is_nil(conflict),
    do: {:reply, {:error, :duplicate_conflict}, s}

  defp dispatch({:push, _}, %{terminal_only: true} = s), do: {:reply, {:error, :terminal_only}, s}
  defp dispatch({:gap, _}, %{terminal_only: true} = s), do: {:reply, {:error, :terminal_only}, s}
  defp dispatch(:finish, %{terminal_only: true} = s), do: {:reply, {:error, :terminal_only}, s}
  defp dispatch(:checkpoint, %{group: %{kind: nil}} = s), do: {:reply, {:ok, s.durable}, s}
  defp dispatch(:checkpoint, s), do: checkpoint_group(s)

  defp dispatch({:push, frame}, s) do
    case StreamCursor.plan_bound(s.cursor, {:frame, frame}) do
      {:ok, cursor, _} -> stage_frame(s, frame, cursor)
      {:reconcile, frame} -> replay_frame(s, frame)
      {:replay, {sequence, sample}} -> {:reply, {:error, {:replay, sequence, sample}}, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  defp dispatch({:gap, gap}, s) do
    if ContractRules.gap?(gap) do
      replay_gap_or_stage(s, gap)
    else
      {:reply, {:error, :invalid_gap}, s}
    end
  end

  defp dispatch(:finish, s), do: end_recording(s, :finished, "source_finished")
  defp dispatch({:interrupt, reason}, s), do: end_recording(s, :interrupted, reason)
  defp dispatch(_, s), do: {:reply, {:error, :invalid_operation}, s}

  defp stage_frame(s, frame, cursor) do
    size = byte_size(frame.payload)

    cond do
      size > s.limits.max_frame_payload_bytes ->
        {:reply, {:error, :profile_message_limit}, s}

      s.group.kind == :gap ->
        {:reply, {:error, :checkpoint_required}, s}

      group_full?(s, frame, size) ->
        {:reply, {:error, :checkpoint_required}, s}

      true ->
        candidate = Records.stage_frame(s.group, frame, Records.frame_metadata(frame))
        stage_frame_candidate(s, candidate, cursor)
    end
  end

  defp group_full?(s, frame, size) do
    s.group.count > 0 and
      (s.group.first.config_epoch != frame.config_epoch or
         s.group.count >= s.limits.pending_frames or
         s.group.bytes + size > s.limits.pending_bytes)
  end

  defp stage_frame_candidate(s, candidate, cursor) do
    if candidate.encoded_bytes > RecordingLimits.max_record_bytes() do
      reason = if s.group.count > 0, do: :checkpoint_required, else: :profile_message_limit
      {:reply, {:error, reason}, s}
    else
      admit_stage(s, candidate, cursor)
    end
  end

  defp admit_stage(s, %{encoded_bytes: bytes}, _) when bytes > 65_424,
    do: {:reply, {:error, :profile_message_limit}, s}

  defp admit_stage(s, group, cursor) do
    pending = Records.pending_usage(group)

    case RecordingLimits.admit(s.limits, s.usage, pending, cursor, s.reserve) do
      :ok ->
        next = %{
          s
          | group: group,
            cursor: cursor,
            oldest: s.oldest || now(),
            peak_count: max(s.peak_count, group.count),
            peak_bytes: max(s.peak_bytes, group.bytes)
        }

        {:reply, {:ok, staged(next, :fresh)}, next}

      {:error, reason} ->
        {:reply, {:error, {:capacity, reason}}, s}
    end
  end

  defp replay_frame(s, frame) do
    metadata = Records.frame_metadata(frame)

    case Enum.find(s.group.metadata, &(&1.sequence == frame.sequence)) do
      nil ->
        compare(
          s,
          "frame",
          Integer.to_string(frame.sequence),
          metadata.fingerprint,
          safely(fn -> s.storage.lookup(s.adapter, :frame, frame.sequence) end),
          true
        )

      prior ->
        compare(
          s,
          "frame",
          Integer.to_string(frame.sequence),
          metadata.fingerprint,
          {:ok, prior.fingerprint},
          false
        )
    end
  end

  defp replay_gap_or_stage(s, gap) do
    fingerprint = Serialization.digest(gap)

    found =
      if s.group.kind == :gap and s.group.gap.id == gap.id,
        do: {:staged, Serialization.digest(s.group.gap)},
        else: safely(fn -> s.storage.lookup(s.adapter, :gap, gap.id) end)

    case found do
      {:staged, prior} ->
        compare(s, "gap", gap.id, fingerprint, {:ok, prior}, false)

      {:ok, _} ->
        compare(s, "gap", gap.id, fingerprint, found, true)

      :missing ->
        stage_gap(s, gap)

      _ ->
        {:stop, :normal, {:error, {:staging_unknown, :invalid_storage_lookup}}, s}
    end
  end

  defp stage_gap(%{group: %{count: count}} = s, _gap) when count > 0,
    do: {:reply, {:error, :checkpoint_required}, s}

  defp stage_gap(s, gap) do
    case StreamCursor.plan_bound(s.cursor, {:gap, gap}) do
      {:ok, cursor, _} -> admit_stage(s, Records.stage_gap(gap), cursor)
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  defp compare(s, family, id, attempted, {:ok, stored}, durable) do
    cond do
      not ContractRules.digest?(stored) ->
        {:stop, :normal, {:error, {:staging_unknown, :invalid_storage_lookup}}, s}

      attempted == stored ->
        {:reply, {:ok, staged(s, if(durable, do: :committed_duplicate, else: :staged_duplicate))},
         s}

      true ->
        {:reply, {:error, :duplicate_conflict},
         %{
           s
           | conflict: %{
               family: family,
               id: id,
               attempted: attempted,
               stored: stored,
               durable: durable
             }
         }}
    end
  end

  defp compare(s, _, _, _, :missing, _), do: {:reply, {:error, :unverifiable_replay}, s}

  defp compare(s, _, _, _, _, _),
    do: {:stop, :normal, {:error, {:staging_unknown, :invalid_storage_lookup}}, s}

  defp checkpoint_group(s) do
    event = if s.group.kind == :gap, do: {:gap, s.group.gap}, else: {:group, s.group}

    case transfer(s, fn -> s.storage.commit_batch(s.adapter, event, s.effect_admit_by) end) do
      {:ok, raw, adopted} ->
        with {:ok, receipt} <- Receipt.parse(raw),
             :ok <- Receipt.committed_successor(s.durable, receipt, s.cursor),
             %Usage{} = usage <- safely(fn -> adopted.storage.usage(adopted.adapter) end),
             true <- Usage.valid?(usage) do
          next = reset_stage(%{adopted | durable: receipt, usage: usage})
          {:reply, {:ok, receipt}, next}
        else
          _ -> {:stop, :normal, {:error, {:unknown, :invalid_storage_receipt}}, adopted}
        end

      {:error, {:not_committed, _} = reason, adopted} ->
        {:reply, {:error, reason}, adopted}

      {:error, reason, adopted} ->
        {:stop, :normal, {:error, reason}, adopted}
    end
  end

  defp end_recording(%{group: %{count: count}} = s, _, _) when count > 0,
    do: {:reply, {:error, :checkpoint_required}, s}

  defp end_recording(s, status, reason) do
    if ContractRules.id?(reason),
      do: seal(s, status, reason),
      else: {:reply, {:error, :invalid_terminal_reason}, s}
  end

  defp seal(s, status, reason) do
    case transfer(s, fn -> s.storage.seal(s.adapter, status, reason, s.effect_admit_by) end) do
      {:ok, closed, adopted} ->
        accept_terminal(s, adopted, closed, status, reason)

      {:error, {:not_committed, _} = failure, adopted} ->
        {:reply, {:error, failure}, adopted}

      {:error, failure, adopted} ->
        {:stop, :normal, {:error, failure}, adopted}
    end
  end

  defp accept_terminal(s, adopted, closed, status, reason) do
    expected_reason = if is_map(reason), do: "duplicate_conflict", else: reason

    with %Closed{status: ^status, reason: ^expected_reason, receipt: raw} <- closed,
         true <- map_size(closed) == 4,
         {:ok, receipt} <- Receipt.parse(raw),
         true <- receipt == raw,
         :ok <- Receipt.committed_successor(s.durable, receipt, s.cursor),
         %Usage{} = usage <- safely(fn -> adopted.storage.usage(adopted.adapter) end),
         true <- Usage.valid?(usage),
         {:ok, next} <- close_terminal_adapter(adopted) do
      {:reply, {:ok, closed},
       %{next | durable: receipt, closed: closed, usage: usage, lifecycle: :closed}}
    else
      {:error, %{adapter: nil} = retired} ->
        {:stop, :normal, {:error, {:unknown, :invalid_storage_terminal}}, retired}

      _ ->
        {:stop, :normal, {:error, {:unknown, :invalid_storage_terminal}}, adopted}
    end
  end

  defp transfer(s, operation) do
    case safely(operation) do
      %Transfer{handle: handle, result: {:ok, value}} ->
        {:ok, value, %{s | adapter: handle}}

      %Transfer{handle: handle, result: {:error, {kind, _} = reason}}
      when kind in [:not_committed, :unknown] ->
        {:error, reason, %{s | adapter: handle}}

      %Transfer{handle: handle} ->
        {:error, {:unknown, :invalid_storage_result}, %{s | adapter: handle}}

      _ ->
        {:error, {:unknown, :invalid_storage_transfer}, s}
    end
  end

  defp staged(s, classification),
    do: %Staged{
      accepted_sequence: s.cursor.next_sequence,
      accepted_sample: s.cursor.next_sample,
      pending_operations: s.group.count,
      pending_bytes: s.group.bytes,
      pending_encoded_bytes: s.group.encoded_bytes,
      pressure?: Records.pressure?(s.group, s.limits),
      oldest_pending_mono: s.oldest,
      classification: classification
    }

  defp reset_stage(s),
    do: %{
      s
      | group: Records.empty_group(),
        oldest: nil,
        cursor: %{
          s.cursor
          | next_sequence: s.durable.durable_sequence,
            next_sample: s.durable.durable_sample
        }
    }

  defp close_terminal_adapter(%{storage: File} = s) do
    case safely(fn -> File.retire(s.adapter) end) do
      :ok -> {:ok, %{s | adapter: nil}}
      {:error, :chunk_changed} -> {:error, %{s | adapter: nil}}
      {:error, {:retired_unknown, _}} -> {:error, %{s | adapter: nil}}
      _ -> {:error, s}
    end
  end

  defp close_terminal_adapter(s), do: close_adapter(s)

  defp close_adapter(%{adapter: nil} = s), do: {:ok, s}

  defp close_adapter(s) do
    case safely(fn -> s.storage.close(s.adapter) end) do
      :ok -> {:ok, %{s | adapter: nil}}
      _ -> {:error, s}
    end
  end

  @impl true
  def handle_cast({:invalidate, owner, fence}, %{owner: owner, fence: fence} = s),
    do: {:stop, :normal, s}

  def handle_cast(_, s), do: {:noreply, s}
  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = s), do: {:stop, :normal, s}
  def handle_info({:DOWN, ref, :process, _, _}, %{root_monitor: ref} = s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}
  @impl true
  def terminate(_, %{adapter: nil}), do: :ok

  def terminate(_, %{storage: File} = s) do
    case safely(fn -> File.close(s.adapter) end) do
      :ok -> :ok
      _ -> System.halt(1)
    end
  end

  def terminate(_, s), do: safely(fn -> s.storage.close(s.adapter) end)

  defp safely(operation) do
    operation.()
  rescue
    error ->
      MedEx.Storage.report_failure(:error, error, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  catch
    kind, reason ->
      MedEx.Storage.report_failure(kind, reason, __STACKTRACE__)
      {:error, {:unknown, :storage_exception}}
  end
end
