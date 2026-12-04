"""Launcher dispatch and real gate cancellation; no fabricated host readiness."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent.parent
LAUNCHER = ROOT / "build_support/qualify_ecosystem.sh"
COMMAND = ROOT / "build_support/qualification_command.sh"


class ReleaseLauncherTest(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(prefix="medex-launcher-")
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.marker = self.root / "elixir-argv"
        (self.bin / "elixir").write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$MEDEX_TEST_ARGV"\n')
        (self.bin / "elixir").chmod(0o700)
        self.env = {**os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
                    "MEDEX_TEST_ARGV": str(self.marker)}
        self.env.pop("MEDEX_ECOSYSTEM_LOCKED", None)

    def launch(self, *args, **options):
        return subprocess.run(["bash", str(LAUNCHER), *args], env=self.env,
                              text=True, capture_output=True, timeout=20, **options)

    def test_normal_commands_preserve_elixir_exec_arguments(self):
        result = self.launch("fast", "--evidence", str(self.root / "normal"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.marker.read_text().splitlines(),
                         [str(ROOT / "build_support/qualify_ecosystem.exs"),
                          "fast", "--evidence", str(self.root / "normal")])

    def test_bad_selectors_and_unknown_flags_run_no_gate(self):
        for args in [[], ["--all", "--package", "med_ex"], ["--all", "--all"],
                     ["--package", "mf_exam"], ["--package", "unknown"],
                     ["--all", "--mystery"]]:
            evidence = self.root / ("bad-" + str(len(list(self.root.iterdir()))))
            result = self.launch("release", *args, "--evidence", str(evidence))
            self.assertEqual(result.returncode, 2, (args, result.stdout, result.stderr))
            self.assertFalse(self.marker.exists())
            self.assertFalse(evidence.exists())
            self.assertNotIn("PASS", result.stdout)

    def test_preflight_dispatch_stops_before_elixir(self):
        # Stub the bootstrap interpreter solely to inspect dispatch. This does
        # not claim any host probe passed or create a qualification receipt.
        marker = self.root / "python-argv"
        (self.bin / "python3").write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$MEDEX_TEST_PYTHON"\n')
        (self.bin / "python3").chmod(0o700)
        self.env["MEDEX_TEST_PYTHON"] = str(marker)
        evidence = self.root / "preflight"
        result = self.launch("release", "--package", "med_ex_rtc", "--preflight",
                             "--evidence", str(evidence))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.marker.exists())
        self.assertFalse(evidence.exists())
        self.assertNotIn("PASS", result.stdout)
        argv = marker.read_text().splitlines()
        self.assertEqual(argv[0:2], [str(ROOT / "build_support/host_inputs.py"), "preflight"])
        self.assertIn("med_ex_rtc", argv)
        self.assertNotIn("--preflight", argv)

    def test_artifact_proof_flags_are_not_host_probe_flags(self):
        marker = self.root / "python-argv"
        (self.bin / "python3").write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$MEDEX_TEST_PYTHON"\n')
        (self.bin / "python3").chmod(0o700)
        self.env["MEDEX_TEST_PYTHON"] = str(marker)
        artifact = self.root / "artifacts.json"
        expected = self.root / "expectations.json"
        artifact.write_text("{}")
        expected.write_text("{}")
        result = self.launch("release", "--package", "med_ex", "--preflight",
                             "--evidence", str(self.root / "proof"),
                             "--artifacts", str(artifact), "--expectations", str(expected))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("--artifacts", marker.read_text().splitlines())
        self.assertNotIn("--expectations", marker.read_text().splitlines())
        self.assertFalse(self.marker.exists())


@unittest.skipUnless(shutil.which("timeout"), "GNU timeout is required")
class GateLifetimeTest(unittest.TestCase):
    def process(self, seconds, *command):
        child = subprocess.Popen(["bash", str(COMMAND), str(seconds), *command],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: child.poll() is None and child.kill())
        self.addCleanup(child.stdout.close)
        self.addCleanup(child.stderr.close)
        return child

    def test_failure_is_nonzero(self):
        child = self.process(5, "sh", "-c", "exit 7")
        self.assertEqual(child.wait(timeout=5), 7)
        child.stdin.close()

    def test_owner_eof_cancels_actual_running_gate(self):
        child = self.process(5, "sh", "-c", "printf 'ready\\n'; sleep 60")
        self.assertEqual(child.stdout.readline(), "ready\n")
        started = time.monotonic()
        child.stdin.close()
        self.assertNotEqual(child.wait(timeout=4), 0)
        self.assertLess(time.monotonic() - started, 4)

    def test_deadline_is_nonzero_with_owner_still_present(self):
        child = self.process(1, "sh", "-c", "sleep 60")
        self.assertEqual(child.wait(timeout=5), 124)
        child.stdin.close()

    def test_exited_adopted_grandchild_is_reaped_on_success(self):
        command = ("import os; pid=os.fork(); "
                   "os._exit(0) if pid==0 else None; "
                   "os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT); "
                   "print(pid, flush=True)")
        with self.process(5, "python3", "-c", command) as child:
            zombie = int(child.stdout.readline())
            self.assertEqual(child.wait(timeout=5), 0)
            with self.assertRaises(ProcessLookupError):
                os.kill(zombie, 0)

    def test_detached_descendant_cannot_turn_partial_cleanup_into_pass(self):
        command = ("import os,time; pid=os.fork(); "
                   "os.setsid() if pid==0 else None; "
                   "print(pid,flush=True) if pid else None; "
                   "time.sleep(60) if pid==0 else None")
        child = self.process(5, "python3", "-c", command)
        descendant = int(child.stdout.readline())
        self.assertEqual(child.wait(timeout=5), 125)
        child.stdin.close()
        with self.assertRaises(ProcessLookupError):
            os.kill(descendant, 0)

    def test_owner_loss_reaps_a_descendant_in_another_session(self):
        command = ("import os,time; pid=os.fork(); "
                   "os.setsid() if pid==0 else None; "
                   "print(pid,flush=True) if pid else None; time.sleep(60)")
        child = self.process(5, "python3", "-c", command)
        descendant = int(child.stdout.readline())
        child.stdin.close()
        self.assertEqual(child.wait(timeout=5), 143)
        with self.assertRaises(ProcessLookupError):
            os.kill(descendant, 0)


if __name__ == "__main__":
    unittest.main()
