#!/usr/bin/env python3
"""A render pass captured on the phone (LVMetalCapture.m, boot-args lv_metal_capp / lv_metal_cap).

lvcap.py FILE                 the pass and one line for each draw
lvcap.py FILE draw N          everything of draw N: states, vertices, indices, buffers
lvcap.py FILE tex DIR         the textures and targets as PNG files (8-bit and depth/stencil ones)
lvcap.py FILE blits [ID]      what filled the textures (or the one of that id) since the program began
"""
import json
import struct
import sys
import zlib

FMT = {}
for i, (n, c, size, code, norm) in enumerate([
    ("uchar", 1, 1, "B", 0), ("char", 1, 1, "b", 0), ("ucharN", 1, 1, "B", 255.0), ("charN", 1, 1, "b", 127.0),
    ("ushort", 1, 2, "H", 0), ("short", 1, 2, "h", 0), ("ushortN", 1, 2, "H", 65535.0), ("shortN", 1, 2, "h", 32767.0),
    ("half", 1, 2, "e", 0), ("float", 1, 4, "f", 0), ("int", 1, 4, "i", 0), ("uint", 1, 4, "I", 0)]):
    # MTLVertexFormat: 2, 3, 4 components in a row; float (28), int (32) and uint (36) begin with one
    base = {"uchar": 1, "char": 4, "ucharN": 7, "charN": 10, "ushort": 13, "short": 16, "ushortN": 19, "shortN": 22, "half": 25}.get(n)
    if base is not None:
        for k in range(3):
            FMT[base + k] = (n + str(k + 2), str(k + 2) + code, norm)
    else:
        base = {"float": 28, "int": 32, "uint": 36}[n]
        for k in range(4):
            FMT[base + k] = (n + str(k + 1), str(k + 1) + code, norm)
CMP = ["never", "less", "equal", "lequal", "greater", "notequal", "gequal", "always"]
SOP = ["keep", "zero", "replace", "incr", "decr", "invert", "incrw", "decrw"]


class Cap:
    def __init__(self, path):
        self.blobs, self.passes, self.draws, self.texs, self.blits = [], [], [], [], []
        d = open(path, "rb").read()
        at = 0
        while at + 8 <= len(d):
            tag, size = d[at:at + 4], struct.unpack_from("<I", d, at + 4)[0]
            body = d[at + 8:at + 8 + size]
            at += 8 + size
            if tag == b"BLOB":
                self.blobs.append(body)
            else:
                j = json.loads(body)
                {"pass": self.passes, "draw": self.draws, "tex": self.texs, "blit": self.blits}[j["t"]].append(j)

    def attrs(self, dr):
        a = bytes(dr["attr"])
        out = {}
        for i in range(len(a) // 16):
            fmt, vb, _, off, stride, step = struct.unpack_from("<BBHIII", a, i * 16)
            if fmt:
                out[i] = (fmt, vb, off, stride, step)
        return out

    def vertex(self, dr, i):
        """vertex number i (an index's value): {attribute: components}"""
        out = {}
        for k, (fmt, vb, off, stride, step) in self.attrs(dr).items():
            b = self.blobs[dr["vb"][vb]["blob"]] if dr["vb"][vb]["blob"] >= 0 else b""
            name, code, norm = FMT.get(fmt, ("?", "4B", 0))
            at = off + stride * (0 if step else i + dr["basev"])
            if at + struct.calcsize("<" + code) > len(b):
                out[k] = None
                continue
            v = struct.unpack_from("<" + code, b, at)
            out[k] = tuple(max(x / norm, -1.0) for x in v) if norm else v
        return out

    def indices(self, dr):
        if dr["iblob"] < 0:
            return list(range(dr["start"], dr["start"] + dr["count"]))
        b = self.blobs[dr["iblob"]]
        return list(struct.unpack("<%d%s" % (len(b) // dr["isize"], "I" if dr["isize"] == 4 else "H"), b))

    @staticmethod
    def blend(dr):
        b = dr["blend"]
        out = []
        for i in range(8):
            e = b[i * 8:i * 8 + 8]
            if len(e) == 8 and (e[0] or e[1]):
                out.append("rt%d mask %x%s" % (i, e[1], " op %d/%d %d,%d %d,%d" % tuple(e[2:8]) if e[0] else ""))
        return "; ".join(out)

    @staticmethod
    def depth(dr):
        d = dr["dss"]
        if len(d) < 16:
            return "no tests"
        s = "z %s%s" % (CMP[d[0] & 7], " write" if d[1] else "")
        for i, n in ((0, "front"), (1, "back")):
            on, cmp_, fail, zfail, ok, rm, wm = d[2 + i * 7:9 + i * 7]
            if on:
                s += " | %s %s ref %d fail %s zfail %s pass %s r%02x w%02x" % (n, CMP[cmp_ & 7], dr["ref"][i], SOP[fail & 7],
                                                                              SOP[zfail & 7], SOP[ok & 7], rm, wm)
        return s


def png(path, w, h, rgb):
    raw = b"".join(b"\0" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) +
                           chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


def main():
    c = Cap(sys.argv[1])
    cmd = sys.argv[2] if len(sys.argv) > 2 else ""
    if cmd == "draw":
        dr = c.draws[int(sys.argv[3])]
        for k, v in dr.items():
            if k not in ("attr", "blend", "dss", "vs", "fs"):
                print("%-8s %s" % (k, json.dumps(v)))
        print("blend   ", c.blend(dr))
        print("depth   ", c.depth(dr))
        ix = c.indices(dr)
        print("indices ", ix[:36])
        seen = []
        for i in ix:
            if i not in seen and i not in (0xffff, 0xffffffff):
                seen.append(i)
            if len(seen) == 12:
                break
        for i in seen:
            print("  v%-6d" % i, {k: tuple(round(x, 5) for x in v) if v else v for k, v in c.vertex(dr, i).items()})
        for st in ("vs", "fs"):
            for i, p in enumerate(dr[st]["ptr"]):
                b = c.blobs[p["blob"]] if p["blob"] >= 0 else b""
                n = min(len(b), 400) // 4
                f, u = struct.unpack_from("<%df" % n, b), struct.unpack_from("<%dI" % n, b)
                print("%s arg %d: slot %d offset %d of %d" % (st, i, p["slot"], p["off"], p["len"]))
                for r in range(0, n, 8):
                    print("   +%-4d" % (r * 4), " ".join("%.5g" % x if 1e-6 < abs(x) < 1e7 or x == 0 else "#%x" % y
                                                         for x, y in zip(f[r:r + 8], u[r:r + 8])))
            print(st, "textures", dr[st]["tex"])
        return
    if cmd == "blits":
        t0 = c.blits[0]["at"] if c.blits else 0
        for b in c.blits:
            if len(sys.argv) < 4 or sys.argv[3] in (b["to"], b["from"], b.get("tex")):
                print("%9.4f %-7s -> %s <- %-12s %-32s of %-22s fmt %-3d sum %-9d nonzero %d" % (
                    b["at"] - t0, b["what"], b["to"], b["from"], b["box"], b["size"], b["fmt"], b["sum"], b["some"]),
                    " ".join("%s %s" % (k, b[k]) for k in ("level", "slice", "off", "row", "image", "len", "tex") if k in b))
        return
    if cmd == "tex":
        for n, t in enumerate(c.texs):
            print(json.dumps(t))
            if t["blob"] < 0:
                continue
            b, w, h, f = c.blobs[t["blob"]], t["w"], t["h"], t["fmt"]
            path = "%s/%02d-%s-%s.png" % (sys.argv[3], n, t["kind"], t["id"][2:])
            if f in (70, 71):
                rgb = b"".join(b[i:i + 3] for i in range(0, len(b), 4))
            elif f in (80, 81):
                rgb = b"".join(b[i:i + 3][::-1] for i in range(0, len(b), 4))
            elif f in (1, 10):
                rgb = b"".join(bytes((x, x, x)) for x in b)
            elif f in (30,):
                rgb = b"".join(b[i:i + 2] + b"\0" for i in range(0, len(b), 2))
            elif f == 260:
                rgb = bytearray()
                for z, s in struct.iter_unpack("<fI", b):
                    v = max(0, min(255, int(z * 255)))
                    s &= 255
                    rgb += bytes((v, s * 37 & 255, s * 91 & 255))
                rgb = bytes(rgb)
            else:
                continue
            png(path, w, h, rgb)
        return
    for p in c.passes:
        print(json.dumps(p))
    for dr in c.draws:
        p = "%3d %-46s prim %d n %-5d inst %d v %d-%d base %d" % (dr["n"], dr["name"].split(" / ")[0].split("::")[-1], dr["prim"], dr["count"],
                                                                dr["inst"], dr["lo"], dr["hi"], dr["basev"])
        print(p, "| idx %d@%d/%d" % (dr["isize"], dr["ioff"], dr["ilen"]), "| vb", ["%d/%d" % (v["off"], v["len"]) for v in dr["vb"]],
              "| sc", dr["sc"] if dr["sc"][2] else "-", "| cull", dr["cull"], "ccw", dr["ccw"], "| bias", dr["bias"], "|", c.depth(dr), "|", c.blend(dr),
              "| CHANGED" if dr["changed"] else "")
    print(len(c.draws), "draws,", len(c.texs), "textures")


if __name__ == "__main__":
    main()
