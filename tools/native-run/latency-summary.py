#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Report medians from certified states in interleaved latency.sh runs."""

import argparse
import json
import math
from pathlib import Path
from statistics import median
import sys

METRICS = {
    "boot_home": ("state",),
    "done": ("first", "settle", "state"),
    "music": ("first", "settle", "frame", "state"),
    "dismiss": ("first", "settle", "state"),
    "home": ("first", "settle", "state"),
    "swipe_left": ("first", "settle", "state"),
    "swipe_right": ("first", "settle", "state"),
}


def read_runs(directories, expected_md5):
    runs = []
    complete = 0
    for path in directories:
        try:
            with (path / "result.json").open() as stream:
                row = json.load(stream)
            if row["binary_md5"] != expected_md5:
                raise ValueError(f"expected MD5 {expected_md5}, got {row['binary_md5']}")
            if row["status"] not in ("ok", "error") or not isinstance(row["metrics"], dict):
                raise ValueError("invalid run record")
            if not all(isinstance(metrics, dict) for metrics in row["metrics"].values()):
                raise ValueError("invalid metrics")
        except (OSError, ValueError, TypeError, KeyError) as error:
            print(f"{path}: {error}", file=sys.stderr)
            continue
        if row["status"] == "ok":
            complete += 1
        else:
            print(f"{path}: {row.get('error', 'incomplete run')}", file=sys.stderr)
        runs.append(row["metrics"])
    return runs, complete


def observations(runs, action, metric):
    values = []
    for run in runs:
        value = run.get(action, {}).get(metric)
        if type(value) in (int, float) and math.isfinite(value) and value >= 0:
            values.append(value)
    return values


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, nargs="+", type=Path)
    parser.add_argument("--head", required=True, nargs="+", type=Path)
    parser.add_argument("--base-md5", required=True)
    parser.add_argument("--head-md5", required=True)
    args = parser.parse_args()
    directories = args.base + args.head
    if len({path.resolve() for path in directories}) != len(directories):
        parser.error("each run directory may be used only once")
    base, base_complete = read_runs(args.base, args.base_md5)
    head, head_complete = read_runs(args.head, args.head_md5)
    print(f"Complete runs: base {base_complete}/{len(args.base)}, "
          f"head {head_complete}/{len(args.head)}")
    print("\n| Action | Metric | Base median (s) | n | Head median (s) | n |")
    print("|---|---|---:|---:|---:|---:|")
    enough = True
    for action, metrics in METRICS.items():
        for metric in metrics:
            a = observations(base, action, metric)
            b = observations(head, action, metric)
            enough &= min(len(a), len(b)) >= 5
            base_value = f"{median(a):.3f}" if len(a) >= 5 else "—"
            head_value = f"{median(b):.3f}" if len(b) >= 5 else "—"
            print(f"| {action} | {metric} | {base_value} | {len(a)} | {head_value} | {len(b)} |")
    return not enough


if __name__ == "__main__":
    sys.exit(main())
