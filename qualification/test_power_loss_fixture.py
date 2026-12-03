#!/usr/bin/env python3
"""Offline fixture validation; these tests do not claim a VM power-loss run."""
import base64
import contextlib
import ctypes
import io
import json
import os
from pathlib import Path
import signal
import select
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import power_loss_fixture as fixture


class PowerLossFixtureTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="medex-power-loss-unit-")
        self.directory = Path(self.temporary.name)
        self.nonce = "a" * 32
        key = b"\0\0\0\x0bssh-ed25519\0\0\0\x20" + bytes(range(32))
        self.manifest = {
            "schema": fixture.GUEST_SCHEMA, "architecture": "x86_64", "boot": "bios",
            "guest_user": "root", "image_sha256": "1" * 64,
            "ssh_host_key": "ssh-ed25519 " + base64.b64encode(key).decode(),
            "elixir_version": "1.20.5", "otp_version": "29.1.2",
            "openssh_version": "OpenSSH_9.9p2"}
        self.versions = {"elixir": "1.20.5-otp-29", "erlang": "29.1.2"}
        self.known = {
            "stream_id": "audio", "source_epoch": "0", "descriptor_ref": "1" * 64,
            "fence": "f1", "journal_id": "synthetic-journal", "journal_generation": "3",
            "journal_digest": "2" * 64, "durable_sequence": "2", "durable_sample": "1920"}

    def tearDown(self):
        self.temporary.cleanup()

    def arguments(self, name="evidence"):
        return fixture.argument_parser().parse_args([
            "--sdk", str(self.directory), "--evidence", str(self.directory / name)])

    def invoke(self, evidence, extra=()):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return fixture.main(["--sdk", str(self.directory), "--evidence", str(evidence), *extra])

    def test_manifest_pins_runtime_and_real_host_key(self):
        self.assertEqual(fixture.validate_guest_manifest(self.manifest, self.versions), self.manifest)
        replacements = {
            "otp_version": "29.1.1", "elixir_version": "1.20.4",
            "ssh_host_key": "ssh-ed25519 AAAA", "guest_user": "operator",
            "architecture": "aarch64", "boot": "uefi", "image_sha256": "X" * 64,
            "openssh_version": "latest", "schema": "old"}
        for key, value in replacements.items():
            with self.subTest(key=key), self.assertRaises(fixture.FixtureError):
                fixture.validate_guest_manifest(dict(self.manifest, **{key: value}), self.versions)
        with self.assertRaises(fixture.FixtureError):
            fixture.validate_guest_manifest(dict(self.manifest, external_command="true"), self.versions)

    def test_regular_inputs_reject_symlinks_and_public_private_keys(self):
        path = self.directory / "key"
        path.write_bytes(b"unit-test-only")
        path.chmod(0o600)
        self.assertEqual(fixture.regular(path, private=True), path)
        link = self.directory / "link"
        link.symlink_to(path)
        with self.assertRaises(fixture.FixtureError):
            fixture.regular(link)
        path.chmod(0o644)
        with self.assertRaises(fixture.FixtureError):
            fixture.regular(path, private=True)
        with self.assertRaises(fixture.FixtureError):
            fixture.regular(self.directory)

    def test_block_graph_has_only_owned_writes_and_honors_flushes(self):
        argv = fixture.qemu_argv("qemu-system-x86_64", Path("/sdk"), Path("/base.qcow2"),
            self.directory / "os.qcow2", self.directory / "data.qcow2",
            "medqc-" + self.nonce[:12], 22222, Path("/private/qmp.socket"))
        nodes = [json.loads(argv[index + 1]) for index, arg in enumerate(argv) if arg == "-blockdev"]
        nodes = {node["node-name"]: node for node in nodes}
        self.assertTrue(nodes["base"]["read-only"])
        self.assertTrue(nodes["base_file"]["read-only"])
        self.assertEqual(nodes["os"]["backing"], "base")
        for name in ("os_file", "data_file"):
            self.assertFalse(nodes[name]["read-only"])
            self.assertEqual(Path(nodes[name]["filename"]).parent, self.directory)
        for name in ("base_file", "os_file", "data_file"):
            self.assertEqual(nodes[name]["cache"], {"direct": True, "no-flush": False})
        self.assertIn("readonly=on", argv[argv.index("-fsdev") + 1])
        self.assertIn("restrict=on", argv[argv.index("-netdev") + 1])
        self.assertNotIn("-snapshot", argv)
        self.assertFalse(any(arg.startswith("/dev/") for arg in argv))

    def test_qemu_option_delimiters_in_paths_stay_json_data(self):
        base = Path("/owned/comma,image;$not-a-shell.qcow2")
        argv = fixture.qemu_argv("qemu", Path("/sdk"), base, Path("/owned/os"),
                                Path("/owned/data"), "medqc-" + self.nonce[:12], 2222,
                                Path("/private/qmp"))
        node = json.loads(argv[argv.index("-blockdev") + 1])
        self.assertEqual(node["filename"], str(base))
        with self.assertRaises(fixture.FixtureError):
            fixture.qemu_argv("qemu", Path("/sdk"), base, Path("/owned/os"), Path("/owned/data"),
                              "../../vda", 2222, Path("/qmp"))

    def test_guest_scripts_parse_and_recovery_never_formats_disk(self):
        for fresh in (True, False):
            script = fixture.guest_setup("medqc-" + self.nonce[:12],
                "/var/lib/med-ex-power-loss/" + self.nonce, self.nonce, self.manifest, fresh)
            result = subprocess.run(["bash", "-n"], input=script.encode(), capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            self.assertIn("test -b \"$disk\"", script)
            self.assertIn("--getsize64", script)
            self.assertIn("ro medex_source", script)
            self.assertEqual("mkfs.ext4 -F" in script, fresh)
            self.assertEqual('test ! -e "$target"' in script, fresh)
        with self.assertRaises(fixture.FixtureError):
            fixture.guest_setup("medqc-" + self.nonce[:12], "/", self.nonce, self.manifest, True)

    def test_atomic_report_is_private_complete_and_leaves_no_temp_file(self):
        path = self.directory / "power-loss.json"
        fixture.atomic_json(path, {"status": "incomplete"})
        fixture.atomic_json(path, {"status": "blocked", "verdict": "NOT RUN"})
        self.assertEqual(json.loads(path.read_text())["status"], "blocked")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(list(self.directory.iterdir()), [path])

    def test_unclean_disk_copy_precedes_replay_and_cannot_be_overwritten(self):
        original = self.directory / "owned-data.qcow2"
        original.write_bytes(b"unclean synthetic disk\0" * 100)
        sealed = self.directory / "unclean-data.qcow2"
        result = fixture.seal_unclean_image(original, sealed)
        self.assertTrue(result["before_filesystem_replay"])
        self.assertEqual(stat.S_IMODE(sealed.stat().st_mode), 0o400)
        before = sealed.read_bytes()
        original.write_bytes(b"replayed filesystem")
        self.assertEqual(sealed.read_bytes(), before)
        self.assertEqual(fixture.digest_file(sealed), result["sha256"])
        with self.assertRaises(FileExistsError):
            fixture.seal_unclean_image(original, sealed)

    def test_missing_capabilities_are_blocked_not_run_and_exit_77(self):
        evidence = self.directory / "missing"
        capability = {"available": False, "reasons": ["missing executable: qemu-system-x86_64"]}
        with patch.object(fixture, "capabilities", return_value=capability), \
                patch.object(fixture, "run_case") as run:
            self.assertEqual(self.invoke(evidence), 77)
        report = json.loads((evidence / "power-loss.json").read_text())
        self.assertEqual((report["status"], report["verdict"]), ("blocked", "NOT RUN"))
        self.assertFalse(report["executed"])
        self.assertFalse(report["fixture_started"])
        self.assertEqual(stat.S_IMODE(evidence.stat().st_mode), 0o700)
        self.assertFalse(run.called)

    def test_capability_only_success_is_still_not_run(self):
        evidence = self.directory / "capable"
        with patch.object(fixture, "capabilities", return_value={"available": True}), \
                patch.object(fixture, "run_case") as run:
            self.assertEqual(self.invoke(evidence, ["--check-capabilities"]), 0)
        report = json.loads((evidence / "power-loss.json").read_text())
        self.assertEqual(report["status"], "capability_ready")
        self.assertEqual(report["verdict"], "NOT RUN")
        self.assertFalse(report["executed"])
        self.assertFalse(run.called)

    def test_existing_evidence_is_never_modified(self):
        evidence = self.directory / "existing"
        evidence.mkdir()
        path = evidence / "power-loss.json"
        path.write_text("existing evidence is not JSON and is not ours\n")
        before = path.read_bytes()
        self.assertEqual(self.invoke(evidence), 1)
        self.assertEqual(path.read_bytes(), before)

    def test_missing_host_tools_and_inputs_are_reported_individually(self):
        with patch.object(fixture.shutil, "which", return_value=None), \
                patch.dict(os.environ, {}, clear=True):
            args = self.arguments()
            capability = fixture.capabilities(args)
        self.assertFalse(capability["available"])
        reasons = "\n".join(capability["reasons"])
        for expected in ("qemu-system-x86_64", "qemu-img", "ssh", "--image",
                         "--guest-manifest", "--ssh-key"):
            self.assertIn(expected, reasons)

    def test_fault_matrix_never_accepts_loss_of_a_synced_receipt(self):
        next_receipt = dict(self.known, journal_generation="4", durable_sequence="3",
                            durable_sample="2880", journal_digest="3" * 64)
        fixture.validate_recovered("after_append", self.known, self.known)
        fixture.validate_recovered("after_append", self.known, next_receipt)
        fixture.validate_recovered("after_sync", self.known, next_receipt)
        for case in ("roll_preamble_sync", "roll_directory_sync"):
            fixture.validate_recovered(case, self.known, self.known)
            with self.assertRaises(fixture.FixtureError):
                fixture.validate_recovered(case, self.known, next_receipt)
        with self.assertRaises(fixture.FixtureError):
            fixture.validate_recovered("after_sync", self.known, self.known)
        with self.assertRaises(fixture.FixtureError):
            fixture.validate_recovered("after_append", self.known,
                                       dict(self.known, journal_digest="4" * 64))
        with self.assertRaises(fixture.FixtureError):
            fixture.validate_recovered("after_sync", self.known,
                                       dict(next_receipt, fence="another-attempt"))

    def test_worker_events_bind_nonce_source_and_exact_boundary(self):
        event = {"nonce": self.nonce, "source_sha256": "5" * 64, "event": "known"}
        fixture.validate_event(event, self.nonce, "5" * 64)
        for update in ({"nonce": "b" * 32}, {"source_sha256": "6" * 64}, {"event": "pass"}):
            with self.assertRaises(fixture.FixtureError):
                fixture.validate_event(dict(event, **update), self.nonce, "5" * 64)

    def test_real_owned_child_is_killed_and_reaped_without_process_scans(self):
        process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(300)"],
                                   start_new_session=True)
        try:
            self.assertEqual(fixture.terminate_owned(process, abrupt=True), -signal.SIGKILL)
            self.assertIsNotNone(process.poll())
            self.assertEqual(fixture.terminate_owned(process), -signal.SIGKILL)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

    def test_command_failure_retains_exact_argv_exit_and_numbered_logs(self):
        commands = fixture.Commands(self.directory)
        argv = [sys.executable, "-c", "import sys; print('visible'); sys.exit(7)"]
        with self.assertRaises(fixture.FixtureError):
            commands.run("known-failure", argv)
        entry = commands.entries[0]
        self.assertEqual(entry["argv"], argv)
        self.assertEqual(entry["exit_code"], 7)
        self.assertEqual((self.directory / entry["stdout"]).read_text(), "visible\n")
        self.assertTrue((self.directory / entry["stderr"]).is_file())

    def test_case_setup_failure_is_blocked_and_always_cleans_owned_guest(self):
        args = self.arguments()
        args.evidence.mkdir()
        with patch.object(fixture, "Guest", autospec=True) as guest_type:
            guest = guest_type.return_value
            guest.provision_images.side_effect = fixture.FixtureError("QEMU direct I/O unavailable")
            guest.commands = SimpleNamespace(entries=[])
            guest.boots = []
            guest.cleanup = [{"owned_qemu_reaped": True}]
            with self.assertRaises(fixture.CapabilityBlocked):
                fixture.run_case(args, {}, "after_append")
            guest.close.assert_called_once()
        report = json.loads((args.evidence / "after_append" / "case.json").read_text())
        self.assertEqual((report["status"], report["verdict"]), ("blocked", "NOT RUN"))
        self.assertIn("QEMU direct I/O unavailable", report["exception"])

    def test_capture_failure_cannot_be_promoted_by_successful_cleanup(self):
        args = self.arguments()
        args.evidence.mkdir()
        capability = {"checks": {"source_sha256": "5" * 64}}
        with patch.object(fixture, "Guest", autospec=True) as guest_type, \
                patch.object(fixture, "capture", side_effect=fixture.FixtureError("custody mismatch")):
            guest = guest_type.return_value
            guest.commands = SimpleNamespace(entries=[])
            guest.boots = []
            guest.cleanup = [{"owned_qemu_reaped": True}]
            with self.assertRaises(fixture.FixtureError):
                fixture.run_case(args, capability, "after_sync")
            guest.close.assert_called_once()
        report = json.loads((args.evidence / "after_sync" / "case.json").read_text())
        self.assertEqual((report["status"], report["verdict"]), ("failed", "FAIL"))
        self.assertIn("custody mismatch", report["error"])

    def test_source_fingerprint_binds_bytes_modes_and_all_compiled_sources(self):
        sdk = self.directory / "sdk"
        for name in fixture.SOURCE_FIXED + ("core/med_core/lib/one.ex",):
            path = sdk / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        first = fixture.source_fingerprint(sdk)
        source = sdk / "core/med_core/lib/one.ex"
        source.write_text("changed source")
        second = fixture.source_fingerprint(sdk)
        self.assertNotEqual(first, second)
        source.chmod(0o755)
        self.assertNotEqual(second, fixture.source_fingerprint(sdk))

    def test_abrupt_driver_death_kills_and_reaps_the_owned_child(self):
        previous = ctypes.c_int()
        self.assertEqual(fixture.LIBC.prctl(37, ctypes.byref(previous), 0, 0, 0), 0)
        self.assertEqual(fixture.LIBC.prctl(36, 1, 0, 0, 0), 0)
        source = (
            "import sys,time; import power_loss_fixture as f; "
            "p,e,_=f.Commands(sys.argv[1]).start('owned', "
            "[sys.executable,'-c','import time;time.sleep(300)']); "
            "print(p.pid,flush=True); time.sleep(300)")
        owner = subprocess.Popen([sys.executable, "-c", source, str(self.directory)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
            env={**os.environ, "PYTHONPATH": str(Path(fixture.__file__).parent)})
        child = None
        reaped = False
        try:
            self.assertTrue(select.select([owner.stdout], [], [], 5)[0], "owner did not start child")
            child = int(owner.stdout.readline())
            owner.kill()
            owner.wait(timeout=5)
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                pid, status = os.waitpid(child, os.WNOHANG)
                if pid:
                    reaped = True
                    self.assertTrue(os.WIFSIGNALED(status))
                    self.assertEqual(os.WTERMSIG(status), signal.SIGKILL)
                    break
                time.sleep(0.02)
            self.assertTrue(reaped, "owned child survived abrupt driver death")
        finally:
            fixture.terminate_owned(owner)
            if child is not None and not reaped:
                try:
                    os.kill(child, signal.SIGKILL)
                    os.waitpid(child, 0)
                except (ChildProcessError, ProcessLookupError):
                    pass
            owner.stdout.close()
            owner.stderr.close()
            fixture.LIBC.prctl(36, previous.value, 0, 0, 0)

    def test_term_and_hup_become_controlled_cancellation_and_restore_handlers(self):
        for signum in (signal.SIGTERM, signal.SIGHUP):
            previous = signal.getsignal(signum)
            with self.assertRaises(fixture.FixtureCancelled) as caught:
                with fixture.cancellation_handlers():
                    os.kill(os.getpid(), signum)
            self.assertEqual(caught.exception.signum, signum)
            self.assertEqual(signal.getsignal(signum), previous)


if __name__ == "__main__":
    unittest.main()
