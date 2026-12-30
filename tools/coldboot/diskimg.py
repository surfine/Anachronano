#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""diskimg.py MSE OUT -- flat 4 KB-LBA image of the synthesized logical disk
(LBA 0 MBR, LBA 64.. Firmware.MSE), for nand-disk= / nand-miss=oracle."""
import sys
sys.path.insert(0, __import__('os').path.dirname(__file__))
from nandgen4 import disk_from_mse
lbas = disk_from_mse(open(sys.argv[1], 'rb').read())
with open(sys.argv[2], 'wb') as f:
    for lba in sorted(lbas):
        f.seek(lba * 4096); f.write(lbas[lba])
print('max lba', max(lbas))
