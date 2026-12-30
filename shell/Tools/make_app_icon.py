#!/usr/bin/env python3
"""Builds the app icon catalogs from the nano 6 Music icon (n6_0419, 105x105).

The firmware icon is a glossy rounded square with transparent corners and a shadow.
App icons must be square and opaque, and the system rounds them itself, so this crops
the opaque square, trims just enough to drop the rounded corners, and scales it up.
Output goes to Resources/Generated/ (git-ignored: it is Apple artwork).

    make_app_icon.py [NanoAssets/Images dir] [out dir]
"""
import json, os, sys
from PIL import Image

here = os.path.dirname(os.path.abspath(__file__))
src_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, '..', 'Resources', 'NanoAssets', 'Images')
out_dir = sys.argv[2] if len(sys.argv) > 2 else os.path.join(here, '..', 'Resources', 'Generated')
src = os.path.join(src_dir, 'n6_0419.png')
if not os.path.exists(src):
    sys.exit(f'missing {src}: run Tools/extract_nano_assets.py first')

im = Image.open(src).convert('RGBA')
alpha = im.getchannel('A').point(lambda a: 255 if a >= 250 else 0)
l, t, r, b = alpha.getbbox()
side = min(r - l, b - t)
# A continuous rounded square of radius ~0.19*side leaves its corner curve inside an
# inset of about 0.07*side; trim that so no transparent pixel remains.
inset = round(side * 0.07)
box = (l + inset, t + inset, l + side - inset, t + side - inset)
square = im.crop(box)
assert square.getchannel('A').getextrema()[0] == 255, 'icon crop still has transparency'
icon = square.convert('RGB').resize((1024, 1024), Image.LANCZOS)

for target, idiom, platform in [('Watch', 'universal', 'watchos'), ('Phone', 'universal', 'ios')]:
    cat = os.path.join(out_dir, f'{target}Assets.xcassets')
    appicon = os.path.join(cat, 'AppIcon.appiconset')
    os.makedirs(appicon, exist_ok=True)
    icon.save(os.path.join(appicon, 'AppIcon.png'))
    json.dump({'info': {'author': 'xcode', 'version': 1}}, open(os.path.join(cat, 'Contents.json'), 'w'))
    json.dump({'images': [{'filename': 'AppIcon.png', 'idiom': idiom, 'platform': platform, 'size': '1024x1024'}],
               'info': {'author': 'xcode', 'version': 1}},
              open(os.path.join(appicon, 'Contents.json'), 'w'), indent=1)
    print(appicon)
print('crop', box, 'from', im.size)
