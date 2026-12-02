# Run this script from a compiled baseline or candidate MedEx checkout.
# Baseline: mix run --no-start /path/to/this/script.exs baseline /new/baseline.json
# Candidate: mix run --no-start /path/to/this/script.exs candidate /new/candidate.json
# Compare the two files byte-for-byte. This is a test harness, not an API shim.
defmodule MedEx.ReleaseCharacterization do
  def run(mode, output) when mode in ["baseline", "candidate"] do
    planner = if mode == "baseline", do: MedEx.StreamWriter, else: MedEx.RecordingPlan
    spec = specimen()

    store_limits = %{
      pending_frames: 16,
      pending_bytes: 262_144,
      max_frame_payload_bytes: 1920,
      frames: 90_000,
      artifact_bytes: 172_800_000,
      journal_bytes: 67_108_864,
      index_bytes: 16_777_216,
      duration_seconds: 1800
    }

    handheld_limits = %{
      max_frame_payload_bytes: spec.capabilities.max_payload_bytes,
      pending_frames: 16
    }

    cases =
      for {name, size, limits} <- [{"store", 32, store_limits}, {"handheld", 96, handheld_limits}],
          {suffix, opts} <- options(spec, size, limits) do
        {name <> "/" <> suffix, apply(planner, :preflight, [opts])}
      end

    vectors = %{
      descriptor: MedEx.Serialization.to_map(spec),
      plans: Map.new(cases),
      malformed_descriptor_errors: errors(spec)
    }

    File.write!(output, MedEx.Serialization.bytes(vectors), [:exclusive])
    IO.puts("Recorded characterization: #{output}")
  end

  # Pinned CaptureFixture descriptor; deliberately independent of changed test
  # support modules so this script also executes on the original source tree.
  defp specimen do
    {:ok, spec} =
      MedEx.StreamSpec.new(%{
        acquisition_id: "acquisition",
        source_ref: "source",
        boot_id: "boot",
        stream_id: "audio",
        source_epoch: 0,
        modality: "medex:audio",
        encoding: :s16le,
        sample_rate: {48_000, 1},
        channels: [%{id: "mono", label: "Mono", unit: :unknown, calibration: :unknown}],
        capabilities: %{
          encodings: [:s16le],
          max_frame_samples: 960,
          max_payload_bytes: 1920,
          commands: [],
          replay: :durable_spool
        }
      })

    spec
  end

  defp options(spec, size, limits) do
    opts = [stream: spec, fence: String.duplicate("f", size), limits: limits]

    [
      {"valid", opts},
      {"duplicate", opts ++ [fence: "duplicate"]},
      {"journal_id", opts ++ [journal_id: "private"]},
      {"unknown", opts ++ [unexpected: true]},
      {"terminal_without_prefix", opts ++ [terminal_only: true]},
      {"generation_headroom", Keyword.put(opts, :limits, Map.put(limits, :generations, 4))},
      {"payload_one_short",
       Keyword.put(
         opts,
         :limits,
         Map.put(limits, :max_frame_payload_bytes, spec.capabilities.max_payload_bytes - 1)
       )}
    ]
  end

  defp errors(spec) do
    for {name, bad} <- [
          {"layout_identity", %{spec | layout: :planar, stream_id: nil}},
          {"identity_revision", %{spec | stream_id: nil, source_epoch: -1}},
          {"revision_modality", %{spec | source_epoch: -1, modality: nil}},
          {"modality_encoding", %{spec | modality: nil, encoding: :invalid}},
          {"encoding_rate", %{spec | encoding: :invalid, sample_rate: {0, 0}}},
          {"rate_channels", %{spec | sample_rate: {0, 0}, channels: []}},
          {"channels_capabilities", %{spec | channels: [], capabilities: nil}}
        ],
        into: %{} do
      {name, MedEx.StreamSpec.validate(bad)}
    end
  end
end

case System.argv() do
  [mode, output] when mode in ["baseline", "candidate"] ->
    MedEx.ReleaseCharacterization.run(mode, output)

  _ ->
    raise "usage: mix run --no-start characterize_release.exs baseline|candidate NEW_OUTPUT.json"
end
