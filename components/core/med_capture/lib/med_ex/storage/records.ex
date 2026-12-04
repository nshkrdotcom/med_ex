defmodule MedEx.Storage.Records do
  @moduledoc false
  alias MedEx.{
    ContractRules,
    FrameFingerprint,
    IntegritySpan,
    Receipt,
    RecordingLimits,
    SampleFrame,
    SegmentRef,
    Serialization,
    StreamCursor,
    StreamIndex
  }

  alias MedEx.Storage.Journal

  def initial(stream, fence) do
    {:ok, cursor} = StreamCursor.new(stream)

    %{
      cursor: cursor,
      fence: fence,
      journal_id: nil,
      generation: 0,
      digest: Journal.zero(),
      frames: %{},
      byte_total: 0,
      segments: [],
      spans: [],
      gap_ids: %{},
      gaps: [],
      span_count: 0,
      terminal: nil,
      terminal_reason: nil,
      predecessor: nil,
      ancestor_receipts: [],
      attempts: %{},
      chunks: %{},
      boundaries: %{},
      chunk: 1,
      end_offset: 0,
      aggregate_generations: 0,
      aggregate_journal_bytes: 0,
      index_bytes: byte_size(Serialization.bytes(stream)) + 4096
    }
  end

  def receipt(s) do
    %Receipt{
      stream_id: s.cursor.stream.stream_id,
      source_epoch: s.cursor.stream.source_epoch,
      descriptor_ref: s.cursor.stream.descriptor_ref,
      fence: s.fence,
      journal_id: s.journal_id,
      journal_generation: s.generation,
      journal_digest: s.digest,
      durable_sequence: s.cursor.next_sequence,
      durable_sample: s.cursor.next_sample
    }
  end

  def index(%{terminal: nil}), do: nil

  def index(s) do
    %StreamIndex{
      stream: s.cursor.stream,
      fence: s.fence,
      journal_id: s.journal_id,
      journal_generation: s.generation,
      journal_digest: s.digest,
      segments: Enum.reverse(s.segments),
      spans: Enum.reverse(s.spans),
      gaps: Enum.reverse(s.gaps),
      terminal: s.terminal,
      terminal_reason: s.terminal_reason,
      predecessor: s.predecessor,
      next_sequence: s.cursor.next_sequence,
      next_sample: s.cursor.next_sample
    }
  end

  def frame_metadata(frame) do
    payload_sha256 = Serialization.sha256(frame.payload)
    fingerprint = FrameFingerprint.from_payload_digest(frame, payload_sha256)

    %{
      sample_count: frame.sample_count,
      sequence: frame.sequence,
      first_sample: frame.first_sample,
      payload_sha256: payload_sha256,
      fingerprint: fingerprint
    }
  end

  def empty_group,
    do: %{
      kind: nil,
      frames: [],
      metadata: [],
      metadata_bytes: 0,
      bytes: 0,
      count: 0,
      encoded_bytes: 0,
      first: nil,
      last: nil,
      gap: nil
    }

  def stage_frame(group, frame, metadata) do
    # Pending-byte limits must also bound the retained backing binary. A frame
    # may be a slice of a much larger transport/batch allocation.
    frame = %{frame | payload: retain_payload(frame.payload)}
    size = byte_size(Serialization.bytes(metadata))

    next = %{
      group
      | kind: :frames,
        frames: [frame | group.frames],
        metadata: [metadata | group.metadata],
        metadata_bytes: group.metadata_bytes + size + if(group.count > 0, do: 1, else: 0),
        bytes: group.bytes + byte_size(frame.payload),
        count: group.count + 1,
        first: group.first || frame,
        last: frame
    }

    %{next | encoded_bytes: chunk_body_size(next)}
  end

  defp retain_payload(payload) do
    if :binary.referenced_byte_size(payload) > byte_size(payload),
      do: :binary.copy(payload),
      else: payload
  end

  def stage_gap(gap),
    do: %{
      empty_group()
      | kind: :gap,
        gap: gap,
        count: 1,
        encoded_bytes:
          byte_size(Serialization.bytes(%{schema: "medex.journal.v4", type: "gap", gap: gap}))
    }

  defp logical(group, hash) do
    %{
      schema: "medex.journal.v4",
      type: "group",
      payload_sha256: hash,
      payload_bytes: group.bytes,
      first_sample: group.first.first_sample,
      end_sample: group.last.first_sample + group.last.sample_count,
      first_sequence: group.first.sequence,
      next_sequence: group.last.sequence + 1,
      descriptor_ref: group.first.descriptor_ref,
      config_epoch: group.first.config_epoch,
      frames: []
    }
  end

  # Physical offsets are derived only after the exact canonical metadata size
  # and destination chunk are known. They never appear in the group JSON.
  def segment(record, position) do
    %SegmentRef{
      fence: position.fence,
      chunk: position.chunk,
      record_offset: position.record_offset,
      payload_offset: position.payload_offset,
      byte_size: n(record["payload_bytes"]),
      sha256: record["payload_sha256"],
      first_sample: n(record["first_sample"]),
      end_sample: n(record["end_sample"]),
      first_sequence: n(record["first_sequence"]),
      next_sequence: n(record["next_sequence"]),
      descriptor_ref: record["descriptor_ref"],
      config_epoch:
        if(record["config_epoch"] == "unknown",
          do: :unknown,
          else: n(record["config_epoch"])
        )
    }
  end

  defp chunk_body_size(group),
    do:
      byte_size(Serialization.bytes(logical(group, String.duplicate("0", 64)))) +
        group.metadata_bytes

  def next_body_upper_bound(%{kind: :frames} = group) do
    maximum = 0xFFFFFFFFFFFFFFFF

    metadata = %{
      sequence: maximum,
      first_sample: maximum,
      sample_count: 0xFFFFFFFF,
      payload_sha256: String.duplicate("f", 64),
      fingerprint: String.duplicate("f", 64)
    }

    fixed =
      logical(group, String.duplicate("f", 64))
      |> Map.put(:end_sample, maximum)
      |> Map.put(:next_sequence, maximum)
      |> Map.put(:payload_bytes, 262_144)

    byte_size(Serialization.bytes(fixed)) + group.metadata_bytes + 1 +
      byte_size(Serialization.bytes(metadata))
  end

  def pressure?(%{kind: nil}, _), do: false
  def pressure?(%{kind: :gap}, _), do: true

  def pressure?(group, limits),
    do:
      group.count >= limits.pending_frames or
        group.bytes + limits.max_frame_payload_bytes > limits.pending_bytes or
        next_body_upper_bound(group) > RecordingLimits.max_record_bytes()

  def assemble(%{kind: :frames} = group) do
    bytes = group.frames |> Enum.reverse() |> Enum.map(& &1.payload) |> IO.iodata_to_binary()
    metadata = logical(group, Serialization.sha256(bytes))
    record = Serialization.to_map(%{metadata | frames: Enum.reverse(group.metadata)})

    if byte_size(Serialization.bytes(record)) == group.encoded_bytes and
         group.encoded_bytes <= RecordingLimits.max_record_bytes(),
       do: {:ok, record, bytes, metadata},
       else: {:error, :journal_limit}
  end

  def pending_usage(%{kind: nil}),
    do: %{bytes: 0, frames: 0, spans: 0, commits: 0, encoded_bytes: 0, index_bytes: 0}

  def pending_usage(group) do
    %{
      bytes: group.bytes,
      frames: if(group.kind == :frames, do: group.count, else: 0),
      spans: if(group.kind == :gap or group.first.config_epoch == :unknown, do: 1, else: 0),
      commits: 1,
      encoded_bytes: group.encoded_bytes + RecordingLimits.envelope_bytes(),
      index_bytes: group_index_bytes(group)
    }
  end

  defp group_index_bytes(%{kind: :gap, gap: gap}),
    do: byte_size(Serialization.bytes(gap)) + byte_size(Serialization.bytes(gap.span)) + 2

  defp group_index_bytes(group) do
    record = logical(group, String.duplicate("f", 64)) |> Serialization.to_map()
    seg = segment(record, maximum_position())

    byte_size(Serialization.bytes(seg)) + 1 +
      unknown_span_bytes(seg, group.first.stream_id, group.first.source_epoch)
  end

  defp unknown_span_bytes(%{config_epoch: :unknown} = seg, stream, epoch) do
    span = %IntegritySpan{
      stream_id: stream,
      source_epoch: epoch,
      code: :configuration_unknown,
      source: "frame_header",
      first_sample: seg.first_sample,
      end_sample: seg.end_sample
    }

    byte_size(Serialization.bytes(span)) + 1
  end

  defp unknown_span_bytes(_, _, _), do: 0

  defp maximum_position,
    do: %{
      fence: String.duplicate(<<1>>, 256),
      chunk: 99_999_999,
      record_offset: 16_777_216,
      payload_offset: 16_777_216
    }

  def index_growth(record, stream, segment \\ nil)

  def index_growth(%{"type" => "group"} = record, stream, segment) do
    seg = segment || segment(record, maximum_position())

    byte_size(Serialization.bytes(seg)) + 1 +
      unknown_span_bytes(seg, stream.stream_id, stream.source_epoch)
  end

  def index_growth(%{"type" => "gap", "gap" => gap}, _, _),
    do: byte_size(Serialization.bytes(gap)) + byte_size(Serialization.bytes(gap["span"])) + 2

  def index_growth(%{"type" => "identity"} = header, _, _),
    do: byte_size(Serialization.bytes(header)) + 4096

  def index_growth(%{"type" => "terminal"} = record, _, _),
    do: 2 * byte_size(Serialization.bytes(record)) + 512

  def commit_group(view, group, segment) do
    cursor = %{
      view.cursor
      | next_sequence: segment.next_sequence,
        next_sample: segment.end_sample
    }

    frames =
      Enum.reduce(group.metadata, view.frames, fn meta, acc ->
        Map.put(acc, meta.sequence, meta.fingerprint)
      end)

    next = %{
      view
      | cursor: cursor,
        frames: frames,
        segments: [segment | view.segments],
        byte_total: view.byte_total + group.bytes
    }

    if segment.config_epoch == :unknown do
      add_span(next, %IntegritySpan{
        stream_id: cursor.stream.stream_id,
        source_epoch: cursor.stream.source_epoch,
        code: :configuration_unknown,
        source: "frame_header",
        first_sample: segment.first_sample,
        end_sample: segment.end_sample
      })
    else
      {:ok, next}
    end
  end

  def apply_record(%{terminal: status}, _, _) when not is_nil(status),
    do: {:error, :record_after_terminal}

  def apply_record(
        s,
        %{"schema" => "medex.journal.v4", "type" => "group", "frames" => frames} = record,
        %{payload: bytes} = position
      )
      when map_size(record) == 11 and is_list(frames) and length(frames) in 1..64 do
    seg = segment(record, position)

    with :ok <- SegmentRef.validate(seg),
         true <-
           seg.fence == s.fence and seg.descriptor_ref == s.cursor.stream.descriptor_ref and
             seg.first_sample == s.cursor.next_sample and
             seg.first_sequence == s.cursor.next_sequence,
         true <-
           map_size(s.frames) + length(frames) <= RecordingLimits.maximum().frames and
             s.byte_total + seg.byte_size <= RecordingLimits.maximum().artifact_bytes,
         true <- byte_size(bytes) == seg.byte_size and Serialization.sha256(bytes) == seg.sha256,
         {:ok, next} <- verify_frames(s, seg, frames, bytes),
         true <-
           {seg.end_sample, seg.next_sequence} ==
             {next.cursor.next_sample, next.cursor.next_sequence} do
      next = %{next | segments: [seg | next.segments], byte_total: s.byte_total + seg.byte_size}

      if seg.config_epoch == :unknown do
        add_span(next, %IntegritySpan{
          stream_id: s.cursor.stream.stream_id,
          source_epoch: s.cursor.stream.source_epoch,
          code: :configuration_unknown,
          source: "frame_header",
          first_sample: seg.first_sample,
          end_sample: seg.end_sample
        })
      else
        {:ok, next}
      end
    else
      false -> {:error, :invalid_group}
      error -> error
    end
  end

  def apply_record(
        s,
        %{"schema" => "medex.journal.v4", "type" => "gap", "gap" => raw} = record,
        _position
      )
      when map_size(record) == 3 do
    with {:ok, gap} <- Serialization.gap(raw),
         true <- not Map.has_key?(s.gap_ids, gap.id),
         {:ok, cursor, _} <- StreamCursor.plan_bound(s.cursor, {:gap, gap}),
         {:ok, next} <- add_span(s, gap.span) do
      {:ok,
       %{
         next
         | cursor: cursor,
           gaps: [gap | s.gaps],
           gap_ids: Map.put(s.gap_ids, gap.id, Serialization.digest(gap))
       }}
    else
      false -> {:error, :invalid_gap}
      error -> error
    end
  end

  def apply_record(
        s,
        %{
          "schema" => "medex.journal.v4",
          "type" => "terminal",
          "status" => "failed",
          "reason" => "duplicate_conflict",
          "conflict" =>
            %{
              "family" => family,
              "id" => id,
              "attempted" => attempted,
              "stored" => stored
            } = conflict
        } = record,
        _read
      )
      when map_size(record) == 5 and map_size(conflict) == 4 do
    if valid_conflict?(s, family, id, attempted, stored) do
      # The replay's claimed sample range may itself conflict. Refer to the
      # operation identity, without inventing a verified sample interval.
      span = %IntegritySpan{
        stream_id: s.cursor.stream.stream_id,
        source_epoch: s.cursor.stream.source_epoch,
        event_ids: [id],
        code: :duplicate_conflict,
        source: "writer_replay_comparison",
        context: %{
          "identity_family" => family,
          "attempted_sha256" => attempted,
          "stored_sha256" => stored || :unknown
        }
      }

      with {:ok, next} <- add_span(s, span),
           do: {:ok, %{next | terminal: :failed, terminal_reason: "duplicate_conflict"}}
    else
      {:error, :invalid_conflict_record}
    end
  end

  def apply_record(
        s,
        %{
          "schema" => "medex.journal.v4",
          "type" => "terminal",
          "status" => raw,
          "reason" => reason
        } = record,
        _
      )
      when map_size(record) == 4 do
    status = Serialization.enum!(raw, [:finished, :interrupted, :failed])

    if ContractRules.id?(reason) and (status != :finished or s.segments != []) and
         ((status == :failed and reason == "volatile_duplicate_conflict") or
            (status in [:finished, :interrupted] and
               reason not in ["duplicate_conflict", "volatile_duplicate_conflict"])),
       do: {:ok, %{s | terminal: status, terminal_reason: reason}},
       else: {:error, :invalid_terminal}
  end

  def apply_record(_, _, _), do: {:error, :unknown_record}

  defp valid_conflict?(s, family, id, attempted, stored) do
    known =
      case family do
        "frame" -> Map.get(s.frames, n(id))
        "gap" -> Map.get(s.gap_ids, id)
        _ -> :invalid
      end

    ContractRules.id?(id) and ContractRules.digest?(attempted) and
      ContractRules.digest?(stored) and known == stored and attempted != stored
  end

  defp n(v), do: Serialization.integer!(v)

  defp add_span(s, span) do
    if s.span_count < RecordingLimits.maximum().spans,
      do: {:ok, %{s | spans: [span | s.spans], span_count: s.span_count + 1}},
      else: {:error, :span_limit}
  end

  defp verify_frames(s, _seg, [], <<>>), do: {:ok, s}

  defp verify_frames(s, seg, [raw | rest], data) do
    count = n(raw["sample_count"])
    spec = s.cursor.stream
    length = count * length(spec.channels) * MedEx.SignalFormat.bytes_per_value(spec.encoding)

    with true <- is_map(raw) and map_size(raw) == 5 and length > 0 and length <= byte_size(data),
         <<bytes::binary-size(^length), tail::binary>> <- data,
         f = %SampleFrame{
           stream_id: spec.stream_id,
           source_epoch: spec.source_epoch,
           descriptor_ref: spec.descriptor_ref,
           sequence: n(raw["sequence"]),
           first_sample: n(raw["first_sample"]),
           sample_count: count,
           config_epoch: seg.config_epoch,
           payload: bytes
         },
         {:ok, cursor, _} <- StreamCursor.plan_bound(s.cursor, {:frame, f}),
         payload_sha256 = Serialization.sha256(bytes),
         fp = FrameFingerprint.from_payload_digest(f, payload_sha256),
         true <- raw["payload_sha256"] == payload_sha256 and raw["fingerprint"] == fp do
      verify_frames(
        %{s | cursor: cursor, frames: Map.put(s.frames, f.sequence, fp)},
        seg,
        rest,
        tail
      )
    else
      _ -> {:error, :invalid_frame_record}
    end
  end

  defp verify_frames(_, _, _, _), do: {:error, :chunk_length}
end
