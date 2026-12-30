# SPDX-License-Identifier: MIT
"""Boot the factory slot0, tap Done, then sit on the home screen.

idleprobe.py OUTDIR BINARY IDLE_SECONDS [NAME=VALUE ...]

For comparing what the guest does in the same stretch of activity under
different settings (e.g. NANO7_I2C_RXLOG=18 to count accelerometer bytes):
the run.log times of the Done arrival and the idle stretch are in
monitor.log.
"""

from contextlib import redirect_stdout
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from latency import Flow, connect, launch_device


def main(out, binary, idle, *env_args):
    out = Path(out).resolve()
    binary = Path(binary).resolve()
    out.mkdir(parents=True)
    os.chdir(Path(__file__).resolve().parent)
    result = {"status": "error", "env": list(env_args), "metrics": {},
              "binary_md5": hashlib.md5(binary.read_bytes()).hexdigest()}
    launch = mon = None
    try:
        launch = launch_device(out, binary, env_args)
        mon = connect(out)
        with (out / "monitor.log").open("w") as log, redirect_stdout(log):
            flow = Flow(mon, out, result["metrics"])
            flow.wait("language", "language", 40)
            flow.wait("done", "page1", 120, lambda: flow.tap(200, 40, 0.2))
            print(json.dumps({"idle_start": time.monotonic()}), flush=True)
            mon.idle(float(idle))
            print(json.dumps({"idle_end": time.monotonic()}), flush=True)
            mon.save(out / "idle-end.png")
        result["status"] = "ok"
    except (OSError, EOFError, RuntimeError, subprocess.CalledProcessError) as error:
        result["error"] = str(error)
        print(error, file=sys.stderr)
    finally:
        if mon:
            mon.s.close()
        (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        if launch is not None:
            for command in (["./run-nrun.sh", "stop"], ["./vnc-tunnel.sh", "stop"],
                            ["./run-nrun.sh", "fetch", str(out)]):
                with (out / "cleanup.log").open("a") as log:
                    subprocess.run(command, stdout=log, stderr=log)
    return result["status"] != "ok"


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
