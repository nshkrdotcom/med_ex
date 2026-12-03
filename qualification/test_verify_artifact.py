"""Independent current-format conformance; fixtures are built from byte formulas."""
import copy
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

from verify_artifact import VerificationError, canonical, descriptor, measurement, receipt, stream_index, verify_artifact, verify_mex1, verify_wav


from generate_vectors import build_artifact, encoded, envelope, frame, preamble, sha, span, spec
from verify_artifact import decode_preamble, decode_record, read_segment


def make_artifact(root, *, predecessor=None, inherited=None, frame_sequence=0, first_sample=0,
                  finish=True, gap=True, fence="fence-1", roll=False, terminal=None,
                  journal_id=None):
    result = build_artifact(predecessor=predecessor, inherited=inherited,
                            frame_sequence=frame_sequence, first_sample=first_sample,
                            finish=finish, with_gap=gap, fence=fence, roll=roll,
                            terminal=terminal, journal_id=journal_id)
    root.mkdir(parents=True, exist_ok=True)
    for name, data in result["files"].items(): (root / name).write_bytes(data)
    return result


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
        identity = records[0]
        output = preamble(identity["fence"], identity["journal_id"], identity["stream"]["stream_id"])
        previous = "0" * 64
        for i, record in enumerate(records, 1):
            payload = self.fixture["pcm"] if record["type"] == "group" else b""
            raw, previous = envelope(i, previous, record, payload); output += raw
        (self.root / "00000001.mec4").write_bytes(output)

    def test_independent_valid_terminal_and_sample_only_gap(self):
        result = verify_artifact(self.root, known=self.fixture["receipts"][1])
        self.assertTrue(result["verified_terminal"])
        self.assertEqual(result["receipt"], self.fixture["receipts"][-1])
        self.assertEqual(result["native_bytes"], 3)
        self.assertEqual(result["frame_count"], 1)

    def test_typed_index_predecessor_cannot_advance_past_terminal(self):
        index = copy.deepcopy(self.fixture["index"])
        prior = dict(self.fixture["receipts"][-1], fence="prior", journal_id="prior-journal")
        index["predecessor"] = {"fence": "prior", "journal_id": "prior-journal", "chunk": "1", "end_offset": "100", "receipt": prior}
        self.assertEqual(stream_index(index), index)
        for field in ("durable_sequence", "durable_sample"):
            bad = copy.deepcopy(index); bad["predecessor"]["receipt"][field] = "999"
            with self.subTest(field=field), self.assertRaisesRegex(VerificationError, "predecessor beyond"):
                stream_index(bad)

        for fence in ('.', '..', '../escape', 'unsafe/path', 'unsafe\\path'):
            bad = copy.deepcopy(index)
            bad['fence'] = fence
            with self.subTest(fence=fence), self.assertRaisesRegex(
                    VerificationError, 'unsafe fence path'):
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
        original = (self.root / "00000001.mec4").read_bytes()
        for pos in [0, 4, 15, 22, 48, 84, len(original) - 1]:
            damaged = bytearray(original); damaged[pos] ^= 1
            (self.root / "00000001.mec4").write_bytes(damaged)
            with self.subTest(pos=pos), self.assertRaises(VerificationError): verify_artifact(self.root)
        (self.root / "00000001.mec4").write_bytes(original + envelope(5, self.fixture["receipts"][-1]["journal_digest"], {"schema": "medex.journal.v4", "type": "terminal", "status": "finished", "reason": "again"})[0])
        with self.assertRaises(VerificationError): verify_artifact(self.root)

    def test_torn_tail_is_uncertain_and_never_verified_terminal(self):
        data = (self.root / "00000001.mec4").read_bytes()
        for trim in [1, 31, 50]:
            (self.root / "00000001.mec4").write_bytes(data[:-trim])
            with self.assertRaises(VerificationError): verify_artifact(self.root)
        for p in self.root.glob("*.index.mej1"): p.unlink()
        result = verify_artifact(self.root, allow_open=True)
        self.assertTrue(result["torn_tail"]); self.assertFalse(result["verified_terminal"])
        with self.assertRaises(VerificationError): verify_artifact(self.root, known=self.fixture["receipts"][-1], allow_open=True)

    def test_missing_chunk_and_same_size_payload_mutation(self):
        p = self.root / "00000001.mec4"; data = p.read_bytes(); p.unlink()
        with self.assertRaises(VerificationError): verify_artifact(self.root)
        damaged = bytearray(data)
        offset = int(self.fixture["index"]["segments"][0]["payload_offset"])
        damaged[offset] ^= 1; p.write_bytes(damaged)
        with self.assertRaisesRegex(VerificationError, "record digest"): verify_artifact(self.root)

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

    def test_predecessor_exact_range_and_terminal_without_history_copy(self):
        old = Path(self.temp.name) / "old"; f = make_artifact(old, finish=False, gap=False, fence="old")
        child = Path(self.temp.name) / "child"
        prev = {"fence": "old", "journal_id": "journal-old", "chunk": "1",
                "end_offset": str(f["boundaries"][-1][1]), "receipt": f["receipts"][-1]}
        make_artifact(child, predecessor=prev, inherited=f["index"], frame_sequence=1,
                      first_sample=1, gap=False, fence="new")
        result = verify_artifact(child)
        self.assertEqual(result["frame_count"], 2); self.assertEqual(result["native_bytes"], 6)
        self.assertEqual(result["predecessor_depth"], 1)
        self.assertEqual(result["ancestor_receipts"], [f["receipts"][-1]])
        self.assertEqual(len(list(child.glob("*.mec4"))), 1)
        self.assertEqual(read_segment(child, f["index"]["segments"][0], "new"), f["pcm"])
        (old / "00000001.mec4").unlink()
        with self.assertRaises(VerificationError): verify_artifact(child)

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

    def test_worked_group_exact_bytes_offsets_and_digest(self):
        base = Path(__file__).resolve().parents[1] / "core/med_core/test/fixtures/current_format/golden"
        raw = (base / "worked-group-v4.mec4").read_bytes()
        expected = json.loads((base / "worked-group-v4.json").read_text())
        item = decode_record(raw, 1024)
        self.assertEqual(len(raw), 912)
        self.assertEqual(item["payload_offset"], 1888)
        self.assertEqual(item["end_offset"], 1936)
        self.assertEqual(item["metadata"], expected["metadata"])
        self.assertEqual(item["digest"].hex(), "795594ff41d778ff5c7809a622ad1e90691489ea623f908ddccd22852aed83e1")
        self.assertEqual(raw[52:84].hex(), "ea0506aafe2bca482e0bccd409fb3f9a104886fd7fe68c96aeff8bb223ea167e")
        self.assertNotIn("payload_offset", item["metadata"])
        self.assertNotIn("record_offset", item["metadata"])

    def test_every_shared_negative_vector_fails_independently(self):
        base = Path(__file__).resolve().parents[1] / "core/med_core/test/fixtures/current_format"
        vectors = json.loads((base / "golden_vectors.json").read_text())
        for value in vectors["negative_vectors"]:
            path = base / "golden" / value["path"]
            with self.subTest(value=value), self.assertRaisesRegex(VerificationError, value["reason"]):
                if value["kind"] == "artifact": verify_artifact(path, require_index=False)
                elif value["kind"] == "record": decode_record(path.read_bytes())
                else: decode_preamble(path.read_bytes())

    def test_all_full_golden_artifacts_and_receipts(self):
        base = Path(__file__).resolve().parents[1] / "core/med_core/test/fixtures/current_format"
        expected = json.loads((base / "golden_vectors.json").read_text())["expected"]
        for name, receipt_name in [("terminal-v4", "receipt"), ("rollover-v4", None),
                                   ("conflict-v4", "conflict_receipt"),
                                   ("successor-v4/f_next", "successor_receipt")]:
            with self.subTest(name=name):
                result = verify_artifact(base / "golden" / name)
                self.assertTrue(result["verified_terminal"])
                if receipt_name: self.assertEqual(result["receipt"], expected[receipt_name])
        result = verify_artifact(base / "golden/empty-roll-v4", allow_open=True)
        self.assertEqual(result["receipt"], expected["empty_roll_receipt"])
        self.assertTrue(result["uncommitted_roll"])

    def test_rollover_is_not_a_receipt_generation(self):
        root = Path(self.temp.name) / "rolled"
        fixture = make_artifact(root, roll=True)
        result = verify_artifact(root)
        self.assertEqual(result["aggregate_generations"], 4)
        self.assertEqual(result["chunks"], 2)
        self.assertEqual(result["receipt"], fixture["receipts"][-1])
        self.assertEqual(result["chunk"], 2)
        first = (root / "00000001.mec4").read_bytes()
        second = (root / "00000002.mec4").read_bytes()
        value = decode_preamble(second[:160 + struct.unpack(">I", second[28:32])[0]])
        self.assertEqual(value["prev_chunk_sha256"].hex(), sha(first))
        self.assertEqual(value["prev_generation"], 2)
        self.assertEqual(value["prev_digest"].hex(), fixture["receipts"][1]["journal_digest"])

    def empty_roll(self):
        root = Path(self.temp.name) / "old"
        fixture = make_artifact(root, finish=False, gap=False, fence="old")
        first = (root / "00000001.mec4").read_bytes()
        raw = preamble("old", "journal-old", "research", 2, first, 2,
                       fixture["receipts"][-1]["journal_digest"])
        (root / "00000002.mec4").write_bytes(raw)
        return root, fixture, raw

    def test_empty_synced_roll_then_second_recovery_keeps_exact_boundary(self):
        root, fixture, raw = self.empty_roll()
        before = {p.name: p.read_bytes() for p in root.iterdir()}
        for _ in range(2):
            result = verify_artifact(root, known=fixture["receipts"][-1], allow_open=True)
            self.assertEqual(result["receipt"], fixture["receipts"][-1])
            self.assertEqual((result["chunk"], result["end_offset"]), fixture["boundaries"][-1])
            self.assertTrue(result["uncommitted_roll"]); self.assertTrue(result["read_only"])
        self.assertEqual(before, {p.name: p.read_bytes() for p in root.iterdir()})
        prior = {"fence": "old", "journal_id": "journal-old", "chunk": "1",
                 "end_offset": str(fixture["boundaries"][-1][1]), "receipt": fixture["receipts"][-1]}
        child = Path(self.temp.name) / "successor"
        make_artifact(child, predecessor=prior, inherited=fixture["index"], frame_sequence=1,
                      first_sample=1, fence="successor", gap=False)
        resumed = verify_artifact(child)
        self.assertEqual(resumed["frame_count"], 2)
        self.assertEqual(resumed["receipt"]["journal_generation"], "3")
        self.assertEqual(len(list(child.glob("*.mec4"))), 1)

    def test_empty_roll_missing_known_generation_is_hard_failure(self):
        root, fixture, _ = self.empty_roll()
        known = dict(fixture["receipts"][-1], journal_generation="3")
        with self.assertRaisesRegex(VerificationError, "missing_committed_record"):
            verify_artifact(root, known=known, allow_open=True)

    def test_truncated_roll_tail_vs_conflicting_preamble(self):
        root, fixture, raw = self.empty_roll(); path = root / "00000002.mec4"
        for length in (0, 3, 96, 128, len(raw) - 1):
            path.write_bytes(raw[:length])
            result = verify_artifact(root, allow_open=True)
            self.assertTrue(result["torn_tail"]); self.assertEqual(result["receipt"], fixture["receipts"][-1])
        first = (root / "00000001.mec4").read_bytes()
        for changed in [preamble("wrong", "journal-old", "research", 2, first, 2, fixture["receipts"][-1]["journal_digest"]),
                        preamble("old", "journal-old", "research", 2, first, 1, fixture["receipts"][-1]["journal_digest"]),
                        raw[:-1] + bytes([raw[-1] ^ 1])]:
            path.write_bytes(changed)
            with self.assertRaisesRegex(VerificationError, "corrupt_chunk_preamble"):
                verify_artifact(root, allow_open=True)

    def test_terminal_status_reason_matrix(self):
        prior = self.fixture["records"][1]["frames"][0]["fingerprint"]
        conflict = {"family": "frame", "id": "0", "stored": prior, "attempted": sha(b"different")}
        valid = [("finished", "done", None), ("interrupted", "shutdown", None),
                 ("failed", "volatile_duplicate_conflict", None), ("failed", "duplicate_conflict", conflict)]
        invalid = [("failed", "arbitrary", None), ("failed", "duplicate_conflict", None),
                   ("finished", "duplicate_conflict", conflict), ("interrupted", "duplicate_conflict", conflict),
                   ("finished", "volatile_duplicate_conflict", None),
                   ("interrupted", "volatile_duplicate_conflict", None),
                   ("failed", "volatile_duplicate_conflict", conflict),
                   ("failed", "duplicate_conflict", dict(conflict, stored=sha(b"not committed"))),
                   ("failed", "duplicate_conflict", dict(conflict, attempted=prior))]
        for i, (status, reason, witness) in enumerate(valid + invalid):
            root = Path(self.temp.name) / ("matrix-" + str(i))
            terminal = {"status": status, "reason": reason}
            if witness is not None: terminal["conflict"] = witness
            fixture = make_artifact(root, gap=False, terminal=terminal)
            with self.subTest(status=status, reason=reason, witness=witness):
                if i < len(valid):
                    result = verify_artifact(root)
                    self.assertEqual(result["receipt"], fixture["receipts"][-1])
                    if reason == "duplicate_conflict": self.assertEqual(result["span_count"], 1)
                else:
                    with self.assertRaises(VerificationError): verify_artifact(root)

    def test_invalid_predecessor_offsets_and_unsafe_paths(self):
        old = Path(self.temp.name) / "old"; fixture = make_artifact(old, finish=False, gap=False, fence="old")
        original = {"fence": "old", "journal_id": "journal-old", "chunk": "1",
                    "end_offset": str(fixture["boundaries"][-1][1]), "receipt": fixture["receipts"][-1]}
        for i, changes in enumerate([{"end_offset": "1"}, {"end_offset": str(fixture["boundaries"][-1][1] - 1)},
                                     {"chunk": "2"}, {"fence": "../old"}, {"journal_id": "wrong"}]):
            root = Path(self.temp.name) / ("child-" + str(i)); bad = dict(original, **changes)
            make_artifact(root, predecessor=bad, inherited=fixture["index"], frame_sequence=1,
                          first_sample=1, gap=False, fence="new")
            with self.subTest(changes=changes), self.assertRaises(VerificationError): verify_artifact(root)

    def test_symlink_chunk_and_predecessor_directory_are_not_followed(self):
        source = self.root / "00000001.mec4"; backup = self.root / "saved"
        source.rename(backup); source.symlink_to(backup)
        with self.assertRaises(VerificationError): verify_artifact(self.root)
        source.unlink(); backup.rename(source)
        old = Path(self.temp.name) / "old"; old.symlink_to(self.root, target_is_directory=True)
        bad = {"fence": "old", "journal_id": "journal-old", "chunk": "1", "end_offset": "200",
               "receipt": dict(self.fixture["receipts"][-1], fence="old", journal_id="journal-old")}
        child = Path(self.temp.name) / "child"
        make_artifact(child, predecessor=bad, frame_sequence=1, first_sample=2, fence="new")
        with self.assertRaisesRegex(VerificationError, "attempt directory"): verify_artifact(child)

    def test_unsupported_root_does_not_modify_evidence(self):
        root = Path(self.temp.name) / "unsupported"; root.mkdir()
        path = root / "obsolete.data"; path.write_bytes(b"MEJ1" + b"unchanged evidence")
        before = path.read_bytes()
        with self.assertRaisesRegex(VerificationError, "unsupported attempt inventory"):
            verify_artifact(root)
        self.assertEqual(path.read_bytes(), before)

    def test_duplicate_chunk_ordinals_and_nonfinal_torn_data_fail(self):
        root = Path(self.temp.name) / "roll"; make_artifact(root, roll=True)
        second = root / "00000002.mec4"; second.rename(root / "00000003.mec4")
        with self.assertRaisesRegex(VerificationError, "missing or reordered"): verify_artifact(root)
        (root / "00000003.mec4").rename(second)
        first = root / "00000001.mec4"; first.write_bytes(first.read_bytes()[:-1])
        with self.assertRaises(VerificationError): verify_artifact(root)

    def test_predecessor_reference_can_stop_before_preserved_unpublished_tail(self):
        old = Path(self.temp.name) / "old"; f = make_artifact(old, finish=False, gap=False, fence="old")
        old_file = old / "00000001.mec4"
        old_file.write_bytes(old_file.read_bytes() + b"MEC4")
        prior = {"fence": "old", "journal_id": "journal-old", "chunk": "1",
                 "end_offset": str(f["boundaries"][-1][1]), "receipt": f["receipts"][-1]}
        child = Path(self.temp.name) / "child"
        make_artifact(child, predecessor=prior, inherited=f["index"], frame_sequence=1,
                      first_sample=1, fence="new", gap=False)
        self.assertTrue(verify_artifact(child)["verified_terminal"])
        self.assertTrue(old_file.read_bytes().endswith(b"MEC4"))

    def test_entire_inventory_rejects_mixed_layout_and_accepts_only_current_temporaries(self):
        for name in ('stream.mejournal', 'old.pcm', 'junk', '1.mec4', '.bad.part.extra'):
            path = self.root / name
            path.write_bytes(b'preserved evidence')
            with self.subTest(name=name), self.assertRaisesRegex(
                    VerificationError, 'unsupported attempt inventory'):
                verify_artifact(self.root)
            self.assertEqual(path.read_bytes(), b'preserved evidence')
            path.unlink()
        (self.root / '.unpublished_nonce.part').write_bytes(b'unpublished data')
        self.assertTrue(verify_artifact(self.root)['verified_terminal'])

    def test_predecessor_boundary_does_not_hide_later_chunk_hole(self):
        old = Path(self.temp.name) / 'old'
        fixture = make_artifact(old, finish=False, gap=False, fence='old')
        (old / '00000003.mec4').write_bytes(b'preserved later evidence')
        prior = {'fence': 'old', 'journal_id': 'journal-old', 'chunk': '1',
                 'end_offset': str(fixture['boundaries'][-1][1]),
                 'receipt': fixture['receipts'][-1]}
        child = Path(self.temp.name) / 'child'
        make_artifact(child, predecessor=prior, inherited=fixture['index'],
                      frame_sequence=1, first_sample=1, fence='child', gap=False)
        with self.assertRaisesRegex(VerificationError, 'missing or reordered chunk'):
            verify_artifact(child)

    def test_nonadjacent_ancestor_journal_ids_cannot_be_reused(self):
        previous = None
        inherited = None
        for position, fence in enumerate(('first', 'middle', 'last')):
            root = Path(self.temp.name) / fence
            fixture = make_artifact(
                root, predecessor=previous, inherited=inherited, frame_sequence=position,
                first_sample=position, fence=fence, finish=False, gap=False,
                journal_id='journal-first' if fence == 'last' else None)
            previous = {'fence': fence, 'journal_id': fixture['receipts'][-1]['journal_id'],
                        'chunk': '1', 'end_offset': str(fixture['boundaries'][-1][1]),
                        'receipt': fixture['receipts'][-1]}
            inherited = fixture['index']
        with self.assertRaisesRegex(VerificationError, 'duplicate ancestor journal ID'):
            verify_artifact(root, allow_open=True)

    def test_empty_roll_preamble_is_charged_to_metadata_budget_immediately(self):
        root, fixture, raw = self.empty_roll()
        result = verify_artifact(root, allow_open=True)
        limit = result['aggregate_journal_bytes'] - 1
        self.assertGreater(limit, result['aggregate_journal_bytes'] - len(raw))
        with patch('verify_artifact.MAX_JOURNAL', limit):
            with self.assertRaisesRegex(VerificationError, 'aggregate preamble metadata limit'):
                verify_artifact(root, allow_open=True)



if __name__ == "__main__": unittest.main()
