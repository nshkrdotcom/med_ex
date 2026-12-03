#!/usr/bin/env bash
set -euo pipefail
umask 077
tool=$(cd "$(dirname "$0")" && pwd -P)
if [[ ${1:-} == release ]]; then
  command -v python3 >/dev/null || {
    echo 'Python 3 is required for release preflight; provision python3.' >&2
    exit 2
  }
  original=("$@")
  shift
  host=(--repo med_ex --root "$(dirname "$tool")")
  declare -A seen=()
  preflight=false
  selected_package=
  selected_all=false
  evidence=
  artifacts=
  expectations=
  released=
  while (($#)); do
    flag=$1
    [[ -z ${seen[$flag]+set} ]] || { echo "Duplicate release option: $flag" >&2; exit 2; }
    seen[$flag]=1
    case "$flag" in
      --help|-h)
        printf '%s\n' 'Usage: qualify_ecosystem.sh release (--package NAME | --all) --evidence NEW_DIR [--preflight] [--turnserver ABSOLUTE] [--enospc-root ROOT]' \
          'Optional artifact proof: --artifacts MANIFEST --expectations EXPECTATIONS' \
          'Original released inputs: --released MANIFEST --expectations EXPECTATIONS' \
          'SDK --all selects the three SDK packages. See guides/releasing.md.'
        exit 0 ;;
      --preflight) preflight=true; shift ;;
      --all) selected_all=true; host+=("$flag"); shift ;;
      --package|--evidence|--turnserver|--enospc-root|--gate)
        (($# >= 2)) && [[ $2 != --* && -n $2 ]] || { echo "Missing value for $flag" >&2; exit 2; }
        case "$flag" in
          --package) selected_package=$2 ;;
          --evidence) evidence=$2 ;;
        esac
        [[ $flag == --gate ]] || host+=("$flag" "$2"); shift 2 ;;
      --artifacts|--expectations|--released)
        (($# >= 2)) && [[ $2 == /* && -f $2 && ! -L $2 ]] || {
          echo "$flag requires an absolute regular file" >&2; exit 2;
        }
        case "$flag" in
          --artifacts) artifacts=$2 ;;
          --expectations) expectations=$2 ;;
          --released) released=$2 ;;
        esac
        shift 2 ;;
      *) echo "Unknown release option: $flag" >&2; exit 2 ;;
    esac
  done
  if { $selected_all && [[ -n $selected_package ]]; } || { ! $selected_all && [[ -z $selected_package ]]; }; then
    echo 'Select exactly one of --package and --all' >&2; exit 2
  fi
  [[ -n $evidence ]] || { echo '--evidence is required' >&2; exit 2; }
  [[ -z $artifacts && -z $released || -n $expectations ]] || {
    echo '--artifacts and --released require independent --expectations' >&2; exit 2;
  }
  [[ -z $artifacts || -z $released ]] || { echo 'Use --artifacts or --released, not both' >&2; exit 2; }
  if [[ ${MEDEX_ECOSYSTEM_LOCKED:-} != "$evidence" ]]; then
    python3 "$tool/host_inputs.py" preflight "${host[@]}"
  fi
  $preflight && exit 0
  exec elixir "$tool/qualify_ecosystem.exs" "${original[@]}"
fi
exec elixir "$tool/qualify_ecosystem.exs" "$@"
