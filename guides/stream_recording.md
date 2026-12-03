# Stream recording

A host records waveform evidence by constructing an immutable validated
descriptor, staging bounded groups, checkpointing each group to obtain a durable
receipt, then closing and independently verifying the terminal artifact. The
following example assumes that the caller already owns a trusted artifact root.

```elixir
alias MedEx.{RecordingPlan, StreamSpec, StreamWriter}
alias MedEx.Storage.File, as: Store

{:ok, stream} = StreamSpec.new(descriptor_fields)
{:ok, plan} = RecordingPlan.preflight(stream: stream, fence: fence, limits: limits)
now = System.monotonic_time(:millisecond)
{:ok, writer} = StreamWriter.start_link(owner: self(), stream: stream,
  fence: fence, artifact_dir: attempt_dir, root_owner: root_guard,
  limits: plan.limits, admit_by: now + 1_000, wait_until: now + 5_000)
{:ok, staged} = StreamWriter.push(writer, fence, native_frame, 1_000)
# staged carries A, pending counts and pressure; it cannot release source data.
now = System.monotonic_time(:millisecond)
{:ok, durable} = StreamWriter.checkpoint(writer, fence,
  %{admit_by: now + 1_000, wait_until: now + 5_000})
now = System.monotonic_time(:millisecond)
{:ok, closed} = StreamWriter.finish(writer, fence,
  %{admit_by: now + 1_000, wait_until: now + 5_000})
{:ok, verified} = Store.reconcile_terminal(attempt_dir,
  stream: stream, fence: fence, root_owner: root_guard,
  known_receipt: closed.receipt, timeout: 300_000)
```

`root_guard` must already hold the actual OS `flock` and answer the documented
root-ownership proof. An application name or BEAM lock alone is insufficient.
The complete runnable guard and serial owner are in the standalone owner example.

The writer never flushes because a stage filled the buffer, changed configuration,
reported a gap, found a conflict or outlived a timer. Source callers checkpoint
before configuration/gap boundaries. Gaps are staged alone, cost one operation,
and are committed explicitly. Repeated identical frames return a classified
`Staged` value; conflicting content latches the attempt. `fail_conflict` is an
explicit effect and never flushes ambiguous volatile bytes first.

`CheckpointSchedule` gives the owner a fixed oldest-group deadline and fresh
local token. The owner keeps one timer, settles pressure synchronously before
reading a fresh suffix, and ignores stale messages after settlement or discard.
There is no SDK timer. The same host may instead checkpoint after every record.

`finish` and `interrupt` require empty staging. `discard` resets A to D and
requires source replay, exact declared missing span or truthful unknown-tail
accounting by the owner. A finished terminal requires actual waveform evidence;
an event-only application persists typed measurements/status with its own
transaction and does not allocate a waveform writer.

Every source-writable attempt reserves capacity for its ordinary terminal and
a terminal-only recovery successor, including five aggregate generations at
admission, maximum conflict evidence and possible rollover preambles. Successors
reference exact sibling-fence chunk boundaries; old fences remain read-only.
Durations are optional host policy, separate from the recording format.
See [technical_contract.md](technical_contract.md) for complete budgets and
[current_format.md](current_format.md) for independent byte verification.
