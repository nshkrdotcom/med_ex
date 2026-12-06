"""Candidate construction orchestration; replace Mix/Weld/Hex boundaries only."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1]
UPSTREAM = ("med_ex", "med_ex_opus", "med_ex_rtc")
PROJECTS = ("core/domain", "core/store", "apps/exam", "apps/handheld", "apps/preview")


class PrepareCandidatesTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="med-candidate-flow-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.sdk = self.root / "med_ex"
        self.fabric = self.root / "med_fabric"
        self.out = self.root / "evidence"
        self.with_fabric = True
        self.bin = self.root / "bin"
        self.bin.mkdir()
        matrix = SOURCE / "build_support/release_matrix.json"
        self.versions = {p["name"]: p["version"] for p in json.loads(matrix.read_text())["packages"]}
        self.registry = self.root / "registry"
        (self.registry / "tarballs").mkdir(parents=True)
        for name in UPSTREAM:
            (self.registry / "tarballs" / f"{name}-{self.versions[name]}.tar").write_text(name)
        (self.registry / "public_key").write_text("test key")
        for repo in (self.sdk, self.fabric):
            (repo / "build_support").mkdir(parents=True)
            (repo / "tools/maintainer").mkdir(parents=True)
            (repo / "tools/maintainer/mix.lock").write_text("[]")
            (repo / "mix.lock").write_text("[]")
            shutil.copy2(matrix, repo / "build_support/release_matrix.json")
            self.git(repo, "init", "-q")
        for name in ("prepare_candidates.sh", "host_inputs.py", "with_host_lock.sh"):
            shutil.copy2(SOURCE / "build_support" / name, self.sdk / "build_support")
        (self.sdk / "build_support/detached_artifacts.exs").write_text("# External verifier boundary\n")
        (self.sdk / ".gitignore").write_text("__pycache__/\n")
        self.plan = self.root / "selection.json"
        plan = subprocess.check_output(["python3", str(SOURCE / "build_support/host_inputs.py"), "plan", "--repo", "med_fabric", "--all"], text=True)
        self.plan.write_text(plan)
        self.expectations = self.root / "expectations.json"
        self.released = self.root / "released.json"
        for name in ("med_ex_opus", "med_ex_rtc"):
            (self.sdk / "extensions" / name).mkdir(parents=True)
            (self.sdk / "extensions" / name / "mix.lock").write_text("[]")
        for project in PROJECTS + ("core/interop",):
            path = self.fabric / project
            path.mkdir(parents=True)
            names = UPSTREAM if project == "apps/preview" else (() if project == "core/interop" else UPSTREAM[:1])
            entries = [["jason", "1.4.5", "hexpm", "c" * 64]]
            entries.extend([name, self.versions[name], "hexpm", "a" * 64] for name in names)
            (path / "mix.lock").write_text(json.dumps(sorted(entries)))
        self.write(self.sdk / "build_support/prepare_qualification.sh", '#!/bin/sh\nmkdir "$1"\n')
        self.write(self.sdk / "build_support/check_consumers.sh", """#!/bin/bash
set -eu
maintainer=false
while [[ $1 != -- ]]; do
  if [[ $1 == --registry-lock && $2 == */tools/maintainer/mix.lock ]]; then maintainer=true; fi
  shift
done
shift
if [[ $2 == _build ]]; then "$maintainer"; fi
export TEST_REGISTRY_ACTIVE=1
exec "$@"
""")
        self.write(self.fabric / "build_support/prepare_qualification.sh", """#!/bin/bash
set -eu
mkdir "$1"
printf '%s\\n' "$TEST_ROOT/exam-bundle" > "$1/bundle-path"
""")
        self.write(self.bin / "curl", """#!/bin/bash
set -eu
url= output=
while (($#)); do
  case "$1" in
    http://*) url=$1; shift ;;
    -o) output=$2; shift 2 ;;
    --max-time) shift 2 ;;
    *) shift ;;
  esac
done
source="$TEST_ROOT/registry/${url#http://127.0.0.1:12345/}"
if [[ -n "$output" ]]; then cp "$source" "$output"; else cat "$source"; fi
""")
        self.write(self.bin / "mix", """#!/bin/bash
set -eu
printf '%s %s\n' "$PWD" "$*" >> "$TEST_ROOT/tool-calls.log"
case "$1" in
  hex.repo) echo http://127.0.0.1:12345 ;;
  weld) echo "$TEST_ROOT/sdk-bundle" ;;
  deps.unlock) : ;;
  deps.get)
    if [[ $# == 1 ]]; then
      lock=$(cat mix.lock)
      for name in med_ex med_ex_opus med_ex_rtc; do
        version=$(jq -r --arg name "$name" '.[] | select(.[0] == $name) | .[1]' <<< "$lock")
        if [[ -n "$version" ]]; then
          digest=$(sha256sum "$TEST_ROOT/registry/tarballs/$name-$version.tar" | cut -d' ' -f1)
          lock=$(jq -c --arg name "$name" --arg digest "$digest" 'map(if .[0] == $name then .[3] = $digest else . end)' <<< "$lock")
        fi
      done
      if [[ ${DRIFT:-0} == 1 ]]; then
        lock=$(jq -c 'map(if .[0] == "jason" then .[3] = "changed" else . end)' <<< "$lock")
      fi
      printf '%s' "$lock" > mix.lock
    fi ;;
  hex.build) printf '%s' "${PWD##*/}" > "$3" ;;
  *) exit 90 ;;
esac
""")
        self.write(self.bin / "elixir", """#!/usr/bin/env python3
import hashlib,json,sys
from pathlib import Path
args=sys.argv[1:]
if args[0]=='-r':
 before,after,manifest=map(Path,args[-3:]); a=json.loads(before.read_text()); b=json.loads(after.read_text()); family=json.loads(manifest.read_text())['packages']
 if [x for x in a if x[0] not in family]!=[x for x in b if x[0] not in family]:raise SystemExit('Unrelated lock entries changed')
 for name,version,repo,digest in b:
  if name in family:assert version==family[name]['version'] and repo=='hexpm' and digest==family[name]['sha256']
else:
 assert args[1]=='inputs'
 manifest,expected,output=map(Path,args[3:6]); data=json.loads(manifest.read_text()); ex=json.loads(expected.read_text())
 assert data['schema']=='medfabric.detached_inputs.v3' and data['expected_keys']==ex['expected_keys']
 for name,entry in data['packages'].items():
  if hashlib.sha256(Path(entry['archive']).read_bytes()).hexdigest()!=entry['sha256']:raise SystemExit('Archive checksum differs')
  assert entry['source_revision']==ex['packages'][name]['source_revision']
 output.write_text('{}')
""")
        declarations = json.loads(matrix.read_text())["packages"]
        for declaration in declarations:
            repo = self.sdk if declaration["repository"] == "med_ex" else self.fabric
            (repo / declaration["path"] / "VERSION").write_text(declaration["version"] + "\n")
        # Baseline source lookup is an external boundary in these tiny fixture repos.
        # All current HEAD/status/lock operations still use real Git.
        real_git = shutil.which("git")
        self.write(self.bin / "git", f"#!{__import__('sys').executable}\n" + """import os,sys
+args=sys.argv[1:]
+if len(args)==4 and args[2]=='show' and args[3].split(':')[0] in ['b55724ea3c48fe570e4e45bfe4eae954d70703c0','5e58c0a2a568a39ec9876dda03d13ce7bba5fc00']:
+ path=args[3].split(':',1)[1]
+ print('0.3.1' if 'med_ex_rtc' in path else os.environ.get('TEST_BASELINE_OPUS_VERSION','0.4.0') if 'med_ex_opus' in path else '0.4.0' if args[3].startswith('5e58') else '0.5.0')
+else:os.execv(""".replace('\n+','\n') + repr(real_git) + ", [" + repr(real_git) + "]+args)\n")
        for repo in (self.sdk, self.fabric):
            self.commit(repo)
        self.bundle(self.sdk, "med_ex", "sdk-bundle", (self.registry / "tarballs" / f"med_ex-{self.versions['med_ex']}.tar").read_bytes())
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TEST_ROOT=str(self.root), PYTHONDONTWRITEBYTECODE="1")
        # The fixture acquires the shipped real host lock for every invocation.
        self.env.pop("MED_QUALIFICATION_HELD_LOCK", None)
        self.update_expectations()

    def update_expectations(self):
        plan = json.loads(self.plan.read_text())
        origins = {name: dict(origin="candidate", source_revision=self.git(self.sdk if name.startswith("med_ex") else self.fabric, "rev-parse", "HEAD")) for name in plan["expected_keys"]}
        old = self.registry / "tarballs" / f"med_ex_opus-{self.versions['med_ex_opus']}.tar"
        digest = hashlib.sha256(old.read_bytes()).hexdigest()
        if 'med_ex_opus' in origins:
            origins['med_ex_opus'] = dict(origin='released', source_revision='d'*40, sha256=digest)
        self.expectations.write_text(json.dumps(dict(schema='medfabric.release_expectations.v1', selection=dict(plan['selection'],repository=plan['repository']), expected_keys=plan['expected_keys'],packages=origins)))
        self.released.write_text(json.dumps(dict(packages={'med_ex_opus':dict(archive=str(old),sha256=digest,source_revision='d'*40,build='mix',origin='released',version=self.versions['med_ex_opus'],requirement='~> '+self.versions['med_ex_opus'])})))

    @staticmethod
    def write(path, text):
        path.write_text(text)
        path.chmod(0o755)

    @staticmethod
    def git(repo, *args):
        return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()

    def commit(self, repo):
        self.git(repo, "add", ".")
        self.git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture")

    def bundle(self, repo, app, name, contents):
        directory = self.root / name
        directory.mkdir()
        (directory / "package.tar").write_bytes(contents)
        (directory / "bundle.json").write_text(json.dumps({
            "schema": "weld.bundle/2", "artifact": app, "source": {"commit": self.git(repo, "rev-parse", "HEAD")},
            "archive_sha256": hashlib.sha256(contents).hexdigest(),
        }))

    def run_stage(self, stage, **env):
        args = [str(self.sdk / "build_support/prepare_candidates.sh"), stage,
                str(self.out), "--selection", str(self.plan), "--expectations",
                str(self.expectations), "--released", str(self.released)]
        if self.with_fabric:
            args += ["--fabric", str(self.fabric)]
        return subprocess.run(args, env=dict(self.env, **env), text=True,
                              capture_output=True, timeout=30)

    def select(self, package):
        repo = "med_ex" if package.startswith("med_ex") else "med_fabric"
        plan = subprocess.check_output([
            "python3", str(SOURCE / "build_support/host_inputs.py"), "plan",
            "--repo", repo, "--package", package], text=True)
        self.plan.write_text(plan)
        self.update_expectations()

    def sync_and_commit(self):
        result = self.run_stage("sync")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        changed = self.git(self.fabric, "diff", "--name-only").splitlines()
        self.assertEqual(set(changed), {p + "/mix.lock" for p in PROJECTS})
        self.assertFalse((self.out / "candidate-inputs.json").exists())
        self.assertNotEqual(self.run_stage("build").returncode, 0)
        self.commit(self.fabric)
        self.bundle(self.fabric, "mf_exam", "exam-bundle", b"exam")
        self.update_expectations()

    def test_sync_then_build_exact_manifest(self):
        self.sync_and_commit()
        result = self.run_stage("build")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        manifest = json.loads((self.out / "candidate-inputs.json").read_text())
        self.assertEqual(set(manifest["packages"]), set(self.versions))
        for entry in manifest["packages"].values():
            self.assertEqual(entry["sha256"], hashlib.sha256(Path(entry["archive"]).read_bytes()).hexdigest())

    def test_changed_upstream_bytes_fail_closed(self):
        self.sync_and_commit()
        (self.registry / "tarballs" / f"med_ex_opus-{self.versions['med_ex_opus']}.tar").write_text("changed")
        result = self.run_stage("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Archive checksum differs", result.stdout + result.stderr)
        self.assertFalse((self.out / "candidate-inputs.json").exists())
        (self.registry / "tarballs" / f"med_ex_opus-{self.versions['med_ex_opus']}.tar").write_text("med_ex_opus")
        retry = self.run_stage("build")
        self.assertEqual(retry.returncode, 0, retry.stdout + retry.stderr)
        attempts = list(self.out.glob("verification.*"))
        self.assertEqual(len(attempts), 2)
        self.assertFalse(any('extensions/med_ex_opus hex.build' in line for line in (self.root/'tool-calls.log').read_text().splitlines()))

    def test_third_party_lock_drift_fails(self):
        result = self.run_stage("sync", DRIFT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unrelated lock entries changed", result.stdout + result.stderr)
        self.assertFalse((self.out / "candidate-inputs.json").exists())

    def test_each_sdk_package_builds_without_fabric_checkout(self):
        self.with_fabric = False
        shutil.rmtree(self.fabric)
        for package in UPSTREAM:
            with self.subTest(package=package):
                self.out = self.root / ("evidence-" + package)
                self.select(package)
                result = self.run_stage("build")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                manifest = json.loads((self.out / "candidate-inputs.json").read_text())
                self.assertEqual(manifest["expected_keys"], [package])
                self.assertEqual(list(manifest["packages"]), [package])
                self.assertFalse(self.fabric.exists())
        calls = (self.root / "tool-calls.log").read_text()
        self.assertNotIn("med_fabric", calls)
        self.assertNotIn("extensions/med_ex_opus hex.build", calls)

    def test_forged_scope_is_rejected_before_output(self):
        data = json.loads(self.plan.read_text())
        data["expected_keys"] = ["med_ex"]
        self.plan.write_text(json.dumps(data))
        result = self.run_stage("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.out.exists())

    def test_extra_expected_package_is_rejected_before_output(self):
        self.select("med_ex_rtc")
        data = json.loads(self.expectations.read_text())
        data["packages"]["mf_exam"] = dict(origin="candidate", source_revision="e"*40)
        self.expectations.write_text(json.dumps(data))
        result = self.run_stage("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.out.exists())

    def test_stale_source_head_is_rejected_before_output(self):
        self.select("med_ex_rtc")
        data = json.loads(self.expectations.read_text())
        data["packages"]["med_ex_rtc"]["source_revision"] = "e"*40
        self.expectations.write_text(json.dumps(data))
        result = self.run_stage("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.out.exists())

    def test_dirty_selected_source_is_rejected_before_output(self):
        self.select("med_ex_rtc")
        (self.sdk / "unreviewed.ex").write_text("unreviewed")
        result = self.run_stage("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Commit reviewed changes first", result.stderr)
        self.assertFalse(self.out.exists())

    def test_unchanged_opus_cannot_be_rebuilt_as_candidate(self):
        self.select("med_ex_opus")
        data = json.loads(self.expectations.read_text())
        data["packages"]["med_ex_opus"] = dict(origin="candidate", source_revision=self.git(self.sdk, "rev-parse", "HEAD"))
        self.expectations.write_text(json.dumps(data))
        result = self.run_stage("build", TEST_BASELINE_OPUS_VERSION=self.versions["med_ex_opus"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unchanged package version requires", result.stderr)
        self.assertFalse(self.out.exists())

    def test_new_opus_version_can_build_new_candidate(self):
        self.select("med_ex_opus")
        data = json.loads(self.expectations.read_text())
        data["packages"]["med_ex_opus"] = dict(
            origin="candidate", source_revision=self.git(self.sdk, "rev-parse", "HEAD"))
        self.expectations.write_text(json.dumps(data))
        result = self.run_stage("build", TEST_BASELINE_OPUS_VERSION="0.4.0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        entry = json.loads((self.out / "candidate-inputs.json").read_text())["packages"]["med_ex_opus"]
        self.assertEqual(entry["origin"], "candidate")
        self.assertEqual(entry["version"], self.versions["med_ex_opus"])


if __name__ == "__main__":
    unittest.main()
