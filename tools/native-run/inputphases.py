#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Summarize Done and idle PMU phases from instrumented idleprobe.py output."""

import argparse
from collections import defaultdict
import json
from pathlib import Path
import re
from statistics import median

NANOSECONDS = 1_000_000_000
UPDATE = re.compile(r"([\d.]+) update px=\d+ bbox=(\d+),(\d+)-(\d+),(\d+) "
                    r"centre=(\d+),(\d+),(\d+)")


def read_log(path):
    shift = down = None
    i2c, counters = [], []
    for line in path.read_text(errors="replace").splitlines():
        if match := re.search(r"device timers shifted (-?[\d.]+) s", line):
            shift = float(match[1])
        if match := re.search(r"\[nano7-touch\] t=([\d.]+) s down at \(199, 39\)", line):
            if down is None:
                down = float(match[1])
        if line.startswith("[i2c-phase] "):
            row = dict(field.split("=", 1) for field in line.split()[1:])
            row.pop("bus")
            row["slave"] = int(row["slave"], 16)
            row["reg"] = int(row["reg"], 16)
            i2c.append({name: int(value) for name, value in row.items()})
        if line.startswith("[nrun-phase] "):
            counters.append({name: int(value) for name, value in
                             (field.split("=", 1) for field in line.split()[1:])})
    if shift is None or down is None:
        raise ValueError("missing restored clock shift or Done touch")
    return round((down - shift) * NANOSECONDS), i2c, counters


def register_reads(records, start, end):
    """Only a one-byte register-select TX immediately followed by 1-byte RX."""
    records = [r for r in records if r["slave"] == 0x73 and
               start <= r["start"] <= r["end"] <= end]
    for tx, rx in zip(records, records[1:]):
        if tx["rx"] or tx["tx_bytes"] != 1 or not rx["rx"] or rx["rx_bytes"] != 1:
            continue
        gap = rx["start"] - tx["end"]
        if gap >= 0:
            timer = tx["timer_ns"] + rx["timer_ns"]
            total = rx["end"] - tx["start"]
            yield {"reg": tx["reg"], "total_ms": total / 1e6,
                   "other_ms": (total - gap - timer) / 1e6,
                   "gap_ms": gap / 1e6, "timer_ms": timer / 1e6,
                   "byte_done": tx["done"] + rx["done"],
                   "i2c_irq_edges": tx["irqs"] + rx["irqs"]}


def phase(start, end, records, counters):
    reads = list(register_reads(records, start, end))
    by_register = defaultdict(list)
    for read in reads:
        by_register[read["reg"]].append(read["total_ms"])
    selected = [r for r in counters if start <= r["guest_ns"] <= end]
    if len(selected) < 2:
        raise ValueError("fewer than two vCPU checkpoints within the phase")
    first, last = selected[0], selected[-1]
    diff = {k: last[k] - first[k] for k in last}
    elapsed = diff.pop("wall_ns") / NANOSECONDS
    diff.pop("guest_ns")
    sample_names = ("guest", "host", "halted", "stubs")
    samples = sum(diff[name] for name in sample_names)
    return {
        "wall_s": round(elapsed, 3),
        "register_reads": len(reads),
        "i2c": {key: round(median(r[key] for r in reads), 3)
                for key in reads[0] if key != "reg"} if reads else None,
        "i2c_sum_ms": {key: round(sum(r[key] for r in reads), 3)
                       for key in ("total_ms", "other_ms", "gap_ms", "timer_ms")},
        "by_register": {f"0x{reg:02x}": {"count": len(timings),
                                         "median_ms": round(median(timings), 3),
                                         "sum_ms": round(sum(timings), 3)}
                        for reg, timings in sorted(by_register.items())},
        "events": {key: diff[key] for key in ("exec", "irq", "mmio_signal", "direct")},
        "vcpu_samples": samples,
        "iram_native_samples": diff["iram"],
        "vcpu_percent": {name: round(100 * diff[name] / samples, 1)
                         for name in sample_names} if samples else None,
        "direct_s_estimate": round(diff["direct_sample_ns"] *
                                   diff["direct"] / diff["direct_sample_n"] /
                                   NANOSECONDS, 3) if diff["direct_sample_n"] else None,
    }


def after_spinner(path):
    """Wall time from the final spinner rectangle to the first home frame."""
    spinner = home = None
    for line in path.read_text().splitlines():
        if line.startswith('{"action": "done"'):
            break
        if not (update := UPDATE.fullmatch(line)):
            continue
        t = float(update[1])
        left, top, right, bottom, *centre = map(int, update.groups()[1:])
        if left >= 80 and top >= 185 and right <= 160 and bottom <= 245:
            spinner = t
            home = None
        elif centre != [59, 59, 59]:
            home = None
        elif spinner is not None and home is None:
            home = t
    return home - spinner if home is not None and spinner is not None and home > spinner else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runs", nargs="+", type=Path)
    parser.add_argument("--idle-seconds", default=30, type=float)
    args = parser.parse_args()
    for run in args.runs:
        result = json.loads((run / "result.json").read_text())
        if result["status"] != "ok":
            raise ValueError(f"{run}: {result.get('error', result['status'])}")
        down, i2c, counters = read_log(run / "run.log")
        done_seconds = result["metrics"]["done"]["state"]
        # Host interval begins about 50 ms before the pointer-down packet.
        # Checkpoints well inside the two phases avoid crossing that edge.
        home = down + round((done_seconds - 0.05) * NANOSECONDS)
        idle_start = home + 4 * NANOSECONDS
        idle_end = idle_start + round(args.idle_seconds * NANOSECONDS)
        out = {"run": run.name, "done_seconds": done_seconds,
               "done": phase(down, home, i2c, counters),
               "idle": phase(idle_start, idle_end, i2c, counters)}
        quiet_gap = after_spinner(run / "monitor.log")
        if quiet_gap is not None:
            out["after_spinner_s"] = round(quiet_gap, 3)
            spinner = home - round(quiet_gap * NANOSECONDS)
            if sum(spinner <= record["guest_ns"] <= home for record in counters) >= 2:
                out["after_spinner"] = phase(spinner, home, i2c, counters)
        print(json.dumps(out))


if __name__ == "__main__":
    main()
