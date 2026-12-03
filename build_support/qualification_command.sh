#!/usr/bin/env bash
# The BEAM port owns stdin; EOF retires the entire Linux process family.
set -euo pipefail
script=$(cd "$(dirname "$0")" && pwd -P)
exec python3 "$script/qualification_process.py" "$@"
