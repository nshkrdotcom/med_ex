# Host integration

Applications embedding MedEx must supply source authentication, root allocation,
clinical and operational policy, authorization for durable effects and source
retention. MedEx supplies typed values, a pure progression planner, explicit
staging and verification of the current file format. It requires neither Fabric
nor an application callback framework.

Before starting a source, call `StreamSpec.new` and pure `StreamWriter.preflight`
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
GenServer.call(root_owner, {:med_ex_root_ownership, absolute_attempt_dir}, 1_000)
# {:ok, %{root: absolute_service_root, token: stable_reference}}
```

It answers only while the lock lives and the requested path is under its trusted
root. Root loss fences surviving writers; no transparent reacquisition around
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

For hosts with protected SQL transactions, `Storage.File.prepare_successor`
verifies, freezes and copies predecessor dependencies outside the transaction,
returning a locally prepared `RecoveredPrefix`. Its destination, fence, exact receipt/descriptor and
root incarnation/stamp are bound. Under freshly acquired authority the owner
passes it as `predecessor` to `start_link`, which publishes only the current
identity. Losing authority leaves unreachable prepared files; it does not permit
identity publication or destructive cleanup. Normal unprepared local imports use
the same storage implementation and admission/closure rules.

Closing is separate from verification. Finish requires empty pending bytes and
nonempty waveform; interruption requires an exact reason. Both return `Closed`
after terminal sync and close. A bounded host worker independently verifies and
installs the immutable index with `reconcile_terminal`, outside source admission
locks while retaining its root/effect gate. A pending or failed verification
never promotes evidence. Host finalization/manifests remain host code.

For later playback, authenticate the actor and manifest in the host, then supply
exactly root_owner, index_digest, stream_id, source_epoch, descriptor_ref, fence
and journal_id to the generic index reader. Verify each returned segment and
project header + PCM + WAV pad. No manifest field enters the SDK token.

The complete [standalone owner](https://github.com/nshkrdotcom/med_ex/blob/fd7f9d408022bdbaf04c5f01888b96d3c71e4df9/examples/standalone_owner/README.md)
is a local Linux host with only the installed `med_ex` dependency. It records a reproducible
non-reference software-source trace, supports supplied recorded stereo PCM,
exercises sparse event-only use, owns the timer and root lock, and tests
pressure/timer collisions, owner death, discard and successor replay. Qualification
must copy it outside the repository and run against exact installed artifact bytes.
