# SDK release qualification and host setup

This guide covers the three independently consumable MedEx packages. Treat source targets as candidates until exact artifact qualification is complete. For the complete six-package integration,
use the [coordinated integration manual](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md). The shared release matrix defines both scopes; this guide
covers the SDK-owned procedures.

## Package contract

| Package | Version | Build | Direct ecosystem requirements |
|---|---|---|---|
| med_ex | 0.7.0 | Weld: MedCore + MedCapture | None |
| med_ex_opus | 0.4.0, unchanged production behavior | Direct Mix | None |
| med_ex_rtc | 0.3.2 | Direct Mix | None |

Only `med_ex` is Weld-composed; the two providers use their own Mix projects.
Private components and examples are not public packages. Storage revision 4
uses MEH4 chunk preambles, MEC4 checkpoint groups, `medex.journal.v4` and
StreamIndex schema 4. SDK API revision 3, the nine-field receipt, MEX1/MEJ1
framing and Weld v2 retain their identities. Use fresh current namespaces: no
historical reader, compatibility alias or automatic reset/migration exists.

Elixir/OTP source checks, real native encoder/RTC runs, generated Weld artifacts
and genuine locks must be exercised locally for the selected closure. The
unchanged Opus version must use its original lock-verified Hex archive; edits to
tests or documentation do not authorize rebuilding different bytes as 0.4.0.
Only a proved native fix permits a 0.4.1 version/requirement change and
qualification of that pair.

## Choose the operation

The single stage/input declaration is `build_support/release_matrix.json`.
The checked-in `host_inputs.py` copies are identical. Its plan has exact package
closure, source projects and selected input IDs. The SDK's `--all` selects three
SDK packages; the downstream integrated `--all` selects the complete six-package graph.
Exactly one selector and a new external private evidence directory are required.

Run these commands from a MedEx checkout (no sibling checkout required):

```sh
build_support/qualify_ecosystem.sh release --package med_ex --preflight --evidence /private/new-base-preflight
build_support/qualify_ecosystem.sh release --package med_ex_rtc --preflight --evidence /private/new-rtc-preflight
build_support/qualify_ecosystem.sh release --all --preflight --evidence /private/new-sdk-preflight
```

`--turnserver /absolute/turnserver` overrides discovery only for a relay lane.
`--enospc-root /absolute/marked-fixture` uses an already provisioned and verified
fixture. Otherwise the selected ENOSPC stage uses the local owned loop helper.
An irrelevant package does not probe native relay or loop privileges.
Preflight returns 2 on unmet inputs and reports all independent missing inputs
plus blocked dependents in `host-preflight.json`. A zero preflight exit records
readiness only; it never issues qualification success or a release receipt.
Preflight performs owned capability probes and never installs or fetches inputs.

For ordinary source work, activate the pinned toolchain, run `mix setup` and
`mix quality` in the owning checkout. Use `mix setup --locked` and
`mix quality --release` only with genuine current locks. Project-specific work
uses `mix quality --project PATH` and `mix test --project PATH -- TEST_ARGS`.
An installed package uses ordinary versioned dependencies and never contains a
source selector or source fallback. Select downstream service and integration
inputs using the [coordinated integration manual](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md), not as prerequisites of a standalone SDK build.

## Explicit system prerequisites

The following recipes are **authored, not exercised on fresh distro images in
this environment**. Record the exact OS image, architecture and results locally
before claiming support. They provision build prerequisites, not project runtime
versions. Use an ordinary Linux user with `/proc`, GNU tools and trusted CA roots.
Package-manager privileges follow the operator's normal policy.

```sh
# Debian / Ubuntu prerequisites
sudo apt-get update
sudo apt-get install build-essential pkg-config libssl-dev libevent-dev python3 python3-venv git bash curl jq tar gzip ca-certificates openssl util-linux e2fsprogs coreutils

# Fedora prerequisites
sudo dnf install gcc gcc-c++ make pkgconf-pkg-config openssl-devel libevent-devel python3 git bash curl jq tar gzip ca-certificates openssl util-linux e2fsprogs coreutils

# Arch prerequisites
sudo pacman -S --needed base-devel pkgconf openssl libevent python git bash curl jq tar gzip ca-certificates util-linux e2fsprogs coreutils
```

Install and activate exactly `.tool-versions`: Erlang 29.1.2,
Elixir 1.20.5-otp-29 and Node 24.19.0. For example, with an already installed mise:

```sh
mise install erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- elixir --version
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix local.hex --force --if-missing
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix local.rebar --force --if-missing
(cd tools/maintainer && mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix deps.get --check-locked)
```

Activate those tools in the shell before further commands. Record actual Hex,
Rebar, compiler, linker, OpenSSL, libc, util-linux and filesystem versions.
`flock --no-fork`, `sh`, GNU `du` and `stat` are runtime storage capabilities;
a PATH name alone is insufficient. Pure base SDK work requires no native media or relay inputs.
Weld 0.20.3 is locked under this repository's `tools/maintainer` project.
The separate Weld minimum-toolchain gate remains owned by Weld, not this product.

## Private native inputs and offline preparation

These commands explicitly permit network fetch/build, use no sudo and modify no
system service. Each prints shell-quoted absolute paths/settings; review and
apply the printed settings in the qualification shell.

```sh
python3 build_support/host_inputs.py prepare opus
python3 build_support/host_inputs.py prepare opus-decoder
python3 build_support/host_inputs.py prepare libsrtp
python3 build_support/host_inputs.py prepare srtp-prebuilt
python3 build_support/host_inputs.py prepare coturn
```

| Input | Identity and offline route | Functional qualification |
|---|---|---|
| Opus source | Xiph 1.5.2; vendor `SHA256SUMS`; absolute `MED_EX_OPUS_TARBALL` | Real static encoder build, packet4 oracle, actual shared decoder |
| Decoder | Separate shared library; absolute `MED_EX_OPUS_DECODER` or system lookup | Load, version, known-packet decode and real encoder output |
| libSRTP | 2.7.0 commit ee1a77c9f9dc02c42bda9901038c500c5efe4cfa; `MED_EX_LIBSRTP_TARBALL` | pkg-config compile/link/load and actual RTC native context |
| Coturn | 4.19.2 commit 32d62f3be6180bd9e870e5d5bb4c047075b4627c; `MED_EX_COTURN_TARBALL` | Exact child socket/STUN readiness, graceful stop, actual relay media |

Private source pins are in `host_inputs.py`; the Opus pin is also checked
during coordinated integration. A bad explicit archive or binary override fails
without network fallback. Builds use an owned XDG cache, archive/type validation,
private staging, a lock and atomic publication. Identity includes source, recipe,
target, compiler/options, linked libraries and output inventory. Cache reuse
rechecks files, modes and links. A new compiler/library invalidates old evidence.
The decoder is a test input, not an added package dependency. Ordinary installed
Opus keeps its existing static encoder build and verified source-fetch behavior.

RTC exercises the default Bundlex prebuilt payload and a separate private
pkg-config build. The locked provider selects the target and URL. The release
tooling verifies the downloaded SRTP archive against the upstream release digest
before staging it in Bundlex's cache.

```sh
build_support/prepare_srtp_input.sh /absolute/selected/project /private/new-native-input.json
build_support/check_srtp_source.sh /absolute/installed/consumer /private/new-source-consumer /private/new-source-native.json
```

The first verifies/seeds Bundlex's actual cache before compiling ex_libsrtp.
The second reuses the actual consumer lock in a fresh project, applying only
`config :bundlex, :disable_precompiled_os_deps, apps: [:ex_libsrtp]`; it records
loaded native objects and creates a real SRTP NIF context. Apply the private
prefix's printed `PKG_CONFIG_PATH` and loader settings first.

The relay uses an explicit private config, foreground child, exact UDP ownership
and a transaction-matched STUN probe (10 s startup, 3 s TERM, 2 s forced cleanup).
Only its own child and paths are retired. Credentials stay out of argv and
reports. Use static credentials for standalone RTC relay qualification. Forced cleanup is not a successful
graceful-stop proof. A functional STUN probe is not media qualification.

```sh
# Execute from the selected project, with the correct helper path.
python3 /absolute/repository/build_support/host_inputs.py relay --mode static -- mix test --only turn --include turn
```

## Physical filesystem fault input

Physical ENOSPC uses `qualification/with_enospc_fixture.sh` in MedEx. It creates
its own 64 MiB ext4 image, marks the mount and proves its exact loop backing
file before unmount/detach. Arrange only the required narrowly scoped
noninteractive mount operations; do not grant blanket passwordless sudo,
format an existing device or fill an unmarked directory. A supplied fixture
is checked before use. See [guest power-loss qualification](power_loss_qualification.md)
for the separate guest interruption gate.

## Exact artifacts, genuine locks and installed consumers

Commit reviewed source before a release run. Compute the selected plan using
`host_inputs.py plan --repo med_ex --package NAME` (or `--all`).
`detached_artifacts.exs expectations MATRIX PLAN SOURCE_REPOS RELEASED OUTPUT`
resolves candidate HEADs from an explicit JSON map of repository names to clean
absolute checkouts. Pass `-` as RELEASED only when no unchanged released input
is selected. A released bundle supplies `.expectations` keyed by package and
`.packages` containing original archive/provenance paths.

For an unchanged version, use the original Hex tarball and a committed literal
Hex lock. The verifier checks the lock digest, package name, version, registry
and archive digest. Record the corresponding source revision in the input manifest.
Candidates bind the clean
selected commit, actual archive bytes, exact requirements and, for Weld, the
actual prepared bundle. Staging a released archive into a new signed local
registry retains its original provenance; the staging key is not that provenance.

Manual SDK-only candidate preparation, from the SDK checkout (no sibling
checkout or `--fabric` argument):

```sh
# Values below are already resolved, verified local input files.
build_support/prepare_candidates.sh sync /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json
# Review any real lock deltas and commit them; regenerate current HEAD expectations.
build_support/prepare_candidates.sh verify-locks /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json
build_support/prepare_candidates.sh build /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json
```

Keep the original proof environment, including native overrides and receipt
fixture, for independent read-only verification of selected SDK proof:

```sh
build_support/qualify_ecosystem.sh verify-proof --evidence /private/completed-sdk-proof --artifacts /private/selected-inputs.json --expectations /private/selected-expectations.json
```

Source selection never substitutes for exact archive identity or genuine locks.
The integrated launcher and selected upstream proof rules are described in the
[coordinated integration manual](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md).

```sh
# SDK selected/full source, prepared and installed proof:
build_support/qualify_ecosystem.sh release --package med_ex_rtc --evidence /private/new-rtc
build_support/qualify_ecosystem.sh release --all --released /private/released-inputs.json --expectations /private/sdk-expectations.json --evidence /private/new-sdk
```

The manifest schemas are `medfabric.detached_inputs.v3` and
`medfabric.detached_verified.v3`. Exact `selection`, `expected_keys` and per-entry
`origin` bind the scope. The verifier derives closure from the six-package
catalog rather than trusting arbitrary manifest keys. It rejects extra/missing
entries, wrong hashes/revisions, wrong requirements, source selectors, mismatched
Weld proof, stale locks and wrong installed roles. Both repositories reuse the same
`archive_registry.exs` for signed staging and exact third-party lock checks.
No signature/origin/TLS verification is disabled. Combined host consumers belong only to integrated qualification. Installed behavioral checks load actual package
modules and verify every file/mode and compiled source origin before use.

For the base Weld artifact, use this repository's `tools/maintainer`:
`build_support/prepare_qualification.sh NEW_EVIDENCE` executes installed Weld
help/setup/plan/project/prepare and records real paths. Do not hand-write
projections, current pointers or bundle IDs. The detached verifier's
`with_registry MATRIX MANIFEST EXPECTATIONS NEW_EVIDENCE LOCKS_JSON -- COMMAND`
provides a verified signed registry context.

## Focused gates, full qualification and resume

The SDK runner is the sole dependency scheduler and receipt owner. The matrix
records each gate's source pathspecs, package and host inputs, prerequisites,
actual command, required outputs, mode, fixtures and deadline.
`command-plan.json` records the fully expanded graph and commands; the selected
diagnostic plan is retained separately as `active-command-plan.json`.

Run cheap offline checks and focused failure reproduction first. Select only a
gate applicable to the saved package plan; the runner expands prerequisites.
SDK source, provider, artifact and installed-proof leaf families are declared in the matrix:

- `sdk-source:*`
- `sdk-source-python`
- `sdk-source-golden-js`
- `sdk-source-ordering`
- `sdk-source-launcher`
- `sdk-source-host-inputs`
- `sdk-source-native-payload`
- `sdk-package-prepare`
- `sdk-package-*`
- `sdk-storage` (physical ENOSPC belongs to the selected storage closure)
- `opus-source*`, `rtc-source*`, `rtc-relay`
- `release-expectations`, `release-artifacts`, `release-verify`, `release-installed`, `release-report`
- `sdk-source-vectors`
- `sdk-source-resume`
- `sdk-power-loss`

The integrated graph also names `medex-*` leaves, including the two reconnect
benchmarks, plus separately selected `weld-ci` and `weld-minimum`. Consult the
expanded plan for applicability to the chosen package and mode.

Entries containing `*` are templates; use the concrete names in the expanded plan, not
a literal wildcard. A selected `--gate` runs that gate and its prerequisites;
resume without `--gate` to complete the required closure:

```sh
# From SDK: resume preserves the saved release selection and mode.
build_support/qualify_ecosystem.sh resume \
  --evidence /private/new-sdk --gate sdk-source-vectors
build_support/qualify_ecosystem.sh resume --evidence /private/new-sdk
```

A release resume never changes into the unrelated `full` diagnostic mode.
`--from STAGE` is a diagnostic entry and cannot issue complete
qualification. Use named gates and the SDK `resume` subcommand shown above. Release
mode rejects `--fix-format`. Worktree cleanup retains actual changes for review
and never silently commits them.

Leaf reuse is bound to declared relevant source bytes, actual consumed package
archives, genuine locks and prepared inputs, measured host/tool inputs, command
and dependency receipts. A reporting-only commit can reuse unrelated expensive
leaves, while a changed candidate archive invalidates every actual consumer of those
bytes. Missing or changed required outputs invalidate a receipt. Concrete mandatory proofs are
declared per leaf and their recorded SHA-256 values are verified before a new
receipt is written. Existing logs,
failed child status, argv/cwd and attempt evidence are retained. Replaced
artifact or fixture input paths preserve the saved package selection and archive
prior plans; only consumers of changed inputs rerun. The SDK and
integrated real-entry regression tests exercise two-commit resume; candidate tests
also execute the actual archive reconciliation and rebuild functions.

Before and after final reporting, the runner recomputes every prerequisite's
current input and verifies all required output bytes. Candidate manifests must
still match clean current source HEADs. Final preflight is fresh and exact for
the selected source, package closure and matrix; a reusable leaf's narrower
input identity cannot satisfy this final provenance check. Only then is the
pending verdict promoted to `release-verdict.json` (or `ecosystem-verdict.json` for the coordinated graph).
Partial, diagnostic, failed, interrupted or unknown-cleanup runs cannot produce
a new complete verdict.

External Weld CI/minimum-toolchain and remote publication smoke nodes are
separately selected. Integrated source matrices, installed host services,
diagnostic collectors and long runs are in the [coordinated integration manual](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md).

## Reconnect benchmark

From the current MedEx checkout, use the same driver against separate clean
baseline and candidate SDK checkouts, with new evidence and build contexts
for each. The target supplies all storage code; no old storage reader is
included in the driver:

```sh
elixir qualification/benchmark_reconnect.exs --checkout /absolute/baseline \
  --evidence /private/baseline-reconnect --groups 1671,7300
elixir qualification/benchmark_reconnect.exs --checkout /absolute/candidate \
  --evidence /private/candidate-reconnect --groups 1671,7300
```

Reports record target HEAD, exact driver/worker/lock/toolchain identities,
checkpoint distributions, retirement, confirmation, prepare, successor open and
first durable ACK phases, actual file API counts/bytes, and writer/observer
heap/mailbox peaks. Warm qualification requires zero historical reads, links
and syncs across retirement through first ACK. The fresh-parser cold measurement
explicitly retains the host page cache. Kernel syscall/off-CPU observations,
when available, remain separately identified. Children stream original logs to
private evidence and are bounded by the shared owner-bound process supervisor.

## Physical power-loss boundary

The software verdict explicitly records physical power-loss coverage as
`NOT RUN`. The separately selected `sdk-power-loss` gate uses the implemented
disposable QEMU guest fixture, source-boundary workload, unclean disk images and
independent v4 audit. Missing image, sealed guest manifest, SSH key or hypervisor
capabilities produce retained blocked evidence and exit 77, not a pass or a
simulated fallback. See [disposable guest qualification](power_loss_qualification.md) for exact
image provenance and the real command. A capability probe alone is never a
power-loss qualification result. Killing the owned guest process discards guest RAM and page cache while the physical host and storage remain powered; it is not a physical host power-cut test or proof of drive-cache honesty.

Final tracking, tags, official publication and deployment require separate owner
authorization after successful qualification. Inspect actual installed Weld help
before `verify`, `status` or `track`. Software qualification does not establish physical-host power-loss durability, physical source calibration, deployment security or suitability for a specific application.
