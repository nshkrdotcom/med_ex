defmodule MedEx.SignalFormat do
  @moduledoc """
  Pure waveform format projection without recording identity, clocks or storage.
  It shares the descriptor's exact native sample rules. A format is not a
  descriptor and neither authenticates a source nor serializes recorded evidence.
  """
  alias MedEx.ContractRules, as: R
  alias MedEx.StreamSpec

  @keys [:modality, :layout, :encoding, :sample_rate, :channels]
  @max_channels 32
  @type t :: %{
          modality: String.t(),
          layout: :interleaved,
          encoding: :s16le | :s24le | :s32le,
          sample_rate: {pos_integer(), pos_integer()},
          channels: [map()]
        }

  @spec validate(term()) :: :ok | {:error, atom()}
  def validate(
        %{modality: modality, layout: layout, encoding: _, sample_rate: _, channels: _} = f
      )
      when map_size(f) == 5 do
    cond do
      layout != :interleaved -> {:error, :unsupported_descriptor}
      not valid_modality?(modality) -> {:error, :invalid_modality}
      true -> validate_samples(f)
    end
  end

  def validate(_), do: {:error, :invalid_format}

  @doc "Project only a valid recording descriptor; no new identity is created."
  @spec from_stream(term()) :: {:ok, t()} | {:error, atom()}
  def from_stream(%StreamSpec{} = stream) do
    with :ok <- StreamSpec.validate(stream), do: {:ok, Map.take(stream, @keys)}
  rescue
    _ in [KeyError, BadMapError, ArgumentError, FunctionClauseError] ->
      {:error, :invalid_descriptor}
  end

  def from_stream(_), do: {:error, :invalid_descriptor}

  @spec bytes_per_value(term()) :: 2 | 3 | 4 | {:error, :unsupported_encoding}
  def bytes_per_value(:s16le), do: 2
  def bytes_per_value(:s24le), do: 3
  def bytes_per_value(:s32le), do: 4
  def bytes_per_value(_), do: {:error, :unsupported_encoding}

  @doc false
  def valid_sample_shape?(encoding, channels),
    do: is_integer(bytes_per_value(encoding)) and bounded_channels?(channels, 0)

  @doc false
  def validate_samples(%{encoding: encoding, sample_rate: rate, channels: channels}) do
    cond do
      not is_integer(bytes_per_value(encoding)) -> {:error, :unsupported_encoding}
      not R.rational?(rate) -> {:error, :invalid_sample_rate}
      not channels?(channels) -> {:error, :invalid_channels}
      true -> :ok
    end
  end

  @doc false
  def valid_modality?(value),
    do: R.id?(value) and Regex.match?(~r/\A[a-z][a-z0-9_.-]*:[a-z][a-z0-9_.-]*\z/, value)

  defp bounded_channels?([], count), do: count > 0

  defp bounded_channels?([_ | tail], count) when count < @max_channels,
    do: bounded_channels?(tail, count + 1)

  defp bounded_channels?(_, _), do: false

  defp channels?(xs) do
    R.list?(xs, @max_channels, &channel?/1) and xs != [] and
      length(Enum.uniq_by(xs, & &1.id)) == length(xs)
  end

  defp channel?(%{id: id, label: label, unit: unit, calibration: calibration} = m)
       when map_size(m) == 4 do
    R.id?(id) and R.id?(label) and (unit == :unknown or (unit != "unknown" and R.id?(unit))) and
      calibration?(calibration, unit)
  end

  defp channel?(_), do: false
  defp calibration?(:unknown, _unit), do: true

  defp calibration?(%{zero: z, scale_num: n, scale_den: d, reference: ref} = m, unit)
       when map_size(m) == 4 do
    unit != "unknown" and R.id?(unit) and R.signed?(z) and R.signed?(n) and n != 0 and
      R.uint?(d, 0xFFFFFFFFFFFFFFFF) and d > 0 and R.id?(ref)
  end

  defp calibration?(_, _), do: false
end
