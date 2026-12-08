# Architecture and composition

> **2026-12-06 candidate update:** Current coordinated targets are MedEx 0.7.1,
> Opus 0.4.1, RTC 0.3.3 and Fabric 0.6.1. Historical versions and results below
> describe the earlier snapshot; they do not qualify this candidate. See 0021
> and the current release matrix for implementation and qualification status.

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
| Application policy and transport authority | External host |
| Native encoding | med_ex_opus concrete Provider |
| RTP transport and opaque peer | med_ex_rtc concrete Provider |

The providers are independent direct Mix packages. Neither imports base modules.
The base imports neither provider nor any host application. Hosts select and
own their providers explicitly, including any browser assets and signaling. The SDK has no provider discovery, global selection,
additional recorder, storage plugin API or workflow engine.

`MedEx.Wire.Credit` counts exact outstanding records and encoded bytes for one
binding; it is accounting, never authentication or proof of source durability.
Domain interpretation, application-level observation composition and delivery
belong to the host.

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

## Current architecture — MedEx 0.6.0 candidate

The source reference for this view is `1208bdb` (release/0.6.0); the prior
source baseline is `b55724e` (0.5.0). The diagrams show logical module
responsibility, runtime ownership and durable evidence separately. A component
box does not imply a new OTP process. Only a host chooses when to start writers
or providers. See [Technical contract](technical_contract.md) for supported APIs
and exact bounds; the module names below also include private implementation
seams for contributors.

### Package composition and dependencies

Solid arrows here mean compile/runtime dependency or source composition, not
network traffic. The host selects providers separately. No provider imports
another provider or the base SDK.

```mermaid
flowchart TB
  Host[Integrating host]
  Host --> Base
  Host -. optional .-> Opus
  Host -. optional .-> RTC
  subgraph Base[med_ex 0.6.0 - one Weld / Mix application]
    direction TB
    Capture[Private MedCapture: planning and local effects] --> Core[Private MedCore: pure contracts]
  end
  subgraph Opus[med_ex_opus 0.4.0 - direct Mix]
    OP[Opus.Provider] --> Port[External C Port / libopus]
  end
  subgraph RTC[med_ex_rtc 0.3.2 - direct Mix]
    RP[RTC.Provider] --> Web[ExWebRTC / ExRTP and native dependencies]
  end
```

`build_support/composition.exs` is the common membership declaration for root
Mix and the Weld projection. The two component Mix projects are independently
checked, not published packages. The base application has no application
supervisor or globally running service. The standalone owner demonstrates one
ordinary installed base dependency; no provider is necessary. Provider docs:
[Opus](https://hexdocs.pm/med_ex_opus/) and [RTC](https://hexdocs.pm/med_ex_rtc/).

### Module map for contributors

| Layer / source location | Responsibilities and entry points |
|---|---|
| `core/med_core/lib/med_ex/` — signal identity | `SignalFormat`, `StreamSpec`, `SampleFrame`, `FrameFingerprint`: native layout, descriptor binding, frame validation and semantic identity |
| Same — sparse values | `MeasurementEvent`, `StatusEvent`, `IntegritySpan`: source values and provenance, explicit missing or defective coverage |
| Same — pure progression | `StreamCursor`, `Receipt`, `Staged`, `RecordingLimits`, `CheckpointSchedule`: progression, durable identity, volatile pressure, capacity and scheduling |
| Same — serialization and timing | `CanonicalJSON`, `Serialization`, `Wire.FrameV1`, `Wire.Credit`, `ClockAlign`, `ControlInterlock`: canonical metadata, wire frames, accounting, clock bounds and command transitions |
| Same — verified projection | `SegmentRef`, `StreamIndex`, `Format.Wav`: validated range references and header projection |
| `core/med_capture/lib/med_ex/` | `RecordingPlan` (pure preflight), `StreamWriter` (temporary owner-bound GenServer), `Storage` (internal effect/transfer contracts) |
| `core/med_capture/lib/med_ex/storage/` | `Preflight`, `File`, `Journal`, `Records`, `Objects`, `RootAuthority`, `EffectiveUID`: bounds, append/recovery, metadata, bounded file identity, host proof and fresh OS identity |
| `extensions/med_ex_opus/` | Concrete `MedEx.Opus.Provider`, operation state and external packet-framed encoder |
| `extensions/med_ex_rtc/` | Concrete `MedEx.RTC.Provider`: send-only peer, owner lease, freshness, negotiation and cleanup |
| `examples/standalone_owner/` | Example host-owned scheduling, independent OS root custodian, retirement, replay and verification |
| `qualification/` | Independent current-format reader, golden vectors, ordering model, fault fixture and reconnect benchmark; not production code |

`SignalFormat` can validate a format before a stream identity exists. Its
`from_stream/1` validates a stream, while `StreamSpec` delegates format rules
back to the format module; this is validation reuse, not a runtime ownership
cycle. `RecordingPlan.preflight/1` runs the shared planning code without a
writer or a root allocation. `RootAuthority` checks proofs; it is not the
host's root owner or a lock server.

### Runtime and higher-level integration

This is a host integration pattern, not a service shipped by the SDK. The host
provides source authentication, application protocol, transport credit,
root custody, an explicit writer owner and event persistence. The derived media
branch is optional; a separate OS process boundary is necessary when native
media failure must not affect authoritative work.

```mermaid
flowchart TB
  Source[Source / retained records] --> Adapter[Host protocol and authentication]
  subgraph Auth[Authoritative host BEAM]
    Adapter --> Owner[Host stream owner / one checkpoint timer]
    Owner --> Plan[Pure SDK validation and planning]
    Owner --> Writer[Temporary StreamWriter per fence]
    Guard[Host OS root custodian] -->|checked proof| Writer
    Writer --> File[Storage.File]
    Adapter --> Events[Host-owned event persistence]
    Read[Host-authorized verification / playback] --> File
  end
  File --> Disk[(Trusted local root: v4 chunks and indexes)]
  File -->|durable Receipt| Writer
  Writer -->|exact Receipt| Owner
  Owner -->|authorized ACK| Source
  Adapter -. derived bounded rendition .-> Media
  subgraph Media[Optional media OS BEAM]
    Encode[Opus Port provider] --> Peer[RTC provider]
  end
  Peer -. disposable RTP .-> View[Viewer]
```

The event-only path uses typed SDK values and host persistence, not an empty
waveform writer. A media viewer cannot acknowledge recording progress. The
host decides how to schedule, authenticate, retain and deliver events. The
[host integration guide](host_integration.md) specifies the root-proof messages
and owner lifecycle. For a concrete multi-application integration of these
boundaries, see the downstream
[architecture guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/architecture_and_roadmap.md).

### Recording lifecycle: volatile, durable, terminal and verified

```mermaid
sequenceDiagram
  participant H as Host owner
  participant W as StreamWriter
  participant F as Storage.File
  participant D as Local filesystem
  H->>W: Open with fence, owner, root proof and deadlines
  H->>W: push or record_gap
  W-->>H: Staged (volatile cursor and pressure)
  Note over H,W: Host schedules oldest pending group; no autonomous flush
  H->>W: Explicit checkpoint (admit_by, wait_until)
  W->>F: Commit exact immutable group
  F->>D: Append MEC4 metadata and native payload
  F->>D: Sync current chunk
  D-->>F: Conclusive barrier result
  F-->>W: Receipt
  W-->>H: Durable Receipt (not source authority)
  H->>W: Drain exact cursor and finish or interrupt
  W->>F: Terminal append and close
  F-->>H: Closed (terminal recorded)
  H->>F: After quiescence, reconcile_terminal
  F->>D: Independently verify and install exact index
  F-->>H: Verified terminal evidence
```

A conclusive refusal is not an unknown outcome. Unknown open/checkpoint/terminal
results retire the actual resource handle without flushing; no replacement
is admitted before actual quiescence and confirmed prefix. The owner enforces
admission separately from outcome waiting. `Storage.Transfer` is adopted before
validating its business result so an invalid result cannot leave retirement
using a stale handle. `Usage` fields are checked, not just the struct tag.

### Revision-4 storage, predecessor proof and range reads

```mermaid
flowchart LR
  subgraph A[Old fence - read only after retirement]
    A1[Chunk 1: MEH4 + MEC4 records] --> A2[Chunk 2: MEH4 + MEC4 records]
    A2 --> B[Exact verified predecessor record boundary]
  end
  subgraph N[Fresh successor fence]
    N1[MEH4 identity / predecessor reference] --> N2[MEC4 new checkpoint records]
    N2 --> T[MEC4 terminal record]
  end
  B -. exact sibling reference .-> N1
  T --> V[Independent terminal reconciliation]
  V --> I[Canonical schema-4 index]
  I --> R[Authorized verified range read]
  A2 -. native byte range .-> R
  N2 -. native byte range .-> R
  R --> WAV[Descriptor-derived WAV projection if requested]
```

Each bounded append contains its metadata and native payload. A normal
checkpoint needs one chunk sync. Rollover first writes/syncs the next preamble
and directory; it consumes no generation. Segments identify fence, chunk,
record/payload offset, byte size and exact digest; they are not separate PCM
files. Terminal reconciliation must verify the exact chain and install the
index; a live prefix cannot have one. See [Current format](current_format.md)
for the byte layout, canonical identities, hash domains and worked vector.

```mermaid
flowchart TD
  U[Unknown effect or orderly retirement] --> Q{Actual quiescence proved?}
  Q -->|No| Hold[Retain ownership / capacity; no successor]
  Q -->|Yes| P{Same root and verified prefix stamps match?}
  P -->|Yes| W[Warm retire_with_prefix and exact handoff]
  P -->|No or uncertain| C[Cold recovery: verify full chain and known receipts]
  C --> CF[Confirm referenced chunk and directory barriers]
  W --> X[Exact confirmed prefix]
  CF --> X
  X --> Z[Prepare successor reference and aggregate closure reserve]
  Z --> A[Authorize fresh fence / publish preamble]
```

Warm handoff is an in-memory proof valid only under the same root incarnation
and unchanged sealed chunk stamps. No historical reads, links or syncs are
required on the proved warm path; the [reconnect benchmark](releasing.md#reconnect-benchmark)
requires actual counts. Cold proof remains proportional to referenced history.
The read-only root proof does not track a writable caller, and cannot clear
an existing writable obligation. Verified reads need a caller-selected index
cap and host authorization before each read. The OS lock is external to the
SDK; its node-local attempt lock is not distributed fencing.

### Independent media lifecycles

```mermaid
flowchart LR
  H[Host media owner] --> O[Opus.Provider: bounded operation / incarnation]
  O --> C[External C encoder process]
  C -->|packet4 result| O
  O -->|matched encoded packet| H
  H --> R[RTC.Provider: peer lease plus packet freshness]
  R --> E[ExWebRTC peer]
  E --> Net[RTP receiver]
  H -->|close request| R
  R --> Q{Positive cleanup witness and provider exit?}
  Q -->|Yes| Done[Confirmed close]
  Q -->|No| Unknown[Unknown outcome / retain capacity]
```

The Opus 0.4.0 production archive is unchanged. RTC 0.3.2 uses a distinct
three-second close budget and an atomic completion witness; peer/provider
process death alone is insufficient. The host owns signaling, grant policy,
media clocks and resource retirement. Already submitted packets may emerge
after expiry. See the provider READMEs for exact APIs, bounds and real native
receiver/decoder qualification.

## Architecture by release

Historical views are for contributors locating earlier designs, **not**
compatibility instructions. Source references below are tags in the repository
history; earlier package projections may have different commits. The current
SDK does not read or write prior formats. See the [changelog](../CHANGELOG.md)
for historical change details and the current technical contract for supported
interfaces.

| SDK source release | Architecture at that release | Boundary change |
|---|---|---|
| `v0.1.0` | Indexed mono browser PCM to content-addressed WAV; built-in live media | One capture application with independent monitoring branch |
| `v0.2.0` | Pure Core + Capture; StreamWriter, revision-1 typed contracts and legacy WAV path | Optional media packages split out but still depended on base / provider facades |
| `v0.2.1` | Same two recording paths | Descriptor identity and manual checkpoint mode; typed status/segment fixes |
| `v0.3.0` | Same composed base and provider ports, standalone CLI | Opus Port instead of Membrane; independent native/provider lifecycle qualification |
| `v0.3.1` | Revision-1 topology retained | Receipt identity/progression, preview failure and provider build/cleanup hardening |
| `v0.4.0` | Sole StreamWriter and journal/index path; API/control revision 2 | Legacy capture, browser assets and provider facades removed; independent direct providers |
| `v0.5.0` | API 3, schema-3 journal/index, Staged/Receipt/Closed | Explicit scheduling, separate admission/wait deadlines; host RPC; independent verification |
| `1208bdb` (0.6.0 candidate) | API 3 with v4 authenticated chunks and exact ranges | Pure planning/format extraction, proof-specific reads, no historical copy, warm/cold handoff |

### 0.1.0 — single capture application

```mermaid
flowchart LR
  S[Browser PCM] --> C[MedEx.Capture]
  C --> W[Content-addressed WAV evidence]
  C -. independent live branch .-> P[PreviewEncoder / Preview]
  P --> R[WebRTC listener]
```

The original code grouped capture, evidence, WAV validation, browser assets and
preview in the base package. Native codec/RTC dependencies were present there.

### 0.2.0–0.3.1 — composable SDK with compatibility path

```mermaid
flowchart TB
  H[Host] --> W[StreamWriter]
  H --> L[Legacy Capture / WAV]
  subgraph B[Composed base]
    W --> J[PCM objects + journal / index]
    W --> Core[Pure stream / frame / event / clock contracts]
    L --> Core
    L -. preview facade .-> F[Provider behaviours]
  end
  O[Optional Opus] --> F
  R[Optional RTC] --> F
```

The `v0.2.1` manual mode gave the host ownership of checkpoint flushes; it was
not yet the API-3 Staged/Receipt/Closed contract. `v0.3.0` switched the Opus
implementation to an external Port and improved source/installed verification.
`v0.3.1` retained the topology, with stronger receipt and cleanup checks.

### 0.4.0 — one recording path

```mermaid
flowchart LR
  H[Host protocol / browser assets / authority] --> W[StreamWriter]
  W --> J[Immutable object journal and verified index]
  W --> C[Pure Core: typed Receipt and RecordingLimits]
  H -. direct concrete API .-> O[Opus package]
  H -. direct concrete API .-> R[RTC package]
```

The old WAV capture service and base media facades were removed. The base
retained its technical control-wire revision 2 at this point. The media
packages no longer depended on it or each other.

### 0.5.0 — explicit durable progress

```mermaid
flowchart LR
  H[Owner schedules checkpoint] --> S[Staged: volatile]
  S -->|explicit group| R[Receipt: durable only]
  R -->|explicit drain and finish| C[Closed: terminal recorded]
  C -->|independent reconciliation| I[Verified schema-3 index]
  S -. uncertain effect .-> Q[Retirement and quiescent recovery]
```

This release removed SDK RPC encoding and automatic flush, separated deadlines
and reserved aggregate closure capacity. The independent standalone owner and
cross-language verification became explicit examples of the same contract.

### 0.6.0 — current storage and ownership consolidation

```mermaid
flowchart LR
  subgraph Old[0.5.0 physical storage]
    J[Journal records] --> O[Separate PCM objects]
    J --> P[Materialized predecessor history]
  end
  subgraph New[0.6.0 physical storage]
    C[Authenticated inline MEH4 / MEC4 chunks] --> R[Exact sibling ranges]
    C --> V[Root-bound warm proof or independent cold scan]
  end
  Old -. replace physical layout, preserve API 3 .-> New
```

The earlier 0.6.0 review at `7a71d5a` described the pure planning/format/root
proof extraction and actual resource-retirement fixes. The supplied HEAD adds
the v4 storage redesign, including explicit chunk rolling, range verification,
closure reserve and exact predecessor identity. The diagrams above describe
that current implementation, not the earlier revision-3 candidate. MedEx API
revision, wire framing and durable receipt did not change to 4.

## Verification and architectural limits

Source-level extraction or improved bounded accounting is not a measured RSS,
throughput or latency improvement. Check the exact current source and installed
artifact separately. In particular, exercise malformed transferred handles,
unknown effects, root loss and path replacement, roll/terminal faults, exact
predecessor retention, and RTC close evidence. The independent v4 reader and
vectors are conformance tools. The [release guide](releasing.md) identifies
selected source, package and real native gates; [power-loss qualification](power_loss_qualification.md)
is a separate disposable guest test, not a physical host power cut. No old
reader, additional backend or distributed writable ownership is supplied.
