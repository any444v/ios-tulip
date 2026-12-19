#!/usr/bin/env python3
"""Linux counterpart of usblog.py: read the kernel log the phone sends over USB (xnu patch 1001)
and send it text commands, through libusb (pyusb). Run as root or add a udev rule for 1209:0005.

usage: usblog_linux.py [--out FILE] [--wait S] [--idle S] [--until TEXT] [--cmd TEXT]... [--shot FILE]
"""
import argparse
import re
import struct
import sys
import time
import zlib

import usb.core
import usb.util

VID, PID = 0x1209, 0x0005
PID_MUX = 0x0006            # lv_usb_mux=1: the same log interface (0) plus the multiplexer (1, tools/lvmux_linux.py)
EP_IN, EP_OUT = 0x81, 0x01
SHOT_HEADER = re.compile(rb"\n@@LVSHOT (\d+) (\d+) (\d+) (\d+)@@\n")


def save_png(path, raw, width, height, stride):
    """x8r8g8b8 little endian (bytes B, G, R, X) -> 8-bit RGB PNG."""
    rows = bytearray()
    for y in range(height):
        line = raw[y * stride:y * stride + width * 4]
        rgb = bytearray(width * 3)
        rgb[0::3], rgb[1::3], rgb[2::3] = line[2::4], line[1::4], line[0::4]
        rows += b"\0" + rgb

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b""))


def open_device(wait):
    end = time.time() + wait
    while True:
        dev = usb.core.find(idVendor=VID, idProduct=PID) or usb.core.find(idVendor=VID, idProduct=PID_MUX)
        if dev is not None:
            break
        if time.time() > end:
            sys.exit("no 1209:0005 (or 0006) device")
        time.sleep(0.5)
    # No set_configuration(): it resets the phone's endpoints and the next command is lost.
    usb.util.claim_interface(dev, 0)
    return dev


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out")
    ap.add_argument("--wait", type=float, default=60)
    ap.add_argument("--idle", type=float, default=None)
    ap.add_argument("--until")
    ap.add_argument("--cmd", action="append", default=[])
    ap.add_argument("--shot")
    a = ap.parse_args()

    dev = open_device(a.wait)
    out = open(a.out, "ab") if a.out else None
    cmds = list(a.cmd) + (["lv:shot"] if a.shot else [])
    for c in cmds:
        dev.write(EP_OUT, c.encode(), timeout=2000)

    buf = bytearray()
    last = time.time()
    while True:
        try:
            data = bytes(dev.read(EP_IN, 65536, timeout=500))
        except usb.core.USBTimeoutError:
            data = b""
        if data:
            last = time.time()
            if out:
                out.write(data)
                out.flush()
            if a.shot:
                buf += data
                m = SHOT_HEADER.search(buf)
                if m:
                    w, h, stride, n = map(int, m.groups())
                    body = buf[m.end():]
                    if len(body) >= n:
                        save_png(a.shot, body[:n], w, h, stride)
                        print(f"saved {a.shot} ({w}x{h})")
                        return
                continue
            sys.stdout.write(data.decode("utf-8", "replace"))
            sys.stdout.flush()
            if a.until and a.until.encode() in data:
                return
        elif a.idle is not None and time.time() - last > a.idle:
            return


if __name__ == "__main__":
    main()
