"""Exercise shipped candidate reconciliation and builders with costly Weld fixtures.

The production Python reconciliation block and Bash builder functions execute
unchanged. Only the external Weld preparation/path programs are private fixtures;
these tests do not claim to build or qualify a real SDK archive.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "build_support/prepare_candidates.sh"


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


@unittest.skipUnless(shutil.which("bash") and shutil.which("jq"), "Bash and jq required")
class CandidateResumeTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="med-candidate-resume-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.out = self.root / "candidates"
        self.out.mkdir(mode=0o700)
        self.archives = self.out / "archives"
        self.archives.mkdir()
        self.sdk = self.root / "med_ex"
        (self.sdk / "build_support").mkdir(parents=True)
        (self.sdk / "tools/maintainer").mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.expected = self.root / "expectations.json"
        self.old_archive = self.archives / "med_ex-0.6.0.tar"
        self.old_archive.write_bytes(b"previous immutable SDK candidate\n")
        self.old_bundle = self.archives / "med_ex.bundle.json"
        self.old_bundle.write_text('{"source_revision":"' + "a" * 40 + '"}\n')
        released_archive = self.root / "released-opus.tar"
        released_archive.write_bytes(b"original released Opus bytes\n")
        self.released = self.root / "released.json"
        self.release_entry = {
            "origin": "released", "source_revision": "c" * 40,
            "archive": str(released_archive), "sha256": sha(released_archive),
            "version": "0.4.0", "requirement": "~> 0.4.0", "build": "mix",
        }
        self.released.write_text(json.dumps({"packages": {"med_ex_opus": self.release_entry}}))
        self.old = {
            "schema": "medfabric.release_expectations.v1",
            "selection": {"repository": "med_ex", "all": True, "package": None},
            "expected_keys": ["med_ex", "med_ex_opus"],
            "packages": {
                "med_ex": {"origin": "candidate", "source_revision": "a" * 40},
                "med_ex_opus": {
                    "origin": "released", "source_revision": "c" * 40,
                    "sha256": self.release_entry["sha256"],
                },
            },
        }
        (self.out / "expectations.json").write_text(json.dumps(self.old) + "\n")
        self.new = json.loads(json.dumps(self.old))
        self.new["packages"]["med_ex"]["source_revision"] = "b" * 40
        self.expected.write_text(json.dumps(self.new) + "\n")
        entry = {
            "archive": str(self.old_archive), "sha256": sha(self.old_archive),
            "source_revision": "a" * 40, "origin": "candidate", "build": "weld",
            "prepared_release": str(self.old_bundle), "version": "0.6.0",
            "requirement": "~> 0.6.0",
        }
        (self.out / "med_ex.entry.json").write_text(json.dumps({"med_ex": entry}) + "\n")
        (self.out / "med_ex_opus.entry.json").write_text(
            json.dumps({"med_ex_opus": self.release_entry}) + "\n")
        (self.out / "candidate-inputs.json").write_text(
            json.dumps({"packages": {"med_ex": entry, "med_ex_opus": self.release_entry}}) + "\n")
        self.matrix = self.sdk / "build_support/release_matrix.json"
        self.matrix.write_text(json.dumps({"packages": [
            {"name": "med_ex", "version": "0.6.0", "requirement": "~> 0.6.0"},
            {"name": "med_ex_opus", "version": "0.4.0", "requirement": "~> 0.4.0"},
        ]}))
        source = SCRIPT.read_text()
        self.reconcile_source = source.split("<<'PYEXPECT'\n", 1)[1].split("\nPYEXPECT", 1)[0]
        self.builder_source = source.split("version() {", 1)[1].split("\nmanifest() {", 1)[0]
        self.builder_source = "version() {" + self.builder_source
        self.bundle = self.root / "fixture-bundle"
        self.calls = self.root / "prepare-calls.jsonl"
        self.env = {
            **os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "MED_CANDIDATE_FIXTURE_BUNDLE": str(self.bundle),
            "MED_CANDIDATE_FIXTURE_CALLS": str(self.calls),
        }
        prepare = self.sdk / "build_support/prepare_qualification.sh"
        prepare.write_text("""#!/usr/bin/env python3
import json,os,sys
from pathlib import Path
evidence=Path(sys.argv[1]);evidence.mkdir(parents=True)
(evidence/'preparation.log').write_text('private Weld dispatch fixture\\n')
with open(os.environ['MED_CANDIDATE_FIXTURE_CALLS'],'a') as output:
 output.write(json.dumps({'evidence':str(evidence)})+'\\n')
if os.environ.get('MED_CANDIDATE_FIXTURE_FAIL')=='1':
 raise SystemExit(7)
bundle=Path(os.environ['MED_CANDIDATE_FIXTURE_BUNDLE']);bundle.mkdir(exist_ok=True)
(bundle/'package.tar').write_bytes(b'fresh SDK candidate for revision b\\n')
(bundle/'bundle.json').write_text(json.dumps({'source_revision':'b'*40})+'\\n')
""")
        prepare.chmod(0o700)
        mix = self.bin / "mix"
        mix.write_text('#!/bin/sh\n[ "$1 $2" = "weld path" ] || exit 9\n'
                       'printf "%s\\n" "$MED_CANDIDATE_FIXTURE_BUNDLE"\n')
        mix.chmod(0o700)

    def reconcile(self, success=True):
        result = subprocess.run(
            [sys.executable, "-", str(self.out / "expectations.json"), str(self.expected)],
            input=self.reconcile_source, text=True, capture_output=True, timeout=10)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def build(self, fail=False):
        shell = """set -euo pipefail
out=$1; expected=$2; sdk=$3; matrix=$4; released=$5
artifact_attempt=$(mktemp -d "$out/archives/attempt.XXXXXXXX")
keys=(med_ex med_ex_opus)
""" + self.builder_source + "\nprepare_sdk\n"
        return subprocess.run(
            ["bash", "-c", shell, "candidate-builder", str(self.out), str(self.expected),
             str(self.sdk), str(self.matrix), str(self.released)],
            env={**self.env, "MED_CANDIDATE_FIXTURE_FAIL": "1" if fail else "0"},
            text=True, capture_output=True, timeout=20)

    def test_new_sdk_revision_rebuilds_with_fresh_weld_proof_and_retains_old_bytes(self):
        old_documents = {path.name: path.read_bytes() for path in self.out.iterdir() if path.is_file()}
        old_bytes = self.old_archive.read_bytes(), self.old_bundle.read_bytes()
        self.reconcile()
        self.assertFalse((self.out / "med_ex.entry.json").exists())
        history, = (self.out / "history").iterdir()
        for name, content in old_documents.items():
            self.assertEqual((history / name).read_bytes(), content)
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        current = json.loads((self.out / "med_ex.entry.json").read_text())["med_ex"]
        self.assertEqual(current["source_revision"], "b" * 40)
        self.assertNotEqual(Path(current["archive"]), self.old_archive)
        self.assertNotEqual(Path(current["prepared_release"]), self.old_bundle)
        self.assertEqual(current["sha256"], sha(current["archive"]))
        self.assertEqual(json.loads(Path(current["prepared_release"]).read_text())[
            "source_revision"], "b" * 40)
        self.assertEqual((self.old_archive.read_bytes(), self.old_bundle.read_bytes()), old_bytes)
        self.assertEqual((self.out / "med_ex_opus.entry.json").read_bytes(),
                         old_documents["med_ex_opus.entry.json"])
        self.assertEqual(sha(self.release_entry["archive"]), self.release_entry["sha256"])
        self.assertEqual(len(self.calls.read_text().splitlines()), 1)
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(self.calls.read_text().splitlines()), 1)

    def test_released_input_change_fails_before_invalidating_any_candidate(self):
        self.new["packages"]["med_ex_opus"]["sha256"] = "0" * 64
        self.expected.write_text(json.dumps(self.new))
        original = (self.out / "med_ex.entry.json").read_bytes()
        result = self.reconcile(success=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Original released inputs changed", result.stderr)
        self.assertEqual((self.out / "med_ex.entry.json").read_bytes(), original)
        self.assertFalse((self.out / "history").exists())

    def test_failed_weld_attempt_is_retained_and_retry_uses_a_fresh_directory(self):
        self.reconcile()
        failed = self.build(fail=True)
        self.assertEqual(failed.returncode, 7, failed.stdout + failed.stderr)
        self.assertFalse((self.out / "med_ex.entry.json").exists())
        failed_evidence = json.loads(self.calls.read_text().splitlines()[0])["evidence"]
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        attempts = [json.loads(line)["evidence"] for line in self.calls.read_text().splitlines()]
        self.assertEqual(len(set(attempts)), 2)
        self.assertTrue((Path(failed_evidence) / "preparation.log").is_file())
        self.assertEqual(self.old_archive.read_bytes(), b"previous immutable SDK candidate\n")

    def test_source_revision_change_retires_sdk_and_fabric_candidate_entries(self):
        for document in (self.old, self.new):
            document["expected_keys"].append("mf_exam")
            document["packages"]["mf_exam"] = {
                "origin": "candidate", "source_revision": "d" * 40}
        self.new["packages"]["mf_exam"]["source_revision"] = "e" * 40
        (self.out / "expectations.json").write_text(json.dumps(self.old))
        self.expected.write_text(json.dumps(self.new))
        (self.out / "mf_exam.entry.json").write_text('{"prior":"fabric candidate"}\n')
        self.reconcile()
        self.assertFalse((self.out / "med_ex.entry.json").exists())
        self.assertFalse((self.out / "mf_exam.entry.json").exists())
        history, = (self.out / "history").iterdir()
        self.assertEqual(json.loads((history / "history.json").read_text())[
            "changed_candidates"], ["med_ex", "mf_exam"])
        self.assertTrue((history / "mf_exam.entry.json").is_file())


if __name__ == "__main__":
    unittest.main()
