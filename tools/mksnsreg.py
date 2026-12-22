"""Build the sensors registry image the kernel serves to the ADSP (xnu patch 1290, SNS_REG2 service 0x10f).

On Android, sensors.qti creates /persist/sensors/sns.reg from its compiled-in layout (groups and items) and the
defaults in /vendor/etc/sensors/sensor_def_qcomdev.conf. We never read persist; this tool does the same from the
vendor partition: the layout from the sensors.qti binary, the values from the conf (everything else 0).

Inputs and output are local only (vendor files, not ours): the output goes to the payload's firmware folder
(downloads/gpu-fw/sns.reg, mkpayload.py --fw), the kernel finds it with lavender_fw("sns.reg").

Output format (little endian):
  0x00 char[8] "LVSNSREG", u32 ngroups, u32 nitems, u32 data_off, u32 data_size
  0x18 ngroups x { u16 group_id, u16 size, u32 offset }      (offset into data)
       nitems  x { u16 item_id, u16 size, u32 offset }
  data_off: registry image

Layout in sensors.qti (lavender V12.5): item table of 20-byte entries { u32 type, u32 offset, u32 ver_major,
u32 ver_minor, u32 item_id }, followed by the group table of 6-byte entries { u16 size, u16 offset, u16 group_id }.
Found by searching the item entries for 700/701/702 (accel axis items).

Values Android gets from the factory calibration in persist (not in the conf) are set with --set ITEM=VALUE; the
lavender default is 106=100 (SNS_REG_ITEM_ALP_ALS_FACTOR, percent: with 0 the calibrated light data is always
0 lux).

tulip: --factory SNS.REG starts from the phone's own registry (/mnt/vendor/persist/sensors/sns.reg, read with adb root):
the same layout with this phone's calibration (scales, gyroscope and magnetometer bias, proximity thresholds), which the
conf does not have. The file stays local.

usage: python mksnsreg.py sensors.qti sensor_def_qcomdev.conf out/sns.reg [--hardware sdm660] [--factory SNS.REG]
       [--set ITEM=VALUE ...]
"""
import argparse
import struct
import sys
from pathlib import Path


def find_items(b):
    """Start of the item table: the entry layout is {type, offset, vmaj, vmin, id}."""
    pat = struct.pack('<I', 700)
    i = b.find(pat)
    while i >= 0:
        if struct.unpack_from('<I', b, i + 20)[0] == 701 and struct.unpack_from('<I', b, i + 40)[0] == 702:
            e = i - 16                                  # entry of item 700
            s = e
            while s >= 20:
                t, off, vmaj, vmin, iid = struct.unpack_from('<5I', b, s - 20)
                if t > 32 or vmaj > 16 or vmin > 1000 or off > 0x100000 or iid > 0x10000:
                    break
                s -= 20
            n = e
            while n + 20 <= len(b):
                t, off, vmaj, vmin, iid = struct.unpack_from('<5I', b, n)
                if t > 32 or vmaj > 16 or vmin > 1000 or off > 0x100000 or iid > 0x10000:
                    break
                n += 20
            return s, n
        i = b.find(pat, i + 1)
    raise SystemExit('item table not found')


def read_groups(b, at):
    """Group table right after the item table: { u16 size, u16 offset, u16 group_id }, first group at offset 0."""
    size, off, gid = struct.unpack_from('<3H', b, at)
    if off != 0 or not 0 < size <= 256:
        raise SystemExit('group table not found')
    groups, k = [], at
    while k + 6 <= len(b):
        size, off, gid = struct.unpack_from('<3H', b, k)
        if groups and (off <= groups[-1][1] or off % 256 != 0 or size > 256):
            break
        groups.append((gid, off, size))
        k += 6
    return groups


def read_conf(path, hardware):
    vals, use = {}, True
    for line in open(path, errors='replace'):
        line = line.split('#', 1)[0].split()
        if not line:
            continue
        if line[0] == ':hardware':
            use = len(line) < 2 or line[1] in hardware
            continue
        if line[0].startswith(':'):
            if len(line) >= 2 and line[0] in (':platform', ':property', ':soc_id', ':soc_rev', ':subtype'):
                print(f'note: {line[0]} {line[1:]} ignored', file=sys.stderr)
            continue
        if use and len(line) >= 2:
            vals[int(line[0], 0)] = int(line[1], 0)
    return vals


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('daemon')
    ap.add_argument('conf')
    ap.add_argument('out')
    ap.add_argument('--hardware', default='sdm660')
    ap.add_argument('--factory', metavar='SNS.REG')
    ap.add_argument('--set', action='append', default=['106=100'], metavar='ITEM=VALUE')
    a = ap.parse_args()

    b = Path(a.daemon).read_bytes()
    s, e = find_items(b)
    raw = [struct.unpack_from('<5I', b, k) for k in range(s, e, 20)]
    groups = read_groups(b, e)
    size = max(off + sz for gid, off, sz in groups)
    gsorted = sorted((off, sz, gid) for gid, off, sz in groups)

    def group_of(off):
        for goff, gsz, gid in gsorted:
            if goff <= off < goff + max(gsz, 1):
                return goff, gsz, gid
        return None

    # item sizes: up to the next item in the same group or the group end
    byoff = sorted((off, iid) for t, off, vmaj, vmin, iid in raw)
    items = []
    for n, (off, iid) in enumerate(byoff):
        g = group_of(off)
        if g is None:
            continue
        end = g[0] + g[1]
        if n + 1 < len(byoff) and byoff[n + 1][0] < end:
            end = byoff[n + 1][0]
        items.append((iid, min(end - off, 8), off))

    img = bytearray(size)
    conf = read_conf(a.conf, a.hardware)
    if a.factory:
        img = bytearray(Path(a.factory).read_bytes())
        if len(img) != size:
            raise SystemExit(f'{a.factory} is {len(img)} B, the layout is {size} B')
        conf = {}                                       # it already holds the conf's values
    for kv in a.set:
        k, v = kv.split('=')
        conf[int(k, 0)] = int(v, 0)
    used = 0
    known = {iid: (sz, off) for iid, sz, off in items}
    for iid, v in conf.items():
        if iid not in known:
            print(f'note: conf item {iid} not in the layout', file=sys.stderr)
            continue
        sz, off = known[iid]
        img[off:off + sz] = (v & ((1 << (8 * sz)) - 1)).to_bytes(sz, 'little')
        used += 1

    head = struct.pack('<8sIIII', b'LVSNSREG', len(groups), len(items), 0, size)
    tab = b''.join(struct.pack('<HHI', gid, sz, off) for gid, off, sz in groups)
    tab += b''.join(struct.pack('<HHI', iid, sz, off) for iid, sz, off in items)
    data_off = (len(head) + len(tab) + 15) & ~15
    head = struct.pack('<8sIIII', b'LVSNSREG', len(groups), len(items), data_off, size)
    out = (head + tab).ljust(data_off, b'\0') + img
    Path(a.out).write_bytes(out)
    print(f'{len(groups)} groups, {len(items)} items, image {size} B, {used} conf values -> {a.out} ({len(out)} B)')


if __name__ == '__main__':
    main()
