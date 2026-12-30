#!/bin/bash
# SPDX-License-Identifier: MIT
# render-icon.sh [install] -- turn icon-src/Icon-flat*.png into Icon.png and
# Icon@2x.png with iOS's own home-screen mask and highlight.
#
# SpringBoard on iOS 5 treats apps in /Applications as prerendered, so it
# never adds the rounded corners or the highlight to this app.  This runs
# UIKit's own icon renderer on the touch 4 (iconrender.m: format 2 = home
# screen, precomposed NO) and cuts the 57/114 px icon out of the result.
# UIKit also draws a black drop shadow that bleeds into the corner pixels
# (SpringBoard adds its own), so a plain white tile goes through the same
# renderer: white stays white under the highlight, so that result is the
# mask's coverage.  The shadow is black, so it adds nothing to colour x
# alpha; colour = (colour x alpha) / coverage, alpha = coverage.
# With "install", copies the icons to the app and makes SpringBoard
# reload them.  Needs the touch 4 on SSH (build/touch4-cross/device.sh).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); X="$here/../build/touch4-cross"
R=/var/mobile/nanoontouch4/iconrender; A=/Applications/NanoOnTouch4.app
tmp=${KEEP_TMP:-$(mktemp -d)}; mkdir -p "$tmp"; [ -n "${KEEP_TMP:-}" ] || trap 'rm -rf "$tmp"' EXIT
ssh1() { "$X/device.sh" "$@" 2> >(grep -v "Permanently added" >&2); }
# dev CMD: run on the touch 4, retrying when the SSH login itself fails (255)
dev() {
    local rc
    for _ in 1 2 3 4 5 6; do
        rc=0; ssh1 "$@" < /dev/null || rc=$?
        [ "$rc" != 255 ] && return "$rc"
        sleep 2
    done
    return 255
}
# put FILE DEST: upload and compare; SSH logins to the touch 4 sometimes fail
put() {
    for _ in 1 2 3 4 5 6; do
        ssh1 "cat > $2.new" < "$1" && ssh1 "cmp -s - $2.new && mv $2.new $2" < "$1" && return 0
        sleep 3
    done
    echo "upload of $1 failed" >&2; return 1
}

"$X/tc/armv7-ios-clang" -fno-objc-arc -O1 "$here/iconrender.m" -o "$tmp/iconrender" \
    -framework UIKit -framework Foundation -framework CoreGraphics \
    -Wl,-undefined,dynamic_lookup 2>/dev/null
codesign -f -s - "$tmp/iconrender" 2>/dev/null
dev "mkdir -p $R"
put "$tmp/iconrender" "$R/iconrender"
dev "chmod 755 $R/iconrender"
python3 -c "
from PIL import Image
Image.new('RGB', (57, 57), 'white').save('$tmp/White-flat.png')
Image.new('RGB', (114, 114), 'white').save('$tmp/White-flat@2x.png')"
render() {      # render SRC NAME SCALEDIR: icon NAME$s.png -> $tmp/NAME$s.png
    local src=$1 name=$2 s
    for s in "" "@2x"; do
        put "$src/$name$s.png" "$R/$name$s.png"
        dev "rm -rf $R/out && mkdir -p $R/out && cd $R && ( ./iconrender $name$s.png out & p=\$!;
             ( sleep 20; kill -9 \$p 2>/dev/null ) & wait \$p )" 2>/dev/null
        dev "cat $R/out/fmt2-s$([ -z "$s" ] && echo 1 || echo 2).png" > "$tmp/r-$name$s.png"
    done
}
render "$here/icon-src" Icon-flat
render "$tmp" White-flat
python3 - "$tmp" "$here" <<'EOF'
import sys
from PIL import Image
tmp, here = sys.argv[1:]
for s, name, size in (("", "Icon.png", 57), ("@2x", "Icon@2x.png", 114)):
    art = Image.open(f"{tmp}/r-Icon-flat{s}.png").convert("RGBA")
    white = Image.open(f"{tmp}/r-White-flat{s}.png").convert("RGBA")
    # the icon body: where the white render is opaque and white
    x0, y0, x1, y1 = white.split()[3].point(lambda v: 255 if v >= 250 else 0).getbbox()
    assert (x1 - x0, y1 - y0) == (size, size), (name, (x0, y0, x1, y1))
    a, w = art.load(), white.load()
    out = Image.new("RGBA", (size, size))
    o = out.load()
    for y in range(size):
        for x in range(size):
            r, g, b, al = a[x0 + x, y0 + y]
            wr, wg, wb, wa = w[x0 + x, y0 + y]
            # iOS shades the white tile a little (edges, lower half): take
            # the white level from the nearest fully covered pixel inward
            ref = 255
            if wa < 255:
                cx, cy = (size - 1) / 2, (size - 1) / 2
                for t in range(1, 6):
                    px_ = round(x + (cx - x) * t / max(abs(cx - x), abs(cy - y)))
                    py_ = round(y + (cy - y) * t / max(abs(cx - x), abs(cy - y)))
                    q = w[x0 + px_, y0 + py_]
                    if q[3] == 255:
                        ref = min(q[:3])
                        break
            cov = 255 if wa == 255 else min(255, min(wr, wg, wb) * wa / ref)
            if cov < 1:
                o[x, y] = (0, 0, 0, 0)
                continue
            k = al / cov
            o[x, y] = (min(255, round(r * k)), min(255, round(g * k)),
                       min(255, round(b * k)), round(cov))
    out.save(f"{here}/{name}", optimize=True)
    print("wrote", f"{here}/{name}", out.size)
EOF
[ "${1:-}" = install ] || exit 0
for f in Icon.png Icon@2x.png Info.plist; do
    put "$here/$f" "$A/$f"
done
# uicache first (it makes SpringBoard rebuild the icon at once, from the
# settings it had in memory), then drop that cache entry and restart
# SpringBoard so the icon is rebuilt from the new files.
dev "su mobile -c uicache >/dev/null 2>&1; sleep 5
     rm -f /var/mobile/Library/Caches/com.apple.IconsCache/me.aaron.nanoontouch4_*
     killall SpringBoard; echo SpringBoard restarted"
