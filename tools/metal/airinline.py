#!/usr/bin/env python3
"""Inline a metallib function's internal callees before Iridium (mtl2spv) sees it.

Iridium follows a texture argument only inside the entry function: a texture passed down to an internal function,
or wrapped in a metal::texture2d struct value on the way, has no type it can resolve ("cannot resolve pointee of
opaque pointer"). Every internal function of the named entries is made alwaysinline and LLVM's passes put it in
place, after which the struct values and the local copies go away (sroa, early-cse). The loops that fill a local
array (NRF's 5x5 neighbourhoods, half[25]) are unrolled whole, so that the array becomes plain values: Iridium
cannot index a local array ("getelementptr steps past a local or constant object").

Embedded samplers with pixel coordinates (coord::pixel; pyramid_downsample gathers through one) become normalized
ones: each sample or gather through them divides its coordinates by the texture's level-0 size first. Vulkan has no
gather or ConstOffset on unnormalized coordinates, and lvlower.c's tg4_nudge moves a gather by 1/64 of a texel in
normalized coordinates.

usage: airinline.py IN.metallib OUT.metallib fn1,fn2,...   (needs llvm-dis, opt, llvm-as of Iridium's LLVM)
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

SAMPLER = re.compile(r"(?m)^(@[\w.$]+) = internal addrspace\(2\) constant i64 (-?\d+)")
TEXCALL = re.compile(r"(@air\.(?:gather|sample)_texture_2d[\w.]*\(ptr addrspace\(1\) [^%,]*(%[\w.]+), "
                     r"ptr addrspace\(2\) [^@,]*(@[\w.$]+), <2 x float> )(%[\w.]+)")

PASSES = ("always-inline,function(sroa<preserve-cfg>,early-cse,simplifycfg,loop-mssa(licm),loop(loop-rotate),"
          "loop-unroll<O3;full-unroll-max=128>,sroa<preserve-cfg>,early-cse,loop(loop-rotate),loop-unroll<O3;full-unroll-max=128>,sroa<preserve-cfg>,early-cse,simplifycfg,dce),globaldce")


def pixel_samplers(ir):
    """coord::pixel embedded samplers -> normalized ones, coordinates divided by the level-0 size"""
    pixel = set()
    def flip(m):
        v = int(m.group(2)) & (2 ** 64 - 1)
        if not v >> 15 & 1:
            return m.group(0)
        pixel.add(m.group(1))
        v &= ~(1 << 15)
        return "%s = internal addrspace(2) constant i64 %d" % (m.group(1), v - (1 << 64) if v >> 63 else v)
    ir = SAMPLER.sub(flip, ir)
    if not pixel:
        return ir, 0
    out, n = [], 0
    for line in ir.split("\n"):
        m = TEXCALL.search(line)
        if m and m.group(3) in pixel:
            k, tex, coord = "%%lvpx%d" % n, m.group(2), m.group(4)
            out += ["  %s.w = call i32 @air.get_width_texture_2d(ptr addrspace(1) %s, i32 0)" % (k, tex),
                    "  %s.h = call i32 @air.get_height_texture_2d(ptr addrspace(1) %s, i32 0)" % (k, tex),
                    "  %s.wf = uitofp i32 %s.w to float" % (k, k),
                    "  %s.hf = uitofp i32 %s.h to float" % (k, k),
                    "  %s.s0 = insertelement <2 x float> poison, float %s.wf, i32 0" % (k, k),
                    "  %s.s = insertelement <2 x float> %s.s0, float %s.hf, i32 1" % (k, k, k),
                    "  %s.c = fdiv <2 x float> %s, %s.s" % (k, coord, k)]
            line = line[:m.start(4)] + k + ".c" + line[m.end(4):]
            n += 1
        elif m is None and "_texture_2d" in line and any(s in line for s in pixel):
            raise SystemExit("a texture call through a pixel sampler that airinline.py cannot take: " + line.strip())
        out.append(line)
    ir = "\n".join(out)
    for q in ("width", "height"):
        if "declare i32 @air.get_%s_texture_2d(" % q not in ir:
            ir += "\ndeclare i32 @air.get_%s_texture_2d(ptr addrspace(1), i32) nounwind memory(none)\n" % q
    return ir, n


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
        ir, npx = pixel_samplers(ir)
        if npx:
            print(f"  {npx} texture calls through pixel samplers normalized")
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
