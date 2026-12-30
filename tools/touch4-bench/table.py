#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""table.py DIR TAG [TAG]: the steps of a round (bench.sh round): milliseconds
until the first new picture, new pictures per second, the longest stop between
two of them. "<" below 30 a second, "*" a stop of more than 250 ms. A step with
less than four pictures has no rate worth the name."""
import os
import re
import sys

ROW = re.compile(r'(\S*)\s+\S+\s+\| os.*\| new\s+(\d+) in\s+(-?\d+)-\s*\d+ '
                 r'fps\s*([\d.]+) p95\s+\d+ gap\s+(\d+)')


def steps(folder, tag):
    out = []
    for part in 'ABCDEF':
        path = os.path.join(folder, '%s-%s.txt' % (tag, part))
        if not os.path.exists(path):
            continue
        for line in open(path, errors='replace'):
            m = ROW.match(line)
            if m and m[1]:
                out.append((part, m[1]) + tuple(float(x) for x in m.groups()[1:]))
    return out


def cell(s):
    _, _, n, first, fps, gap = s
    mark = ('<' if fps < 30 and n > 3 else ' ') + ('*' if gap > 250 else ' ')
    return '%5d %5s %5d %s' % (first, '%.0f' % fps if n > 3 else '-', gap, mark)


def main():
    folder, tags = sys.argv[1], sys.argv[2:]
    runs = [steps(folder, t) for t in tags]
    if not runs or not runs[0]:
        sys.exit('no results')
    print('%-18s' % '' + '   '.join('%-20s' % t[:20] for t in tags))
    print('%-18s' % '' + '   '.join('first   fps  stop   ' for _ in tags))
    for i, s in enumerate(runs[0]):
        row = [cell(r[i]) if i < len(r) and r[i][:2] == s[:2] else '' for r in runs]
        print('%s %-16s' % s[:2] + '   '.join('%-20s' % c for c in row))
    for t, r in zip(tags, runs):
        k = [s for s in r if s[2] > 3]
        print('%s: %d of %d steps at 30 a second or more'
              % (t, sum(s[4] >= 30 for s in k), len(k)))


main()
