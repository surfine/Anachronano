#!/bin/sh
# SPDX-License-Identifier: MIT
# dis.sh ADDR [LINES] [thumb|arm] -- linear disassembly of the RetailOS image
# (RAM address; uses the dumps made by the spike in /tmp/n31/spike).
a=$(printf '%x' $(($1))); n=${2:-40}; f=/tmp/n31/spike/${3:-thumb}.dis
grep -n -m1 "^ *$a:" "$f" | cut -d: -f1 | { read l; [ -n "$l" ] && sed -n "${l},$((l+n-1))p" "$f" || echo "not found (try aligned addr / other mode)"; }
