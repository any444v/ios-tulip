#!/usr/bin/env python3
"""tulip GPU stage: the case file of lvab: every function of the libraries that both Iridium and lvair.c translate.

usage: mkcases.py OUT.cases --abcase PATH --metalcache refs/ios-lavender/tools/metalcache.py [--only NAME,...]
                  [--scale S] [--const V] [--jobs N] LIB.metallib=LIB.spv ...
LIB.spv (and LIB.spv.json) is mtl2spv's. The buffers get plausible numbers by the types the AIR metadata names, the
textures are filled on the phone (lvab.c). Apple's code is in the result: it stays local."""
import argparse
import importlib.util
import json
import os
import random
import struct
import subprocess
import sys
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

ELEMS = 4096            # of an array argument: one for each thread of the 64x64 grid
MAXBUF = 1 << 19


def half(f):
    return struct.pack("<e", f)


def number(name, r, member):
    """one value of an MSL scalar type"""
    low = member.lower()
    if name in ("float", "half"):
        v = r.uniform(0.1, 1.0)
        if any(k in low for k in ("width", "height", "size", "dim")) and "inv" not in low and "texel" not in low:
            v = 64.0
        return struct.pack("<f", v) if name == "float" else half(v)
    if name == "bool":
        return bytes([r.randint(0, 1)])
    v = 64 if any(k in low for k in ("width", "height", "stride", "dim", "size", "extent", "resolution")) else r.randint(0, 3)
    size = {"char": 1, "uchar": 1, "short": 2, "ushort": 2, "int": 4, "uint": 4, "long": 8, "ulong": 8, "size_t": 8}.get(name)
    return v.to_bytes(size, "little") if size else None


def value(tn, size, r, member=""):
    """size bytes of the MSL type tn; None: not a type of numbers"""
    t = tn.strip().replace("const ", "").replace("metal::", "")
    t = {"packed_" + x: x for x in ()}.get(t, t.removeprefix("packed_"))
    base = t.rstrip("0123456789x")
    if number(base, r, "") is None:
        return None
    dims = t[len(base):]
    out = b""
    if "x" in dims:         # a matrix: near the identity
        c, n = (int(x) for x in dims.split("x"))
        one = 2 if base == "half" else 4
        col = max(size // c, 1)
        for i in range(c):
            v = b"".join((half if one == 2 else lambda f: struct.pack("<f", f))((1.0 if i == j else 0.0) + r.uniform(-0.1, 0.1))
                         for j in range(n))
            out += v.ljust(col, b"\0")
        return out[:size].ljust(size, b"\0")
    n = int(dims) if dims else 1
    for _ in range(n):
        out += number(base, r, member)
    if len(out) > size:
        return out[:size]
    return out + out * ((size - len(out)) // len(out)) + b"\0" * ((size - len(out)) % len(out)) if size % len(out) == 0 or not dims \
        else out.ljust(size, b"\0")


def contents(lines, size, tn, r):
    """one element of a buffer argument, from its members' lines"""
    e = bytearray(size)
    stack = {0: 0}
    for m in lines:
        depth, off, sz, third, _, kind, name, t = int(m[1]), int(m[2]), int(m[3]), int(m[4]), m[5], m[6], m[7], m[8]
        base = stack.get(depth, 0) + off
        stack[depth + 1] = base
        if kind == "x":
            continue
        n = max(third, 1)       # (an array member's length)
        for i in range(min(n, 256)):
            v = value(t, sz, r, name)
            if v is None:
                v = value("float", sz, r) if sz % 4 == 0 else bytes(sz)
            e[base + i * sz:base + (i + 1) * sz] = v
    if not lines:
        v = value(tn, size, r) or (value("float", size, r) if size % 4 == 0 else bytes(size))
        e[:] = v[:size].ljust(size, b"\0")
    return bytes(e[:size])


TYPES = {"texture1d": 0, "texture1d_array": 1, "texture2d": 2, "depth2d": 2, "texture2d_array": 3, "depth2d_array": 3,
         "texturecube": 5, "depthcube": 5, "texturecube_array": 6, "depthcube_array": 6, "texture3d": 7}


def texture(index, tn, access):
    """struct tex of lvab.c"""
    kind = tn.split("<")[0].strip().replace("metal::", "")
    elem = tn.split("<")[1].split(",")[0].strip(" >") if "<" in tn else "float"
    if kind not in TYPES:
        raise ValueError(f"texture type {tn}")
    t = TYPES[kind]
    fmt = 55 if kind.startswith("depth") else {"half": 115, "float": 115, "ushort": 113, "uint": 123, "short": 114, "int": 124}.get(elem)
    if fmt is None:
        raise ValueError(f"texture of {elem}")
    w, h, d, layers = 64, 1 if t in (0, 1) else 64, 16 if t == 7 else 1, 3 if t in (1, 3) else 2 if t == 6 else 1
    levels = 1 if access or t in (0, 1) else 3
    return struct.pack("<9I", index, t, fmt, w, h, d, layers, levels, 1 if access else 0)


def remap(rec, info, m, mc, stage):
    """A's record with the slots lvlower.c packed"""
    info = dict(info, bindings=[dict(b) for b in info["bindings"]])
    keep = []
    for b in info["bindings"]:
        if b["type"] in ("texture", "sampler"):
            img = b["type"] == "texture" and b.get("texture-access-type") in ("write", "read-write")
            s = m[(256 if img else 0 if b["type"] == "texture" else 128) + b["internal-index"]]
            if s == 0xff:
                continue
            b["internal-index"] = s
        keep.append(b)
    info["bindings"] = keep
    return mc.record(rec, stage, 0, 0, info, 0)


def out_buffer(r):
    """the record with buffer 31, the vertex outputs, behind its pointers"""
    r = bytearray(r)
    n = r[76]
    if n >= 16:
        raise ValueError("17 pointers")
    r[80 + n] = 31
    r[76] = n + 1
    return bytes(r)


def prog(rec, nir):
    return rec + struct.pack("<I", len(nir)) + nir + b"\0" * (-len(nir) % 4)


def case(a, mc, tmp, i, lib, spv, key, info, group=None):
    kind, name = key.split("@", 1)
    out = os.path.join(tmp, str(i))
    nbuf = sum(b["type"] == "buffer" for b in info["bindings"])
    threads = group or (8, 8, 1)
    cmd = ["nice", a.abcase, lib, spv, name, out, str(nbuf), str(a.scale)]
    for c in range(3):
        cmd += ["-s", f"{c}={threads[c]}"]
    for c in range(4):
        cmd += ["-s", f"{0x7f000000 + c}=8192"]
    if a.const is not None:
        for c in range(40):
            cmd += ["-s", f"{3 + c}={a.const}"]
    q = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
    if q.returncode:
        lines = [x for x in q.stderr.splitlines() if "abcase:" in x or "Assertion" in x or "validation" in x or "error:" in x]
        return None, (lines or [f"signal {-q.returncode}"])[-1][-150:]
    read = lambda e: open(f"{out}.{e}", "rb").read()
    rec, nir = {}, {}
    text = [x.split("\t") for x in q.stdout.splitlines()]
    stage = int(text[0][1])
    if stage == 2 and group is None and int(text[0][3]) < 2:
        # threads that cannot tell each other apart would race for the same memory: one row of them, or one
        return case(a, mc, tmp, i, lib, spv, key, info, (8, 1, 1) if int(text[0][3]) else (1, 1, 1))
    try:
        rec["a"] = remap(name, info, read("m"), mc, stage)
        rec["b"] = read("r")
        if stage == 0:
            rec["a"], rec["b"] = out_buffer(rec["a"]), out_buffer(rec["b"])
        r = random.Random(name)
        bufs, texs, args = [], [], []
        for t in text[1:]:
            if t[0] in "ABTSG":
                args.append((t, []))
            elif t[0] == "M" and args:
                args[-1][1].append(t)
        used = {x for s in "ab" for x in struct.unpack_from(f"<{rec[s][76]}b", rec[s], 80)}
        for t, members in args:
            if t[0] == "A":
                raise ValueError("argument buffer")
            if t[0] == "B" and int(t[1]) in used and t[7] != "3":   # (3: the threadgroup's memory)
                size = int(t[5]) or 16
                e = b""
                while len(e) < min(64 * size, 16384):
                    e += contents(members, size, t[9], r)
                total = min(max(size * ELEMS, 65536), MAXBUF) // len(e) * len(e)
                bufs.append(struct.pack("<3I", int(t[1]), max(total, len(e)), len(e)) + e + b"\0" * (-len(e) % 4))
            elif t[0] == "T" and int(t[4]):
                for k in range(max(int(t[2]), 1)):
                    texs.append(texture(int(t[1]) + k, t[6], int(t[3])))
        if stage == 0:
            bufs.append(struct.pack("<4I", 31, 48 * 34 * 16, 4, 0))
        if len(bufs) > 32 or len(texs) > 32:
            raise ValueError("too many arguments")
    except (ValueError, SystemExit) as e:
        return None, str(e)
    c = f"{os.path.basename(lib)[:20].split('.')[0]}:{name}"[:63].encode().ljust(64, b"\0") + struct.pack("<I", stage)
    if stage == 1:
        empty = bytearray(mc.record("quad", 0, 0, 0, {"bindings": []}, 0))
        c += prog(empty, read("q")) + prog(rec["a"], read("a")) + prog(empty, read("q")) + prog(rec["b"], read("b"))
    else:
        c += prog(rec["a"], read("a")) + prog(rec["b"], read("b"))
    c += struct.pack("<I", len(bufs)) + b"".join(bufs) + struct.pack("<I", len(texs)) + b"".join(texs)
    c += struct.pack("<6I", *((*(8 if x > 1 else 1 for x in threads), *threads) if stage == 2 else (1, 1, 1, 48, 1, 1)))
    for e in "abqrm":
        if os.path.exists(f"{out}.{e}"):
            os.remove(f"{out}.{e}")
    return c, None


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out")
    p.add_argument("--abcase", required=True)
    p.add_argument("--metalcache", required=True)
    p.add_argument("--only", default="")
    p.add_argument("--skip", default="", help="names to leave out")
    p.add_argument("--scale", type=float, default=1)
    p.add_argument("--const", type=int)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("libs", nargs="+")
    a = p.parse_args()
    spec = importlib.util.spec_from_file_location("metalcache", a.metalcache)
    mc = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mc)
    todo = []
    for l in a.libs:
        lib, spv = l.split("=")
        for key, info in json.load(open(spv + ".json"))["function-infos"].items():
            if key[0] in "vfk" and (not a.only or key.split("@", 1)[1] in a.only.split(",")) \
                    and key.split("@", 1)[1] not in a.skip.split(","):
                todo.append((lib, spv, key, info))
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(a.jobs) as ex:
        res = list(ex.map(lambda x: case(a, mc, tmp, x[0], *x[1]), enumerate(todo)))
    good = [c for c, _ in res if c]
    with open(a.out, "wb") as f:
        f.write(b"LVAB0001" + struct.pack("<I", len(good)))
        for c in good:
            f.write(c)
    print(f"{a.out}: {len(good)} cases of {len(todo)}, {os.path.getsize(a.out)} bytes")
    why = Counter(w for _, w in res if w)
    for w, n in why.most_common(25):
        print(f"{n:5} {w}")
    if len(todo) - len(good) < 60:
        for t, (_, w) in zip(todo, res):
            if w:
                print("  ", t[2], w)


if __name__ == "__main__":
    sys.exit(main())
