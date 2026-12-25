#!/usr/bin/python3
"""sync.py FROM TO: make TO's build.sh, patches and xnu the same as FROM's; files of the same content are not touched, so
that make sees only what changed."""
import filecmp
import os
import shutil
import sys

src, dst = sys.argv[1:3]
new = same = gone = 0
have = set()
for top in ("build.sh", "patches", "xnu", ".ci_patched"):
    top = os.path.join(src, top)
    walk = os.walk(top) if os.path.isdir(top) else [(os.path.dirname(top), [], [os.path.basename(top)])]
    for d, dirs, files in walk:
        out = os.path.join(dst, os.path.relpath(d, src))
        os.makedirs(out, exist_ok=True)
        for f in files + [x for x in dirs if os.path.islink(os.path.join(d, x))]:
            a, b = os.path.join(d, f), os.path.normpath(os.path.join(out, f))
            have.add(b)
            if os.path.islink(a):
                if not (os.path.islink(b) and os.readlink(b) == os.readlink(a)):
                    if os.path.lexists(b):
                        os.remove(b)
                    os.symlink(os.readlink(a), b)
            elif os.path.isfile(b) and not os.path.islink(b) and filecmp.cmp(a, b, False):
                same += 1
            else:
                shutil.copyfile(a, b)
                shutil.copymode(a, b)
                new += 1
for top in ("patches", "xnu"):
    for d, dirs, files in os.walk(os.path.join(dst, top)):
        if os.sep + ".git" in d:
            continue
        for f in files:
            p = os.path.normpath(os.path.join(d, f))
            if p not in have:
                os.remove(p)
                gone += 1
print(f"{new} files new or changed, {same} as before, {gone} gone")
