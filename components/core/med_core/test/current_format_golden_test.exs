defmodule MedEx.CurrentFormatGoldenTest do
  use ExUnit.Case, async: true
  alias MedEx.{CanonicalJSON, Receipt, Serialization}
  alias MedEx.Format.Wav
  alias MedEx.Wire.FrameV1
  @dir Path.join(__DIR__, "fixtures/current_format")

  test "same independent pinned bytes are consumed by Elixir, Python and JavaScript" do
    manifest = File.read!(Path.join(@dir, "golden_vectors.json")) |> JSON.decode!()
    assert manifest["schema"] == "medex.current_golden.v4"

    for {file, expected} <- manifest["files"] do
      bytes = File.read!(Path.join([@dir, "golden", file]))
      assert byte_size(bytes) == expected["bytes"], file
      assert Serialization.sha256(bytes) == expected["sha256"], file
    end

    for {file, parser} <- [
          {"descriptor.mej1", &Serialization.stream_spec/1},
          {"measurement.mej1", &Serialization.measurement/1},
          {"status.mej1", &Serialization.status_event/1},
          {"gap.mej1", &Serialization.gap/1},
          {"receipt.mej1", &Receipt.parse/1}
        ] do
      bytes = File.read!(Path.join([@dir, "golden", file]))
      assert {:ok, value} = parser.(bytes)
      assert Serialization.bytes(value) == bytes
    end

    metadata = File.read!(Path.join([@dir, "golden", "canonical.mej1"]))
    assert {:ok, map} = CanonicalJSON.decode(metadata, CanonicalJSON.limits(65_536, 32_768))
    assert CanonicalJSON.encode(map) == metadata
    mex = File.read!(Path.join([@dir, "golden", "mex1-u64.bin"]))
    assert {:ok, frame} = FrameV1.decode(mex)
    assert frame.sequence == 9_007_199_254_740_993
    assert {:ok, ^mex} = FrameV1.encode(frame)
    wav = File.read!(Path.join([@dir, "golden", "odd-s24.wav"]))
    assert {:ok, header, <<0>>} = Wav.header(:s24le, 1, 250, 3)
    assert wav == header <> <<0, 1, 128, 0>>
  end

  test "v4 segment shape and bounded predecessor are a candidate-breaking host API" do
    vector = File.read!(Path.join([@dir, "golden", "worked-group-v4.json"])) |> JSON.decode!()
    assert {:ok, segment} = Serialization.segment_ref(vector["segment"])
    assert segment.payload_offset == 1888 and segment.record_offset == 1024
    assert segment.fence == "f_vec_01" and segment.chunk == 1

    assert Enum.sort(Map.keys(Map.from_struct(segment))) ==
             Enum.sort([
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
             ])

    refute Map.has_key?(vector["metadata"], "payload_offset")
    refute Map.has_key?(vector["metadata"], "record_offset")
    assert MedEx.Contract.api_revision() == 3

    for offset <- [-1, segment.record_offset + 84, 16_777_216] do
      assert {:error, :invalid_segment} =
               MedEx.SegmentRef.validate(%{segment | payload_offset: offset})
    end

    for fence <- [".", "..", "outside/path", "outside\\path", <<"bad", 0>>] do
      assert {:error, :invalid_segment} = MedEx.SegmentRef.validate(%{segment | fence: fence})
    end

    [path] = Path.wildcard(Path.join([@dir, "golden", "terminal-v4", "*.index.mej1"]))
    assert {:ok, index} = path |> File.read!() |> Serialization.stream_index()
    assert index.schema_version == 4
    old = Serialization.to_map(index) |> Map.put("schema_version", "3")
    assert {:error, :invalid_stream_index} = Serialization.stream_index(old)

    assert {:error, :invalid_predecessor} =
             Serialization.predecessor(%{"prefix" => "obsolete", "size" => "1", "receipt" => %{}})
  end

  test "decode refuses 17 containers before JSON allocation" do
    bytes = String.duplicate("[", 17) <> "null" <> String.duplicate("]", 17)

    assert {:error, :invalid_mej1} =
             CanonicalJSON.decode(bytes, CanonicalJSON.limits(268_435_456, 64_000_000))
  end
end
