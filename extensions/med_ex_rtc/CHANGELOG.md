# Changelog

## [0.3.3] - 2026-12-06

- Align package identity and ecosystem requirements for the coordinated release.
  No additional production behavior change is claimed for this package.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.3.2] - 2026-12-03

- Require both exact PeerConnection DOWN proof and Provider DOWN before close
  succeeds, using one absolute 3-second caller budget and retained proof state.
- Preserve unknown/repeated-close semantics and bound startup with the original
  negotiation cutoff plus cleanup watchdog. Check synchronous calls on both sides.
- Add actual lifecycle, dependency-call stall, missing-DOWN and relay tests.
  RTP submission remains local processing evidence, never remote delivery proof.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.1] - 2026-12-01

### Peer lifetime and packet freshness

- Accept an explicit `lease_deadline` on `answer/2` and owner-only renewal via
  `renew_lease/2`. A leased peer can survive disposable media gaps, but expires
  at its authority deadline even if no packet has been sent. Packet freshness
  remains independently enforced at submission.
- Preserve the existing integer-deadline behavior for callers that do not
  configure a lease. A known stale packet does not renew or retire a current
  leased peer; an unknown renewal outcome retires it.
- Keep known pre-submission deadline refusals separate from unknown transport
  outcomes when applying the peer lease. An unconfirmed submission retires
  the peer.
- Add independent receiver regressions for media gaps, renewal without media,
  stale-packet refusal and expiry before the first packet or during late renewal.

## [0.3.0] - 2026-11-26

### Breaking changes

- Provide one concrete owner-bound opaque RTC handle with peer_ref/1 and a single
  state notification contract. Remove base SDK dependency and global selection.
- Bound signaling and peer lifetime, enforce owner checks and monotonic submission
  deadlines, and validate RTP sequence/tick conversion at the transport boundary.
- Keep independent ExWebRTC/ExRTP operation with externally encoded Opus packets.
- Publish directly from this Mix project; no provider Weld projection.

### Hardening

- Normalize expected startup refusals without OTP argument dumps and preserve
  owner-checked teardown and ICE input validation.
- Update third-party dependency floors (`ex_rtp ~> 0.4.1`, `credo`, `dialyxir`,
  `ex_doc`).

### Tests and documentation

- Update standalone negotiation, ownership, deadline, teardown and wrap tests.
- Document direct and relay-only native receiver qualification requirements.
- Capture verbose negotiation logs in provider tests without excluding RTC
  lifecycle or transport coverage.

## [0.2.1] - 2026-11-26

- Qualify the WebRTC provider with the MedEx 0.3.1 release family.

## [0.2.0] - 2026-11-25

- Align base SDK requirement to `med_ex ~> 0.3.0`.

## [0.1.0] - 2026-11-24

- Add the ExWebRTC provider for send-only WebRTC preview and Opus RTP.
- Integrate with MedEx `~> 0.2.0`.

[0.3.1]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_rtc-v0.3.0...med_ex_rtc-v0.3.1
[0.3.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_rtc-v0.2.1...med_ex_rtc-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_rtc-v0.2.0...med_ex_rtc-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_ex/compare/med_ex_rtc-v0.1.0...med_ex_rtc-v0.2.0
[0.1.0]: https://github.com/nshkrdotcom/med_ex/releases/tag/med_ex_rtc-v0.1.0
