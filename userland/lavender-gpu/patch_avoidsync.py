"""tulip: eagl's lock that only moves a surface's seed does not wait for the GPU (eagl.c).

After a frame eagl locks its surface for writing and unlocks it at once: readers see by the seed that the picture has changed.
Since xnu patch 2039 a lock for writing waits for what the GPU does there; this one asks not to (kIOSurfaceLockAvoidSync).

usage: python patch_avoidsync.py EAGL_C   (run by .github/workflows/userland-lavender.yml, after the others)
"""
import re
import sys

path = sys.argv[1]
s = open(path, newline='').read()
s, n = re.subn(r'if \(IOSurfaceLock\((\w+), 0, NULL\) == 0\) \{(\s+)IOSurfaceUnlock\(\1, 0, NULL\);',
               r'if (IOSurfaceLock(\1, 0x2 /* AvoidSync */, NULL) == 0) {\2IOSurfaceUnlock(\1, 0x2, NULL);', s)
assert n >= 1, n
open(path, 'w', newline='\n').write(s)
print('patch_avoidsync: ok', n)
