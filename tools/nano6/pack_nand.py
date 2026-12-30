# SPDX-License-Identifier: MIT
"""Pack a N6ND0001 dump into independently readable, lossless zlib pages."""
import struct
import sys
import zlib


def pack(src, dst):
    magic, count = struct.unpack("<8sI", src.read(12))
    if magic != b"N6ND0001":
        raise ValueError("expected N6ND0001")
    dst.write(struct.pack("<8sI", b"N6NZ0001", count))
    for i in range(count):
        header = src.read(12)
        _, _, n = struct.unpack("<III", header)
        if not 0 < n <= 16384:
            raise ValueError(f"bad page size at {i}")
        page = src.read(n)
        if len(page) != n:
            raise ValueError(f"short page at {i}")
        data = zlib.compress(page, 9)
        dst.write(header + struct.pack("<I", len(data)) + data)
    if src.read(1):
        raise ValueError("unexpected trailing data")


if __name__ == "__main__":
    with open(sys.argv[1], "rb") as src, open(sys.argv[2], "xb") as dst:
        pack(src, dst)
