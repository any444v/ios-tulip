#!/usr/bin/env bash
# Build a tulip-16k-mixed boot image for the 4 GB dual-boot tulip (Android on userdata, pmOS, iOS root
# in an unlisted sector range of the pmos partition). Boot it with `fastboot boot`, never flash it.
#
#   KERNEL=.../kernel.development.sweet UDIR=.../topaz-userland FWDIR=.../vendor-fw \
#   STOCK=.../boot.img tools/mkboot-mixed-dualboot.sh OUT.img
#
# ROOT    root range, NAME@START+COUNT in 512-byte sectors (default: the pmOS gap, 26 GiB). It was 14 GiB
#         (+29360128), then 16 GiB (+33554432) until pmos took 10 GiB from Android's userdata; never boot a
#         range shorter than the HFS volume that has grown into it
# The HFS root grows to the end of the range once it is read-write (lv_hfs_grow, 1289; on by default).
# EXTRA   more boot-args
# TRIM    boot-args to drop from the base set to make room (the line is limited to 484 bytes),
#         e.g. TRIM="lv_usb_mux=1"
# keepsyms=1 is not in the base set (no room next to lv_usb_mux=1); add it with EXTRA when needed.
# lv_usb_mux=1: the USB log device also carries usbmux (tools/lvmux_linux.py: SSH, lv_fs).
# RAMTOP  end of iOS's RAM (default 0x17e4c0000: all 4 GB; 0xfeac0000: the old layout below 4 GB)
# CAMERA  1: leave the camera (ISP) and the HEVC encoder (AVE) on; it reads the sensor tables from the
#         vendor partition. Without AVE, HEIC photos (the default format) are never written.
# BT      1: Bluetooth (bt=1 and the iPhone X's uart1/bluetooth node); bluetoothd needs the launchd.plist change of
#         tools/jb/addjob.py
# CELL    1: telephony (abp=1: the kernel plays the iPhone's baseband and bridges its QMI pipes to the phone's modem;
#         modem_mode=0: radio on; lv_pds=1: GNSS for locationd) and the /baseband node, with which launchd starts
#         CommCenter; needs the CommCenter job of tools/jb/addcell.py in the root's launchd.plist
# KA, RA  bootloader load addresses of the shim and the payload (default: the stock header values;
#         0xb8000000 did not boot)
set -euo pipefail

OUT=${1:?usage: $0 OUT.img}
HERE=$(cd "$(dirname "$0")/.." && pwd)
: "${KERNEL:?set KERNEL=kernel.development.sweet}"
: "${UDIR:?set UDIR=topaz-userland folder}"
: "${FWDIR:?set FWDIR=vendor firmware folder (a512_zap.*, a530_pm4.fw, a530_pfp.fw)}"
: "${STOCK:?set STOCK=stock boot.img}"
ROOT=${ROOT:-pmos@999424+54525952}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

CMDLINE="debug=0xc serial=3 ufsroot=$ROOT rd=ufsroot0 ufsrw=1 rootrw=1 \
unentitled_ios_sim_launch=1 ignition_level=1 wdt_test=no_user_checkin launchd_unsecure_cache=1 wdt=-1 \
sweetfb_hz=60 cpus=8 lv_silver_lmax=96 lv_silver_dvfs=1 lv_mix_e=1 lv_mix_auto=1 lv_mix_slots=65536 \
sweetkeys=1 sweetbl=1 modem=1 wifi=1 adsp=1 audio=1 audio_ios=1 lv_stall=8 gpu=1 lv_gpu_dvfs=1 lv_gpu_hi=430 \
lv_gpu_dvfs_up=35 gltc=0 lv_push_ms=2000 lv_usb_mux=1${EXTRA:+ $EXTRA}"
[ "${CAMERA:-0}" = 1 ] || CMDLINE="$CMDLINE lv_isp=0 lv_ave=0"
BTADT=
if [ "${BT:-0}" = 1 ]; then CMDLINE="$CMDLINE bt=1"; BTADT=--bt; fi
CELLADT=
if [ "${CELL:-0}" = 1 ]; then CMDLINE="$CMDLINE abp=1 modem_mode=0 lv_pds=1"; CELLADT=--baseband; fi
for a in ${TRIM:-}; do CMDLINE=$(printf %s " $CMDLINE " | sed "s| $a | |; s|^ ||; s| \$||"); done
n=$(printf %s "$CMDLINE" | wc -c)
[ "$n" -le 484 ] || { echo "cmdline is $n bytes, the limit is 484" >&2; exit 1; }

python3 -I "$HERE/tools/mkadt_tulip.py" --wide --xr "$W/tulip.adt" >/dev/null
python3 -I "$HERE/tools/mkadt_tulip_mixed.py" --ram4g --ramtop "${RAMTOP:-0x17e4c0000}" $BTADT $CELLADT "$W/tulip.adt" "$W/tulip-mixed-ram4g.adt"
python3 -I "$HERE/tools/mkpayload_tulip.py" "$KERNEL" "$W/tulip-mixed-ram4g.adt" "$W/payload.bin" \
	--fw "$FWDIR" --userland "$UDIR" --cmdline "$CMDLINE"
# The bootloader puts the payload at about 0x83400000 whatever the header says; past 0x85600000 (the
# carve-outs) it hangs on the Redmi logo without starting the shim. libOSMesa (17 MB) does not fit: install
# it on the root instead and leave it out of UDIR.
psz=$(stat -c %s "$W/payload.bin")
[ "$psz" -le $((0x2200000)) ] || { echo "payload is $psz bytes, at most $((0x2200000)) fit below the carve-outs" >&2; exit 1; }
cp -r "$HERE/shim-tulip" "$W/shim"
TULIP_SHIM_DEFS="-DTULIP_RAM4G" TULIP_KA=${KA:-0x8000} TULIP_RA=${RA:-0x1000000} \
	python3 -I "$W/shim/build.py" "$STOCK" "$W/shim/tools" "$W/payload.bin" > "$W/build.log" 2>&1 \
	|| { tail -20 "$W/build.log" >&2; exit 1; }
cp "$W/shim/out/tulip-boot-16k.img" "$OUT"
echo "$OUT ($n-byte cmdline): $(sha256sum "$OUT" | cut -c1-16)"
