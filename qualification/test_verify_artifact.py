"""Independent current-format conformance; fixtures are built from byte formulas."""
import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import struct
import tempfile
import unittest

from verify_artifact import VerificationError, canonical, descriptor, measurement, receipt, stream_index, verify_artifact, verify_mex1, verify_wav


def encoded(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def sha(value):
    return hashlib.sha256(value).hexdigest()


def spec():
    value = {
        "schema_version": "1", "acquisition_id": "recorded-research-01",
        "source_ref": "research:multichannel", "boot_id": "boot-01", "stream_id": "research",
        "source_epoch": "7", "modality": "research:pressure", "encoding": "s24le",
        "channels": [{"id": "p", "label": "Pressure µV\n", "unit": "unknown", "calibration": "unknown"}],
        "sample_rate": ["250", "1"], "layout": "interleaved", "clock": "unknown",
        "source_processing": [{"name": "annotation", "origin": "observed", "value": "unknown"}],
        "capabilities": {"encodings": ["s24le"], "max_frame_samples": "100", "max_payload_bytes": "300", "replay": "durable_spool", "commands": []}
    }
    value["descriptor_ref"] = sha(encoded(value))
    return value


def span(first="1", end="2"):
    return {"stream_id": "research", "source_epoch": "7", "code": "source_gap", "source": "recorded_source",
            "first_sample": first, "end_sample": end, "event_ids": [], "record_refs": [], "context": {"cause": "known_loss"}}


def envelope(generation, previous, record):
    body = encoded(record)
    header = struct.pack(">4sIQ32s", b"MEJ1", len(body), generation, bytes.fromhex(previous))
    check = hashlib.sha256(b"medex.header.v1\0" + header).digest()
    digest = hashlib.sha256(b"medex.journal.v1\0" + header + check + body).digest()
    return header + check + body + digest, digest.hex()


def make_artifact(root, *, predecessor=None, frame_sequence=0, first_sample=0, finish=True, gap=True, fence="fence-1"):
    root.mkdir(parents=True, exist_ok=True)
    stream = spec()
    identity = {"type": "identity", "schema": "medex.journal.v3", "stream": stream, "fence": fence,
                "journal_id": "journal-" + fence, "predecessor": predecessor}
    pcm = b"\x00\x01\x80"
    payload_hash = sha(pcm)
    fields = {"descriptor_ref": stream["descriptor_ref"], "stream_id": stream["stream_id"],
              "source_epoch": "7", "sequence": str(frame_sequence), "first_sample": str(first_sample),
              "sample_count": "1", "config_epoch": "2", "payload_sha256": payload_hash}
    fingerprint = sha(b"medex.frame.v1\0" + encoded(fields))
    segment = {"key": payload_hash + ".pcm", "sha256": payload_hash, "byte_size": "3",
               "first_sample": str(first_sample), "end_sample": str(first_sample + 1),
               "first_sequence": str(frame_sequence), "next_sequence": str(frame_sequence + 1),
               "descriptor_ref": stream["descriptor_ref"], "config_epoch": "2"}
    frame = {key: fields[key] for key in ("sequence", "first_sample", "sample_count", "payload_sha256")}
    frame["fingerprint"] = fingerprint
    chunk = {"type": "chunk", "segment": segment, "frames": [frame]}
    records = [identity, chunk]
    gaps, spans = [], []
    next_sample = first_sample + 1
    if gap:
        missing = {"id": "gap-1", "irreversible": True, "first_sequence": str(frame_sequence + 1),
                   "next_sequence": str(frame_sequence + 1), "span": span(str(next_sample), str(next_sample + 1))}
        gaps.append(missing); spans.append(missing["span"])
        records.append({"type": "gap", "gap": missing}); next_sample += 1
    if finish:
        records.append({"type": "terminal", "status": "finished", "reason": "source_complete"})
    journal, previous, receipts = b"", "0" * 64, []
    for generation, record in enumerate(records, 1):
        raw, previous = envelope(generation, previous, record); journal += raw
        coordinate = (0, 0) if generation == 1 and predecessor is None else (frame_sequence, first_sample) if generation == 1 else (frame_sequence + 1, first_sample + 1) if generation == 2 else (frame_sequence + 1, next_sample)
        receipts.append({"stream_id": "research", "source_epoch": "7", "descriptor_ref": stream["descriptor_ref"],
                         "fence": fence, "journal_id": identity["journal_id"], "journal_generation": str(generation),
                         "journal_digest": previous, "durable_sequence": str(coordinate[0]), "durable_sample": str(coordinate[1])})
    (root / "stream.mejournal").write_bytes(journal)
    (root / segment["key"]).write_bytes(pcm)
    index = {"schema_version": "3", "stream": stream, "fence": fence, "journal_id": identity["journal_id"],
             "journal_generation": str(len(records)), "journal_digest": previous, "segments": [segment],
             "spans": spans, "gaps": gaps, "terminal": "finished", "terminal_reason": "source_complete",
             "predecessor": predecessor, "next_sequence": str(frame_sequence + 1), "next_sample": str(next_sample)}
    if finish and predecessor is None:
        raw = encoded(index); (root / (sha(raw) + ".index.mej1")).write_bytes(raw)
    return {"records": records, "receipts": receipts, "index": index, "pcm": pcm, "stream": stream}


class CurrentFormatTest(unittest.TestCase):
    def test_array_allocation_bound_and_quoted_delimiters(self):
        value = b'[' + b','.join([b'"[,]\\\""'] * 100_000) + b']'
        self.assertEqual(len(canonical(value)), 100_000)
        with self.assertRaisesRegex(VerificationError, "array entry limit"):
            canonical(value[:-1] + b',"x"]')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "attempt"
        self.fixture = make_artifact(self.root)

    def rewrite(self, records):
        output, previous = b"", "0" * 64
        for i, record in enumerate(records, 1):
            raw, previous = envelope(i, previous, record); output += raw
        (self.root / "stream.mejournal").write_bytes(output)

    def test_independent_valid_terminal_and_sample_only_gap(self):
        result = verify_artifact(self.root, known=self.fixture["receipts"][1])
        self.assertTrue(result["verified_terminal"])
        self.assertEqual(result["receipt"], self.fixture["receipts"][-1])
        self.assertEqual(result["native_bytes"], 3)
        self.assertEqual(result["frame_count"], 1)

    def test_typed_index_predecessor_cannot_advance_past_terminal(self):
        index = copy.deepcopy(self.fixture["index"])
        prior = dict(self.fixture["receipts"][-1], fence="prior", journal_id="prior-journal")
        index["predecessor"] = {"prefix": "a" * 64 + ".prefix", "size": "100", "receipt": prior}
        self.assertEqual(stream_index(index), index)
        for field in ("durable_sequence", "durable_sample"):
            bad = copy.deepcopy(index); bad["predecessor"]["receipt"][field] = "999"
            with self.subTest(field=field), self.assertRaisesRegex(VerificationError, "predecessor beyond"):
                stream_index(bad)

    def test_typed_index_group_bound_and_segment_array_order(self):
        index = copy.deepcopy(self.fixture["index"])
        index.update(gaps=[], spans=[], next_sequence="65", next_sample="65")
        index["segments"][0].update(next_sequence="65", end_sample="65", byte_size="195")
        with self.assertRaisesRegex(VerificationError, "segment frame bound"): stream_index(index)
        first = dict(self.fixture["index"]["segments"][0])
        second = dict(first, first_sequence="1", next_sequence="2", first_sample="1", end_sample="2")
        index.update(segments=[first, second], next_sequence="2", next_sample="2")
        self.assertEqual(stream_index(index), index)
        index["segments"].reverse()
        with self.assertRaisesRegex(VerificationError, "segment ordering"): stream_index(index)

    def test_typed_index_aggregate_native_and_frame_limits(self):
        for count, samples, expected in ((2049, 87381, "aggregate native"), (15626, 64, "aggregate frames")):
            index = copy.deepcopy(self.fixture["index"])
            stream = index["stream"]
            stream["capabilities"].update(max_frame_samples="1366", max_payload_bytes="4098")
            stream["descriptor_ref"] = sha(encoded({k:v for k,v in stream.items() if k != "descriptor_ref"}))
            template = dict(index["segments"][0], descriptor_ref=stream["descriptor_ref"], byte_size=str(samples * 3))
            index.update(gaps=[], spans=[], next_sequence=str(count * 64), next_sample=str(count * samples),
                         segments=[dict(template, first_sequence=str(n * 64), next_sequence=str((n+1) * 64),
                                        first_sample=str(n * samples), end_sample=str((n+1) * samples)) for n in range(count)])
            with self.subTest(expected=expected), self.assertRaisesRegex(VerificationError, expected): stream_index(index)

    def test_canonical_depth_duplicates_numbers_and_noncanonical_strings(self):
        for value in [b'{"x":"1","x":"1"}', b'{"x":1}', b'{ "x":"1"}', b'{"x":"\\u0061"}', b'[' * 17 + b'null' + b']' * 17]:
            with self.subTest(value=value), self.assertRaises(VerificationError): canonical(value)

    def test_header_length_chain_digest_and_trailing_record_corruption(self):
        original = (self.root / "stream.mejournal").read_bytes()
        for pos in [0, 4, 15, 22, 48, 84, len(original) - 1]:
            damaged = bytearray(original); damaged[pos] ^= 1
            (self.root / "stream.mejournal").write_bytes(damaged)
            with self.subTest(pos=pos), self.assertRaises(VerificationError): verify_artifact(self.root)
        (self.root / "stream.mejournal").write_bytes(original + envelope(5, self.fixture["receipts"][-1]["journal_digest"], {"type": "terminal", "status": "finished", "reason": "again"})[0])
        with self.assertRaises(VerificationError): verify_artifact(self.root)

    def test_torn_tail_is_uncertain_and_never_verified_terminal(self):
        data = (self.root / "stream.mejournal").read_bytes()
        for trim in [1, 31, 50]:
            (self.root / "stream.mejournal").write_bytes(data[:-trim])
            with self.assertRaises(VerificationError): verify_artifact(self.root)
        for p in self.root.glob("*.index.mej1"): p.unlink()
        result = verify_artifact(self.root, allow_open=True)
        self.assertTrue(result["torn_tail"]); self.assertFalse(result["verified_terminal"])
        with self.assertRaises(VerificationError): verify_artifact(self.root, known=self.fixture["receipts"][-1], allow_open=True)

    def test_missing_object_and_changed_object(self):
        p = next(self.root.glob("*.pcm")); p.unlink()
        with self.assertRaises(VerificationError): verify_artifact(self.root)
        p.write_bytes(b"abc")
        with self.assertRaises(VerificationError): verify_artifact(self.root)

    def test_wrong_descriptor_gap_overlap_and_terminal_index_mismatch(self):
        original = self.fixture["records"]
        for mutate in [lambda r: r[0]["stream"].update(source_ref="other"),
                       lambda r: r[2]["gap"]["span"].update(first_sample="0"),
                       lambda r: r[-1].update(reason="different")]:
            records = copy.deepcopy(original); mutate(records); self.rewrite(records)
            with self.assertRaises(VerificationError): verify_artifact(self.root)

    def test_known_receipt_rollback_and_accepted_fields(self):
        known = copy.deepcopy(self.fixture["receipts"][-1]); known["journal_generation"] = "5"
        with self.assertRaises(VerificationError): verify_artifact(self.root, known=known)
        known = copy.deepcopy(self.fixture["receipts"][-1]); known["accepted_sequence"] = "1"
        with self.assertRaises(VerificationError): receipt(known)

    def test_imported_prefix_exact_history_and_terminal(self):
        old = Path(self.temp.name) / "old"; f = make_artifact(old, finish=False, gap=False, fence="old")
        raw = (old / "stream.mejournal").read_bytes(); key = sha(raw) + ".prefix"
        child = Path(self.temp.name) / "child"
        prev = {"prefix": key, "size": str(len(raw)), "receipt": f["receipts"][-1]}
        make_artifact(child, predecessor=prev, frame_sequence=1, first_sample=1, gap=False, fence="new")
        (child / key).write_bytes(raw)
        result = verify_artifact(child, require_index=False)
        self.assertEqual(result["frame_count"], 2); self.assertEqual(result["native_bytes"], 6)
        self.assertEqual(result["predecessor_depth"], 1)
        (child / key).write_bytes(raw[:-1])
        with self.assertRaises(VerificationError): verify_artifact(child, require_index=False)

    def test_mex1_exact_end_exclusive_and_reserved_fields(self):
        value = self.fixture["stream"]
        raw = struct.pack(">4sBBHIIIQQIII", b"MEX1", 1, 0, 48, 9, 7, 2, 0, 0, 1, 3, 0) + self.fixture["pcm"]
        self.assertEqual(verify_mex1(raw, value)["sample_count"], 1)
        for bad in [raw + b"x", raw[:5] + b"\1" + raw[6:], raw[:44] + b"\0\0\0\1" + raw[48:]]:
            with self.assertRaises(VerificationError): verify_mex1(bad, value)
        overflow = struct.pack(">4sBBHIIIQQIII", b"MEX1", 1, 0, 48, 9, 7, 2, 0, 2**64 - 1, 1, 3, 0) + self.fixture["pcm"]
        with self.assertRaises(VerificationError): verify_mex1(overflow, value)

    def test_odd_s24_wav_pad_and_even_pcm(self):
        pcm = self.fixture["pcm"]
        def wav(data):
            return struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(data) + len(data) % 2, b"WAVE", b"fmt ", 16, 1, 1, 250, 750, 3, 24, b"data", len(data)) + data + b"\0" * (len(data) % 2)
        self.assertEqual(verify_wav(wav(pcm))["pcm_sha256"], sha(pcm))
        self.assertEqual(verify_wav(wav(pcm * 2))["data_bytes"], 6)
        for bad in [wav(pcm)[:-1], wav(pcm)[:-1] + b"x", wav(pcm) + b"\0"]:
            with self.assertRaises(VerificationError): verify_wav(bad)

    def test_current_shapes_only_and_exact_nested_keys(self):
        value = self.fixture["stream"]
        self.assertEqual(descriptor(value), value)
        for mutate in [lambda x: x.update(extra="x"), lambda x: x["channels"][0].update(extra="x")]:
            bad = copy.deepcopy(value); mutate(bad)
            with self.assertRaises(VerificationError): descriptor(bad)
        old = copy.deepcopy(self.fixture["records"]); old[0]["schema"] = "medex.journal.v2"
        self.rewrite(old)
        with self.assertRaises(VerificationError): verify_artifact(self.root)

    def test_event_exact_times_raw_and_tagged_unknown(self):
        event = {"schema_version":"1","event_id":"e1","acquisition_id":"a","source_ref":"s","boot_id":"b",
                 "stream_id":"spot","source_epoch":"0","gateway_sequence":"1","descriptor_ref":"a"*64,
                 "metrics":{"saturation":["value","985","-1","%"],"pulse":["missing","not_available"]},
                 "raw":{"base64":"AQA="},"source_record_id":None,"device_status":{"sentinel":{"unknown":True},"literal":"unknown"},
                 "device_time":"unknown","receipt_time":{"clock_id":"gateway","boot_id":"b","ticks":"0","uncertainty_ticks":"unknown"},"provenance":[]}
        self.assertEqual(measurement(event), event)
        event["receipt_time"]["extra"] = "x"
        with self.assertRaises(VerificationError): measurement(event)


if __name__ == "__main__": unittest.main()
