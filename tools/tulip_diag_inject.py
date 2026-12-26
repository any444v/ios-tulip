#!/usr/bin/env python3
from pathlib import Path

# 1. bsd/dev/sweet_usb.c: lv_stall_prepare'i USB EP0 kontrolunden once cagir
p = Path("bsd/dev/sweet_usb.c")
s = p.read_text()
old1 = "static void\nlv_stall_prepare(void)\n{\n\tuint32_t s = 0;"
new1 = "static void\nlv_stall_prepare(void)\n{\n\tuint32_t s = 0;\n\tstatic bool prepped;\n\tif (prepped) return;\n\tprepped = true;"
assert old1 in s, "lv_stall_prepare not found"
s = s.replace(old1, new1, 1)

old2 = '\tPE_parse_boot_argn("lvusb", &enabled, sizeof(enabled));\n\tif (!enabled || started) {\n\t\treturn;\n\t}\n\tstarted = true;'
new2 = old2 + "\n\tlv_stall_prepare();"
assert old2 in s, "sweet_usb_probe not found"
s = s.replace(old2, new2, 1)
p.write_text(s)

# 2. SweetPlatformExpert.cpp: IORTC yayinla (30 sn acilis beklemesini kaldir)
p = Path("iokit/Kernel/arm/SweetPlatformExpert.cpp")
s = p.read_text()
old_pe = "\tregisterService();\n"
new_pe = '\tregisterService();\n\tpublishResource("IORTC");\n'
assert old_pe in s, "SweetPlatformExpert registerService not found"
p.write_text(s.replace(old_pe, new_pe, 1))

# 3. SweetHID.cpp: 2280 fit Y olcekleme, tulipfb_top=N, sweetvolhome=1
# (2339->2279 clamp ve edge zaten adapt_lavender_for_tulip.py tarafindan yapiliyor)
p = Path("iokit/Kernel/arm/hid/SweetHID.cpp")
s = p.read_text()
assert "y > 2279" in s, "SweetHID 2279 clamp not found"

old_ny = "\tIOFixed ny = fit ? (IOFixed)(((int64_t)y << 16) / 2340) : (IOFixed)(((int64_t)(y + fOffY) << 16) / fLogicalH);"
new_ny = """\tstatic int fb_top = -1;
\tif (fb_top < 0) {
\t\tfb_top = 0;
\t\tPE_parse_boot_argn("tulipfb_top", &fb_top, sizeof(fb_top));
\t\tif (fb_top < 0 || fb_top > 400) fb_top = 0;
\t}
\tint eff_y = y - fb_top;
\tint eff_h = 2280 - fb_top;
\tif (eff_y < 0) eff_y = 0;
\tif (eff_y >= eff_h) eff_y = eff_h - 1;
\tIOFixed ny = fit ? (IOFixed)(((int64_t)eff_y << 16) / eff_h) : (IOFixed)(((int64_t)(y + fOffY) << 16) / fLogicalH);"""
assert old_ny in s, "SweetHID ny not found"
s = s.replace(old_ny, new_ny, 1)

old_key = "\tif (gSweetButtons && key >= 0 && key < (int)(sizeof(usages) / sizeof(usages[0]))) {"
new_key = """\tstatic int volhome = -1;
\tif (volhome < 0) {
\t\tint v = 0;
\t\tvolhome = (PE_parse_boot_argn("sweetvolhome", &v, sizeof(v)) && v) ? 1 : 0;
\t}
\tif (volhome && key == 2) {
\t\tkey = 3;
\t}
\tif (gSweetButtons && key >= 0 && key < (int)(sizeof(usages) / sizeof(usages[0]))) {"""
assert old_key in s, "SweetHID sweet_hid_key not found"
s = s.replace(old_key, new_key, 1)
p.write_text(s)

# 4. SweetFramebuffer.cpp: tulipfb_top=N (centik alti bosluk, dc zva olmadan siyah serit)
p = Path("iokit/Kernel/arm/SweetFramebuffer.cpp")
s = p.read_text()
old_fb = "\tif (pw > 2048 || lw == 0 || pw == 0 || ph == 0) {"
new_fb = """\tstatic int fb_top = -1;
\tif (fb_top < 0) {
\t\tfb_top = 0;
\t\tPE_parse_boot_argn("tulipfb_top", &fb_top, sizeof(fb_top));
\t\tif (fb_top < 0 || fb_top > 400) fb_top = 0;
\t}
\tif (fb_top > 0 && (uint32_t)fb_top < ph) {
\t\tstatic bool cleared_top;
\t\tif (!cleared_top) {
\t\t\tvolatile uint32_t *p32 = (volatile uint32_t *)dst;
\t\t\tsize_t n32 = ((size_t)fb_top * dstRowBytes) / 4;
\t\t\tfor (size_t i = 0; i < n32; i++) {
\t\t\t\tp32[i] = 0;
\t\t\t}
\t\t\tcleared_top = true;
\t\t}
\t\tdst += (uint64_t)fb_top * dstRowBytes;
\t\tph -= (uint32_t)fb_top;
\t}
\tif (pw > 2048 || lw == 0 || pw == 0 || ph == 0) {"""
assert old_fb in s, "SweetFramebuffer sweet_fit_copy not found"
p.write_text(s.replace(old_fb, new_fb, 1))

print("[+] tulip_diag_inject.py: all 4 tulip hardware patches applied")

# 5. Fail-fast PATCH CHECK (sessiz atlama engeli)
isp = Path("iokit/Kernel/arm/LavenderIsp.cpp").read_text()
cam = Path("bsd/dev/sweet_cam.c").read_text()
assert "case 0x222:" in isp, "1517 HDR missing!"
assert "wr(cr_vfe, 0x050, 1);" in cam, "1512/1536 GRBG missing!"
assert "cpp_firmware_v1_12_0" in cam, "1514 CPP missing!"
assert "s5k2l7" in cam, "2004 missing!"
assert "gfirst = !odd" in Path("iokit/Kernel/arm/LavenderIspNeon.h").read_text(), "2005 missing!"
bg="B = p00; G = (p01 + p10) >> 1; R = p11;"; gr="G = (p00 + p11) >> 1; R = p01; B = p10;"
n=0
for f in ("iokit/Kernel/arm/LavenderIsp.cpp","iokit/Kernel/arm/LavenderIspNeon.h"):
  pf=Path(f); tf=pf.read_text(); c=tf.count(bg); n+=c
  if c: pf.write_text(tf.replace(bg,gr))
assert n>0, "no bggr replaced!"; print(f"[+] GRBG fixed {n} sites")
assert "libchromatix_tulip_s5k2l7_ofilm_global_i_default_preview_3a.so" in Path("bsd/dev/sweet_cam.c").read_text()
assert "lv_vfe_tint" in cam, "1542 vfetint missing!"
assert "tulip_fs_blocks" in Path("bsd/dev/sweet_ufs.c").read_text(), "2007 HFS missing!"
assert "tulip_s5k2l7" in cam, "2004 tulip camera missing!"
assert "libactuator_tulip_s5k2l7_ofilm_i_ak7374.so" in cam and "s_isp_platform = 0x" in isp, "2005 tulip AF/Bayer missing!"
assert "s_isp_platform = 0xa0" in isp, "2031 camera motion data missing!"
print("[+] PATCH CHECK OK: 1512-1543 + 2004-2007")

# 6. Dual-boot patches (build.sh skips a patch that does not apply; a kernel without 2010 cannot find its root)
ufs = Path("bsd/dev/sweet_ufs.c").read_text()
assert "tulip_root_range_apply" in ufs, "2010 root range missing!"
assert "tulip 2014: root range, no log ring" in ufs, "2014 range/no-log-reserve missing!"
assert "FT8719 is 87 19" in Path("bsd/dev/sweet_touch.c").read_text(), "2011 FT8719 touch missing!"
assert "lv_push_lazy" in Path("iokit/Kernel/arm/RedwoodGPU.cpp").read_text(), "2012 push-lazy missing!"
assert "VINCEAKS" in Path("iokit/Kernel/arm/SweetKeyStore.cpp").read_text(), "2013 AKS unwrap missing!"
assert "tulip_lsreset(ctx, path, segflg);" in Path("bsd/vfs/vfs_syscalls.c").read_text(), "2015 lv_lsreset missing!"
assert "tulip_noexec(imgp)" in Path("bsd/kern/kern_exec.c").read_text(), "2016 lv_noexec missing!"
assert "tulip_wpclass_install();" in Path("bsd/dev/topaz_fw.c").read_text(), "2017 lv_wpclass missing!"
assert "mux_fs_service(c, buf)" in Path("bsd/dev/sweet_mux.c").read_text(), "2018 lv_fs missing!"
assert "tulip_symlink(const char *target" in Path("bsd/vfs/vfs_syscalls.c").read_text(), "2018 lv_fs (vfs) missing!"
# 2002/2003/2006 share files with upstream 1518 (TopazAdreno) and 1524/1540 (TopazRpm)
assert "uint64_t tulip_ram_holes[2 * TULIP_MAX_RAM_HOLES];" in Path("osfmk/arm/pmap/pmap.c").read_text(), "2002 wide RAM missing!"
assert "tulip wide-RAM: pool lives inside" in Path("iokit/Kernel/arm/TopazAdreno.cpp").read_text(), "2003 GPU pool missing!"
assert "lv_gpu_memacc" in Path("iokit/Kernel/arm/TopazRpm.cpp").read_text(), "2006 GPU mem_acc missing!"
assert "ce_lp_probe();" in cam, "2019 camera LP vendor missing!"
assert "sweet_halt_restart" in Path("iokit/Kernel/arm/SweetPlatformExpert.cpp").read_text(), "2025 halt/restart missing!"
assert "ISPIF_CMD(8, 1);" in cam and "tk_sum += " in isp, "2026 camera smoothness missing!"
fbsrc = Path("iokit/Kernel/arm/SweetFramebuffer.cpp").read_text()
assert "lv_upscale_on()))) {" in fbsrc and "lv_last_w = scaled" in fbsrc, "2027 MDP upscaling missing!"
assert "s->width >= SWEET_SCREEN_W && s->height >= SWEET_SCREEN_H && s->allocSize" in Path("iokit/Kernel/arm/SweetSurface.cpp").read_text(), "2027 canvas frames in the GPU pool missing!"
assert "lv_cx_idle_set(true);" in Path("iokit/Kernel/arm/TopazRpm.cpp").read_text(), "2027 CX idle missing!"
assert "lavender_ddr_load(!touch" in Path("iokit/Kernel/arm/LavenderMetrics.cpp").read_text(), "2027 DRAM idle clock missing!"
modem = Path("iokit/Kernel/arm/TopazModem.cpp").read_text()
assert '#include "TopazSae.h"' in modem and "sae_pwe_hunt" in Path("iokit/Kernel/arm/TopazSae.h").read_text(), "2028 WPA3 missing!"
assert "w_down_poll();" in modem, "2028 clean network change missing!"
assert "uim_swap_slots(f + 6, len, false);" in modem, "2028 SIM in slot 2 missing!"
assert "REDWOOD_STA_WPA3_SAE" in Path("bsd/dev/redwood_apple80211.c").read_text(), "2028 WPA3 for iOS missing!"
assert '#include "TopazIpa.h"' in modem and "ipa_begin();" in modem and "ipa_poll();" in modem, "2029 IPA missing!"
assert "ipa_hw_init(void)" in Path("iokit/Kernel/arm/TopazIpa.h").read_text(), "2029 IPA init missing!"
assert "topaz_cell.c" in Path("bsd/conf/files").read_text() and "lv_cell_want" in Path("bsd/dev/topaz_cell.c").read_text(), "2029 en1 missing!"
assert "IPA_SID_UC" in Path("iokit/Kernel/arm/TopazIpa.h").read_text() and "lv_a2_faults(const char *name)" in modem, "2032 IPA memory missing!"
assert "if (!ipa_modem_ready) {" in Path("iokit/Kernel/arm/TopazIpa.h").read_text(), "2033 IPA ready word missing!"
adreno = Path("iokit/Kernel/arm/TopazAdreno.cpp").read_text()
assert "lavender_gpu_power_cycle()" in adreno and "va_whose(uint64_t address)" in adreno, "2034-2035 GPU faults missing!"
assert "topaz_surface_drawn(s.s, 100)" in Path("iokit/Kernel/arm/LavenderM2Scaler.cpp").read_text(), "2037 scaler wait missing!"
assert "sweet_drawable_fits(s)" in Path("iokit/Kernel/arm/SweetSurface.cpp").read_text(), "2038 app drawables missing!"
assert "bool readOnly, bool avoidSync)" in Path("iokit/Kernel/arm/SweetSurface.cpp").read_text(), "2039 surface lock wait missing!"
assert "lv_sandbox_vnode_check_access," in Path("bsd/kern/sweet_amfi.c").read_text(), "2040 container root missing!"
assert "_security_mac_sandbox, OID_AUTO, sentinel" in Path("bsd/kern/sweet_amfi.c").read_text(), "2041 sandbox sentinel missing!"
assert "drawableToPool(s);" in Path("iokit/Kernel/arm/SweetSurface.cpp").read_text(), "2042 named drawables missing!"
assert "setProperty(kIOUserClientDefaultLockingKey, kOSBooleanFalse);" in Path("iokit/Kernel/arm/RedwoodGPU.cpp").read_text(), "2043 GPU client lock missing!"
assert "entries_out(address, size);" in Path("iokit/Kernel/arm/TopazAdreno.cpp").read_text(), "2044 GPU map runs missing!"
assert "lv_cpulimit == 0 && percent >= 80" in Path("bsd/kern/kern_resource.c").read_text(), "2045 thread CPU limits missing!"
assert "sweet_surface_kept(s, number[i], 2000, &shown)" in Path("iokit/Kernel/arm/SweetFramebuffer.cpp").read_text(), "2046 promised frames missing!"
assert "pass = showDirect(rec, held, true);" in Path("iokit/Kernel/arm/SweetFramebuffer.cpp").read_text(), "2047 frames that catch up missing!"
assert "lv_cpu_touched();" in Path("iokit/Kernel/arm/TopazRpm.cpp").read_text(), "2047 GPU touch boost missing!"
assert "cd_budget(gold, ns);" in Path("iokit/Kernel/arm/LavenderMetrics.cpp").read_text(), "2048 average power limit missing!"
assert " mach_assert" not in next(l for l in Path("config/MASTER.arm64.sweet").read_text().splitlines() if l.startswith("#  KERNEL_DEV =")), "2049 lean kernel missing!"
assert "lv_phase_ready(uint64_t tick)" in Path("iokit/Kernel/arm/SweetFramebuffer.cpp").read_text(), "2050 tick place missing!"
assert "AppleCLCD::panelRate(uint32_t hz)" in Path("iokit/Kernel/arm/SweetFramebuffer.cpp").read_text(), "2051 panel rate missing!"
assert "cd_off_step(cd_cur, want, top, sampled, &streak)" in Path("iokit/Kernel/arm/LavenderMetrics.cpp").read_text(), "2052 display-off clock missing!"
assert "sw_in != jk_plugged" in Path("iokit/Kernel/arm/TopazAudio.cpp").read_text(), "2053 jack level missing!"
assert "ud_map(uint64_t addr)" in Path("bsd/dev/sweet_usb.c").read_text(), "2054 peek mappings missing!"
assert "scan_send_start(api_scan_freqs, api_scan_n, api_scan_dwell)" in Path("iokit/Kernel/arm/TopazModem.cpp").read_text(), "2055 scan channels missing!"
assert "tc_policy();" in Path("iokit/Kernel/arm/SweetBattery.cpp").read_text(), "2056 charger missing!"
assert "tc_kind(st, port)" in Path("iokit/Kernel/arm/SweetBattery.cpp").read_text(), "2057 Quick Charge missing!"
assert "tc_volts(void)" in Path("iokit/Kernel/arm/SweetBattery.cpp").read_text(), "2058 Quick Charge 3.0 voltage missing!"
assert "QC_COOL" in Path("iokit/Kernel/arm/SweetBattery.cpp").read_text(), "2059 Quick Charge warm charger missing!"
assert "PON_TYPE_HARD_RESET" in Path("bsd/dev/sweet_halt.c").read_text(), "2060 hard reset missing!"
print("[+] PATCH CHECK OK: 2002-2003, 2006, 2010-2019, 2025-2060 (dual boot)")
