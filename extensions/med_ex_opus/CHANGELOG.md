# Changelog

## [0.4.1] - 2026-12-06

- Align package identity and ecosystem requirements for the coordinated release.
  No additional production behavior change is claimed for this package.
- Qualification of this candidate is pending; prior results do not qualify it.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-12-01

### Breaking changes

- Require consecutive positive uint64 operation IDs starting at 1 for each
  encoder incarnation. Reject reused, skipped, string and otherwise invalid
  IDs. Busy or known-refused offers do not consume an ID.
- Remove production executable overrides based on ExUnit or the process
  dictionary. Production startup selects the installed encoder; deterministic
  fixtures use explicit test-only initialization.

### Encoder lifecycle

- Replace the retained ID set and 100,000-operation ceiling with a single
  last-admitted ID and one pending operation. Complete the maximum uint64
  operation, then retire the encoder rather than wrap the counter.
- Exercise long admission sequences and the exact exhaustion boundary, including
  busy/refusal behavior, owner lifetimes and explicit fixture startup.

## [0.3.0] - 2026-11-26

### Breaking changes

- Replace the layered encoder with one owner-bound Provider GenServer and Port.
- Remove the base SDK dependency and provider behavior/discovery mechanisms.
- Enforce bounded hello/encode deadlines, exact operation identity, one pending
  request and native cleanup on owner loss, malformed output and uncertainty.
- Validate pinned archive and build-input identity before warm output reuse;
  retain the pinned libopus OS-process isolation and source-only distribution.
- Publish directly from this Mix project; no provider Weld projection.

### Hardening

- Handle native partial/EINTR I/O, exact signed PCM framing and normal cleanup in
  `c_src/opus_encoder.c`.
- Normalize expected startup failures without OTP argument dumps, make provider
  `stop/1` a single owner-checked call and preserve in-flight encodes across
  expired calls.
- Update third-party dependency floors (`elixir_make ~> 0.10.1`, `credo`,
  `dialyxir`, `ex_doc`).

### Tests and documentation

- Cover native I/O, build/cache failure, protocol validation and concrete lifecycle.
- Document independent installation and exact native/detached release gates.
- Keep the five- and six-second startup deadline regressions in explicit
  quality and consumer qualification; exclude them from ordinary development
  tests without changing production deadlines.

## [0.2.1] - 2026-11-26

- Build the test decoder with the configured compiler and support compiler wrappers.
- Retry the alternate Opus mirror after checksum failure, terminate the Linux codec on supervisor death, and run provider decode tests against the pinned static library.
- Supervise the native codec child through port closure so a stopped or hung codec is killed and reaped. Track a single linked encoder in the standalone provider.
- Reject whitespace in the Mix application build path before build or clean recipes run. Verify downloaded archives before publishing them to the cache so failed downloads can be retried.
- Exercise the built encoder with a real tone and check decoded sample count and energy in provider tests and consumer qualification.

## [0.2.0] - 2026-11-25

- Consolidate live Opus encoding by removing the Membrane framework dependencies and running a small C11 `libopus` 1.5.2 encoder in its own OS process over an Erlang `Port` (`elixir_make`), preserving the `MedEx.Opus.Provider` behaviour and timeouts.
- Verify the pinned Xiph `opus-1.5.2.tar.gz` SHA-256 before extraction, caching downloads outside `_build` and supporting offline builds via `MED_EX_OPUS_TARBALL`.
- Bound native hello startup, reject truncated packet headers and invalid packet responses, and cover real provider shutdown and owner-loss cleanup.
- Require absolute offline tarball paths, fail without network access when an explicit tarball is missing, reject an unset `MIX_APP_PATH`, and rebuild after native Makefile changes; add executable protocol and Make boundary regressions.
- Require `med_ex ~> 0.3.0`.

## [0.1.0] - 2026-11-24

- Add the Membrane-backed Opus provider for 48 kHz mono PCM16LE preview.
- Integrate with MedEx `~> 0.2.0`.

[0.4.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_opus-v0.3.0...med_ex_opus-v0.4.0
[0.3.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_opus-v0.2.1...med_ex_opus-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_opus-v0.2.0...med_ex_opus-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_opus-v0.1.0...med_ex_opus-v0.2.0
[0.1.0]: https://github.com/nshkrdotcom/med_ex/releases/tag/med_ex_opus-v0.1.0
