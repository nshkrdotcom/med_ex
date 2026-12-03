defmodule MedEx.StatusEvent do
  @moduledoc "Technical observation. A source alarm ID or a sequence number does not establish a waveform boundary."
  alias MedEx.ContractRules, as: R

  @enforce_keys ~w(event_id acquisition_id source_ref boot_id stream_id source_epoch descriptor_ref sequence code observed_interval)a
  @defaults [
    schema_version: 1,
    source_alarm_id: nil,
    state: :unknown,
    acknowledgement: :unknown
  ]
  @fields @enforce_keys ++ Keyword.keys(@defaults)
  defstruct @enforce_keys ++ @defaults

  @type t :: %__MODULE__{
          schema_version: 1,
          event_id: binary(),
          acquisition_id: binary(),
          source_ref: binary(),
          boot_id: binary(),
          stream_id: binary(),
          source_epoch: non_neg_integer(),
          descriptor_ref: binary(),
          sequence: non_neg_integer(),
          code: binary(),
          observed_interval:
            :unknown | %{clock_id: binary(), earliest: integer(), latest: integer()},
          source_alarm_id: binary() | nil,
          state: :unknown | boolean() | integer() | binary(),
          acknowledgement: :unknown | boolean() | integer() | binary()
        }

  @field_count length(@fields) + 1
  def validate(%__MODULE__{} = e) when map_size(e) == @field_count do
    valid =
      Enum.all?(@fields, &Map.has_key?(e, &1)) and valid_identity?(e) and valid_observation?(e)

    if valid, do: :ok, else: {:error, :invalid_status}
  end

  def validate(_), do: {:error, :invalid_status}

  defp valid_identity?(e) do
    e.schema_version == 1 and
      Enum.all?(
        [e.event_id, e.acquisition_id, e.source_ref, e.boot_id, e.stream_id, e.code],
        &R.id?/1
      )
  end

  defp valid_observation?(e) do
    R.digest?(e.descriptor_ref) and R.uint?(e.source_epoch, 0xFFFFFFFF) and
      R.uint?(e.sequence, 0xFFFFFFFFFFFFFFFF) and interval?(e.observed_interval) and
      (is_nil(e.source_alarm_id) or R.id?(e.source_alarm_id)) and R.scalar?(e.state) and
      R.scalar?(e.acknowledgement)
  end

  defp interval?(:unknown), do: true

  defp interval?(%{clock_id: id, earliest: a, latest: b} = interval),
    do: map_size(interval) == 3 and R.id?(id) and R.signed?(a) and R.signed?(b) and a <= b

  defp interval?(_), do: false
end
