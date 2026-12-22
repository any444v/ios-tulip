# `ios-tulip` (`tulip-16k-mixed`) Tüm Kernel Boot-Arg Listesi

Toplam **469 yama** tarandı, **`445` benzersiz boot-arg** (`PE_parse_boot_argn` / `PE_parse_boot_arg_str`) çıkarıldı.

> **Not:** `debug=0xc`, `serial=3`, `keepsyms=1`, `rd=ufsroot0`, `ufsrw=1`, `rootrw=1`, `cpus=8`, `wdt=-1`, `sweetfb_hz=60`, `sweetkeys=1`, `sweetbl=1`, `sweetlog=1`, `modem=1`, `wifi=1`, `adsp=1`, `gpu=1` gibi temel XNU / `xnu-sweet` argümanları bu yamaların altındaki taban çekirdekte tanımlıdır.


## 1. CPU, SMP (Mixed 4K/16K), Voltaj & Enerji Modeli (93)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `audio_amp_init` | `1132-lavender-audio-ranges` | `char alt[256]; if (PE_parse_boot_argn("audio_amp_init", alt, sizeof(alt))) { /* "reg=val,..." instead of the built-in table (mk_audio14.py) */` |
| `audio_amp_on` | `1129-lavender-audio-tunables → 1276-lavender-earpiece` | `LOG("A4b: tone on port %#x (no speaker amplifier)", a4_port); } else if (PE_parse_boot_argn("audio_amp_on", on, sizeof(on))) { amp_list_write("audio_amp_on");` |
| `audio_amp_read` | `1129-lavender-audio-tunables` | `char buf[256] = "0x3a,0xff,0x11,0x1,0x2,0x3,0x4,0x5,0x6"; (void)PE_parse_boot_argn("audio_amp_read", buf, sizeof(buf)); char line[256];` |
| `lv_amp_uip` | `1205-lavender-amp-uip` | `uint32_t v = 1; (void)PE_parse_boot_argn("lv_amp_uip", &v, sizeof(v)); on = (int)v; /* 1: FIXPRI FG IN; 2: and DF */` |
| `lv_amp_ute` | `1203-lavender-amp-ute` | `uint32_t v = 1; /* runs k8e / k8f (Silver 1747 MHz): late frames 1.5 % -> 0.9-1.2 %, frames started late 90 -> 25 */ (void)PE_parse_boot_argn("lv_amp_ute", &v, ` |
| `lv_bench` | `1374-lavender-bench` | ` if (PE_parse_boot_argn("lv_bench", &secs, sizeof(secs)) && secs != 0 && kernel_thread_start(lv_bench_thread, (void *)(uintptr_t)secs, &t) == KERN_SUCCESS) {` |
| `lv_bench_cpus` | `1374-lavender-bench` | ` PE_parse_boot_argn("lv_bench_cpus", &mask, sizeof(mask)); delay_for_interval(secs, NSEC_PER_SEC);` |
| `lv_cpu_acc` | `1176-lavender-cpu-volt-hi` | `} (void)PE_parse_boot_argn("lv_cpu_acc", &cv_acc, sizeof(cv_acc)); IOLog("LVF rail: mem-acc 0x179d1368.. = %#x %#x %#x (lv_cpu_acc=%u)\n", apcs_common[0x368 / 4` |
| `lv_cpu_dvfs` | `1174-lavender-cpu-dvfs` | ` (void)PE_parse_boot_argn("lv_cpu_dvfs", &cd_on, sizeof(cd_on)); (void)PE_parse_boot_argn("lv_cpu_dvfs_ms", &cd_ms, sizeof(cd_ms));` |
| `lv_cpu_dvfs_hold` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_dvfs_up", &cd_up, sizeof(cd_up)); (void)PE_parse_boot_argn("lv_cpu_dvfs_hold", &cd_hold, sizeof(cd_hold)); (void)PE_parse_boot_` |
| `lv_cpu_dvfs_ms` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_dvfs", &cd_on, sizeof(cd_on)); (void)PE_parse_boot_argn("lv_cpu_dvfs_ms", &cd_ms, sizeof(cd_ms)); (void)PE_parse_boot_argn("lv_` |
| `lv_cpu_dvfs_up` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_dvfs_ms", &cd_ms, sizeof(cd_ms)); (void)PE_parse_boot_argn("lv_cpu_dvfs_up", &cd_up, sizeof(cd_up)); (void)PE_parse_boot_argn("` |
| `lv_cpu_max_l` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_min_l", &cd_min, sizeof(cd_min)); (void)PE_parse_boot_argn("lv_cpu_max_l", &cd_max, sizeof(cd_max)); if (cd_ms < 20) {` |
| `lv_cpu_min_l` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_touch_ms", &cd_touch_ms, sizeof(cd_touch_ms)); (void)PE_parse_boot_argn("lv_cpu_min_l", &cd_min, sizeof(cd_min)); (void)PE_pars` |
| `lv_cpu_mv_1958` | `1176-lavender-cpu-volt-hi` | `(void)PE_parse_boot_argn("lv_cpu_volt_hi", &cv_hi, sizeof(cv_hi)); (void)PE_parse_boot_argn("lv_cpu_mv_1958", &cv_1958, sizeof(cv_1958)); (void)PE_parse_boot_ar` |
| `lv_cpu_mv_2150` | `1176-lavender-cpu-volt-hi` | `(void)PE_parse_boot_argn("lv_cpu_mv_1958", &cv_1958, sizeof(cv_1958)); (void)PE_parse_boot_argn("lv_cpu_mv_2150", &cv_2150, sizeof(cv_2150)); (void)PE_parse_boo` |
| `lv_cpu_mv_2208` | `1176-lavender-cpu-volt-hi` | `(void)PE_parse_boot_argn("lv_cpu_mv_2150", &cv_2150, sizeof(cv_2150)); (void)PE_parse_boot_argn("lv_cpu_mv_2208", &cv_2208, sizeof(cv_2208)); cv_apm = (volatile` |
| `lv_cpu_mv_lo` | `1175-lavender-cpu-volt` | `(void)PE_parse_boot_argn("lv_cpu_volt", &mode, sizeof(mode)); (void)PE_parse_boot_argn("lv_cpu_mv_lo", &cv_lo, sizeof(cv_lo)); (void)PE_parse_boot_argn("lv_cpu_` |
| `lv_cpu_mv_mid` | `1175-lavender-cpu-volt` | `(void)PE_parse_boot_argn("lv_cpu_mv_lo", &cv_lo, sizeof(cv_lo)); (void)PE_parse_boot_argn("lv_cpu_mv_mid", &cv_mid, sizeof(cv_mid)); IOLog("LVF rail: S2 %u mV (` |
| `lv_cpu_touch_ms` | `1174-lavender-cpu-dvfs` | `(void)PE_parse_boot_argn("lv_cpu_dvfs_hold", &cd_hold, sizeof(cd_hold)); (void)PE_parse_boot_argn("lv_cpu_touch_ms", &cd_touch_ms, sizeof(cd_touch_ms)); (void)P` |
| `lv_cpu_volt` | `1175-lavender-cpu-volt` | ` (void)PE_parse_boot_argn("lv_cpu_volt", &mode, sizeof(mode)); (void)PE_parse_boot_argn("lv_cpu_mv_lo", &cv_lo, sizeof(cv_lo));` |
| `lv_cpu_volt_hi` | `1176-lavender-cpu-volt-hi` | `cv_boot = cv_now = cv_top = s2; (void)PE_parse_boot_argn("lv_cpu_volt_hi", &cv_hi, sizeof(cv_hi)); (void)PE_parse_boot_argn("lv_cpu_mv_1958", &cv_1958, sizeof(c` |
| `lv_cpuinfo` | `1160-lavender-metrics` | `IOSleep(2000); (void)PE_parse_boot_argn("lv_cpuinfo", &info, sizeof(info)); if (info != 0) {` |
| `lv_ddr_bench` | `1138-lavender-cleanup-wifi-logs` | `PE_parse_boot_argn("lv_ddr_bench", &bench, sizeof(bench)); if (bench != 0 \|\| khz != 0) {` |
| `lv_em` | `1255-lavender-energy-model` | `if (__improbable(lv_em_sec == 0)) { (void)PE_parse_boot_argn("lv_em", &lv_em, sizeof(lv_em)); (void)PE_parse_boot_argn("lv_em_ipc", &lv_em_ipc, sizeof(lv_em_ipc` |
| `lv_em_eload` | `1255-lavender-energy-model` | `(void)PE_parse_boot_argn("lv_em_fit", &lv_em_fit, sizeof(lv_em_fit)); (void)PE_parse_boot_argn("lv_em_eload", &lv_em_eload, sizeof(lv_em_eload)); (void)PE_parse` |
| `lv_em_fit` | `1255-lavender-energy-model` | `(void)PE_parse_boot_argn("lv_em_ipc", &lv_em_ipc, sizeof(lv_em_ipc)); (void)PE_parse_boot_argn("lv_em_fit", &lv_em_fit, sizeof(lv_em_fit)); (void)PE_parse_boot_` |
| `lv_em_ipc` | `1255-lavender-energy-model` | `(void)PE_parse_boot_argn("lv_em", &lv_em, sizeof(lv_em)); (void)PE_parse_boot_argn("lv_em_ipc", &lv_em_ipc, sizeof(lv_em_ipc)); (void)PE_parse_boot_argn("lv_em_` |
| `lv_em_margin` | `1255-lavender-energy-model` | `(void)PE_parse_boot_argn("lv_em_eload", &lv_em_eload, sizeof(lv_em_eload)); (void)PE_parse_boot_argn("lv_em_margin", &lv_em_margin, sizeof(lv_em_margin)); uint6` |
| `lv_emmc_adesc` | `1313-lavender-emmc-adma-chain` | `PE_parse_boot_argn("lv_emmc_kb", &kb, sizeof(kb)); PE_parse_boot_argn("lv_emmc_adesc", &lv_emmc_adesc, sizeof(lv_emmc_adesc)); if (lv_emmc_adesc != 16) {` |
| `lv_emmc_kb` | `1313-lavender-emmc-adma-chain` | `uint32_t kb = 1024; PE_parse_boot_argn("lv_emmc_kb", &kb, sizeof(kb)); PE_parse_boot_argn("lv_emmc_adesc", &lv_emmc_adesc, sizeof(lv_emmc_adesc));` |
| `lv_emmc_log` | `1312-lavender-emmc-wait` | `PE_parse_boot_argn("lv_emmc_nap_us", &lv_emmc_nap_us, sizeof(lv_emmc_nap_us)); PE_parse_boot_argn("lv_emmc_log", &lv_emmc_log, sizeof(lv_emmc_log)); if (lv_emmc` |
| `lv_emmc_nap_us` | `1312-lavender-emmc-wait` | `PE_parse_boot_argn("lv_emmc_spin_us", &lv_emmc_spin_us, sizeof(lv_emmc_spin_us)); PE_parse_boot_argn("lv_emmc_nap_us", &lv_emmc_nap_us, sizeof(lv_emmc_nap_us));` |
| `lv_emmc_spin_us` | `1312-lavender-emmc-wait` | `PE_parse_boot_argn("ufswait", &wait, sizeof(wait)); PE_parse_boot_argn("lv_emmc_spin_us", &lv_emmc_spin_us, sizeof(lv_emmc_spin_us)); PE_parse_boot_argn("lv_emm` |
| `lv_gold_l` | `1161-lavender-gold-clock` | `uint32_t gold_l = 0; if (PE_parse_boot_argn("lv_gold_l", &gold_l, sizeof(gold_l)) && gold_l != 0) { lv_gold_set_l(gold_l); /* (xnu/src/mk_goldclock.py) */` |
| `lv_memhog` | `1218-lavender-memhog` | `uint32_t hog = 0; (void)PE_parse_boot_argn("lv_memhog", &hog, sizeof(hog)); for (uint32_t i = 0; i < hog && i < 4; i++) {` |
| `lv_memhog_delay` | `1218-lavender-memhog` | `uint32_t delay_s = 0; (void)PE_parse_boot_argn("lv_memhog_delay", &delay_s, sizeof(delay_s)); if (delay_s != 0) {` |
| `lv_mix` | `1206-lavender-mix-mirror` | ` (void)PE_parse_boot_argn("lv_mix", &on, sizeof(on)); if (on == 0) {` |
| `lv_mix_4k_cpus` | `1208-lavender-mix-core` | `uint64_t m = 0; if (PE_parse_boot_argn("lv_mix_4k_cpus", &m, sizeof(m))) { lvm_4k_req = m & ~1ULL; /* never the boot CPU */` |
| `lv_mix_at` | `1208-lavender-mix-core` | `(void)PE_parse_boot_argn("lv_mix_kpref", &lv_mix_kpref, sizeof(lv_mix_kpref)); if (PE_parse_boot_argn("lv_mix_at", &v, sizeof(v)) && v <= 256) { lvm_at_n = v;` |
| `lv_mix_auto` | `1248-lavender-mix-auto-overflow` | `(void)PE_parse_boot_argn("lv_mix_tset", &lvm_tset, sizeof(lvm_tset)); (void)PE_parse_boot_argn("lv_mix_auto", &lv_mix_auto, sizeof(lv_mix_auto)); /* (mk_mixauto` |
| `lv_mix_e` | `1214-lavender-mix-user` | `(void)PE_parse_boot_argn("lv_mix_kpref", &lv_mix_kpref, sizeof(lv_mix_kpref)); (void)PE_parse_boot_argn("lv_mix_e", &lv_mix_e, sizeof(lv_mix_e)); /* lavender (m` |
| `lv_mix_e4k` | `1210-lavender-mix-silver` | `lvm_e4k = 1; (void)PE_parse_boot_argn("lv_mix_e4k", &lvm_e4k, sizeof(lvm_e4k)); }` |
| `lv_mix_epref` | `1214-lavender-mix-user` | `(void)PE_parse_boot_argn("lv_mix_e", &lv_mix_e, sizeof(lv_mix_e)); /* lavender (mk_mixuser.py) */ (void)PE_parse_boot_argn("lv_mix_epref", &lv_mix_epref, sizeof` |
| `lv_mix_fg` | `1250-lavender-mix-ui-stays-on-gold` | `uint32_t v = 0; (void)PE_parse_boot_argn("lv_mix_fg", &v, sizeof(v)); lv_mix_fg = (int)v;` |
| `lv_mix_kpref` | `1208-lavender-mix-core` | `(void)PE_parse_boot_argn("lv_mix_tlbi", &lv_mix_tlbi, sizeof(lv_mix_tlbi)); (void)PE_parse_boot_argn("lv_mix_kpref", &lv_mix_kpref, sizeof(lv_mix_kpref)); if (P` |
| `lv_mix_load` | `1248-lavender-mix-auto-overflow` | `(void)PE_parse_boot_argn("lv_mix_auto", &lv_mix_auto, sizeof(lv_mix_auto)); /* (mk_mixauto.py) */ (void)PE_parse_boot_argn("lv_mix_load", &lv_mix_load, sizeof(l` |
| `lv_mix_noauto` | `1250-lavender-mix-ui-stays-on-gold` | `(void)PE_parse_boot_argn("lv_mix_load", &lv_mix_load, sizeof(lv_mix_load)); (void)PE_parse_boot_arg_str("lv_mix_noauto", lvm_noauto, sizeof(lvm_noauto)); /* (mk` |
| `lv_mix_pages` | `1206-lavender-mix-mirror` | `} if (PE_parse_boot_argn("lv_mix_pages", &v, sizeof(v)) && v >= 64 && v <= 65536) { lvm_max_pages = v;` |
| `lv_mix_pool` | `1206-lavender-mix-mirror` | `} if (PE_parse_boot_argn("lv_mix_pool", &v, sizeof(v)) && v >= 64 && v <= 16384) { lvm_pool_target = v;` |
| `lv_mix_slots` | `1206-lavender-mix-mirror` | `} if (PE_parse_boot_argn("lv_mix_slots", &v, sizeof(v)) && v >= 256 && v <= 65536 && (v & (v - 1)) == 0) { lvm_nslots = v;` |
| `lv_mix_starve` | `1249-lavender-mix-starved-to-silver` | `uint32_t ms = 4; (void)PE_parse_boot_argn("lv_mix_starve", &ms, sizeof(ms)); nanoseconds_to_absolutetime((uint64_t)ms * NSEC_PER_MSEC, &lv_starve_abs);` |
| `lv_mix_tasks` | `1214-lavender-mix-user` | `(void)PE_parse_boot_argn("lv_mix_epref", &lv_mix_epref, sizeof(lv_mix_epref)); (void)PE_parse_boot_arg_str("lv_mix_tasks", lvm_tasks, sizeof(lvm_tasks)); (void)` |
| `lv_mix_tlbi` | `1208-lavender-mix-core` | `} (void)PE_parse_boot_argn("lv_mix_tlbi", &lv_mix_tlbi, sizeof(lv_mix_tlbi)); (void)PE_parse_boot_argn("lv_mix_kpref", &lv_mix_kpref, sizeof(lv_mix_kpref));` |
| `lv_mix_tset` | `1214-lavender-mix-user` | `(void)PE_parse_boot_arg_str("lv_mix_tasks", lvm_tasks, sizeof(lvm_tasks)); (void)PE_parse_boot_argn("lv_mix_tset", &lvm_tset, sizeof(lvm_tset)); if (lv_mix_e !=` |
| `lv_mix_ureserve` | `1254-lavender-mix-shadow-budget` | `(void)PE_parse_boot_argn("lv_mix_uslices", &lvm_uslices_max, sizeof(lvm_uslices_max)); /* (mk_mixtrim.py) */ (void)PE_parse_boot_argn("lv_mix_ureserve", &lvm_ur` |
| `lv_mix_uslices` | `1254-lavender-mix-shadow-budget` | `(void)PE_parse_boot_arg_str("lv_mix_noauto", lvm_noauto, sizeof(lvm_noauto)); /* (mk_mixui.py) */ (void)PE_parse_boot_argn("lv_mix_uslices", &lvm_uslices_max, s` |
| `lv_mix_verify` | `1206-lavender-mix-mirror` | `} if (PE_parse_boot_argn("lv_mix_verify", &v, sizeof(v))) { lvm_verify_s = v;` |
| `lv_modem_irq` | `1340-lavender-modem-irq` | `mw_tried = true; (void)PE_parse_boot_argn("lv_modem_irq", &want, sizeof(want)); (void)PE_parse_boot_argn("lv_modem_irq_ms", &mw_idle, sizeof(mw_idle));` |
| `lv_modem_irq_hold` | `1340-lavender-modem-irq` | `(void)PE_parse_boot_argn("lv_modem_irq_ms", &mw_idle, sizeof(mw_idle)); (void)PE_parse_boot_argn("lv_modem_irq_hold", &mw_hold, sizeof(mw_hold)); mw_idle = mw_i` |
| `lv_modem_irq_ms` | `1340-lavender-modem-irq` | `(void)PE_parse_boot_argn("lv_modem_irq", &want, sizeof(want)); (void)PE_parse_boot_argn("lv_modem_irq_ms", &mw_idle, sizeof(mw_idle)); (void)PE_parse_boot_argn(` |
| `lv_modem_pool` | `1189-lavender-gpu-pool-size` | `base = 0x96000000ull; PE_parse_boot_argn("lv_modem_pool", &base, sizeof(base)); }` |
| `lv_ramp_step_ms` | `1327-lavender-sleep-ramp` | `lv_ramp_step_ms = 10; PE_parse_boot_argn("lv_ramp_step_ms", &lv_ramp_step_ms, sizeof(lv_ramp_step_ms)); if (lv_ramp_step_ms < 2) {` |
| `lv_silver_dvfs` | `1345-lavender-silver-dvfs` | `sv_ready = true; (void)PE_parse_boot_argn("lv_silver_dvfs", &sv_on, sizeof(sv_on)); (void)PE_parse_boot_argn("lv_silver_volt", &sv_volt, sizeof(sv_volt));` |
| `lv_silver_l` | `1202-lavender-silver-clock` | `uint32_t silver_l = 91; /* 1747.2 MHz: inside the 872 mV S1 has (mk_silverclock.py) */ (void)PE_parse_boot_argn("lv_silver_l", &silver_l, sizeof(silver_l)); if ` |
| `lv_silver_lmax` | `2000-tulip-silver-sdm636` | `lmax = 84; (void)PE_parse_boot_argn("lv_silver_lmax", &lmax, sizeof(lmax)); if (lmax < 58 \|\| lmax > 96) {` |
| `lv_silver_min_l` | `1345-lavender-silver-dvfs` | `(void)PE_parse_boot_argn("lv_silver_mv_mid", &sv_mv_mid, sizeof(sv_mv_mid)); (void)PE_parse_boot_argn("lv_silver_min_l", &sv_min, sizeof(sv_min)); sv_max = sv_c` |
| `lv_silver_mv_lo` | `1345-lavender-silver-dvfs` | `(void)PE_parse_boot_argn("lv_silver_volt", &sv_volt, sizeof(sv_volt)); (void)PE_parse_boot_argn("lv_silver_mv_lo", &sv_mv_lo, sizeof(sv_mv_lo)); (void)PE_parse_` |
| `lv_silver_mv_mid` | `1345-lavender-silver-dvfs` | `(void)PE_parse_boot_argn("lv_silver_mv_lo", &sv_mv_lo, sizeof(sv_mv_lo)); (void)PE_parse_boot_argn("lv_silver_mv_mid", &sv_mv_mid, sizeof(sv_mv_mid)); (void)PE_` |
| `lv_silver_volt` | `1345-lavender-silver-dvfs` | `(void)PE_parse_boot_argn("lv_silver_dvfs", &sv_on, sizeof(sv_on)); (void)PE_parse_boot_argn("lv_silver_volt", &sv_volt, sizeof(sv_volt)); (void)PE_parse_boot_ar` |
| `lv_sleepramp_ms` | `1327-lavender-sleep-ramp` | `lv_sleepramp_ms = 300; PE_parse_boot_argn("lv_sleepramp_ms", &lv_sleepramp_ms, sizeof(lv_sleepramp_ms)); }` |
| `lv_stall` | `1211-lavender-stall-watchdog` | `lv_stall_report(); (void)PE_parse_boot_argn("lv_stall", &s, sizeof(s)); (void)PE_parse_boot_argn("lv_stall_test", &lv_stall_test, sizeof(lv_stall_test));` |
| `lv_stall_test` | `1211-lavender-stall-watchdog` | `(void)PE_parse_boot_argn("lv_stall", &s, sizeof(s)); (void)PE_parse_boot_argn("lv_stall_test", &lv_stall_test, sizeof(lv_stall_test)); if (s == 0) {` |
| `lv_tlbstat` | `1204-lavender-tlb-stat` | `tlbstat = 1; (void)PE_parse_boot_argn("lv_tlbstat", &tlbstat, sizeof(tlbstat)); }` |
| `lv_uninstall` | `1015-lavender-userland-install` | ` if (PE_parse_boot_argn("lv_uninstall", &un, sizeof(un)) && un) { if (lv_exists(real)) {` |
| `lv_wakeramp_frame` | `1311-lavender-wake-ramp` | `PE_parse_boot_argn("lv_wakeramp_ms", &lv_wakeramp_ms, sizeof(lv_wakeramp_ms)); PE_parse_boot_argn("lv_wakeramp_frame", &lv_wakeramp_frame, sizeof(lv_wakeramp_fr` |
| `lv_wakeramp_ms` | `1311-lavender-wake-ramp` | `lv_wakeramp_ms = 250; PE_parse_boot_argn("lv_wakeramp_ms", &lv_wakeramp_ms, sizeof(lv_wakeramp_ms)); PE_parse_boot_argn("lv_wakeramp_frame", &lv_wakeramp_frame,` |
| `lv_wakeramp_settle` | `1350-lavender-blank-swap` | `PE_parse_boot_argn("lv_wakeramp_frame", &lv_wakeramp_frame, sizeof(lv_wakeramp_frame)); PE_parse_boot_argn("lv_wakeramp_settle", &lv_wakeramp_settle, sizeof(lv_` |
| `modem_diag` | `1075-lavender-modem-diag-servers` | `uint32_t diag = 1; (void)PE_parse_boot_argn("modem_diag", &diag, sizeof(diag)); if (diag != 0) {` |
| `modem_go` | `1043-lavender-modem-fat` | `uint32_t go = 0; (void)PE_parse_boot_argn("modem_go", &go, sizeof(go)); if (err == 0 && !go) {` |
| `modem_idle_ms` | `1146-lavender-modem-idle` | `uint32_t idle_ms = 8, last_act = ~0u, quiet = 0, step = 1; (void)PE_parse_boot_argn("modem_idle_ms", &idle_ms, sizeof(idle_ms)); if (idle_ms > 50) {` |
| `modem_mac` | `1081-lavender-wlan-mac-persist` | `uint32_t on = 1; (void)PE_parse_boot_argn("modem_mac", &on, sizeof(on)); if (on == 0) {` |
| `modem_macnv` | `1083-lavender-wlan-mac-nv` | `nv_mac_asked = true; (void)PE_parse_boot_argn("modem_macnv", &on, sizeof(on)); if (on != 0) {` |
| `modem_mode` | `1072-lavender-modem-mode` | `dms_mode_sent = true; if (PE_parse_boot_argn("modem_mode", &mode, sizeof(mode))) { uint8_t set[11] = { 0, 1, 0, 0x2e, 0, 4, 0, 1, 1, 0, (uint8_t)mode };` |
| `modem_msa0` | `1056-lavender-wlan-msa-zero` | `uint32_t clear = 1; (void)PE_parse_boot_argn("modem_msa0", &clear, sizeof(clear)); if (!msa_cleared && clear != 0) {` |
| `modem_prov` | `1076-lavender-uim-provisioning` | `uim_prov_asked = true; (void)PE_parse_boot_argn("modem_prov", &prov, sizeof(prov)); if (prov != 0) {` |
| `modem_qdss` | `1050-lavender-modem-diag` | `uint32_t qdss_val = 1; (void)PE_parse_boot_argn("modem_qdss", &qdss_val, sizeof(qdss_val)); bool qdss = qdss_val == 0 \|\| topaz_rpm_write(0, 0x306b6c63u, 1, 0x` |
| `modem_smmu` | `1055-lavender-wlan-smmu` | `{ (void)PE_parse_boot_argn("modem_smmu", &lv_wlan_smmu_mode, sizeof(lv_wlan_smmu_mode)); if (lv_wlan_smmu_mode != 0) {` |
| `modem_smmu_cb` | `1055-lavender-wlan-smmu` | `uint32_t first = 0; (void)PE_parse_boot_argn("modem_smmu_cb", &first, sizeof(first)); for (uint32_t i = first; i < ncb && i < 64; i++) { /* the lowest bank no v` |
| `modem_wlfw` | `1051-lavender-modem-wlfw-off` | `uint32_t wl = 1; (void)PE_parse_boot_argn("modem_wlfw", &wl, sizeof(wl)); if (wl == 0) {` |
| `modem_wlhost` | `1053-lavender-wlfw-steps` | `w_stop = wl; (void)PE_parse_boot_argn("modem_wlhost", &w_hostcap, sizeof(w_hostcap)); if (wl == 0) {` |
| `modem_wlpwr` | `1052-lavender-wlan-power` | `uint32_t on = 1; (void)PE_parse_boot_argn("modem_wlpwr", &on, sizeof(on)); if (done \|\| on == 0) {` |
| `modem_wlrails` | `1138-lavender-cleanup-wifi-logs` | `uint32_t on = 0; (void)PE_parse_boot_argn("modem_wlrails", &on, sizeof(on)); if (on == 0) {` |

## 10. Sensörler, Termal & Pil (23)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_batt_hold` | `1285-lavender-batt-fail` | `uint32_t hold = 30; (void)PE_parse_boot_argn("lv_batt_hold", &hold, sizeof(hold)); if (good && lv_batt_fails <= hold) {` |
| `lv_battery` | `1168-lavender-battery-gauge` | `int lavender = 1; /* lavender (mk_battery.py): the PM660 gauge; lv_battery=0 for what was before */ (void)PE_parse_boot_argn("lv_battery", &lavender, sizeof(lav` |
| `lv_orient_ms` | `1352-lavender-orient-time` | `(void)PE_parse_boot_argn("lv_orient_n", &need_n, sizeof(need_n)); (void)PE_parse_boot_argn("lv_orient_ms", &need_ms, sizeof(need_ms)); }` |
| `lv_orient_n` | `1352-lavender-orient-time` | `args = 1; (void)PE_parse_boot_argn("lv_orient_n", &need_n, sizeof(need_n)); (void)PE_parse_boot_argn("lv_orient_ms", &need_ms, sizeof(need_ms));` |
| `lv_sns_alscal` | `1292-lavender-sns-hid` | `bool found = false; (void)PE_parse_boot_argn("lv_sns_alscal", &alscal, sizeof(alscal)); uint32_t cal = k == 3 ? alscal : 0;` |
| `lv_sns_hid` | `1292-lavender-sns-hid` | ` (void)PE_parse_boot_argn("lv_sns_hid", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_sns_prox", &lv_sns_prox_always, sizeof(lv_sns_prox_always));` |
| `lv_sns_lphz` | `1292-lavender-sns-hid` | `} else { (void)PE_parse_boot_argn("lv_sns_lphz", &sns_lp_hz, sizeof(sns_lp_hz)); sns_lp_hz = MIN(MAX(sns_lp_hz, 1u), 15u);` |
| `lv_sns_maxhz` | `1411-lavender-sensor-sample-times` | `(void)PE_parse_boot_argn("lv_sns_alscal", &alscal, sizeof(alscal)); (void)PE_parse_boot_argn("lv_sns_maxhz", &sns_max_hz, sizeof(sns_max_hz)); /* (mk_snsts.py) ` |
| `lv_sns_probe` | `1291-lavender-sns-probe` | `if (c.a == SVC_SMGR && !sp_asked) { /* lavender: mk_snsprobe.py */ (void)PE_parse_boot_argn("lv_sns_probe", &sp_on, sizeof(sp_on)); sp_asked = true;` |
| `lv_sns_prox` | `1292-lavender-sns-hid` | `(void)PE_parse_boot_argn("lv_sns_hid", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_sns_prox", &lv_sns_prox_always, sizeof(lv_sns_prox_always)); if (!on \|\| ` |
| `lv_sns_reg` | `1290-lavender-sns-reg` | `if (q_hello_rx && !sr_announced) { (void)PE_parse_boot_argn("lv_sns_reg", &sr_on, sizeof(sr_on)); if (sr_on != 0) {` |
| `lv_tcal` | `1365-lavender-board-therm` | `(void)PE_parse_boot_argn("lv_temp_map", &map, sizeof(map)); (void)PE_parse_boot_argn("lv_tcal", &lv_tcal_centi, sizeof(lv_tcal_centi)); (void)PE_parse_boot_argn` |
| `lv_temp` | `1120-lavender-thermal-log` | `started = true; if (PE_parse_boot_argn("lv_temp", &p, sizeof(p)) && p == 0) { return;` |
| `lv_temp_hid` | `1284-lavender-temp-hid` | `unsigned n = 0; (void)PE_parse_boot_argn("lv_temp_hid", &on, sizeof(on)); if (!on \|\| !IOService::start(provider)) {` |
| `lv_temp_map` | `1365-lavender-board-therm` | `uint64_t map = LV_TEMP_MAP; /* (mk_vadc.py) */ (void)PE_parse_boot_argn("lv_temp_map", &map, sizeof(map)); (void)PE_parse_boot_argn("lv_tcal", &lv_tcal_centi, s` |
| `lv_temp_push_ms` | `1284-lavender-temp-hid` | `fPushMs = 2000; (void)PE_parse_boot_argn("lv_temp_push_ms", &fPushMs, sizeof(fPushMs)); fPushMs = fPushMs < 100 ? 100 : fPushMs;` |
| `lv_therm_hi` | `1165-lavender-thermal-guard` | `(void)PE_parse_boot_argn("lv_metrics_top", &top_n, sizeof(top_n)); (void)PE_parse_boot_argn("lv_therm_hi", &therm_hi, sizeof(therm_hi)); therm_lo = therm_hi > 1` |
| `lv_therm_ios` | `1349-lavender-thermal-act` | `{ (void)PE_parse_boot_argn("lv_therm_ios", &ta_mode, sizeof(ta_mode)); (void)PE_parse_boot_argn("lv_therm_ref_mw", &ta_ref_mw, sizeof(ta_ref_mw));` |
| `lv_therm_lo` | `1165-lavender-thermal-guard` | `therm_lo = therm_hi > 10 ? therm_hi - 10 : 0; (void)PE_parse_boot_argn("lv_therm_lo", &therm_lo, sizeof(therm_lo)); if (period_ms == 0) {` |
| `lv_therm_ref_mw` | `1349-lavender-thermal-act` | `(void)PE_parse_boot_argn("lv_therm_ios", &ta_mode, sizeof(ta_mode)); (void)PE_parse_boot_argn("lv_therm_ref_mw", &ta_ref_mw, sizeof(ta_ref_mw)); (void)PE_parse_` |
| `lv_vadc` | `1365-lavender-board-therm` | `uint32_t on = 1; (void)PE_parse_boot_argn("lv_vadc", &on, sizeof(on)); if (on == 0) {` |
| `lv_vtemp` | `1365-lavender-board-therm` | `uint32_t on = 1; (void)PE_parse_boot_argn("lv_vtemp", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_vtemp_log", &vt_log, sizeof(vt_log));` |
| `lv_vtemp_log` | `1365-lavender-board-therm` | `(void)PE_parse_boot_argn("lv_vtemp", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_vtemp_log", &vt_log, sizeof(vt_log)); if (on == 0) {` |

## 11. Rootfs, Depolama (eMMC/HFS+) & Yeniden Başlatma (10)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_fwpa` | `1011-lavender-gpu-zap → 1014-lavender-redwood-gpu` | `if (ar == NULL) { if (!PE_parse_boot_argn("lv_fwpa", &fwpa, sizeof(fwpa)) \|\| fwpa == 0) { return NULL;` |
| `lv_hfs_grow` | `1289-lavender-hfs-grow` | `uint32_t on = 1; (void)PE_parse_boot_argn("lv_hfs_grow", &on, sizeof(on)); if (on == 0 \|\| armed \|\| !(vfs_flags(mp) & MNT_ROOTFS)) {` |
| `lv_mgreset` | `1105-lavender-mgreset → 1501-tulip-mgreset` | ` if (!PE_parse_boot_argn("lv_mgreset", &mgreset, sizeof(mgreset)) \|\| mgreset == 0) { return 1;` |
| `lv_rb_fastboot` | `1348-lavender-rb-fastboot` | `uint32_t rb = 1; (void)PE_parse_boot_argn("lv_rb_fastboot", &rb, sizeof(rb)); if (rb) {` |
| `lv_reboot_guard` | `1330-lavender-reboot-guard` | ` (void)PE_parse_boot_argn("lv_reboot_guard", &secs, sizeof(secs)); if (secs == 0) {` |
| `lv_reboot_sync` | `1283-lavender-clean-reboot` | `int on = 1; (void)PE_parse_boot_argn("lv_reboot_sync", &on, sizeof(on)); if (!on) {` |
| `lv_recorder` | `1382-lavender-recorder` | `uint32_t rec = 0; PE_parse_boot_argn("lv_recorder", &rec, sizeof(rec)); for (unsigned i = 0; rec != 0 && !restore && i < sizeof(ssc) / sizeof(ssc[0]); i++) {` |
| `lv_renameswap` | `1314-lavender-rename-swap` | `if (!lv_renameswap_read) { PE_parse_boot_argn("lv_renameswap", &lv_renameswap, sizeof(lv_renameswap)); PE_parse_boot_argn("lv_swaplog", &lv_swaplog, sizeof(lv_s` |
| `lv_rootrestore` | `1035-lavender-root-files` | `uint32_t restore = 0; PE_parse_boot_argn("lv_rootrestore", &restore, sizeof(restore)); for (unsigned i = 0; i < sizeof(rootf) / sizeof(rootf[0]); i++) {` |
| `ufswait` | `1312-lavender-emmc-wait` | `wait = 1; /* lavender (mk_emmcwait.py): sleep while a command runs; ufswait=0 spins */ PE_parse_boot_argn("ufswait", &wait, sizeof(wait)); PE_parse_boot_argn("l` |

## 12. USB, Profiler, Loglama & Debug (29)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_bandlog` | `1366-lavender-display-diag` | `lv_bandlog = 0; PE_parse_boot_argn("lv_bandlog", &lv_bandlog, sizeof(lv_bandlog)); lv_bandlog = lv_bandlog < 0 ? 0 : lv_bandlog > LV_BAND_MAX ? LV_BAND_MAX : lv` |
| `lv_exitlog` | `1230-lavender-exit-log` | `lv_exitlog_read = 1; if (!PE_parse_boot_argn("lv_exitlog", lv_exitlog, sizeof(lv_exitlog))) { lv_exitlog[0] = 0;` |
| `lv_fsynclog` | `1315-lavender-fsync-log` | `if (!lv_fsynclog_read) { PE_parse_boot_argn("lv_fsynclog", &lv_fsynclog, sizeof(lv_fsynclog)); lv_fsynclog_read = 1;` |
| `lv_metrics` | `1160-lavender-metrics` | `} (void)PE_parse_boot_argn("lv_metrics", &period_ms, sizeof(period_ms)); (void)PE_parse_boot_argn("lv_metrics_khz", &khz_every, sizeof(khz_every));` |
| `lv_metrics_khz` | `1160-lavender-metrics` | `(void)PE_parse_boot_argn("lv_metrics", &period_ms, sizeof(period_ms)); (void)PE_parse_boot_argn("lv_metrics_khz", &khz_every, sizeof(khz_every)); (void)PE_parse` |
| `lv_metrics_self` | `1343-lavender-idle-defaults` | `self_on = 0; (void)PE_parse_boot_argn("lv_metrics_self", &self_on, sizeof(self_on)); }` |
| `lv_metrics_top` | `1160-lavender-metrics` | `(void)PE_parse_boot_argn("lv_metrics_khz", &khz_every, sizeof(khz_every)); (void)PE_parse_boot_argn("lv_metrics_top", &top_n, sizeof(top_n)); if (period_ms == 0` |
| `lv_opentrace` | `1379-lavender-opentrace` | `if (!lv_ot_parsed) { if (!PE_parse_boot_argn("lv_opentrace", lv_ot_name, sizeof(lv_ot_name))) { lv_ot_name[0] = 0;` |
| `lv_opentrace_n` | `1379-lavender-opentrace` | `} PE_parse_boot_argn("lv_opentrace_n", &lv_ot_left, sizeof(lv_ot_left)); lv_ot_parsed = 1;` |
| `lv_serror` | `1047-lavender-serror-record` | `uint32_t on = 0; (void)PE_parse_boot_argn("lv_serror", &on, sizeof(on)); lv_serror_on = on != 0;` |
| `lv_sklog` | `1232-lavender-sk-log` | `PE_parse_boot_argn("sk_verbose", &sk_verbose, sizeof(sk_verbose)); PE_parse_boot_argn("lv_sklog", &lv_sklog, sizeof(lv_sklog)); (void) PE_parse_boot_argn("sk_op` |
| `lv_swaplog` | `1158-lavender-swap-log → 1314-lavender-rename-swap` | `PE_parse_boot_argn("lv_renameswap", &lv_renameswap, sizeof(lv_renameswap)); PE_parse_boot_argn("lv_swaplog", &lv_swaplog, sizeof(lv_swaplog)); lv_renameswap_rea` |
| `lv_usb_guard` | `1330-lavender-reboot-guard` | ` (void)PE_parse_boot_argn("lv_usb_guard", &ud_guard_secs, sizeof(ud_guard_secs)); if (ud_guard_secs == 0) {` |
| `lv_usb_irq` | `1341-lavender-idle-irq` | ` (void)PE_parse_boot_argn("lv_usb_irq", &want, sizeof(want)); (void)PE_parse_boot_argn("lv_usb_irq_ms", &ud_irq_ms, sizeof(ud_irq_ms));` |
| `lv_usb_irq_ms` | `1341-lavender-idle-irq` | `(void)PE_parse_boot_argn("lv_usb_irq", &want, sizeof(want)); (void)PE_parse_boot_argn("lv_usb_irq_ms", &ud_irq_ms, sizeof(ud_irq_ms)); ud_irq_ms = ud_irq_ms < 2` |
| `lv_usb_mux` | `1353-lavender-usb-mux` | `/* lavender (mk_usbmux.py): the multiplexer's interface only when asked for */ (void)PE_parse_boot_argn("lv_usb_mux", &ud_mux_on, sizeof(ud_mux_on)); if (ud_mux` |
| `lvusb` | `1001-lavender-usb-log` | ` PE_parse_boot_argn("lvusb", &enabled, sizeof(enabled)); if (!enabled \|\| started) {` |
| `sweetprof` | `1148-lavender-prof` | `static int chan; if (PE_parse_boot_argn("sweetprof", lv_prof_name, sizeof(lv_prof_name)) && lv_prof_name[0] != 0) { thread_t pt;` |
| `sweetprof_busy` | `1373-lavender-profiler-busy` | `PE_parse_boot_argn("sweetprof_busy", &busy, sizeof(busy)); lv_busy_need = (uint64_t)busy * 10000000ull;` |
| `sweetprof_first` | `1148-lavender-prof` | `uint32_t first = 60, us = 1000, secs = 30; PE_parse_boot_argn("sweetprof_first", &first, sizeof(first)); PE_parse_boot_argn("sweetprof_us", &us, sizeof(us));` |
| `sweetprof_full` | `1180-lavender-prof-full` | `full = 0; PE_parse_boot_argn("sweetprof_full", &full, sizeof(full)); }` |
| `sweetprof_s` | `1148-lavender-prof` | `PE_parse_boot_argn("sweetprof_us", &us, sizeof(us)); PE_parse_boot_argn("sweetprof_s", &secs, sizeof(secs)); (void)tsleep(&chan, PZERO, "lvprof", (int)first * h` |
| `sweetprof_us` | `1148-lavender-prof` | `PE_parse_boot_argn("sweetprof_first", &first, sizeof(first)); PE_parse_boot_argn("sweetprof_us", &us, sizeof(us)); PE_parse_boot_argn("sweetprof_s", &secs, size` |
| `sweetprof_ustk` | `1475-lavender-profustack` | `lvp_ud = 0; if (PE_parse_boot_argn("sweetprof_ustk", &lvp_ud, sizeof(lvp_ud)) && lvp_ud > LVP_UD) { lvp_ud = LVP_UD;` |
| `sweetprof_wait` | `1316-lavender-prof-wait` | `uint32_t waits = 120, waited = 0; PE_parse_boot_argn("sweetprof_wait", &waits, sizeof(waits)); for (;;) {` |
| `sweetsample_first` | `1032-lavender-sampler-timing` | `uint32_t first = 90, every = 120, count = 40; PE_parse_boot_argn("sweetsample_first", &first, sizeof(first)); PE_parse_boot_argn("sweetsample_s", &every, sizeof` |
| `sweetsample_n` | `1032-lavender-sampler-timing` | `PE_parse_boot_argn("sweetsample_s", &every, sizeof(every)); PE_parse_boot_argn("sweetsample_n", &count, sizeof(count)); (void)tsleep(&chan, PZERO, "sweetsmp", (` |
| `sweetsample_s` | `1032-lavender-sampler-timing` | `PE_parse_boot_argn("sweetsample_first", &first, sizeof(first)); PE_parse_boot_argn("sweetsample_s", &every, sizeof(every)); PE_parse_boot_argn("sweetsample_n", ` |
| `sweetstderr` | `1058-lavender-stderr-tap → 1061-lavender-amfi-dev-vars` | `if (on < 0) { on = PE_parse_boot_argn("sweetstderr", want, sizeof(want)) && want[0] != 0; }` |

## 2. GPU (Adreno 509), SMMU, Metal & Surface (48)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `gpu_hangdump` | `1139-lavender-gpu-hang-recover` | `uint32_t on = 1; (void)PE_parse_boot_argn("gpu_hangdump", &on, sizeof(on)); if (on == 0) {` |
| `gpu_hangdump_words` | `1221-lavender-hangdump-smmu` | `uint32_t words = 1024; (void)PE_parse_boot_argn("gpu_hangdump_words", &words, sizeof(words)); if (!gpu_identity && ib1 >= 0x800) {` |
| `gpu_hwcg` | `1140-lavender-gpu-hwcg-switch → 1179-lavender-gpu-647` | `uint32_t gated = 1; /* mk_gpu647.py: 647 MHz holds only with clock gating (ct1; ungated: bu1, cj1) */ PE_parse_boot_argn("gpu_hwcg", &gated, sizeof(gated)); if ` |
| `gpu_hwcg_mask` | `1178-lavender-gpu-hwcg-mask` | `uint32_t mask = 0x7ff; /* gpu_hwcg_mask (mk_gpuhwcgmask.py): the blocks that gate */ PE_parse_boot_argn("gpu_hwcg_mask", &mask, sizeof(mask)); for (unsigned i =` |
| `gpu_recover` | `1139-lavender-gpu-hang-recover` | `redwood_gpu_report(why); PE_parse_boot_argn("gpu_recover", &recover, sizeof(recover)); if (recover != 0 && gGPURecovered < 20 && redwood_gpu_recover()) {` |
| `lv_bhs` | `1009-lavender-gpu-power` | `uint32_t bhs = 1; PE_parse_boot_argn("lv_bhs", &bhs, sizeof(bhs)); if (bhs) {` |
| `lv_contig_backoff_s` | `1172-lavender-contig-backoff` | `PE_parse_boot_argn("sweetsurf_contig", &contig_on, sizeof(contig_on)); PE_parse_boot_argn("lv_contig_backoff_s", &contig_backoff, sizeof(contig_backoff)); PE_pa` |
| `lv_contig_min_kb` | `1172-lavender-contig-backoff` | `PE_parse_boot_argn("lv_contig_backoff_s", &contig_backoff, sizeof(contig_backoff)); PE_parse_boot_argn("lv_contig_min_kb", &contig_min_kb, sizeof(contig_min_kb)` |
| `lv_cx_sets` | `1177-lavender-gpu-pll → 1347-lavender-gpu-rail` | ` PE_parse_boot_argn("lv_cx_sets", &sets, sizeof(sets)); if (!up && (lv_gpu_off & 2) && lv_gpu_pll_ok) {` |
| `lv_gfx_lvl` | `1009-lavender-gpu-power` | `uint32_t lvl = 0x80; PE_parse_boot_argn("lv_gfx_lvl", &lvl, sizeof(lvl)); if (lvl) {` |
| `lv_gpu` | `1009-lavender-gpu-power` | `uint32_t gpu = 0; PE_parse_boot_argn("lv_gpu", &gpu, sizeof(gpu)); if (gpu) {` |
| `lv_gpu_cx_min` | `1347-lavender-gpu-rail` | `PE_parse_boot_argn("lv_gpu_off_lvl", &lv_gpu_off_lvl, sizeof(lv_gpu_off_lvl)); PE_parse_boot_argn("lv_gpu_cx_min", &lv_gpu_cx_min, sizeof(lv_gpu_cx_min)); uint3` |
| `lv_gpu_dvfs` | `1171-lavender-gpu-dvfs` | `thread_t thread; PE_parse_boot_argn("lv_gpu_dvfs", &dvfs, sizeof(dvfs)); if (dvfs && kernel_thread_start(lv_gpu_dvfs_thread, NULL, &thread) == KERN_SUCCESS) {` |
| `lv_gpu_dvfs_down` | `1171-lavender-gpu-dvfs` | `PE_parse_boot_argn("lv_gpu_dvfs_up", &up, sizeof(up)); PE_parse_boot_argn("lv_gpu_dvfs_down", &down, sizeof(down)); if (period < 10) {` |
| `lv_gpu_dvfs_ms` | `1171-lavender-gpu-dvfs` | `uint32_t period = 50, up = 85, down = 40; PE_parse_boot_argn("lv_gpu_dvfs_ms", &period, sizeof(period)); PE_parse_boot_argn("lv_gpu_dvfs_up", &up, sizeof(up));` |
| `lv_gpu_dvfs_up` | `1171-lavender-gpu-dvfs` | `PE_parse_boot_argn("lv_gpu_dvfs_ms", &period, sizeof(period)); PE_parse_boot_argn("lv_gpu_dvfs_up", &up, sizeof(up)); PE_parse_boot_argn("lv_gpu_dvfs_down", &do` |
| `lv_gpu_hbb` | `1187-lavender-gpu-hbb` | `uint32_t hbb = 2; PE_parse_boot_argn("lv_gpu_hbb", &hbb, sizeof(hbb)); hbb &= 3;` |
| `lv_gpu_hi` | `1177-lavender-gpu-pll → 1179-lavender-gpu-647` | `PE_parse_boot_argn("gpu_hwcg", &gated, sizeof(gated)); if (gated == 0 && !PE_parse_boot_argn("lv_gpu_hi", &lv_gpu_hi_mhz, sizeof(lv_gpu_hi_mhz))) { lv_gpu_hi_mh` |
| `lv_gpu_mhz` | `1026-lavender-gpu-600mhz` | `/* lavender: lv_gpu_mhz=600 - GPLL0 / 1 on rail level 0x180 (gfx corner 7, good to 647 MHz); mk_gpu600.py */ PE_parse_boot_argn("lv_gpu_mhz", &mhz, sizeof(mhz))` |
| `lv_gpu_off` | `1347-lavender-gpu-rail` | `uint64_t was = 0, t0 = 0, said = 0, at_high = 0, span = 0; PE_parse_boot_argn("lv_gpu_off", &lv_gpu_off, sizeof(lv_gpu_off)); PE_parse_boot_argn("lv_gpu_off_lvl` |
| `lv_gpu_off_lvl` | `1347-lavender-gpu-rail` | `PE_parse_boot_argn("lv_gpu_off", &lv_gpu_off, sizeof(lv_gpu_off)); PE_parse_boot_argn("lv_gpu_off_lvl", &lv_gpu_off_lvl, sizeof(lv_gpu_off_lvl)); PE_parse_boot_` |
| `lv_gpu_pool_mb` | `1189-lavender-gpu-pool-size → 2003-tulip-wide-ram-gpu-pool` | `s = top > GPU_POOL_BASE ? top - GPU_POOL_BASE : 0; if (PE_parse_boot_argn("lv_gpu_pool_mb", &mb, sizeof(mb)) && mb != 0 && ((uint64_t)mb << 20) < s) { s = (uint` |
| `lv_gpu_cycle` | `2034-tulip-gpu-power-cycle` | a hung GPU: 0 software resets only, 1 (default) its power off and on when the first one fails, 2 at every recovery |
| `lv_smmu_hupcf` | `2034-tulip-gpu-power-cycle` | 1 (default): the GPU goes on after an access to a wrong address; 0: it stops, as before |
| `lv_gpu_safe` | `1182-lavender-gpu-safe` | `uint32_t on = 1; PE_parse_boot_argn("lv_gpu_safe", &on, sizeof(on)); if (on != 0) {` |
| `lv_gpu_wake_hi` | `1350-lavender-blank-swap` | `wake_hi = 1; (void)PE_parse_boot_argn("lv_gpu_wake_hi", &wake_hi, sizeof(wake_hi)); }` |
| `lv_gpu_wd_ms` | `1184-lavender-gpu-watchdog` | `uint32_t v = 2000; PE_parse_boot_argn("lv_gpu_wd_ms", &v, sizeof(v)); limit_ms = (int)v;` |
| `lv_gpumem` | `1013-lavender-gpu-cp` | `PE_parse_boot_argn("lv_fwpa", &fwpa, sizeof(fwpa)); PE_parse_boot_argn("lv_gpumem", &mem, sizeof(mem)); const volatile uint8_t *ar = fwpa ? (const volatile uint` |
| `lv_isp_gpu` | `1454-lavender-isp-gpu` | `s_gpu_on = 0; (void)PE_parse_boot_argn("lv_isp_gpu", &s_gpu_on, sizeof(s_gpu_on)); (void)PE_parse_boot_argn("lv_isp_gpu_wait_ms", &s_gpu_wait_ms, sizeof(s_gpu_w` |
| `lv_isp_gpu_wait_ms` | `1454-lavender-isp-gpu` | `(void)PE_parse_boot_argn("lv_isp_gpu", &s_gpu_on, sizeof(s_gpu_on)); (void)PE_parse_boot_argn("lv_isp_gpu_wait_ms", &s_gpu_wait_ms, sizeof(s_gpu_wait_ms)); s_gp` |
| `lv_metal_class` | `1226-lavender-metal-keys` | `if (PE_parse_boot_argn("lv_metal_plugin", plugin, sizeof(plugin)) && plugin[0] != 0) { (void)PE_parse_boot_argn("lv_metal_class", cls, sizeof(cls)); accel->setP` |
| `lv_metal_plugin` | `1226-lavender-metal-keys → 1359-lavender-metal-default` | `} if (PE_parse_boot_argn("lv_metal_plugin", asked, sizeof(asked))) { strlcpy(plugin, strcmp(asked, "0") == 0 ? "" : asked, sizeof(plugin));` |
| `lv_smmu_arena` | `1220-lavender-smmu-arena` | `smmu_arena = 1; (void)PE_parse_boot_argn("lv_smmu_arena", &smmu_arena, sizeof(smmu_arena)); /* lavender (mk_smmuarena.py) */ }` |
| `lv_smmu_impl` | `1012-lavender-gpu-smmu` | `uint32_t do_impl = 0; PE_parse_boot_argn("lv_smmu_impl", &do_impl, sizeof(do_impl)); for (unsigned i = 0; do_impl && i < sizeof(impl) / sizeof(impl[0]); i++) {` |
| `lv_smmu_smr` | `1012-lavender-gpu-smmu` | `uint32_t do_smr = 1; PE_parse_boot_argn("lv_smmu_smr", &do_smr, sizeof(do_smr)); if (do_smr && !(sr(0x800) & 0x80000000u)) {` |
| `lv_smmu_surf` | `1196-lavender-smmu-surf` | `smmu_surf = 3; (void)PE_parse_boot_argn("lv_smmu_surf", &smmu_surf, sizeof(smmu_surf)); /* lavender (mk_smmusurf.py) */ }` |
| `lv_surf_bpe` | `1229-lavender-surf-bpe` | `surf_bpe = 1; (void)PE_parse_boot_argn("lv_surf_bpe", &surf_bpe, sizeof(surf_bpe)); /* lavender (mk_surfbpe.py) */ }` |
| `lv_surf_inval` | `1209-lavender-gpu-written-surfaces` | `lv_fresh_on = 1; (void)PE_parse_boot_argn("lv_surf_inval", &lv_fresh_on, sizeof(lv_fresh_on)); }` |
| `lv_surf_inval_log` | `1209-lavender-gpu-written-surfaces` | `lv_fresh_log = 0; (void)PE_parse_boot_argn("lv_surf_inval_log", &lv_fresh_log, sizeof(lv_fresh_log)); }` |
| `lv_surf_usecount` | `1308-lavender-iosurface-usecount` | `lv_use_on = 1; (void)PE_parse_boot_argn("lv_surf_usecount", &lv_use_on, sizeof(lv_use_on)); IOLog("SWEET SURF: use counts %s (lv_surf_usecount)\n", lv_use_on ? ` |
| `lv_surf_wclean` | `1225-lavender-unlock-clean` | `lv_wclean_on = 1; (void)PE_parse_boot_argn("lv_surf_wclean", &lv_wclean_on, sizeof(lv_wclean_on)); }` |
| `lv_surf_zflush` | `1224-lavender-zero-flush` | `lv_zflush_on = 1; (void)PE_parse_boot_argn("lv_surf_zflush", &lv_zflush_on, sizeof(lv_zflush_on)); }` |
| `lv_therm_gpu_mw` | `1349-lavender-thermal-act` | `(void)PE_parse_boot_argn("lv_therm_ref_mw", &ta_ref_mw, sizeof(ta_ref_mw)); (void)PE_parse_boot_argn("lv_therm_gpu_mw", &ta_gpu_min_mw, sizeof(ta_gpu_min_mw)); ` |
| `lv_vbif` | `1170-lavender-gpu-vbif` | `(void)PE_parse_boot_argn("lv_metrics_top", &top_n, sizeof(top_n)); (void)PE_parse_boot_argn("lv_vbif", &vbif_sel, sizeof(vbif_sel)); (void)PE_parse_boot_argn("l` |
| `lv_vbif_sweep` | `1170-lavender-gpu-vbif` | `(void)PE_parse_boot_argn("lv_vbif", &vbif_sel, sizeof(vbif_sel)); (void)PE_parse_boot_argn("lv_vbif_sweep", &vbif_sweep, sizeof(vbif_sweep)); (void)PE_parse_boo` |
| `lv_venus_smmu` | `1322-lavender-venus-stage1` | `uint32_t mode = 1; PE_parse_boot_argn("lv_venus_smmu", &mode, sizeof(mode)); if (!program \|\| mode == 0) {` |
| `lv_zapzone` | `1011-lavender-gpu-zap` | `uint64_t low = 0x95000000ull; PE_parse_boot_argn("lv_zapzone", &low, sizeof(low)); volatile uint8_t *lowva = (volatile uint8_t *)ml_io_map(low, 0x200000);` |
| `sweetfb_gpucopy` | `1157-lavender-gpu-copy-test` | `gpucopy = 0; PE_parse_boot_argn("sweetfb_gpucopy", &gpucopy, sizeof(gpucopy)); }` |
| `sweetsurf_arena` | `1029-lavender-surface-arena` | `(void)gpu; PE_parse_boot_argn("sweetsurf_arena", &mb, sizeof(mb)); unsigned want = mb / (SWEET_ARENA_CHUNK >> 20), n = 0;` |
| `sweetsurf_contig` | `1172-lavender-contig-backoff` | `contig_read = 1; PE_parse_boot_argn("sweetsurf_contig", &contig_on, sizeof(contig_on)); PE_parse_boot_argn("lv_contig_backoff_s", &contig_backoff, sizeof(contig` |

## 3. DRAM & RPM Clock Scaling (3)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_ddr_khz` | `1008-lavender-perf → 1269-lavender-ddr-screen` | `uint32_t khz = 0, off_khz = 200000; PE_parse_boot_argn("lv_ddr_khz", &khz, sizeof(khz)); PE_parse_boot_argn("lv_ddr_off_khz", &off_khz, sizeof(off_khz));` |
| `lv_ddr_off_khz` | `1269-lavender-ddr-screen` | `PE_parse_boot_argn("lv_ddr_khz", &khz, sizeof(khz)); PE_parse_boot_argn("lv_ddr_off_khz", &off_khz, sizeof(off_khz)); if (khz == 0 \|\| off_khz == 0) {` |
| `lv_rpm_scale` | `1141-lavender-rpm-clock-scaling` | `PE_parse_boot_argn("lv_rpm_scale", &scale, sizeof(scale)); if (bench != 0 \|\| khz != 0 \|\| scale != 0) {` |

## 4. Kamera, ISP, Autofocus & Flaş (58)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_act_slew` | `1447-lavender-lens-glide` | `PE_parse_boot_argn("lv_act_slew", &cam_act_slew, sizeof(cam_act_slew)); /* (mk_actslew.py) */ PE_parse_boot_argn("lv_act_slew_us", &cam_act_slew_us, sizeof(cam_` |
| `lv_act_slew_us` | `1447-lavender-lens-glide` | `PE_parse_boot_argn("lv_act_slew", &cam_act_slew, sizeof(cam_act_slew)); /* (mk_actslew.py) */ PE_parse_boot_argn("lv_act_slew_us", &cam_act_slew_us, sizeof(cam_` |
| `lv_act_wait` | `1457-lavender-act-wait` | `PE_parse_boot_argn("lv_act_slew_us", &cam_act_slew_us, sizeof(cam_act_slew_us)); PE_parse_boot_argn("lv_act_wait", &cam_act_wait, sizeof(cam_act_wait)); /* (mk_` |
| `lv_af` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_isp_focus", &s_isp_focus, sizeof(s_isp_focus)); PE_parse_boot_argn("lv_af", &s_af, sizeof(s_af)); /* (mk_af.py) */ PE_parse_boot_argn("lv` |
| `lv_af_code` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af_settle", &s_af_settle, sizeof(s_af_settle)); PE_parse_boot_argn("lv_af_code", &s_af_code, sizeof(s_af_code)); PE_parse_boot_argn("lv_a` |
| `lv_af_hi` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af_lo", &s_af_lo, sizeof(s_af_lo)); PE_parse_boot_argn("lv_af_hi", &s_af_hi, sizeof(s_af_hi)); PE_parse_boot_argn("lv_af_step", &s_af_ste` |
| `lv_af_lo` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af", &s_af, sizeof(s_af)); /* (mk_af.py) */ PE_parse_boot_argn("lv_af_lo", &s_af_lo, sizeof(s_af_lo)); PE_parse_boot_argn("lv_af_hi", &s_` |
| `lv_af_local` | `1462-lavender-af-local` | `PE_parse_boot_argn("lv_af_log", &s_af_log, sizeof(s_af_log)); PE_parse_boot_argn("lv_af_local", &s_af_local, sizeof(s_af_local)); /* (mk_aflocal.py) */ if (s_af` |
| `lv_af_log` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af_code", &s_af_code, sizeof(s_af_code)); PE_parse_boot_argn("lv_af_log", &s_af_log, sizeof(s_af_log)); if (s_af == 0) {` |
| `lv_af_minluma` | `1476-lavender-afdark` | `PE_parse_boot_argn("lv_af_local", &s_af_local, sizeof(s_af_local)); /* (mk_aflocal.py) */ PE_parse_boot_argn("lv_af_minluma", &s_af_minluma, sizeof(s_af_minluma` |
| `lv_af_settle` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af_step", &s_af_step, sizeof(s_af_step)); PE_parse_boot_argn("lv_af_settle", &s_af_settle, sizeof(s_af_settle)); PE_parse_boot_argn("lv_a` |
| `lv_af_step` | `1421-lavender-autofocus` | `PE_parse_boot_argn("lv_af_hi", &s_af_hi, sizeof(s_af_hi)); PE_parse_boot_argn("lv_af_step", &s_af_step, sizeof(s_af_step)); PE_parse_boot_argn("lv_af_settle", &` |
| `lv_cam_ae` | `1400-lavender-camera-live-frames` | `uint32_t exp = cam_live_want_exp, gain = cam_live_want_gain, ae = 1, e0 = 0, g0 = 0, e1 = 0, g1 = 0; (void)PE_parse_boot_argn("lv_cam_ae", &ae, sizeof(ae)); (vo` |
| `lv_cam_aetarget` | `1422-lavender-camera-smooth-preview` | `(void)PE_parse_boot_argn("lv_cam_aetarget", &target, sizeof(target)); uint32_t p10 = vts * 3 / 10; /* lines in 10 ms at 30 frames/s */` |
| `lv_cam_afcap` | `1450-lavender-af-capability` | `uint32_t afcap = 1; (void)PE_parse_boot_argn("lv_cam_afcap", &afcap, sizeof(afcap)); isp_put32(buf, len, 0x30, a0 == 0 && afcap ? 1 : 0);` |
| `lv_cam_awb` | `1443-lavender-camera-awb` | `/* lavender (mk_camawb.py): fixed gains given: no automatic white balance */ PE_parse_boot_argn("lv_cam_awb", &s_cam_awb, sizeof(s_cam_awb)); if (PE_parse_boot_` |
| `lv_cam_bands` | `1422-lavender-camera-smooth-preview` | `{ PE_parse_boot_argn("lv_cam_bands", &s_cam_bands, sizeof(s_cam_bands)); s_cam_bands = s_cam_bands < 1 ? 1 : s_cam_bands > ISP_NBAND ? ISP_NBAND : s_cam_bands;` |
| `lv_cam_bufs` | `1422-lavender-camera-smooth-preview` | `unsigned want = RDI_NB; (void)PE_parse_boot_argn("lv_cam_bufs", &want, sizeof(want)); cr_bufs[0] = cr_buf;` |
| `lv_cam_dual` | `1452-lavender-isp-dual-output` | `s_isp_fps_arg = PE_parse_boot_argn("lv_isp_fps", &s_isp_fps, sizeof(s_isp_fps)); PE_parse_boot_argn("lv_cam_dual", &s_cam_dual, sizeof(s_cam_dual)); /* (mk_ispd` |
| `lv_cam_ebands` | `1453-lavender-isp-silver-bands` | `/* lavender (mk_ispebands.py): Silver bands after the Gold ones (only with all four Gold bands) */ PE_parse_boot_argn("lv_cam_ebands", &s_cam_ebands, sizeof(s_c` |
| `lv_cam_ewt` | `1453-lavender-isp-silver-bands` | `PE_parse_boot_argn("lv_cam_ebands", &s_cam_ebands, sizeof(s_cam_ebands)); PE_parse_boot_argn("lv_cam_ewt", &s_cam_ewt, sizeof(s_cam_ewt)); s_cam_ebands = s_cam_` |
| `lv_cam_exp` | `1392-lavender-camera-raw-2b` | `uint32_t exp = 2000, gain = 0x80; (void)PE_parse_boot_argn("lv_cam_exp", &exp, sizeof(exp)); (void)PE_parse_boot_argn("lv_cam_gain", &gain, sizeof(gain));` |
| `lv_cam_front_rot` | `1463-lavender-front-rot` | `PE_parse_boot_argn("lv_af_log", &s_af_log, sizeof(s_af_log)); PE_parse_boot_argn("lv_cam_front_rot", &s_front_rot, sizeof(s_front_rot)); /* (mk_frontrot.py) */ ` |
| `lv_cam_gain` | `1392-lavender-camera-raw-2b` | `(void)PE_parse_boot_argn("lv_cam_exp", &exp, sizeof(exp)); (void)PE_parse_boot_argn("lv_cam_gain", &gain, sizeof(gain)); {` |
| `lv_cam_hfr` | `1451-lavender-camera-hfr` | `uint32_t on = 0, max = 120; (void)PE_parse_boot_argn("lv_cam_hfr", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_cam_hfr_max", &max, sizeof(max));` |
| `lv_cam_hfr_max` | `1451-lavender-camera-hfr` | `(void)PE_parse_boot_argn("lv_cam_hfr", &on, sizeof(on)); (void)PE_parse_boot_argn("lv_cam_hfr_max", &max, sizeof(max)); if (!on \|\| front \|\| fps <= 30) {` |
| `lv_cam_linger_ms` | `1464-lavender-cam-linger` | `uint32_t ms = 4000; (void)PE_parse_boot_argn("lv_cam_linger_ms", &ms, sizeof(ms)); if (ms == 0) {` |
| `lv_cam_live_front` | `1400-lavender-camera-live-frames` | `uint32_t front = args->scalarInputCount >= 1 && args->scalarInput[0] == 2 ? 1 : 0; (void)PE_parse_boot_argn("lv_cam_live_front", &front, sizeof(front)); /* test` |
| `lv_cam_maxexp` | `1400-lavender-camera-live-frames` | `uint32_t maxexp = cam_live_vts - 16; /* the whole frame */ (void)PE_parse_boot_argn("lv_cam_maxexp", &maxexp, sizeof(maxexp)); uint32_t m = mean ? mean : 1;` |
| `lv_cam_mclk` | `1391-lavender-camera-raw-2a` | `} (void)PE_parse_boot_argn("lv_cam_mclk", &cam_mclk, sizeof(cam_mclk)); cam_mode = 1;` |
| `lv_cam_pool` | `1401-lavender-framebuffer-420-layers` | `camPool = 1; PE_parse_boot_argn("lv_cam_pool", &camPool, sizeof(camPool)); }` |
| `lv_cam_rdi` | `1392-lavender-camera-raw-2b` | `(void)cam_reg(1, 0x10, 0x0005, 2, 1, &fc[0]); (void)PE_parse_boot_argn("lv_cam_rdi", &cam_rdi, sizeof(cam_rdi)); /* exposure (lines) and analog gain (0x20 = 1x)` |
| `lv_cam_smr` | `1392-lavender-camera-raw-2b` | `uint32_t how = 1; (void)PE_parse_boot_argn("lv_cam_smr", &how, sizeof(how)); for (uint32_t sid = 0xc00; sid < (how == 2 ? 0xc01u : 0xc04u); sid++) {` |
| `lv_cam_startwait_ms` | `1448-lavender-camera-start-waits` | `(void)PE_parse_boot_argn("lv_cam_startwait_ms", &waitms, sizeof(waitms)); while (!OSCompareAndSwap(0, 1, &cam_busy)) {` |
| `lv_cam_vfe_off` | `1438-lavender-cam-vfe-power` | `uint32_t vfe_off = 0; (void)PE_parse_boot_argn("lv_cam_vfe_off", &vfe_off, sizeof(vfe_off)); if (vfe_off) {` |
| `lv_cam_warm` | `1424-lavender-camera-path-stays-set` | `uint32_t warm = 1; /* (mk_camwarm.py) the path stays set for the next session */ (void)PE_parse_boot_argn("lv_cam_warm", &warm, sizeof(warm)); if (warm) {` |
| `lv_cam_wb_b` | `1400-lavender-camera-live-frames → 1443-lavender-camera-awb` | `if (PE_parse_boot_argn("lv_cam_wb_r", &s_cam_wb_r, sizeof(s_cam_wb_r)) \| PE_parse_boot_argn("lv_cam_wb_b", &s_cam_wb_b, sizeof(s_cam_wb_b))) { s_cam_awb = 0;` |
| `lv_cam_wb_r` | `1400-lavender-camera-live-frames → 1443-lavender-camera-awb` | `PE_parse_boot_argn("lv_cam_awb", &s_cam_awb, sizeof(s_cam_awb)); if (PE_parse_boot_argn("lv_cam_wb_r", &s_cam_wb_r, sizeof(s_cam_wb_r)) \| PE_parse_boot_argn("l` |
| `lv_fb_hwcam` | `1401-lavender-framebuffer-420-layers` | `lv_hwcam = 1; PE_parse_boot_argn("lv_fb_hwcam", &lv_hwcam, sizeof(lv_hwcam)); }` |
| `lv_isp` | `1377-lavender-isp-log` | `uint32_t on = 0; PE_parse_boot_argn("lv_isp", &on, sizeof(on)); if (on == 0) {` |
| `lv_isp_709` | `1459-lavender-isp-709` | `PE_parse_boot_argn("lv_cam_bands", &s_cam_bands, sizeof(s_cam_bands)); PE_parse_boot_argn("lv_isp_709", &s_isp_709, sizeof(s_isp_709)); /* (mk_isp709.py) */ s_c` |
| `lv_isp_ch` | `1384-lavender-isp-channels` | `PE_parse_boot_argn("lv_isp_log", &s_isp_log, sizeof(s_isp_log)); PE_parse_boot_argn("lv_isp_ch", &s_isp_ch, sizeof(s_isp_ch)); AppleH10CamIn *svc = OSTypeAlloc(` |
| `lv_isp_drvlog` | `1386-lavender-isp-torch` | `PE_parse_boot_argn("lv_isp_sensor", &s_isp_sensor, sizeof(s_isp_sensor)); PE_parse_boot_argn("lv_isp_drvlog", &s_isp_drvlog, sizeof(s_isp_drvlog)); AppleH10CamI` |
| `lv_isp_flash` | `1440-lavender-isp-display-flash` | `s_isp_flash_still = 0; (void)PE_parse_boot_argn("lv_isp_flash", &s_isp_flash, sizeof(s_isp_flash)); s_isp_still_since = 0;` |
| `lv_isp_flash_wait` | `1441-lavender-isp-flash-look` | `(void)PE_parse_boot_argn("lv_isp_flash", &s_isp_flash, sizeof(s_isp_flash)); (void)PE_parse_boot_argn("lv_isp_flash_wait", &s_isp_flash_wait, sizeof(s_isp_flash` |
| `lv_isp_focus` | `1415-lavender-isp-frame-metadata` | `PE_parse_boot_argn("lv_isp_meta", &s_isp_meta, sizeof(s_isp_meta)); /* (mk_ispmeta.py) */ PE_parse_boot_argn("lv_isp_focus", &s_isp_focus, sizeof(s_isp_focus));` |
| `lv_isp_fps` | `1398-lavender-isp-frames-pattern → 1451-lavender-camera-hfr` | `s_isp_fps_arg = PE_parse_boot_argn("lv_isp_fps", &s_isp_fps, sizeof(s_isp_fps)); /* lavender (mk_camawb.py): fixed gains given: no automatic white balance */` |
| `lv_isp_frames` | `1398-lavender-isp-frames-pattern` | `PE_parse_boot_argn("lv_isp_drvlog", &s_isp_drvlog, sizeof(s_isp_drvlog)); PE_parse_boot_argn("lv_isp_frames", &s_isp_frames, sizeof(s_isp_frames)); PE_parse_boo` |
| `lv_isp_gyro_hz` | `1410-lavender-isp-motion` | `PE_parse_boot_argn("lv_isp_motion", &s_isp_motion, sizeof(s_isp_motion)); /* (mk_ispmotion.py) */ PE_parse_boot_argn("lv_isp_gyro_hz", &s_isp_gyro_hz, sizeof(s_` |
| `lv_isp_log` | `1377-lavender-isp-log` | `} PE_parse_boot_argn("lv_isp_log", &s_isp_log, sizeof(s_isp_log)); AppleH10CamIn *svc = OSTypeAlloc(AppleH10CamIn);` |
| `lv_isp_meta` | `1415-lavender-isp-frame-metadata` | `PE_parse_boot_argn("lv_isp_motion", &s_isp_motion, sizeof(s_isp_motion)); /* (mk_ispmotion.py) */ PE_parse_boot_argn("lv_isp_meta", &s_isp_meta, sizeof(s_isp_me` |
| `lv_isp_motion` | `1410-lavender-isp-motion` | `PE_parse_boot_argn("lv_isp_stamp", &s_isp_stamp, sizeof(s_isp_stamp)); PE_parse_boot_argn("lv_isp_motion", &s_isp_motion, sizeof(s_isp_motion)); /* (mk_ispmotio` |
| `lv_isp_platform` | `1388-lavender-isp-platform` | `setProperty(kIOUserClientClassKey, "AppleH10CamInUserClient"); PE_parse_boot_argn("lv_isp_platform", &s_isp_platform, sizeof(s_isp_platform)); if (s_isp_platfor` |
| `lv_isp_sensor` | `1385-lavender-isp-module` | `PE_parse_boot_argn("lv_isp_ch", &s_isp_ch, sizeof(s_isp_ch)); PE_parse_boot_argn("lv_isp_sensor", &s_isp_sensor, sizeof(s_isp_sensor)); AppleH10CamIn *svc = OST` |
| `lv_isp_stamp` | `1402-lavender-isp-frame-tables` | `PE_parse_boot_argn("lv_isp_log", &s_isp_log, sizeof(s_isp_log)); PE_parse_boot_argn("lv_isp_stamp", &s_isp_stamp, sizeof(s_isp_stamp)); PE_parse_boot_argn("lv_i` |
| `lv_isp_still_wait` | `1439-lavender-isp-still-request` | `(void)PE_parse_boot_argn("lv_isp_wait", &s_isp_wait, sizeof(s_isp_wait)); (void)PE_parse_boot_argn("lv_isp_still_wait", &s_isp_still_wait, sizeof(s_isp_still_wa` |
| `lv_isp_torch_ma` | `1389-lavender-isp-torch-ops` | `PE_parse_boot_argn("lv_isp_sensor", &s_isp_sensor, sizeof(s_isp_sensor)); PE_parse_boot_argn("lv_isp_torch_ma", &s_isp_torch_ma, sizeof(s_isp_torch_ma)); PE_par` |
| `lv_isp_wait` | `1418-lavender-isp-first-frame-wait` | `s_isp_waited = 0; (void)PE_parse_boot_argn("lv_isp_wait", &s_isp_wait, sizeof(s_isp_wait)); s_isp_run = 1;` |

## 5. Video (Venus/AVE/D5500), JPEG & M2Scaler (54)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_ave` | `1406-lavender-ave` | `uint32_t on = 1; PE_parse_boot_argn("lv_ave", &on, sizeof(on)); if (on == 0) {` |
| `lv_ave_chk` | `1420-lavender-ave-chroma-check` | `PE_parse_boot_argn("lv_ave_log", &s_ave_log, sizeof(s_ave_log)); PE_parse_boot_argn("lv_ave_chk", &s_ave_chk, sizeof(s_ave_chk)); /* lavender (mk_avesess.py) */` |
| `lv_ave_log` | `1406-lavender-ave` | `} PE_parse_boot_argn("lv_ave_log", &s_ave_log, sizeof(s_ave_log)); AppleAVE2Driver *svc = OSTypeAlloc(AppleAVE2Driver);` |
| `lv_d5_direct` | `1325-lavender-venus-d5500` | `{ PE_parse_boot_argn("lv_d5_direct", &s_d5_direct, sizeof(s_d5_direct)); PE_parse_boot_argn("lv_d5_log", &s_d5_log, sizeof(s_d5_log));` |
| `lv_d5_hevc` | `1325-lavender-venus-d5500` | `uint32_t hevc = 1; PE_parse_boot_argn("lv_d5_hevc", &hevc, sizeof(hevc)); setProperty(kIOUserClientClassKey, "AppleD5500UserClient");` |
| `lv_d5_log` | `1325-lavender-venus-d5500` | `PE_parse_boot_argn("lv_d5_direct", &s_d5_direct, sizeof(s_d5_direct)); PE_parse_boot_argn("lv_d5_log", &s_d5_log, sizeof(s_d5_log)); if (!s_iommu) {` |
| `lv_jpeg` | `1404-lavender-jpeg` | `uint32_t on = 1; PE_parse_boot_argn("lv_jpeg", &on, sizeof(on)); if (on == 0) {` |
| `lv_jpeg_log` | `1404-lavender-jpeg` | `} PE_parse_boot_argn("lv_jpeg_log", &s_jpeg_log, sizeof(s_jpeg_log)); s_jpeg_lock = IOLockAlloc();` |
| `lv_jpeg_par` | `1460-lavender-jpeg-par` | `/* (mk_jpegpar.py) the strip workers, a buffer each */ PE_parse_boot_argn("lv_jpeg_par", &s_jpar, sizeof(s_jpar)); PE_parse_boot_argn("lv_jpeg_swt", &s_jpar_wt,` |
| `lv_jpeg_pri` | `1460-lavender-jpeg-par` | `PE_parse_boot_argn("lv_jpeg_swt", &s_jpar_wt, sizeof(s_jpar_wt)); PE_parse_boot_argn("lv_jpeg_pri", &s_jpar_pri, sizeof(s_jpar_pri)); s_jpar_pri = s_jpar_pri < ` |
| `lv_jpeg_swt` | `1460-lavender-jpeg-par` | `PE_parse_boot_argn("lv_jpeg_par", &s_jpar, sizeof(s_jpar)); PE_parse_boot_argn("lv_jpeg_swt", &s_jpar_wt, sizeof(s_jpar_wt)); PE_parse_boot_argn("lv_jpeg_pri", ` |
| `lv_m2s` | `1403-lavender-m2-scaler` | `uint32_t on = 1; PE_parse_boot_argn("lv_m2s", &on, sizeof(on)); if (on == 0) {` |
| `lv_m2s_cw` | `1403-lavender-m2-scaler` | `PE_parse_boot_argn("lv_m2s_log", &s_m2s_log, sizeof(s_m2s_log)); PE_parse_boot_argn("lv_m2s_cw", &s_m2s_cw, sizeof(s_m2s_cw)); s_m2s_lock = IOLockAlloc();` |
| `lv_m2s_fast` | `1461-lavender-m2s-fast` | `fast = 1; PE_parse_boot_argn("lv_m2s_fast", &fast, sizeof(fast)); }` |
| `lv_m2s_log` | `1403-lavender-m2-scaler` | `} PE_parse_boot_argn("lv_m2s_log", &s_m2s_log, sizeof(s_m2s_log)); PE_parse_boot_argn("lv_m2s_cw", &s_m2s_cw, sizeof(s_m2s_cw));` |
| `lv_m2s_p3` | `1458-lavender-m2s-p420` | `p3 = 1; PE_parse_boot_argn("lv_m2s_p3", &p3, sizeof(p3)); }` |
| `lv_m2s_p420` | `1458-lavender-m2s-p420` | `uint32_t p420 = 1; PE_parse_boot_argn("lv_m2s_p420", &p420, sizeof(p420)); if (p420 != 0) {` |
| `lv_m2s_sbands` | `1472-lavender-m2sscale` | `PE_parse_boot_argn("lv_m2s_scale", &s_m2s_scale, sizeof(s_m2s_scale)); /* (mk_m2sscale.py) */ PE_parse_boot_argn("lv_m2s_sbands", &s_m2s_sbands, sizeof(s_m2s_sb` |
| `lv_m2s_scale` | `1472-lavender-m2sscale` | `PE_parse_boot_argn("lv_m2s_log", &s_m2s_log, sizeof(s_m2s_log)); PE_parse_boot_argn("lv_m2s_scale", &s_m2s_scale, sizeof(s_m2s_scale)); /* (mk_m2sscale.py) */ P` |
| `lv_m2s_shown` | `1474-lavender-m2sshown` | `PE_parse_boot_argn("lv_m2s_log", &s_m2s_log, sizeof(s_m2s_log)); PE_parse_boot_argn("lv_m2s_shown", &s_m2s_shown, sizeof(s_m2s_shown)); /* (mk_m2sshown.py) */ P` |
| `lv_m2s_swt` | `1472-lavender-m2sscale` | `PE_parse_boot_argn("lv_m2s_sbands", &s_m2s_sbands, sizeof(s_m2s_sbands)); PE_parse_boot_argn("lv_m2s_swt", &s_m2s_swt, sizeof(s_m2s_swt)); s_m2s_sbands = s_m2s_` |
| `lv_venc` | `1416-lavender-ave-venus-sessions` | `/* lavender (mk_avesess.py) */ PE_parse_boot_argn("lv_venc", &s_venc, sizeof(s_venc)); PE_parse_boot_argn("lv_venc_qp", &s_venc_qp, sizeof(s_venc_qp));` |
| `lv_venc_fit` | `1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_gop", &s_venc_gop, sizeof(s_venc_gop)); PE_parse_boot_argn("lv_venc_fit", &s_venc_fit, sizeof(s_venc_fit)); PE_parse_boot_argn("lv_v` |
| `lv_venc_gop` | `1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_rc", &s_venc_rc, sizeof(s_venc_rc)); PE_parse_boot_argn("lv_venc_gop", &s_venc_gop, sizeof(s_venc_gop)); PE_parse_boot_argn("lv_venc` |
| `lv_venc_hdr` | `1413-lavender-venus-encoder-sessions` | `PE_parse_boot_argn("lv_venc_qp", &s_ve_qp, sizeof(s_ve_qp)); PE_parse_boot_argn("lv_venc_hdr", &s_ve_hdr, sizeof(s_ve_hdr)); PE_parse_boot_argn("lv_venc_out", &` |
| `lv_venc_log` | `1413-lavender-venus-encoder-sessions → 1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_wait", &s_venc_wait, sizeof(s_venc_wait)); PE_parse_boot_argn("lv_venc_log", &s_venc_log, sizeof(s_venc_log)); AppleAVE2Driver *svc ` |
| `lv_venc_out` | `1413-lavender-venus-encoder-sessions` | `PE_parse_boot_argn("lv_venc_hdr", &s_ve_hdr, sizeof(s_ve_hdr)); PE_parse_boot_argn("lv_venc_out", &s_ve_out, sizeof(s_ve_out)); PE_parse_boot_argn("lv_venc_prop` |
| `lv_venc_propms` | `1413-lavender-venus-encoder-sessions` | `PE_parse_boot_argn("lv_venc_out", &s_ve_out, sizeof(s_ve_out)); PE_parse_boot_argn("lv_venc_propms", &s_ve_propms, sizeof(s_ve_propms)); PE_parse_boot_argn("lv_` |
| `lv_venc_qp` | `1413-lavender-venus-encoder-sessions → 1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc", &s_venc, sizeof(s_venc)); PE_parse_boot_argn("lv_venc_qp", &s_venc_qp, sizeof(s_venc_qp)); PE_parse_boot_argn("lv_venc_qs", &s_ven` |
| `lv_venc_qpmax` | `1467-lavender-venc-qp` | `(void)PE_parse_boot_argn("lv_venc_qpmin", &bmin, sizeof(bmin)); (void)PE_parse_boot_argn("lv_venc_qpmax", &bmax, sizeof(bmax)); qmin = bmin != 0 ? bmin : qmin;` |
| `lv_venc_qpmin` | `1467-lavender-venc-qp` | `uint32_t qmin = qp & 0xff, qmax = (qp >> 8) & 0xff, bmin = 0, bmax = 0; (void)PE_parse_boot_argn("lv_venc_qpmin", &bmin, sizeof(bmin)); (void)PE_parse_boot_argn` |
| `lv_venc_qs` | `1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_qp", &s_venc_qp, sizeof(s_venc_qp)); PE_parse_boot_argn("lv_venc_qs", &s_venc_qs, sizeof(s_venc_qs)); PE_parse_boot_argn("lv_venc_rc` |
| `lv_venc_rc` | `1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_qs", &s_venc_qs, sizeof(s_venc_qs)); PE_parse_boot_argn("lv_venc_rc", &s_venc_rc, sizeof(s_venc_rc)); PE_parse_boot_argn("lv_venc_go` |
| `lv_venc_test` | `1413-lavender-venus-encoder-sessions` | `s_ve_ready = true; PE_parse_boot_argn("lv_venc_test", &test, sizeof(test)); if (test != 0) {` |
| `lv_venc_wait` | `1416-lavender-ave-venus-sessions` | `PE_parse_boot_argn("lv_venc_fit", &s_venc_fit, sizeof(s_venc_fit)); PE_parse_boot_argn("lv_venc_wait", &s_venc_wait, sizeof(s_venc_wait)); PE_parse_boot_argn("l` |
| `lv_venus` | `1322-lavender-venus-stage1` | `uint32_t level = 0; PE_parse_boot_argn("lv_venus", &level, sizeof(level)); if (level == 0) {` |
| `lv_venus_codec` | `1323-lavender-venus-stage2` | `uint32_t codecs = 3; PE_parse_boot_argn("lv_venus_codec", &codecs, sizeof(codecs)); for (unsigned k = 0; k < 2; k++) {` |
| `lv_venus_cont` | `1323-lavender-venus-stage2` | `PE_parse_boot_argn("lv_venus_dyn", &dyn, sizeof(dyn)); PE_parse_boot_argn("lv_venus_cont", &cont, sizeof(cont)); s_cont = cont != 0;` |
| `lv_venus_dbg` | `1322-lavender-venus-stage1` | `uint32_t dbg = 0x3f; PE_parse_boot_argn("lv_venus_dbg", &dbg, sizeof(dbg)); const uint32_t sys_init[] = { 12, 0x10001, 1 }; /* arch OX */` |
| `lv_venus_dyn` | `1323-lavender-venus-stage2` | `uint32_t dyn = 1, cont = 1; PE_parse_boot_argn("lv_venus_dyn", &dyn, sizeof(dyn)); PE_parse_boot_argn("lv_venus_cont", &cont, sizeof(cont));` |
| `lv_venus_enc_px` | `1434-lavender-venus-encode-clock` | `read = true; PE_parse_boot_argn("lv_venus_enc_px", &lim, sizeof(lim)); }` |
| `lv_venus_enc_px2` | `1455-lavender-slomo-60` | `PE_parse_boot_argn("lv_venus_enc_px", &lim, sizeof(lim)); PE_parse_boot_argn("lv_venus_enc_px2", &lim2, sizeof(lim2)); }` |
| `lv_venus_fw` | `1322-lavender-venus-stage1` | `t0 = mach_absolute_time(); PE_parse_boot_argn("lv_venus_fw", &fw_pa, sizeof(fw_pa)); PE_parse_boot_argn("lv_venus_mem", &mem_pa, sizeof(mem_pa));` |
| `lv_venus_hwctl` | `1322-lavender-venus-stage1` | `uint32_t hwctl = 1; PE_parse_boot_argn("lv_venus_hwctl", &hwctl, sizeof(hwctl)); if (hwctl) {` |
| `lv_venus_iommu` | `1324-lavender-venus-iommu` | `uint32_t iommu = 0; PE_parse_boot_argn("lv_venus_iommu", &iommu, sizeof(iommu)); s_cbp = cbp;` |
| `lv_venus_irq` | `1328-lavender-venus-irq` | `s_irq_id = 319; /* lavender (mk_venusirq.py): SPI 287 of the vidc node */ PE_parse_boot_argn("lv_venus_irq", &s_irq_id, sizeof(s_irq_id)); PE_parse_boot_argn("l` |
| `lv_venus_irq_ms` | `1328-lavender-venus-irq` | `PE_parse_boot_argn("lv_venus_irq", &s_irq_id, sizeof(s_irq_id)); PE_parse_boot_argn("lv_venus_irq_ms", &s_irq_ms, sizeof(s_irq_ms)); if (s_irq_ms < 1) {` |
| `lv_venus_mem` | `1322-lavender-venus-stage1` | `PE_parse_boot_argn("lv_venus_fw", &fw_pa, sizeof(fw_pa)); PE_parse_boot_argn("lv_venus_mem", &mem_pa, sizeof(mem_pa)); mmcc = (volatile uint8_t *)ml_io_map(MMCC` |
| `lv_venus_nsid` | `1322-lavender-venus-stage1` | `uint32_t nsid = 18; PE_parse_boot_argn("lv_venus_nsid", &nsid, sizeof(nsid)); unsigned done = 0, want = mode == 2 ? 1 : MIN(nsid, (uint32_t)(sizeof(venus_sids) ` |
| `lv_venus_rcg` | `1322-lavender-venus-stage1 → 1434-lavender-venus-encode-clock` | `PE_parse_boot_argn("lv_venus_rcg", &s_rcg_lo, sizeof(s_rcg_lo)); PE_parse_boot_argn("lv_venus_rcg_hi", &s_rcg_hi, sizeof(s_rcg_hi));` |
| `lv_venus_rcg_hi` | `1434-lavender-venus-encode-clock` | `PE_parse_boot_argn("lv_venus_rcg", &s_rcg_lo, sizeof(s_rcg_lo)); PE_parse_boot_argn("lv_venus_rcg_hi", &s_rcg_hi, sizeof(s_rcg_hi)); s_rcg_now = 0;` |
| `lv_venus_rcg_top` | `1455-lavender-slomo-60` | `PE_parse_boot_argn("lv_venus_rcg_hi", &s_rcg_hi, sizeof(s_rcg_hi)); PE_parse_boot_argn("lv_venus_rcg_top", &s_rcg_top, sizeof(s_rcg_top)); /* (mk_venustop.py) *` |
| `lv_venus_reconf` | `1331-lavender-venus-reconf` | `PE_parse_boot_argn("lv_d5_log", &s_d5_log, sizeof(s_d5_log)); PE_parse_boot_argn("lv_venus_reconf", &s_d5_reconf, sizeof(s_d5_reconf)); s_irq_id = 319; /* laven` |
| `lv_venus_ucalign` | `1322-lavender-venus-stage1` | `uint64_t align = 0x100000, pa = 0; PE_parse_boot_argn("lv_venus_ucalign", &align, sizeof(align)); uint8_t *va = (uint8_t *)topaz_pool_alloc(UC_SIZE + align, &pa` |

## 6. Ekran (Framebuffer/MDP), Backlight & Uyku (36)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_bl_gamma` | `1358-lavender-bl-curve` | `uint32_t gamma = 30; (void)PE_parse_boot_argn("lv_bl_gamma", &gamma, sizeof(gamma)); const uint16_t *curve = curves[gamma <= 22 ? 0 : gamma <= 26 ? 1 : 2];` |
| `lv_blank_keep` | `1367-lavender-blank-keep` | `keep = 1; PE_parse_boot_argn("lv_blank_keep", &keep, sizeof(keep)); }` |
| `lv_bllog` | `1320-lavender-brightness-log` | `cap = 24; PE_parse_boot_argn("lv_bllog", &cap, sizeof(cap)); }` |
| `lv_bootlogo` | `1319-lavender-boot-logo` | `lv_logo_ms = 6000; PE_parse_boot_argn("lv_bootlogo", &lv_logo_ms, sizeof(lv_logo_ms)); PE_parse_boot_argn("lv_bootlogo_max", &lv_logo_max, sizeof(lv_logo_max));` |
| `lv_bootlogo_lock` | `1326-lavender-logo-lock-screen` | `PE_parse_boot_argn("lv_bootlogo_off", &lv_logo_offkeep, sizeof(lv_logo_offkeep)); PE_parse_boot_argn("lv_bootlogo_lock", &lv_lock_ms, sizeof(lv_lock_ms)); PE_pa` |
| `lv_bootlogo_max` | `1319-lavender-boot-logo` | `PE_parse_boot_argn("lv_bootlogo", &lv_logo_ms, sizeof(lv_logo_ms)); PE_parse_boot_argn("lv_bootlogo_max", &lv_logo_max, sizeof(lv_logo_max)); PE_parse_boot_argn` |
| `lv_bootlogo_off` | `1321-lavender-boot-logo-display-off` | `PE_parse_boot_argn("lv_bootlogo_max", &lv_logo_max, sizeof(lv_logo_max)); PE_parse_boot_argn("lv_bootlogo_off", &lv_logo_offkeep, sizeof(lv_logo_offkeep)); PE_p` |
| `lv_bootlogo_period` | `1339-lavender-logo-wake` | `PE_parse_boot_argn("lv_bootlogo_wake", &lv_rewake_ms, sizeof(lv_rewake_ms)); PE_parse_boot_argn("lv_bootlogo_period", &lv_rewake_period, sizeof(lv_rewake_period` |
| `lv_bootlogo_wake` | `1339-lavender-logo-wake` | `PE_parse_boot_argn("lv_bootlogo_lock", &lv_lock_ms, sizeof(lv_lock_ms)); PE_parse_boot_argn("lv_bootlogo_wake", &lv_rewake_ms, sizeof(lv_rewake_ms)); PE_parse_b` |
| `lv_fb_cachedread` | `1401-lavender-framebuffer-420-layers` | `cachedRead = 1; PE_parse_boot_argn("lv_fb_cachedread", &cachedRead, sizeof(cachedRead)); }` |
| `lv_fb_keeplayers` | `1401-lavender-framebuffer-420-layers` | `keepLayers = 1; PE_parse_boot_argn("lv_fb_keeplayers", &keepLayers, sizeof(keepLayers)); }` |
| `lv_fb_planealign` | `1303-lavender-fb-planealign` | `uint32_t planealign = 64; /* lavender (mk_fbalign.py): a dictionary, as VideoToolbox reads it */ (void)PE_parse_boot_argn("lv_fb_planealign", &planealign, sizeo` |
| `lv_fb_uicache` | `1401-lavender-framebuffer-420-layers` | `uiCache = 1; PE_parse_boot_argn("lv_fb_uicache", &uiCache, sizeof(uiCache)); }` |
| `lv_logo_blpre` | `1372-lavender-logo-backlight-pre` | `lv_blpre_ms = 400; PE_parse_boot_argn("lv_logo_blpre", &lv_blpre_ms, sizeof(lv_blpre_ms)); }` |
| `lv_logo_blramp` | `1371-lavender-logo-backlight-ramp` | `ramp_ms = 400; PE_parse_boot_argn("lv_logo_blramp", &ramp_ms, sizeof(ramp_ms)); }` |
| `lv_logo_blwait` | `1357-lavender-logo-settle` | `PE_parse_boot_argn("lv_logo_settle", &lv_logo_settle, sizeof(lv_logo_settle)); PE_parse_boot_argn("lv_logo_blwait", &lv_logo_blwait, sizeof(lv_logo_blwait)); }` |
| `lv_logo_settle` | `1357-lavender-logo-settle` | `lv_logo_settle = 300; PE_parse_boot_argn("lv_logo_settle", &lv_logo_settle, sizeof(lv_logo_settle)); PE_parse_boot_argn("lv_logo_blwait", &lv_logo_blwait, sizeo` |
| `lv_panel_sleep` | `1267-lavender-panel-sleep` | `fPanelSleep = 0; (void)PE_parse_boot_argn("lv_panel_sleep", &fPanelSleep, sizeof(fPanelSleep)); if ((fPanelSleep & 1) != 0) {` |
| `lv_shot_freeze` | `1156-lavender-shot-freeze` | `freeze = 1; PE_parse_boot_argn("lv_shot_freeze", &freeze, sizeof(freeze)); }` |
| `lv_sleep` | `1042-lavender-wled-backlight` | `int lvsleep = 0; (void)PE_parse_boot_argn("lv_sleep", &lvsleep, sizeof(lvsleep)); /* lavender: 1 = really off */ if (off && !lvsleep && PE_parse_boot_argn("swee` |
| `lv_wakefresh` | `1310-lavender-wake-fresh-frame` | `lv_wakefresh = 1; PE_parse_boot_argn("lv_wakefresh", &lv_wakefresh, sizeof(lv_wakefresh)); PE_parse_boot_argn("lv_wakefresh_ms", &lv_wakefresh_ms, sizeof(lv_wak` |
| `lv_wakefresh_ms` | `1310-lavender-wake-fresh-frame` | `PE_parse_boot_argn("lv_wakefresh", &lv_wakefresh, sizeof(lv_wakefresh)); PE_parse_boot_argn("lv_wakefresh_ms", &lv_wakefresh_ms, sizeof(lv_wakefresh_ms)); PE_pa` |
| `lv_wakegrid` | `1319-lavender-boot-logo` | `PE_parse_boot_argn("lv_bootlogo_max", &lv_logo_max, sizeof(lv_logo_max)); PE_parse_boot_argn("lv_wakegrid", &lv_wakegrid, sizeof(lv_wakegrid)); }` |
| `lv_wakelog` | `1310-lavender-wake-fresh-frame` | `PE_parse_boot_argn("lv_wakefresh_ms", &lv_wakefresh_ms, sizeof(lv_wakefresh_ms)); PE_parse_boot_argn("lv_wakelog", &lv_wakelog, sizeof(lv_wakelog)); }` |
| `lv_wled_pfm` | `1368-lavender-wled-auto-pfm` | `uint8_t pfm = 0; (void)PE_parse_boot_argn("lv_wled_pfm", &thr, sizeof(thr)); int pr = lv_pmic_byte(0, LV_WLED_CTRL + 0x5c, &pfm);` |
| `lv_wledlog_ms` | `1327-lavender-sleep-ramp` | `gap_ms = 250; PE_parse_boot_argn("lv_wledlog_ms", &gap_ms, sizeof(gap_ms)); }` |
| `sweetfb_fit` | `1004-lavender-fit` | `fit = 1; /* lavender: the canvas is scaled to the whole panel (sweetfb_fit) */ PE_parse_boot_argn("sweetfb_fit", &fit, sizeof(fit)); }` |
| `sweetfb_latch_sleep` | `1143-lavender-latch-sleep` | `latch_sleep = 1; PE_parse_boot_argn("sweetfb_latch_sleep", &latch_sleep, sizeof(latch_sleep)); }` |
| `sweetfb_lock` | `1173-lavender-vlock-60hz` | `uint32_t lock = 1; /* lavender (mk_vlock60.py): on by default, sweetfb_lock=0 off */ (void)PE_parse_boot_argn("sweetfb_lock", &lock, sizeof(lock)); fVLock = loc` |
| `sweetfb_lock_min_us` | `1173-lavender-vlock-60hz` | `min_read = 1; PE_parse_boot_argn("sweetfb_lock_min_us", &min_arg, sizeof(min_arg)); }` |
| `sweetfb_lock_us` | `1034-lavender-lock-offset` | `lock_us = 300; PE_parse_boot_argn("sweetfb_lock_us", &lock_us, sizeof(lock_us)); if (lock_us == 0 \|\| lock_us > 12000) {` |
| `sweetfb_mdp` | `1020-lavender-mdp-direct` | `uint32_t mdp = 1; PE_parse_boot_argn("sweetfb_mdp", &mdp, sizeof(mdp)); if (mdp) {` |
| `sweetfb_qseed` | `1021-lavender-qseed3-fit` | `qseed = 1; PE_parse_boot_argn("sweetfb_qseed", &qseed, sizeof(qseed)); }` |
| `sweetfb_show` | `1167-lavender-scanout-surface` | `show = 1; PE_parse_boot_argn("sweetfb_show", &show, sizeof(show)); }` |
| `sweetfb_stayon` | `1042-lavender-wled-backlight` | `(void)PE_parse_boot_argn("lv_sleep", &lvsleep, sizeof(lvsleep)); /* lavender: 1 = really off */ if (off && !lvsleep && PE_parse_boot_argn("sweetfb_stayon", &sta` |
| `sweetfb_vhz` | `1028-lavender-vsync-hz` | `uint32_t v = 60; PE_parse_boot_argn("sweetfb_vhz", &v, sizeof(v)); vhz = (v >= 30 && v <= 240) ? v : 60;` |

## 7. Dokunmatik & Titreşim (Haptics) (16)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `lv_hap_cfg` | `1223-lavender-haptics` | `PE_parse_boot_argn("lv_hap_test", &test, sizeof(test)); PE_parse_boot_argn("lv_hap_cfg", &cfg, sizeof(cfg)); if (!hap_on) {` |
| `lv_hap_hold_ms` | `1223-lavender-haptics` | `PE_parse_boot_argn("lv_hap_level", &hap_level, sizeof(hap_level)); PE_parse_boot_argn("lv_hap_hold_ms", &hap_hold_ms, sizeof(hap_hold_ms)); PE_parse_boot_argn("` |
| `lv_hap_level` | `1223-lavender-haptics` | `PE_parse_boot_argn("lv_haptics", &hap_on, sizeof(hap_on)); PE_parse_boot_argn("lv_hap_level", &hap_level, sizeof(hap_level)); PE_parse_boot_argn("lv_hap_hold_ms` |
| `lv_hap_test` | `1223-lavender-haptics` | `PE_parse_boot_argn("lv_hap_hold_ms", &hap_hold_ms, sizeof(hap_hold_ms)); PE_parse_boot_argn("lv_hap_test", &test, sizeof(test)); PE_parse_boot_argn("lv_hap_cfg"` |
| `lv_haptics` | `1223-lavender-haptics` | `uint32_t test = 0, cfg = 0; PE_parse_boot_argn("lv_haptics", &hap_on, sizeof(hap_on)); PE_parse_boot_argn("lv_hap_level", &hap_level, sizeof(hap_level));` |
| `lv_swipe_ms` | `1151-lavender-swipe-8ms` | `step_ms = 8; PE_parse_boot_argn("lv_swipe_ms", &step_ms, sizeof(step_ms)); if (step_ms < 4 \|\| step_ms > 33) {` |
| `sweettouch` | `1003-lavender-touch` | ` PE_parse_boot_argn("sweettouch", &enabled, sizeof(enabled)); if (!enabled \|\| started) {` |
| `sweettouch_down_max` | `1150-lavender-touch-pace` | `PE_parse_boot_argn("sweettouch_down_ms", &down_ms, sizeof(down_ms)); PE_parse_boot_argn("sweettouch_down_max", &down_max, sizeof(down_max)); if (down_ms == 0 \|` |
| `sweettouch_down_ms` | `1150-lavender-touch-pace` | `uint64_t session_start = 0; PE_parse_boot_argn("sweettouch_down_ms", &down_ms, sizeof(down_ms)); PE_parse_boot_argn("sweettouch_down_max", &down_max, sizeof(dow` |
| `sweettouch_edge` | `1145-lavender-touch-edge` | `unsigned quiet = 0, edges = 0; PE_parse_boot_argn("sweettouch_edge", &edge, sizeof(edge)); if (edge) {` |
| `sweettouch_half_us` | `1154-lavender-touch-short` | `} PE_parse_boot_argn("sweettouch_half_us", &lv_half_us, sizeof(lv_half_us)); if (lv_half_us == 0 \|\| lv_half_us > 10) {` |
| `sweettouch_idle_ms` | `1262-lavender-touch-irq` | `PE_parse_boot_argn("sweettouch_irq", &irq_id, sizeof(irq_id)); PE_parse_boot_argn("sweettouch_idle_ms", &idle_ms, sizeof(idle_ms)); if (idle_ms < 12) {` |
| `sweettouch_irq` | `1262-lavender-touch-irq` | `uint32_t irq_id = 240, idle_ms = 1000; PE_parse_boot_argn("sweettouch_irq", &irq_id, sizeof(irq_id)); PE_parse_boot_argn("sweettouch_idle_ms", &idle_ms, sizeof(` |
| `sweettouch_len` | `1154-lavender-touch-short` | `uint32_t lv_report_len = 32; PE_parse_boot_argn("sweettouch_len", &lv_report_len, sizeof(lv_report_len)); if (lv_report_len < 8 \|\| lv_report_len > NVT_REPORT_` |
| `sweettouch_trace` | `1152-lavender-touch-trace` | `uint64_t trace_last = 0; PE_parse_boot_argn("sweettouch_trace", &trace, sizeof(trace)); if (down_ms == 0 \|\| down_ms > 8) {` |
| `sweettouchdiag` | `1004-lavender-fit` | `lt.diag = 40; PE_parse_boot_argn("sweettouchdiag", &lt.diag, sizeof(lt.diag)); if (!enabled \|\| started) {` |

## 8. Ses, Hoparlör (TAS2557), Mikrofon & Jak (29)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `audio` | `1116-lavender-audio-census` | `thread_t t; if (started \|\| !PE_parse_boot_argn("audio", &on, sizeof(on)) \|\| on == 0) { return;` |
| `audio_freq` | `1129-lavender-audio-tunables` | `(void)PE_parse_boot_argn("audio_level", &level, sizeof(level)); (void)PE_parse_boot_argn("audio_freq", &freq, sizeof(freq)); level = level > 30000 ? 30000 : lev` |
| `audio_ios` | `1134-lavender-ioaudio2` | `uint32_t ios = 0; if (PE_parse_boot_argn("audio_ios", &ios, sizeof(ios)) && ios != 0) { lv_ioaudio2_publish(); /* A9 (mk_audio16.py) */` |
| `audio_level` | `1129-lavender-audio-tunables` | `uint32_t level = 8192, freq = 1000; (void)PE_parse_boot_argn("audio_level", &level, sizeof(level)); (void)PE_parse_boot_argn("audio_freq", &freq, sizeof(freq));` |
| `audio_secs` | `1128-lavender-audio-secs` | `uint32_t secs = 3; (void)PE_parse_boot_argn("audio_secs", &secs, sizeof(secs)); secs = secs == 0 ? 3 : (secs > 30 ? 30 : secs);` |
| `audio_spmi` | `1117-lavender-audio-no-spmi` | `uint32_t spmi = 0; PE_parse_boot_argn("audio_spmi", &spmi, sizeof(spmi)); for (unsigned base = 0xF000; spmi != 0 && base <= 0xF100; base += 0x100) {` |
| `audio_step` | `1124-lavender-audio-a4a → 1281-lavender-audio-idle` | `(a4a_done = true, PE_parse_boot_argn("audio_step", &step, sizeof(step))) && step >= 1) { a4a_done = true;` |
| `audio_vol` | `1135-lavender-audio-vol` | `uint32_t v = 0; (void)PE_parse_boot_argn("audio_vol", &v, sizeof(v)); snd_vol = v > 100 ? 100 : (int32_t)v;` |
| `bt_rearm` | `1239-lavender-bt-rx-arm` | `bt_rx_trace = bt_debug >= 2; PE_parse_boot_argn("bt_rearm", &bt_rearm, sizeof(bt_rearm)); bt_ready = true;` |
| `lv_audio_idle_ms` | `1281-lavender-audio-idle` | `idle_ms = 100; (void)PE_parse_boot_argn("lv_audio_idle_ms", &idle_ms, sizeof(idle_ms)); idle_ms = idle_ms < 2 ? 2 : idle_ms > 1000 ? 1000 : idle_ms;` |
| `lv_audio_irq` | `1341-lavender-idle-irq` | `uint32_t want = 1; /* lavender: mk_idleirq.py */ (void)PE_parse_boot_argn("lv_audio_irq", &want, sizeof(want)); aud_irq_on = want != 0 && lv_spin_set(AUD_GLINK_` |
| `lv_cdc_vol` | `1279-lavender-codec-play` | `uint32_t vol = 0, gain = 0; (void)PE_parse_boot_argn("lv_cdc_vol", &vol, sizeof(vol)); (void)PE_parse_boot_argn("lv_ear_gain", &gain, sizeof(gain));` |
| `lv_codec` | `1275-lavender-codec-input` | `uint32_t codec = 1; (void)PE_parse_boot_argn("lv_codec", &codec, sizeof(codec)); if (res != NULL && codec) {` |
| `lv_codec_out` | `1278-lavender-codec-output` | `uint32_t out = 0; (void)PE_parse_boot_argn("lv_codec_out", &out, sizeof(out)); (void)PE_parse_boot_argn("lv_jack_fake", &a2_jack, sizeof(a2_jack));` |
| `lv_ear` | `1276-lavender-earpiece → 1281-lavender-audio-idle` | `(ear_done = true, PE_parse_boot_argn("lv_ear", &lv_ear, sizeof(lv_ear))) && lv_ear != 0) { ear_done = true;` |
| `lv_ear_gain` | `1276-lavender-earpiece → 1279-lavender-codec-play` | `(void)PE_parse_boot_argn("lv_cdc_vol", &vol, sizeof(vol)); (void)PE_parse_boot_argn("lv_ear_gain", &gain, sizeof(gain)); a4_port = 0x102E; /* INT0_MI2S_RX, mono` |
| `lv_ear_vol` | `1276-lavender-earpiece` | `(void)PE_parse_boot_argn("lv_ear_gain", &gain, sizeof(gain)); (void)PE_parse_boot_argn("lv_ear_vol", &vol, sizeof(vol)); static const uint8_t gbits[4] = { 0x06,` |
| `lv_hph` | `1277-lavender-jack` | `uint32_t hph = 0; (void)PE_parse_boot_argn("lv_hph", &hph, sizeof(hph)); if (hph != 0 && (!jk_tone_done \|\| hph == 2) && apr_core_state == 1) {` |
| `lv_hph_vol` | `1277-lavender-jack` | `uint32_t vol = (uint32_t)-10; (void)PE_parse_boot_argn("lv_hph_vol", &vol, sizeof(vol)); LOG("LVHPH: codec on (mic_start)");` |
| `lv_jack` | `1277-lavender-jack` | `started = true; (void)PE_parse_boot_argn("lv_jack", &on, sizeof(on)); if (on == 0) {` |
| `lv_jack_fake` | `1278-lavender-codec-output` | `(void)PE_parse_boot_argn("lv_codec_out", &out, sizeof(out)); (void)PE_parse_boot_argn("lv_jack_fake", &a2_jack, sizeof(a2_jack)); bool m = a2publish(res, true, ` |
| `lv_jack_sim` | `1280-lavender-jack-hal` | `sim = 0; (void)PE_parse_boot_argn("lv_jack_sim", &sim, sizeof(sim)); sim_next = 90000;` |
| `lv_lpass_wait` | `1342-lavender-lpass-clk` | `max_ms = 500; (void)PE_parse_boot_argn("lv_lpass_wait", &max_ms, sizeof(max_ms)); }` |
| `lv_mic` | `1274-lavender-mic-capture → 1281-lavender-audio-idle` | `(mic_done = true, PE_parse_boot_argn("lv_mic", &lv_mic, sizeof(lv_mic))) && lv_mic != 0) { mic_done = true;` |
| `lv_mic_ch` | `1274-lavender-mic-capture` | `(void)PE_parse_boot_argn("lv_mic_gain", &mic_gain, sizeof(mic_gain)); if (PE_parse_boot_argn("lv_mic_ch", &mic_ch, sizeof(mic_ch))) { mic_ch_forced = true;` |
| `lv_mic_gain` | `1274-lavender-mic-capture` | `uint32_t st; (void)PE_parse_boot_argn("lv_mic_gain", &mic_gain, sizeof(mic_gain)); if (PE_parse_boot_argn("lv_mic_ch", &mic_ch, sizeof(mic_ch))) {` |
| `lv_mic_sd` | `1274-lavender-mic-capture` | `} (void)PE_parse_boot_argn("lv_mic_sd", &mic_sd, sizeof(mic_sd)); (void)PE_parse_boot_argn("lv_mic_stereo", &mic_stereo, sizeof(mic_stereo));` |
| `lv_mic_stereo` | `1274-lavender-mic-capture` | `(void)PE_parse_boot_argn("lv_mic_sd", &mic_sd, sizeof(mic_sd)); (void)PE_parse_boot_argn("lv_mic_stereo", &mic_stereo, sizeof(mic_stereo)); mic_gain &= 0xF;` |
| `tas_reg` | `1500-tulip-tas2557` | `char alt[256]; if (PE_parse_boot_argn("tas_reg", alt, sizeof(alt))) { const char *p = alt;` |

## 9. Modem, Wi-Fi, Bluetooth & Konum (GPS/PDS) (46)

| Boot-arg | Yama(lar) | Kod Bağlamı / Varsayılan |
|---|---|---|
| `abp` | `1057-lavender-abp-observe → 1062-lavender-bbfw-folder` | ` if (!PE_parse_boot_argn("abp", &abp, sizeof(abp)) \|\| abp == 0) { return;` |
| `abp_chip` | `1063-lavender-abp-boot-stages` | `(void)PE_parse_boot_argn("abp_ifs", &lv_abp_ifs, sizeof(lv_abp_ifs)); (void)PE_parse_boot_argn("abp_chip", &lv_abp_chip, sizeof(lv_abp_chip)); (void)PE_parse_bo` |
| `abp_fused` | `1065-lavender-abp-boot-answers` | `(void)PE_parse_boot_argn("abp_hold", &lv_abp_hold, sizeof(lv_abp_hold)); (void)PE_parse_boot_argn("abp_fused", &lv_abp_fused, sizeof(lv_abp_fused)); lv_abp_lock` |
| `abp_hold` | `1063-lavender-abp-boot-stages` | `(void)PE_parse_boot_argn("abp_serial", &lv_abp_serial, sizeof(lv_abp_serial)); (void)PE_parse_boot_argn("abp_hold", &lv_abp_hold, sizeof(lv_abp_hold)); lv_abp_l` |
| `abp_ifs` | `1057-lavender-abp-observe → 1063-lavender-abp-boot-stages` | `(void)PE_parse_boot_argn("abp_ifs", &lv_abp_ifs, sizeof(lv_abp_ifs)); (void)PE_parse_boot_argn("abp_chip", &lv_abp_chip, sizeof(lv_abp_chip));` |
| `abp_images` | `1069-lavender-abp-sahara-complete` | `(void)PE_parse_boot_argn("abp_imgcode", &lv_abp_imgcode, sizeof(lv_abp_imgcode)); (void)PE_parse_boot_argn("abp_images", &lv_abp_images, sizeof(lv_abp_images));` |
| `abp_imgcode` | `1066-lavender-abp-image-size` | `(void)PE_parse_boot_argn("abp_fused", &lv_abp_fused, sizeof(lv_abp_fused)); (void)PE_parse_boot_argn("abp_imgcode", &lv_abp_imgcode, sizeof(lv_abp_imgcode)); lv` |
| `abp_log` | `1138-lavender-cleanup-wifi-logs` | `verbose = PE_parse_boot_argn("abp", &abp, sizeof(abp)) && abp != 0; calllog = PE_parse_boot_argn("abp_log", &cl, sizeof(cl)) && cl != 0; }` |
| `abp_serial` | `1063-lavender-abp-boot-stages` | `(void)PE_parse_boot_argn("abp_chip", &lv_abp_chip, sizeof(lv_abp_chip)); (void)PE_parse_boot_argn("abp_serial", &lv_abp_serial, sizeof(lv_abp_serial)); (void)PE` |
| `abp_stage` | `1057-lavender-abp-observe` | `} (void)PE_parse_boot_argn("abp_stage", &stage, sizeof(stage)); setProperty("bootstage", stage, 32);` |
| `bt` | `1085-lavender-bt-b1` | `thread_t t; if (started \|\| !PE_parse_boot_argn("bt", &on, sizeof(on)) \|\| on == 0) { return;` |
| `bt_debug` | `1114-lavender-bt-cleanup` | `} PE_parse_boot_argn("bt_debug", &bt_debug, sizeof(bt_debug)); bt_ready = true;` |
| `lv_bsp` | `1199-lavender-bsp` | `lv_bsp = 0; PE_parse_boot_argn("lv_bsp", &lv_bsp, sizeof(lv_bsp)); PE_parse_boot_argn("lv_bsp_status", &lv_bsp_status, sizeof(lv_bsp_status));` |
| `lv_bsp_bb` | `1199-lavender-bsp` | `PE_parse_boot_argn("lv_bsp_status", &lv_bsp_status, sizeof(lv_bsp_status)); PE_parse_boot_argn("lv_bsp_bb", &lv_bsp_bb, sizeof(lv_bsp_bb)); PE_parse_boot_argn("` |
| `lv_bsp_log` | `1199-lavender-bsp` | `PE_parse_boot_argn("lv_bsp_bb", &lv_bsp_bb, sizeof(lv_bsp_bb)); PE_parse_boot_argn("lv_bsp_log", &lv_bsp_log, sizeof(lv_bsp_log)); }` |
| `lv_bsp_status` | `1199-lavender-bsp` | `PE_parse_boot_argn("lv_bsp", &lv_bsp, sizeof(lv_bsp)); PE_parse_boot_argn("lv_bsp_status", &lv_bsp_status, sizeof(lv_bsp_status)); PE_parse_boot_argn("lv_bsp_bb` |
| `lv_bt_idle_ms` | `1282-lavender-bt-idle` | `bt_rx_trace = bt_debug >= 2; (void)PE_parse_boot_argn("lv_bt_idle_ms", &bt_idle_ms, sizeof(bt_idle_ms)); bt_idle_ms = bt_idle_ms < 1 ? 1 : bt_idle_ms > 100 ? 10` |
| `lv_bt_speed` | `1222-lavender-bt-fast` | `LOG("version: product %#x patch %#x rom %#x soc %#x -> crbtfw%02x / crnv%02x", product, patch, rom, soc, romv, romv); PE_parse_boot_argn("lv_bt_speed", &bt_spee` |
| `lv_loc_delay` | `1294-lavender-loc-probe` | `PE_parse_boot_argn("lv_loc_probe", &secs, sizeof(secs)); PE_parse_boot_argn("lv_loc_delay", &delay, sizeof(delay)); secs = secs == 2 ? 3 : secs;` |
| `lv_loc_probe` | `1294-lavender-loc-probe` | `secs = 0; PE_parse_boot_argn("lv_loc_probe", &secs, sizeof(secs)); PE_parse_boot_argn("lv_loc_delay", &delay, sizeof(delay));` |
| `lv_pds` | `1293-lavender-pds-emu` | `lv_pds = 0; PE_parse_boot_argn("lv_pds", &lv_pds, sizeof(lv_pds)); PE_parse_boot_argn("lv_pds_log", &lv_pds_log, sizeof(lv_pds_log));` |
| `lv_pds_err` | `1293-lavender-pds-emu` | `PE_parse_boot_argn("lv_pds_log", &lv_pds_log, sizeof(lv_pds_log)); PE_parse_boot_argn("lv_pds_err", &lv_pds_err, sizeof(lv_pds_err)); PE_parse_boot_argn("lv_pds` |
| `lv_pds_errmsg` | `1293-lavender-pds-emu` | `PE_parse_boot_argn("lv_pds_err", &lv_pds_err, sizeof(lv_pds_err)); PE_parse_boot_argn("lv_pds_errmsg", &lv_pds_errmsg, sizeof(lv_pds_errmsg)); }` |
| `lv_pds_fix` | `1295-lavender-pds-loc` | `pdsloc_sendfix = 1; PE_parse_boot_argn("lv_pds_fix", &pdsloc_sendfix, sizeof(pdsloc_sendfix)); }` |
| `lv_pds_log` | `1293-lavender-pds-emu` | `PE_parse_boot_argn("lv_pds", &lv_pds, sizeof(lv_pds)); PE_parse_boot_argn("lv_pds_log", &lv_pds_log, sizeof(lv_pds_log)); PE_parse_boot_argn("lv_pds_err", &lv_p` |
| `lv_wlan_ajrssi` | `1309-lavender-wlan-rssi-bounds` | `uint32_t aj = 80; (void)PE_parse_boot_argn("lv_wlan_ajrssi", &aj, sizeof(aj)); struct {` |
| `lv_wlan_busy` | `1297-lavender-wlan-stat` | `uint32_t wlan_busy = 1; /* lavender (mk_wlanstat.py): Wi-Fi frames count as activity */ (void)PE_parse_boot_argn("lv_wlan_busy", &wlan_busy, sizeof(wlan_busy));` |
| `lv_wlan_bw` | `1361-lavender-wlan-ht40` | `bw = 0; (void)PE_parse_boot_argn("lv_wlan_bw", &bw, sizeof(bw)); }` |
| `lv_wlan_ceidle` | `1338-lavender-wlan-ce-idle` | `m = 7; (void)PE_parse_boot_argn("lv_wlan_ceidle", &m, sizeof(m)); }` |
| `lv_wlan_deauth_test` | `1334-lavender-wlan-keepalive` | `test_s = 0; (void)PE_parse_boot_argn("lv_wlan_deauth_test", &test_s, sizeof(test_s)); }` |
| `lv_wlan_ht` | `1300-lavender-wlan-ht` | `mode = 1; (void)PE_parse_boot_argn("lv_wlan_ht", &mode, sizeof(mode)); }` |
| `lv_wlan_idlepdev` | `1272-lavender-wlan-idle-pdev` | `uint32_t on = 1; (void)PE_parse_boot_argn("lv_wlan_idlepdev", &on, sizeof(on)); if (on != 0) {` |
| `lv_wlan_keepalive` | `1334-lavender-wlan-keepalive` | `uint32_t secs = 30; (void)PE_parse_boot_argn("lv_wlan_keepalive", &secs, sizeof(secs)); if (secs == 0) {` |
| `lv_wlan_lqm` | `1302-lavender-wlan-lqm` | `lqm_mode = 1; (void)PE_parse_boot_argn("lv_wlan_lqm", &lqm_mode, sizeof(lqm_mode)); (void)PE_parse_boot_argn("lv_wlan_lqm_ms", &lqm_forced_ms, sizeof(lqm_forced` |
| `lv_wlan_lqm_ms` | `1302-lavender-wlan-lqm` | `(void)PE_parse_boot_argn("lv_wlan_lqm", &lqm_mode, sizeof(lqm_mode)); (void)PE_parse_boot_argn("lv_wlan_lqm_ms", &lqm_forced_ms, sizeof(lqm_forced_ms)); }` |
| `lv_wlan_noise` | `1297-lavender-wlan-stat → 1302-lavender-wlan-lqm` | `} (void)PE_parse_boot_argn("lv_wlan_noise", &noise, sizeof(noise)); (void)PE_parse_boot_argn("lv_wlan_rate", &rate, sizeof(rate));` |
| `lv_wlan_nomission` | `1288-lavender-wlan-nomission` | `uint32_t nm = 1; (void)PE_parse_boot_argn("lv_wlan_nomission", &nm, sizeof(nm)); if (nm != 0 && !wifi_enabled()) {` |
| `lv_wlan_off` | `1370-lavender-wlan-power-off` | ` PE_parse_boot_argn("lv_wlan_off", &v, sizeof(v)); leave = v != 0;` |
| `lv_wlan_ps` | `1268-lavender-wlan-power-save` | `ps = 1; (void)PE_parse_boot_argn("lv_wlan_ps", &ps, sizeof(ps)); }` |
| `lv_wlan_rate` | `1297-lavender-wlan-stat → 1302-lavender-wlan-lqm` | `(void)PE_parse_boot_argn("lv_wlan_noise", &noise, sizeof(noise)); (void)PE_parse_boot_argn("lv_wlan_rate", &rate, sizeof(rate)); rssi = state->bss.rssi;` |
| `lv_wlan_rssiany` | `1307-lavender-wlan-scan-rssi` | `uint32_t v = 0; (void)PE_parse_boot_argn("lv_wlan_rssiany", &v, sizeof(v)); rssiany = v != 0;` |
| `lv_wlan_rxbufs` | `1364-lavender-wlan-rx-ring` | `uint32_t want = 1023; (void)PE_parse_boot_argn("lv_wlan_rxbufs", &want, sizeof(want)); htt_bufs = want < 63 ? 63 : want > HTT_RING_MAX - 1 ? HTT_RING_MAX - 1 : ` |
| `lv_wlan_stage` | `1337-lavender-wlan-raw` | `st = 9; (void)PE_parse_boot_argn("lv_wlan_stage", &st, sizeof(st)); }` |
| `lv_wlan_stat` | `1297-lavender-wlan-stat` | `on = 0; (void)PE_parse_boot_argn("lv_wlan_stat", &on, sizeof(on)); }` |
| `lv_wlan_txslots` | `1297-lavender-wlan-stat` | `tx_slots = TX_SLOTS; (void)PE_parse_boot_argn("lv_wlan_txslots", &tx_slots, sizeof(tx_slots)); tx_slots = tx_slots < 8 ? 8 : tx_slots > TX_SLOTS ? TX_SLOTS : tx` |
| `qmux_log` | `1071-lavender-qmux-log` | `parsed = true; (void)PE_parse_boot_argn("qmux_log", &qmux_log_max, sizeof(qmux_log_max)); }` |
