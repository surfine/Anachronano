# SPDX-License-Identifier: MIT
"""Measure one factory-snapshot run. Use latency.sh as the entry point."""

from contextlib import redirect_stdout
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from vncmon import Mon

# Stable pixels from the Language, home, Music and second-page captures.
# Avoid the time and battery indicators, which vary between runs.
SCREENS = {
    "language": [(155, 40, 97, 140, 230), (216, 54, 34, 96, 221),
                 (64, 306, 255, 255, 255)],
    "page1": [(64, 80, 242, 161, 38), (170, 54, 112, 159, 228),
              (64, 306, 125, 192, 232), (111, 422, 255, 255, 255)],
    "page2": [(64, 80, 239, 239, 239), (170, 54, 101, 118, 136),
              (64, 306, 59, 59, 59), (127, 422, 255, 255, 255)],
    "music": [(64, 80, 252, 252, 252), (120, 170, 203, 210, 219),
              (120, 255, 234, 234, 235)],
    "prompt": [(64, 80, 252, 252, 252), (24, 205, 68, 81, 114),
               (45, 230, 183, 188, 202), (205, 243, 109, 120, 148),
               (120, 255, 88, 98, 126)],
}


def matches(pixel, screen):
    return all(max(abs(a - b) for a, b in zip(pixel(x, y), (r, g, b))) <= 8
               for x, y, r, g, b in SCREENS[screen])


class Flow:
    quiet = 3

    def __init__(self, monitor, out, metrics):
        self.monitor = monitor
        self.out = out
        self.metrics = metrics

    def wait(self, name, target, timeout, send=None):
        m = self.monitor
        if send and matches(m.pixel, target):
            raise RuntimeError(f"{name}: already at {target} before input")
        started = time.monotonic()
        deadline = started + timeout
        first = last = arrival = music_frame = None

        def on_change(observed):
            nonlocal first, last, arrival, music_frame
            if first is None:
                first = observed
            last = observed
            if matches(m.pixel, target):
                if arrival is None:
                    arrival = observed
            else:
                arrival = None
            if name == "music" and music_frame is None and matches(m.pixel, "music"):
                music_frame = round(observed - started, 3)
                m.save(self.out / "music-frame.png")

        m.on_change = on_change
        try:
            if send:
                send()
            released = time.monotonic()
            while time.monotonic() < deadline:
                now = time.monotonic()
                if arrival is not None and now - last >= self.quiet:
                    m.save(self.out / f"{name}.png")
                    if send:
                        metrics = {
                            "first": round(first - started, 3),
                            "settle": round(max(0, last - released), 3),
                            "state": round(arrival - started, 3),
                        }
                        if music_frame is not None:
                            metrics["frame"] = music_frame
                        self.metrics[name] = metrics
                        print(json.dumps({"action": name, **metrics}), flush=True)
                    return arrival
                m.poll(min(0.1, deadline - now))
            raise TimeoutError(f"{name}: timed out waiting for {target}")
        finally:
            m.on_change = None
            m.events.clear()

    def tap(self, x, y, hold):
        m = self.monitor
        m.ptr(x, y, False)
        m.idle(0.05)
        m.ptr(x, y, True)
        m.idle(hold)
        m.ptr(x, y, False)

    def home(self):
        self.monitor.key(0x68, True)
        self.monitor.idle(0.3)
        self.monitor.key(0x68, False)

    def swipe(self, start, end):
        m = self.monitor
        m.ptr(start, 300, False)
        m.idle(0.05)
        m.ptr(start, 300, True)
        for step in range(1, 17):
            m.idle(1.5 / 16)
            m.ptr(start + (end - start) * step // 16, 300, True)
        m.idle(0.05)
        m.ptr(end, 300, False)

    def run(self, launch):
        self.wait("language", "language", 40)
        arrival = self.wait("done", "page1", 120, lambda: self.tap(200, 40, 0.2))
        self.metrics["boot_home"] = {"state": round(arrival - launch, 3)}
        # The first-use prompt can appear well after the first Music frame.
        self.wait("music", "prompt", 60, lambda: self.tap(64, 80, 0.3))
        self.wait("dismiss", "music", 45, lambda: self.tap(120, 243, 0.2))
        self.wait("home", "page1", 45, self.home)
        self.wait("swipe_left", "page2", 30, lambda: self.swipe(200, 40))
        self.wait("swipe_right", "page1", 30, lambda: self.swipe(40, 200))


def launch_device(out, binary, env_args):
    with (out / "launch.log").open("w") as log:
        env = dict(os.environ, NRUN_BINARY=str(binary), NRUN_REQUIRE_FACTORY="1")
        command = ["./run-nrun.sh", "-r", "-v", "-t", os.environ.get("NRUN_WATCHDOG", "420"), *env_args]
        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True) as proc:
            launch = None
            for line in proc.stdout:
                if line.strip() == "launching":
                    launch = time.monotonic()
                log.write(line)
                log.flush()
            if proc.wait() or launch is None:
                raise RuntimeError("device launch failed (see launch.log)")
    return launch


def connect(out):
    with (out / "tunnel.log").open("w") as log:
        subprocess.run(["./vnc-tunnel.sh"], stdout=log, stderr=log, check=True)
    deadline = time.monotonic() + 45
    while True:
        try:
            return Mon(35900)
        except (EOFError, OSError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)


def main(out, binary, *env_args):
    out = Path(out).resolve()
    binary = Path(binary).resolve()
    digest = hashlib.md5(binary.read_bytes()).hexdigest()
    out.mkdir(parents=True)
    os.chdir(Path(__file__).resolve().parent)
    result = {"status": "error", "binary_md5": digest, "metrics": {}}
    launch = mon = None
    try:
        launch = launch_device(out, binary, env_args)
        mon = connect(out)
        if (mon.w, mon.h) != (240, 432):
            raise RuntimeError(f"unexpected screen size {mon.w}x{mon.h}")
        with (out / "monitor.log").open("w") as log:
            with redirect_stdout(log):
                flow = Flow(mon, out, result["metrics"])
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
