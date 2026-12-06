# MedEx 0.7.0 technical contract

This contract defines the supported MedEx 0.7.0 host APIs and their technical
limits. The public package combines the private `med_core` functional core and
`med_capture` effect layer with Weld. It runs on OTP without a host application framework, network transport,
database service or native media provider. `Contract.api_revision/0` returns 3. The complete supported-function
inventory is `build_support/public_api.exs`; exported internal implementation
seams are not supported host APIs or a storage plugin system.

## Typed identity and canonical representation

`StreamSpec.new(fields)` accepts exactly the supported atom-key fields excluding
`descriptor_ref`, validates semantics and computes the descriptor SHA-256 over
its canonical map with that field omitted. `validate/1` also recomputes the
identity. Writer binding verifies once; fresh staging validates against that
immutable binding without hashing the complete descriptor per frame.

Descriptors support 1–32 named channels, signed interleaved little-endian
16/24/32-bit integer PCM and an exact ordered positive rational sample rate.
Changing format/rate/channel identity requires a new stream or epoch. Distinct
rational declarations retain their distinct bytes; no implicit reduction,
resampling, scale, rounding or fill is performed. `acquisition_id` is an opaque
host capture identifier. Descriptor claims are not source authentication.

Only `:unknown` is the unknown **unit** in channel and measurement unit fields;
the literal string `"unknown"` is rejected in those fields, including calibrated
channels. It remains legal as an ID, label, reason and tagged scalar. Fact,
status, integrity context, measurement device-status and exact command scalar
values tag unknown as `{"unknown":true}` and integers as `{"integer":"N"}`.
A literal `"unknown"` or `"7"` remains a string. Source-processing, calibration,
clock, configuration and measurement-time unknown sentinels have their declared
field-specific domains, never an unchecked generic wire map.

`MeasurementEvent` works without a waveform writer. Its `device_time` and
`receipt_time` are `:unknown` or exactly `%{clock_id, boot_id, ticks,
uncertainty_ticks}`. Exact decimal mantissa/exponent, missing values, raw bytes
or an explicitly identified digest, source record identity and provenance are
preserved. A digest attests that value; the host retains retrievable source bytes
when its evidence policy needs them. Typed status/events do not establish a
waveform boundary or application-specific meaning.

`Serialization` supports canonical byte and map parsing for descriptors,
segments, measurements, statuses, spans, gaps and indexes. `Receipt.parse/1`
accepts the exact typed receipt, canonical map or exact canonical bytes.
Public typed-value validators require every declared field as well as the exact
map size; a struct tag with a missing or substituted key returns the normal
invalid-value error before field access.
`Serialization.parse_uint64/1` accepts only a canonical unsigned decimal binary
in 0..2^64−1. No atoms are interned from input, JS numbers are not used for
counters, and parse validates semantic round-trip equality. Byte decoding checks
256 MiB maximum, at most 16 nested containers and at most 100,000 entries per
array before JSON allocation. Record metadata has a separate 65,424-byte limit; group payloads are at most
262,144 bytes and the complete MEC4 record is at most 327,684 bytes.
Index parsing checks structure, not object bytes, authority or the terminal
journal.

The current byte-level specification and independent golden fixtures are in
[current_format.md](current_format.md). MEX1 retains its 48-byte wire header.
Storage uses non-generation MEH4 chunk preambles and 116-byte MEC4 envelopes with
revision-4 hash domains, `medex.journal.v4` metadata and schema-4 indexes. Only
these current storage schemas are read.
There is no SDK control-wire codec. Hosts own their acquisition and control protocols.

## Three distinct public outcomes

| Value | Supported fields and meaning |
|---|---|
| `Staged` | `accepted_sequence`, `accepted_sample`, `pending_operations`, `pending_bytes`, `pending_encoded_bytes`, `pressure?`, `oldest_pending_mono`, `classification`. Classification is `:fresh`, `:staged_duplicate` or `:committed_duplicate`. It is volatile, has no journal proof and cannot be serialized as a receipt. |
| `Receipt` | Exactly `stream_id`, `source_epoch`, `descriptor_ref`, `fence`, `journal_id`, `journal_generation`, `journal_digest`, `durable_sequence`, `durable_sample`. Its canonical numeric values are decimal strings. Parsing establishes shape, not actual durability or actor authority. |
| `Closed` | `receipt`, `status`, `reason`. Terminal append and sync succeeded and writer resources closed. Independent full verification and index installation have not happened. |

`Receipt.observe/2` accepts identical same-generation receipts or a later
generation with a different digest and nondecreasing end-exclusive coordinates.
`committed_successor/3` requires exactly one journal generation and exact planned
coordinates. `exact_prefix?/2`, identity and authority-context `handoff/3` retain
exact comparisons. A terminal is one generation even at unchanged coordinates.
No accepted-coordinate projection or accepted-equals-durable predicate exists.

Full-journal recovery includes `provenance.ancestor_receipts` in immediate-parent
to oldest order. Each entry is the final receipt of the exact predecessor bytes
verified during recursive import. A fresh journal has an empty list.

`StreamIndex.predecessor` is nil or exactly the typed atom-key map
`%{fence: path_identifier, journal_id: identifier, chunk: positive_ordinal,
end_offset: nonnegative_integer, receipt: Receipt.t()}`. Its receipt must exactly
match that fence/journal and the descriptor identity, preceding a distinct
successor fence/journal. The verifier resolves the validated sibling fence and
checks the exact chunk boundary, complete referenced chain, receipt and allowed
disposition. No historical bytes or per-group directory entries are copied. Gaps are exactly `%{id, irreversible: true,
span, first_sequence, next_sequence}`; the same validator is used by planner,
index and parser. Sample-only gaps advance samples without consuming sequence.
Missing packets remain replay requests until the source declares irreversible
loss. Unknown tails never fabricate coordinates.

## Explicit owner and effect boundaries

`StreamWriter.start_link/1` requires owner, stream, fence, artifact directory,
root owner and absolute local monotonic `admit_by`/`wait_until`; limits,
predecessor and `terminal_only` are optional. The local live owner may be distinct
from the supervisor that starts the temporary child. File is the sole production
adapter. There is no timer, backend selector or global writer daemon.

`push/4` and `record_gap/4` stage only; `receipt/3` and `stats/3` are read-only.
They never append, install, seal, flush or query ownership files, including on
full groups, configuration boundaries and conflicting replay. A group is one
homogeneous frame sequence or one gap. Crossing a group bound returns
`:checkpoint_required` unchanged. A single oversized record or exhausted closure
reserve is a capacity refusal. `discard/3` resets accepted progress to the proven
receipt with no I/O; it does not clear a conflict latch.

Effects use `%{admit_by: monotonic_ms, wait_until: monotonic_ms}` or the exact
equivalent keyword list, with `wait_until >= admit_by`. `checkpoint/3` commits the
entire pending group as exactly one generation; empty checkpoint performs no I/O.
`finish/3` requires empty staging and nonempty waveform evidence. `interrupt/4`
requires empty staging and an explicit bounded reason. `fail_conflict/3` discards
ambiguous staging and closes failed: committed conflicts retain an exact stored
fingerprint witness; volatile conflicts record `volatile_duplicate_conflict`
without inventing prior durable bytes or a sample interval.
An exact repeated terminal request returns the same `Closed` while the owner
lives; a different disposition or interruption reason returns `:terminal_conflict`.

Admission is exclusive at `admit_by`, checked after actual ownership checks and
immediately before entering the physical effect. One admitted immutable effect
may settle beyond that cutoff but before `wait_until`. No source joins it.
Known `{:not_committed, reason}` proves no durable advancement. Submitted timeout,
lost reply or uncertain effect returns `{:unknown, reason}`; staging timeout uses
`{:staging_unknown, reason}` because durable mutation is impossible. The PID is
permanently invalid for ordinary reuse. A timed-out open includes its PID in the
unknown result so the host can retire/monitor it.

No client timeout kills or unlinks the writer. `retire/3` validates actual owner
and fence, is allowed after expiry or closure, discards staging and closes through
the normal path without sealing. `retire_with_prefix/3` retires a live File writer
and returns its continuously verified `RecoveredPrefix` after known closure.
It discards volatile staging and never flushes or seals. Its provenance is bound
to the complete chunk set, exact current boundary and receipt, root incarnation,
file identities and nanosecond modification/change stamps. Retirement queues
behind admitted effects. An
expired original outcome wait makes the writer close and retire after that
operation completes. Owner/root death follows the same fail-stop path. A process
DOWN, SQL rollback or timeout does not independently prove cancellation of an OS
write; host gates remain settling until actual resource/root quiescence is known.

## Composition and cumulative limits

`RecordingPlan.preflight/1` is pure and runs before creating any artifact. It
checks strong descriptor identity, feasible aligned declared maximum frame,
selected group capacity, exact escaped identity, worst legal one-frame record,
aggregate history and both closure paths. It returns the selected limits and
payload/sample maxima, identity and reserve sizes, terminal-only flag and depth.
It does not authenticate, allocate or check a remote envelope.

| Budget | Default | Structural maximum |
|---|---:|---:|
| Pending native bytes | 262,144 | 262,144 |
| Group frames | 16 | 64 |
| Physical chunk bytes | 16,777,216 | 16,777,216 |
| Selected frame payload | 65,536, aligned to declared feasible frame | 65,536 |
| Duration policy | None | u64 coordinates; no format duration cap |
| Logical native bytes | 536,870,912 | 536,870,912 |
| Frames | 1,000,000 | 1,000,000 |
| Integrity spans | 100,000 | 100,000 |
| Aggregate generations | 100,000 | 100,000 |
| Aggregate journals / canonical index | 268,435,456 each | 268,435,456 each |
| Predecessor journals | 32 | 32 |
| Credit operations / encoded bytes | 32 / 262,144 | 64 / 262,144 |

Selected limits may be narrower. `duration_seconds` is optional host policy.
`max_frame_payload_bytes` must carry the descriptor's actual feasible declared
maximum; a lower source promise requires a correspondingly narrower descriptor.
`defaults/0` and `maximum/0` are separate. No checkpoint interval is a limit.

Every source attempt reserves its worst legal terminal plus a distinct
terminal-only successor identity/terminal, two closure spans and one future
predecessor reference. The terminal byte reserve includes the maximum durable
conflict witness and a possible full rollover preamble. Every new physical chunk
charges `160 + preamble_meta_bytes`; metadata/envelope and native-payload budgets
remain separate.
Before its identity, five generations must remain: identity, one operation,
normal terminal and two successor records. Source attempts have at most 31
predecessors. Terminal-only admission needs an imported exact prefix and two
remaining generations; it may use the final link and only interrupt. Imports
retain aggregate bytes/generations/frame/span/index charges; a receipt's
journal generation remains local. Reservations are conservative arithmetic,
not persisted records or automatic rollover.

Staging computes payload hash, fingerprint and canonical frame metadata once.
It detaches a payload sliced from a larger backing binary when retaining it, so
pending native-byte accounting also bounds retained payload backing storage.
After a successful open, the writer releases startup options and recovered-prefix
inputs; the adopted storage view owns the retained recording history.
Exact group-metadata size adds each frame's contribution and re-encodes only
fixed logical/commitment fields. Commit concatenates native bytes, hashes the
payload once, checks final canonical metadata size, then derives physical segment
offsets from the selected chunk and exact encoded record position. Offsets never
appear in record metadata. Pressure is true when the next
selected maximum payload cannot fit, the frame cap is reached, or a conservative
complete next-body bound exceeds 65,424 bytes. A gap is always pressure-due.
Conservative index entry growth is charged incrementally so admitted evidence
can be represented in the bounded required index.

## Scheduling, recovery and generic reads

`CheckpointSchedule.new/1`, `plan/4`, `matches?/2` are pure. `plan` returns
`{decision, schedule}` where decision is `:idle`, `:due` or
`{:at, deadline, token}`. Tokens increase for new groups; empty settlement clears
them. Repeated stages preserve the oldest deadline. Owners keep an unchanged
one-shot timer, synchronously checkpoint at pressure before accepting a fresh
pipelined suffix, and ignore stale tokens. Stats expose exact pending body bytes,
accepted coordinates, pressure and oldest pending age. The SDK never flushes on behalf of a late owner. The oldest timestamp and age
are both nil when staging is empty.

`Storage.File.recover/2` is read-only and verifies every referenced chunk and
logical waveform occurrence in chain order. It checks preambles, complete record
checksums, canonical metadata, exact receipt boundaries and logical coverage.
Unterminated prefixes have `index: nil`. A valid empty rolled preamble returns
the preceding chunk's receipt and marks the uncommitted tail; a known receipt
requiring a missing later generation returns `:missing_committed_record`.
A complete conflicting preamble is corruption. Old fences remain read-only.
Recovery never truncates evidence or reuses an old chunk filename for writing.

`confirm_prefix/2` additionally syncs surviving referenced chunks and their
directories before confirming uncertain writes. Pass `verified_prefix: prefix`
from quiescent retirement or prior confirmation to reuse a continuously verified
view from the same root incarnation. Reuse checks the exact identity/receipt,
full chunk set, trusted namespace and inode/nanosecond timestamps in bounded
batches. It performs no historical payload reads, per-segment links or historical
file syncs. A changed root, stale token, unexpected mutation or uncertain tail
forces cold validation. GNU `stat` supplies the nanosecond stamps on the supported
Linux host; missing or failing stamp evidence cannot authorize warm reuse.

`reconcile_terminal/2` independently verifies and confirms the terminal history,
then exclusively installs and verifies the exact index. It never synthesizes a
missing terminal. Timeouts are positive and bounded to 300 seconds; read failure
and uncertain publication remain distinct, and blocked workers retain their
attempt/root obligations until actual quiescence.

`prepare_successor/2` verifies an exact predecessor reference outside SQL and
creates the fresh target directory. It returns a `RecoveredPrefix` carrying
local preparation bound to target path/fence, descriptor, exact predecessor
receipt/offset, root incarnation and source/target change stamps. It does not
copy, link or rewrite historical data and publishes no new identity. Under fresh
host authority, `start_link` validates those bindings and publishes only the
preflighted new MEH4 preamble and generation-1 identity. A partial preparation
earns no receipt; the host retains its quota until quiescence is established.
Preparation uses the same File adapter and creates no durable ticket or daemon.

`read_verified_index(dir, digest, expected, max_bytes)` requires an explicit
positive byte cap no larger than `RecordingLimits.maximum().index_bytes`. The
expected map contains exactly root_owner,
index_digest, stream_id, source_epoch, descriptor_ref, fence and journal_id. It
checks actual immutable index bytes/digest and provenance. The returned
`VerifiedIndex` holds index identity, stamp/root token and segment lookup, with
no application-specific manifest. Each segment has exactly `fence`, `chunk`, `record_offset`,
`payload_offset`, `byte_size`, `sha256`, `first_sample`, `end_sample`,
`first_sequence`, `next_sequence`, `descriptor_ref`, `config_epoch`.
`read_verified_segment/3` rechecks provenance, resolves the validated sibling
fence and bounded chunk range, and hashes the exact returned native bytes. Authorization belongs to the host before every read.
Tokens cannot survive a root restart or replace full journal verification.

Root ownership is the host's real Linux/POSIX `flock`, stable incarnation and
trusted service-owned absolute root. File retains its local per-attempt lock,
path ancestry/UID/mode/symlink checks at open, mutation, recovery and reads.
Ownership is checked again before journal publication. Resource transfer is
adopted before result validation; newly acquired untransferred resources are
closed by the adapter, transferred resources by the receiver. An invalid open
result or terminal value cannot discard the newly transferred handle; the
writer retires with an unknown outcome and closes that handle. No global UID
cache, production ExUnit detection or process-dictionary selector is shipped.

## Clock, credit and projections

`ClockAlign` retains its exact affine polytope. The caller supplies at most 64
bounded probes; the 65th is rejected before sorting. Exact policy/probe/query/
anchor keys, bounded generation (u64, UTF-8 ID or pair), signed timestamps and
positive-denominator rationals are validated before arithmetic. Intermediate
numerators/denominators are guarded to 4,096 bits; exhaustion returns
`{:unavailable, :arithmetic_limit}` without clipping. A fit is an opaque local
solver value. Serialized estimates must be rebuilt from their bounded facts and
compared once per review context before repeated queries. Holdover, contradiction,
stale/generation mismatch and outward-rounded intervals remain explicit.

`ControlInterlock.device_decide(cached, command, actual_epoch, capacity?)` consumes
`:missing` or `{:cached, exact_entry}`, never a second host ledger. Exact historic
results remain readable at capacity or expiry. Missing commands need current
configuration/deadline and explicit host capacity. Request-side 256-entry
historical unknown-outcome retention is a separate bound.

On a resumed connection, the owner first verifies the initial receipt/handoff and
its retained local coverage. After `Credit.new`, initialize the public pure value
with `%{ledger | cursor: {receipt.durable_sequence, receipt.durable_sample},
receipt: receipt}`. The opaque local binding includes atom-key expected receipt
identity alongside the exact transport identity. An incoming ACK cannot seed
an otherwise unproven nonzero cursor or discard source retention.

Credit operations are exact maps with id, fingerprint, bytes, kind (`:frame` or
`:gap`), first_sequence, first_sample, sequence and sample (the latter two are
end-exclusive). The opaque connection binding also contains expected receipt
identity. Reservation verifies contiguous local operation coverage; a gap is
alone until durable ACK. ACK validates receipt identity/progression and exact
covered endpoints. Refusal releases only the final independent reservation;
otherwise invalidate the connection. No credit operation deletes local evidence.

`Format.Wav.header/4` returns `{:ok, header, pad}`. Pad is empty for even bytes or
one zero byte for odd bytes. Data size remains native B; RIFF size is
`36+B+(B mod 2)` with maximum B `0xFFFFFFDA` before frame alignment. Rate is
integral and positive; block alignment and byte rate must fit. Emit exactly
verified PCM between header and pad and include pad in response length. Separate
segments are projected separately unless a verified homogeneous contiguous
interval has been established.

The installed-package recipe is
[examples/standalone_owner](../examples/standalone_owner/README.md). Qualification
must run its timer/pressure/owner-death and replay tests in an external Mix project,
then independently verify its recorded software-source artifacts. Such tests
prove integration only; real OEM source fidelity and power-loss hardware claims
require separately named qualification. Compilation, formatting, ExUnit,
Dialyzer, Credo, ExDoc, native filesystem and installed-artifact gates are never
inferred from source or Python/Node checks; unavailable gates are **NOT RUN**.
