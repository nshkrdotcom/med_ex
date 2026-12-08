defmodule MedEx.Build.PublicAPI do
  @moduledoc false
  # Supported values/parsers are explicit. Exported internal transfer seams are
  # checked separately; they are never storage plugins or production selectors.
  @supported %{
    MedEx.Contract => [api_revision: 0],
    MedEx.StreamSpec => [new: 1, validate: 1],
    MedEx.SignalFormat => [validate: 1, from_stream: 1, bytes_per_value: 1],
    MedEx.SampleFrame => [validate: 2],
    MedEx.StreamCursor => [new: 1, plan: 2],
    MedEx.FrameFingerprint => [of: 1],
    MedEx.IntegritySpan => [validate: 1],
    MedEx.SegmentRef => [validate: 1],
    MedEx.StreamIndex => [validate: 1],
    MedEx.MeasurementEvent => [validate: 1, validate_observation: 1],
    MedEx.StatusEvent => [validate: 1],
    MedEx.ClockAlign => [fit: 2, at_device_time: 2, interval: 3],
    MedEx.ControlInterlock => [request: 3, step: 2, device_decide: 4],
    MedEx.CanonicalJSON => [encode: 1, decode: 2, decode_evidence: 2, limits: 2],
    MedEx.Serialization => [
      bytes: 1,
      digest: 1,
      sha256: 1,
      descriptor_ref: 1,
      to_map: 1,
      stream_spec: 1,
      segment_ref: 1,
      measurement: 1,
      status_event: 1,
      integrity_span: 1,
      gap: 1,
      stream_index: 1,
      parse_uint64: 1
    ],
    MedEx.ContractRules => [
      uint?: 2,
      id?: 1,
      key?: 1,
      signed?: 1,
      digest?: 1,
      config?: 1,
      rational?: 1,
      list?: 3,
      fact?: 1,
      scalar?: 1
    ],
    MedEx.Staged => [],
    MedEx.Closed => [],
    MedEx.Receipt => [
      parse: 1,
      to_map: 1,
      validate_identity: 2,
      observe: 2,
      committed_successor: 3,
      exact_prefix?: 2,
      handoff: 3,
      terminal_receipt: 3
    ],
    MedEx.CheckpointSchedule => [new: 1, plan: 4, matches?: 2],
    MedEx.RecordingPlan => [preflight: 1],
    MedEx.Storage.EffectiveUID => [resolve: 0],
    MedEx.Storage.RootLock => [
      ensure_file: 2,
      file_identity: 2,
      prepare: 1,
      activate: 3,
      cancel: 3,
      release: 3
    ],
    MedEx.Storage.RootAuthority => [
      request: 2,
      check: 3,
      begin_consumer: 4,
      finish_consumer: 3,
      trusted_directory_stat?: 3
    ],
    MedEx.StreamWriter => [
      start_link: 1,
      push: 4,
      record_gap: 4,
      checkpoint: 3,
      discard: 3,
      finish: 3,
      interrupt: 4,
      fail_conflict: 3,
      retire: 3,
      retire_with_prefix: 3,
      receipt: 3,
      stats: 3
    ],
    MedEx.Storage.File => [
      recover: 2,
      confirm_prefix: 2,
      prepare_successor: 2,
      reconcile_terminal: 2,
      read_verified_index: 4,
      inspect_sealed_layout: 4,
      read_verified_segment: 3,
      install_immutable: 4,
      sync_directory: 1,
      read_bounded_regular_file: 2
    ],
    MedEx.Format.Wav => [header: 4],
    MedEx.Wire.FrameV1 => [encode: 1, decode: 1, bind: 3],
    MedEx.Wire.Credit => [
      new: 1,
      new: 2,
      new: 3,
      reserve: 3,
      acknowledge: 3,
      refuse: 4,
      lookup: 3,
      invalidate: 1,
      stats: 1
    ],
    MedEx.RecordingLimits => [
      new: 1,
      defaults: 0,
      maximum: 0,
      max_record_bytes: 0,
      envelope_bytes: 0,
      encoded_record_bytes: 1,
      terminal_reserve_bytes: 0
    ]
  }
  @internal %{
    MedEx.SignalFormat => [valid_modality?: 1, validate_samples: 1, valid_sample_shape?: 2],
    MedEx.RecordingPlan => [valid_options?: 1],
    MedEx.Storage.EffectiveUID => [
      resolve: 2,
      resolve: 3,
      parse_status: 1,
      parse_output: 1,
      read_port: 2
    ],
    MedEx.Storage.RootLock => [handshake: 2],
    MedEx.StreamWriter => [
      start_link_internal: 3,
      child_spec: 1,
      init: 1,
      handle_call: 3,
      handle_cast: 2,
      handle_info: 2,
      terminate: 2,
      code_change: 3
    ],
    MedEx.Storage.File => [
      open: 1,
      commit_batch: 3,
      usage: 1,
      lookup: 3,
      seal: 4,
      close: 1,
      recover_internal: 3,
      retire_with_prefix: 1,
      retire: 1,
      chunk_name: 1,
      segment_path: 2
    ],
    MedEx.SampleFrame => [validate_bound: 2],
    MedEx.StreamCursor => [plan_bound: 2],
    MedEx.FrameFingerprint => [from_payload_digest: 2],
    MedEx.ContractRules => [gap?: 1, path_id?: 1],
    MedEx.Serialization => [integer!: 1, enum!: 2, unscalar!: 1, predecessor: 1],
    MedEx.RecordingLimits => [admit: 5, preamble_bytes: 3, preamble_reserve_bytes: 0]
  }
  @generated [__struct__: 0, __struct__: 1, __info__: 1, module_info: 0, module_info: 1]
  def supported, do: @supported

  def check! do
    for {module, supported} <- @supported do
      Code.ensure_compiled!(module)
      internal = Map.get(@internal, module, [])
      actual = module.__info__(:functions) -- (@generated ++ internal)

      unless Enum.sort(actual) == Enum.sort(supported),
        do: raise("public export drift in #{inspect(module)}: #{inspect(actual)}")
    end

    :ok
  end
end
