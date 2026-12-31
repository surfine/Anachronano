# Store images

The App Store screenshots are composed here, not edited by hand. Every image has three layers: a light sampled from the capture, one headline, and the capture itself set in a glass slab. The glow is measured from each capture, so the light outside the slab continues the colour on the screen.

| File | What it is |
| --- | --- |
| `store.js` | The headline, capture and size of each image. Change copy here only. |
| `frame.html` | The layout of one image. `render.py` opens it as `frame.html#{json}`. |
| `store.css` | Type, slab and light. |
| `render.py` | Renders the PNGs with headless Chrome (RGB, no alpha). |

## Render

1. Capture each screen on a device or simulator running the build you are submitting: iPhone 18 Pro (402 × 874 pt) gives 1206 × 2622 px. Status bar time is left as the device shows it.
2. Save the captures as `run/anachronano-appstore/screenshots/<name>.png` in the repo, or keep them elsewhere and pass `--shots`.
3. Run `python3 docs/store/render.py`. Output lands in `run/anachronano-appstore/store-out/screenshots/`. To render only some panels, pass their ids: `python3 docs/store/render.py replica-7G files`.

`run/` is ignored by git; captures and output stay local.

## Copy

Each image carries one sentence and nothing else. The sentence says how Anachronano treats the nano, not what is on screen, because the capture already shows that. Sentence case, product names without an article.

If a screen changes, re-capture it; App Store Connect expects the screenshots to match the build in review.
