<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_ex/main/extensions/med_ex_rtc/assets/med_ex_rtc.svg" alt="MedEx RTC logo" width="200" />
</p>

# MedEx RTC

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_ex/tree/main/extensions/med_ex_rtc"><img src="https://img.shields.io/badge/GitHub-med__ex__rtc-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_ex/blob/main/extensions/med_ex_rtc/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/med_ex_rtc"><img src="https://img.shields.io/hexpm/v/med_ex_rtc" alt="med_ex_rtc Hex version" /></a>
  <a href="https://hexdocs.pm/med_ex_rtc/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="med_ex_rtc HexDocs documentation" /></a>
</p>

> **Release stability.** `med_ex_rtc` 0.3.2 consolidates the owner-bound peer
> lifecycle and close-proof contract into a stable interface; major breaking
> changes are expected to be less frequent going forward.

`med_ex_rtc` sends externally encoded Opus packets over WebRTC. It provides an
owner-bound peer for hosts that manage their own signaling and authorization.
It requires Elixir `~> 1.20`, ExWebRTC `~> 0.18.0` and ExRTP `~> 0.4.1`, with no
dependency on `med_ex` or `med_ex_opus`. Add `{:med_ex_rtc, "~> 0.3.2"}` to the
host's dependencies. Build from `extensions/med_ex_rtc` when working from source.

## Owner-bound peer

```elixir
options = [owner: self(), ice_servers: [], ice_transport_policy: :all]
:ok = MedEx.RTC.Provider.validate_options(options)
{:ok, peer, answer_sdp} = MedEx.RTC.Provider.answer(offer_sdp, options)
peer_ref = MedEx.RTC.Provider.peer_ref(peer)
receive do
  {:med_ex_rtc, ^peer_ref, :connected} -> :ok
end
deadline = System.monotonic_time(:millisecond) + 1_000
:ok = MedEx.RTC.Provider.send_opus(peer, opus, emitted_sequence, elapsed_media_tick, deadline)
:ok = MedEx.RTC.Provider.close(peer)
```

The host supplies signaling, authentication, authorization, peer-session policy
and encoded Opus packets. `answer/2` requires one receive-only audio media
section advertising Opus at 48 kHz. It returns an opaque peer handle and fully
gathered send-only answer. The handle is not a public ExWebRTC PID or track ID;
`peer_ref/1` is the supported notification identity. Notifications are
`{:med_ex_rtc, peer_ref, state}`. Only the explicit owner may send, renew or close.
The startup caller may differ from the owner; loss of either retires the peer.

`send_opus/5` accepts one 1–1,275-byte Opus packet, an unsigned 64-bit logical
emitted-packet sequence, an unsigned 64-bit elapsed media tick and a local
monotonic deadline in milliseconds. The media clock is 48 kHz. Dropping a
preview frame advances elapsed media time but does not consume an emitted
sequence number. The provider maps the logical sequence and timestamp to the RTP 16-bit and
32-bit fields, respectively. It performs no source-clock conversion, packet
retention, replay or waveform storage.

The deadline is checked in the caller and again at the concrete transport
submission boundary. The ExWebRTC send API is asynchronous; a subsequent
ordered public statistics query confirms packet processing. An unconfirmed
submission returns an unknown outcome and retires the peer. Already submitted
packets cannot be recalled. Without an explicit lease, the last successfully
submitted deadline also bounds peer lifetime, preserving the original contract.
With `lease_deadline: local_monotonic_ms` on `answer/2`, the peer expires at that
independent deadline even before any media arrives. Submission is still bounded
by both packet freshness and the lease; known stale packets do not renew or
retire a current leased peer. Only the owner may call `renew_lease/2` with a
strictly later deadline before expiry. An unknown renewal outcome retires the
peer. The host remains responsible for verifying and renewing actual authority.
Lease expiry, transport failure, disconnect, owner loss and caller abandonment
close the child peer. A host using the peer for preview must treat media failure
as a drop, not as failure of already committed source evidence.
Negotiation is bounded to ten seconds or the earlier lease deadline, with an
thirteen-second outer startup timeout, including two one-second peer cleanup
waits and a delivery margin. ICE gathering is bounded to five seconds. Each
synchronous negotiation step checks the original cutoff before and after the
call; a dependency stall cannot authorize a late answer. Send calls wait at most
one second or until the earlier packet deadline. Lease renewal has a one-second
call timeout.

`close/1` has one three-second observation budget. The Provider requests peer
shutdown, waits for its exact monitor, then escalates to kill and waits again if
needed. It records completion only after that PeerConnection DOWN. The caller
also monitors the exact Provider and returns `:ok` only when both proofs exist.
A repeated close uses the same per-handle completion cell, including after the
Provider has already exited. Provider death alone returns
`{:error, {:outcome_unknown, :rtc_close_failed}}`; it is never proof of peer
cleanup. An unknown close suppresses the cleanup-complete `:closed` notification
and the host must keep its capacity quarantined. Negotiation refusal is known
only after cleanup; an unresolved startup watchdog is an unknown cleanup result.
PeerConnection and transport lifetime qualification remains separate from local
notification ordering or a remote delivery guarantee.

## ICE policy and qualification

`validate_options/1` checks the same bounded owner and ICE policy used by
`answer/2`, without opening a peer. Hosts can call it before activating a
listener. Options are `:owner`, `:ice_servers`, `:ice_transport_policy` and the
optional `:lease_deadline` (a local monotonic deadline 1–4,294,967,295 ms
in the future, also the range for renewal).
The server list is bounded to eight entries and eight URLs per entry. Relay
policy requires an explicit TURN URL. Configure TURN credentials in authorized
runtime configuration, and select relay on both peers when qualifying relay
behavior. There is no hard-coded public STUN service or implicit environment
lookup in the provider.

Build tools, pkg-config and OpenSSL headers are needed for the ExWebRTC native
DTLS/SRTP dependencies. ExWebRTC's transitive `ex_dtls`, `ex_libsrtp` and `shmex`
NIFs load into the BEAM running `med_ex_rtc`. The base SDK and the independent Opus Port package add no application-owned
or third-party NIF extensions; OTP itself can use native implementations.
A separate OTP process or supervisor does not isolate a native VM failure.
Hosts protecting authoritative recording or control from media failures must
run this provider in a separate OS process/BEAM with appropriate privileges.
Participation in monitoring does not confer access to authoritative storage.
Combined package resolution proves installation, not safe production co-hosting.

Run `mix test` for actual negotiation, receive-side RTP
payload/sequence/timestamp checks, malformed input, owner/caller lifetimes,
queued deadline expiry and cleanup. Tests supply an independently known Opus
silence packet; they do not install an encoder or base SDK. To include the
relay test, set `MED_EX_RTC_TURN_URL`, `MED_EX_RTC_TURN_USERNAME` and
`MED_EX_RTC_TURN_CREDENTIAL`. Without TURN configuration that separate case is
excluded and remains **NOT RUN**. Browser and deployment NAT/TURN behavior must
also be qualified in the deployment environment. A source/static check does
not establish WebRTC, native DTLS, browser or relay qualification.

If the Linux test build reports `libsrtp2.so.1: cannot open shared object file`,
rebuild the SRTP NIF from the RTC project in the same environment used to run
the tests:

```sh
MIX_ENV=test mix deps.compile ex_libsrtp --force
mix test
```

**License:** [MIT](LICENSE).

### Pinned dependency review

The reviewed ExWebRTC 0.18.0 `peer_connection.ex` implements `send_rtp/4` as a
cast and `get_stats/1` as a call to the same process. Its RTP sender increments
`packets_sent` after packet encoding; its PeerConnection then casts bytes to the
DTLS transport. The DTLS transport may still discard a packet when its state is
not connected. Consequently the ordered counter check establishes local packet
processing only. It does not establish UDP delivery, remote decoding or hearing.
ExRTP 0.4.1 `Packet.new/2` preserves the provided sequence/timestamp; the provider
continues to own their modulo conversion.

ExWebRTC starts its ICE and DTLS transports linked to the PeerConnection and its
normal `terminate/2` calls both stop operations. The ICE adapter delegates to
ExICE. The supplied reference sources do not independently establish every
ExICE/native socket lifetime. Tests monitor the concrete peer and transport PIDs
under normal exit, forced close and Provider kill; direct and relay qualification
must observe actual cleanup. The RTC lock resolves ExWebRTC 0.18.0 and ExRTP
0.4.1. Its optional ExSCTP declaration has no resolved lock entry and this
send-only package adds no SCTP dependency.

### Deterministic lifecycle characterization

Run `MIX_ENV=test mix test test/characterization/lifecycle_faults.exs` in an
isolated test VM. Test-only exact-source barriers hold a real synchronous PC
call at the original negotiation cutoff, force shutdown then kill, and withhold
the actual matching DOWN from the second cleanup receive. A separate case holds
the actual initializer while its dependency call is queued to exercise the
13-second watchdog. That case explicitly models scheduler suspension; the
ordinary ExWebRTC synchronous call itself has a five-second timeout. Provider,
PC, ICE and DTLS exits are monitored independently. A PC completion flag cannot
acknowledge a still-live Provider, and missing cleanup proof stays unknown on a
repeat close.

`MED_EX_RTC_FAULT_SOURCE_ROOT=/absolute/pinned/med_ex` selects the pinned
Provider source for comparison. The helper instruments actual operations in
that source and restores the loaded module afterward. Changed/missing anchors
fail the scenario; they are not successful evidence. These explicit tests emit
measured `RTC_FAULT` records only after their assertions execute. Source parsing
does not substitute for running them on the pinned OTP and native dependencies.
