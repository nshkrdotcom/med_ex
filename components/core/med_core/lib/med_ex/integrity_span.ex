defmodule MedEx.IntegritySpan do
  @moduledoc "A source fact over a half-open sample range OR a nonempty set of event IDs."
  alias MedEx.ContractRules, as: R
  @enforce_keys [:stream_id, :source_epoch, :code, :source]
  @defaults [first_sample: nil, end_sample: nil, event_ids: [], record_refs: [], context: %{}]
  @fields @enforce_keys ++ Keyword.keys(@defaults)
  defstruct @enforce_keys ++ @defaults

  @type t :: %__MODULE__{
          stream_id: String.t(),
          source_epoch: non_neg_integer(),
          code: atom(),
          source: String.t(),
          first_sample: non_neg_integer() | nil,
          end_sample: non_neg_integer() | nil,
          event_ids: [String.t()],
          record_refs: [String.t()],
          context: map()
        }
  @field_count length(@fields) + 1
  def validate(%__MODULE__{} = s) when map_size(s) == @field_count do
    valid = Enum.all?(@fields, &Map.has_key?(s, &1)) and valid_subject?(s) and valid_metadata?(s)

    if valid, do: :ok, else: {:error, :invalid_integrity_span}
  end

  def validate(_), do: {:error, :invalid_integrity_span}

  defp valid_subject?(s) do
    R.id?(s.stream_id) and R.uint?(s.source_epoch, 0xFFFFFFFF) and R.id?(s.source) and
      s.code in [
        :source_gap,
        :clock_unavailable,
        :configuration_unknown,
        :device_status_invalid,
        :source_processing_unverified,
        :duplicate_conflict
      ] and range?(s)
  end

  defp valid_metadata?(s) do
    R.list?(s.record_refs, 64, &R.id?/1) and is_map(s.context) and map_size(s.context) <= 32 and
      Enum.all?(s.context, fn {k, v} -> R.key?(k) and R.scalar?(v) end)
  end

  defp range?(%{first_sample: nil, end_sample: nil, event_ids: ids}),
    do: ids != [] and R.list?(ids, 256, &R.id?/1)

  defp range?(%{first_sample: first, end_sample: last, event_ids: []}) do
    R.uint?(first, 0xFFFFFFFFFFFFFFFF) and R.uint?(last, 0xFFFFFFFFFFFFFFFF) and first < last
  end

  defp range?(_), do: false
end
