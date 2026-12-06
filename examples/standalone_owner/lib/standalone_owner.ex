defmodule StandaloneOwner do
  @moduledoc "Runnable local host recipe: the calling owner explicitly stages, schedules and settles each group."
  alias MedEx.{
    CheckpointSchedule,
    MeasurementEvent,
    SampleFrame,
    Serialization,
    StreamSpec,
    StreamWriter
  }

  alias MedEx.Storage.File, as: Store

  def descriptor do
    StreamSpec.new(%{
      acquisition_id: "local-research-recording",
      source_ref: "research:two-channel",
      boot_id: "recorded-input-1",
      stream_id: "research",
      source_epoch: 0,
      modality: "research:waveform",
      encoding: :s16le,
      sample_rate: {250, 1},
      channels: [
        %{id: "a", label: "Channel A", unit: :unknown, calibration: :unknown},
        %{id: "b", label: "Channel B", unit: :unknown, calibration: :unknown}
      ],
      capabilities: %{
        encodings: [:s16le],
        max_frame_samples: 8,
        max_payload_bytes: 32,
        replay: :durable_spool,
        commands: []
      }
    })
  end

  def effect(wait_ms \\ 5000) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    %{admit_by: deadline, wait_until: deadline}
  end

  def open(dir, root_owner, opts \\ []) do
    {:ok, stream} = descriptor()
    fence = Keyword.get(opts, :fence, "local-1")
    interval = Keyword.get(opts, :interval_ms, 250)

    limits = %{
      pending_frames: Keyword.get(opts, :pending_frames, 16),
      max_frame_payload_bytes: 32
    }

    writer_opts = [
      owner: self(),
      stream: stream,
      fence: fence,
      artifact_dir: dir,
      root_owner: root_owner,
      limits: limits,
      predecessor: opts[:predecessor]
    ]

    with {:ok, _} <- MedEx.RecordingPlan.preflight(writer_opts),
         {:ok, schedule} <- CheckpointSchedule.new(interval) do
      open_writer(writer_opts, schedule, dir, root_owner, stream, fence)
    end
  end

  defp open_writer(writer_opts, schedule, dir, root_owner, stream, fence) do
    case StreamWriter.start_link(writer_opts ++ Map.to_list(effect())) do
      {:ok, writer} ->
        case StreamWriter.receipt(writer, fence, 1000) do
          {:ok, receipt} ->
            {:ok,
             %{
               writer: writer,
               fence: fence,
               dir: dir,
               root_owner: root_owner,
               stream: stream,
               schedule: schedule,
               timer: nil,
               receipt: receipt
             }}

          error ->
            :ok = retire_writer(writer, fence)
            error
        end

      {:error, {:unknown, {:open, writer, _}}} = error ->
        :ok = retire_writer(writer, fence)
        error

      error ->
        error
    end
  end

  @doc "Cold recovery proves the old prefix before preparing an empty successor."
  def open_successor(dir, root_owner, previous_dir, previous_fence, known_receipt, opts) do
    {:ok, stream} = descriptor()
    fence = Keyword.fetch!(opts, :fence)

    with {:ok, recovered} <-
           Store.recover(previous_dir,
             stream: stream,
             fence: previous_fence,
             root_owner: root_owner,
             known_receipt: known_receipt
           ),
         {:ok, confirmed} <-
           Store.confirm_prefix(previous_dir,
             stream: stream,
             fence: previous_fence,
             root_owner: root_owner,
             known_receipt: recovered.receipt,
             verified_prefix: recovered
           ),
         {:ok, prepared} <-
           Store.prepare_successor(dir,
             stream: stream,
             fence: fence,
             root_owner: root_owner,
             predecessor: confirmed
           ) do
      open(dir, root_owner, Keyword.put(opts, :predecessor, prepared))
    end
  end

  def frame(stream, sequence, payload) do
    %SampleFrame{
      stream_id: stream.stream_id,
      source_epoch: stream.source_epoch,
      descriptor_ref: stream.descriptor_ref,
      sequence: sequence,
      first_sample: sequence * 8,
      sample_count: div(byte_size(payload), 4),
      config_epoch: 0,
      payload: payload
    }
  end

  def stage(state, frame) do
    case StreamWriter.push(state.writer, state.fence, frame, 1000) do
      {:ok, staged} ->
        schedule(state, staged, false)

      {:error, :checkpoint_required} ->
        # This recipe is serial: checkpoint completes before this exact frame is
        # retried. A pipelined transport instead preflights and settles pressure.
        with {:ok, ready} <- settle(state), do: stage(ready, frame)

      error ->
        retire_failure(state, error)
    end
  end

  def timer(state, token) do
    if CheckpointSchedule.matches?(state.schedule, token) do
      with {:ok, stats} <- StreamWriter.stats(state.writer, state.fence, 1000),
           do: schedule(state, stats, false)
    else
      {:ok, state}
    end
  end

  def discard(state) do
    with {:ok, receipt} <- StreamWriter.discard(state.writer, state.fence, 1000),
         {:ok, stats} <- StreamWriter.stats(state.writer, state.fence, 1000) do
      schedule(%{state | receipt: receipt}, stats, false)
    end
  end

  def settle(state) do
    case StreamWriter.checkpoint(state.writer, state.fence, effect()) do
      {:ok, receipt} ->
        with {:ok, stats} <- StreamWriter.stats(state.writer, state.fence, 1000),
             do: schedule(%{state | receipt: receipt}, stats, false)

      error ->
        retire_failure(state, error)
    end
  end

  defp schedule(state, snapshot, drain) do
    case CheckpointSchedule.plan(
           state.schedule,
           snapshot,
           System.monotonic_time(:millisecond),
           drain
         ) do
      {:idle, schedule} ->
        cancel(state.timer)
        {:ok, %{state | schedule: schedule, timer: nil}}

      {:due, schedule} ->
        cancel(state.timer)
        settle(%{state | schedule: schedule, timer: nil})

      {{:at, deadline, token}, schedule} ->
        case state.timer do
          {_ref, ^token, ^deadline} ->
            {:ok, %{state | schedule: schedule}}

          _ ->
            cancel(state.timer)

            ref =
              Process.send_after(
                self(),
                {:owner_checkpoint, token},
                max(0, deadline - System.monotonic_time(:millisecond))
              )

            {:ok, %{state | schedule: schedule, timer: {ref, token, deadline}}}
        end
    end
  end

  def close(state) do
    with {:ok, ready} <- settle(state),
         {:ok, closed} <- StreamWriter.finish(ready.writer, ready.fence, effect()),
         {:ok, verified} <-
           Store.reconcile_terminal(ready.dir,
             stream: ready.stream,
             fence: ready.fence,
             root_owner: ready.root_owner,
             known_receipt: closed.receipt,
             timeout: 300_000
           ),
         :ok <- stop(ready) do
      {:ok, verified}
    else
      error -> retire_failure(state, error)
    end
  end

  def stop(state) do
    cancel(state.timer)
    retire_writer(state.writer, state.fence)
  end

  defp retire_writer(writer, fence) do
    monitor = Process.monitor(writer)

    # A dead writer has no remaining SDK scope only if the root has observed
    # checked retirement. The root itself fail-stops on any unproved DOWN.
    result = if Process.alive?(writer), do: StreamWriter.retire(writer, fence, 5000), else: :ok

    receive do
      {:DOWN, ^monitor, :process, ^writer, _} ->
        case result do
          :ok -> :ok
          {:error, :chunk_changed} -> :ok
          _ -> System.halt(1)
        end
    after
      5000 -> System.halt(1)
    end
  end

  defp retire_failure(state, error) do
    :ok = stop(state)
    error
  end

  defp cancel(nil), do: :ok
  defp cancel({ref, _, _}), do: Process.cancel_timer(ref)

  def event_only(stream, bytes) do
    event = %MeasurementEvent{
      event_id: "local-event-1",
      acquisition_id: stream.acquisition_id,
      source_ref: stream.source_ref,
      boot_id: stream.boot_id,
      stream_id: "sparse",
      source_epoch: 0,
      gateway_sequence: 0,
      descriptor_ref: stream.descriptor_ref,
      raw: {:bytes, bytes},
      source_record_id: "source-row-1",
      metrics: %{"value" => {:value, 125, -2, :unknown}},
      provenance: [%{name: "boundary", origin: :observed, value: "source_file"}]
    }

    with :ok <- MeasurementEvent.validate(event), do: {:ok, Serialization.bytes(event)}
  end
end
