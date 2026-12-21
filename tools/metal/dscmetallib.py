#!/usr/bin/env python3
"""Copy a metallib out of the dyld shared cache, found by a function name it holds.

Some of iOS's shader libraries are not files: the camera's still noise reduction (NRF: RemixDenoise_vert,
DenoiseChroma_frag, ...) lives inside the dyld shared cache, not in NRFV3.bundle's default.metallib, which holds
other functions. Every "MTLB" header of the cache files is read with its size; the first library with a function of
that name is written out.

usage: dscmetallib.py DYLD_CACHE_DIR FUNCTION OUT.metallib
"""
import mmap
import os
import re
import struct
import sys


def main():
    folder, want, out = sys.argv[1:4]
    pat = re.compile(rb"NAME..([A-Za-z_][A-Za-z0-9_]{0,120})\x00")
    for fn in sorted(os.listdir(folder)):
        if not fn.startswith("dyld_shared_cache_"):
            continue
        with open(os.path.join(folder, fn), "rb") as f:
            try:
                m = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
            except ValueError:
                continue
            i = m.find(b"MTLB")
            while i != -1:
                size = struct.unpack("<Q", m[i + 16:i + 24])[0]
                if 88 < size < (64 << 20) and i + size <= len(m):
                    blob = m[i:i + size]
                    if want.encode() in (n for n in pat.findall(blob)):
                        open(out, "wb").write(blob)
                        print(f"{fn} +{i:#x}: {size} bytes")
                        return
                i = m.find(b"MTLB", i + 4)
    raise SystemExit(f"no metallib with {want} in {folder}")


main()
