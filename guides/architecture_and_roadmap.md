# Architecture and composition

The public `:med_ex` OTP application combines two private source components: the
pure `core/med_core` contracts and the `core/med_capture` storage/writer layer.
Weld constructs the package through `:package_projection`; root Mix compiles
the same declared membership for development, not a second release candidate.

| Fact | Owner |
|---|---|
| Generic signal width, format and observation content | SignalFormat, MeasurementEvent |
| Frame admissibility and source coordinates | StreamSpec, FrameV1.bind, SampleFrame, StreamCursor |
| Pure recording composition | RecordingPlan |
| Receipt identity, durable progression and terminal comparison | Receipt |
| Technical and configured recording budgets | RecordingLimits |
| Append chunks, verified ranges and terminal index | Storage.File |
| Fresh POSIX identity and checked host proof | Storage.EffectiveUID, Storage.RootAuthority |
| Speculative pending cursor and current storage handle | StreamWriter |
| Pure oldest-pending deadline and pressure decision | CheckpointSchedule |
| Clinical and transport authority | External host |
| Native encoding | med_ex_opus concrete Provider |
| RTP transport and opaque peer | med_ex_rtc concrete Provider |

The providers are independent direct Mix packages. Neither imports base modules.
The base imports neither provider nor Fabric. Applications select and own their providers explicitly, including browser
assets and signaling. The SDK has no provider discovery, global selection,
additional recorder, storage plugin API or workflow engine.

`MedEx.Wire.Credit` counts exact outstanding records and encoded bytes for one
binding; it is accounting, never authentication or proof of source durability.
Clinical observations and delivery belong to Fabric, not this technical SDK.

One service-owned local filesystem and exclusive OS root owner are supported.
Node-local locks and fences are not distributed failover. Source/package/compiled
API and dependency inventories must agree before release.

The current API is revision 3. Staged, durable-only Receipt and Closed are
separate results. Stage, duplicate/refusal, read and discard do not write. The
owner explicitly submits one immutable group before its original admission
cutoff and waits separately for settlement. A submitted unknown outcome makes
the writer unusable until owner retirement and actual quiescent recovery.
Recovery produces a live prefix without an index; only a real terminal record
can be independently reconciled into a verified index.

Aggregate import budgets reserve the ordinary terminal and a terminal-only
successor before admitting source bytes. Preparing a successor binds its exact
confirmed predecessor chunk boundary outside protected host SQL scope; publication
of its fresh preamble and identity remains the short authorized effect. Same-root
quiescent handoff reuses a continuously verified view and change stamps; cold
recovery validates the full referenced history. This is an explicit operation on the same file
adapter, not another backend or persistent job service.

The [current format guide](current_format.md), independent Python verifier,
shared Python/JavaScript/Elixir golden corpus and installed standalone owner
provide the S9 conformance checks. The bounded ordering model is confined to qualification and is never
loaded by a production application.
