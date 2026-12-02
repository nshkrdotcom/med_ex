defmodule MedEx.StagingHeadroomTest do
  use ExUnit.Case, async: true
  alias MedEx.CaptureFixture, as: F
  alias MedEx.{SampleFrame, StreamSpec, StreamWriter}
  alias MedEx.Storage.Records

  setup do
    fixture = F.root()
    on_exit(fn -> F.cleanup(fixture) end)
    fixture
  end

  test "60000-byte profile reaches pressure after four frames, before a pipelined fifth", f do
    fields = f.spec |> Map.from_struct() |> Map.delete(:descriptor_ref)

    {:ok, spec} =
      StreamSpec.new(%{
        fields
        | capabilities: %{
            f.spec.capabilities
            | max_frame_samples: 30_000,
              max_payload_bytes: 60_000
          }
      })

    local = %{f | spec: spec}
    {:ok, writer} = F.start(local)

    for n <- 0..3 do
      frame = %SampleFrame{
        stream_id: spec.stream_id,
        source_epoch: 0,
        descriptor_ref: spec.descriptor_ref,
        sequence: n,
        first_sample: n * 30_000,
        sample_count: 30_000,
        config_epoch: 0,
        payload: :binary.copy(<<0>>, 60_000)
      }

      assert {:ok, staged} = StreamWriter.push(writer, "f1", frame, 1000)
      assert staged.pressure? == (n == 3)
    end

    assert {:ok, stats} = StreamWriter.stats(writer, "f1", 1000)
    assert stats.pending_bytes == 240_000 and stats.pending_operations == 4
    assert {:ok, %{durable_sequence: 0}} = StreamWriter.receipt(writer, "f1", 1000)
    assert {:ok, %{durable_sequence: 4}} = StreamWriter.checkpoint(writer, "f1", F.effect())
  end

  test "incremental exact metadata length equals final canonical assembly and upper bound is conservative",
       f do
    frames = Enum.map(0..63, &F.frame/1)

    final =
      Enum.reduce(frames, Records.empty_group(), fn frame, group ->
        next = Records.stage_frame(group, frame, Records.frame_metadata(frame))
        assert {:ok, record, _, _} = Records.assemble(next)
        assert next.encoded_bytes == byte_size(MedEx.Serialization.bytes(record))
        if group.count > 0, do: assert(Records.next_body_upper_bound(group) >= next.encoded_bytes)
        next
      end)

    assert final.count == 64

    assert Records.pressure?(final, %{
             MedEx.RecordingLimits.maximum()
             | max_frame_payload_bytes: 1920
           })

    assert {:ok, plan} = MedEx.RecordingPlan.preflight(F.opts(f, limits: %{pending_frames: 64}))
    assert plan.limits.duration_seconds == nil
  end

  test "preflight rejects narrowed source promises and terminal reserves before path creation",
       f do
    assert {:error, :profile_message_limit} =
             MedEx.RecordingPlan.preflight(F.opts(f, limits: %{max_frame_payload_bytes: 1000}))

    assert {:error, :insufficient_budget} =
             MedEx.RecordingPlan.preflight(F.opts(f, limits: %{generations: 4}))

    assert {:error, :insufficient_budget} =
             MedEx.RecordingPlan.preflight(F.opts(f, limits: %{predecessor_depth: 1, spans: 1}))

    refute File.exists?(f.dir)
  end

  test "malformed successor preparation options are rejected before path access", f do
    assert {:error, :invalid_preparation_options} =
             MedEx.Storage.File.prepare_successor(f.dir, [:bad])

    assert {:error, :invalid_preparation_options} =
             MedEx.Storage.File.prepare_successor(f.dir, timeout: 1, timeout: 2)

    refute File.exists?(f.dir)
  end
end
