#!/usr/bin/env python3
"""Convert tulip.adt into a TOPAZ_MIXED / SWEET-compatible ADT for lavender-16k-mixed.

Usage: python3 tools/mkadt_tulip_mixed.py [--ram4g] [--ramtop HEX] [--bt] [--baseband] IN.adt OUT.adt

--ram4g: the 4 GB tulip has DRAM at 0x80000000-0xffffffff and 0x100000000+, nothing at 0x40000000.
The wide span then starts at 0x80000000; the carve-outs, splash framebuffer, ramoops and GPU pool sit at the
same addresses, so the hole is the same.
--ramtop: where the span ends (default 0xfeac0000, the end of the 3 GB layout). The 4 GB tulip's Linux sees
System RAM up to 0x17e4bffff (/proc/iomem: a0400000-17e4bffff), so --ramtop 0x17e4c0000 gives iOS the RAM
above 4 GB too. The drivers' DMA buffers that need 32-bit addresses ask for them (physical mask 0xfffff000);
the GPU, eMMC and USB take 36/64-bit addresses.
--bt: arm-io/uart1/bluetooth as on the iPhone X (tools/d22ap.adt) for bluetoothd, in place of the arm-io/bluetooth stub;
the kernel (bt=1, LavenderBT.cpp) puts the phone's address there.
"""
import struct
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adt


def u32(v):
    return struct.pack("<I", v)


def u64(*vals):
    return struct.pack("<%dQ" % len(vals), *vals)


def cstr(*strings):
    return b"".join(s.encode() + b"\0" for s in strings)


def put(node, key, value):
    for i, (k, flag, _v) in enumerate(node.props):
        if k == key:
            node.props[i] = (k, flag, value)
            return
    node.props.append((key, 0, value))


def child(node, name):
    return next((c for c in node.children if c.name == name), None)


def main():
    ram4g = "--ram4g" in sys.argv[1:]
    if ram4g:
        sys.argv.remove("--ram4g")
    ram_top = 0xfeac0000
    if "--ramtop" in sys.argv[1:]:
        i = sys.argv.index("--ramtop")
        ram_top = int(sys.argv[i + 1], 0)
        del sys.argv[i:i + 2]
    bt = "--bt" in sys.argv[1:]
    if bt:
        sys.argv.remove("--bt")
    baseband = "--baseband" in sys.argv[1:]
    if baseband:
        sys.argv.remove("--baseband")
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} [--ram4g] [--ramtop HEX] [--bt] [--baseband] IN.adt OUT.adt", file=sys.stderr)
        sys.exit(1)

    root, _ = adt.parse(open(sys.argv[1], "rb").read())

    # 1. Root compatible & target-type for SweetPE (ios-topaz / ios-lavender)
    is_w750 = any(k == "model" and b"iPhone10,1" in v for k, _f, v in root.props)
    if is_w750:
        put(root, "compatible", cstr("D20AP", "iPhone10,1", "xiaomi,lavender", "xiaomi,sweet", "qcom,sdm660", "AppleARM") + b"\0")
        put(root, "target-type", cstr("D20"))
        put(root, "target-sub-type", cstr("D20AP"))
    else:
        put(root, "compatible", cstr("D22AP", "iPhone10,3", "xiaomi,lavender", "xiaomi,sweet", "qcom,sdm660", "AppleARM") + b"\0")
        put(root, "target-type", cstr("D22"))
        put(root, "target-sub-type", cstr("D22AP"))

    # 2. /chosen: wide-RAM (0x40000000..0xfeac0000) with single reserved hole + asmb SIP node
    chosen = child(root, "chosen")
    dram_base = 0x80000000 if ram4g else 0x40000000
    put(chosen, "dram-base", u64(dram_base))
    if ram_top & 0x3fff or ram_top <= 0xb1000000:
        raise SystemExit(f"--ramtop {ram_top:#x}: must be 16 KiB aligned and above the hole")
    put(chosen, "dram-size", u64(ram_top - dram_base))
    put(chosen, "tulip-ram-holes", u64(0x85600000, 0xb1000000))
    if child(chosen, "asmb") is None:
        asmb = adt.Node()
        asmb.props = [("name", 0, cstr("asmb")), ("lp-sip0", 0, u64(0x6f)), ("lp-sip1", 0, u32(1))]
        chosen.children.append(asmb)

    # 3. /cpus: Gold0..3 (0x100..0x103 'P') + Silver0..3 (0x000..0x003 'E')
    cpus = child(root, "cpus")
    nodes = [c for c in cpus.children if c.name.startswith("cpu")]
    by_mpidr = {struct.unpack("<I", n.prop("reg")[:4])[0]: n for n in nodes}

    ordered_specs = [
        (0, 0x100, True,  "running"),
        (1, 0x101, True,  "stopped"),
        (2, 0x102, True,  "stopped"),
        (3, 0x103, True,  "stopped"),
        (4, 0x000, False, "stopped"),
        (5, 0x001, False, "stopped"),
        (6, 0x002, False, "stopped"),
        (7, 0x003, False, "stopped"),
    ]

    new_children = [c for c in cpus.children if not c.name.startswith("cpu")]
    for idx, mpidr, is_gold, state in ordered_specs:
        n = by_mpidr.get(mpidr)
        if n is None:
            raise RuntimeError(f"Missing CPU node for MPIDR {mpidr:#x} in input ADT")
        put(n, "name", f"cpu{idx}\0".encode())
        put(n, "cpu-id", u32(idx))
        put(n, "cluster-id", u32(0 if is_gold else 1))
        put(n, "cluster-type", u32(ord("P") if is_gold else ord("E")))
        put(n, "die-cluster-id", u32(0 if is_gold else 1))
        put(n, "cluster-core-id", u32(mpidr & 0xff))
        put(n, "l2-cache-id", u32(0 if is_gold else 1))
        put(n, "state", state.encode() + b"\0")
        put(n, "clock-frequency", u32(1804800000 if is_gold else 1612800000))
        put(n, "compatible", b"qcom,kryo260\0qcom,kryo470\0ARM,v8\0\0")
        new_children.append(n)
    cpus.children = new_children

    # 4. /arm-io -> sweet-io + sweet,display
    arm_io = child(root, "arm-io")
    if arm_io is not None:
        put(arm_io, "device_type", cstr("sweet-io"))
        put(arm_io, "compatible", cstr("sweet-io", "arm-io") + b"\0")
        disp0 = child(arm_io, "disp0")
        if disp0 is not None:
            put(disp0, "compatible", cstr("sweet,display"))
        if bt:
            # as ios-lavender's mkadt.py --bt. Not copied: the iPhone's address, GPIO/PMU functions, phandle, syscfg data
            d22, _ = adt.parse(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "d22ap.adt"), "rb").read())
            src = child(child(child(d22, "arm-io"), "uart1"), "bluetooth")
            props = [("name", 0, cstr("bluetooth"))]
            props += [(k, 0, v) for k, flag, v in src.props if not flag and not k.startswith("function-") and
                      k not in ("name", "AAPL,phandle", "local-mac-address")]
            props.append(("local-mac-address", 0, bytes(6)))
            uart1 = [("name", 0, cstr("uart1")), ("compatible", 0, cstr("uart-1,lavender")), ("device_type", 0, cstr("uart"))]
            arm_io.children = [c for c in arm_io.children if c.name != "bluetooth"]
            nodes = [adt.Node(), adt.Node()]
            nodes[0].props, nodes[0].children = uart1, [nodes[1]]
            nodes[1].props, nodes[1].children = props, []
            arm_io.children.append(nodes[0])

    # 5. /vince-fbcon -> /sweet-fbcon
    fbcon = child(root, "vince-fbcon")
    if fbcon is not None:
        put(fbcon, "name", cstr("sweet-fbcon"))

    # 6. /tulip-sdhci -> /sweet-ufs (qcom,sdhci-msm-v5)
    for cname in ("tulip-sdhci", "vince-sdhci"):
        sdhci = child(root, cname)
        if sdhci is not None:
            put(sdhci, "name", cstr("sweet-ufs"))
            put(sdhci, "compatible", cstr("qcom,sdhci-msm-v5"))
            put(sdhci, "reg", u64(0x0c0c4000, 0x1000, 0x0c0c5000, 0x1000))

    # 7. /product: force sRGB gamut (iPhone X P3 causes WebKit.GPU 2-plane format 35 mismatch -> black Safari)
    product = child(root, "product")
    if product is not None:
        put(product, "artwork-display-gamut", cstr("sRGB"))

    # 8. /baseband (--baseband): launchd loads the cellular CommCenter job only when this node exists, and
    # libTelephonyBaseband reads its "config" timings. As ios-lavender's mkadt.py --baseband: no function-* and no
    # interrupts (they point at Apple's GPIO/PMU nodes); device-imei is the zero placeholder.
    if baseband:
        d22, _ = adt.parse(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "d22ap.adt"), "rb").read())
        keep = ("device_type", "compatible", "config", "class", "imeisv", "device-imei", "region-sku")
        node = adt.Node()
        node.props = [("name", 0, cstr("baseband"))]
        node.props += [(k, 0, v) for k, flag, v in child(d22, "baseband").props if k in keep]
        node.children = []
        root.children.append(node)

    blob = adt.serialize(root)
    open(sys.argv[2], "wb").write(blob)
    print(f"[+] {sys.argv[2]}: {len(blob)} bytes, SWEET/TOPAZ_MIXED ready (Gold0=0x100 running)")


if __name__ == "__main__":
    main()
