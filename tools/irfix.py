#!/usr/bin/env python3
"""lavender: rewrite a metallib's functions so that Iridium (mtl2spv) can translate them.

Iridium types opaque pointers from where they come from and has no pointer arrays in function memory. Some kernels
(the camera's HDR fusion) keep their texture arguments in a local array and index it with a uniform, pick one of two
pointers with a select or a phi, or clear a local array with memset. Here, on the textual IR:
  - a load from a small local array at an index known only at run time reads every element and selects one;
  - a texture taken so is sampled through every element, the results are selected;
  - a load through a selected pointer is two loads and a select, through a phi of pointers a phi of loads;
  - memset(0) of a local array is a store of zero to each element;
then LLVM's own passes (sroa, early-cse, dce) take the local arrays away.

usage: irfix.py IN.metallib OUT.metallib fn1,fn2,...    (the named functions are rewritten, the rest kept)
needs llvm-dis, opt, llvm-as (--llvm 21 by default)
"""
import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile

PASSES = "function(sroa<preserve-cfg>,early-cse,sroa<preserve-cfg>,early-cse,dce)"


def name_values(body):
    """unnamed values and blocks (%12, 12:) get names, so that lines can be added anywhere"""
    out = []
    for fn in re.split(r"(?m)^(?=define )", body):
        if not fn.startswith("define "):
            out.append(fn)
            continue
        head, rest = fn.split("\n", 1)
        nargs = len(re.findall(r"%\d+(?=[,)])", head))
        fn = head + "\n" + f"{nargs}:\n" + rest
        fn = re.sub(r"%(\d+)\b", r"%v\1", fn)
        fn = re.sub(r"(?m)^(\d+):", r"v\1:", fn)
        out.append(fn)
    return "".join(out)


class Fix:
    def __init__(self, fn):
        self.lines = fn.split("\n")
        self.n = 0

    def new(self, stem):
        self.n += 1
        return f"%x{self.n}.{stem}"

    def defs(self):
        d = {}
        for i, l in enumerate(self.lines):
            m = re.match(r"\s+(%[\w.]+) = (.*)", l)
            if m:
                d[m.group(1)] = (i, m.group(2))
        return d

    def uses(self, v):
        pat = re.compile(re.escape(v) + r"(?![\w.])")
        return [i for i, l in enumerate(self.lines) if pat.search(l.split(" = ", 1)[1] if re.match(r"\s+%[\w.]+ = ", l) else l)]

    def sub(self, line, a, b):
        return re.sub(re.escape(a) + r"(?![\w.])", lambda _m: b, line)

    def memsets(self):
        d = self.defs()
        out = []
        for l in self.lines:
            m = re.search(r"call void @llvm\.memset\.p0\.i64\(ptr [^%]*(%[\w.]+), i8 0, i64 (\d+),", l)
            if not m:
                out.append(l)
                continue
            p, size = m.group(1), int(m.group(2))
            while True:                                 # behind bitcasts / geps at 0
                q = d[p][1]
                mm = re.match(r"bitcast ptr (%[\w.]+) to ptr", q) or \
                    re.match(r"getelementptr inbounds .*?, ptr (%[\w.]+)(?:, i64 0)+$", q)
                if not mm:
                    break
                p = mm.group(1)
            a = re.match(r"alloca \[(\d+) x (.+?)\], align", d[p][1])
            if not a:
                raise SystemExit(f"memset of {d[p][1]}")
            cnt, ty = int(a.group(1)), a.group(2)
            bits = {"half": 2, "float": 4, "i32": 4, "i16": 2}
            v = re.match(r"<(\d+) x (\w+)>$", ty)
            esz = bits[v.group(2)] * (4 if v.group(1) == "3" else int(v.group(1))) if v else bits[ty]
            if cnt * esz != size:
                raise SystemExit(f"memset {size} of [{cnt} x {ty}]")
            for k in range(cnt):
                g = self.new("z")
                out.append(f"  {g} = getelementptr inbounds [{cnt} x {ty}], ptr {p}, i64 0, i64 {k}")
                out.append(f"  store {ty} zeroinitializer, ptr {g}, align {min(esz, 4)}")
        self.lines = out

    def split_one(self):
        """one load (or gep) whose pointer is a select or a phi of pointers"""
        d = self.defs()
        for v, (i, q) in d.items():
            m = re.match(r"select (?:fast )?i1 ([^,]+), ptr((?: addrspace\(\d\))?) ([%@][\w.]+), ptr(?: addrspace\(\d\))? ([%@][\w.]+)", q)
            if m:
                cond, spc, a, b = m.groups()
                for u in self.uses(v):
                    l = self.lines[u]
                    r = re.match(r"(\s+)(%[\w.]+) = (load|getelementptr|bitcast) (.*)", l)
                    if not r:
                        raise SystemExit(f"select of pointers used by: {l.strip()}")
                    res = r.group(2)
                    one, two = self.new("a"), self.new("b")
                    la, lb = self.sub(l, v, a).replace(res + " =", one + " ="), self.sub(l, v, b).replace(res + " =", two + " =")
                    ty = re.match(r"load ((?:<[^>]*>)|[\w]+)", r.group(3) + " " + r.group(4)).group(1) if r.group(3) == "load" else "ptr" + spc
                    self.lines[u] = f"{la}\n{lb}\n  {res} = select i1 {cond}, {ty} {one}, {ty} {two}"
                self.lines[i] = ""
                return True
            m = re.match(r"phi ptr((?: addrspace\(\d\))?) (.*)", q)
            if m:
                spc = m.group(1)
                inc = re.findall(r"\[ ([%@][\w.]+), %([\w.]+) \]", m.group(2))
                for u in self.uses(v):
                    l = self.lines[u]
                    r = re.match(r"(\s+)(%[\w.]+) = (load|getelementptr|bitcast) (.*)", l)
                    if not r:
                        raise SystemExit(f"phi of pointers used by: {l.strip()}")
                    res, rest = r.group(2), r.group(3) + " " + r.group(4)
                    if r.group(3) == "load" and spc != " addrspace(2)":
                        raise SystemExit(f"load through a phi of non-constant pointers: {l.strip()}")
                    others = [o for o in re.findall(r"%[\w.]+", self.sub(rest, v, "")) if o in d]
                    if others:
                        raise SystemExit(f"phi of pointers, gep with {others}")
                    ty = re.match(r"load ((?:<[^>]*>)|[\w]+)", rest).group(1) if r.group(3) == "load" else "ptr" + spc
                    ins = []
                    for p, blk in inc:
                        o = self.new("p")
                        self.before_end(blk, f"  {o} = {self.sub(rest, v, p)}")
                        ins.append(f"[ {o}, %{blk} ]")
                    self.lines[u] = ""
                    self.lines[i] += f"\n  {res} = phi {ty} " + ", ".join(ins)
                self.lines[i] = self.lines[i].split("\n", 1)[1]
                return True
        return False

    def before_end(self, blk, text):
        i = next(k for k, l in enumerate(self.lines) if re.match(re.escape(blk) + r":", l.lstrip("\n")))
        while not re.match(r"\s+(br|switch|ret|unreachable)\b", self.lines[i]):
            i += 1
        self.lines[i] = text + "\n" + self.lines[i]

    def arrays(self):
        """loads at a run-time index of a local array"""
        d = self.defs()
        geps = []
        for v, (i, q) in d.items():
            m = re.match(r"getelementptr inbounds \[(\d+) x (.+?)\], ptr (%[\w.]+), i64 0, i64 (%[\w.]+)(, i32 0)?$", q)
            if m and d.get(m.group(3), (0, ""))[1].startswith("alloca") and int(m.group(1)) <= 8:
                geps.append((v, i, m))
        for v, i, m in geps:
            cnt, ty, arr, idx, sfx = int(m.group(1)), m.group(2), m.group(3), m.group(4), m.group(5) or ""
            us = self.uses(v)
            if any(re.search(r"\bstore\b", self.lines[u]) for u in us):
                continue                                # a write at a run-time index stays
            text = []
            el = []
            for k in range(cnt):
                g = self.new("e")
                el.append(g)
                text.append(f"  {g} = getelementptr inbounds [{cnt} x {ty}], ptr {arr}, i64 0, i64 {k}{sfx}")
            conds = []
            for k in range(cnt - 1):
                c = self.new("is")
                conds.append(c)
                text.append(f"  {c} = icmp eq i64 {idx}, {k}")
            for u in us:
                l = self.lines[u]
                r = re.match(r"(\s+)(%[\w.]+) = load (ptr addrspace\(1\)|<[^>]*>|\w+), ptr (%[\w.]+)(.*)", l)
                if not r:
                    raise SystemExit(f"array element used by: {l.strip()}")
                res, lty = r.group(2), r.group(3)
                vals, new = [], []
                for k in range(cnt):
                    o = self.new("l")
                    vals.append(o)
                    new.append(f"  {o} = load {lty}, ptr {el[k]}" + re.sub(r", !.*", "", r.group(5)))
                if lty.startswith("ptr"):
                    for w in self.uses(res):
                        self.texture_use(w, res, vals, conds)
                else:
                    self.choose(new, res, lty, vals, conds)
                self.lines[u] = "\n".join(new)
            self.lines[i] = "\n".join(text)
        return bool(geps)

    def choose(self, out, res, ty, vals, conds):
        cur = vals[-1]
        for k in range(len(vals) - 2, -1, -1):
            o = res if k == 0 else self.new("s")
            out.append(f"  {o} = select i1 {conds[k]}, {ty} {vals[k]}, {ty} {cur}")
            cur = o

    def texture_use(self, w, tex, vals, conds):
        l = self.lines[w]
        r = re.match(r"(\s+)(%[\w.]+) = ((?:tail )?call .*)", l)
        if not r:
            raise SystemExit(f"texture from an array used by: {l.strip()}")
        res, call = r.group(2), r.group(3)
        new, outs = [], []
        for t in vals:
            o = self.new("t")
            outs.append(o)
            new.append(f"  {o} = {self.sub(call, tex, t)}")
        ty = re.match(r"(?:tail )?call (?:fast )?(\{ .*? \}|<[^>]*>|\w+) @", call).group(1)
        if ty.startswith("{"):
            vty = ty[2:-2].rsplit(",", 1)[0]
            for u in self.uses(res):
                m = re.match(r"(\s+)(%[\w.]+) = extractvalue " + re.escape(ty) + r" %[\w.]+, 0", self.lines[u])
                if not m:
                    raise SystemExit(f"sample result used by: {self.lines[u].strip()}")
                ex, part = [], []
                for o in outs:
                    e = self.new("v")
                    part.append(e)
                    ex.append(f"  {e} = extractvalue {ty} {o}, 0")
                self.choose(ex, m.group(2), vty, part, conds)
                self.lines[u] = "\n".join(ex)
        else:
            self.choose(new, res, ty, outs, conds)
        self.lines[w] = "\n".join(new)

    def settle(self):
        self.lines = "\n".join(l for l in self.lines if l != "").split("\n")

    def run(self):
        self.memsets()
        self.settle()
        while self.split_one():
            self.settle()
        self.arrays()
        self.settle()
        return "\n".join(self.lines)


def rewrite(bc, llvm):
    with tempfile.TemporaryDirectory() as t:
        p = lambda n: os.path.join(t, n)
        open(p("in.bc"), "wb").write(bc)
        subprocess.run([f"llvm-dis-{llvm}", p("in.bc"), "-o", p("in.ll")], check=True)
        ir = open(p("in.ll")).read()
        triple = re.search(r'(?m)^target triple = .*$', ir).group(0)
        ir = name_values(ir.replace(triple, "; triple"))
        parts = re.split(r"(?m)^(?=define )", ir)
        done = []
        for f in parts:
            if not f.startswith("define "):
                done.append(f)
                continue
            end = f.index("\n}\n") + 3
            done.append(Fix(f[:end]).run() + f[end:])
        open(p("mid.ll"), "w").write("".join(done))
        if os.environ.get("IRFIX_KEEP"):
            open(os.environ["IRFIX_KEEP"], "w").write("".join(done))
        subprocess.run([f"opt-{llvm}", "-passes=" + PASSES, p("mid.ll"), "-S", "-o", p("out.ll")], check=True)
        ir = open(p("out.ll")).read()
        ir = re.sub(r"(?m)^target datalayout = .*$", lambda m: m.group(0) + "\n" + triple, ir)
        open(p("out.ll"), "w").write(ir)
        subprocess.run([f"llvm-as-{llvm}", p("out.ll"), "-o", p("out.bc")], check=True)
        return open(p("out.bc"), "rb").read()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("functions")
    ap.add_argument("--llvm", default="21")
    a = ap.parse_args()
    want = set(a.functions.split(","))
    d = bytearray(open(a.src, "rb").read())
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
            try:
                bc = rewrite(bytes(d[bc_off + off:bc_off + off + size]), a.llvm)
            except SystemExit as e:
                print(f"{name}: {e}", file=sys.stderr)
                p += sz
                continue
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
    open(a.dst, "wb").write(d)


main()
