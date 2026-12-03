#!/usr/bin/env bash
# Installed-artifact S9 proof; invoked inside the verified candidate registry.
set -euo pipefail
umask 077
sdk=$(cd "$(dirname "$0")/.." && pwd -P)
fabric=$(realpath -m -- "$sdk/../med_fabric")
[[ $# == 2 ]] || { echo 'Usage: qualification/check_installed.sh NEW_EVIDENCE SELECTED_ARCHIVE_MANIFEST' >&2; exit 2; }
out=$(realpath -m -- "$1")
manifest=$(realpath -e -- "$2")
case "$out/" in "$sdk/"*|"$fabric/"*) echo 'Use a fresh external consumer directory.' >&2; exit 2;; esac
[[ ! -e "$out" && ! -L "$out" ]]
mkdir -m 0700 -- "$out" "$out/consumer"
# The runnable example is copied as the actual external project; it declares
# only med_ex through Hex and contains no source-tree dependency selection.
cp -R "$sdk/examples/standalone_owner/." "$out/consumer/"
[[ ! -e "$out/consumer/deps" && ! -e "$out/consumer/_build" && ! -e "$out/consumer/mix.lock" ]]
unset MIX_EXS MIX_TARGET MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE
export MIX_ENV=test
cd "$out/consumer"
printf '+ mix deps.get\n'
mix deps.get
printf '+ mix deps.get --check-locked\n'
mix deps.get --check-locked
python3 - "$manifest" "$out/consumer" <<'PY'
from pathlib import Path,PurePosixPath
import hashlib,io,json,stat,sys,tarfile
manifest,consumer=map(Path,sys.argv[1:]);source=json.loads(manifest.read_text())['packages']['med_ex']
archive=Path(source['archive'])
if not archive.is_absolute(): archive=manifest.parent/archive
assert hashlib.sha256(archive.read_bytes()).hexdigest()==source['sha256']
with tarfile.open(archive,'r:') as outer:
 inner=outer.extractfile('contents.tar.gz').read()
with tarfile.open(fileobj=io.BytesIO(inner),mode='r:gz') as payload:
 names=set()
 for member in payload.getmembers():
  path=PurePosixPath(member.name)
  assert not path.is_absolute() and '..' not in path.parts and member.name not in names
  names.add(member.name)
  if member.isdir(): continue
  assert member.isfile(), 'nonregular package entry'
  installed=consumer/'deps/med_ex'/member.name
  assert installed.is_file() and not installed.is_symlink(), member.name
  assert installed.read_bytes()==payload.extractfile(member).read(), member.name
  assert bool(installed.stat().st_mode & stat.S_IXUSR)==bool(member.mode & stat.S_IXUSR),member.name
assert any(n.startswith('examples/standalone_owner/') for n in names),'standalone example missing from artifact'
shipped=consumer/'deps/med_ex/examples/standalone_owner'
def example_files(root):
 result={}
 for path in root.rglob('*'):
  relative=path.relative_to(root)
  if any(part in ('deps','_build') for part in relative.parts) or relative==Path('mix.lock'):continue
  assert not path.is_symlink(),relative
  if path.is_file():result[relative]=(path.read_bytes(),bool(path.stat().st_mode & stat.S_IXUSR))
 return result
copied,packaged=example_files(consumer),example_files(shipped)
assert copied and copied==packaged,'external example inventory/content/mode differs from shipped artifact'
print('Exact installed archive and shipped example bytes verified')
PY
printf '+ mix compile --warnings-as-errors\n'
mix compile --warnings-as-errors
printf '+ mix run --no-start qualification closure assertions\n'
mix run --no-start -e '
  case Application.load(:med_ex) do
    :ok -> :ok
    {:error, {:already_loaded, :med_ex}} -> :ok
    other -> raise("cannot load installed SDK: #{inspect(other)}")
  end
  if MedEx.Contract.api_revision() != 3, do: raise("wrong API revision")
  segment_keys = ~w(fence chunk record_offset payload_offset byte_size sha256
                    first_sample end_sample first_sequence next_sequence
                    descriptor_ref config_epoch)a
  unless Enum.sort(Map.keys(Map.from_struct(MedEx.SegmentRef.__struct__()))) ==
           Enum.sort(segment_keys), do: raise("wrong revision-4 SegmentRef shape")
  unless MedEx.StreamIndex.__struct__().schema_version == 4,
    do: raise("wrong physical storage index revision")
  deps = Mix.Project.deps_paths()
  unless Map.keys(deps) == [:med_ex], do: raise("SDK example dependency closure is not standalone")
  path = Path.expand(deps.med_ex)
  unless String.starts_with?(path, Path.expand("deps") <> "/"), do: raise("source path dependency")
  for module <- Application.spec(:med_ex, :modules) do
    source = module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string() |> Path.expand()
    unless String.starts_with?(source, path <> "/"), do: raise("module compiled outside installed artifact")
  end
  runtime = Application.spec(:med_ex, :applications)
  unless Enum.sort(runtime) == Enum.sort([:kernel, :stdlib, :elixir, :logger, :crypto]), do: raise("unexpected runtime dependency")
'
printf '+ mix test --warnings-as-errors\n'
mix test --warnings-as-errors
printf '+ mix run capture.exs -- NEW_OUTPUT_ROOT\n'
mix run capture.exs -- "$out/output"
cp -- mix.lock "$out/installed-mix.lock"
cp -- fixtures/source.pcm "$out/recorded-software-source.pcm"
(cd fixtures && sha256sum -c SHA256SUMS)
python3 "$sdk/qualification/verify_outputs.py" "$out/output" --source "$out/recorded-software-source.pcm"
