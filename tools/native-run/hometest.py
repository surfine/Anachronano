# SPDX-License-Identifier: MIT
"""Home from a confirmed Music screen, one press at a time.

hometest.py OUTDIR BINARY HOLDS [NAME=VALUE ...]

Boots the factory slot0 like latency.py, opens Music, dismisses the first-use
prompt and confirms the Music content screen. Then, for each hold time in
HOLDS (seconds, comma separated, e.g. 0.3,0.3,2.5), it presses Home once and
waits up to 45 s for the home screen. A trial starts only from a confirmed
Music screen: after a success it reopens Music first, after a timeout it
checks that the screen is still Music. Holds of 1 s or more are marked
"diagnostic"; the formal press is the 0.3 s one latency.py uses.

monitor.log has one JSON line per trial with the host times of key down and
key up, so the device's run.log ([nano7-pmu] / [i2c] lines) can be read
trial by trial. NRUN_WATCHDOG sets the device watchdog (default 420 s).
"""

from contextlib import redirect_stdout
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from latency import SCREENS, Flow, connect, launch_device, matches

HOME_TIMEOUT = 45
# F6 cycles the guest clock 1x -> 2x -> 4x (nano7_ui.c): guest-time timers
# then fire sooner in wall time. NRUN_SPEED=2 or 4 presses it after connecting.
F6 = 0xffc3
# The home screen after leaving an app differs from the Done-path capture by
# a few levels along the icon edges (on the Photos icon, (64, 306), by 16), so
# latency.py's "page1" misses it. Use the points that hold on both.
SCREENS["home"] = [pt for pt in SCREENS["page1"] if pt[:2] != (64, 306)]
# The OS's own "Low Battery" alert (black background, yellow warning sign)
SCREENS["low_battery"] = [(20, 100, 0, 0, 0), (72, 232, 252, 196, 75),
                          (50, 340, 255, 255, 255)]


def screen_name(pixel):
    """the known screen the display shows, or "other" """
    for name in ("music", "low_battery", "home", "prompt"):
        if matches(pixel, name):
            return name
    return "other"


class HomeFlow(Flow):
    def __init__(self, monitor, out, metrics, holds, speed=1):
        super().__init__(monitor, out, metrics)
        self.holds = holds
        self.speed = speed
        self.trials = []

    def fast_forward(self):
        """set the guest clock to `speed` by pressing F6 (1x/2x/4x)"""
        for _ in range(0 if self.speed == 1 else (1 if self.speed == 2 else 2)):
            self.monitor.key(F6, True)
            self.monitor.idle(0.05)
            self.monitor.key(F6, False)
            self.monitor.idle(0.3)

    def press(self, hold, record):
        m = self.monitor
        record["key_down"] = round(time.monotonic(), 3)
        m.key(0x68, True)
        m.idle(hold)
        m.key(0x68, False)
        record["key_up"] = round(time.monotonic(), 3)

    def back_to_music(self, i):
        m = self.monitor
        if matches(m.pixel, "music"):
            return
        if matches(m.pixel, "prompt"):
            self.wait(f"redismiss{i}", "music", 45, lambda: self.tap(120, 243, 0.2))
            return
        if matches(m.pixel, "home"):
            try:
                self.wait(f"reopen{i}", "music", 60, lambda: self.tap(64, 80, 0.3))
            except TimeoutError:
                if not matches(m.pixel, "prompt"):
                    raise
                self.wait(f"redismiss{i}", "music", 45,
                          lambda: self.tap(120, 243, 0.2))
            return
        m.save(self.out / f"trial{i}-lost.png")
        raise RuntimeError(f"trial {i}: not on Music, home or the prompt")

    def run(self, launch):
        self.wait("language", "language", 40)
        # only once the restored OS is up: at boot the speed change breaks it
        self.fast_forward()
        arrival = self.wait("done", "page1", 120, lambda: self.tap(200, 40, 0.2))
        self.metrics["boot_home"] = {"state": round(arrival - launch, 3)}
        self.wait("music", "prompt", 60, lambda: self.tap(64, 80, 0.3))
        self.wait("dismiss", "music", 45, lambda: self.tap(120, 243, 0.2))
        for i, hold in enumerate(self.holds, 1):
            self.back_to_music(i)
            self.monitor.save(self.out / f"trial{i}-before.png")
            record = {"trial": i, "hold": hold,
                      "kind": "diagnostic" if hold >= 1 else "formal"}
            self.trials.append(record)
            try:
                self.wait(f"home{i}", "home", HOME_TIMEOUT,
                          lambda: self.press(hold, record))
                record["result"] = "home"
                record.update(self.metrics[f"home{i}"])
                self.monitor.save(self.out / f"trial{i}-home.png")
            except TimeoutError:
                record["result"] = "timeout"
                # what is on the screen after the wait: "music" (the press had
                # no visible effect), "low_battery" (the OS's alert) or other
                record["still_music"] = matches(self.monitor.pixel, "music")
                record["end_screen"] = screen_name(self.monitor.pixel)
                self.monitor.save(self.out / f"trial{i}-timeout.png")
            print(json.dumps(record), flush=True)


def main(out, binary, holds, *env_args):
    out = Path(out).resolve()
    binary = Path(binary).resolve()
    holds = [float(h) for h in holds.split(",")]
    digest = hashlib.md5(binary.read_bytes()).hexdigest()
    out.mkdir(parents=True)
    os.chdir(Path(__file__).resolve().parent)
    result = {"status": "error", "binary_md5": digest, "env": list(env_args),
              "metrics": {}, "trials": []}
    launch = mon = None
    try:
        launch = launch_device(out, binary, env_args)
        result["launch"] = round(launch, 3)
        mon = connect(out)
        if (mon.w, mon.h) != (240, 432):
            raise RuntimeError(f"unexpected screen size {mon.w}x{mon.h}")
        speed = int(os.environ.get("NRUN_SPEED", "1"))
        result["speed"] = speed
        with (out / "monitor.log").open("w") as log:
            with redirect_stdout(log):
                flow = HomeFlow(mon, out, result["metrics"], holds, speed)
                result["trials"] = flow.trials
                try:
                    flow.run(launch)
                except (OSError, EOFError, RuntimeError):
                    mon.save(out / "failure.png")
                    raise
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
