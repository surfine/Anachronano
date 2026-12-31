#!/usr/bin/env python3
"""Render the Anachronano store images from store.js and frame.html with headless Chrome.

  python3 render.py                       # every panel, output under run/anachronano-appstore/store-out/<shots>/
  python3 render.py replica-7G files      # only the named panels (by id)
  python3 render.py --shots DIR --out DIR

Each capture's glow is measured here: the strongest hue cluster of the capture
(weighted by saturation x brightness^2), so the light outside the glass slab
continues the colour on the screen. Output PNGs are opaque RGB at the exact size
App Store Connect asks for.
"""
import json, os, subprocess, sys, tempfile, urllib.parse, shutil
from pathlib import Path
from PIL import Image

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
DEFAULT_GLOW = "#8b9bb0"


def load_store():
    text = (HERE / "store.js").read_text(encoding="utf-8")
    body = text[text.index("\nwindow.STORE =") + len("\nwindow.STORE ="):].strip().rstrip(";")
    return json.loads(body)


def sample_glow(png):
    im = Image.open(png).convert("RGB")
    im.thumbnail((160, 160))
    bins = [0.0] * 24
    cols = [[] for _ in range(24)]
    data = im.get_flattened_data() if hasattr(im, "get_flattened_data") else im.getdata()
    for r, g, b in data:
        r, g, b = r / 255, g / 255, b / 255
        mx, mn = max(r, g, b), min(r, g, b)
        v = mx
        s = 0 if mx == 0 else (mx - mn) / mx
        if v < 0.16 or s < 0.06:
            continue
        h = 0.0
        d = mx - mn
        if d:
            if mx == r: h = ((g - b) / d) % 6
            elif mx == g: h = (b - r) / d + 2
            else: h = (r - g) / d + 4
        i = int(h * 4) % 24
        w = s * v * v
        bins[i] += w
        cols[i].append((r, g, b, w))
    best = max(range(24), key=lambda i: bins[i])
    if bins[best] == 0:
        return DEFAULT_GLOW
    # merge the neighbour bins so a hue that straddles a boundary stays one colour
    pick = [cols[i] for i in ((best - 1) % 24, best, (best + 1) % 24)]
    px = [c for group in pick for c in group]
    tot = sum(c[3] for c in px)
    r = sum(c[0] * c[3] for c in px) / tot
    g = sum(c[1] * c[3] for c in px) / tot
    b = sum(c[2] * c[3] for c in px) / tot
    return "#%02x%02x%02x" % (round(r * 255), round(g * 255), round(b * 255))


def render(url, w, h, out):
    tmp = tempfile.mkdtemp(prefix="anachronano-chrome-")
    if os.path.exists(out):
        os.remove(out)
    try:
        subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars",
                        "--force-device-scale-factor=1", "--allow-file-access-from-files",
                        "--no-first-run", "--disable-extensions", "--disable-component-update", "--disable-sync",
                        f"--user-data-dir={tmp}", f"--window-size={w},{h}",
                        "--virtual-time-budget=4000", f"--screenshot={out}", url],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)  # Chrome may exit 2 on teardown
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if not os.path.exists(out):
        sys.exit(f"Chrome wrote nothing for {out}")
    im = Image.open(out).convert("RGB")  # App Store Connect refuses alpha
    assert im.size == (w, h), (out, im.size)
    im.save(out)


def main():
    args = sys.argv[1:]
    def opt(flag, default=None):
        if flag in args:
            i = args.index(flag)
            v = args[i + 1]
            del args[i:i + 2]
            return v
        return default
    out_dir = opt("--out")
    shots_dir = opt("--shots")
    store = load_store()
    shots = Path(shots_dir) if shots_dir else REPO / "run/anachronano-appstore" / store["shots"]
    out = Path(out_dir) if out_dir else REPO / "run/anachronano-appstore/store-out" / store["shots"]
    out.mkdir(parents=True, exist_ok=True)
    only = set(args)
    frame = (HERE / "frame.html").as_uri()
    for fmt, F in store["formats"].items():
        panels = store[F.get("panels", fmt)]
        for i, p in enumerate(panels, 1):
            if only and p["id"] not in only:
                continue
            src = shots / f"{p.get('src', p['id'])}.png"
            if not src.exists():
                print("missing capture:", src)
                continue
            q = {"fmt": fmt, "lang": store["langs"][0], "id": p["id"], "base": shots.as_uri(),
                 "glow": p.get("glow") or sample_glow(src)}
            name = f"{fmt}-{i}-{p['id']}.png"
            render(frame + "#" + urllib.parse.quote(json.dumps(q)), F["w"], F["h"], str(out / name))
            print(out / name, q["glow"])


if __name__ == "__main__":
    main()
