#!/usr/bin/env python3
"""Build the Apple Device Tree (ADT) for Xiaomi Redmi Note 6 Pro (tulip) Qualcomm SDM636.

Derived from mkadt_vince.py. Every value below was measured on the phone (recovery /proc/iomem, dmesg, stock DTB #29):
- GICv3: GICD 0x17a00000 (64 KiB), GICR 0x17b00000 (1 MiB, 8 x 128 KiB), virtual-timer-intid 19
- Framebuffer @ 0x9d400000, 1080x2280, 32-bpp, stride 4320 (36 MiB reserved by LK)
- Usable RAM: one contiguous bank 0xa0400000.. (0xa0000000 is the 4 MiB ramoops region)
- eMMC: Qualcomm SDHCI v5, hc 0x0c0c4000, core 0x0c0c5000
- FocalTech FTS touchscreen 0x38 on the i2c at 0x0c175000 (reset GPIO 66, irq GPIO 67)
- iPhone X identity for iOS userland (display-scale 3, no-home-button)
- First milestone: ONE cpu (cpu0, MPIDR 0, Kryo 260 Silver). SMP later.
"""
import hashlib
import os
import struct
import sys
import argparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adt  # noqa: E402

# Vince (MSM8953) Hardware Definitions:
# DRAM Base: 0xa0000000 (verified by live /proc/iomem: 0xa0000000-0xffffffff is 1.5 GB contiguous)
PHYS_BASE = 0xa0400000
MEM_SIZE = 0x5c000000  # 1.44 GiB: 0xa0400000..0xfc3fffff, inside the RAM bank that ends at 0xfeabffff

PANIC_LOG_SIZE = 0x100000  # 1 MB panic log buffer

# TULIP 0412: "wide" RAM layout. XNU manages 0x40000000..0xfc3fffff as one span and skips the HOLES, which are
# not usable RAM: 0x85600000-0xa03fffff holds the no-map carve-outs (TZ/modem), a 29 MiB RAM island, the LK splash
# framebuffer (0x9d400000, 36 MiB) and ramoops (0xa0000000). The default layout is unchanged.
WIDE = False
WIDE_BASE = 0x40000000
WIDE_HOLES = [(0x85600000, 0xa0400000)]
# 4 GB tulip (DRAM 0x80000000-0xffffffff + 0x100000000-0x17e4bffff, nothing at 0x40000000): --ram4g starts the
# wide span at 0x80000000. The carve-outs, splash framebuffer and ramoops sit at the same addresses as on the 3 GB
# part, so the holes are the same.
RAM4G_BASE = 0x80000000

# TULIP: the scale UIKit sees. It has to match the size AppleCLCD presents
# (boot-arg tulipfb_scale): 3 = 1125x2436 @3x (iPhone X), 2 = 750x1624 @2x.
# A mismatch is what makes UIKit draw the red "rdar:45025538" status bar.
DISPLAY_SCALE = 3
# TULIP 0424: --xr = 414x896 points @2x (828x1792, iPhone XR): a real screen size, so UIKit finds a status bar for it.
XR = False
# TULIP 0428: the smallest real @2x screens, no notch. Lowest pixel counts UIKit accepts, which is what
# keeps the CPU renderer smooth on this SoC: 640x1136 = 0.73 Mpx (iPhone 5/5s/SE1), 750x1334 = 1.00 Mpx
# (iPhone 6/7/8). Chosen with --se / --w750 (implies --scale 2); --xr wins if both are given.
SMALL_SCREEN = None   # None | 'se' | 'w750'

# The logical display each named size presents, in pixels.
SCREEN_MODES = {
    'x':    (1125, 2436),  # iPhone X        @3x
    'xr':   (828, 1792),   # iPhone XR       @2x
    'se':   (640, 1136),   # iPhone 5/5s/SE1 @2x, no notch
    'w750': (750, 1334),   # iPhone 6/7/8    @2x, no notch
}

# Non-zero SOC base for arm-io so pe_arm_get_soc_base_phys() returns non-zero
SOC_BASE = 0x01000000
# (GIC reg values in the ADT are offsets from SOC_BASE: pe_fiq.c adds pe_arm_get_soc_base_phys())

# GICv2 (Qualcomm QGIC2) MMIO addresses
GICD, GICD_SIZE = 0x17a00000, 0x10000
GICR, GICR_SIZE = 0x17b00000, 0x100000

# Framebuffer: Continuous splash left by LK (24-bit RGB888, stride 3240)
FB, FB_SIZE = 0x9d400000, 1080 * 2280 * 4
FB_W, FB_H, FB_STRIDE = 1080, 2280, 1080 * 4
FB_TOP = 96  # pixel rows hidden by the notch / status area are left out of the console

# Storage: Qualcomm SDHCI eMMC 5.1 host controller
SDHCI, SDHCI_SIZE = 0x0c0c4000, 0x1000
SDHCI_CORE = 0x0c0c5000

TIMEBASE = 19200000  # 19.2 MHz Qualcomm XO clock
VTIMER_INTID = 19    # CNTV: Qualcomm numbers the timer PPIs 1/2/3/0 (secure phys, phys, virt, hyp): 16 + 3

VINCE_ECID = 0x54554c4950000001  # 'TULIP' + 1
BOOT_MANIFEST_HASH = hashlib.sha384(b'tulip boot manifest').digest()

D22AP_ADT = os.environ.get('D22AP_ADT', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'd22ap.adt'))

def d22ap_product(path=D22AP_ADT):
    """Fallback or extract /product properties from iPhone X device tree."""
    if os.path.exists(path):
        root, _ = adt.parse(open(path, 'rb').read())
        for c in root.children:
            if dict((k, v) for k, f, v in c.props).get('name') == b'product\0':
                return [(k, v) for k, f, v in c.props if not f and k not in ('name', 'AAPL,phandle')]
    return None

u32 = lambda *v: struct.pack('<%dI' % len(v), *v)
u64 = lambda *v: struct.pack('<%dQ' % len(v), *v)
cstr = lambda s: s.encode() + b'\0'

def node(name, props=(), children=()):
    n = adt.Node()
    n.props = [('name', 0, cstr(name))] + [(k, 0, v) for k, v in props]
    n.children = list(children)
    return n

def _screen_px():
    """The logical screen this ADT presents, in pixels."""
    if XR:
        return SCREEN_MODES['xr']
    if SMALL_SCREEN:
        return SCREEN_MODES[SMALL_SCREEN]
    return SCREEN_MODES['x']

def build_tulip_adt(seed=None):
    phys_base = PHYS_BASE
    mem_size = MEM_SIZE
    if WIDE:
        mem_size = (PHYS_BASE + MEM_SIZE) - WIDE_BASE  # same top (0xfc400000), lower base
        phys_base = WIDE_BASE

    panic_base = phys_base + mem_size - PANIC_LOG_SIZE
    mem_size -= PANIC_LOG_SIZE

    seed = seed if seed is not None else os.urandom(64)
    phandle = iter(range(1, 1000))
    ph = lambda: ('AAPL,phandle', u32(next(phandle)))

    chosen = node('chosen', [
        ph(),
        ('dram-base', u64(phys_base)),
        ('dram-size', u64(mem_size)),
        ('random-seed', seed),
        ('debug-enabled', u32(1)),
        ('display-scale', u32(DISPLAY_SCALE)),
        ('display-rotation', u32(0)),
        # TULIP 0425: a real iPhone's /chosen carries display-corner-radius (iBoot fills it in; d22ap.adt has a 0 placeholder).
        # UIKit takes it as "rounded display" and picks the notch status bar from it; without the property SpringBoard draws
        # the red rdar:45025538 bar at any screen size. iPhone X: 39 pt corner radius, iPhone XR: 41.5 pt; stored in pixels.
        # TULIP 0428: 0 here is NOT "no notch"; UIKit reads a missing/zero radius as "red rdar:45025538 bar".
        # Small screens get a real but small radius (20 pt) so the status bar renders as a normal strip below the cutout.
        ('display-corner-radius', u32(0 if SMALL_SCREEN == 'w750'
            else int(round((41.5 if XR else (20 if SMALL_SCREEN else 39)) * DISPLAY_SCALE)))),
        ('unique-chip-id', u64(VINCE_ECID)),
        ('chip-id', u32(0x8015)),  # Apple A11 Bionic (iPhone X)
        ('board-id', u32(0x16)),
        ('embedded-panic-log-size', u32(PANIC_LOG_SIZE)),
        ('firmware-version', cstr('tulip-shim')),
        ('system-firmware-version', cstr('tulip-shim')),
        ('boot-manifest-hash', BOOT_MANIFEST_HASH),
        ('crypto-hash-method', cstr('sha2-384')),
        ('certificate-production-status', u32(0)),
        ('effective-production-status-ap', u32(0)),
        ('certificate-security-mode', u32(1)),
        ('effective-security-mode-sep', u32(1)),
    ] + ([('tulip-ram-holes', u64(*[v for h in WIDE_HOLES for v in h]))] if WIDE else []), [
        node('memory-map', [ph()]),
        node('asmb', [ph(), ('lp-sip0', u64(0x6f)), ('lp-sip1', u32(1))])
    ])

    # GICv3 node: pe_fiq.c (HAS_GIC_V3) looks up /arm-io/gic and reads reg = <GICD GICD_SIZE GICR GICR_SIZE>
    # as offsets from the arm-io SoC base, plus virtual-timer-intid.
    gic = node('gic', [
        ph(),
        ('compatible', cstr('arm,gic-v3') + b'\0'),
        ('reg', u64(GICD - SOC_BASE, GICD_SIZE, GICR - SOC_BASE, GICR_SIZE)),
        ('interrupt-controller', b''),
        ('#interrupt-cells', u32(3)),
        ('virtual-timer-intid', u32(VTIMER_INTID)),
    ])

    # Watchdog node with no-pmu flag to prevent watchdogd panic
    wdt = node('wdt', [
        ph(),
        ('no-pmu', u32(1)),
    ])

    # Display subsystem node for backboardd / IOMobileFramebuffer
    disp0 = node('disp0', [
        ph(),
        ('device_type', cstr('display-subsystem')),
        ('compatible', cstr('tulip,display') + cstr('vince,display') + cstr('sweet,display') + b'\0'),
        # IOMobileFramebuffer reads the canvas from this node: the iPhone X size AppleCLCD presents (1125x2436,
        # 375x812 points @3x; the panel shows the centered 1080x2160 part), as sweet's ADT does.
        # (--scale 2: 750x1624, the size tulipfb_scale=2 presents; the ADT has to say so from the start, or
        # SpringBoard reads @3x before AppleCLCD corrects it at run time and draws the red rdar:45025538 bar)
        ('canvas-width', u32(_screen_px()[0])),
        ('canvas-height', u32(_screen_px()[1])),
    ])

    # SDHCI eMMC Storage Node. Lives at the ROOT of the tree: bsd/dev/tulip_sdhci.c looks it up as
    # "/tulip-sdhci" (SecureDTLookupEntry from the root), so it must not be under /arm-io.
    # reg[0] is the SDCC1 host window the driver maps (core at +0x000, standard SDHCI registers at
    # +0x900: this SoC reports SDHCI 3.00, i.e. the legacy MCI layout, not the v5 one).
    sdhci_node = node('tulip-sdhci', [
        ph(),
        ('compatible', cstr('generic-sdhci') + cstr('qcom,sdhci-msm-v4') + b'\0'),
        ('reg', u64(SDHCI, SDHCI_SIZE, SDHCI_CORE, 0x1000)),
    ])

    # Synaptics RMI4 Touchscreen Node
    touch_node = node('touchscreen', [
        ph(),
        ('compatible', cstr('focaltech,fts') + b'\0'),
        ('i2c-address', u32(0x38)),
        ('i2c-base', u64(0x0c175000)),
        ('reset-gpio', u32(66)),
        ('irq-gpio', u32(67)),
    ])

    # No Wi-Fi or Bluetooth driver: MobileGestalt's WifiAddress/BluetoothAddress (for the A11-style UniqueDeviceID)
    # look up IONameMatch wlan / bluetooth and read local-mac-address; with no such service it waits for an
    # IONetworkController, times out and retries forever (lsd's database seed hangs in GenerateBuiltInAppInstallSessionID,
    # SpringBoard and backboardd wait on lsd). Stub nubs with synthetic locally administered addresses, not the phone's.
    wlan = node('wlan', [
        ph(),
        ('device_type', cstr('wlan')),
        ('compatible', cstr('vince,wlan-stub')),
        ('local-mac-address', bytes([0x02, 0x56, 0x49, 0x4e, 0x43, 0x01])),
    ])
    bluetooth = node('bluetooth', [
        ph(),
        ('device_type', cstr('bluetooth')),
        ('compatible', cstr('vince,bluetooth-stub')),
        ('local-mac-address', bytes([0x02, 0x56, 0x49, 0x4e, 0x43, 0x02])),
    ])

    # arm-io with device_type and ranges so pe_arm_get_soc_base_phys() succeeds
    arm_io = node('arm-io', [
        ph(),
        ('device_type', cstr('vince-io')),
        ('compatible', cstr('vince-io') + cstr('arm-io') + b'\0'),
        ('#address-cells', u32(2)),
        ('#size-cells', u32(2)),
        ('ranges', u64(0, SOC_BASE, 0x100000000 - SOC_BASE)),
    ], [gic, wdt, disp0, touch_node, wlan, bluetooth])

    # Vince Framebuffer console node for early kprintf
    fbcon = node('vince-fbcon', [
        ph(),
        ('reg', u64(FB + FB_TOP * FB_STRIDE, FB_SIZE - FB_TOP * FB_STRIDE)),
        ('width', u32(FB_W)),
        ('height', u32(FB_H - FB_TOP)),
        ('stride', u32(FB_STRIDE)),
        ('bpp', u32(32)),
    ])

    # System defaults
    defaults = node('defaults', [
        ph(),
        ('no-effaceable-storage', u32(1)),
    ])

    # Buttons: Home button type 2 = iPhone X style (gestures, no physical home button)
    buttons = node('buttons', [
        ph(),
        ('button-names', cstr('volup') + cstr('voldown') + cstr('hold')),
        # TULIP 0436: the classic iPhone sizes (--se / --w750) are iPhone 6/7/8 layouts: UIKit finds the
        # right status-bar provider (no red rdar:45025538 bar) only when the device also has a home button.
        # Type 1 = physical home button; type 2 = iPhone X gestures. Without a button, use AssistiveTouch
        # (on by default, see tools/mkiosroot.sh).
        ('home-button-type', u32(1 if SMALL_SCREEN else 2)),
        ('opposed-power-vol-buttons', u32(1)),
    ])

    # CPUs: all eight Kryo 260 cores, one homogeneous SMP cluster at a 4 KiB granule.
    #   logical 0-3  -> Silver, MPIDR 0x000-0x003 (Cortex-A53 class, TGran16 = 0)
    #   logical 4-7  -> Gold,   MPIDR 0x100-0x103 (Cortex-A73 class)
    # The kernel is built with __ARM_16K_PG__ undefined (VINCE.h), so every core runs 4 KiB
    # pages; Gold supports 4 KiB as well, so nothing is parked.  The ADT 'reg' property holds
    # the raw MPIDR Aff1:Aff0, which start.s matches against CPU_PHYS_ID (MPIDR & 0xFFFF).
    cpu_nodes = []
    for core in range(8):
        gold = core >= 4
        phys = (0x100 | (core - 4)) if gold else core
        c = node(f'cpu{core}', [
            ph(),
            ('device_type', cstr('cpu')),
            ('compatible', cstr('qcom,kryo260') + cstr('ARM,v8') + b'\0'),
            ('reg', u32(phys)),
            ('cpu-id', u32(core)),
            ('cluster-id', u32(1 if gold else 0)),
            ('cluster-type', u32(0)),
            ('die-cluster-id', u32(0)),
            ('cluster-core-id', u32(phys & 0xff)),
            ('state', cstr('running' if core == 0 else 'stopped')),
            ('timebase-frequency', u32(TIMEBASE)),
            ('clock-frequency', u32(1804800000 if gold else 1800000000)),
            ('bus-frequency', u32(100000000)),
            ('memory-frequency', u32(1866000000)),
            ('peripheral-frequency', u32(TIMEBASE)),
            ('fixed-frequency', u32(TIMEBASE)),
            ('cpu-model', cstr('kryo260-gold' if gold else 'kryo260-silver')),
        ])
        cpu_nodes.append(c)

    cpus = node('cpus', [ph(), ('#address-cells', u32(1)), ('#size-cells', u32(0))], cpu_nodes)

    # Product identity: iPhone X (iPhone10,3 / D22AP)
    product_props = d22ap_product()
    if product_props:
        # TULIP: the d22ap template says artwork-scale-factor 3; with --scale 2 UIKit would load @3x artwork for an
        # @2x screen (the red rdar:45025538 status bar persisted with display-scale 2 alone).
        product_props = [(k, u32(DISPLAY_SCALE) if k == 'artwork-scale-factor' else (u32(1792) if XR and k == 'artwork-device-subtype' else v)) for k, v in product_props]
        # TULIP 0429: the d22ap template is an iPhone X, i.e. thin-bezel + oled-display. UIKit takes that as
        # "notch phone whose status bar is drawn in the notch", and keeps the red rdar:45025538 bar unless the
        # display really is 828x1792. The no-notch sizes must not claim a thin bezel or an OLED panel, and they
        # must not claim the X's artwork subtype (0x700) either.
        if SMALL_SCREEN == 'w750':
            # TULIP: a real iPhone 8 (iPhone10,1) identity for the 750x1334 screen. UIKit then has a
            # native status bar for this size and never draws rdar:45025538. The X-only properties are dropped.
            fix = {
                'product-name': cstr('iPhone 8'),
                'product-description': cstr('iPhone 8'),
                'product-id': None,
                'artwork-device-subtype': u32(1334),
                'artwork-scale-factor': u32(2),
                'compatible-device-fallback': cstr('iPhone9,2'),
                'oled-display': None, 'thin-bezel': None, 'has-applelpm': None,
                'supports-burnin-mitigation': None, 'front-cam-offset-from-center': None,
            }
            np = []
            for k, v in product_props:
                if k in fix:
                    if fix[k] is not None:
                        np.append((k, fix[k]))
                else:
                    np.append((k, v))
            product_props = np
        if SMALL_SCREEN:
            drop = {'thin-bezel', 'oled-display'}
            subtype = u32(SCREEN_MODES[SMALL_SCREEN][1])   # 1136 / 1334, the classic iPhone heights
            product_props = [(k,
                              subtype if k == 'artwork-device-subtype' else v)
                             for k, v in product_props if k not in drop]
        product = [node('product', [ph()] + product_props)]
    else:
        product = [node('product', [
            ph(),
            ('product-id', u32(0x1003)),
            ('product-name', cstr('iPhone X')),
            ('model-number', cstr('D22AP')),
            ('device-class', cstr('iPhone')),
        ])]

    # Panic log region: /pram reg = <panic_base, PANIC_LOG_SIZE>
    pram = node('pram', [ph(), ('reg', u64(panic_base, PANIC_LOG_SIZE))])

    root = node('device-tree', [
        ph(),
        ('compatible', cstr('D20AP' if SMALL_SCREEN == 'w750' else 'D22AP')
         + cstr('iPhone10,1' if SMALL_SCREEN == 'w750' else 'iPhone10,3')
         + cstr('xiaomi,tulip') + cstr('xiaomi,vince') + cstr('qcom,sdm636') + cstr('AppleARM') + b'\0'),
        ('model', cstr('iPhone10,1' if SMALL_SCREEN == 'w750' else 'iPhone10,3')),
        ('target-type', cstr('vince')),   # IOKit/XNU patches key on the VINCE machine family
        ('target-sub-type', cstr('tulip')),
        ('manufacturer', cstr('Apple Inc.')),
        ('device-id', u64(VINCE_ECID)),
        ('timebase-frequency', u32(TIMEBASE)),
        ('#address-cells', u32(2)),
        ('#size-cells', u32(2)),
    ], [chosen, defaults, cpus, arm_io, sdhci_node, fbcon, buttons, pram] + product)

    return root

def main():
    parser = argparse.ArgumentParser(description="Generate Tulip Apple Device Tree")
    parser.add_argument("output", help="Output .adt file path")
    parser.add_argument("--dump", action="store_true", help="Print human readable tree")
    parser.add_argument("--wide", action="store_true",
                        help="TULIP 0412: manage 0x40000000..0xfc3fffff (about 2.4 GB usable) instead of 1.44 GiB; needs the 0412 kernel")
    parser.add_argument("--ram4g", action="store_true",
                        help="4 GB tulip: wide layout from 0x80000000 (no DRAM at 0x40000000); implies --wide")
    parser.add_argument("--scale", type=int, default=3,
                        help="UIKit display scale; must match boot-arg tulipfb_scale (2 or 3)")
    parser.add_argument("--xr", action="store_true",
                        help="TULIP 0424: 828x1792 @2x (iPhone XR size); implies --scale 2; use with tulipfb_scale=2 tulipfb_xr=1")
    parser.add_argument("--se", action="store_true",
                        help="TULIP 0428: 640x1136 @2x (iPhone 5/5s/SE1, no notch); implies --scale 2; use with tulipfb_w=640 tulipfb_h=1136")
    parser.add_argument("--w750", action="store_true",
                        help="TULIP 0428: 750x1334 @2x (iPhone 6/7/8, no notch); implies --scale 2; use with tulipfb_w=750 tulipfb_h=1334")
    args = parser.parse_args()

    global DISPLAY_SCALE, WIDE, XR, SMALL_SCREEN, WIDE_BASE
    WIDE = args.wide or args.ram4g
    if args.ram4g:
        WIDE_BASE = RAM4G_BASE
    XR = args.xr
    if args.xr:
        XR = True
        args.scale = 2
    elif args.se:
        SMALL_SCREEN = 'se'
        args.scale = 2
    elif args.w750:
        SMALL_SCREEN = 'w750'
        args.scale = 2
    if args.scale in (2, 3):
        DISPLAY_SCALE = args.scale
    else:
        parser.error("--scale must be 2 or 3")

    root = build_tulip_adt()
    data = adt.serialize(root)
    with open(args.output, "wb") as f:
        f.write(data)

    print(f"[+] Tulip ADT successfully generated: {args.output} ({len(data)} bytes)")
    if args.dump:
        print(f"    Nodes serialized: {len(data)} bytes")

if __name__ == "__main__":
    main()
