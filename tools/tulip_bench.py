#!/usr/bin/env python3
# Home screen swipe bench over the USB live log (1209:0005), with the phone's temperature in the result.
#
# The phone throttles hard when it is warm: AppleCLPC's pkg-avg-therm-power-target falls from 65000 to tens of mW
# once the battery is near 45 C, and swipe fps falls from ~40 to ~33 with it. So a run first waits, screen off,
# until the battery has cooled (or gives up and marks the run "warm"), and every summary line shows the
# temperatures and the lowest thermal power target seen while swiping.
#
# A run ends with the screen off in iOS; it never leaves the phone in fastboot, where the bootloader keeps the
# SoC busy with no thermal control. Pass --fastboot only when the next image follows right away.
#
#   sudo python3 -I tools/tulip_bench.py run OUT.txt [--cool 38] [--cool-wait 600] [--fastboot]
#   python3 -I tools/tulip_bench.py sum OUT.txt [...]
import argparse
import re
import statistics as st
import sys
import time

TEMP = re.compile(r'temp: board: xo [\d.]+ msm ([\d.]+) [^\n]*?battery ([\d.]+)')
DISPLAY = re.compile(r'SWEET FB: display (on|off)')
CLPC = re.compile(r'pkg-avg-therm-power-target -?\d+ -> (\d+) mW')


def device(wait):
    import usb.core
    import usb.util
    t = time.time()
    while time.time() - t < wait:
        d = usb.core.find(idVendor=0x1209, idProduct=0x0005) or usb.core.find(idVendor=0x1209, idProduct=0x0006)
        if d:
            usb.util.claim_interface(d, 0)
            return d
        time.sleep(0.5)
    sys.exit('no device')


def run(a):
    import usb.core
    d = device(180)
    log = open(a.out, 'wb')
    state = {'buf': b'', 'temp': None, 'display': None}

    def pump(sec, until=None):
        t = time.time()
        while time.time() - t < sec:
            try:
                b = bytes(d.read(0x81, 65536, timeout=200))
            except usb.core.USBTimeoutError:
                b = b''
            log.write(b)
            state['buf'] = (state['buf'] + b)[-100000:]
            m = TEMP.findall(b.decode('latin-1'))
            for s in DISPLAY.findall(b.decode('latin-1')):
                state['display'] = s
            if m:
                state['temp'] = float(m[-1][1])
            if until and until in state['buf']:
                return True
        return False

    def cmd(c, sec):
        d.write(0x01, c.encode())
        pump(sec)

    def screen(want):
        # lv:power toggles; the kernel says "SWEET FB: display on/off", so press until the panel is as wanted
        for _ in range(3):
            if state['display'] == want:
                return True
            cmd('lv:power', 4)
        print(f'display not {want} (last: {state["display"]})', flush=True)
        return state['display'] == want

    print('springboard', pump(240, b'exec SpringBoard'), flush=True)
    pump(60)
    # cool down with the screen off; temperature lines come only now and then, so a run with none is "unknown"
    screen('off')
    t = time.time()
    while time.time() - t < a.cool_wait and (state['temp'] is None or state['temp'] > a.cool):
        pump(10)
    print(f'battery {state["temp"]} C after {time.time() - t:.0f} s of cooling', flush=True)
    log.write(f'\n@@MARK cooled {state["temp"]}@@\n'.encode())
    screen('on')
    cmd('lv:swipe 540 2200 540 900 250', 4)
    log.write(b'\n@@MARK start@@\n')
    for i in range(24):
        cmd('lv:swipe 900 1200 150 1200 400' if i % 2 == 0 else 'lv:swipe 150 1200 900 1200 400', 1.25)
    log.write(b'\n@@MARK end@@\n')
    pump(6)
    if a.fastboot:
        d.write(0x01, b'lv:fastboot')
    else:
        screen('off')
    log.close()


def summary(files):
    for f in files:
        t = open(f, 'rb').read().decode('utf-8', 'replace')
        a, b = t.find('@@MARK start'), t.find('@@MARK end')
        if a < 0 or b < 0:
            print(f'{f}: no bench marks')
            continue
        s = t[a:b]
        fps = [int(x) for x in re.findall(r'SWEET FPS: (\d+) frames', s)]
        late = [int(x) for x in re.findall(r'SWEET FPS: \d+ frames in \d+ ms, longest gap \d+ ms, (\d+) late', s)]
        bb = [int(x) for x in re.findall(r'LVP [^\n]*?backboardd (\d+)', s)]
        temps = TEMP.findall(t[:b])
        clpc = [int(x) for x in CLPC.findall(t[:b])]
        temp = f'bat {temps[-1][1]} C msm {temps[-1][0]} C' if temps else 'temp ?'
        mean = lambda v: f'{st.mean(v):.1f}' if v else '?'
        print(f'{f}: fps mean {mean(fps)} median {st.median(fps) if fps else "?"} n{len(fps)} late {mean(late)} | '
              f'backboardd {mean(bb)}% | {temp} | clpc min {min(clpc) if clpc else "-"} mW'
              + (' THROTTLED' if clpc and min(clpc) < 1000 else ''))


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest='what', required=True)
    r = sub.add_parser('run')
    r.add_argument('out')
    r.add_argument('--cool', type=float, default=38.0, help='battery C to wait for before swiping')
    r.add_argument('--cool-wait', type=int, default=600, help='seconds to wait for it at most')
    r.add_argument('--fastboot', action='store_true', help='end in fastboot (only when booting the next image now)')
    s = sub.add_parser('sum')
    s.add_argument('files', nargs='+')
    a = p.parse_args()
    run(a) if a.what == 'run' else summary(a.files)


if __name__ == '__main__':
    main()
