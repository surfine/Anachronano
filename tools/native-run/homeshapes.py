# SPDX-License-Identifier: MIT
"""Per Home press: what the PMU, the OS key table and the event queue did.

homeshapes.py RUNDIR [RUNDIR...]

Reads the run.log of hometest.py runs made with NANO7_I2C_RXLOG=73 and
NANO7_GUEST_WATCH=89a54b4:18,8909098:4,89090d8:4,b432d20:40, and prints one
line per press:

  trial/result      from result.json
  status/levels     the PMU status (reg 3-4) and level (reg 5-8) bytes the
                    guest took, as +seconds after the press
  model_only        PMU reads between the press and the table update whose
                    byte the guest never took (the register pointer moved
                    without a delivery)
  table             the OS Home table states (+4) with their owner (+20)
  queue             the event queue's write/read index deltas, in bytes

The width of a queue step is the event size (40 bytes = one event). A press
that produced two events (kDwn and kUp) shows one step of 80; a press that
produced one shows 40.
"""

import json
import re
import struct
import sys
from pathlib import Path

PMU_BTN = re.compile(r"\[nano7-pmu\] t=([\d.]+) s button home (pressed|released)")
PMU_RD = re.compile(r"\[nano7-pmu\] t=([\d.]+) s pc=0x([0-9a-f]+) lr=\S+ R reg 0x([0-9a-f]+) -> 0x([0-9a-f]+)")
TOOK = re.compile(r"\[i2c\] t=([\d.]+) s \S+ slave 0x73 IICDS -> 0x([0-9a-f]+) \(guest took it")
SKIP = re.compile(r"resume after the NACKed byte")
OS_HOME = re.compile(r"\[nano7-watch\] t=([\d.]+) s 0x089a54b4: (.+)")
QUEUE = re.compile(r"\[nano7-watch\] t=([\d.]+) s 0x0b432d20: (.+)")


def analyse(run):
    result = json.loads((run / "result.json").read_text())
    trials = result.get("trials", [])
    log = (run / "run.log").read_text(errors="replace").splitlines()

    presses = []           # one dict per press
    pending = None         # PMU read whose delivery is still unknown
    table = []             # (t, state, owner) with changes only
    queue = []             # (t, (wA, rA, wB, rB)) with changes only
    prev_q = None

    for line in log:
        if m := PMU_BTN.search(line):
            if m[2] == "pressed":
                presses.append({"press": float(m[1]), "release": None,
                                "reads": [], "took": [], "model_only": [],
                                "levels": []})
            elif presses:
                presses[-1]["release"] = float(m[1])
            continue
        if m := OS_HOME.search(line):
            data = bytes.fromhex(m[2].replace("*", " "))
            if len(data) >= 24:
                item = (float(m[1]), int.from_bytes(data[4:8], "little"),
                        int.from_bytes(data[20:24], "little"))
                if not table or (table[-1][1], table[-1][2]) != item[1:]:
                    table.append(item)
            continue
        if m := QUEUE.search(line):
            words = struct.unpack("<16I", bytes.fromhex(m[2].replace("*", " ")))
            cur = (words[6], words[7], words[12], words[13])
            if prev_q is not None and cur != prev_q[0]:
                delta = tuple((a - b) & 0x3ff for a, b in zip(cur, prev_q[0]))
                queue.append((float(m[1]), delta))
            prev_q = (cur, float(m[1]))
            continue
        if m := PMU_RD.search(line):
            if pending and presses:
                presses[-1]["model_only"].append((pending[0], pending[1], pending[2]))
            pending = (float(m[1]), int(m[3], 16), int(m[4], 16))
            continue
        if m := TOOK.search(line):
            if pending and presses:
                presses[-1]["took"].append((float(m[1]), pending[1], int(m[2], 16)))
            pending = None
            continue
        if SKIP.search(line) and pending and presses:
            presses[-1]["model_only"].append((pending[0], pending[1], pending[2]))
            pending = None

    rows = []
    for i, p in enumerate(presses):
        trial = trials[i] if i < len(trials) else {}
        t0 = p["press"]
        end = t0 + 5
        states = [{"after_s": round(t - t0, 3), "state": s,
                   "owner": f"0x{o:08x}"}
                  for t, s, o in table if t0 - 0.1 <= t <= end]
        steps = [{"after_s": round(t - t0, 3), "delta": list(d)}
                 for t, d in queue if t0 - 0.1 <= t <= end]
        # PMU reads of the status (1-4) and level (5-8) registers, and the
        # bytes the guest took, in the press window
        status = [(round(t - t0, 3), reg, v) for t, reg, v in p["took"]
                  if 1 <= reg <= 4]
        levels = [(round(t - t0, 3), reg, v) for t, reg, v in p["took"]
                  if 5 <= reg <= 8]
        rows.append({
            "trial": trial.get("trial", i + 1),
            "result": trial.get("result", "?"),
            "end_screen": trial.get("end_screen"),
            "release_s": None if p["release"] is None else round(p["release"] - t0, 3),
            "status": status,
            "levels": levels,
            "model_only": [(round(t - t0, 3), reg, v) for t, reg, v in p["model_only"]],
            "table": states,
            "queue": steps,
        })
    return rows


def main(*runs):
    for run in map(Path, runs):
        for row in analyse(run):
            print(json.dumps({"run": run.name, **row}))


if __name__ == "__main__":
    main(*sys.argv[1:])
