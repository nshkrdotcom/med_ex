defmodule MedEx.SignalFormatTest do
  use ExUnit.Case, async: true
  alias MedEx.{Serialization, SignalFormat, StreamSpec}

  defp format do
    %{
      modality: "research:pressure",
      layout: :interleaved,
      encoding: :s24le,
      sample_rate: {250, 1},
      channels: [%{id: "p", label: "Pressure", unit: :unknown, calibration: :unknown}]
    }
  end

  defp descriptor do
    path = Path.join(__DIR__, "fixtures/current_format/golden/descriptor.mej1")
    {:ok, spec} = Serialization.stream_spec(File.read!(path))
    spec
  end

  test "format-only use needs no identity and preserves supported widths" do
    assert :ok = SignalFormat.validate(format())

    for {encoding, width} <- [s16le: 2, s24le: 3, s32le: 4] do
      assert SignalFormat.bytes_per_value(encoding) == width
      assert :ok = SignalFormat.validate(%{format() | encoding: encoding})
    end

    assert {:error, :unsupported_encoding} = SignalFormat.bytes_per_value(:float32)
  end

  test "exact ordinary map shape and ordered error precedence" do
    f = format()

    for bad <- [nil, [], %{}, descriptor(), Map.put(f, :extra, nil)] do
      assert {:error, :invalid_format} = SignalFormat.validate(bad)
    end

    for key <- Map.keys(f) do
      assert {:error, :invalid_format} = SignalFormat.validate(Map.delete(f, key))
    end

    assert {:error, :unsupported_descriptor} =
             SignalFormat.validate(%{f | layout: :planar, modality: nil, encoding: :invalid})

    assert {:error, :invalid_modality} =
             SignalFormat.validate(%{f | modality: "not namespaced", encoding: :invalid})

    assert {:error, :unsupported_encoding} =
             SignalFormat.validate(%{f | encoding: :invalid, sample_rate: {0, 0}, channels: []})

    assert {:error, :invalid_sample_rate} =
             SignalFormat.validate(%{f | sample_rate: {0, 0}, channels: []})

    assert {:error, :invalid_channels} = SignalFormat.validate(%{f | channels: []})
  end

  test "channel uniqueness, exact calibration, rational bounds and malformed lists" do
    f = format()
    channel = hd(f.channels)

    for channels <- [[channel, channel], [channel | :bad], List.duplicate(channel, 33), nil] do
      assert {:error, :invalid_channels} = SignalFormat.validate(%{f | channels: channels})
    end

    for invalid <- [
          Map.put(channel, :extra, true),
          %{channel | unit: "unknown"},
          %{channel | calibration: %{zero: 0, scale_num: 1, scale_den: 0, reference: "r"}}
        ] do
      assert {:error, :invalid_channels} = SignalFormat.validate(%{f | channels: [invalid]})
    end

    calibrated = %{
      channel
      | unit: "uV",
        calibration: %{zero: -4, scale_num: -3, scale_den: 2, reference: "bench"}
    }

    assert :ok = SignalFormat.validate(%{f | channels: [calibrated]})

    assert {:error, :invalid_channels} =
             SignalFormat.validate(%{f | channels: [%{calibrated | unit: :unknown}]})

    for rate <- [{0, 1}, {1, 0}, {-1, 1}, {1, 1.0}, {0x10000000000000000, 1}] do
      assert {:error, :invalid_sample_rate} = SignalFormat.validate(%{f | sample_rate: rate})
    end

    :rand.seed(:exsss, {2, 3, 4})

    for _ <- 1..100 do
      rate = {:rand.uniform(65_535), :rand.uniform(65_535)}
      assert :ok = SignalFormat.validate(%{f | sample_rate: rate})
    end
  end

  test "projection preserves independently pinned descriptor bytes and errors" do
    spec = descriptor()

    assert spec.descriptor_ref ==
             "a1fa4247e22ed2cb4fcb20344f65ffd9ce01ab8a119ccb3985c64d28070e0957"

    assert {:ok, projection} = SignalFormat.from_stream(spec)
    assert projection == Map.take(spec, [:modality, :layout, :encoding, :sample_rate, :channels])
    assert :ok = SignalFormat.validate(projection)
    assert Serialization.descriptor_ref(spec) == spec.descriptor_ref

    for {bad, reason} <- [
          {%{spec | layout: :planar, stream_id: nil}, :unsupported_descriptor},
          {%{spec | stream_id: nil, source_epoch: -1, modality: nil}, :invalid_identity},
          {%{spec | source_epoch: -1, modality: nil, encoding: :invalid}, :invalid_revision},
          {%{spec | modality: nil, encoding: :invalid}, :invalid_modality},
          {%{spec | encoding: :invalid, sample_rate: {0, 0}}, :unsupported_encoding},
          {%{spec | sample_rate: {0, 0}, channels: []}, :invalid_sample_rate},
          {%{spec | channels: [], capabilities: nil}, :invalid_channels},
          {%{spec | capabilities: nil, clock: nil}, :invalid_capabilities},
          {%{spec | clock: nil, source_processing: nil}, :invalid_clock},
          {%{spec | source_processing: nil}, :invalid_processing}
        ] do
      assert {:error, ^reason} = StreamSpec.validate(bad)
      assert {:error, ^reason} = SignalFormat.from_stream(bad)
    end

    assert {:error, :invalid_descriptor} = SignalFormat.from_stream(format())
    forged = spec |> Map.delete(:channels) |> Map.put(:extra, [])
    assert {:error, :invalid_descriptor} = SignalFormat.from_stream(forged)
  end
end
