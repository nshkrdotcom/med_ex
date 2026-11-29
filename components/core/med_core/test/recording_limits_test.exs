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
    assert {:error, :invalid_limits} = L.new(checkpoint_ms: 250)

    for invalid <- [
          %{frames: 1_000_001},
          %{pending_frames: 65},
          %{pending_bytes: 0},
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
end
