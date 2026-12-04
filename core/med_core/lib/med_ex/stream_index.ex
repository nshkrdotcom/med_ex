defmodule MedEx.StreamIndex do
  @moduledoc """
  Technical index shape. Storage separately verifies chunk ranges and journal authority.
  """
  alias MedEx.{ContractRules, IntegritySpan, SegmentRef, StreamSpec}

  @enforce_keys [
    :stream,
    :segments,
    :spans,
    :terminal,
    :journal_generation,
    :journal_digest,
    :fence
  ]
  @defaults [
    schema_version: 4,
    journal_id: nil,
    terminal_reason: nil,
    next_sequence: 0,
    next_sample: 0,
    predecessor: nil,
    gaps: []
  ]
  @fields @enforce_keys ++ Keyword.keys(@defaults)
  defstruct @enforce_keys ++ @defaults

  @type t :: %__MODULE__{
          schema_version: 4,
          stream: MedEx.StreamSpec.t(),
          segments: [MedEx.SegmentRef.t()],
          spans: [MedEx.IntegritySpan.t()],
          gaps: [map()],
          terminal: :finished | :interrupted | :failed,
          terminal_reason: String.t(),
          journal_generation: non_neg_integer(),
          journal_digest: String.t(),
          journal_id: String.t(),
          fence: String.t(),
          next_sequence: non_neg_integer(),
          next_sample: non_neg_integer(),
          predecessor:
            nil
            | %{
                fence: String.t(),
                journal_id: String.t(),
                chunk: pos_integer(),
                end_offset: non_neg_integer(),
                receipt: MedEx.Receipt.t()
              }
        }
  @field_count length(@fields) + 1
  def validate(%__MODULE__{} = i) when map_size(i) == @field_count do
    with true <- Enum.all?(@fields, &Map.has_key?(i, &1)),
         :ok <- StreamSpec.validate(i.stream) do
      valid =
        valid_header?(i) and predecessor?(i) and matching_records?(i) and
          coverage?(i.segments, i.spans) and
          journal_coverage?(i)

      if valid, do: :ok, else: {:error, :invalid_stream_index}
    else
      false -> {:error, :invalid_stream_index}
      error -> error
    end
  end

  def validate(_), do: {:error, :invalid_stream_index}

  defp valid_header?(i) do
    i.schema_version == 4 and i.terminal in [:finished, :interrupted, :failed] and
      (i.terminal != :finished or i.segments != []) and
      terminal_disposition?(i) and ContractRules.path_id?(i.fence) and
      ContractRules.uint?(i.journal_generation, MedEx.RecordingLimits.maximum().generations) and
      i.journal_generation > 0 and
      ContractRules.digest?(i.journal_digest)
  end

  defp terminal_disposition?(%{terminal: :failed, terminal_reason: reason}),
    do: reason in ["duplicate_conflict", "volatile_duplicate_conflict"]

  defp terminal_disposition?(%{terminal_reason: reason}),
    do: reason not in ["duplicate_conflict", "volatile_duplicate_conflict"]

  defp matching_records?(i) do
    ContractRules.list?(
      i.segments,
      MedEx.RecordingLimits.maximum().generations,
      &(SegmentRef.validate(&1) == :ok)
    ) and
      ContractRules.list?(
        i.spans,
        MedEx.RecordingLimits.maximum().spans,
        &(IntegritySpan.validate(&1) == :ok)
      ) and
      Enum.all?(
        i.spans,
        &(&1.stream_id == i.stream.stream_id and &1.source_epoch == i.stream.source_epoch)
      ) and
      Enum.all?(i.segments, &segment_matches?(&1, i.stream)) and
      Enum.sum(Enum.map(i.segments, & &1.byte_size)) <=
        MedEx.RecordingLimits.maximum().artifact_bytes and
      Enum.sum(Enum.map(i.segments, &(&1.next_sequence - &1.first_sequence))) <=
        MedEx.RecordingLimits.maximum().frames
  end

  defp journal_coverage?(i) do
    with true <- ContractRules.id?(i.journal_id) and ContractRules.id?(i.terminal_reason),
         true <-
           ContractRules.list?(
             i.gaps,
             MedEx.RecordingLimits.maximum().spans,
             &ContractRules.gap?/1
           ),
         true <- Enum.map(i.gaps, & &1.span) == Enum.filter(i.spans, &(&1.code == :source_gap)),
         true <- Enum.uniq_by(i.gaps, & &1.id) == i.gaps do
      journal_ranges_cover?(i)
    else
      _ -> false
    end
  end

  defp journal_ranges_cover?(i) do
    chunks =
      Enum.map(
        i.segments,
        &{&1.first_sample, &1.first_sequence, &1.end_sample, &1.next_sequence}
      )

    missing =
      Enum.map(
        i.gaps,
        &{&1.span.first_sample, &1.first_sequence, &1.span.end_sample, &1.next_sequence}
      )

    Enum.reduce_while(Enum.sort(chunks ++ missing), {0, 0}, fn {a, q, b, r}, current ->
      if current == {a, q}, do: {:cont, {b, r}}, else: {:halt, :invalid}
    end) == {i.next_sample, i.next_sequence}
  end

  defp predecessor?(%{predecessor: nil}), do: true

  defp predecessor?(%{predecessor: predecessor} = i) when is_map(predecessor) do
    case MedEx.Serialization.predecessor(MedEx.Serialization.to_map(predecessor)) do
      {:ok, %{receipt: receipt} = parsed} ->
        parsed == predecessor and receipt.fence != i.fence and
          receipt.journal_id != i.journal_id and
          {receipt.stream_id, receipt.source_epoch, receipt.descriptor_ref} ==
            {i.stream.stream_id, i.stream.source_epoch, i.stream.descriptor_ref} and
          receipt.durable_sequence <= i.next_sequence and receipt.durable_sample <= i.next_sample

      _ ->
        false
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, KeyError, BadMapError, Protocol.UndefinedError] ->
      false
  end

  defp predecessor?(_), do: false

  defp segment_matches?(s, stream) do
    sample_count = s.end_sample - s.first_sample
    frame_count = s.next_sequence - s.first_sequence

    s.descriptor_ref == stream.descriptor_ref and
      sample_count <= frame_count * stream.capabilities.max_frame_samples and
      s.byte_size ==
        sample_count * length(stream.channels) *
          MedEx.SignalFormat.bytes_per_value(stream.encoding)
  end

  defp coverage?(segments, spans) do
    gaps = Enum.filter(spans, &(&1.code == :source_gap))

    ranges =
      Enum.map(segments, &{&1.first_sample, &1.end_sample}) ++
        Enum.map(gaps, &{&1.first_sample, &1.end_sample})

    covered =
      Enum.reduce_while(Enum.sort(ranges), 0, fn {first, last}, expected ->
        if first == expected, do: {:cont, last}, else: {:halt, false}
      end) != false

    sequenced =
      Enum.reduce_while(segments, {0, 0}, fn s, {sample, sequence} ->
        valid =
          s.first_sample >= sample and s.first_sequence >= sequence and
            (s.first_sample > sample or s.first_sequence == sequence)

        if valid, do: {:cont, {s.end_sample, s.next_sequence}}, else: {:halt, false}
      end) != false

    covered and sequenced
  end
end
