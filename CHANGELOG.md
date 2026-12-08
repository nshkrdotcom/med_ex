# Changelog

## [0.7.1] - 2026-12-06

- Bound procfs effective UID inspection before parsing and check descriptor retirement.

- Preserve native I/O refusal for bounded object-range reads.

- Preserve typed boundary-read failures through checked writer retirement; refuse
  an open submission after its admission cutoff.
- Distinguish checked successor-preparation retirement from unresolved effects;
  expose bounded MEJ1 evidence inspection capacity separately from invalid bytes.
- Preserve descriptor I/O failures during bounded regular-file reads, without
  weakening missing-file, size or identity rejection.
- Exercise checked retirement after chunk damage without claiming a valid
  prefix or treating a retired scope as an open descriptor.
- Add Linux descriptor-inventory assertions to rollover and retirement tests.
- Exercise root-lock link, removal and directory sync failure barriers.
- Check root-lock staging removal and parent-directory synchronization; preserve
  uncertain staging evidence and never unlink the published lock inode.
- Add lock publication concurrency and independent staging-file regressions.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.7.0] - 2026-12-05

- Require explicit canonical JSON resource limits (`CanonicalJSON.decode/2`) and
  validate bounds before decoding.
- Add shared checked immutable publication (`Storage.File.install_immutable/4`),
  checked descriptor close/retirement (`Storage.File.close/1`,
  `StreamWriter.retire/3`), and tracked physical scope custody
  (`RootAuthority.begin_consumer/4`, `finish_consumer/3`).
- Add shared Linux `flock` custody (`MedEx.Storage.RootLock`) with atomic `0600`
  temp+hardlink inode creation, fragmented handshake parsing, and checked helper
  reaping.
- Replace hot-path GNU `stat` calls with native identity/offset checks and
  boundary-only bounded chunk hashing (H1), plus pre-write offset and post-sync
  replacement guards.
- Add `Storage.File.inspect_sealed_layout/4` and `Journal.layout_chunk/5` for S1
  eligible single-fence sealed layout verification with physical extent and
  anchor chain checks.

## [0.6.0] - 2026-12-03

- Replace storage schema 3 with bounded revision-4 MEH4/MEC4 append chunks.
  Metadata and native payload share one checkpoint append and file sync;
  chunk preambles establish roll durability without consuming a generation.
- Replace per-object segments and frozen predecessor copies with exact verified
  chunk ranges and sibling fence references. Require schema-4 indexes and reject
  obsolete storage layouts without a compatibility reader or migration.
- Preserve API revision 3, MEX1, nine-field receipts and source fixture bytes.
  Add quiescent same-root `retire_with_prefix/3` handoff with continuously verified
  digests and nanosecond change stamps; changed or uncertain history scans cold.
- Enforce identical terminal conflict rules across SDK and independent readers,
  reserve rollover and maximum conflict closure bytes, and retain old fences
  read-only across empty-roll crashes, retries and successor admission.
- Add exact worked-record, real-descriptor, rollover, predecessor, durable
  conflict and negative vectors, bounded verified playback and Elixir regressions.

- Extract SignalFormat and pure observation validation; centralize recording
  planning in RecordingPlan and bind decoded frames without repeated descriptor
  hashing. Remove StreamWriter.preflight/1 and the old width helper.
- Support strict EffectiveUID and RootAuthority helpers; distinguish immutable
  read proof from tracked writable ownership. Migrate the standalone owner.
- Require an explicit verified-index read cap and retain exact current receipts,
  chunk recovery and bounded segment provenance checks.
- Detach staged payload slices from larger transport allocations, release
  startup-only recovered history after adoption, and use one chunk assembler
  for production and physical ENOSPC coverage.
- Reject malformed typed values before reading their fields, and retain each
  transferred storage handle through invalid open or terminal results so
  retirement closes the resource that actually owns the effect.
- Add independent package qualification, exact selected archive provenance,
  shared native/relay provisioning and installed export/behavior checks.
- Preserve six package boundaries and revision-3 SDK/wire contracts. New locks,
  Weld artifacts and runtime qualification remain local release gates.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.0] - 2026-12-01

### Breaking changes

- Adopt SDK API revision 3 and require journal identity and index schema v3.
  MEX1/MEJ1 binary framing and hash domains are unchanged; earlier schemas are
  not supported. Use fresh current namespaces.
- Remove the Fabric RPC codec. Fabric now owns its acquisition protocol.
- Replace accepted-progress receipt fields with the nine-field durable-only
  `Receipt`. Staging returns `Staged`; terminal recording returns `Closed`.
  Neither substitutes for independent verification.
- Remove autonomous writer timers and implicit flushes. Hosts must schedule
  checkpoints explicitly, using `CheckpointSchedule` or their own cadence,
  and explicitly discard known volatile staging. Retire a writer after an
  unknown outcome without flushing it.

### Recording and recovery

- Separate absolute admission and outcome-wait deadlines. Admitted effects may
  settle after caller or owner loss; retire an uncertain writer and establish
  actual resource quiescence before recovery or successor admission.
- Verify descriptor bindings, exact typed field shapes and canonical uint64
  values. Distinguish unknown sentinels from literal strings, bound exact clock
  arithmetic and include the required RIFF pad in WAV projections.
- Account for group encoding incrementally, including next-frame headroom.
  Bound aggregate imported history and reserve both ordinary and terminal-only
  closure capacity before source admission.
- Distinguish read-only recovery from durability confirmation and independently
  reconciled terminal indexes. Verify exact segment bytes for playback. Hosts
  can prepare successor dependencies outside SQL before authorized publication
  of the successor identity.
- Return verified ancestor receipts in recovered journal provenance, from
  immediate parent to oldest ancestor, so hosts can prove multi-hop handoff.
- Report sanitized failure codes, exception classes and call locations through
  Logger while preserving refused, committed and unknown outcomes.

### Integration and verification

- Include a standalone owner example for recorded stereo input, event-only
  values, explicit checkpoint scheduling, replay, recovery and verified WAV
  export using only the installed SDK.
- Add a shared golden corpus for Elixir, Python and Node, an independent
  current-format artifact/WAV verifier and a bounded ordering model. These are
  qualification tools, not production readers or additional recorders.
- Update the public API inventory, package composition and integration guides
  for MedEx 0.5.0, Opus 0.4.0, RTC 0.3.1 and Fabric 0.4.0.

## [0.4.0] - 2026-11-26

### Breaking changes

- Make StreamWriter, the immutable journal and verified indexes the sole waveform
  recording path; remove the capture/WAV evidence API, browser assets and media
  provider facades.
- Introduce typed Receipt, RecordingLimits and recovered-prefix contracts,
  explicit owner/fence operations, revision-2 acquisition control and bounded
  per-operation frame/byte credit.
- Separate read-only recovery from authorized terminal-index reconciliation;
  verify bounded segment bytes and derive playback WAV headers from descriptors.
- Require exclusive host root ownership and preserve unknown durable outcomes.
- Reject unsupported prior control schemas (`medex.device.v1`), journal identity
  content (`medex.journal.v1`) and index schema versions without mutation; binary
  envelopes (`MEX1`/`MEJ1`) and hash domains remain unchanged.
- Build only the base SDK through Weld; the two providers are direct Mix packages.

### Hardening and tooling

- Bound gap identifiers so canonical credit identities fit unchanged wire limits;
  reject mixed waveform/event durable state.
- Normalize expected startup failures without OTP argument dumps, make provider
  stop one owner-checked call, and preserve in-flight work across expired calls.
- Check effective OS ownership freshly without global identity caching; retain
  final storage path/owner/symlink fences.
- Handle native Opus partial/EINTR I/O, exact signed PCM and normal cleanup.
- Add resource-aware root Mix/Blitz orchestration, real static coverage guards and
  resumable consumer qualification independent of Weld's own CI/remote Git proof.
- Refresh third-party development and tooling dependency floors and locks to
  latest compatible Hex releases (`blitz 0.5.0`, `credo 1.7.19`, `dialyxir 1.4.9`,
  `ex_doc 0.40.5`, `elixir_make 0.10.1`, `ex_rtp 0.4.1`, `weld 0.20.3`).

- Keep ordinary workspace and ecosystem development tests separate from release
  qualification; retain full startup-deadline and installed-consumer checks in QC.
- Bind qualification receipts to required reports and verified installation
  evidence rather than dependency/build trees; identify missing evidence by path.
- Add maintained six-package candidate preparation and signed local registry
  support with checksum-pinned third-party archive reuse and explicit downstream
  lock review before freezing the release.

### Verification and documentation

- Add receipt, capacity, lifecycle, replay, resource-transfer, credit, option
  boundary, C I/O, ownership, wire and tooling regressions.
- Rewrite technical, host, durability and source/release guides for revision 2.
- Formal detached artifact, native and soak qualification remain mandatory
  before publication; this entry does not assert that those gates have passed.

## [0.3.1] - 2026-11-26

- Classify foreign receipt identities before counter rollback and validate handoff context.
- Share durable-prefix and receipt progression checks across the writer and host consumers without changing the wire format.
- Retry the alternate Opus mirror after checksum failure, terminate the Linux codec on supervisor death, and run provider decode tests against the pinned static library.
- Retire a stalled browser preview after one second, notify the subscriber, and allow reconnection while PCM recording continues. The Opus port supervisor reaps stalled codec children on shutdown.
- Harden optional Opus builds against whitespace in build paths and invalid cached downloads. Consumer qualification now decodes a tone from the built encoder and checks its sample count and energy.

## [0.3.0] - 2026-11-25

- Add durability, ordering, and public-surface compatibility guides (`guides/durability_and_guarantees.md`, `guides/stability_and_compatibility.md`) and a standalone CLI reference host (`tools/cli_recorder.exs`).
- Add storage crash-recovery, real provider lifecycle, host `DynamicSupervisor`, and wire/canonical-JSON checks; remove fake-only provider assertions.
- Share one ExDoc Mermaid hook (`build_support/docs_hook.html`) across root and projected builds, rendering diagrams on `exdoc:loaded` in-site navigation and matching light/dark themes.
- Align optional providers (`med_ex_opus 0.2.0` Port-isolated C `libopus` encoder and `med_ex_rtc 0.2.0`) on `med_ex ~> 0.3.0` and Weld `0.19.0`.
- Correct manual checkpoint configuration in the CLI and host/storage fixtures, reject invalid CLI frame counts before writing, and document synchronous commit boundaries and periodic owner-loss behavior accurately.
- Qualify native source and executable bytes when reusing consumer evidence, require all Opus build inputs in Hex archives, and run the CLI host against each selected external SDK transport.
- Refresh release-preparation projections through Weld's current-input cache checks, then seed their archives with source-revision and portable-content checks; an explicit Weld invoker supports prepublication bootstrap without stale same-version base archives.

## [0.2.1] - 2026-11-25

- Verify descriptor identity before opening a stream writer.
- Support `checkpoint_ms: :manual` in `MedEx.StreamWriter` so fenced hosts own every batch flush and owner loss never flushes volatile frames outside the host fence.
- Decode typed segment references and preserve status scalar types in canonical metadata. The earlier generic status mapping could collapse integers and unknown values into strings.
- Align provider packaging verification with independent provider releases.

## [0.2.0] - 2026-11-24

The base SDK covers stream recording and browser WAV capture. Hosts that use
live Opus preview or WebRTC peer negotiation also install the corresponding
provider packages. See the [host integration guide](guides/host_integration.md)
for provider configuration.

- Drive direct Mix compilation and the graph-composed base package from a
  shared component declaration. Generate separate live and full views for
  the base, Opus and RTC packages.
- Use normal versioned Hex dependencies on the base from both media packages.
  Exercise prerelease sources with explicit host dependencies and use a
  private signed registry to verify package resolution.
- Make the public root compile the pure Core and Capture runtime source trees
  directly. Keep the component Mix projects for independent verification.
- Move native encoding and peer negotiation into opt-in Opus and RTC packages.
  Preserve legacy Capture, Evidence, WAV, Preview and browser asset APIs.
- Add revision-1 waveform, sparse measurement and status contracts, MEX1
  framing, canonical MEJ1 metadata and transport-independent frame identity.
- Add bounded per-stream recording, synced immutable chunks, journal receipts,
  explicit gap records, frozen predecessor import and verified index recovery.
- Add rational clock-alignment bounds and technical control reconciliation
  with explicit unknown outcomes.

- Isolate Opus encoder startup and lifecycle in a disposable preview session;
  keep capture writes and finish independent of preview startup or failure.
- Share pure frame admission, canonical WAV header validation, and preview clock
  rules in the existing SDK project.
- Consolidate browser assets and tests into `core/med_capture` and `priv/static/med_web/`,
  preserving the `MedEx.Web` API and packaged asset paths; retire `core/med_web`
  and `core/med_rtc`.
- Authorize capture writes and finish by producer PID. Notify a displaced preview listener.
- Select a logical diagnostic input and expose actual browser settings before streaming.
- Budget 250 ms of PCM acknowledgement delay plus 50 ms of jitter and report transport measurements.
- Apply host-selected relay policy and ICE servers to browser and server preview.

## [0.1.0] - 2026-11-22

- Record indexed browser PCM as content-addressed WAV evidence.
- Encode live Opus on a bounded preview branch with replaceable WebRTC peers.
- Provide host-configurable ICE, browser capture assets, and standalone integration guides.

[0.4.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.3.1...med_ex-v0.4.0
[0.3.1]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.3.0...med_ex-v0.3.1
[0.3.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.2.1...med_ex-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.2.0...med_ex-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.1.0...med_ex-v0.2.0
[0.1.0]: https://github.com/nshkrdotcom/med_ex/releases/tag/med_ex-v0.1.0

[0.5.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex-v0.4.0...med_ex-v0.5.0
