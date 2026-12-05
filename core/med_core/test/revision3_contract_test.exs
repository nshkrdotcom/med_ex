defmodule MedEx.Revision3ContractTest do
  use ExUnit.Case, async: true
  alias MedEx.{CheckpointSchedule, Receipt, Serialization, Staged, StreamSpec}

  test "staging cannot be serialized as a durable receipt" do
    staged = %Staged{
      accepted_sequence: 1,
      accepted_sample: 2,
      pending_operations: 1,
      pending_bytes: 4,
      pending_encoded_bytes: 500,
      pressure?: false,
      oldest_pending_mono: 10,
      classification: :fresh
    }

    assert {:error, :invalid_receipt} = Receipt.parse(staged)
    assert_raise ArgumentError, fn -> Serialization.bytes(staged) end
  end

  test "schedule keeps the oldest deadline and fences stale timer generations" do
    {:ok, initial} = CheckpointSchedule.new(250)
    pending = %{pending_operations: 1, oldest_pending_mono: 100, pressure?: false}
    assert {{:at, 350, token}, first} = CheckpointSchedule.plan(initial, pending, 110, false)
    assert {{:at, 350, ^token}, ^first} = CheckpointSchedule.plan(first, pending, 349, false)
    assert {:due, ^first} = CheckpointSchedule.plan(first, pending, 349, true)
    assert {:due, ^first} = CheckpointSchedule.plan(first, pending, 350, false)
    assert {:idle, empty} = CheckpointSchedule.plan(first, %{pending_operations: 0}, 360, false)
    refute CheckpointSchedule.matches?(empty, token)

    assert {{:at, 650, next}, second} =
             CheckpointSchedule.plan(empty, %{pending | oldest_pending_mono: 400}, 400, false)

    assert next > token
    refute CheckpointSchedule.matches?(second, token)
  end

  test "uint64 scalar rejects noncanonical or overflowing input" do
    assert {:ok, 0} = Serialization.parse_uint64("0")
    assert {:ok, 18_446_744_073_709_551_615} = Serialization.parse_uint64("18446744073709551615")

    for value <- ["01", "+1", "-0", "18446744073709551616", 1] do
      assert {:error, :invalid_uint64} = Serialization.parse_uint64(value)
    end
  end

  test "malformed native object identity is a validation error" do
    segment = %MedEx.SegmentRef{
      fence: "lease-1",
      chunk: 1,
      record_offset: 1024,
      payload_offset: 1888,
      sha256: nil,
      descriptor_ref: String.duplicate("a", 64),
      byte_size: 2,
      first_sample: 0,
      end_sample: 1,
      first_sequence: 0,
      next_sequence: 1,
      config_epoch: :unknown
    }

    assert {:error, :invalid_segment} = MedEx.SegmentRef.validate(segment)
  end

  test "encoded container entry budget is rejected before JSON allocation" do
    oversized = "[" <> Enum.map_join(1..100_001, ",", fn _ -> "null" end) <> "]"

    assert {:error, :invalid_mej1} =
             MedEx.CanonicalJSON.decode(oversized, MedEx.CanonicalJSON.limits(1_000_000, 200_000))
  end

  test "descriptor constructor binds exact semantic identity" do
    fields = %{
      acquisition_id: "unknown",
      source_ref: "source",
      boot_id: "boot",
      stream_id: "ecg",
      source_epoch: 0,
      modality: "vendor:ecg",
      encoding: :s16le,
      sample_rate: {500, 2},
      channels: [%{id: "a", label: "unknown", unit: :unknown, calibration: :unknown}],
      capabilities: %{
        encodings: [:s16le],
        max_frame_samples: 25,
        max_payload_bytes: 50,
        replay: :durable_spool,
        commands: []
      }
    }

    assert {:ok, spec} = StreamSpec.new(fields)
    assert :ok = StreamSpec.validate(spec)
    assert {:ok, ^spec} = Serialization.stream_spec(Serialization.bytes(spec))
    assert {:error, :descriptor_digest} = StreamSpec.validate(%{spec | source_ref: "changed"})

    assert {:error, :invalid_channels} =
             StreamSpec.new(%{fields | channels: [%{hd(fields.channels) | unit: "unknown"}]})

    assert {:error, :invalid_descriptor_fields} =
             StreamSpec.new(Map.put(fields, :descriptor_ref, spec.descriptor_ref))
  end
end
