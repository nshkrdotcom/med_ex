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
      prefixes: %{},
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

  def chunk_record(frames) do
    first = hd(frames)
    last = List.last(frames)
    bytes = Enum.map(frames, & &1.payload) |> IO.iodata_to_binary()
    sha = Serialization.sha256(bytes)

    segment = %SegmentRef{
      key: sha <> ".pcm",
      sha256: sha,
      byte_size: byte_size(bytes),
      first_sample: first.first_sample,
      end_sample: last.first_sample + last.sample_count,
      first_sequence: first.sequence,
      next_sequence: last.sequence + 1,
      descriptor_ref: first.descriptor_ref,
      config_epoch: first.config_epoch
    }

    metadata = Enum.map(frames, &frame_metadata/1)
    {Serialization.to_map(%{type: "chunk", segment: segment, frames: metadata}), bytes, segment}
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

  def stage_gap(gap),
    do: %{
      empty_group()
      | kind: :gap,
        gap: gap,
        count: 1,
        encoded_bytes: byte_size(Serialization.bytes(%{type: "gap", gap: gap}))
    }

  defp segment(group, hash) do
    %SegmentRef{
      key: hash <> ".pcm",
      sha256: hash,
      byte_size: group.bytes,
      first_sample: group.first.first_sample,
      end_sample: group.last.first_sample + group.last.sample_count,
      first_sequence: group.first.sequence,
      next_sequence: group.last.sequence + 1,
      descriptor_ref: group.first.descriptor_ref,
      config_epoch: group.first.config_epoch
    }
  end

  # Only the fixed-size segment map is re-encoded while staging. Prior metadata
  # and native bytes are never concatenated, hashed or re-serialized here.
  defp chunk_body_size(group) do
    byte_size(
      Serialization.bytes(%{
        type: "chunk",
        segment: segment(group, String.duplicate("0", 64)),
        frames: []
      })
    ) +
      group.metadata_bytes
  end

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
      segment(group, String.duplicate("f", 64))
      |> Map.put(:end_sample, maximum)
      |> Map.put(:next_sequence, maximum)
      |> Map.put(:byte_size, 262_144)

    byte_size(Serialization.bytes(%{type: "chunk", segment: fixed, frames: []})) +
      group.metadata_bytes + 1 + byte_size(Serialization.bytes(metadata))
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
    seg = segment(group, Serialization.sha256(bytes))

    record =
      Serialization.to_map(%{type: "chunk", segment: seg, frames: Enum.reverse(group.metadata)})

    if byte_size(Serialization.bytes(record)) == group.encoded_bytes and
         group.encoded_bytes <= RecordingLimits.max_record_bytes(),
       do: {:ok, record, bytes, seg},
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
    seg = segment(group, String.duplicate("f", 64))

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

  def index_growth(%{"type" => "chunk", "segment" => raw}, stream) do
    {:ok, seg} = Serialization.segment_ref(raw)

    byte_size(Serialization.bytes(raw)) + 1 +
      unknown_span_bytes(seg, stream.stream_id, stream.source_epoch)
  end

  def index_growth(%{"type" => "gap", "gap" => gap}, _),
    do: byte_size(Serialization.bytes(gap)) + byte_size(Serialization.bytes(gap["span"])) + 2

  def index_growth(%{"type" => "identity"} = header, _),
    do: byte_size(Serialization.bytes(header)) + 4096

  def index_growth(%{"type" => "terminal"} = record, _),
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

  def apply_record(s, %{"type" => "chunk", "segment" => raw, "frames" => frames} = record, read)
      when map_size(record) == 3 and is_list(frames) and length(frames) in 1..64 do
    with {:ok, seg} <- Serialization.segment_ref(raw),
         true <- seg.key == seg.sha256 <> ".pcm",
         true <-
           seg.descriptor_ref == s.cursor.stream.descriptor_ref and
             seg.first_sample == s.cursor.next_sample and
             seg.first_sequence == s.cursor.next_sequence,
         true <-
           map_size(s.frames) + length(frames) <= RecordingLimits.maximum().frames and
             s.byte_total + seg.byte_size <= RecordingLimits.maximum().artifact_bytes,
         {:ok, bytes} <- read.(seg),
         {:ok, next} <- verify_frames(s, seg, frames, bytes),
         true <-
           {seg.end_sample, seg.next_sequence} ==
             {next.cursor.next_sample, next.cursor.next_sequence} do
      next = %{next | segments: [seg | next.segments], byte_total: s.byte_total + seg.byte_size}

      if seg.config_epoch == :unknown do
        span = %IntegritySpan{
          stream_id: s.cursor.stream.stream_id,
          source_epoch: s.cursor.stream.source_epoch,
          code: :configuration_unknown,
          source: "frame_header",
          first_sample: seg.first_sample,
          end_sample: seg.end_sample
        }

        add_span(next, span)
      else
        {:ok, next}
      end
    else
      false -> {:error, :invalid_chunk}
      error -> error
    end
  end

  def apply_record(s, %{"type" => "gap", "gap" => raw} = record, _read)
      when map_size(record) == 2 do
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
      when map_size(record) == 4 and map_size(conflict) == 4 do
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

  def apply_record(s, %{"type" => "terminal", "status" => raw, "reason" => reason} = record, _)
      when map_size(record) == 3 do
    status = Serialization.enum!(raw, [:finished, :interrupted, :failed])

    if ContractRules.id?(reason) and (status != :finished or s.segments != []) and
         (status != :failed or reason == "volatile_duplicate_conflict"),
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

    ContractRules.id?(id) and ContractRules.digest?(attempted) and ContractRules.digest?(stored) and
      known == stored and
      attempted != stored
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
