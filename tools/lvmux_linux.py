#!/usr/bin/env python3
"""The PC side of the phone's USB multiplexer (xnu 1353, lv_usb_mux=1) on Linux, through libusb (pyusb).

Like tools/lvmux.py on Windows (refs/ios-lavender), plus the kernel's file service on port 6 (xnu 2018, lv_fs).
Run as root (or with a udev rule for 1209:0006). usblog_linux.py may run at the same time: it uses interface 0.

usage:
  lvmux_linux.py echo BYTES                       the multiplexer's own echo port (7): send, compare what returns
  lvmux_linux.py forward LOCAL:PORT [...]         listen on 127.0.0.1:LOCAL, pass every connection on to PORT
  lvmux_linux.py fs put FILE PATH [-m MODE] [-o UID:GID]
  lvmux_linux.py fs get PATH FILE
  lvmux_linux.py fs mkdir PATH [-m MODE] [-o UID:GID]
  lvmux_linux.py fs ln TARGET PATH [-o UID:GID]
  lvmux_linux.py fs mv PATH NEWPATH
  lvmux_linux.py fs rm PATH
  lvmux_linux.py fs sync
  lvmux_linux.py fs tar ARCHIVE [--root DIR]      unpack a tar (.tar, .tar.gz/xz/zst) or the data of a .deb onto the
                                                  phone under DIR (default /), keeping modes, owners and symlinks;
                                                  directories already there are left as they are
"""
import argparse
import atexit
import io
import os
import queue
import socket
import struct
import subprocess
import sys
import tarfile
import threading
import time

import usb.core
import usb.util

VID, PID = 0x1209, 0x0006
IFACE, EP_IN, EP_OUT = 1, 0x82, 0x02
PROTO_VERSION, PROTO_SETUP, PROTO_TCP = 0, 2, 6
TH_SYN, TH_RST, TH_ACK = 0x02, 0x04, 0x10
WINDOW = 131072
CHUNK = 16000
FS_PORT = 6
OP_WRITE, OP_MKDIR, OP_SYMLINK, OP_READ, OP_RENAME, OP_UNLINK, OP_SYNC = 1, 2, 3, 4, 5, 6, 7
OP_NAMES = {1: "write", 2: "mkdir", 3: "symlink", 4: "read", 5: "rename", 6: "unlink", 7: "sync"}


class Closed(Exception):
    pass


class Conn:
    def __init__(self, mux, sport, dport):
        self.mux, self.sport, self.dport = mux, sport, dport
        self.seq, self.ack = 0, 0
        self.dev_acked, self.dev_win = 0, 0
        self.rx = queue.Queue()
        self.pending = b""
        self.opened = threading.Event()
        self.room = threading.Condition()
        self.closed = False
        self.refused = False

    def send(self, data):
        view = memoryview(data)
        while len(view):
            with self.room:
                while not self.closed and self.dev_win - (self.seq - self.dev_acked) <= 0:
                    self.room.wait(1)
                if self.closed:
                    raise Closed()
                n = min(len(view), CHUNK, self.dev_win - (self.seq - self.dev_acked))
            if n > 1 and (16 + 20 + n) % 512 == 0:          # no packet a multiple of 512: no zero-length packet needed
                n -= 1
            self.mux.tcp(self, TH_ACK, bytes(view[:n]))
            self.seq += n
            view = view[n:]

    def recv_exact(self, n, timeout=60):
        while len(self.pending) < n:
            try:
                piece = self.rx.get(timeout=timeout)
            except queue.Empty:
                raise TimeoutError("nothing from the phone for %d s" % timeout)
            if not piece:
                raise Closed()
            self.pending += piece
        out, self.pending = self.pending[:n], self.pending[n:]
        return out

    def close(self):
        if not self.closed:
            self.mux.tcp(self, TH_RST)
            self.mux.forget(self)


class Mux:
    def __init__(self, wait=60, verbose=False):
        end = time.time() + wait
        while True:
            self.dev = usb.core.find(idVendor=VID, idProduct=PID)
            if self.dev is not None:
                break
            if time.time() > end:
                sys.exit("lvmux: no 1209:0006 device (is the phone booted with lv_usb_mux=1?)")
            time.sleep(0.5)
        # No set_configuration(): it resets the phone's endpoints.
        usb.util.claim_interface(self.dev, IFACE)
        self.verbose = verbose
        self.v2 = False
        self.tx_seq, self.rx_seq = 0, 0xffff
        self.conns = {}
        self.next_port = 1
        self.lock = threading.Lock()
        self.version = threading.Event()
        self.alive = True
        threading.Thread(target=self.reader, daemon=True).start()
        self.send(PROTO_VERSION, struct.pack(">III", 2, 0, 0))
        if not self.version.wait(5):
            raise OSError("the phone did not answer the version packet")
        self.v2 = True
        self.tx_seq, self.rx_seq = 0, 0xffff
        self.send(PROTO_SETUP, b"\x07")

    def send(self, proto, payload):
        with self.lock:
            if self.v2:
                head = struct.pack(">IIIHH", proto, 16 + len(payload), 0xfeedface, self.tx_seq, self.rx_seq)
                self.tx_seq = (self.tx_seq + 1) & 0xffff
            else:
                head = struct.pack(">II", proto, 8 + len(payload))
            self.dev.write(EP_OUT, head + payload, timeout=5000)

    def tcp(self, c, flags, data=b""):
        if self.verbose:
            print("  > port %u flags %02x seq %u ack %u len %u" % (c.dport, flags, c.seq, c.ack, len(data)), file=sys.stderr)
        self.send(PROTO_TCP, struct.pack(">HHIIBBHHH", c.sport, c.dport, c.seq, c.ack, 5 << 4, flags, WINDOW >> 8, 0, 0) + data)

    def forget(self, c):
        c.closed = True
        self.conns.pop(c.sport, None)
        c.rx.put(b"")
        c.opened.set()
        with c.room:
            c.room.notify_all()

    def reader(self):
        while self.alive:
            try:
                pkt = bytes(self.dev.read(EP_IN, 0x10000, timeout=500))
            except usb.core.USBTimeoutError:
                continue
            except usb.core.USBError as e:
                if not self.alive:
                    return
                print("lvmux: USB:", e, file=sys.stderr)
                self.alive = False
                for c in list(self.conns.values()):
                    self.forget(c)
                return
            self.packet(pkt)

    def packet(self, pkt):
        if len(pkt) < 8:
            return
        proto, length = struct.unpack(">II", pkt[:8])
        if length != len(pkt):
            print("lvmux: a packet of %u bytes that says %u" % (len(pkt), length), file=sys.stderr)
            return
        if proto == PROTO_VERSION:
            self.version.set()
            return
        if proto != PROTO_TCP or len(pkt) < 36:
            return
        self.rx_seq = struct.unpack(">H", pkt[12:14])[0]
        dport, sport, seq, ack, off, flags, win = struct.unpack(">HHIIBBH", pkt[16:32])
        data = pkt[16 + (off >> 4) * 4:]
        if self.verbose:
            print("  < port %u flags %02x seq %u ack %u win %u len %u" % (dport, flags, seq, ack, win << 8, len(data)), file=sys.stderr)
        c = self.conns.get(sport)
        if c is None or c.dport != dport:
            return
        if flags & TH_RST:
            c.refused = not c.opened.is_set()
            self.forget(c)
            return
        with c.room:
            c.dev_acked, c.dev_win = ack, win << 8
            c.room.notify_all()
        if flags == TH_SYN | TH_ACK:
            c.seq += 1
            c.ack = seq + 1
            self.tcp(c, TH_ACK)
            c.opened.set()
        elif data:
            c.ack += len(data)
            c.rx.put(data)
            self.tcp(c, TH_ACK)

    def connect(self, dport, timeout=8):
        with self.lock:
            sport = self.next_port
            self.next_port += 1
        c = Conn(self, sport, dport)
        self.conns[sport] = c
        self.tcp(c, TH_SYN)
        if not c.opened.wait(timeout) or c.closed:
            self.conns.pop(sport, None)
            raise ConnectionRefusedError("port %u: %s" % (dport, "refused" if c.refused else "no answer"))
        return c


class FS:
    """The kernel's file service (xnu 2018). Requests go out without waiting; a thread checks the answers in order."""

    def __init__(self, mux):
        self.c = mux.connect(FS_PORT)
        self.waiting = queue.Queue()
        self.errors = []
        self.done = 0
        self.lock = threading.Lock()
        self.idle = threading.Condition(self.lock)
        self.inflight = 0
        threading.Thread(target=self.answers, daemon=True).start()

    def answers(self):
        try:
            while True:
                op, path = self.waiting.get()
                if op is None:
                    return
                err, length = struct.unpack("<II", self.c.recv_exact(8))
                with self.lock:
                    self.done += 1
                    if err:
                        self.errors.append((OP_NAMES.get(op, op), path, err, os.strerror(err)))
                    self.inflight -= 1
                    self.idle.notify_all()
        except (Closed, TimeoutError) as e:
            with self.lock:
                self.errors.append(("connection", "", -1, str(e) or "closed"))
                self.inflight = 0
                self.idle.notify_all()

    def request(self, op, path, data=b"", mode=0, uid=0, gid=0):
        p = path.encode()
        with self.lock:
            while self.inflight > 64:
                self.idle.wait()
            self.inflight += 1
        self.waiting.put((op, path))
        self.c.send(struct.pack("<IIIIII", op, mode, uid, gid, len(p), len(data)) + p + data)

    def wait(self):
        with self.lock:
            while self.inflight > 0:
                self.idle.wait()

    def read(self, path):
        self.wait()
        p = path.encode()
        self.c.send(struct.pack("<IIIIII", OP_READ, 0, 0, 0, len(p), 0) + p)
        err, length = struct.unpack("<II", self.c.recv_exact(8))
        if err:
            raise OSError(err, os.strerror(err), path)
        return self.c.recv_exact(length) if length else b""

    def close(self):
        self.wait()
        self.waiting.put((None, None))
        self.c.close()


def open_tar(path):
    """A tarfile of the archive; for a .deb its data.tar.*"""
    raw = open(path, "rb").read()
    if raw.startswith(b"!<arch>\n"):                       # ar: find data.tar.*
        at = 8
        while at + 60 <= len(raw):
            name = raw[at:at + 16].decode().strip().rstrip("/")
            size = int(raw[at + 48:at + 58].decode().strip())
            body = raw[at + 60:at + 60 + size]
            if name.startswith("data.tar"):
                raw, path = body, name
                break
            at += 60 + size + (size & 1)
        else:
            sys.exit("no data.tar in the .deb")
    if path.endswith(".zst"):
        raw = subprocess.run(["zstd", "-dc"], input=raw, capture_output=True, check=True).stdout
    return tarfile.open(fileobj=io.BytesIO(raw), mode="r:*")


def fs_tar(fs, archive, root):
    t = open_tar(archive)
    members = t.getmembers()
    files = {m.name: m for m in members}
    nbytes, t0 = 0, time.time()
    for i, m in enumerate(members):
        name = m.name
        while name.startswith("./"):
            name = name[2:]
        name = os.path.normpath("/" + name.lstrip("/")) if name not in ("", ".") else "/"
        if name == "/":
            continue
        dest = os.path.normpath(root.rstrip("/") + name)
        if m.isdir():
            fs.request(OP_MKDIR, dest, mode=m.mode, uid=m.uid, gid=m.gid)
        elif m.issym():
            fs.request(OP_SYMLINK, dest, data=m.linkname.encode(), uid=m.uid, gid=m.gid)
        elif m.isfile() or m.islnk():
            src = files.get(m.linkname) if m.islnk() else m
            data = t.extractfile(src).read()
            nbytes += len(data)
            fs.request(OP_WRITE, dest, data=data, mode=(src.mode if m.islnk() else m.mode), uid=m.uid, gid=m.gid)
        else:
            print("skipped (not a file, directory or link):", m.name, file=sys.stderr)
        if i % 500 == 0:
            print("  %d/%d entries, %.1f MB" % (i, len(members), nbytes / 1e6), flush=True)
    fs.request(OP_SYNC, "/")
    fs.wait()
    dt = time.time() - t0
    print("%s: %d entries, %.1f MB in %.0f s (%.0f KB/s), %d errors" % (archive, len(members), nbytes / 1e6, dt,
                                                                       nbytes / 1024 / max(dt, 0.001), len(fs.errors)))


def owner(spec):
    uid, gid = (spec or "0:0").split(":")
    return int(uid), int(gid)


def echo(mux, total):
    c = mux.connect(7)
    data = os.urandom(total)
    back = bytearray()
    t0 = time.time()
    threading.Thread(target=c.send, args=(data,), daemon=True).start()
    while len(back) < total:
        back += c.recv_exact(min(CHUNK, total - len(back)), timeout=15)
    dt = time.time() - t0
    c.close()
    ok = bytes(back) == data
    print("echo: %u bytes back in %.2f s (%.0f KiB/s each way): %s" % (total, dt, total / 1024 / dt,
                                                                      "the same" if ok else "DIFFERENT"))
    return ok


def pump(src, dst_send, close):
    try:
        while True:
            data = src()
            if not data:
                break
            dst_send(data)
    except (OSError, Closed):
        pass
    close()


def forward(mux, local, dport):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", local))
    srv.listen(8)
    print("127.0.0.1:%u -> the phone's port %u" % (local, dport), flush=True)
    while mux.alive:
        sock, _ = srv.accept()
        try:
            c = mux.connect(dport)
        except ConnectionRefusedError as e:
            print("lvmux:", e, file=sys.stderr)
            sock.close()
            continue

        def both():
            c.close()
            sock.close()
        threading.Thread(target=pump, args=(lambda: sock.recv(CHUNK), c.send, both), daemon=True).start()
        threading.Thread(target=pump, args=(c.rx.get, sock.sendall, both), daemon=True).start()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--wait", type=float, default=60)
    ap.add_argument("-v", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("echo")
    e.add_argument("bytes", type=int)
    f = sub.add_parser("forward")
    f.add_argument("spec", nargs="+", metavar="LOCAL:PORT")
    s = sub.add_parser("fs")
    s.add_argument("op", choices=["put", "get", "mkdir", "ln", "mv", "rm", "sync", "tar"])
    s.add_argument("args", nargs="*")
    s.add_argument("-m", "--mode", type=lambda x: int(x, 8))
    s.add_argument("-o", "--owner")
    s.add_argument("--root", default="/")
    a = ap.parse_args()

    mux = Mux(a.wait, a.v)
    atexit.register(lambda: setattr(mux, "alive", False))
    if a.cmd == "echo":
        sys.exit(0 if echo(mux, a.bytes) else 1)
    if a.cmd == "forward":
        for spec in a.spec:
            local, dport = (int(x) for x in spec.split(":"))
            threading.Thread(target=forward, args=(mux, local, dport), daemon=True).start()
        try:
            while mux.alive:
                time.sleep(0.5)
        except KeyboardInterrupt:
            pass
        return
    fs = FS(mux)
    uid, gid = owner(a.owner)
    op, args = a.op, a.args
    if op == "put":
        data = open(args[0], "rb").read()
        mode = a.mode if a.mode is not None else os.stat(args[0]).st_mode & 0o7777
        fs.request(OP_WRITE, args[1], data=data, mode=mode, uid=uid, gid=gid)
    elif op == "get":
        data = fs.read(args[0])
        open(args[1], "wb").write(data)
        print("%s: %d bytes" % (args[0], len(data)))
    elif op == "mkdir":
        fs.request(OP_MKDIR, args[0], mode=a.mode if a.mode is not None else 0o755, uid=uid, gid=gid)
    elif op == "ln":
        fs.request(OP_SYMLINK, args[1], data=args[0].encode(), uid=uid, gid=gid)
    elif op == "mv":
        fs.request(OP_RENAME, args[0], data=args[1].encode())
    elif op == "rm":
        fs.request(OP_UNLINK, args[0])
    elif op == "sync":
        fs.request(OP_SYNC, "/")
    elif op == "tar":
        fs_tar(fs, args[0], a.root)
    fs.close()
    for err in fs.errors[:40]:
        print("error: %s %s: %s (%s)" % err, file=sys.stderr)
    if len(fs.errors) > 40:
        print("... %d errors in all" % len(fs.errors), file=sys.stderr)
    sys.exit(1 if fs.errors else 0)


if __name__ == "__main__":
    main()
