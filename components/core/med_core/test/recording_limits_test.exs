defmodule MedEx.RecordingLimitsTest do
  use ExUnit.Case, async: true
  alias MedEx.RecordingLimits, as: L

  test "defaults are host policy; maximum is structural and has no duration or timer" do
    assert L.defaults().pending_frames == 16
    assert L.maximum().pending_frames == 64
    assert L.maximum().pending_bytes == 262_144
    assert L.maximum().duration_seconds == nil
    assert L.maximum().max_frame_payload_bytes == 65_536
    assert L.maximum().index_bytes == 268_435_456
    assert L.maximum().chunk_bytes == 16_777_216
    assert L.envelope_bytes() == 116
    assert {:error, :invalid_limits} = L.new(checkpoint_ms: 250)

    for invalid <- [
          %{frames: 1_000_001},
          %{pending_frames: 65},
          %{pending_bytes: 0},
          %{chunk_bytes: 16_777_217},
          %{unknown: 1},
          nil
        ] do
      assert {:error, :invalid_limits} = L.new(invalid)
    end

    assert {:ok, %{duration_seconds: 3600}} = L.new(duration_seconds: 3600)
  end

  test "capacity is an aggregate vector including both closure reserves" do
    limits = L.maximum()

    usage = %{
      raw_bytes: 0,
      frame_count: 0,
      span_count: 0,
      journal_bytes: 0,
      journal_generation: 1,
      aggregate_generations: 1,
      index_bytes: 0
    }

    pending = %{bytes: 1, frames: 1, spans: 0, commits: 1, encoded_bytes: 100, index_bytes: 100}
    reserve = %{bytes: 1000, generations: 3, spans: 2, index_bytes: 1000}
    cursor = %{stream: %{sample_rate: {250, 1}}, next_sample: 250 * 3600}
    assert :ok = L.admit(limits, usage, pending, cursor, reserve)

    for delta <- [-1, 0, 1] do
      expected = if delta <= 0, do: :ok, else: {:error, :frame_limit}

      assert L.admit(
               limits,
               %{usage | frame_count: limits.frames - 1 + delta},
               pending,
               cursor,
               reserve
             ) == expected

      expected = if delta <= 0, do: :ok, else: {:error, :journal_limit}

      assert L.admit(
               limits,
               %{usage | aggregate_generations: limits.generations - 4 + delta},
               pending,
               cursor,
               reserve
             ) == expected

      assert L.admit(
               limits,
               %{usage | journal_bytes: limits.journal_bytes - 1100 + delta},
               pending,
               cursor,
               reserve
             ) == expected

      expected = if delta <= 0, do: :ok, else: {:error, :index_limit}

      assert L.admit(
               limits,
               %{usage | index_bytes: limits.index_bytes - 1100 + delta},
               pending,
               cursor,
               reserve
             ) == expected
    end

    assert {:error, :duration_limit} =
             L.admit(%{limits | duration_seconds: 1800}, usage, pending, cursor, reserve)

    for reason <- ["normal", String.duplicate(<<0>>, 256)] do
      assert L.encoded_record_bytes(%{type: "terminal", status: "interrupted", reason: reason}) <=
               L.terminal_reserve_bytes()
    end
  end

  test "terminal reserve includes the maximum durable conflict and rollover preamble" do
    id = String.duplicate(<<0>>, 256)
    digest = String.duplicate("f", 64)

    terminal = %{
      schema: "medex.journal.v4",
      type: "terminal",
      status: "failed",
      reason: "duplicate_conflict",
      conflict: %{family: "frame", id: id, attempted: digest, stored: digest}
    }

    assert L.preamble_reserve_bytes() ==
             160 +
               byte_size(
                 MedEx.Serialization.bytes(%{
                   fence: id,
                   journal_id: id,
                   stream_id: id
                 })
               )

    assert L.terminal_reserve_bytes() >=
             L.encoded_record_bytes(terminal) + L.preamble_reserve_bytes()
  end

  test "roll admission charges one exact preamble without double charging native payload" do
    limits = %{L.maximum() | chunk_bytes: 8192, journal_bytes: 1423}

    usage = %{
      raw_bytes: 0,
      frame_count: 0,
      span_count: 0,
      journal_bytes: 1000,
      aggregate_generations: 1,
      index_bytes: 0,
      chunk_offset: 8000,
      preamble_bytes: 223
    }

    pending = %{
      bytes: 1920,
      frames: 1,
      spans: 0,
      commits: 1,
      encoded_bytes: 200,
      index_bytes: 100
    }

    reserve = %{bytes: 0, generations: 0, spans: 0, index_bytes: 0}
    cursor = %{stream: %{sample_rate: {250, 1}}, next_sample: 1}
    assert :ok = L.admit(limits, usage, pending, cursor, reserve)

    assert {:error, :journal_limit} =
             L.admit(%{limits | journal_bytes: 1422}, usage, pending, cursor, reserve)

    assert :ok =
             L.admit(
               %{limits | journal_bytes: 1200},
               %{usage | chunk_offset: 1000},
               pending,
               cursor,
               reserve
             )

    assert {:error, :artifact_limit} =
             L.admit(%{limits | artifact_bytes: 1919}, usage, pending, cursor, reserve)
  end
end
