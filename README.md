<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_ex/main/assets/med_ex.svg" alt="MedEx logo" width="200" />
</p>

> **Reliability candidate status:** partial source implementation only. Release is blocked; compilation and qualification are not established. See the paired Fabric engineering handoff and reliability ledger. Historical assessments below are not evidence for this candidate.

# MedEx

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_ex"><img src="https://img.shields.io/badge/GitHub-med__ex-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_ex/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/med_ex"><img src="https://img.shields.io/hexpm/v/med_ex" alt="med_ex Hex version" /></a>
  <a href="https://hexdocs.pm/med_ex/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="med_ex HexDocs documentation" /></a>
</p>

**Measurements, Events & Devices**

MedEx is a high-integrity Elixir SDK for waveform acquisition, measurement and
status events, durable recording, verification and device integration. It
preserves native source values and supplies typed technical contracts, clock
alignment, device-control reconciliation and a fenced stream writer with
independently verifiable journals and indexes. Hosts own source identity,
authorization, exclusive filesystem ownership, event retention and domain
interpretation. Independent optional packages provide Opus encoding and
WebRTC/RTP transport.

Originally developed for medical instrumentation, MedEx is used by
[Med Fabric](https://github.com/nshkrdotcom/med_fabric), a reference host for
clinical acquisition, review and observation delivery. The same primitives
apply to industrial monitoring, scientific instrumentation, robotics, energy
systems and other connected-device applications.

> **Release stability.** The 0.7.0 candidate combines revision-4 append storage with the
> revision-3 SDK receipt, wire, and ownership contracts into a stable architecture. Major
> breaking changes to these core interfaces are expected to be significantly
> less frequent going forward.

## Packages

The table describes the current source targets; Hex badges reflect registry versions.

| Package | Target version | Build | Runtime purpose |
|---|---|---|---|
| [med_ex](https://hex.pm/packages/med_ex) | 0.7.0 | Weld package projection | Technical contracts and durable streams |
| [med_ex_opus](https://hex.pm/packages/med_ex_opus) | 0.4.0 | Direct Mix | Owner-bound Opus encoder |
| [med_ex_rtc](https://hex.pm/packages/med_ex_rtc) | 0.3.2 | Direct Mix | Owner-bound WebRTC/RTP peer |

The optional providers have no dependency on this base package or on each other.
The base starts no recording or media service and contains no browser assets.

```elixir
def deps, do: [{:med_ex, "~> 0.7.0"}]
```

Use Elixir `~> 1.20`. The source toolchain pins Elixir 1.20.5-otp-29, OTP 29.1.2 and Node 24.19.0
in `.tool-versions`. SDK API revision 3 uses storage schema v4: bounded MEH4/MEC4
append chunks, chunk-range segments and schema-4 indexes. MEX1 wire framing and
nine-field receipt semantics remain unchanged. The integrating host owns its
acquisition/control protocols, RPC encoding, source authentication and policy.
RTC 0.3.2 separates peer authority
from packet freshness.

## Recording

1. Establish exclusive OS ownership of a trusted artifact root, source identity
   and a unique fence. Call pure `RecordingPlan.preflight/1` before allocation.
2. Open one writer with an explicit owner, root owner and absolute monotonic
   `admit_by` and `wait_until` deadlines. Admission and waiting are distinct.
3. Stage frames or gaps. `MedEx.Staged` reports a volatile cursor, group pressure
   and oldest pending time. Staging, duplicate checks and discard perform no
   durable mutation. There is no autonomous writer timer or implicit flush.
4. Let the owner use pure `MedEx.CheckpointSchedule` to arrange a single deadline
   and commit one bounded group. Only the nine-field durable `MedEx.Receipt`
   supports acknowledgment and source reclamation.
5. Drain the exact final cursor and close with `finish/3` or `interrupt/4`.
   `MedEx.Closed` proves a terminal record, not independent verification. After
   actual quiescence, use `Storage.File.reconcile_terminal/2` to verify and
   install the exact current index. An open recovered prefix has no index.

If a submitted operation times out, retire the writer without flushing. Before
opening a distinct successor, establish actual resource quiescence and confirm
the surviving durable prefix. A quiescent same-root `retire_with_prefix/3` result
can hand off verified history without rereading or copying its waveform bytes.
Successors reference exact sibling-fence chunk boundaries. Killing a caller, waiting on a timer or truncating
a file does not prove that an outstanding storage operation has stopped.

The complete [standalone owner](https://github.com/nshkrdotcom/med_ex/blob/fd7f9d408022bdbaf04c5f01888b96d3c71e4df9/examples/standalone_owner/README.md)
is shipped with the base package. It is an independent Mix consumer with one
ordinary Hex dependency,
multichannel recorded-input capture, event-only values, explicit timer ownership,
pressure handling, unknown-outcome recovery and verified WAV export:

```sh
cd examples/standalone_owner
mix deps.get
mix test --warnings-as-errors
mix run capture.exs -- /service-owned/new-recording
```

`tools/cli_recorder.exs` runs the same recorded-input example from the SDK checkout.
The independent Python reader and cross-language vectors live under `qualification/` and
`core/med_core/test/fixtures/current_format/`; see the
[current format specification](guides/current_format.md). They are qualification
tools, not an additional production recorder or reader for earlier formats.

Use fresh current namespaces. No historical reader, compatibility layer or
automatic data reset exists. Software qualification, physical durability and
suitability for a particular deployment are separate claims. A disposable
[guest power-loss test](guides/power_loss_qualification.md) is not a physical
host power-cut test.

## Guides

- [Technical contract](guides/technical_contract.md)
- [Stream recording](guides/stream_recording.md)
- [Durability](guides/durability_and_guarantees.md)
- [Host integration](guides/host_integration.md)
- [Source and package development](guides/source_development.md)
- [Release gates](guides/releasing.md)
- [Disposable VM power-loss qualification](guides/power_loss_qualification.md)
- [Architecture, runtime diagrams and release evolution](guides/architecture_and_roadmap.md)
- [Current format](guides/current_format.md)
- [Product scope](guides/product_horizon.md)

## Development and qualification

The SDK root is the combined `med_ex` application. Its ordinary
matrix is `.`, `extensions/med_ex_opus`, and `extensions/med_ex_rtc`. Quality
also compiles/tests `core/med_core`, `core/med_capture` and `tools/maintainer`
independently, then checks compiled ownership and public API boundaries.
`mix test core/med_capture/test/stream_writer_test.exs:42` targets only the SDK
root; it never forwards that path into either provider. Blitz is source-only
development tooling, excluded from the Weld package's dependencies and files.

### Root command contract

The SDK source-development commands use
released Blitz 0.6.0 with advisory CPU and memory admission based on the
available host resources. No fixed project-worker cap or scheduler override
is imposed by the workspace runner.

| Command | Default behavior |
|---|---|
| `mix setup` | Fetch root tooling first, then each application's dev/test/prod dependencies; no upgrade-all. |
| `mix test` | Run all ordinary application suites once, with test compilation and warnings as errors. |
| `mix credo` | Strict Credo in every application, with exact nonempty source-inventory comparison. |
| `mix dialyzer` | Analyze each application's own nonempty BEAM inventory using its existing PLT context. |
| `mix quality` | Format, warning-free dev/test compile, ordinary tests, strict Credo, Dialyzer and docs; include private boundary/root tooling checks. |
| `mix docs` | Build root overview and application documentation with warnings as errors. |

Use `mix setup --locked` only after real locks are resolved; it adds
`deps.get --check-locked`. `mix quality --release` adds warning-free production
compilation. `mix quality --project PATH` repeats only an affected project;
`mix test --project PATH -- test/file_test.exs:42 --seed 0 --max-cases 2` forwards
native test arguments to that project. Native leaf commands remain available
from the leaf directory. Quality/setup reject stray arguments. Root Credo is
always strict; use a native leaf task for deliberately focused lint.

Each project owns its dependency, build, lock and PLT paths. Unset inherited
`MIX_EXS`, `MIX_BUILD_PATH`, `MIX_BUILD_ROOT` and `MIX_DEPS_PATH`.
The root runner invokes native tasks without recursive aliases; startup tests
exercise fetched-but-uncompiled dependencies and real Blitz failure propagation.
A missing expected suite, empty BEAM set or incomplete Credo inventory fails.
Cold PLTs can be slow; valid PLTs are not forcibly rebuilt. Root commands do not
provision native relay inputs or physical filesystem fault fixtures.

These commands require the pinned toolchain and must be executed before release
qualification can be claimed. The [release gates](guides/releasing.md) specify
the additional installed-artifact and native checks.

See [CHANGELOG.md](CHANGELOG.md).

**License:** [MIT](LICENSE).
