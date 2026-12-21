#!/usr/bin/env python3
"""Inline a metallib function's internal callees before Iridium (mtl2spv) sees it.

Iridium follows a texture argument only inside the entry function: a texture passed down to an internal function,
or wrapped in a metal::texture2d struct value on the way, has no type it can resolve ("cannot resolve pointee of
opaque pointer"). Every internal function of the named entries is made alwaysinline and LLVM's passes put it in
place, after which the struct values and the local copies go away (sroa, early-cse). The loops that fill a local
array (NRF's 5x5 neighbourhoods, half[25]) are unrolled whole, so that the array becomes plain values: Iridium
cannot index a local array ("getelementptr steps past a local or constant object").

usage: airinline.py IN.metallib OUT.metallib fn1,fn2,...   (needs llvm-dis, opt, llvm-as of Iridium's LLVM)
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

PASSES = ("always-inline,function(sroa<preserve-cfg>,early-cse,simplifycfg,loop-mssa(licm),loop(loop-rotate),"
          "loop-unroll<O3;full-unroll-max=128>,sroa<preserve-cfg>,early-cse,loop(loop-rotate),loop-unroll<O3;full-unroll-max=128>,sroa<preserve-cfg>,early-cse,simplifycfg,dce),globaldce")


def rewrite(bc):
    with tempfile.TemporaryDirectory() as t:
        p = lambda n: os.path.join(t, n)
        open(p("in.bc"), "wb").write(bc)
        subprocess.run(["llvm-dis", p("in.bc"), "-o", p("in.ll")], check=True)
        ir = open(p("in.ll")).read()
        # opt knows no air64 target: the triple is put back after it
        triple = re.search(r"(?m)^target triple = .*$", ir).group(0)
        ir = ir.replace(triple, "; triple")
        # internal functions (not the static initializer, which Iridium runs itself) get alwaysinline
        attrs = set()
        for m in re.finditer(r"(?m)^define internal [^\n]*\{$", ir):
            head = m.group(0)
            if "air.static_init" in head:
                continue
            g = re.search(r"#(\d+)\s*(?:section [^{]*)?\{$", head)
            if g:
                attrs.add(g.group(1))
        for a in attrs:
            ir = re.sub(r"(?m)^(attributes #%s = \{)([^}]*)\}" % a,
                        lambda m: m.group(1) + " alwaysinline" + m.group(2).replace("noinline", "").replace("optnone", "") + "}",
                        ir)
        open(p("mid.ll"), "w").write(ir)
        subprocess.run(["opt", "-unroll-threshold=200000", "-unroll-full-max-count=64", "-passes=" + PASSES, p("mid.ll"), "-S", "-o", p("out.ll")], check=True)
        ir = open(p("out.ll")).read()
        ir = re.sub(r"(?m)^target datalayout = .*$", lambda m: m.group(0) + "\n" + triple, ir, count=1)
        open(p("out.ll"), "w").write(ir)
        if os.environ.get("AIRINLINE_KEEP"):
            shutil.copy(p("out.ll"), os.environ["AIRINLINE_KEEP"])
        subprocess.run(["llvm-as", p("out.ll"), "-o", p("out.bc")], check=True)
        return open(p("out.bc"), "rb").read()


def main():
    src, dst, fns = sys.argv[1:4]
    want = set(fns.split(","))
    d = bytearray(open(src, "rb").read())
    fl_off, _fl, _pm, _ps, _qm, _qs, bc_off, _bs = struct.unpack("<8Q", d[24:88])
    n, p = struct.unpack("<I", d[fl_off:fl_off + 4])[0], fl_off + 4
    for _ in range(n):
        sz = struct.unpack("<I", d[p:p + 4])[0]
        q, tag = p + 4, {}
        while d[q:q + 4] != b"ENDT" and q < p + sz:
            ln = struct.unpack("<H", d[q + 4:q + 6])[0]
            tag[bytes(d[q:q + 4])] = (q + 6, ln)
            q += 6 + ln
        o, ln = tag[b"NAME"]
        name = d[o:o + ln].rstrip(b"\0").decode()
        if name in want:
            want.discard(name)
            oo, so = tag[b"OFFT"][0] + 16, tag[b"MDSZ"][0]
            off, size = struct.unpack("<Q", d[oo:oo + 8])[0], struct.unpack("<Q", d[so:so + 8])[0]
            bc = rewrite(bytes(d[bc_off + off:bc_off + off + size]))
            while len(d) % 16:
                d.append(0)
            d[oo:oo + 8] = struct.pack("<Q", len(d) - bc_off)
            d[so:so + 8] = struct.pack("<Q", len(bc))
            d += bc
            print(f"{name}: {size} -> {len(bc)} bytes")
        p += sz
    d[80:88] = struct.pack("<Q", len(d) - bc_off)
    d[16:24] = struct.pack("<Q", len(d))
    if want:
        raise SystemExit(f"not in the library: {sorted(want)}")
    open(dst, "wb").write(d)


main()
