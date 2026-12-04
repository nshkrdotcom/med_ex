defmodule MedEx.ValidationShapeTest do
  use ExUnit.Case, async: true
  alias MedEx.{IntegritySpan, MeasurementEvent, SampleFrame, SegmentRef, Serialization}
  alias MedEx.{StatusEvent, StreamIndex, StreamSpec}
  @fixtures Path.join(__DIR__, "fixtures/current_format/golden")

  setup do
    [path] = Path.wildcard(Path.join(@fixtures, "terminal-v4/*.index.mej1"))
    {:ok, index} = path |> File.read!() |> Serialization.stream_index()
    {:ok, measurement} = read("measurement.mej1", &Serialization.measurement/1)
    {:ok, status} = read("status.mej1", &Serialization.status_event/1)
    segment = hd(index.segments)

    frame = %SampleFrame{
      stream_id: index.stream.stream_id,
      source_epoch: index.stream.source_epoch,
      descriptor_ref: index.stream.descriptor_ref,
      sequence: segment.first_sequence,
      first_sample: segment.first_sample,
      sample_count: segment.end_sample - segment.first_sample,
      config_epoch: segment.config_epoch,
      payload:
        Path.join([@fixtures, "terminal-v4", "00000001.mec4"])
        |> File.read!()
        |> binary_part(segment.payload_offset, segment.byte_size)
    }

    %{index: index, frame: frame, measurement: measurement, status: status}
  end

  test "public validators reject missing or substituted fields in typed maps", values do
    %{index: index, frame: frame, measurement: measurement, status: status} = values

    for {value, validate, reason} <- [
          {index.stream, &StreamSpec.validate/1, :invalid_descriptor},
          {frame, &SampleFrame.validate(&1, index.stream), :invalid_frame},
          {hd(index.segments), &SegmentRef.validate/1, :invalid_segment},
          {hd(index.spans), &IntegritySpan.validate/1, :invalid_integrity_span},
          {measurement, &MeasurementEvent.validate/1, :invalid_measurement},
          {status, &StatusEvent.validate/1, :invalid_status},
          {index, &StreamIndex.validate/1, :invalid_stream_index}
        ] do
      assert :ok = validate.(value)
      assert {:error, ^reason} = validate.(Map.from_struct(value))
      assert {:error, ^reason} = validate.(Map.put(value, :unexpected, nil))

      for key <- Map.keys(Map.from_struct(value)) do
        missing = Map.delete(value, key)
        substituted = Map.put(missing, :unexpected, nil)
        assert map_size(substituted) == map_size(value)
        assert {:error, ^reason} = validate.(missing)
        assert {:error, ^reason} = validate.(substituted)
      end
    end
  end

  test "complete typed values retain their established validation errors", values do
    %{index: index, frame: frame, measurement: measurement, status: status} = values
    stream = index.stream
    segment = hd(index.segments)
    span = hd(index.spans)

    assert {:error, :descriptor_digest} =
             StreamSpec.validate(%{stream | descriptor_ref: String.duplicate("0", 64)})

    assert {:error, :stride_mismatch} = SampleFrame.validate(%{frame | payload: <<>>}, stream)
    assert {:error, :invalid_segment} = SegmentRef.validate(%{segment | byte_size: 0})
    assert {:error, :invalid_integrity_span} = IntegritySpan.validate(%{span | code: :invalid})

    assert {:error, :invalid_measurement} =
             MeasurementEvent.validate(%{measurement | metrics: %{}})

    assert {:error, :invalid_status} = StatusEvent.validate(%{status | sequence: -1})
    assert {:error, :invalid_stream_index} = StreamIndex.validate(%{index | terminal: :invalid})
  end

  test "index validation refuses malformed nested values without raising", %{index: index} do
    stream = index.stream |> Map.delete(:channels) |> Map.put(:unexpected, nil)
    segment = hd(index.segments) |> Map.delete(:byte_size) |> Map.put(:unexpected, nil)
    span = hd(index.spans) |> Map.delete(:code) |> Map.put(:unexpected, nil)
    assert {:error, :invalid_descriptor} = StreamIndex.validate(%{index | stream: stream})
    assert {:error, :invalid_stream_index} = StreamIndex.validate(%{index | segments: [segment]})
    assert {:error, :invalid_stream_index} = StreamIndex.validate(%{index | spans: [span]})
  end

  defp read(relative, parse), do: @fixtures |> Path.join(relative) |> File.read!() |> parse.()
end
