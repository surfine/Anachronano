# SPDX-License-Identifier: MIT
"""Line up each Home press in a run.log: PMU edges, the status and level
bytes the guest actually took over I2C, and the trial result.

homeinput.py RUNDIR   (a hometest.py or latency.py output directory)

Needs NANO7_I2C_RXLOG=73 in the run: a "[i2c] ... guest took it" line is the
byte the guest read from IICDS; it belongs to the last "[nano7-pmu] ... R reg"
line before it. A PMU read with no "guest took it" after it (before the next
PMU read) was clocked by the model but never handed to the guest.
The optional watch at 0x089a54b4 adds the OS Home button state and owner.
"""

import json
import re
import sys
from pathlib import Path

PMU_BTN = re.compile(r"\[nano7-pmu\] t=([\d.]+) s button home (pressed|released)")
PMU_RD = re.compile(r"\[nano7-pmu\] t=([\d.]+) s pc=0x([0-9a-f]+) lr=\S+ R reg 0x([0-9a-f]+) -> 0x([0-9a-f]+)")
TOOK = re.compile(r"\[i2c\] t=([\d.]+) s \S+ slave 0x73 IICDS -> 0x([0-9a-f]+) \(guest took it, pc=0x([0-9a-f]+)\)")
SKIP = re.compile(r"\[i2c\] t=([\d.]+) s \S+ slave 0x73 resume after the NACKed byte")
OS_HOME = re.compile(r"\[nano7-watch\] t=([\d.]+) s 0x089a54b4: (.+)")


def events(log):
    pending = None          # last PMU read not yet matched to a delivery
    for line in log.read_text(errors="replace").splitlines():
        if m := PMU_BTN.search(line):
            yield {"t": float(m[1]), "kind": m[2]}
        elif m := OS_HOME.search(line):
            data = bytes.fromhex(m[2].replace("*", " "))
            if len(data) >= 24:
                yield {"t": float(m[1]), "kind": "os-home",
                       "state": int.from_bytes(data[4:8], "little"),
                       "owner": int.from_bytes(data[20:24], "little")}
        elif m := PMU_RD.search(line):
            if pending:
                yield {**pending, "kind": "model-only"}
            pending = {"t": float(m[1]), "reg": int(m[3], 16),
                       "value": int(m[4], 16), "pc": m[2]}
        elif m := TOOK.search(line):
            if pending:
                yield {**pending, "kind": "took", "took_t": float(m[1]),
                       "took_value": int(m[2], 16)}
                pending = None
            else:
                yield {"t": float(m[1]), "kind": "took-untraced",
                       "took_value": int(m[2], 16)}
        elif SKIP.search(line):
            if pending:
                yield {**pending, "kind": "model-only"}
                pending = None


def main(rundir):
    rundir = Path(rundir)
    result = json.loads((rundir / "result.json").read_text())
    trials = result.get("trials", [])
    presses = []
    # A model-only read is emitted when the following read proves that the
    # guest did not take it. Place it at its original time across presses.
    ordered = sorted(events(rundir / "run.log"), key=lambda e: e.get("took_t", e["t"]))
    for e in ordered:
        if e["kind"] == "pressed":
            presses.append({"press": e["t"], "release": None, "status": None,
                            "levels": [], "status_reads": [], "os_home": []})
        elif not presses:
            continue
        elif e["kind"] == "os-home":
            os_home = presses[-1]["os_home"]
            state = (e["state"], e["owner"])
            if not os_home or (os_home[-1]["state"], os_home[-1]["owner"]) != state:
                os_home.append(e)
        elif e["kind"] == "released" and presses[-1]["release"] is None:
            presses[-1]["release"] = e["t"]
        elif e.get("reg") == 3:
            p = presses[-1]
            if len(p["status_reads"]) < 8:
                p["status_reads"].append(e)
            if p["status"] is None and e["kind"] == "took" and e["took_value"] & 1:
                p["status"] = e["took_t"]
        elif e.get("reg") == 7 and len(presses[-1]["levels"]) < 4:
            presses[-1]["levels"].append(e)
    rows = []
    for i, p in enumerate(presses):
        trial = trials[i] if i < len(trials) else {}
        took = [lv for lv in p["levels"] if lv["kind"] == "took"]
        first = took[0] if took else None
        rows.append({
            "trial": trial.get("trial", i + 1),
            "hold_s": trial.get("hold"),
            "result": trial.get("result", "?"),
            "press_t": p["press"],
            "status_after_s": None if p["status"] is None else round(p["status"] - p["press"], 3),
            "release_after_s": None if p["release"] is None else round(p["release"] - p["press"], 3),
            "first_level_after_s": None if first is None else round(first["took_t"] - p["press"], 3),
            "first_level_taken": None if first is None else
                ("pressed" if not first["took_value"] & 0x10 else "released"),
            "model_only_level_reads": [
                f"{lv['t'] - p['press']:+.3f}s 0x{lv['value']:02x} pc {lv['pc']}"
                for lv in p["levels"] if lv["kind"] == "model-only"],
            "status_reads": [
                {"after_s": round(e.get("took_t", e["t"]) - p["press"], 3),
                 "value": e.get("took_value", e["value"]), "kind": e["kind"]}
                for e in p["status_reads"]],
            "guest_levels": [
                {"after_s": round(lv["took_t"] - p["press"], 3),
                 "pressed": not (lv["took_value"] & 0x10)} for lv in took],
            "os_home": [
                {"after_s": round(e["t"] - p["press"], 3),
                 "state": e["state"], "owner": f"0x{e['owner']:08x}"}
                for e in p["os_home"]],
        })
    for r in rows:
        print(json.dumps(r))
    return rows


if __name__ == "__main__":
    main(sys.argv[1])
