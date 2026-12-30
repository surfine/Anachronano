#!/bin/bash
# SPDX-License-Identifier: MIT
# latency.sh OUTDIR [BINARY] [NAME=VALUE ...]
# Start from the verified factory slot0, then measure the first-use flow.
# OUTDIR must be new. BINARY defaults to build/touch4-cross/qemu-system-arm-nrun.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
shift
binary=${1:-"$here/../../build/touch4-cross/qemu-system-arm-nrun"}
if [ "$#" -gt 0 ]; then shift; fi
python3 -c 'from PIL import Image'
exec python3 "$here/latency.py" "$out" "$binary" "$@"
