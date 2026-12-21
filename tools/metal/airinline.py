#!/usr/bin/env python3
"""Inline a metallib function's internal callees before Iridium (mtl2spv) sees it.

Iridium follows a texture argument only inside the entry function: a texture passed down to an internal function,
or wrapped in a metal::texture2d struct value on the way, has no type it can resolve ("cannot resolve pointee of
opaque pointer"). Every internal function of the named entries is made alwaysinline and LLVM's passes put it in
place, after which the struct values and the local copies go away (sroa, early-cse). The loops that fill a local
array (NRF's 5x5 neighbourhoods, half[25]) are unrolled whole, so that the array becomes plain values: Iridium
cannot index a local array ("getelementptr steps past a local or constant object").

A local array read at an index only known at run time (the fusion's per-frame offsets and textures, picked by a
uniform) is read at every constant index instead and the value chosen by selects: the array then has constant
indices only and goes away too. A texture call on a texture chosen that way (a select of two textures) is made on
each of them and its result chosen: Iridium cannot pass a texture through a select.

air.is_null_texture_2d (Iridium has no translation) is taken as true: the texture is treated as not bound (the
fusion's optional confidence map), so nothing samples a texture that may not be there.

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


DYNGEP = re.compile(r"^\s*(%[\w.]+) = getelementptr inbounds (\[(\d+) x (.+?)\]), ptr (%[\w.]+), i64 0, i64 (%[\w.]+)((?:, i(?:32|64) \d+)*)\s*$")
LOAD = re.compile(r"^(\s*)(%[\w.]+) = load ([^,]+), ptr (%[\w.]+)(, align \d+)?(.*)$")
PSEL = re.compile(r"^\s*(%[\w.]+) = select i1 (%[\w.]+), ptr (%[\w.]+), ptr (%[\w.]+)\s*$")
TSEL = re.compile(r"^\s*(%[\w.]+) = select i1 (%[\w.]+|true|false), ptr addrspace\(1\) (%[\w.]+|null|poison|undef), ptr addrspace\(1\) (%[\w.]+|null|poison|undef)\s*$")
TCALL = re.compile(r"^(\s*)(%[\w.]+) = ((?:tail )?call )(.*?)(@air\.[\w.]+)\((.*)\)(.*)$")


_uid = [0]


def uid(tag):
    """a new local name (an unnamed one, %N, takes no suffix and must keep its number)"""
    _uid[0] += 1
    return "%%lv%s%d" % (tag, _uid[0])


def functions(ir):
    """(start, end) line ranges of the function bodies"""
    lines, out, s = ir.split("\n"), [], None
    for i, line in enumerate(lines):
        if line.startswith("define "):
            s = i
        elif line == "}" and s is not None:
            out.append((s, i))
            s = None
    return lines, out


def dyn_index(ir):
    """loads from a local array at a run-time index -> loads at every index and selects"""
    lines, fns = functions(ir)
    n = 0
    for s, e in reversed(fns):
        body = lines[s:e + 1]
        psel = {m.group(1): m.groups()[1:] for m in map(PSEL.match, body) if m}
        dyn = {m.group(1) for m in map(DYNGEP.match, body) if m}
        # a load through a select of two run-time-index pointers: a load through each, the value selected
        for sname, (c, a, b) in list(psel.items()):
            if a not in dyn and b not in dyn:
                continue
            nb = []
            for line in body:
                lm = LOAD.match(line)
                if not lm or lm.group(4) != sname:
                    nb.append(line)
                    continue
                ind, y, ty, _p, al, tail = lm.groups()
                qa, qb = uid("s"), uid("s")
                nb += ["%s%s = load %s, ptr %s%s%s" % (ind, qa, ty, a, al or "", tail),
                       "%s%s = load %s, ptr %s%s%s" % (ind, qb, ty, b, al or "", tail),
                       "%s%s = select i1 %s, %s %s, %s %s" % (ind, y, c, ty, qa, ty, qb)]
            body = nb
            del psel[sname]
        geps = {}
        for i, line in enumerate(body):
            m = DYNGEP.match(line)
            if m:
                geps[m.group(1)] = (i, m)
        if not geps:
            continue
        for g, (gi, m) in geps.items():
            uses = [i for i, line in enumerate(body) if i != gi and re.search(re.escape(g) + r"\b", line)]
            for i in uses:
                lm = LOAD.match(body[i])
                sm = PSEL.match(body[i])
                if sm and not any(re.search(re.escape(sm.group(1)) + r"\b", x) for x in body if not PSEL.match(x)):
                    continue                # (a select left with no use)
                if not lm or lm.group(4) != g:
                    raise SystemExit("a run-time index into a local array that airinline.py cannot take: " + body[i].strip())
        for g, (gi, m) in sorted(geps.items(), key=lambda x: -x[1][0]):
            _, arr, cnt, _el, base, idx, rest = m.groups()
            cnt = int(cnt)
            bases = [(None, base)]
            if base in psel:
                c, a, b = psel[base]
                bases = [(c, a), (c, b)]
            out = []
            for i, line in enumerate(body):
                lm = LOAD.match(line)
                if not lm or lm.group(4) != g:
                    continue
                ind, y, ty, _p, al, tail = lm.groups()
                al = al or ""
                vals = []
                for bi, (_c, b) in enumerate(bases):
                    v = None
                    for k in range(cnt):
                        q = uid("d")
                        new = ["%s%s.p = getelementptr inbounds %s, ptr %s, i64 0, i64 %d%s" % (ind, q, arr, b, k, rest),
                               "%s%s = load %s, ptr %s.p%s%s" % (ind, q, ty, q, al, tail)]
                        if v is not None:
                            new += ["%s%s.c = icmp eq i64 %s, %d" % (ind, q, idx, k),
                                    "%s%s.s = select i1 %s.c, %s %s, %s %s" % (ind, q, q, ty, q, ty, v)]
                            v = q + ".s"
                        else:
                            v = q
                        out.append((i, new))
                    vals.append(v)
                fin = vals[0] if len(vals) == 1 else None
                if fin is None:
                    out.append((i, ["%s%s = select i1 %s, %s %s, %s %s" % (ind, y, bases[0][0], ty, vals[0], ty, vals[1])]))
                else:
                    out.append((i, ["%s%s = select i1 true, %s %s, %s %s" % (ind, y, ty, fin, ty, fin)]))
                n += 1
            repl = {}
            for i, new in out:
                repl.setdefault(i, []).extend(new)
            nb = []
            for i, line in enumerate(body):         # (the GEP stays, dead: dce takes it)
                nb += repl.get(i, [line])
            body = nb
            # (indices of the other GEPs moved: find them again)
            for k in list(geps):
                for j, line in enumerate(body):
                    mm = DYNGEP.match(line)
                    if mm and mm.group(1) == k:
                        geps[k] = (j, mm)
        lines[s:e + 1] = body
    return "\n".join(lines), n


CSEL = re.compile(r"^\s*(%[\w.]+) = select i1 (%[\w.]+), ptr addrspace\(2\) (%[\w.]+), ptr addrspace\(2\) (%[\w.]+)\s*$")
CLOAD = re.compile(r"^(\s*)(%[\w.]+) = load ([^,]+), ptr addrspace\(2\) (%[\w.]+)(, align \d+)?(.*)$")


def const_select(ir):
    """a load through a select of two constant-buffer pointers -> a load through each, the value selected"""
    lines, fns = functions(ir)
    n = 0
    for s, e in reversed(fns):
        body = lines[s:e + 1]
        csel = {m.group(1): m.groups()[1:] for m in map(CSEL.match, body) if m}
        if not csel:
            continue
        nb = []
        for line in body:
            lm = CLOAD.match(line)
            if not lm or lm.group(4) not in csel:
                nb.append(line)
                continue
            ind, y, ty, sname, al, tail = lm.groups()
            c, a, b = csel[sname]
            qa, qb = uid("c"), uid("c")
            nb += ["%s%s = load %s, ptr addrspace(2) %s%s%s" % (ind, qa, ty, a, al or "", tail),
                   "%s%s = load %s, ptr addrspace(2) %s%s%s" % (ind, qb, ty, b, al or "", tail),
                   "%s%s = select i1 %s, %s %s, %s %s" % (ind, y, c, ty, qa, ty, qb)]
            n += 1
        lines[s:e + 1] = nb
    return "\n".join(lines), n


def tex_select(ir):
    """a texture call on a select of textures -> the call on each, the result selected"""
    lines, fns = functions(ir)
    n = 0
    for s, e in reversed(fns):
        body = lines[s:e + 1]
        tsel = {m.group(1): m.groups()[1:] for m in map(TSEL.match, body) if m}
        if not tsel:
            continue
        nb = []
        for line in body:
            m = TCALL.match(line)
            hit = m and [x for x in re.findall(r"ptr addrspace\(1\)(?: [a-z_()0-9]+)* (%[\w.]+)", m.group(6)) if x in tsel]
            if not hit:
                nb.append(line)
                continue
            def expand(line, depth):
                m = TCALL.match(line)
                hit = [x for x in re.findall(r"ptr addrspace\(1\)(?: [a-z_()0-9]+)* (%[\w.]+)", m.group(6)) if x in tsel]
                if not hit:
                    return [line]
                ind, y, call, rt, fn, args, tail = m.groups()
                t = hit[0]
                c, a, b = tsel[t]
                out, got = [], []
                for v in (a, b):
                    na = re.sub(re.escape(t) + r"\b", v, args)
                    q = uid("t")
                    got.append(q)
                    out += expand("%s%s = %s%s%s(%s)%s" % (ind, q, call, rt, fn, na, tail), depth + 1)
                out.append("%s%s = select i1 %s, %s %s, %s %s" % (ind, y, c, rt.strip(), got[0], rt.strip(), got[1]))
                return out
            nb += expand(line, 0)
            n += 1
        lines[s:e + 1] = nb
    return "\n".join(lines), n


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
        ir, nnull = re.subn(r"(?m)^(\s*%[\w.]+) = (?:tail )?call i1 @air\.is_null_texture_2d\([^)]*\)[^\n]*$",
                            lambda m: m.group(1) + " = and i1 true, true", ir)
        if nnull:
            print(f"  {nnull} is_null_texture_2d taken as true")
        ir, npx = pixel_samplers(ir)
        if npx:
            print(f"  {npx} texture calls through pixel samplers normalized")
        open(p("mid.ll"), "w").write(ir)
        subprocess.run(["opt", "-unroll-threshold=200000", "-unroll-full-max-count=64", "-passes=" + PASSES, p("mid.ll"), "-S", "-o", p("out.ll")], check=True)
        ir = open(p("out.ll")).read()
        ir, ndyn = dyn_index(ir)
        if ndyn:
            print(f"  {ndyn} loads at a run-time index into a local array made selects")
            open(p("mid.ll"), "w").write(ir)
            subprocess.run(["opt", "-passes=" + PASSES, p("mid.ll"), "-S", "-o", p("out.ll")], check=True)
            ir = open(p("out.ll")).read()
        ir, ncs = const_select(ir)
        ir, nts = tex_select(ir)
        if ncs:
            print(f"  {ncs} loads through a select of constant buffer pointers made on each")
        if nts or ncs:
            print(f"  {nts} texture calls on a selected texture made on each")
            open(p("mid.ll"), "w").write(ir)
            subprocess.run(["opt", "-passes=function(early-cse,dce),globaldce", p("mid.ll"), "-S", "-o", p("out.ll")], check=True)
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
