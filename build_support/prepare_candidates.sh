#!/usr/bin/env bash
# Build only selected new versions; import unchanged released bytes with proof.
set -euo pipefail
umask 077
sdk=$(cd "$(dirname "$0")/.." && pwd -P)
self="$sdk/build_support/prepare_candidates.sh"
mode=${1:-}; out=${2:-}
[[ $# -ge 2 ]] || { echo 'Usage: prepare_candidates.sh sync|build|verify-locks EVIDENCE --selection PLAN --expectations EXPECTATIONS [--released MANIFEST] [--fabric CHECKOUT]' >&2; exit 2; }
shift 2
plan= expected= released= fabric=
while (($#)); do
  (($# >= 2)) && [[ -n $2 && $2 != --* ]] || exit 2
  case "$1" in
    --selection) plan=$(realpath -e -- "$2");;
    --expectations) expected=$(realpath -e -- "$2");;
    --released) released=$(realpath -e -- "$2");;
    --fabric) fabric=$(realpath -e -- "$2");;
    *) echo "Unknown candidate option: $1" >&2; exit 2;;
  esac
  shift 2
done
[[ -n $plan && -n $expected ]] || { echo 'Selection and independent expectations are required' >&2; exit 2; }
case "$mode" in sync|build|verify-locks|_sync|_build) ;; *) exit 2;; esac
out=$(realpath -m -- "$out")
case "$out/" in "$sdk/"*) echo 'Keep evidence outside selected checkouts' >&2; exit 2;; esac
matrix="$sdk/build_support/release_matrix.json"
verifier="$sdk/build_support/detached_artifacts.exs"
[[ -f $verifier ]] || { echo 'Missing SDK artifact verifier' >&2; exit 2; }
# Reject forged selections before resolving optional repositories or creating output.
python3 - "$plan" "$expected" "$sdk" <<'PYPLAN'
import json,sys
from pathlib import Path
sys.path.insert(0,str(Path(sys.argv[3])/'build_support'))
from host_inputs import load_matrix, selection
p,e=(json.load(open(x)) for x in sys.argv[1:3])
assert p==selection(load_matrix(Path(sys.argv[3])),p['repository'],p['selection']['package'],p['selection']['all'])
assert e['schema']=='medfabric.release_expectations.v1'
assert p['expected_keys']==e['expected_keys']==sorted(e['packages'])
assert e['selection']==dict(p['selection'],repository=p['repository'])
assert all(v['origin'] in ('candidate','released') for v in e['packages'].values())
PYPLAN
mapfile -t keys < <(jq -er '.expected_keys[]' "$plan")
mapfile -t fabric_keys < <(jq -er --slurpfile e "$expected" '.expected_keys[] | select(startswith("mf_")) | select($e[0].packages[.].origin == "candidate")' "$plan")
if ((${#fabric_keys[@]})); then
  [[ -n $fabric && -d $fabric/.git || -n $fabric && -f $fabric/.git ]] || { echo 'Selected Fabric candidates require --fabric CHECKOUT' >&2; exit 2; }
  case "$out/" in "$fabric/"*) exit 2;; esac
  cmp -- "$matrix" "$fabric/build_support/release_matrix.json"
fi
clean() { [[ -z $(git -C "$1" status --porcelain) ]] || { echo "Commit reviewed changes first: $1" >&2; return 2; }; }
clean "$sdk"
[[ -z $fabric ]] || clean "$fabric"
unset MIX_ENV MIX_EXS MIX_TARGET MIX_DEPS_PATH MIX_LOCKFILE MIX_BUILD_PATH MIX_BUILD_ROOT
for repo in "$sdk" "$fabric"; do
  [[ -z $repo ]] || [[ ! -e "$repo/.mix_sources.json" && ! -L "$repo/.mix_sources.json" ]]
done
# Resolve expected source heads before reading archives; a released entry has its
# own independently authenticated commit, never today's repository HEAD.
python3 - "$plan" "$expected" "$sdk" "$fabric" <<'PY'
import json,subprocess,sys
sys.path.insert(0,str(__import__('pathlib').Path(sys.argv[3])/'build_support'))
from host_inputs import load_matrix, selection
p,e=(json.load(open(x)) for x in sys.argv[1:3]); assert p==selection(load_matrix(__import__('pathlib').Path(sys.argv[3])),p['repository'],p['selection']['package'],p['selection']['all'])
roots={'med_ex':sys.argv[3],'med_fabric':sys.argv[4]}
assert p['expected_keys']==e['expected_keys']
assert e['selection']==dict(p['selection'],repository=p['repository'])
for name,item in e['packages'].items():
 if item['origin']=='candidate':
  root=roots[p['packages'][name]['repository']];assert root
  assert subprocess.check_output(['git','-C',root,'rev-parse','HEAD'],text=True).strip()==item['source_revision']
  declaration=p['packages'][name]
  version_path=__import__('pathlib').Path(declaration['path'])/'VERSION'
  current=(__import__('pathlib').Path(root)/version_path).read_text().strip()
  assert current==declaration['version'], 'Source VERSION differs from selected matrix'
  baseline={'med_ex':'b55724ea3c48fe570e4e45bfe4eae954d70703c0','med_fabric':'5e58c0a2a568a39ec9876dda03d13ce7bba5fc00'}[declaration['repository']]
  old=subprocess.check_output(['git','-C',root,'show',baseline+':'+str(version_path)],text=True).strip()
  assert old!=current, 'Unchanged package version requires original released bytes/provenance'

PY
if [[ $mode == sync || $mode == build ]]; then
  if [[ ! -e $out && ! -L $out ]]; then
    mkdir -m 0700 -- "$out" "$out/archives"
    cp -- "$plan" "$out/selection.json"
    cp -- "$expected" "$out/expectations.json"
  else
    [[ -d $out && ! -L $out && -O $out ]]
    cmp -- "$plan" "$out/selection.json"
    if ! cmp -s -- "$expected" "$out/expectations.json"; then
      [[ $mode == build ]] || { echo 'Retained candidate expectations differ' >&2; exit 2; }
      python3 - "$out/expectations.json" "$expected" <<'PYEXPECT'
import json,sys
old,new=(json.load(open(p)) for p in sys.argv[1:]); assert old['selection']==new['selection'] and old['expected_keys']==new['expected_keys']
for name,item in old['packages'].items():
 changed=new['packages'][name]
 if name.startswith('mf_') and item['origin']=='candidate':
  assert {k:v for k,v in item.items() if k!='source_revision'}=={k:v for k,v in changed.items() if k!='source_revision'}
 else: assert item==changed, 'Upstream/released inputs changed; use fresh evidence'
PYEXPECT
      cp -- "$expected" "$out/expectations.json"
    fi
  fi
fi
[[ -d $out && ! -L $out && -O $out ]]
# The real build output is retained; internal callbacks inherit this stream.
if [[ $mode == sync || $mode == build || $mode == verify-locks ]]; then
  exec > >(tee -a "$out/candidate.log") 2>&1
  printf 'Candidate stage %s; selection %s; expectations %s\n' "$mode" "$plan" "$expected"
fi
common=(--selection "$plan" --expectations "$expected")
[[ -z $released ]] || common+=(--released "$released")
[[ -z $fabric ]] || common+=(--fabric "$fabric")
version() { jq -er --arg n "$1" '.packages[] | select(.name==$n) | .version' "$matrix"; }
archive() { printf '%s/archives/%s-%s.tar\n' "$out" "$1" "$(version "$1")"; }
entry() {
  local name=$1 repo=$2 kind=$3 bundle=${4:-} path
  path=$(archive "$name")
  [[ -f $path && ! -L $path ]]
  jq -cn --slurpfile e "$expected" --slurpfile m "$matrix" --arg n "$name" --arg a "$path" \
    --arg h "$(sha256sum "$path" | cut -d' ' -f1)" --arg b "$kind" --arg p "$bundle" \
    '$m[0].packages[] | select(.name==$n) | {($n):({archive:$a,sha256:$h,source_revision:$e[0].packages[$n].source_revision,build:$b,origin:"candidate",version:.version,requirement:.requirement} + (if $b=="weld" then {prepared_release:$p} else {} end))}' > "$out/$name.entry.json"
}
import_released() {
  local name=$1
  [[ -n $released ]] || { echo "Supply original released archive/provenance for $name via --released" >&2; return 2; }
  python3 - "$released" "$expected" "$name" "$out/$name.entry.json" <<'PY'
import json,sys
from pathlib import Path
source,expect,name,output=sys.argv[1:];original=json.load(open(source)); e=json.load(open(expect))['packages'][name]
entry=original['packages'][name];assert entry['origin']=='released'
assert entry['sha256']==e['sha256'] and entry['source_revision']==e['source_revision']
for key in ['archive','prepared_release','released_lock','release_evidence']:
 if key in entry:entry[key]=str((Path(source).parent/entry[key]).resolve(strict=True))
Path(output).write_text(json.dumps({name:entry})+'\n')
PY
}
prepare_sdk() {
  local name origin bundle
  for name in "${keys[@]}"; do
    [[ $name == med_ex* ]] || continue
    origin=$(jq -er --arg n "$name" '.packages[$n].origin' "$expected")
    if [[ $origin == released ]]; then import_released "$name"; continue; fi
    if [[ -f "$out/$name.entry.json" ]]; then continue; fi
    if [[ $name == med_ex ]]; then
      "$sdk/build_support/prepare_qualification.sh" "$out/sdk-prepared"
      bundle=$(cd "$sdk/tools/maintainer"; mix weld path --manifest "$sdk/build_support/weld.exs" --artifact med_ex --kind bundle)
      cp -- "$bundle/package.tar" "$(archive "$name")"
      cp -- "$bundle/bundle.json" "$out/archives/med_ex.bundle.json"
      entry "$name" "$sdk" weld "$out/archives/med_ex.bundle.json"
    else
      (cd "$sdk/extensions/$name"; mix deps.get --check-locked; mix hex.build --output "$(archive "$name")")
      entry "$name" "$sdk" mix
    fi
  done
}
manifest() {
  local output=$1 scope=$2
  python3 - "$out" "$plan" "$expected" "$output" "$scope" <<'PY'
import json,sys
from pathlib import Path
out,plan,expected,target,scope=sys.argv[1:];out=Path(out);p=json.load(open(plan));e=json.load(open(expected))
keys=[n for n in p['expected_keys'] if scope!='sdk' or n.startswith('med_ex')]
sel=e['selection']
if scope=='sdk':
 assert keys in [['med_ex'],['med_ex_opus'],['med_ex_rtc'],['med_ex','med_ex_opus','med_ex_rtc']]
 sel={'repository':'med_ex','all':len(keys)==3,'package':None if len(keys)==3 else keys[0]}
entries={}
for name in keys:entries.update(json.load(open(out/(name+'.entry.json'))))
Path(target).write_text(json.dumps({'schema':'medfabric.detached_inputs.v3','registry':'candidate','selection':sel,'expected_keys':keys,'packages':entries},indent=2)+'\n')
if scope=='sdk':
 e.update(selection=sel,expected_keys=keys,packages={n:e['packages'][n] for n in keys})
 (out/'sdk-expectations.json').write_text(json.dumps(e,indent=2)+'\n')
PY
}
projects=()
if [[ -n $fabric ]]; then
  mapfile -t projects < <(python3 - "$plan" <<'PY'
import json,sys
p=json.load(open(sys.argv[1])); projects=[]
for name in p['selected_packages']:
 if name=='mf_exam':projects+=['core/domain','core/store','apps/exam']
 elif name in ['mf_handheld','mf_preview']:projects+=[p['packages'][name]['path']]
print('\n'.join(dict.fromkeys(projects)))
PY
)
fi
check_locks() {
  ((${#projects[@]})) || return 0
  [[ -f "$out/upstream-locks.sha256" && ! -L "$out/upstream-locks.sha256" ]]
  diff -u <(for p in "${projects[@]}"; do printf '%s/mix.lock\n' "$p"; done) <(sed -nE 's/^[[:xdigit:]]{64}  (.*)$/\1/p' "$out/upstream-locks.sha256")
  (cd "$fabric"; sha256sum --strict -c "$out/upstream-locks.sha256")
}
registry() {
  local callback=$1
  local locks=() p
  for p in "${projects[@]}"; do locks+=(--registry-lock "$fabric/$p/mix.lock"); done
  "$sdk/build_support/check_consumers.sh" --registry --registry-manifest "$out/sdk-inputs.json" \
    --registry-expectations "$out/sdk-expectations.json" "${locks[@]}" \
    --evidence "$out/registry-${callback#_}-$(date +%s)-$$" -- "$self" "$callback" "$out" "${common[@]}"
}
finish_manifest() {
  local attempt
  attempt=$(mktemp -d "$out/verification.XXXXXXXX")
  manifest "$attempt/candidate-inputs.json" selected
  elixir "$verifier" inputs "$matrix" "$attempt/candidate-inputs.json" "$expected" "$attempt/verified-inputs.json"
  mv -- "$attempt/candidate-inputs.json" "$out/candidate-inputs.json"
  mv -- "$attempt/verified-inputs.json" "$out/verified-inputs.json"
}
case "$mode" in
  verify-locks) check_locks ;;
  sync)
    prepare_sdk
    manifest "$out/sdk-inputs.json" sdk
    if ((${#projects[@]})); then registry _sync; else : > "$out/upstream-locks.sha256"; fi
    printf 'Review and commit genuine selected lock changes before build. Evidence: %s\n' "$out"
    ;;
  _sync)
    mkdir -p -- "$out/before-locks"
    : > "$out/upstream-locks.sha256"
    for project in "${projects[@]}"; do
      lock="$fabric/$project/mix.lock"; mkdir -p "$out/before-locks/$project"; cp -- "$lock" "$out/before-locks/$project/mix.lock"
      mapfile -t names < <(jq -r '.packages | keys[]' "$out/sdk-inputs.json")
      (cd "$fabric/$project"; mix deps.unlock "${names[@]}"; mix deps.get; mix deps.get --check-locked)
      elixir -r "$sdk/build_support/check_consumers.exs" -e '
        [before, after_path, manifest] = System.argv()
        before = MedEx.ConsumerCheck.locked_registry_packages!([before], [])
        actual = MedEx.ConsumerCheck.locked_registry_packages!([after_path], [])
        family = File.read!(manifest) |> JSON.decode!() |> Map.fetch!("packages")
        keep = fn entries -> Enum.reject(entries, fn {name, _, _, _} -> Map.has_key?(family, name) end) end
        unless keep.(before) == keep.(actual), do: raise("Unrelated lock entries changed")
        for {name, version, repo, digest} <- actual, Map.has_key?(family, name) do
          entry = family[name]
          unless version == entry["version"] and repo == "hexpm" and digest == entry["sha256"], do: raise("Candidate lock differs")
        end
      ' -- "$out/before-locks/$project/mix.lock" "$lock" "$out/sdk-inputs.json"
      (cd "$fabric"; sha256sum "$project/mix.lock") >> "$out/upstream-locks.sha256"
    done
    ;;
  build)
    prepare_sdk
    if ((${#fabric_keys[@]})); then
      check_locks
      manifest "$out/sdk-inputs.json" sdk
      registry _build
    else
      finish_manifest
    fi
    ;;
  _build)
    for name in "${keys[@]}"; do
      [[ $name == mf_* ]] || continue
      if [[ $(jq -er --arg n "$name" '.packages[$n].origin' "$expected") == released ]]; then import_released "$name"; continue; fi
      if [[ -f "$out/$name.entry.json" ]]; then continue; fi
      if [[ $name == mf_exam ]]; then
        "$fabric/build_support/prepare_qualification.sh" "$out/fabric-prepared"
        bundle=$(cat "$out/fabric-prepared/bundle-path")
        cp -- "$bundle/package.tar" "$(archive "$name")"; cp -- "$bundle/bundle.json" "$out/archives/mf_exam.bundle.json"
        entry "$name" "$fabric" weld "$out/archives/mf_exam.bundle.json"
      else
        path=$(jq -er --arg n "$name" '.packages[] | select(.name==$n) | .path' "$matrix")
        (cd "$fabric/$path"; mix deps.get --check-locked; mix hex.build --output "$(archive "$name")")
        entry "$name" "$fabric" mix
      fi
    done
    finish_manifest
    ;;
esac
