# Current byte and typed formats

This document specifies the sole current MedEx 0.5.0 representation. It is
sufficient to implement a read-only verifier without Elixir or Fabric. API
revision 3 is independent of the unchanged MEX1 wire version. Journal identity
is `medex.journal.v3`; StreamIndex schema is `3`. Wrong schemas are invalid.
There is no compatibility decoder, conversion or migration.

`qualification/verify_artifact.py` is an independent Python standard-library
qualification oracle. `core/med_core/test/fixtures/current_format/golden_vectors.json` pins every byte of
its current-format examples; Python, Node and Elixir conformance tests read
those same files. The verifier is not a production adapter, authorization
service, writer, repair tool or assertion of physical power-loss durability.

## Canonical JSON

All documents are UTF-8 with no whitespace. Object keys match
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
more than 16 nested containers before allocating decoded values. Record bodies
are at most 65,424 bytes; encoded indexes at most 268,435,456 bytes.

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

## MEJ1 journal and immutable objects

The current attempt journal is `stream.mejournal`. PCM objects are
`<sha256>.pcm` directly in that trusted attempt directory. Frozen imported
journals are `<sha256>.prefix`; installed indexes are `<sha256>.index.mej1`.
The object name is the SHA-256 of the exact complete file bytes.

Each envelope consists of:

1. Fixed header: `MEJ1` (4 bytes), body size (u32 big endian), generation
   (u64 big endian, starts at 1), previous raw digest (32 bytes, initial zeros).
2. Header check: SHA-256(`medex.header.v1` + NUL + fixed header), 32 bytes.
3. Exact canonical body, at most 65,424 bytes.
4. Record digest: SHA-256(`medex.journal.v1` + NUL + fixed header + header check
   + body), 32 bytes. Envelope overhead is 112 bytes.

The hash domains remain v1. The first record has exactly `type="identity"`,
`schema="medex.journal.v3"`, `stream` (complete descriptor), `fence`,
`journal_id`, `predecessor`. Predecessor is null or exactly `prefix`, `size`
(positive canonical decimal), `receipt` (the nine-field map). Verify its actual
file length/digest, full imported chain/objects and exact ending receipt. Its
stream is identical and fence/journal differ. Finished or failed prefixes
cannot continue; an interrupted prefix may continue under host authority.

A chunk has exactly `type="chunk"`, `segment`, `frames`. Segment has exactly
`key`, `sha256`, `byte_size`, `first_sample`, `end_sample`, `first_sequence`,
`next_sequence`, `descriptor_ref`, `config_epoch`. A chunk contains 1–64 frame
metadata entries and ≤262,144 native bytes, subject to the canonical record
limit. Each metadata entry has exactly `sequence`, `first_sample`,
`sample_count`, `payload_sha256`, `fingerprint`. Slice the object by declared
width and sample count; verify exact exhaustion, per-frame digest/fingerprint,
contiguous sample and sequence positions and homogeneous configuration.
Unknown configuration creates a `configuration_unknown` span from
`frame_header` over the chunk's full sample interval.

A gap record has exactly `type="gap"`, `gap`. There is no synthetic PCM fill.
A terminal has `type="terminal"`, `status` (`finished`, `interrupted`, `failed`),
`reason`. Durable duplicate conflict adds exactly `conflict` with `family`
(`frame` or `gap`), `id`, `attempted`, `stored`: the stored fingerprint must
match prior durable history and differ from the attempted fingerprint. Its
integrity span refers to that operation ID, with source
`writer_replay_comparison` and context `identity_family`, `attempted_sha256`,
`stored_sha256`. A `volatile_duplicate_conflict` failed terminal has no false
stored witness. Finished evidence requires at least one real waveform segment.
No record is legal after any terminal.

A complete wrong magic/header/check/length/chain/body/digest is corruption.
Only incomplete EOF with a matching magic prefix, or an authenticated fixed
header followed by incomplete body/digest, can be an uncertain torn tail.
Never truncate to hide corruption. A known receipt beyond that recovered prefix
is rollback. A read-only scan does not prove surviving unknown writes were
synced: `confirm_prefix` performs required object/directory and journal barriers.
Orphan objects and temporaries are not evidence.

## Index and aggregate limits

An index is the exact deterministic canonical projection of terminal history,
with `schema_version="3"`, `stream`, `fence`, `journal_id`,
`journal_generation`, `journal_digest`, `segments`, `spans`, `gaps`, `terminal`,
`terminal_reason`, `predecessor`, `next_sequence`, `next_sample`. It includes
imported coverage, the current identity and the current predecessor reference.
Index parsing is structural. Independent terminal verification compares the
entire projection to the actual installed bytes and content-addressed name.
An unterminated journal has no terminal index.

The segment array preserves source order; a segment cannot move either cursor
backward, and contiguous sample ranges also have contiguous sequence ranges.
Each segment contains at most 64 frames. Native-byte and frame totals are
bounded across the entire array. Sorted segment/gap ranges cover exactly from
zero to the terminal sample/sequence cursors, without holes or overlap. A
predecessor's durable cursors cannot exceed those terminal cursors. These are
typed-index constraints even when no physical journal is being read.

Across all imported and current history: ≤536,870,912 logical native bytes,
≤1,000,000 source frames, ≤100,000 generations and spans each,
≤268,435,456 journal bytes (all distinct imported prefix lengths plus current
journal), ≤32 predecessor journals, and ≤268,435,456 encoded index bytes.
There is no recording-format time limit. Source-writable admission reserves
its own terminal plus a distinct terminal-only successor identity and terminal,
including byte/span/index headroom and one predecessor link. At least five
aggregate generations must remain before a source identity; terminal-only
admission needs two and an imported confirmed prefix. No source bytes can be
admitted in a terminal-only writer. These are admission guarantees; readers
verify actual bounded history and never infer that an absent terminal existed.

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

The current decoder also bounds every array to 100,000 entries in a lexical
prescan before JSON allocation, in addition to the byte and nesting limits.
Typed collections impose their smaller limits afterward. Quoted delimiters and
escaped quotes do not change lexical depth or array cardinality.
