#!/usr/bin/env python3
"""Pack an XNU Mach-O kernel + ADT into a bootable payload for Vince Boot Shim.

  mkpayload_vince.py KERNEL ADT OUT [--cmdline "..."] [--ramdisk IMAGE]

Adapted from upstream mkpayload.py for Xiaomi Redmi 5 Plus (vince / MSM8953):
- Magic: VINCEXNU (or SWEETXNU)
- Resolves LC_DYLD_CHAINED_FIXUPS so the kernel is pre-rebased at unslid VAs
- Physical RAM base: 0xa0000000 (1.5 GB contiguous upper DRAM on MSM8953)
- Places ADT and boot_args behind the highest kernel segment
"""
import argparse
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adt  # noqa: E402

LC_SEGMENT_64, LC_UNIXTHREAD, LC_DYLD_CHAINED_FIXUPS = 0x19, 0x5, 0x80000034
PAGE = 0x1000  # 4KB granule alignment
BOOT_LINE_LENGTH = 608
CMDLINE = 0x48
SEG_TABLE = CMDLINE + BOOT_LINE_LENGTH  # 0x2a8


def parse_macho(buf):
    magic, cputype, cpusub, ftype, ncmds, sizeofcmds, flags, _ = struct.unpack_from('<8I', buf, 0)
    assert magic == 0xfeedfacf, 'not a 64-bit Mach-O'
    segs, entry, fixups = [], None, None
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', buf, off)
        if cmd == LC_SEGMENT_64:
            name = buf[off + 8:off + 24].split(b'\0')[0].decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<4Q', buf, off + 24)
            segs.append(dict(name=name, vmaddr=vmaddr, vmsize=vmsize, fileoff=fileoff, filesize=filesize))
        elif cmd == LC_UNIXTHREAD:
            flavor, count = struct.unpack_from('<II', buf, off + 8)
            # arm_thread_state64: x0..x28, fp, lr, sp, pc, cpsr
            entry, = struct.unpack_from('<Q', buf, off + 16 + 32 * 8)
        elif cmd == LC_DYLD_CHAINED_FIXUPS:
            fixups = struct.unpack_from('<II', buf, off + 8)
        off += size
    return dict(cputype=cputype, cpusub=cpusub & 0xff, segs=segs, entry=entry, fixups=fixups)


def decode(raw, fmt, image_base):
    if fmt in (2, 6):
        assert not raw >> 63, 'bind in kernel'
        target = raw & ((1 << 36) - 1)
        high8 = (raw >> 36) & 0xff
        nxt = (raw >> 51) & 0xfff
        if fmt == 6:
            target += image_base
        return target | (high8 << 56), nxt, 4
    if fmt == 8:
        target = raw & ((1 << 30) - 1)
        nxt = (raw >> 51) & 0xfff
        return image_base + target, nxt, 4
    if fmt in (1, 7, 9, 12):
        auth = raw >> 63
        nxt = (raw >> 51) & 0x7ff
        stride = 4 if fmt in (7, 12) else 8
        if auth:
            target = raw & 0xffffffff
        else:
            target = raw & ((1 << 43) - 1)
            target |= ((raw >> 43) & 0xff) << 56
        if fmt in (7, 9, 12) or auth:
            target += image_base
        return target, nxt, stride
    raise ValueError(f'unsupported chained pointer format {fmt}')


def apply_chained_fixups(buf, m):
    if not m['fixups']:
        return 0
    data_off, _ = m['fixups']
    _, starts_off, _, _, imports_count, _, _ = struct.unpack_from('<7I', buf, data_off)
    assert imports_count == 0, 'kernel has binds; only rebases are supported'
    image_base = m['segs'][0]['vmaddr']
    seg_count, = struct.unpack_from('<I', buf, data_off + starts_off)
    nfix = 0
    for i in range(seg_count):
        seg_info, = struct.unpack_from('<I', buf, data_off + starts_off + 4 + 4 * i)
        if not seg_info:
            continue
        base = data_off + starts_off + seg_info
        size, page_size, fmt, seg_offset, max_valid, page_count = struct.unpack_from('<IHHQIH', buf, base)
        starts = struct.unpack_from('<%dH' % page_count, buf, base + 22)
        seg = m['segs'][i]
        for p, start in enumerate(starts):
            if start == 0xffff:
                continue
            assert not start & 0x8000, 'DYLD_CHAINED_PTR_START_MULTI not supported'
            loc = seg['fileoff'] + p * page_size + start
            while True:
                raw, = struct.unpack_from('<Q', buf, loc)
                target, nxt, stride = decode(raw, fmt, image_base)
                struct.pack_into('<Q', buf, loc, target)
                nfix += 1
                if not nxt:
                    break
                loc += nxt * stride
    return nfix


def add_ramdisk_to_adt(adt_blob, phys, size):
    root, _ = adt.parse(adt_blob)
    chosen = next(c for c in root.children if c.name == 'chosen')
    mmap = next((c for c in chosen.children if c.name == 'memory-map'), None)
    if mmap is None:
        mmap = adt.Node()
        mmap.props = [('name', 0, b'memory-map\0')]
        chosen.children.append(mmap)
    assert mmap.prop('RAMDisk') is None, 'ADT already has a RAMDisk'
    mmap.props.append(('RAMDisk', 0, struct.pack('<2Q', phys, size)))
    return adt.serialize(root)


def add_trustcache_to_adt(adt_blob, phys, size):
    """arm_vm_prot_init reads /chosen/memory-map/TrustCache as a DTMemoryMapRange
    {paddr, length} and phystokv()'s the paddr; an all-zero placeholder panics
    with "illegal PA: 0" (arm_vm_init.c:385). This installs the true range."""
    root, _ = adt.parse(adt_blob)
    chosen = next(c for c in root.children if c.name == 'chosen')
    mmap = next((c for c in chosen.children if c.name == 'memory-map'), None)
    if mmap is None:
        mmap = adt.Node()
        mmap.props = [('name', 0, b'memory-map\0')]
        chosen.children.append(mmap)
    old = next((p for p in mmap.props if p[0] == 'TrustCache'), None)
    if old is not None:
        mmap.props.remove(old)
    mmap.props.append(('TrustCache', 0, struct.pack('<2Q', phys, size)))
    return adt.serialize(root)


def add_fw_to_adt(adt_blob, phys, size):
    """TULIP 0476: the GPU firmware archive, found by bsd/dev/tulip_gpu.c as /chosen/memory-map/TulipFW
    {paddr, length}. Not named RAMDisk, so XNU does not make an md device of it."""
    root, _ = adt.parse(adt_blob)
    chosen = next(c for c in root.children if c.name == 'chosen')
    mmap = next((c for c in chosen.children if c.name == 'memory-map'), None)
    if mmap is None:
        mmap = adt.Node()
        mmap.props = [('name', 0, b'memory-map\0')]
        chosen.children.append(mmap)
    assert mmap.prop('TulipFW') is None, 'ADT already has TulipFW'
    mmap.props.append(('TulipFW', 0, struct.pack('<2Q', phys, size)))
    return adt.serialize(root)


def fw_archive(folder):
    """GPU firmware from the phone (proprietary: never committed, never in the CI kernel).

      0x00 char[8] "TULIPFW1", u32 count, u32 zone_off (0), u32 zone_size (0), u32 0
      0x18 count x { char name[24]; u32 off; u32 size }
    Files start on 4 KB boundaries. Names as the kernel asks for them: zap.mdt, zap.bNN, a530_pm4.fw,
    a530_pfp.fw (rename the phone's a5xx zap files to zap.* when packing).
    """
    names = sorted(n for n in os.listdir(folder) if os.path.isfile(os.path.join(folder, n)))
    if not names or len(names) > 64:
        raise SystemExit(f'--fw: {len(names)} files in {folder}')
    off, table, blobs = PAGE, b'', b''
    for name in names:
        if len(name.encode()) > 23:
            raise SystemExit(f'--fw: name too long: {name}')
        data = open(os.path.join(folder, name), 'rb').read()
        table += struct.pack('<24sII', name.encode(), off, len(data))
        blob = data + b'\0' * (-len(data) % PAGE)
        blobs += blob
        off += len(blob)
    head = struct.pack('<8sIIII', b'TULIPFW1', len(names), 0, 0, 0) + table
    assert len(head) <= PAGE
    return head.ljust(PAGE, b'\0') + blobs, names


def adt_dram(adt_blob):
    root, _ = adt.parse(adt_blob)
    chosen = next(c for c in root.children if c.name == 'chosen')
    return (struct.unpack('<Q', chosen.prop('dram-base'))[0],
            struct.unpack('<Q', chosen.prop('dram-size'))[0])


def build(kernel_path, adt_path, cmdline, ramdisk_path=None, trustcache_path=None, fw_dir=None):
    buf = bytearray(open(kernel_path, 'rb').read())
    m = parse_macho(buf)
    nfix = apply_chained_fixups(buf, m)
    segs = [s for s in m['segs'] if s['vmsize']]
    text = m['segs'][0]
    assert text['name'] == '__TEXT' and text['fileoff'] == 0

    # vince/prelink: __PRELINK_TEXT and friends live BELOW __TEXT. The XNU
    # arm_vm_prot_init granular helper rejects any VA outside
    # [virt_base, virt_base + size), so the payload's virt_base must cover
    # the lowest segment, not just __TEXT. (QEMU-verified: the old
    # __TEXT-based base produced "illegal VA: 0xfffffff00427c000" panics.)
    virt_base = min(s['vmaddr'] for s in segs) & ~(0x2000000 - 1)
    kernel_end = max(s['vmaddr'] + s['vmsize'] for s in segs)
    kernel_end = (kernel_end + PAGE - 1) & ~(PAGE - 1)

    adt_blob = open(adt_path, 'rb').read()
    phys_base, mem_size = adt_dram(adt_blob)
    pieces = [(s['vmaddr'], s['vmsize'], buf[s['fileoff']:s['fileoff'] + s['filesize']]) for s in segs]
    ramdisk = None

    if ramdisk_path:
        image = open(ramdisk_path, 'rb').read()
        rd_size = (len(image) + PAGE - 1) & ~(PAGE - 1)
        rd_va = kernel_end
        kernel_end = rd_va + rd_size
        rd_pa = rd_va - virt_base + phys_base
        pieces.append((rd_va, rd_size, image))
        adt_blob = add_ramdisk_to_adt(adt_blob, rd_pa, rd_size)
        ramdisk = (hex(rd_pa), hex(rd_size))

    fw = None
    if fw_dir:
        blob, names = fw_archive(fw_dir)
        fw_size = len(blob)
        fw_va = kernel_end
        kernel_end = fw_va + fw_size
        fw_pa = fw_va - virt_base + phys_base
        pieces.append((fw_va, fw_size, blob))
        adt_blob = add_fw_to_adt(adt_blob, fw_pa, fw_size)
        fw = (hex(fw_pa), hex(fw_size), names)

    if trustcache_path:
        tc = open(trustcache_path, 'rb').read()
        tc_size = (len(tc) + PAGE - 1) & ~(PAGE - 1)
        tc_va = kernel_end
        kernel_end = tc_va + tc_size
        tc_pa = tc_va - virt_base + phys_base
        pieces.append((tc_va, tc_size, tc))
        adt_blob = add_trustcache_to_adt(adt_blob, tc_pa, tc_size)
        trustcache = (hex(tc_pa), hex(tc_size))
    else:
        trustcache = None

    hdr_size = SEG_TABLE + 32 * len(pieces)
    out = bytearray(hdr_size)
    seg_table = []
    for vmaddr, vmsize, data in pieces:
        off = len(out)
        out += data
        out += b'\0' * (-len(out) & 0xf)
        seg_table.append((vmaddr, vmsize, off, len(data)))
    adt_off = len(out)
    out += adt_blob
    out += b'\0' * (-len(out) & 0xf)

    # Magic: VINCEXNU
    struct.pack_into('<8sII', out, 0, b'VINCEXNU', 1, len(pieces))
    struct.pack_into('<7Q', out, 0x10, virt_base, m['entry'], adt_off, len(adt_blob), kernel_end,
                     phys_base, mem_size)
    cl = cmdline.encode()[:BOOT_LINE_LENGTH - 1]
    out[CMDLINE:CMDLINE + len(cl)] = cl
    for i, t in enumerate(seg_table):
        struct.pack_into('<4Q', out, SEG_TABLE + 32 * i, *t)

    info = dict(cputype=hex(m['cputype']), cpusub=m['cpusub'], fixups=nfix, virt_base=hex(virt_base),
                entry=hex(m['entry']), kernel_end=hex(kernel_end), phys_base=hex(phys_base),
                mem_size=hex(mem_size), ramdisk=ramdisk, trustcache=trustcache, fw=fw, size=len(out),
                segs=[(s['name'], hex(s['vmaddr']), hex(s['vmsize'])) for s in segs])
    return bytes(out), info


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description='Package Vince XNU kernel + ADT into payload')
    ap.add_argument('kernel', help='Path to kernel.development.vince Mach-O')
    ap.add_argument('adt', help='Path to vince.adt')
    ap.add_argument('out', help='Output payload path (e.g. artifacts/vince.payload)')
    ap.add_argument('--cmdline', default='serial=3 cpumask=0xff keepsyms=1 -enable_kprintf_spam -noprogress wdt=-1 wdt_test=no_user_check sweettouch=0 sweetkeys=0')
    ap.add_argument('--ramdisk', help='Optional root image for md0')
    ap.add_argument('--trustcache', help='Optional static trust cache (installed behind the kernel and announced in /chosen/memory-map/TrustCache)')
    ap.add_argument('--fw', help='Folder of GPU firmware from the phone (TULIP 0476: tulipgpu=8 and up); '
                    'installed behind the kernel and announced in /chosen/memory-map/TulipFW')
    a = ap.parse_args()
    blob, info = build(a.kernel, a.adt, a.cmdline, a.ramdisk, a.trustcache, a.fw)
    open(a.out, 'wb').write(blob)
    print(f"[+] Vince XNU Payload written to {a.out} ({len(blob):,} bytes)")
    for k, v in info.items():
        if k != 'segs':
            print(f"  {k}: {v}")
    for s in info['segs']:
        print(f"  seg {s[0]}: {s[1]} (size: {s[2]})")
