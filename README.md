<p align="center">
  <img src="assets/med_ex.svg" alt="MedEx logo" width="200" />
</p>

# MedEx

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_ex"><img src="https://img.shields.io/badge/GitHub-nshkrdotcom%2Fmed__ex-345366" alt="GitHub repository" /></a>
  <a href="https://github.com/nshkrdotcom/med_ex/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
</p>

MedEx 0.5.0 is an Elixir SDK for source-preserving waveform and measurement
acquisition. It provides pure stream/frame/event contracts, a single fenced
StreamWriter and immutable journal/index verification. The host supplies
identity, authorization, exclusive root ownership and clinical interpretation.

## Packages

| Package | Version | Build | Runtime purpose |
|---|---|---|---|
| med_ex | 0.5.0 | Weld package projection | Technical contracts and durable streams |
| med_ex_opus | 0.4.0 | Direct Mix | One owner-bound encoder and native Port |
| med_ex_rtc | 0.3.1 | Direct Mix | Concrete owner-bound WebRTC/RTP peer |

The optional providers have no dependency on this base package or on each other.
The base starts no recording or media service and contains no browser assets.

```elixir
def deps, do: [{:med_ex, "~> 0.5.0"}]
```

Use Elixir ~> 1.20; the checked-in toolchain pins Elixir 1.20.5 and OTP 29.1.2.
See `.tool-versions` for exact development tooling. SDK API revision is 3.
Journal and index identity are current v3; MEX1 and MEJ1 retain their binary
encoding and hash domains. Fabric owns its acquisition protocol; no RPC codec
or Fabric message vocabulary is part of this SDK. RTC 0.3.1 separates peer authority lifetime from packet freshness.

## Recording

1. Establish exclusive OS ownership of a trusted artifact root, source identity
   and a unique fence. Call pure `StreamWriter.preflight/1` before allocation.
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

A submitted timeout makes that writer unusable for further recording. Retire
without flushing, prove actual resource quiescence, confirm the surviving prefix
and import it into a distinct successor. No timer, caller kill, guessed truncate
or unverified file can stand in for that proof.

The complete [standalone owner](examples/standalone_owner/README.md) is shipped
with the base package. It has one ordinary Hex dependency, no Fabric code,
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
clinical readiness are separate claims.

## Development and qualification

The SDK root remains the real combined `med_ex` application. Its ordinary
matrix is `.`, `extensions/med_ex_opus`, and `extensions/med_ex_rtc`. Quality
also compiles/tests `core/med_core`, `core/med_capture` and `tools/maintainer`
independently, then checks compiled ownership and public API boundaries.
`mix test core/med_capture/test/stream_writer_test.exs:42` targets only the SDK
root; it never forwards that path into either provider. Blitz is source-only
development tooling, excluded from the Weld package's dependencies and files.

## Root command contract

Both repositories expose the following source-development commands. They use
released Blitz 0.5.0 with advisory CPU and memory admission based on the
available host resources. No fixed project-worker cap or scheduler override
is imposed by the workspace runner.

| Command | Default behavior |
|---|---|
| `mix setup` | Fetch genuine root tooling first, then each real project's dev/test/prod dependencies; no upgrade-all. |
| `mix test` | Run all ordinary application suites once, with test compilation and warnings as errors. |
| `mix credo` | Strict Credo in every real application, with exact nonempty source-inventory comparison. |
| `mix dialyzer` | Analyze each real application's nonempty own BEAM inventory using its existing PLT context. |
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
start PostgreSQL, HAPI, TURN, browsers, physical ENOSPC or long capture runs.

The implementation environment lacked Elixir/Mix. The command contract and new
Elixir regressions require real workstation compilation and execution before
release; no source documentation asserts an unobserved passing gate.

- [Technical contract](guides/technical_contract.md)
- [Stream recording](guides/stream_recording.md)
- [Durability](guides/durability_and_guarantees.md)
- [Host integration](guides/host_integration.md)
- [Source and package development](guides/source_development.md)
- [Release gates](guides/releasing.md)
- [Architecture](guides/architecture_and_roadmap.md)

See [CHANGELOG.md](CHANGELOG.md).

**License:** [MIT](LICENSE).
