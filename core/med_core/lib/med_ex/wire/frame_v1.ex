defmodule MedEx.Wire.FrameV1 do
  @moduledoc "MEX1 framing and binding to an already authenticated, validated descriptor."
  alias MedEx.ContractRules, as: R

  @enforce_keys [
    :stream_number,
    :source_epoch,
    :config_epoch,
    :sequence,
    :first_sample,
    :sample_count,
    :payload
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          stream_number: non_neg_integer(),
          source_epoch: non_neg_integer(),
          config_epoch: :unknown | non_neg_integer(),
          sequence: non_neg_integer(),
          first_sample: non_neg_integer(),
          sample_count: pos_integer(),
          payload: binary()
        }
  @u64 0xFFFFFFFFFFFFFFFF
  @unknown 0xFFFFFFFF
  @max_payload 65_536

  @spec encode(t()) :: {:ok, binary()} | {:error, :invalid_wire_frame}
  def encode(%__MODULE__{} = f) when map_size(f) == 8 do
    if valid?(f) do
      config = if f.config_epoch == :unknown, do: @unknown, else: f.config_epoch

      {:ok,
       <<"MEX1", 1, 0, 48::unsigned-big-16, f.stream_number::unsigned-big-32,
         f.source_epoch::unsigned-big-32, config::unsigned-big-32, f.sequence::unsigned-big-64,
         f.first_sample::unsigned-big-64, f.sample_count::unsigned-big-32,
         byte_size(f.payload)::unsigned-big-32, 0::unsigned-big-32, f.payload::binary>>}
    else
      {:error, :invalid_wire_frame}
    end
  end

  def encode(_), do: {:error, :invalid_wire_frame}

  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid_wire_frame}
  def decode(
        <<"MEX1", 1, 0, 48::unsigned-big-16, handle::unsigned-big-32, epoch::unsigned-big-32,
          config::unsigned-big-32, sequence::unsigned-big-64, first::unsigned-big-64,
          count::unsigned-big-32, size::unsigned-big-32, 0::unsigned-big-32, payload::binary>>
      )
      when size == byte_size(payload) and size <= @max_payload do
    f = %__MODULE__{
      stream_number: handle,
      source_epoch: epoch,
      config_epoch: if(config == @unknown, do: :unknown, else: config),
      sequence: sequence,
      first_sample: first,
      sample_count: count,
      payload: payload
    }

    if valid?(f), do: {:ok, f}, else: {:error, :invalid_wire_frame}
  end

  def decode(_), do: {:error, :invalid_wire_frame}

  @doc """
  Bind a decoded MEX1 frame to its authenticated numeric handle and descriptor.

  Validate the descriptor once at registration or recovery with
  `MedEx.StreamSpec.validate/1` or `MedEx.Serialization.stream_spec/1` before
  calling this function. The bounded shape guard protects the hot path; it does
  not authenticate a descriptor or recompute its canonical digest per frame.
  """
  @spec bind(term(), term(), term()) :: {:ok, MedEx.SampleFrame.t()} | {:error, atom()}
  def bind(frame, expected_number, spec) do
    cond do
      not valid?(frame) ->
        {:error, :invalid_wire_frame}

      not R.uint?(expected_number, @unknown) or frame.stream_number != expected_number ->
        {:error, :unbound_handle}

      not binding_shape?(spec) ->
        {:error, :invalid_descriptor}

      true ->
        sample = %MedEx.SampleFrame{
          stream_id: spec.stream_id,
          source_epoch: frame.source_epoch,
          descriptor_ref: spec.descriptor_ref,
          sequence: frame.sequence,
          first_sample: frame.first_sample,
          sample_count: frame.sample_count,
          config_epoch: frame.config_epoch,
          payload: frame.payload
        }

        with :ok <- MedEx.SampleFrame.validate_bound(sample, spec), do: {:ok, sample}
    end
  end

  defp binding_shape?(
         %MedEx.StreamSpec{
           acquisition_id: _,
           source_ref: _,
           boot_id: _,
           stream_id: stream_id,
           source_epoch: epoch,
           descriptor_ref: descriptor_ref,
           modality: _,
           encoding: encoding,
           channels: channels,
           sample_rate: _,
           capabilities: %{max_frame_samples: count, max_payload_bytes: bytes},
           schema_version: _,
           layout: _,
           clock: _,
           source_processing: _
         } = spec
       )
       when map_size(spec) == 16 and is_binary(stream_id) and is_binary(descriptor_ref) and
              is_integer(epoch) and epoch in 0..@unknown and
              encoding in [:s16le, :s24le, :s32le] and is_integer(count) and
              count in 1..@unknown and is_integer(bytes) and bytes in 1..@max_payload,
       do: channel_count?(channels, 0)

  defp binding_shape?(_), do: false
  defp channel_count?([], count), do: count > 0
  defp channel_count?([_ | tail], count) when count < 32, do: channel_count?(tail, count + 1)
  defp channel_count?(_, _), do: false

  defp valid?(
         %__MODULE__{
           stream_number: _,
           source_epoch: _,
           config_epoch: _,
           sequence: _,
           first_sample: _,
           sample_count: _,
           payload: _
         } = f
       )
       when map_size(f) == 8 do
    R.uint?(f.stream_number, @unknown) and R.uint?(f.source_epoch, @unknown) and
      R.config?(f.config_epoch) and
      R.uint?(f.sequence, @u64) and R.uint?(f.first_sample, @u64) and
      valid_sample_range?(f) and
      is_binary(f.payload) and byte_size(f.payload) in 1..@max_payload
  end

  defp valid?(_), do: false

  defp valid_sample_range?(f) do
    R.uint?(f.sample_count, @unknown) and f.sample_count > 0 and
      f.first_sample + f.sample_count <= @u64
  end
end
