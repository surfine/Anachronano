#!/bin/bash
# SPDX-License-Identifier: MIT
# difftest.sh [REV] -- check that the faster blitter (nano7_disp.c) and
# texture fetch and lazy texture loading (nano7_mbxr.c) give bit-identical output to the versions at
# git REV (default 8167446, before the speedups), on random registers,
# triangles and textures.  Exits non-zero on any mismatch.
# DEV=FILE: also build the blitter's test for the touch 4, whose loops in
# assembly this Mac does not run; there: FILE 15000 (a minute or two).
set -e
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
rev=${1:-8167446}; d=src/coldboot-machine-20261201
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/old"
for f in nano7_disp.c nano7_mbxr.c; do git -C "$repo" show "$rev:$d/$f" > "$t/old/$f"; done
python3 "$here/gen.py" "$t/old" "$repo/$d" "$t"
python3 "$here/texgen.py" "$t/old/nano7_mbxr.c" "$repo/$d/nano7_mbxr.c" "$t/tex.c"
# armv7 has no fused multiply-add, so neither may the host build
for x in blit mbx tex; do
    { cc -O2 -ffp-contract=off -w "$t/$x.c" -o "$t/$x" -lm && "$t/$x" > "$t/$x.out" && touch "$t/$x.ok"; } &
done
wait
for x in blit mbx tex; do printf '%s: ' "$x"; cat "$t/$x.out"; done
[ -e "$t/blit.ok" ] && [ -e "$t/mbx.ok" ] && [ -e "$t/tex.ok" ]
[ -z "$DEV" ] || { "$repo/build/touch4-cross/tc/armv7-ios-gcc" -O2 -w -std=gnu99 -ffp-contract=off "-DMEM=(1u<<20)" -Wl,-no_pie -Wl,-flat_namespace -Wl,-undefined,dynamic_lookup "$t/blit.c" -o "$DEV" && ldid -S "$DEV"; }
