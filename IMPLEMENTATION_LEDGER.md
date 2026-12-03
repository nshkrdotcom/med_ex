# med_ex: implementation and qualification ledger

## Current checkpoint — 00045, 2026-12-02

The current no-runtime review starts at `d8e64ad` on `release/0.6.0`.
The initial-authoring record below is retained as history, not current status.
The supplied chronological worklogs `00040`–`00043` report intervening local
qualification. In particular, Fabric now ships the manifest `/6` cap and the
Preview ETS repairs that the historical record still describes as gated.

This pass fixes malformed public typed-value rejection, storage-handle adoption
through rejected results, adapter usage validation and retained payload/history
allocations. It removes the duplicate chunk constructor and unused journal
ceiling accessor. Independent tests use OTP trace sessions, private roots and
causal teardown barriers; real global/native/physical assertions stay serial.
The original Opus tree, all fixture/SVG bytes, versions and locks are unchanged.

The complete `00045` handoff records the combined worklog, state-machine review,
static checks, exact local commands and archive identities. This revised source
has **NOT RUN** Elixir formatting, compilation, ExUnit, Credo, Dialyzer or native
qualification. The earlier SDK release proof cannot qualify these changes.
Run a fresh selected base SDK release lane before either selected Fabric lane.
Original Opus 0.4.0 signed provenance and approved prebuilt SRTP expectations
remain **BLOCKED / NOT RUN**; no substitute provenance was generated.

## Historical initial-authoring record

All dates, source dispositions and execution counts below refer to that earlier
authoring snapshot. Consult the current checkpoint and supplied chronological
handoff before using them as a present-day work queue or qualification result.

Authoring date: 2026-12-02. Pinned parent: `b55724ea3c48fe570e4e45bfe4eae954d70703c0`.
Authoritative input: revised docset README and `04_implementation_docset/` (revision5).
The docset is not replaced by this implementation status record.

## Qualification limits and decisions

Source authoring is complete for the independent changes recorded below.
Runtime qualification is **BLOCKED / NOT RUN** on the authoring host. No Elixir,
OTP, PostgreSQL, generated Weld artifact, new lock, release archive checksum,
installed consumer result or release receipt was manufactured. No commits,
tags, publication or deployment were performed by the authoring agent. This
ledger records a source diff against the pinned parent; the local reviewer must
record the actual subsequently committed heads and qualification outputs.

The six public package decisions are med_ex 0.6.0, med_ex_opus 0.4.0 unchanged
production behavior, med_ex_rtc 0.3.2, and mf_exam/mf_handheld/mf_preview 0.5.0.
The original Opus archive needs authenticated original release evidence. A
proved native fix may instead justify 0.4.1 with an atomic requirement/matrix
and Preview handling change. Two artifacts remain Weld compositions; four are
direct Mix packages. Domain/Store/Interop and both maintainers remain private.

A12 remains blocked: production Store.manifest/5 and Manifest.promoted/5 are
single retained implementations until PG18/Postgrex proves a safe text limit.
The candidate /6 query exists only in test instrumentation. There is no cap
constant, compatibility wrapper or alternate production path. After the actual
maximum legal-shape/resource proof, atomically implement both /6 replacements
and callers/installed exports, remove the old exports and test substitution,
and requalify playback accounting. The candidate 128 MiB bound is not declared
qualified. All independent read-pool, FD/index bound and deadline changes ship.

Opus busy handling, Feed/Gateway ETS repairs and readiness alternatives remain
evidence-gated. Actual-characterization harnesses are authored; no speculative
production repair is inferred from a source parse. Mandatory RTC **and Preview**
close changes and explicit-context expiry cleanup are implemented regardless of
the eventual Opus decision. Source instrumentation reports its actual modified
source/BEAM identities at runtime; it is not installed-candidate evidence.

The authoring host was Linux 6.18.64 x86_64/glibc 2.41, Python 3.12.16,
Node 24.22.3, npm 11.19.1, Bash 5.2.37, GCC 14.2.0, Git 2.56.1 and jq 1.7.
Node was not the project pin. erl/elixir/mix, PostgreSQL, Docker, Coturn and
shellcheck were unavailable. Pinned host remains OTP 29.1.2,
Elixir 1.20.5-otp-29 and Node 24.19.0. Distro recipes are authored, not
fresh-image qualification results. Preflight readiness and behavioral proof
are separate. Missing runtime inputs do not turn unrun tests into passes.

## P0–P7 source disposition

| Phase | Actual source change and verification boundary |
|---|---|
| P0 | Exact baseline, refs and all29 docset checksums verified; baseline short Python/C tests passed. Original runtime baseline NOT RUN. |
| P1 | Added pure SignalFormat, content-only MeasurementEvent validation and RecordingPlan; moved format width/public preflight ownership; FrameV1.bind/3 validates already-bound media without descriptor rehash. Migrated core/capture/examples/Fabric callers; preserved validation ordering and golden bytes. Added parity, error, full-coordinate, hash-trace and no-IO tests. |
| P2 | Shared strict EffectiveUID behavior and RootAuthority caller-preserving proof; Storage and standalone root distinguish tracked effects from immutable reads. Added malformed/local/dead/remote/timeout/token/root tests; no extra root service. |
| P3 | Fabric implements the explicit Store capability; SDK RootAuthority and RecordingPlan support those migrated consumers. No Store or clinical dependency added to SDK. |
| P4 | Bounded explicit index-reader limit with positive caller cap, trusted-root/read-mode semantics and same physical checks; standalone cap stays256MiB. Fabric owns HTTP admission/deadline/resource decisions. |
| P5 | RTC0.3.2 handle carries one atomic completion cell set only by matching PC DOWN; public close uses one3s budget and exact Provider monitor; negotiation retains10s cutoff, two1s physical stop waits and13s outer watchdog. Added real receiver, unknown/repeat-close and source-barrier faults. Opus production source/C/VERSION unchanged; real ERTS busy-driver, pressure/lifecycle and decoder input tests authored. |
| P6 | Fabric-local changes remain outside SDK; native/RTC characterization supplies the exact media cleanup evidence used by Preview. No freshness/authorization optimization. |
| P7 | Scoped SDK release graph and preflight, strict per-origin artifact verifier, source-proof verifier, shared signed staging registry, selected candidate sync/build, original released Opus preservation, own maintainer/Weld helper, native preparation/default+private SRTP harness, owned ENOSPC and updated contracts/docs/changelogs. Shared tooling stays outside published payloads except intentionally packaged SDK docs/example. |

## Breaking API and caller audit

| Retired or changed contract | One current replacement and proof entry point |
|---|---|
| StreamSpec.bytes_per_value/1 | SignalFormat.bytes_per_value/1; all core/Fabric width callers migrated; installed negative export check. |
| StreamWriter.preflight/1 | RecordingPlan.preflight/1; private Storage.Preflight kernel retained; both real fence sizes and malformed/predecessor/budget cases. |
| Storage.File.read_verified_index/3 | read_verified_index/4 with explicit positive cap; SDK standalone256MiB and Fabric16MiB policy remain separate. |
| Duplicate host-specific UID parser | SDK Storage.EffectiveUID.resolve/0; no caching/PATH lookup; external host modules removed in Fabric. |
| Raw root request clients | RootAuthority.request/2 and check/3; request_read/2 is internal to SDK readers; no minting of lock authority. |
| Per-frame descriptor revalidation in Fabric binding | FrameV1.bind/3 after immutable registration validation; public StreamCursor validation remains strong. |
| RTC close success from liveness-only assumptions | Atomic handle proof plus exact PC/Provider DOWN; unknown cleanup remains unknown on repeat. |

`build_support/public_api.exs` registers public/internal exports explicitly.
Direct and prepared architecture checks and the installed role checks must run
locally. Tree-sitter/text search cannot establish compiled export parity.
No baseline source file is deleted from this repository.

## Actual available checks

| Command / scope | Actual exit / result |
|---|---|
| bash build_support/qualify_projects.sh sdk --fast --checks-only | exit 0; 90 tests across 10 independent commands; no skipped required short command |
| python3 test/qualification_command_test.py | exit 0; 4 tests passed (native/service fixtures only where explicitly documented) |
| python3 test/receipt_fixture_test.py | exit 0; 2 tests passed (native/service fixtures only where explicitly documented) |
| python3 test/qualify_projects_test.py | exit 0; 7 tests passed (native/service fixtures only where explicitly documented) |
| python3 test/prepare_candidates_test.py | exit 0; 9 tests passed (native/service fixtures only where explicitly documented) |
| python3 extensions/med_ex_opus/test/build_test.py | exit 0; 18 tests passed (native/service fixtures only where explicitly documented) |
| python3 extensions/med_ex_opus/test/native_io_test.py | exit 0; 13 tests passed (native/service fixtures only where explicitly documented) |
| python3 extensions/med_ex_opus/test/decoder_input_test.py | exit 0; 4 tests passed (native/service fixtures only where explicitly documented) |
| python3 build_support/host_inputs_test.py | exit 0; 22 tests passed (native/service fixtures only where explicitly documented) |
| python3 build_support/release_launcher_test.py | exit 0; 7 tests passed (native/service fixtures only where explicitly documented) |
| python3 build_support/stage_srtp_payload_test.py | exit 0; 4 tests passed (native/service fixtures only where explicitly documented) |
| python3 -m unittest discover -s qualification -p 'test_*.py' | exit 0; 16 tests passed |
| node --test qualification/golden_vectors_test.mjs | exit 0; 5 tests passed |
| python3 qualification/check_ordering_model.py | exit 0; finite permit361/1776, pressure14748/39506, stream405723/1310735 states/transitions (earlier actual execution) |
| git diff --check | exit 0 in both repositories |
| Pinned-byte and shared-helper comparison using Git blob bytes + SHA-256 | 26 SDK +25 Fabric preserved baseline paths; all original locks/SVGs checked;13 shared pairs byte-identical |
| All six host_inputs.py preflight --repo REPO --package NAME --evidence NEW_DIR | each exit2/unmet_prerequisites; qualification_receipt=false; no successful runtime/mount/native release proof |
| Changed-document relative Markdown link audit | 21 SDK and31 Fabric links initially checked; zero missing targets; new measurement guide links separately verified |
| Complete source inventory / six-package version and metadata declaration audit | PASS; 226 SDK and354 Fabric files including ledgers,200/313 pinned baseline tracked files, only3 specified Fabric deletions; no forbidden cache/secret filenames, no source symlinks. Actual Hex/Weld payload build remains NOT RUN. |
| Every source file: tree-sitter Elixir / bash -n / Python compile / node --check | {'elixir': 132, 'shell': 14, 'python': 17, 'javascript': 1, 'json': 4}; 0 syntax errors. Not BEAM compile/formatter/runtime proof. |

The original SDK short aggregate passed 4+2+7+3+18+13 tests; the original Fabric
short aggregate passed docs-hook1, browser116, native orchestration14 and soak
verifier7. All six actual selected host preflights returned2 with unmet inputs
and no qualification receipt. Independent C/OpenSSL/system-decoder probes ran;
actual system libopus1.5.2 decoded fixed `f8fffe` to960 samples. These do not prove
native encoder, RTC, browser media or physical cleanup. Tests with fake external
tools explicitly test orchestration, never claim real host readiness.

Real dependency source review included supplied ExWebRTC0.18.0/ExRTP0.4.1;
locked Bundlex1.5.9/ex_libsrtp0.7.5/Membrane provider0.2.4 and pinned
Phoenix1.8.17/LiveView1.2.15 and Plug1.20.4/Bandit1.15.0/ThousandIsland1.6.0
sources were also inspected. RTC stats is a local sender-order fence, not remote
delivery. Pinned HTTP response handoff review is in Fabric integration support;
HTTP/1 synchronous send and HTTP/2 queue completion do not prove remote receipt. Both native SRTP routes remain local
runtime gates with independently frozen actual payload proof.

## Source size and mutable-resource audit

Text-line counts below include comments and blank lines. Tests include textual
fixtures/support; binary files are excluded. Build/qualification scripts are
separate from production source. This ledger is excluded to avoid a recursive
size report. Added/deleted are actual line differences, including new files.

| Category | Parent lines | Revised lines | Added | Deleted | Net |
|---|---:|---:|---:|---:|---:|
| build and qualification | 6203 | 9171 | 3475 | 507 | +2968 |
| documentation | 1945 | 2185 | 480 | 240 | +240 |
| examples | 113 | 118 | 7 | 2 | +5 |
| metadata and assets | 1100 | 1108 | 10 | 2 | +8 |
| production source | 7612 | 7877 | 475 | 210 | +265 |
| tests and fixtures | 8997 | 11085 | 2126 | 38 | +2088 |

The following are **lexical declaration/call-site counts** in production
`core|apps|extensions` lib/C sources, not measured live high-water counts.
Runtime process/mailbox/ETS/FD/Port/memory maxima remain required local evidence.

| Declaration / call | Parent | Revised |
|---|---:|---:|
| module declarations | 39 | 42 |
| GenServer/Supervisor/Task/Agent start_link call sites | 3 | 3 |
| spawn/spawn_link/spawn_monitor call sites | 1 | 1 |
| ETS creation call sites | 0 | 0 |
| Port.open call sites | 2 | 2 |
| atomics.new call sites | 1 | 2 |

SDK adds three modules (pure SignalFormat, pure RecordingPlan and synchronous
RootAuthority client), no application or production process. RTC adds one
per-handle atomic completion cell for physical close proof. Fabric removes two
UID modules and their duplicate native Port.open sites; equivalent execution
uses the existing shared SDK implementation, so this is not a measured reduction
of live child count. Playback adds a bounded two-entry reservation map/monitors
inside the existing root owner, and finalization adds deadline/reconciliation
fields inside existing owners. No new production process, ETS table, database
table, Port provider or runtime dependency edge is introduced. Private
qualification helpers may create explicitly owned test services/children.
No lock or dependency version outside declared requirements is guessed.

## Preserved bytes

Every path below was compared against the exact pinned parent, including unchanged locks.

| Path | Actual unchanged SHA-256 |
|---|---|
| `assets/med_ex.svg` | `ea817c44e9e95bf0b062312c11759cd8fa7e4644518e5d52f4bdf7ef0b1827af` |
| `core/med_core/test/fixtures/current_format/golden/canonical.mej1` | `b902842d21ea6332815c1098ed2f5fd4db6a81e2e0548ce69efd59ae900ec455` |
| `core/med_core/test/fixtures/current_format/golden/descriptor.mej1` | `c6f90b10e0c9b0c403b395d7af15b4d66ee527b03c6f4e4b0c613649c99ba41b` |
| `core/med_core/test/fixtures/current_format/golden/gap.mej1` | `c81f959585318433466734a5521bf4a95892f2270e45052ed2ce26e090590788` |
| `core/med_core/test/fixtures/current_format/golden/measurement.mej1` | `153a3acdbde1436b5c9a9e66c46c765248a9b1c9b8ee0d4dd2685491cfe25897` |
| `core/med_core/test/fixtures/current_format/golden/mex1-u64.bin` | `536458afad18cbc0246c5d2374ccc06db6c2b39d8c897110e61d8d4eb7c59c48` |
| `core/med_core/test/fixtures/current_format/golden/odd-s24.wav` | `be72d080a3d94eea01847c5c1ee4c2cd5ce4a1b2647753a521ac779f13bca7a9` |
| `core/med_core/test/fixtures/current_format/golden/receipt.mej1` | `19542b91ab6f8888ff5ef6a712e2f133c3db836913aa0e9dff3d7150c0bcbad4` |
| `core/med_core/test/fixtures/current_format/golden/status.mej1` | `1286a78b30ac2dcc508fdef3c7487690caf8748383681015e6136884961550b6` |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/a442e366814cb93ac505eec8cab5865457401e5d3fecefd5bcde070d9436dbcc.index.mej1` | `a442e366814cb93ac505eec8cab5865457401e5d3fecefd5bcde070d9436dbcc` |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/c7c029df95ba6baa19602c9581b5b3c18112358e8f3104eaa886944b8aef6a26.pcm` | `c7c029df95ba6baa19602c9581b5b3c18112358e8f3104eaa886944b8aef6a26` |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/stream.mejournal` | `653f8d90273d0efe63f422e8e9a445619f379b241d197143f0c5c678a849e54c` |
| `core/med_core/test/fixtures/current_format/golden_vectors.json` | `60fa4656a9cbaadc8c902b5e2a4a424665ddefc63ade97f6ad8f09fcb4e1382c` |
| `core/med_core/test/fixtures/receipt_vectors_v3.json` | `36abb605ece072b8ad59e47c119975abb0c8bd17921605e707aac74e7d1adae7` |
| `core/med_core/test/fixtures/receipt_vectors_v3.sha256` | `a85d5a59cb4da3d5e831a25c28b7804b448c639f380882d41d705e104418a754` |
| `core/med_core/test/fixtures/wire/metadata.mej1` | `e361d0a2641536a90603f8da87da1eda3c7fd2e42901dc7a7e0134b8b0bcbb52` |
| `core/med_core/test/fixtures/wire/mex1_waveform.bin` | `0aab43aec4adc841231a0d4e8f1629af77da5800efb1e259d69b027fd818a7d7` |
| `core/med_core/test/fixtures/wire/reference_vectors.json` | `d5083d5b9dfd2e8ae565683e319a0c776ba5598e1c0e30fc133a07e2acc7eb93` |
| `examples/standalone_owner/fixtures/SHA256SUMS` | `fb89445904a9d24488f21403900168ab1622dbe162f7b852520238294eff8e55` |
| `examples/standalone_owner/fixtures/source.pcm` | `40bdf3b81fac45a0c0146a2fc7c4a7aa59e89d80332b90270e27370a5611f265` |
| `extensions/med_ex_opus/assets/med_ex_opus.svg` | `ef6ed42ebab6f3e6bd8bd0fa3d2b5f2130f689ba5377d8a5196a6e8d783d5e17` |
| `extensions/med_ex_opus/mix.lock` | `08e091f278bdf2a901a04729447f53aa2c07b5b87b7b31606f9bb0419b3ea5cb` |
| `extensions/med_ex_rtc/assets/med_ex_rtc.svg` | `d3d85ad2070ca10f516407e4b29c3c06be8cf1e9fceae088e5f8474a93d53eb0` |
| `extensions/med_ex_rtc/mix.lock` | `98a2231101fa4aa54aeb935ecbf35f6a74c9ed0535894bd758edfd0c60b2f47e` |
| `mix.lock` | `4b8a10dc3ee5e064438664a2065cc8757ea42c26f2d41e8ded7423deaa7026f8` |
| `tools/maintainer/mix.lock` | `65d48142fa5285aed526391f14fc2d79001d8b326437178071671d29deb9028f` |

These hashes identify baseline source assets/locks, not newly generated release
artifacts. New release lock/archive/Weld identities remain pending actual builds.
Current guides explain exact host/provenance/selected/installed entry points.
All A01–A24 runtime gates remain BLOCKED/NOT RUN; static subchecks above are
not a claim that an acceptance gate requiring runtime behavior has passed.

## Exhaustive path disposition

Pinned tracked paths: 200. Revised files including this ledger: 226. Dispositions: modified 59, new 26, unchanged 141.
Baseline mode is Git mode; revised mode records executable/symlink semantics.
No Git metadata, dependency/build cache, credentials or scratch outputs are part
of the deliverable source tree. Unchanged paths are retained, including dotfiles.

| Path | Disposition | Parent mode → revised mode | Reason |
|---|---|---|---|
| `.credo.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `.gitignore` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `.tool-versions` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `AGENTS.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `IMPLEMENTATION_LEDGER.md` | NEW | `-` → `100644` | P0–P7: actual source disposition, checks and blocked qualification record. |
| `LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `assets/med_ex.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/archive_registry.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/boundary_check.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/check_architecture.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/check_architecture.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/check_consumers.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/check_consumers.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/check_srtp_source.sh` | NEW | `-` → `100755` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/composition.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/consumer_smoke.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/detached_artifacts.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/docs_hook.html` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/ecosystem_graph.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/ecosystem_graph_test.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/host_inputs.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/host_inputs_test.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/module_ownership.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/prepare_candidates.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/prepare_qualification.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/prepare_srtp_input.sh` | NEW | `-` → `100755` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/project_qc.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/public_api.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualification_command.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/qualification_receipt.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualification_scope.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualification_sources.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/qualification_sources_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/qualify_ecosystem.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualify_ecosystem.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualify_projects.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/qualify_sources.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/receipt_fixture.sh` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/release_inputs.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/release_launcher_test.py` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/release_matrix.json` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/run_project_qc.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/seed_srtp.exs` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/stage_srtp_payload.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/stage_srtp_payload_test.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/weld.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/workspace.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/workspace_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/lib/med_ex/recording_plan.ex` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_capture/lib/med_ex/storage.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/lib/med_ex/storage/effective_uid.ex` | MODIFIED | `100644` → `100644` | P2: strict shared identity/root capability and caller/host tests. |
| `core/med_capture/lib/med_ex/storage/file.ex` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/lib/med_ex/storage/journal.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/lib/med_ex/storage/objects.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/lib/med_ex/storage/preflight.ex` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/lib/med_ex/storage/records.ex` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/lib/med_ex/storage/root_authority.ex` | NEW | `-` → `100644` | P2: strict shared identity/root capability and caller/host tests. |
| `core/med_capture/lib/med_ex/stream_writer.ex` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/base_only_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/effective_uid_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/host_integration_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/recording_plan_test.exs` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_capture/test/root_authority_test.exs` | NEW | `-` → `100644` | P2: strict shared identity/root capability and caller/host tests. |
| `core/med_capture/test/staging_headroom_test.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/test/startup_privacy_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/storage_conformance_test.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/test/storage_contract_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/storage_enospc_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/stream_writer_test.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/test/support/characterize_release.exs` | NEW | `-` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/test/support/fixture_helper.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/med_capture/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_capture/test/wav_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/canonical_json.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/checkpoint_schedule.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/clock_align.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/contract.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/contract_rules.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/control_interlock.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/format/wav.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/frame_fingerprint.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/integrity_span.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/measurement_event.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/receipt.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/recording_limits.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/sample_frame.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/segment_ref.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/serialization.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/signal_format.ex` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/staged.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/status_event.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/stream_cursor.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/stream_index.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/stream_spec.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/lib/med_ex/wire/credit.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/lib/med_ex/wire/frame_v1.ex` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/canonical_json_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/clock_align_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/contracts_test.exs` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/test/control_interlock_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/core_properties_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/credit_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/current_format_golden_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/canonical.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/descriptor.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/gap.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/measurement.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/mex1-u64.bin` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/odd-s24.wav` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/receipt.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/status.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/a442e366814cb93ac505eec8cab5865457401e5d3fecefd5bcde070d9436dbcc.index.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/c7c029df95ba6baa19602c9581b5b3c18112358e8f3104eaa886944b8aef6a26.pcm` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden/terminal-v3/stream.mejournal` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/current_format/golden_vectors.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/receipt_vectors_v3.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/receipt_vectors_v3.sha256` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/wire/metadata.mej1` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/wire/mex1_waveform.bin` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/fixtures/wire/reference_vectors.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/frame_binding_test.exs` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/test/frame_properties_test.exs` | MODIFIED | `100644` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/test/receipt_progress_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/recording_limits_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/revision3_contract_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/semantic_vectors_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/signal_format_test.exs` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `core/med_core/test/stream_cursor_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/med_core/test/wire_frame_v1_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/standalone_owner/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `examples/standalone_owner/capture.exs` | MODIFIED | `100644` → `100644` | P1/P2/P7: current SDK API and standalone owned-root/installed consumer. |
| `examples/standalone_owner/fixtures/SHA256SUMS` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/standalone_owner/fixtures/SOURCE.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/standalone_owner/fixtures/source.pcm` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/standalone_owner/lib/root_owner.ex` | MODIFIED | `100644` → `100644` | P1/P2/P7: current SDK API and standalone owned-root/installed consumer. |
| `examples/standalone_owner/lib/standalone_owner.ex` | MODIFIED | `100644` → `100644` | P1/P2/P7: current SDK API and standalone owned-root/installed consumer. |
| `examples/standalone_owner/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `examples/standalone_owner/test/owner_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/standalone_owner/test/root_owner_test.exs` | MODIFIED | `100644` → `100644` | P1/P2/P7: current SDK API and standalone owned-root/installed consumer. |
| `examples/standalone_owner/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/CHANGELOG.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/Makefile` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `extensions/med_ex_opus/VERSION` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/assets/med_ex_opus.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/c_src/build_native.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/c_src/opus_encoder.c` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/c_src/vendor/README.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/c_src/vendor/SHA256SUMS` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/lib/med_ex/opus/operation.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/lib/med_ex/opus/provider.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/build_test.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/characterization/busy_port_driver.c` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `extensions/med_ex_opus/test/characterization/port_submit.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `extensions/med_ex_opus/test/decode.c` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/decoder_input_test.py` | NEW | `-` → `100644` | P5: test/decoder characterization; production native behavior retained. |
| `extensions/med_ex_opus/test/native_io_test.c` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/native_io_test.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/native_protocol_test.py` | MODIFIED | `100644` → `100644` | P5: test/decoder characterization; production native behavior retained. |
| `extensions/med_ex_opus/test/operation_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/provider_lifecycle_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_opus/test/provider_test.exs` | MODIFIED | `100644` → `100644` | P5: test/decoder characterization; production native behavior retained. |
| `extensions/med_ex_opus/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `extensions/med_ex_rtc/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `extensions/med_ex_rtc/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `extensions/med_ex_rtc/assets/med_ex_rtc.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/lib/med_ex/rtc/provider.ex` | MODIFIED | `100644` → `100644` | P5: exact close/negotiation proof and regression tests. |
| `extensions/med_ex_rtc/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `extensions/med_ex_rtc/test/characterization/lifecycle_faults.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `extensions/med_ex_rtc/test/provider_test.exs` | MODIFIED | `100644` → `100644` | P5: exact close/negotiation proof and regression tests. |
| `extensions/med_ex_rtc/test/support/source_barrier.exs` | NEW | `-` → `100644` | P5: exact close/negotiation proof and regression tests. |
| `extensions/med_ex_rtc/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/architecture_and_roadmap.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/current_format.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/durability_and_guarantees.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/host_integration.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/product_horizon.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/releasing.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/source_development.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/stream_recording.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/technical_contract.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/check_installed.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `qualification/check_ordering_model.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/golden_vectors_test.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/test_verify_artifact.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/verify_artifact.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/verify_outputs.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `qualification/with_enospc_fixture.sh` | NEW | `-` → `100755` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `test/architecture/boundary_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/architecture/cli_recorder_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/architecture/consumer_check_test.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `test/architecture/docs_hook_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/architecture/public_api_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/architecture/qualification_receipt_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/architecture/qualification_scope_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/prepare_candidates_test.py` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `test/projection/sdk_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/projection/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/qualification_command_test.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/qualify_projects_test.py` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `test/receipt_fixture_test.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/cli_recorder.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/test/projected_registry_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/weld_evidence.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
