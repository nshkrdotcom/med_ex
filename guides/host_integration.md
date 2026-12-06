# Host integration

Applications embedding MedEx must supply source authentication, root allocation,
application and operational policy, authorization for durable effects and source
retention. MedEx supplies typed values, a pure progression planner, explicit
staging and verification of the current file format. It requires no host application framework.

Before starting a source, call `StreamSpec.new` and pure `RecordingPlan.preflight`
with actual profile bounds. Local values can exceed a transport's capacity; a
remote adapter must separately size its complete hello/open/descriptor/gap/event
messages including escaping and Base64. A larger valid raw event must not be
silently reduced to a digest. Credit must hold one complete maximum selected
MEX1 frame and one maximum selected gap independently of slot count.

The writer's owner serializes one staging group and checkpoints it at the host's
chosen cadence. Use `CheckpointSchedule` with one owner timer or immediate explicit
checkpoints. Preserve the first stage's deadline, keep an unchanged timer/token,
and settle pressure synchronously before dequeueing another fresh pipelined
frame. Stats expose oldest pending age and exact pending canonical body bytes.
The host is responsible for scheduling checkpoints and deciding how to account
for an uncommitted tail.

The root guard holds actual `flock` and responds:

```elixir
# Proof-only. Returns {:ok, %{root: absolute_service_root, token: epoch}}.
GenServer.call(root_owner, {:med_ex_root_ownership, absolute_attempt_dir}, 1_000)
# Actual worker registers before opening a handle, not the requesting process.
GenServer.call(root_owner, {:med_ex_begin_consumer, absolute_attempt_dir,
                            {epoch, scope}, mode, parent}, 1_000)
# Only that worker can finish, after all physical handles have retired.
GenServer.call(root_owner, {:med_ex_finish_consumer, {epoch, scope}, outcome}, 1_000)
# Exact caller/epoch readback for a lost reply.
GenServer.call(root_owner, {:med_ex_consumer_status, {epoch, scope}}, 1_000)
```

`RootAuthority.request/2` and `check/3` are proof-only. They reject noncanonical
paths, malformed proofs and untrusted ancestors. `begin_consumer/4` explicitly
registers physical reads or writes; `finish_consumer/3` accepts only the exact
scope with a checked retirement outcome (`:not_started`, `:completed` or
`:retired_unknown`). A maintenance host may delegate its exact exclusive claim
using `{:read, claim}` to a bounded read worker; ordinary reads cannot bypass
an exclusive maintenance claim. A lost admission reply uses one exact status
readback (`:active` or `:absent`); a lost completion reply requires
`{:retired, outcome}`, never mere absence. Retain the latest completion receipt
per live owner, clear on DOWN, and fail stop when readback cannot prove the exact
status.
A monitor exit, including normal exit, is not a physical retirement receipt.

The standalone owner refuses stop while any physical scope remains. Root
release must wait for actual readers, writers and helpers to retire.

Root loss fences surviving writers; no transparent reacquisition around
surviving OS work. A supervisor may start a temporary writer for a distinct local
owner. Stage/read calls check caller/fence/lifecycle and do no filesystem work;
physical effects check full current root/path trust before mutation and again
before journal publication.

For a protected checkpoint, the host acquires current authority, retains its
exact group gate and calls `checkpoint` with an exclusive admission cutoff and
separately bounded outcome wait. A receipt arriving after admission but before
outcome expiry can be durable; permission to disclose it is a separate host
fact. Known noncommit leaves the group available for explicit policy; unknown
outcome permanently invalidates the PID. Retire and monitor, retain gates to
actual quiescence, then recover with the last known durable receipt.

A live writer can close with `StreamWriter.retire_with_prefix/3` to hand its
continuously verified history to the existing root owner. Keep that bounded
handoff fact only in the same root incarnation. `confirm_prefix` accepts it as
`verified_prefix:` and checks exact receipt, namespace, inode and nanosecond
change stamps without rereading or syncing historical waveform payloads. Root
restart, unexpected mutation or uncertain tail requires cold validation.

For hosts with protected SQL transactions, `Storage.File.prepare_successor`
verifies the exact predecessor reference outside the transaction and creates the
fresh target directory. Its destination/fence, exact receipt/descriptor, chunk
boundary and root/source/target stamps are bound. Under fresh authority the owner
passes it as `predecessor` to `start_link`, which publishes the new preamble and
identity. Predecessor fences are validated sibling path components and remain
read-only and reachable. No historical files are copied or linked. Losing
authority leaves an uncredited prepared directory whose quota remains held until
actual quiescence. Normal unprepared local imports use the same storage and
admission/closure rules.

Closing is separate from verification. Finish requires empty pending bytes and
nonempty waveform; interruption requires an exact reason. Both return `Closed`
after terminal sync and close. A bounded host worker independently verifies and
installs the immutable index with `reconcile_terminal`, outside source admission
locks while retaining its root/effect gate. A pending or failed verification
never promotes evidence. Host finalization/manifests remain host code.

For later playback, authenticate the actor and manifest in the host, then supply
exactly root_owner, index_digest, stream_id, source_epoch, descriptor_ref, fence
and journal_id to the generic index reader, plus the byte cap as its fourth
argument. Use `MedEx.RecordingLimits.maximum().index_bytes` for the full SDK
ceiling or a smaller host-proven budget. The reader rejects oversized regular
files before opening or allocating their contents. Segment reads stat the index
again and reject changed provenance without rereading enlarged bytes. These
checks rely on the existing trusted-root model; plain file opens are not a
hostile same-UID/FIFO sandbox. A segment identifies its validated fence, chunk,
record/payload offsets, byte length and hash. Read and verify that exact bounded
range, then project header + native PCM + WAV pad. No manifest field enters the SDK token.

The complete [standalone owner](https://github.com/nshkrdotcom/med_ex/blob/fd7f9d408022bdbaf04c5f01888b96d3c71e4df9/examples/standalone_owner/README.md)
is a local Linux host with only the installed `med_ex` dependency. It records a reproducible
non-reference software-source trace, supports supplied recorded stereo PCM,
exercises sparse event-only use, owns the timer and root lock, and tests
pressure/timer collisions, owner death, discard and successor replay. Qualification
must copy it outside the repository and run against exact installed artifact bytes.

## Pure projections without a recorder

A format and observation need no artificial recording identity:

```elixir
format = %{modality: "research:pressure", layout: :interleaved,
  encoding: :s24le, sample_rate: {250, 1},
  channels: [%{id: "p", label: "Pressure", unit: :unknown,
    calibration: :unknown}]}
:ok = MedEx.SignalFormat.validate(format)
3 = MedEx.SignalFormat.bytes_per_value(format.encoding)
:ok = MedEx.MeasurementEvent.validate_observation(%{
  metrics: %{"pressure" => {:missing, "sensor_unavailable"}},
  raw: {:bytes, <<1>>}, device_status: :unknown,
  device_time: :unknown, receipt_time: :unknown, provenance: []})
```

`SignalFormat.from_stream/1` projects a validated `StreamSpec` without creating a
new descriptor or digest. These maps are not recorded contracts and do not change
canonical descriptor/event serialization. Recorded events still require identity.
For a registered source, validate and authenticate its descriptor once, decode
MEX1, then use `MedEx.Wire.FrameV1.bind(frame, expected_number, spec)`. The binder
checks bounded wire/binding shape and sample semantics without a descriptor hash
per frame. The writer independently validates its own immutable binding.
