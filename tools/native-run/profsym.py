#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""profsym.py STATS BINARY -- symbolize the pc-sample section of nrun.stats.

The engine prints the host pc samples in 256-byte buckets ("host 0x00601a00
43"); this groups buckets wholly inside one symbol's range. A bucket straddling
a symbol boundary is kept separate because its sample PCs are unknown.  Only the
60 largest buckets are in the file, so the grouped total can be below the
number of host samples in the header line.
"""
import bisect, re, subprocess, sys

stats, binary = sys.argv[1], sys.argv[2]
syms = []
for line in subprocess.run(['nm', '-n', binary], check=True, capture_output=True, text=True).stdout.splitlines():
    m = re.match(r'([0-9a-f]+) ([tT]) (\S+)', line)
    if m:
        syms.append((int(m.group(1), 16), m.group(3)))
syms.sort()
if not syms:
    sys.exit(f'no text symbols in {binary}')
commands = subprocess.check_output(['otool', '-l', binary], text=True)
text_range = re.search(r'sectname __text\s+segname __TEXT\s+addr (0x[0-9a-f]+)\s+size (0x[0-9a-f]+)', commands)
if not text_range:
    sys.exit(f'no __TEXT,__text section in {binary}')
text_start, text_size = (int(value, 16) for value in text_range.groups())
addrs = [a for a, _ in syms]

def name(pc):
    end = pc + 255
    if not text_start <= pc <= end < text_start + text_size:
        return '(outside __text or crossing its boundary)'
    i = bisect.bisect_right(addrs, pc) - 1
    if i < 0:
        return '(no matching text symbol)'
    j = bisect.bisect_right(addrs, end) - 1
    if i != j:
        return f'0x{pc:08x}..+0xff (multiple symbols)'
    return syms[i][1]

head = None
host, stubs = [], []
for line in open(stats, errors='replace'):
    m = re.match(r'pc samples .*guest (\d+) \(IRAM (\d+)\), stubs (\d+), '
                 r'host code on the CPU thread (\d+) \(\+(\d+) halted\)'
                 r'(?:, other threads (\d+))?', line)
    if m:
        head = tuple(int(x or 0) for x in m.groups())
    m = re.match(r'\s+host 0x([0-9a-f]+)\s+(\d+)', line)
    if m:
        host.append((int(m.group(1), 16), int(m.group(2))))
    m = re.match(r'\s+blob \+0x([0-9a-f]+)\s+(\d+)', line)
    if m:
        stubs.append((int(m.group(1), 16), int(m.group(2))))

if not head:
    sys.exit('no pc samples in ' + stats)
guest, iram, stub, hostn, halted, other_threads = head
total = guest + stub + hostn + halted + other_threads
if not total:
    sys.exit('no recorded samples in ' + stats)
print('samples: %d  guest %d (%.0f%%) incl. %d IRAM  stubs %d (%.0f%%)  host %d (%.0f%%)  halted %d (%.0f%%)  other threads %d' % (
    total, guest, 100.0 * guest / total, iram, stub, 100.0 * stub / total,
    hostn, 100.0 * hostn / total, halted, 100.0 * halted / total, other_threads))
print('stubs: blob+0xec %d of %d; other blob words %s' % (
    dict(stubs).get(0xec, 0), stub, ', '.join('+0x%x %d' % s for s in stubs if s[0] != 0xec)))
by = {}
for pc, n in host:
    symbol = name(pc)
    by[symbol] = by.get(symbol, 0) + n
shown = sum(by.values())
print('host buckets listed: %d of %d (%.0f%% of host samples)' % (shown, hostn, 100.0 * shown / hostn if hostn else 0))
for k, v in sorted(by.items(), key=lambda kv: -kv[1])[:45]:
    print('  %5.1f%%  %4d  %s' % (100.0 * v / total, v, k))
