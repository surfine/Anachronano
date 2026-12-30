# mbxbench

Replays dumped PowerVR MBX scenes through the rasterizer of `nano7_mbxr.c` outside QEMU, checks that the frame and depth buffer match the dump bit for bit, and times it.

- Dump scenes: run QEMU with `NANO7_MBXR_SCENES=<dir>` (and `NANO7_MBXR_SCENES_N=<n>`, default 8). Each scene file holds the triangles, the decoded textures and the frame before and after.
- Mac: `python3 gen.py out.c nano7_mbxr.c && cc -O2 -ffp-contract=off out.c -o bench && ./bench 3 scene000.bin`. Use `-ffp-contract=off` because armv7 has no fused multiply-add.
- touch 4: `./devbench.sh scene000.bin`. It builds for armv7, runs on the device, then deletes the scene and the bench from the device.

`gen.py` takes several `nano7_mbxr.c` files, one variant each. On the touch 4, a binary with more than one variant dies with SIGILL (not investigated), so `devbench.sh` builds one variant per run.

## rastertest

Draws random triangles in random render states through two versions of the rasterizer from the same starting frame. It compares the frame, the depth buffer, the fragment count and the frame-cache read tracking. Any difference counts as a failure. One case in three is a flat texture copy whose pixel centres fall on a texel edge or very close to one. These cases test the plane-equation shortcut for nearest sampling.

```bash
git show HEAD:src/coldboot-machine-20261201/nano7_mbxr.c > /tmp/old.c
python3 gen.py --main rastertest.inc rt.c /tmp/old.c ../../../src/coldboot-machine-20261201/nano7_mbxr.c
cc -O2 -ffp-contract=off -w rt.c -o rt -lm && ./rt 150000
```

The test does catch errors: with the shortcut's safety margin set to 0, 109 of 30,000 triangles fail.

## GPU path (`NANO7_MBXR_GPU=1`)

- `glbench.sh scene000.bin [REPS]`: replays a dumped scene through the GPU path on the touch 4, compares it with the dumped CPU result (pixels differing by more than 0, 4, 16 and 64 levels), times both, and fetches `scene000.bin.gpu.ppm` (top: the GPU frame; bottom: the CPU frame dimmed, with pixels off by more than 4 in white).
- `gltest.sh [CASES]`: random render states on frame-covering triangles, CPU against GPU. It lists the cases where more than 2 % of the pixels differ by more than 8 levels. `GLT_ENV="GLT_ONLY=n"` prints the GL batch state of case n.
- `mbxgpu.inc`: the helper process that draws for the emulator; `build.sh` builds it and `run-nrun.sh` uploads it.
