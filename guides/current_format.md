# Current byte and typed formats

This specification defines the current MedEx 0.7.1 binary and typed formats for
implementers of independent read-only verifiers. API revision 3, journal identity
`medex.journal.v4` and `StreamIndex` schema `4` are distinct from the unchanged
MEX1 wire version. Reject unsupported schemas; there is no compatibility decoder,
conversion or migration.

`qualification/verify_artifact.py` is an independent Python standard-library
qualification oracle. `core/med_core/test/fixtures/current_format/golden_vectors.json` pins every byte of
its current-format examples; Python, Node and Elixir conformance tests read
those same files. The verifier is not a production adapter, authorization
service, writer, repair tool or assertion of physical power-loss durability.

## Canonical JSON

Canonical JSON uses UTF-8 with no insignificant whitespace. Object keys match
`[A-Za-z0-9_.:-]+` and sort by ASCII byte order; arrays retain their order.
Values are strings, booleans, null, arrays or objects. JSON numeric primitives
are forbidden. Fields with integer meaning contain canonical decimal strings:
no plus sign, leading zero, exponent or negative zero. Unsigned fields are
0 through 18446744073709551615 unless a narrower field bound is specified;
signed fields have magnitude at most that value. Rational rates are ordered
positive `[numerator, denominator]` decimal string pairs, without reduction.

Escape quotes and backslashes; use `\b`, `\f`, `\n`, `\r`, `\t` for those
controls. Other code points below 32 use lowercase four-digit `\u` escapes.
Keep every other valid Unicode character literal. Reject duplicate keys,
noncanonical alternative encodings, numeric primitives, invalid UTF-8 and
more than 16 nested containers before allocating decoded values. Bound each
array to 100,000 entries in the same lexical prescan; quoted delimiters and
escaped quotes do not alter depth or cardinality. Typed collections may impose
smaller limits. Record metadata is at most 65,424 bytes, separate from its native payload;
encoded indexes are at
most 268,435,456 bytes.

A normal identifier is a nonempty UTF-8 string of at most 256 bytes. Digests
are exactly 64 lowercase hexadecimal characters. SHA-256 always covers actual
bytes. Schema values and numeric coordinates below are decimal strings.

## Descriptors and pure values

A descriptor has exactly these keys:

```
acquisition_id boot_id capabilities channels clock descriptor_ref encoding
layout modality sample_rate schema_version source_epoch source_processing
source_ref stream_id
```

`schema_version="1"`, `layout="interleaved"`, and `encoding` is `s16le`,
`s24le` or `s32le`. Samples are signed little-endian integers, interleaved by
channel. There are 1–32 unique named channels. Modality matches
`[a-z][a-z0-9_.-]*:[a-z][a-z0-9_.-]*`. Source epoch is u32. Descriptor digest
is SHA-256 of the canonical descriptor after omitting `descriptor_ref`.
Every descriptor parser verifies this binding; a matching digest authenticates
neither the physical source nor its claims.

| Nested field | Exact representation |
|---|---|
| Channel | `id`, `label`, `unit`, `calibration` |
| Calibration | `"unknown"`, or `zero`, nonzero `scale_num`, positive `scale_den`, `reference`; calibrated units must be known |
| Capabilities | `encodings` (≤3), `max_frame_samples` (positive u32), `max_payload_bytes` (1–65,536), `replay` (`none` or `durable_spool`), `commands` (≤32) |
| Clock | `"unknown"`, or `domain_id`, `boot_id`, `generation` (u64), `tick_rate` (rational), `uncertainty_ticks` (`"unknown"` or u64) |
| Processing | `"unknown"`, or ≤32 facts, each exactly `name`, `origin` (`observed` or `claimed`), `value` |
| Tagged scalar | A string, boolean, `{"integer":"…"}`, or `{"unknown":true}` |

The typed atom `:unknown` is the sole unknown unit. The canonical string
`"unknown"` in channel and measurement units denotes that sentinel; a literal
unit with that name cannot be constructed. Other untagged sentinel fields are
calibration, descriptor clock, clock uncertainty, source processing, frame or
segment configuration epoch, measurement device status, device/receipt times
and their uncertainty, and status observed interval. Each parser interprets
them within its declared field. Scalar fields use `{"unknown":true}` for the
sentinel, so their literal string `"unknown"` remains an ordinary string.
Identifiers, labels, reasons and source-record IDs may contain that string.

Measurement schema 1 has exactly `schema_version`, `event_id`, `acquisition_id`,
`source_ref`, `boot_id`, `stream_id`, `source_epoch`, `gateway_sequence`,
`descriptor_ref`, `metrics`, `raw`, `source_record_id`, `device_status`,
`device_time`, `receipt_time`, `provenance`. The 1–32 metric keys are canonical
ASCII keys. Values are `["value",mantissa,exponent,unit]` (signed u64-magnitude
mantissa, exponent −18..18), or `["missing",reason]`. Raw is exactly
`{"base64":"…"}` for 1–16,384 bytes with canonical padded Base64, or
`{"sha256":"…"}`. A digest value does not prove bytes are retained.
`source_record_id` is null or an identifier. Device status is `"unknown"` or
≤32 keyed tagged scalars. Each known time map has exactly `clock_id`, `boot_id`,
`ticks` (signed), `uncertainty_ticks`. Provenance is ≤32 facts. A remote host
must check its complete message size separately; this local raw maximum need
not fit a transport envelope.

Status schema 1 has exactly `schema_version`, `event_id`, `acquisition_id`,
`source_ref`, `boot_id`, `stream_id`, `source_epoch`, `descriptor_ref`,
`sequence`, `code`, `observed_interval`, `source_alarm_id`, `state`,
`acknowledgement`. Interval is `"unknown"` or exactly `clock_id`, `earliest`,
`latest`, with signed ordered endpoints. State and acknowledgement are tagged
scalars. Source alarm ID is null or an identifier.

An integrity span has exactly `stream_id`, `source_epoch`, `code`, `source`,
`first_sample`, `end_sample`, `event_ids`, `record_refs`, `context`. Its subject
is either a positive half-open u64 sample interval with empty event IDs, or
both sample fields null and 1–256 event IDs. Record references are ≤64 IDs;
context has ≤32 canonical keys and tagged scalars. Codes are `source_gap`,
`configuration_unknown`, `duplicate_conflict`, `clock_unavailable`,
`device_status_invalid`, `source_processing_unverified`.

A gap is exactly `id`, `irreversible` (true), `span` (sample `source_gap`),
`first_sequence`, `next_sequence`. Both coordinates advance contiguously from
the prior prefix; next sequence may equal first sequence for sample-only loss.
A segment boundary has no loss meaning. Unknown loss has no invented interval.

## Durable receipt

Exactly nine fields, with no accepted or transport state:

```
stream_id source_epoch descriptor_ref fence journal_id journal_generation
journal_digest durable_sequence durable_sample
```

The generation is positive and journal-local. Same identity and generation
must mean identical bytes and coordinates. A higher generation changes the
digest and cannot regress either coordinate; a terminal can advance generation
at identical coordinates. Cross-fence progression requires exact authenticated
predecessor handoff. Parsing proves shape, never durability or authorization.
`Staged` is a separate process result and has no receipt serialization.

## MEX1 binary frame

All integers in this 48-byte header are big endian; the payload is declared
native little-endian PCM. Exact message length is mandatory.

| Offset | Size | Meaning |
|---:|---:|---|
| 0 | 4 | ASCII `MEX1` |
| 4 | 1 | Version 1 |
| 5 | 1 | Flags 0 |
| 6 | 2 | Header size 48 |
| 8 | 4 | Opaque transport stream handle |
| 12 | 4 | Source epoch |
| 16 | 4 | Configuration epoch; `0xffffffff` means unknown |
| 20 | 8 | Sequence |
| 28 | 8 | First sample |
| 36 | 4 | Positive sample count |
| 40 | 4 | Payload bytes, at most 65,536 |
| 44 | 4 | Reserved zero |
| 48 | B | Exact native bytes, no trailing data |

Authenticated transport binds the handle to a validated descriptor. Check
count × channel count × native value width, selected capabilities, matching
epoch and end-exclusive u64 arithmetic independently of frame syntax.

Frame fingerprint is SHA-256 of ASCII `medex.frame.v1`, one NUL, and the
canonical map of exactly `descriptor_ref`, `stream_id`, `source_epoch`,
`sequence`, `first_sample`, `sample_count`, `config_epoch`, `payload_sha256`.
Configuration unknown is the string `"unknown"`; other numbers are canonical
strings. This digest differs from the transport packet hash.

## Revision-4 append chunks

An attempt contains consecutive `00000001.mec4` through `99999999.mec4` chunk
names and, after terminal reconciliation, one `<sha256>.index.mej1` index.
A fresh fence has a distinct journal ID. Its first chunk begins with a `MEH4`
preamble and generation-1 `MEC4` identity. Old fences are strictly read-only:
all further recording uses a fresh successor fence in a sibling directory.
A trusted host validates the entire root and stream namespace before resolving
any predecessor or segment. Path identifiers are ordinary identifiers excluding
`.`, `..`, slash, backslash and NUL. A reference never supplies an absolute path.

Each chunk is bounded by a selected `chunk_bytes`, at most 16,777,216 bytes.
Records never cross chunk boundaries. Metadata and payload have separate limits:
1–65,424 canonical metadata bytes and 0–262,144 payload bytes. The maximum
encoded record is 327,684 bytes. Preflight requires the selected chunk size to
fit its preamble and the largest supported record and closure reservation.

### MEH4 chunk preamble

All integers are unsigned big endian. The preamble is not a journal generation
and consumes no source coordinates. It consists of the following 96-byte header,
a 32-byte header checksum, canonical metadata, and a 32-byte body checksum.

| Offset | Bytes | Field |
|---:|---:|---|
| 0 | 4 | ASCII `MEH4` |
| 4 | 4 | Chunk ordinal, 1–99,999,999 |
| 8 | 4 | Previous chunk ordinal; zero in chunk 1 |
| 12 | 8 | Exact previous chunk byte size; zero in chunk 1 |
| 20 | 8 | Last previous journal generation; zero in chunk 1 |
| 28 | 4 | Canonical metadata length |
| 32 | 32 | SHA-256 of complete previous chunk bytes; all zero in chunk 1 |
| 64 | 32 | Last previous MEC4 record digest; all zero in chunk 1 |
| 96 | 32 | Header checksum |
| 128 | M | Metadata with exactly `fence`, `journal_id`, `stream_id` |
| 128+M | 32 | Body checksum |

The header checksum is SHA-256 of ASCII `medex.chunk.preamble.v4`, one NUL,
and the fixed 96-byte header. The body checksum is SHA-256 of ASCII
`medex.chunk.preamble_body.v4`, one NUL, the fixed header, its checksum and the
exact metadata bytes. Total preamble size is `160 + M`. Every field must match
the attempt identity and the exact verified preceding chunk. The preamble
cannot independently advance a public receipt.

### MEC4 record envelope

| Relative offset | Bytes | Field |
|---:|---:|---|
| 0 | 4 | ASCII `MEC4` |
| 4 | 4 | Canonical metadata length M |
| 8 | 4 | Native payload length P |
| 12 | 8 | Attempt-local generation, starting at 1 |
| 20 | 32 | Previous raw record digest; all zero for generation 1 |
| 52 | 32 | Header checksum |
| 84 | M | Canonical metadata |
| 84+M | P | Exact native waveform bytes |
| 84+M+P | 32 | Record checksum |

Header checksum is SHA-256 of ASCII `medex.chunk.header.v4`, one NUL, and the
fixed 52-byte header. Record checksum is SHA-256 of ASCII
`medex.chunk.record.v4`, one NUL, fixed header, header checksum, metadata and
payload. Its lowercase hex is `Receipt.journal_digest`. Overhead is exactly
116 bytes. Generations and preceding record digests continue across rolls;
only each new attempt restarts at generation 1 and the all-zero digest.

Every metadata object includes `schema="medex.journal.v4"` and one of these
exact record shapes. No additional keys or numeric JSON primitives are allowed.

| Type | Additional exact keys | Payload |
|---|---|---|
| `identity` | `stream`, `fence`, `journal_id`, `predecessor` | Empty |
| `group` | `first_sample`, `end_sample`, `first_sequence`, `next_sequence`, `descriptor_ref`, `config_epoch`, `payload_bytes`, `payload_sha256`, `frames` | Positive, equal to `payload_bytes` |
| `gap` | `gap` | Empty |
| `terminal` | `status`, `reason`, and `conflict` only as specified below | Empty |

Identity occurs exactly once, at generation 1, and binds the complete validated
stream descriptor. Predecessor is null or exactly `fence`, `journal_id`, `chunk`,
`end_offset`, `receipt`. Chunk and end offset are canonical decimal strings;
the receipt has the nine fields above and exactly matches that fence/journal.
Resolve its validated fence as a sibling of this attempt, verify its complete
ancestor chain up to the exact referenced record boundary, and match its actual
ending receipt. A distinct fence and journal ID are mandatory. Reject cycles,
duplicate journal identities, missing ancestors and finished/failed predecessors.
An interrupted predecessor can continue under host authority. Bytes past the
referenced boundary remain preserved and confer no authority on the successor.
No predecessor data is copied or linked into the new attempt.

A group contains 1–64 frames and homogeneous configuration. Each frame entry has
exactly `sequence`, `first_sample`, `sample_count`, `payload_sha256`, `fingerprint`.
Slice the inline payload using the descriptor width and sample count, verifying
exact exhaustion, each payload hash and fingerprint, and contiguous source
coordinates. Group payload hash commits the concatenation. Unknown configuration
creates one `configuration_unknown` span from `frame_header` over that group's
sample interval. Gaps have no synthetic PCM fill.

Physical offsets never appear in group metadata. A verified record derives a
`SegmentRef` with exactly these twelve fields:

```
fence chunk record_offset payload_offset byte_size sha256 first_sample
end_sample first_sequence next_sequence descriptor_ref config_epoch
```

`record_offset` addresses its MEC4 header, `payload_offset = record_offset +
84 + M`, `byte_size = P`, and `sha256 = payload_sha256`. Offsets and payload
must fit the bounded chunk; logical coordinates and descriptor/configuration
must match the verified group. The index uses these references for bounded
range reads and verifies the actual returned bytes against the payload hash.

### Terminal disposition

| Status | Reason | Conflict field | Required evidence |
|---|---|---|---|
| `finished` | Valid identifier excluding both conflict reasons | Forbidden | At least one committed waveform segment |
| `interrupted` | Valid identifier excluding both conflict reasons | Forbidden | Zero or more waveform segments |
| `failed` | `volatile_duplicate_conflict` | Forbidden | Conflict against staged-only data |
| `failed` | `duplicate_conflict` | Required | Exact committed fingerprint witness |

All other failed reasons are invalid. A durable conflict map has exactly `family`
(`frame` or `gap`), `id`, `attempted`, `stored`; both digests are lowercase
SHA-256, differ, and `stored` equals the verified prior operation fingerprint.
Its `duplicate_conflict` span refers to that operation ID, uses source
`writer_replay_comparison`, and has context `identity_family`,
`attempted_sha256`, `stored_sha256`. It invents no sample interval.
No record is legal after any terminal.

### Publication, rolling and recovery

Build the complete record before physical admission. An ordinary checkpoint
appends metadata and payload together, checks the exact resulting offset and
syncs that same file before returning its receipt. On a roll, seal the preceding
chunk's exact digest/length, exclusively create the next chunk, write and sync
its preamble, and sync the directory before the first record in that chunk can
be acknowledged. Only the following MEC4 append advances generation or source
coordinates. The selected supported barrier is file sync; no datasync equivalence
is assumed. An uncertain write or failed barrier retires the attempt without
truncating evidence.

Validate complete fixed headers, checksums and bounds before allocating bodies.
A complete wrong magic/header/checksum/length/chain/body is corruption. Only an
incomplete final physical tail with a matching magic prefix, or an authenticated
header followed by an incomplete body/checksum, can be torn. An empty complete
rolled preamble must still exactly match the preceding chunk. With no known
receipt beyond it, report the preceding chunk's receipt and end offset, mark the
tail uncommitted, and require a fresh successor fence. A truncated final rolled
preamble has that same receipt rule. A complete conflicting preamble is
`corrupt_chunk_preamble`; a known generation absent beyond an empty/torn roll is
`missing_committed_record`. Never reuse that old fence or truncate its files.

Read-only recovery does not prove surviving uncertain bytes were synced.
`confirm_prefix` reestablishes the required chunk and directory barriers. A
quiescent `retire_with_prefix` result from the same root incarnation can reuse
its continuously maintained digest and verified record view. Reuse validates the
exact receipt, complete chunk set, current boundary, inode identity and
nanosecond modification/change stamps. Size alone is insufficient. Root restart,
changed bytes, changed namespace, a stale token or an uncertain tail forces cold
validation. The warm path does not reread, link or sync historical waveform
payloads. Unsupported storage layouts and schemas are rejected without mutation.

### Worked two-frame vector

`golden/worked-group-v4.mec4` is an isolated 912-byte encoding, independently
reproduced from `worked-group-v4.json`. With record offset 1,024, generation 2,
780 metadata bytes and 16 native bytes, the fixed header occupies `[1024,1076)`,
header checksum `[1076,1108)`, metadata `[1108,1888)`, payload `[1888,1904)`, and
record checksum `[1904,1936)`. Thus the derived payload offset is 1,888.

| Commitment | SHA-256 |
|---|---|
| Descriptor label | `6ab55a23a96d6c65f0605bfffcdc4ac56f10545a418698a5add38029cde356ad` |
| Previous record label | `9135e7ebfebecba0afa8091073def7a39451247eeb95e6d080ef04623122e01d` |
| Group payload | `e3fd6a0a483c5b121ce5f2ca94a5a3b5115f6a02a4605cd7c903f9b76f3ec7db` |
| Header checksum | `ea0506aafe2bca482e0bccd409fb3f9a104886fd7fe68c96aeff8bb223ea167e` |
| Record checksum | `795594ff41d778ff5c7809a622ad1e90691489ea623f908ddccd22852aed83e1` |

These label-derived identities do not constitute a complete artifact. Separate
`terminal-v4`, `rollover-v4`, `empty-roll-v4`, `conflict-v4` and `successor-v4`
fixtures use real descriptors, valid preambles and generation-1 identity records.
The shared negative corpus includes bad headers/lengths/payloads and a failed
terminal with an arbitrary reason. Elixir, Python and JavaScript consume the
same golden bytes; unaffected MEX1 and receipt vectors retain their exact bytes.

## Index and aggregate limits

An index is the deterministic canonical projection of terminal history with
`schema_version="4"`, `stream`, `fence`, `journal_id`, `journal_generation`,
`journal_digest`, `segments`, `spans`, `gaps`, `terminal`, `terminal_reason`,
`predecessor`, `next_sequence`, `next_sample`. It includes imported coverage and
the current identity and predecessor. Independent terminal verification compares
the entire projection with the actual installed bytes and content-addressed name.
An unterminated attempt has no terminal index. Parsing proves structure only.

Segments retain source order and cannot regress either cursor; contiguous sample
ranges also have contiguous sequence ranges. Each segment contains at most 64
frames. Sorted segment/gap ranges cover exactly from zero to terminal cursors,
without holes or overlap. A predecessor's durable cursors cannot exceed them.
Every reference is bounded independently before any physical read.

Across imported and current history: at most 536,870,912 logical native bytes,
1,000,000 source frames, 100,000 generations and spans each, 268,435,456 metadata
journal bytes, 32 predecessor attempts and 268,435,456 encoded index bytes.
Journal accounting includes every distinct preamble and record metadata/envelope;
native payload bytes have their separate logical budget. Shared physical chunks
are retained once while each logical occurrence pays its logical limits.
There is no recording-format duration limit.

Source admission reserves its own worst legal terminal and a distinct
terminal-only successor identity and terminal, with byte/span/index headroom and
one predecessor reference. Terminal reserve includes the maximum durable conflict
witness and a possible `160 + preamble_meta_bytes` rollover. Every actual rollover
charges its full preamble. At least five aggregate generations must remain before
a source identity; terminal-only admission needs two and an imported confirmed
prefix. A terminal-only writer accepts no source bytes. Reservations never
substitute for actual records, syncs or verified terminal evidence.

## WAV projection

PCM WAV has its standard 44-byte RIFF/`fmt `/`data` header. With B native bytes,
`data` size is B, RIFF size is `36+B+(B mod 2)`, and the consumer emits exactly
header + native bytes + a zero byte iff B is odd. The pad is not evidence PCM.
Require positive integral sample rate, whole interleaved frames, u32 byte rate,
valid block alignment, and B ≤ 4,294,967,258 before alignment. The next odd
value overflows RIFF after its mandatory pad. `Format.Wav.header/4` returns
`{:ok, header, pad}`; HTTP content length includes the pad.

## Running the independent checks

```sh
python3 qualification/test_verify_artifact.py
node --test qualification/golden_vectors_test.mjs
python3 qualification/verify_artifact.py artifact /absolute/attempt \
  --known-receipt /absolute/trusted-receipt.mej1
python3 qualification/verify_artifact.py wav /absolute/verified-segment.wav
python3 qualification/verify_artifact.py mex1 /absolute/frame.bin \
  --descriptor /absolute/descriptor.mej1
```

`--terminal-recorded` permits absent index and reports that distinction;
`--allow-open` reports an unterminated/torn prefix without claiming verified
completion. Neither option proves durability of unknown writes. Supply trusted
expected identity and prior receipts from the owning host. The full qualification
runner checks actual installed SDK output, not only these independent fixtures.

