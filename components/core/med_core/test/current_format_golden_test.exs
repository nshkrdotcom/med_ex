defmodule MedEx.CurrentFormatGoldenTest do
  use ExUnit.Case, async: true
  alias MedEx.{CanonicalJSON, Receipt, Serialization}
  alias MedEx.Format.Wav
  alias MedEx.Wire.FrameV1
  @dir Path.join(__DIR__, "fixtures/current_format")

  test "same independent pinned bytes are consumed by Elixir, Python and JavaScript" do
    manifest = File.read!(Path.join(@dir, "golden_vectors.json")) |> JSON.decode!()
    assert manifest["schema"] == "medex.current_golden.v3"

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
    assert {:ok, map} = CanonicalJSON.decode(metadata)
    assert CanonicalJSON.encode(map) == metadata
    mex = File.read!(Path.join([@dir, "golden", "mex1-u64.bin"]))
    assert {:ok, frame} = FrameV1.decode(mex)
    assert frame.sequence == 9_007_199_254_740_993
    assert {:ok, ^mex} = FrameV1.encode(frame)
    wav = File.read!(Path.join([@dir, "golden", "odd-s24.wav"]))
    assert {:ok, header, <<0>>} = Wav.header(:s24le, 1, 250, 3)
    assert wav == header <> <<0, 1, 128, 0>>
  end

  test "decode refuses 17 containers before JSON allocation" do
    bytes = String.duplicate("[", 17) <> "null" <> String.duplicate("]", 17)
    assert {:error, :invalid_mej1} = CanonicalJSON.decode(bytes)
  end
end
