#!/usr/bin/env python3
"""Reproduce revision-4 golden bytes using independent, explicit byte formulas.

No SDK writer or independent decoder is imported. --check compares every byte
and the manifest without changing the source tree. Other format fixtures are
fixed inputs; MEX1, descriptor, event and receipt-vector contracts are unchanged.
"""
from __future__ import annotations
import argparse
import copy
import hashlib
import json
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parents[1] / "core/med_core/test/fixtures/current_format"
SCHEMA = "medex.journal.v4"
ZERO = "0" * 64


def encoded(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def sha(value):
    return hashlib.sha256(value).hexdigest()


def envelope(generation, previous, record, payload=b""):
    body = encoded(record)
    header = struct.pack(">4sIIQ32s", b"MEC4", len(body), len(payload), generation,
                         bytes.fromhex(previous))
    check = hashlib.sha256(b"medex.chunk.header.v4\0" + header).digest()
    checksum = hashlib.sha256(b"medex.chunk.record.v4\0" + header + check + body + payload).digest()
    return header + check + body + payload + checksum, checksum.hex()


def preamble(fence, journal_id, stream_id, ordinal=1, prior=b"", generation=0, previous=ZERO):
    metadata = encoded({"fence": fence, "journal_id": journal_id, "stream_id": stream_id})
    fixed = struct.pack(">4sIIQQI32s32s", b"MEH4", ordinal, ordinal - 1, len(prior), generation,
                        len(metadata), hashlib.sha256(prior).digest() if prior else bytes(32),
                        bytes.fromhex(previous))
    check = hashlib.sha256(b"medex.chunk.preamble.v4\0" + fixed).digest()
    checksum = hashlib.sha256(b"medex.chunk.preamble_body.v4\0" + fixed + check + metadata).digest()
    return fixed + check + metadata + checksum


def spec():
    return json.loads((ROOT / "golden/descriptor.mej1").read_bytes())


def span(first="1", end="2"):
    return {"stream_id": "research", "source_epoch": "7", "code": "source_gap",
            "source": "recorded_source", "first_sample": first, "end_sample": end,
            "event_ids": [], "record_refs": [], "context": {"cause": "known_loss"}}


def frame(stream, sequence, first_sample, payload, config="2"):
    width = {"s16le": 2, "s24le": 3, "s32le": 4}[stream["encoding"]] * len(stream["channels"])
    fields = {"descriptor_ref": stream["descriptor_ref"], "stream_id": stream["stream_id"],
              "source_epoch": stream["source_epoch"], "sequence": str(sequence),
              "first_sample": str(first_sample), "sample_count": str(len(payload) // width),
              "config_epoch": config, "payload_sha256": sha(payload)}
    result = {key: fields[key] for key in ("sequence", "first_sample", "sample_count", "payload_sha256")}
    result["fingerprint"] = sha(b"medex.frame.v1\0" + encoded(fields))
    return result


def build_artifact(*, predecessor=None, inherited=None, frame_sequence=0, first_sample=0,
                   finish=True, with_gap=True, fence="fence-1", roll=False, terminal=None,
                   journal_id=None):
    stream = spec(); journal_id = journal_id or "journal-" + fence; pcm = b"\x00\x01\x80"
    identity = {"type": "identity", "schema": SCHEMA, "stream": stream, "fence": fence,
                "journal_id": journal_id, "predecessor": predecessor}
    one = frame(stream, frame_sequence, first_sample, pcm)
    group = {"type": "group", "schema": SCHEMA, "first_sample": str(first_sample),
             "end_sample": str(first_sample + 1), "first_sequence": str(frame_sequence),
             "next_sequence": str(frame_sequence + 1), "descriptor_ref": stream["descriptor_ref"],
             "config_epoch": "2", "payload_bytes": str(len(pcm)), "payload_sha256": sha(pcm),
             "frames": [one]}
    records = [identity, group]; payloads = [b"", pcm]
    inherited = inherited or {"segments": [], "gaps": [], "spans": []}
    segments = copy.deepcopy(inherited["segments"])
    gaps = copy.deepcopy(inherited["gaps"]); spans = copy.deepcopy(inherited["spans"])
    next_sample = first_sample + 1
    if with_gap:
        missing = {"id": "gap-1", "irreversible": True, "first_sequence": str(frame_sequence + 1),
                   "next_sequence": str(frame_sequence + 1),
                   "span": span(str(next_sample), str(next_sample + 1))}
        gaps.append(missing); spans.append(missing["span"])
        records.append({"type": "gap", "schema": SCHEMA, "gap": missing})
        payloads.append(b""); next_sample += 1
    terminal = terminal or {"status": "finished", "reason": "source_complete"}
    if finish:
        records.append({"type": "terminal", "schema": SCHEMA, **terminal}); payloads.append(b"")
        if terminal.get("reason") == "duplicate_conflict" and "conflict" in terminal:
            conflict = terminal["conflict"]
            spans.append({"stream_id": stream["stream_id"], "source_epoch": stream["source_epoch"],
                          "code": "duplicate_conflict", "source": "writer_replay_comparison",
                          "first_sample": None, "end_sample": None, "event_ids": [conflict["id"]],
                          "record_refs": [], "context": {"identity_family": conflict["family"],
                          "attempted_sha256": conflict["attempted"], "stored_sha256": conflict["stored"]}})
    chunks = {}; ordinal = 1; previous = ZERO; receipts = []; boundaries = []
    chunk = preamble(fence, journal_id, stream["stream_id"])
    for generation, (record, payload) in enumerate(zip(records, payloads), 1):
        if roll and generation == 3:
            chunks[f"{ordinal:08d}.mec4"] = chunk; ordinal += 1
            chunk = preamble(fence, journal_id, stream["stream_id"], ordinal, chunk, generation - 1, previous)
        offset = len(chunk)
        raw, previous = envelope(generation, previous, record, payload)
        if record["type"] == "group":
            segments.append({"fence": fence, "chunk": str(ordinal), "record_offset": str(offset),
                             "payload_offset": str(offset + 84 + len(encoded(record))),
                             "byte_size": str(len(payload)), "sha256": sha(payload),
                             **{k: record[k] for k in ("first_sample", "end_sample", "first_sequence",
                                                     "next_sequence", "descriptor_ref", "config_epoch")}})
        chunk += raw
        coordinate = ((frame_sequence, first_sample) if generation == 1 else
                      (frame_sequence + 1, first_sample + 1) if generation == 2 else
                      (frame_sequence + 1, next_sample))
        receipts.append({"stream_id": stream["stream_id"], "source_epoch": stream["source_epoch"],
                         "descriptor_ref": stream["descriptor_ref"], "fence": fence, "journal_id": journal_id,
                         "journal_generation": str(generation), "journal_digest": previous,
                         "durable_sequence": str(coordinate[0]), "durable_sample": str(coordinate[1])})
        boundaries.append((ordinal, len(chunk)))
    chunks[f"{ordinal:08d}.mec4"] = chunk
    index = {"schema_version": "4", "stream": stream, "fence": fence, "journal_id": journal_id,
             "journal_generation": str(len(records)), "journal_digest": previous, "segments": segments,
             "spans": spans, "gaps": gaps, "terminal": terminal["status"],
             "terminal_reason": terminal["reason"], "predecessor": predecessor,
             "next_sequence": str(frame_sequence + 1), "next_sample": str(next_sample)}
    if finish:
        raw = encoded(index); chunks[sha(raw) + ".index.mej1"] = raw
    return {"files": chunks, "records": records, "payloads": payloads, "receipts": receipts,
            "boundaries": boundaries, "index": index, "pcm": pcm, "stream": stream}


def worked_vector():
    stream = {"stream_id": "audio", "source_epoch": "1", "encoding": "s16le", "channels": [{}],
              "descriptor_ref": sha(b"medex.vector.descriptor.audio.48khz.s16le.v4")}
    a, b = struct.pack("<4h", 1, 2, 3, 4), struct.pack("<4h", 5, 6, 7, 8)
    previous = sha(b"medex.vector.identity.gen1.v4")
    record = {"config_epoch": "1", "descriptor_ref": stream["descriptor_ref"], "end_sample": "8",
              "first_sample": "0", "first_sequence": "0",
              "frames": [frame(stream, 0, 0, a, "1"), frame(stream, 1, 4, b, "1")],
              "next_sequence": "2", "payload_bytes": "16", "payload_sha256": sha(a + b),
              "schema": SCHEMA, "type": "group"}
    raw, checksum = envelope(2, previous, record, a + b)
    assert len(encoded(record)) == 780 and len(raw) == 912
    assert raw[52:84].hex() == "ea0506aafe2bca482e0bccd409fb3f9a104886fd7fe68c96aeff8bb223ea167e"
    assert checksum == "795594ff41d778ff5c7809a622ad1e90691489ea623f908ddccd22852aed83e1"
    segment = {"fence": "f_vec_01", "chunk": "1", "record_offset": "1024", "payload_offset": "1888",
               "byte_size": "16", "sha256": record["payload_sha256"],
               **{k: record[k] for k in ("first_sample", "end_sample", "first_sequence", "next_sequence",
                                       "descriptor_ref", "config_epoch")}}
    value = {"record_offset": 1024, "meta_len": 780, "payload_len": 16, "record_bytes": 912,
             "header_checksum": raw[52:84].hex(), "record_checksum": checksum,
             "previous_digest": previous, "metadata": record, "segment": segment}
    return raw, (json.dumps(value, sort_keys=True, indent=2) + "\n").encode()


def outputs():
    files = {}
    for name in ("canonical.mej1", "descriptor.mej1", "gap.mej1", "measurement.mej1",
                 "mex1-u64.bin", "odd-s24.wav", "status.mej1"):
        files[name] = (ROOT / "golden" / name).read_bytes()
    terminal = build_artifact()
    for name, data in terminal["files"].items(): files["terminal-v4/" + name] = data
    files["receipt.mej1"] = encoded(terminal["receipts"][-1])
    rolled = build_artifact(roll=True)
    for name, data in rolled["files"].items(): files["rollover-v4/" + name] = data
    empty = build_artifact(finish=False, with_gap=False)
    raw = empty["files"]["00000001.mec4"]
    files["empty-roll-v4/00000001.mec4"] = raw
    files["empty-roll-v4/00000002.mec4"] = preamble("fence-1", "journal-fence-1", "research", 2, raw, 2,
                                                                empty["receipts"][-1]["journal_digest"])
    prior = build_artifact(finish=False, with_gap=False, fence="f_prior")
    for name, data in prior["files"].items(): files["successor-v4/f_prior/" + name] = data
    predecessor = {"fence": "f_prior", "journal_id": "journal-f_prior", "chunk": "1",
                   "end_offset": str(prior["boundaries"][-1][1]), "receipt": prior["receipts"][-1]}
    child = build_artifact(predecessor=predecessor, inherited=prior["index"], frame_sequence=1,
                           first_sample=1, with_gap=False, fence="f_next")
    for name, data in child["files"].items(): files["successor-v4/f_next/" + name] = data
    witness = {"family": "frame", "id": "0", "attempted": sha(b"different replay"),
               "stored": terminal["records"][1]["frames"][0]["fingerprint"]}
    conflict = build_artifact(with_gap=False, terminal={"status": "failed", "reason": "duplicate_conflict",
                                                       "conflict": witness})
    for name, data in conflict["files"].items(): files["conflict-v4/" + name] = data
    invalid = build_artifact(with_gap=False, terminal={"status": "failed", "reason": "arbitrary_failure"})
    files["negative-v4/failed-arbitrary/00000001.mec4"] = invalid["files"]["00000001.mec4"]
    worked, details = worked_vector()
    files["worked-group-v4.mec4"] = worked; files["worked-group-v4.json"] = details
    corrupt = bytearray(worked); corrupt[52] ^= 1
    files["negative-v4/bad-record-header.bin"] = bytes(corrupt)
    corrupt = bytearray(worked); corrupt[-33] ^= 1
    files["negative-v4/bad-record-payload.bin"] = bytes(corrupt)
    oversized = struct.pack(">4sIIQ32s", b"MEC4", 65_425, 16, 2,
                            bytes.fromhex(sha(b"medex.vector.identity.gen1.v4")))
    files["negative-v4/oversized-metadata.bin"] = oversized + hashlib.sha256(
        b"medex.chunk.header.v4\0" + oversized).digest()
    p = preamble("fence-1", "journal-fence-1", "research")
    files["preamble-v4.bin"] = p
    bad = bytearray(p); bad[96] ^= 1
    files["negative-v4/bad-preamble-header.bin"] = bytes(bad)
    bad = bytearray(p); bad[-1] ^= 1
    files["negative-v4/bad-preamble-body.bin"] = bytes(bad)
    expected = {"descriptor_ref": terminal["stream"]["descriptor_ref"],
                "frame_fingerprint": terminal["records"][1]["frames"][0]["fingerprint"],
                "journal_generation": 4, "mex1_first_sample": "9007199254741001",
                "mex1_sequence": "9007199254740993", "pcm_sha256": sha(terminal["pcm"]),
                "receipt": terminal["receipts"][-1], "index_digest": sha(encoded(terminal["index"])),
                "empty_roll_receipt": empty["receipts"][-1], "conflict_receipt": conflict["receipts"][-1],
                "successor_receipt": child["receipts"][-1]}
    manifest = {"schema": "medex.current_golden.v4", "expected": expected,
                "origin": "Independent Python formulas from the published byte specification; no SDK writer output.",
                "negative_vectors": [
                    {"kind": "artifact", "path": "negative-v4/failed-arbitrary", "reason": "failed terminal requires conflict reason"},
                    {"kind": "record", "path": "negative-v4/bad-record-header.bin", "reason": "record header authentication"},
                    {"kind": "record", "path": "negative-v4/bad-record-payload.bin", "reason": "record digest"},
                    {"kind": "record", "path": "negative-v4/oversized-metadata.bin", "reason": "record header/length"},
                    {"kind": "preamble", "path": "negative-v4/bad-preamble-header.bin", "reason": "corrupt_chunk_preamble"},
                    {"kind": "preamble", "path": "negative-v4/bad-preamble-body.bin", "reason": "corrupt_chunk_preamble"}],
                "files": {name: {"bytes": len(data), "sha256": sha(data)} for name, data in sorted(files.items())}}
    return files, (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args(); files, manifest = outputs()
    if args.check:
        actual = {p.relative_to(ROOT / "golden").as_posix() for p in (ROOT / "golden").rglob("*") if p.is_file()}
        assert actual == set(files), "unexpected/missing golden files"
        for name, data in files.items():
            assert (ROOT / "golden" / name).read_bytes() == data, "golden bytes differ: " + name
        assert (ROOT / "golden_vectors.json").read_bytes() == manifest, "golden manifest differs"
        print(f"PASS {len(files)} reproducible revision-4 and unchanged format vectors")
    else:
        for name, data in files.items():
            path = ROOT / "golden" / name; path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (ROOT / "golden_vectors.json").write_bytes(manifest)
        print(f"Generated {len(files)} golden vectors")


if __name__ == "__main__": main()
