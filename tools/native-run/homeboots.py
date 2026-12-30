# SPDX-License-Identifier: MIT
"""Home presses grouped by boot: is a timed-out Home a property of the boot?

homeboots.py OUTDIR BINARY BOOTS [PRESSES]

Runs hometest.py BOOTS times from a fresh factory slot0, alternating two arms:
"control" with both probes off, and "probe" with NANO7_I2C_RXLOG=73 and the
OS Home table and the event queue watched (NANO7_GUEST_WATCH, read-only). Each
boot is one group: its first Home press is compared first, then the later
presses of the same boot (PRESSES per boot, default 4). A boot whose launch or
VNC connection fails is left in place as a failed directory and run again (at
most twice). Prints one JSON line per boot; bootsummary.py reads the results.
"""

import json
from pathlib import Path
import subprocess
import sys

PROBE = ["NANO7_I2C_RXLOG=73",
         "NANO7_GUEST_WATCH=89a54b4:18,8909098:4,89090d8:4,b432d20:40"]


def main(out, binary, boots, presses="4"):
    boots = int(boots)
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    done = 0
    for i in range(1, boots + 1):
        arm = "control" if i % 2 else "probe"
        for attempt in range(3):
            name = f"{arm}-{i:02d}" + ("" if attempt == 0 else f"-retry{attempt}")
            run = out / name
            env = PROBE if arm == "probe" else []
            code = subprocess.call([sys.executable, "hometest.py", str(run), binary,
                                    ",".join(["0.3"] * int(presses)), *env])
            try:
                result = json.loads((run / "result.json").read_text())
            except (OSError, ValueError):
                result = {"status": "error", "error": "no result.json"}
            print(json.dumps({"boot": i, "arm": arm, "dir": run.name, "attempt": attempt,
                              "status": result["status"], "error": result.get("error"),
                              "trials": [(t["result"], t.get("end_screen"))
                                         for t in result.get("trials", [])]}),
                  flush=True)
            # a boot that produced no trial never started (launch, VNC);
            # one that stopped part-way is kept as it is
            if result["status"] == "ok" or result.get("trials"):
                break
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
