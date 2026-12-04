"""Real release/resume entry-point regressions with explicit child fixtures.

Only expensive package/service commands and host probes are fixture programs.
The shipped launcher, selection graph, scopes, process custody, receipt engine,
preflight identity, output validation and final SDK reporter execute unchanged.
These private test receipts are not evidence of a qualified package or host.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ["qualify_ecosystem.sh", "qualify_ecosystem.exs", "ecosystem_graph.exs",
          "qualification_sources.exs", "qualification_scope.exs", "qualification_receipt.exs",
          "qualification_command.sh", "qualification_process.py", "release_inputs.exs",
          "release_report.exs", "source_matrix_report.exs", "ecosystem_report.exs"]
FAMILY = sorted(["med_ex", "med_ex_opus", "med_ex_rtc", "mf_exam", "mf_handheld", "mf_preview"])


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


@unittest.skipUnless(shutil.which("elixir"), "Elixir unavailable: real runner regression NOT RUN")
class ReleaseResumeTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="med-real-release-resume-")
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.sdk, self.fabric = self.home / "med_ex", self.home / "med_fabric"
        self.calls = self.home / "child-commands.jsonl"
        self.env = {**os.environ, "HEX_HOME":str(self.home / "hex"),
                    "MED_RESUME_FIXTURE_CALLS":str(self.calls), "PYTHONDONTWRITEBYTECODE":"1"}
        for key in list(self.env):
            if key.startswith(("MF_", "PG", "MIX_", "MED_EX_")) or key == "MEDEX_ECOSYSTEM_LOCKED":
                self.env.pop(key, None)
        for repository in (self.sdk, self.fabric):
            (repository / "build_support").mkdir(parents=True)
            self.git(repository, "init", "-q")
            self.git(repository, "config", "user.name", "Qualification regression fixture")
            self.git(repository, "config", "user.email", "qualification-fixture@example.invalid")
            (repository / ".gitignore").write_text("_build/\ndeps/\n.weld/\n")
            (repository / "mix.exs").write_text("# Deliberately minimal command-dispatch fixture\n")
            (repository / "mix.lock").write_text("%{}\n")
            (repository / "README.md").write_text("Private harness fixture, not package proof.\n")
        for name in ENGINE:
            shutil.copy2(ROOT / "build_support" / name, self.sdk / "build_support" / name)
        shutil.copy2(ROOT / ".tool-versions", self.sdk / ".tool-versions")
        vectors = Path("core/med_core/test/fixtures/receipt_vectors_v3.json")
        (self.sdk / vectors).parent.mkdir(parents=True)
        shutil.copy2(ROOT / vectors, self.sdk / vectors)
        self.matrix = json.loads((ROOT / "build_support/release_matrix.json").read_text())
        self.matrix["qualification_host"]["packages"]["med_ex"] = ["sdk-source"]
        self.matrix["qualification_host"]["stages"]["sdk-source"].update(
            projects=["."], inputs=list(self.matrix["qualification_host"]["inputs"]))
        self.install_host_probe()
        self.install_sdk_children()
        (self.fabric / "ops").mkdir()
        self.install_fabric_child()
        self.write_matrix()
        self.commit(self.sdk, "fixture commit one")
        self.commit(self.fabric, "fixture commit one")

    def git(self, root, *argv):
        return subprocess.check_output(["git", "-C", str(root), *argv], text=True).strip()

    def commit(self, root, message):
        self.git(root, "add", "-A")
        self.git(root, "commit", "-qm", message)
        return self.git(root, "rev-parse", "HEAD")

    def write_matrix(self):
        for root in (self.sdk, self.fabric):
            (root / "build_support/release_matrix.json").write_text(json.dumps(self.matrix, indent=2)+"\n")

    def install_host_probe(self):
        # Selection resolution remains the real Python matrix implementation;
        # controlled facts replace only unavailable external host facilities.
        shutil.copy2(ROOT / "build_support/host_inputs.py", self.sdk / "build_support/host_inputs_real.py")
        source = r'''import argparse,hashlib,json,subprocess
from pathlib import Path
from host_inputs_real import load_matrix,selection
p=argparse.ArgumentParser();p.add_argument('mode');p.add_argument('--repo');p.add_argument('--root');p.add_argument('--evidence');p.add_argument('--package');p.add_argument('--all',action='store_true')
a,extra=p.parse_known_args();root=Path(a.root);m=load_matrix(root);plan=selection(m,a.repo,a.package,a.all)
if a.mode == 'plan':
 print(json.dumps(plan))
 raise SystemExit(0)
out=Path(a.evidence);out.mkdir(mode=0o700)
head=subprocess.check_output(['git','-C',str(root),'rev-parse','HEAD'],text=True).strip()
report={'schema_revision':1,'repository':a.repo,'commit':head,'selection':plan['selection'],'expected_keys':plan['expected_keys'],'stages':plan['stages'],'matrix_sha256':hashlib.sha256((root/'build_support/release_matrix.json').read_bytes()).hexdigest(),'status':'ready','qualification_receipt':False,'checks':[{'id':name,'status':'ready','measured':{'fixture':'dispatch only; no host qualification claim'}} for name in plan['inputs']]}
(out/'host-preflight.json').write_text(json.dumps(report));(out/'release-plan.json').write_text(json.dumps(plan))
'''
        (self.sdk / "build_support/host_inputs.py").write_text(source)

    def install_sdk_children(self):
        (self.sdk / "build_support/run_project_qc.exs").write_text(r'''
File.write!(System.fetch_env!("MED_RESUME_FIXTURE_CALLS"), JSON.encode!(%{child: "sdk-matrix", argv: System.argv()}) <> "\n", [:append])
IO.puts("Result: 1 passed")
''')
        (self.sdk / "build_support/detached_artifacts.exs").write_text(r'''
["inputs", _matrix, manifest, _expected, output] = System.argv()
File.write!(System.fetch_env!("MED_RESUME_FIXTURE_CALLS"), JSON.encode!(%{child: "release-verify"}) <> "\n", [:append])
File.write!(output, File.read!(manifest))
''')
        qualification = self.sdk / "qualification"
        qualification.mkdir()
        fixture_python = "import os,json\nwith open(os.environ['MED_RESUME_FIXTURE_CALLS'],'a') as f:f.write(json.dumps({'child':__file__})+'\\n')\n"
        for path in ["qualification/check_ordering_model.py", "qualification/generate_vectors.py",
                     "build_support/release_launcher_test.py", "build_support/host_inputs_test.py",
                     "build_support/stage_srtp_payload_test.py"]:
            (self.sdk / path).write_text(fixture_python)
        fixture_test = "import unittest\nclass T(unittest.TestCase):\n def test_dispatch_fixture(self):self.assertTrue(True)\n"
        (qualification / "test_fixture.py").write_text(fixture_test)
        (self.sdk / "build_support/release_resume_test.py").write_text(fixture_python + fixture_test)
        (qualification / "golden_vectors_test.mjs").write_text("import test from 'node:test';test('dispatch fixture',()=>{});\n")
        installed = r'''#!/usr/bin/env python3
import json,os,sys
from pathlib import Path
args=sys.argv[1:];out=Path(args[args.index('--evidence')+1]);out.mkdir(parents=True,exist_ok=True)
with open(os.environ['MED_RESUME_FIXTURE_CALLS'],'a') as f:f.write(json.dumps({'child':'release-installed'})+'\n')
files=['verified-inputs.json','expectations.json','registry.json','installed-base.json','installed-base.log','installed-standalone.log','standalone-installed/installed-mix.lock','standalone-installed/recorded-software-source.pcm','registry-base.mix.lock','modules-base.json']
files += ['registry-base-'+suffix for suffix in ['resolve.log','tree.log','compile.log','test.log','inputs.json']]
for name in files:
 path=out/name;path.parent.mkdir(parents=True,exist_ok=True);path.write_text('private fixture output\n')
'''
        path = self.sdk / "build_support/check_consumers.sh"
        path.write_text(installed); path.chmod(0o700)

    def install_fabric_child(self):
        path = self.fabric / "ops/qualification_leaf.sh"
        path.write_text(r'''#!/usr/bin/env bash
set -euo pipefail
exec python3 - "$@" <<'PYCHILD'
import hashlib,json,os,sys
from pathlib import Path
name=sys.argv[1];args=dict(zip(sys.argv[2::2],sys.argv[3::2]));out=Path(args['--evidence']);out.mkdir(parents=True,exist_ok=True)
with open(os.environ['MED_RESUME_FIXTURE_CALLS'],'a') as f:f.write(json.dumps({'child':name})+'\n')
proof=out/'child-proof.json';proof.write_text(json.dumps({'fixture':True,'gate':name}))
(out/'result.json').write_text(json.dumps({'schema':'medfabric.qualification_leaf.v1','gate':name,'status':'passed','cleanup':'complete','attempt':str(out),'outputs':{str(proof):hashlib.sha256(proof.read_bytes()).hexdigest()}}))
PYCHILD
'''); path.chmod(0o700)

    def install_fabric_release_entry(self):
        fabric_source = ROOT.parent / "med_fabric"
        shutil.copy2(fabric_source / "ops/qualify_release.sh", self.fabric / "ops/qualify_release.sh")
        # Preserve the real launcher's exact mirror/readiness/worktree checks.
        pairs = [("build_support/"+name,"build_support/"+name) for name in
            ["host_inputs.py","host_inputs_test.py","archive_registry.exs","check_srtp_source.sh",
             "prepare_srtp_input.sh","receipt_fixture.sh","seed_srtp.exs","stage_srtp_payload.py",
             "stage_srtp_payload_test.py","docs_hook.html"]]
        pairs += [("build_support/detached_artifacts.exs","ops/detached_artifacts.exs"),
                  ("extensions/med_ex_opus/c_src/vendor/SHA256SUMS","build_support/opus-SHA256SUMS"),
                  ("qualification/with_enospc_fixture.sh","ops/with_enospc_fixture.sh"),
                  ("core/med_core/test/fixtures/receipt_vectors_v3.json","apps/exam/test/fixtures/receipt_vectors_v3.json")]
        for sdk_name, fabric_name in pairs:
            sdk_path, fabric_path = self.sdk/sdk_name,self.fabric/fabric_name
            sdk_path.parent.mkdir(parents=True,exist_ok=True)
            fabric_path.parent.mkdir(parents=True,exist_ok=True)
            if not sdk_path.exists():shutil.copy2(ROOT/sdk_name,sdk_path)
            shutil.copy2(sdk_path,fabric_path)
        shutil.copy2(self.sdk/"build_support/host_inputs_real.py",self.fabric/"build_support/host_inputs_real.py")
        # Expensive build/service preparation is the fixture boundary. The
        # actual Fabric entry and unchanged SDK scheduler still run as children.
        stage = self.fabric/"ops/qualify_release_stages.sh"
        stage.write_text(r'''#!/usr/bin/env bash
set -euo pipefail
[[ $1 == run ]];run=$2;shift 2
candidates= gate=
while (($#));do
 case $1 in --candidates)candidates=$2;;--gate)gate=$2;;esac
 shift 2
done
mode=full;[[ ! -f "$run/gates/runner-options.json" ]] || mode=resume
exec "$MF_QUALIFICATION_SDK/build_support/qualify_ecosystem.sh" "$mode" --repos "$run/worktrees" \
 --evidence "$run/gates" --artifacts "$candidates/candidate-inputs.json" \
 --expectations "$run/approved-expectations.json" --gate "$gate"
''')
        stage.chmod(0o700)

    def fabric_invoke(self, *argv):
        result=subprocess.run([str(self.fabric/"ops/qualify_release.sh"),*map(str,argv)],
            env=self.env,text=True,capture_output=True,timeout=180)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        return result

    def archive_inputs(self, names):
        selection = {"repository":"med_ex", "all":False, "package":"med_ex"} if names == ["med_ex"] else {"repository":"med_fabric","all":True,"package":None}
        packages = {}
        for name in names:
            archive = self.home / (name+".tar")
            archive.write_bytes(("private fixture bytes "+name).encode())
            packages[name] = {"archive":str(archive),"sha256":digest(archive),
                              "origin":"released","source_revision":"a"*40}
        manifest = self.home / "artifacts.json"
        expectations = self.home / "expectations.json"
        manifest.write_text(json.dumps({"schema":"medfabric.detached_inputs.v3","selection":selection,
                                       "expected_keys":names,"packages":packages}))
        expectations.write_text(json.dumps({"schema":"medfabric.release_expectations.v1",
            "selection":selection,"expected_keys":names,"packages":{
                name:{"origin":"released","source_revision":"a"*40} for name in names}}))
        return manifest, expectations

    def invoke(self, *argv, success=True):
        result = subprocess.run([str(self.sdk / "build_support/qualify_ecosystem.sh"), *map(str,argv)],
            env=self.env, text=True, capture_output=True, timeout=180)
        if success:
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        return result

    def counts(self):
        counts = {}
        if self.calls.exists():
            for line in self.calls.read_text().splitlines():
                child=json.loads(line)["child"]; counts[child]=counts.get(child,0)+1
        return counts

    def test_release_resume_after_reporting_only_commit_reuses_the_matrix(self):
        manifest, expected = self.archive_inputs(["med_ex"])
        evidence = self.home / "release"
        self.invoke("release","--package","med_ex","--evidence",evidence,
                    "--artifacts",manifest,"--expectations",expected)
        before = self.counts()
        plan = json.loads((evidence/"command-plan.json").read_text())
        previous = (evidence/"release-report.receipt.json").read_bytes()
        report = self.sdk/"build_support/release_report.exs"
        report.write_text(report.read_text()+"\n# Reporting-only revision two.\n")
        revision = self.commit(self.sdk,"change only late report helper")
        output = self.invoke("resume","--evidence",evidence)
        self.assertIn("REUSED sdk-source:root",output.stdout)
        self.assertIn("RUN release-report",output.stdout)
        self.assertEqual(before["sdk-matrix"],self.counts()["sdk-matrix"])
        self.assertEqual(plan,json.loads((evidence/"command-plan.json").read_text()))
        self.assertNotEqual(previous,(evidence/"release-report.receipt.json").read_bytes())
        verdict=json.loads((evidence/"release-verdict.json").read_text())
        self.assertEqual(verdict["source_revision"],revision)
        self.assertEqual(verdict["verdict"],"passed")
        replacement = self.home / "replacement-artifacts.json"
        replacement.write_bytes(manifest.read_bytes())
        previous_counts = self.counts()
        self.invoke("resume", "--evidence", evidence, "--artifacts", replacement)
        self.assertEqual(self.counts()["sdk-matrix"], previous_counts["sdk-matrix"])
        self.assertGreater(self.counts()["release-verify"], previous_counts["release-verify"])
        self.assertTrue(any((evidence / "plan-history").iterdir()))

    def test_integrated_resume_reexecutes_every_exam_archive_consumer_only(self):
        if not (ROOT.parent / "med_fabric/ops/qualify_release.sh").is_file():
            self.skipTest("Sibling Fabric source absent: integrated entry regression NOT RUN")
        self.install_fabric_release_entry()
        # Execute the real Fabric --all/--resume entry across two commits.
        # Scope only the expensive child fixtures; real installed leaf IDs and
        # archive-consumption scopes retain the production dependency engine.
        ids=["fabric-source-direct-exam","fabric-installed-exam","fabric-installed-handheld",
             "fabric-installed-preview","fabric-native"]
        self.matrix["qualification_gates"]["integration_order"]=ids
        scopes={ids[0]:[],ids[1]:["med_ex","mf_exam"],ids[2]:["med_ex","mf_handheld"],
                ids[3]:["med_ex","med_ex_opus","med_ex_rtc","mf_preview"],ids[4]:FAMILY}
        for name in ids:
            node=self.matrix["qualification_gates"]["gates"][name]
            node.update(source_pathspecs=["ops/qualification_leaf.sh"],host_inputs=[],
                        packages=scopes[name],fixtures=["signed-registry"] if scopes[name] else [],
                        prerequisites=ids[:-1] if name==ids[-1] else [],
                        required_leaf_outputs=["child-proof.json"])
            node.pop("sdk_source_pathspecs",None)
        self.write_matrix();self.commit(self.sdk,"scope integrated dispatch fixture")
        self.commit(self.fabric,"scope integrated dispatch fixture")
        manifest,expected=self.archive_inputs(FAMILY)
        candidates=self.home/"candidates";candidates.mkdir()
        candidate_manifest=candidates/"candidate-inputs.json"
        shutil.copy2(manifest,candidate_manifest);manifest=candidate_manifest
        outer=self.home/"integrated"
        arguments=["--all","--evidence",outer,"--sdk",self.sdk,"--candidates",candidates,
                   "--expectations",expected,"--gate","fabric-native"]
        self.fabric_invoke(*arguments)
        evidence=outer/"gates"
        before=self.counts()
        archive=self.home/"mf_exam.tar";archive.write_bytes(b"revised exact Exam fixture archive")
        document=json.loads(manifest.read_text());document["packages"]["mf_exam"]["sha256"]=digest(archive)
        manifest.write_text(json.dumps(document))
        readme=self.fabric/"README.md";readme.write_text(readme.read_text()+"Archive fixture revision two.\n")
        self.commit(self.fabric,"revise Exam archive fixture")
        self.fabric_invoke(*arguments,"--resume")
        after=self.counts()
        for name in ["fabric-installed-exam","fabric-native"]:
            self.assertEqual(after[name],before[name]+1,name)
        for name in ["fabric-source-direct-exam","fabric-installed-handheld","fabric-installed-preview"]:
            self.assertEqual(after[name],before[name],name)
        self.assertFalse((evidence/"ecosystem-verdict.json").exists())
        # Removing one required output is a miss even when source and archive
        # bytes match: the real child executes again to recreate its proof.
        proof=evidence/"leaves/fabric-installed-exam/child-proof.json";proof.unlink()
        self.fabric_invoke(*arguments,"--resume")
        self.assertEqual(self.counts()["fabric-installed-exam"],after["fabric-installed-exam"]+1)


if __name__ == "__main__":
    unittest.main()
