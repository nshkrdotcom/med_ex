defmodule MedEx.SegmentRef do
  @moduledoc "A verified native-byte range in one revision-4 chunk, under an exact attempt fence."
  alias MedEx.ContractRules, as: R

  @enforce_keys [
    :fence,
    :chunk,
    :record_offset,
    :payload_offset,
    :byte_size,
    :sha256,
    :first_sample,
    :end_sample,
    :first_sequence,
    :next_sequence,
    :descriptor_ref,
    :config_epoch
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          fence: String.t(),
          chunk: pos_integer(),
          record_offset: non_neg_integer(),
          payload_offset: non_neg_integer(),
          byte_size: pos_integer(),
          sha256: String.t(),
          first_sample: non_neg_integer(),
          end_sample: pos_integer(),
          first_sequence: non_neg_integer(),
          next_sequence: pos_integer(),
          descriptor_ref: String.t(),
          config_epoch: :unknown | non_neg_integer()
        }
  @field_count length(@enforce_keys) + 1
  @chunk_max 16_777_216

  def validate(%__MODULE__{} = s) when map_size(s) == @field_count do
    valid =
      Enum.all?(@enforce_keys, &Map.has_key?(s, &1)) and valid_range?(s) and
        valid_chunk?(s.fence, s.chunk) and
        R.digest?(s.sha256) and R.digest?(s.descriptor_ref) and
        R.config?(s.config_epoch) and valid_offsets?(s)

    if valid, do: :ok, else: {:error, :invalid_segment}
  end

  def validate(_), do: {:error, :invalid_segment}

  defp valid_chunk?(fence, chunk),
    do: R.path_id?(fence) and R.uint?(chunk, 99_999_999) and chunk > 0

  defp valid_offsets?(s) do
    R.uint?(s.record_offset, @chunk_max) and R.uint?(s.payload_offset, @chunk_max) and
      s.payload_offset > s.record_offset + 84 and
      s.payload_offset <= s.record_offset + 84 + MedEx.RecordingLimits.max_record_bytes() and
      R.uint?(s.byte_size, 262_144) and s.byte_size > 0 and
      s.payload_offset + s.byte_size + 32 <= @chunk_max
  end

  defp valid_range?(s) do
    Enum.all?(
      [s.first_sample, s.end_sample, s.first_sequence, s.next_sequence],
      &R.uint?(&1, 0xFFFFFFFFFFFFFFFF)
    ) and
      s.first_sample < s.end_sample and s.first_sequence < s.next_sequence and
      s.next_sequence - s.first_sequence <= 64 and
      s.next_sequence - s.first_sequence <= s.end_sample - s.first_sample
  end
end
