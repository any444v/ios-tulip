# Tulip (`tulip-16k-mixed`) Boot-Args Referansi

Toplam **486** benzersiz boot-arg.

## Guc, Uyku & Pil (43)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_audio_idle_ms` | 1281 | [PATCH] lavender 1281 audio idle |
| `lv_batt_hold` | 1285 | [PATCH] lavender 1285 batt fail |
| `lv_battery` | 1168 | 1168-lavender-battery-gauge.patch |
| `lv_bootlogo_wake` | 1339 | [PATCH] lavender 1339 logo wake |
| `lv_bt_idle_ms` | 1282 | [PATCH] lavender 1282 bt idle |
| `lv_ddr_off_khz` | 1269,1347 | [PATCH] lavender 1347 gpu rail |
| `lv_gpu_off` | 1347 | [PATCH] lavender 1347 gpu rail |
| `lv_gpu_off_lvl` | 1347 | [PATCH] lavender 1347 gpu rail |
| `lv_gpu_wake_hi` | 1350 | [PATCH] lavender 1350 blank swap |
| `lv_panel_sleep` | 1267 | [PATCH] lavender 1267 panelsleep |
| `lv_rpm_scale` | 1141 | 1141-lavender-rpm-clock-scaling.patch |
| `lv_sleep` | 1042,1319 | lavender: 1 = really off |
| `lv_sleepramp_ms` | 1327 | [PATCH] lavender 1327 sleep ramp |
| `lv_tcal` | 1365 | [PATCH] lavender 1365 board thermistors |
| `lv_temp` | 1120 | 1120-lavender-thermal-log.patch |
| `lv_temp_hid` | 1284,1365 | [PATCH] lavender 1365 board thermistors |
| `lv_temp_map` | 1365 | [PATCH] lavender 1365 board thermistors |
| `lv_temp_push_ms` | 1284 | [PATCH] lavender 1284 temp hid |
| `lv_therm_gpu_mw` | 1349 | [PATCH] lavender 1349 thermal act |
| `lv_therm_hi` | 1165,1170 | 1170-lavender-gpu-vbif.patch |
| `lv_therm_ios` | 1349 | [PATCH] lavender 1349 thermal act |
| `lv_therm_lo` | 1165,1170 | 1170-lavender-gpu-vbif.patch |
| `lv_therm_ref_mw` | 1349 | [PATCH] lavender 1349 thermal act |
| `lv_vadc` | 1365 | [PATCH] lavender 1365 board thermistors |
| `lv_vtemp` | 1365 | [PATCH] lavender 1365 board thermistors |
| `lv_vtemp_log` | 1365 | [PATCH] lavender 1365 board thermistors |
| `lv_wakefresh` | 1310 | [PATCH] lavender 1310 wake fresh frame |
| `lv_wakefresh_ms` | 1310 | [PATCH] lavender 1310 wake fresh frame |
| `lv_wakegrid` | 1319,1321,1326,1339 | [PATCH] lavender 1339 logo wake |
| `lv_wakelog` | 1310 | [PATCH] lavender 1310 wake fresh frame |
| `lv_wakeramp_frame` | 1311,1350 | [PATCH] lavender 1350 blank swap |
| `lv_wakeramp_ms` | 1311,1350 | [PATCH] lavender 1350 blank swap |
| `lv_wakeramp_settle` | 1350 | [PATCH] lavender 1350 blank swap |
| `lv_wlan_ceidle` | 1338 | [PATCH] lavender 1338 wlan ceidle |
| `lv_wlan_idlepdev` | 1272 | [PATCH] lavender 1272 wlanidlepdev |
| `lv_wlan_off` | 1370 | [PATCH] lavender 1370 wlan power off |
| `lv_wlan_ps` | 1268 | [PATCH] lavender 1268 wlanps |
| `lv_wled_pfm` | 1368 | [PATCH] lavender 1368 wled auto pfm |
| `lv_wledlog_ms` | 1327 | [PATCH] lavender 1327 sleep ramp |
| `modem_idle_ms` | 1146,1297,1340 | [PATCH] lavender 1340 modem irq |
| `sweetbattery` | 1168 | 1168-lavender-battery-gauge.patch |
| `sweetfb_latch_sleep` | 1143 | 1143-lavender-latch-sleep.patch |
| `sweettouch_idle_ms` | 1262 | [PATCH] lavender 1262 touchirq |

## CPU, DVFS & Mixed 16K+4K (87)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `audio_amp_init` | 1132 | 1132-lavender-audio-ranges.patch |
| `audio_amp_on` | 1129,1133,1276 | [PATCH] lavender 1276 earpiece |
| `audio_amp_read` | 1129,1132,1133 | 1133-tulip-topazaudio-amp-log.patch |
| `lv_amp_uip` | 1205 | 1205-lavender-amp-uip.patch |
| `lv_amp_ute` | 1203,1207 | 1207-lavender-mixed-build.patch |
| `lv_bench` | 1374 | [PATCH] lavender 1374 bench |
| `lv_bench_cpus` | 1374 | [PATCH] lavender 1374 bench |
| `lv_cpu_acc` | 1176 | 1176-lavender-cpu-volt-hi.patch |
| `lv_cpu_cam_l` | 1508 | (mk_cpucam.py) |
| `lv_cpu_dvfs` | 1174 | 1174-lavender-cpu-dvfs.patch |
| `lv_cpu_dvfs_hold` | 1174 | 1174-lavender-cpu-dvfs.patch |
| `lv_cpu_dvfs_ms` | 1174 | 1174-lavender-cpu-dvfs.patch |
| `lv_cpu_dvfs_up` | 1174 | 1174-lavender-cpu-dvfs.patch |
| `lv_cpu_max_l` | 1174,1508 | [PATCH] lavender: the Gold cores at most 1747 MHz while the camera |
| `lv_cpu_min_l` | 1174,1508 | [PATCH] lavender: the Gold cores at most 1747 MHz while the camera |
| `lv_cpu_mv_1958` | 1176 | 1176-lavender-cpu-volt-hi.patch |
| `lv_cpu_mv_2150` | 1176 | 1176-lavender-cpu-volt-hi.patch |
| `lv_cpu_mv_2208` | 1176 | 1176-lavender-cpu-volt-hi.patch |
| `lv_cpu_mv_lo` | 1175 | 1175-lavender-cpu-volt.patch |
| `lv_cpu_mv_mid` | 1175 | 1175-lavender-cpu-volt.patch |
| `lv_cpu_touch_ms` | 1174,1508 | [PATCH] lavender: the Gold cores at most 1747 MHz while the camera |
| `lv_cpu_volt` | 1175 | 1175-lavender-cpu-volt.patch |
| `lv_cpu_volt_hi` | 1176 | 1176-lavender-cpu-volt-hi.patch |
| `lv_cpuinfo` | 1160,1165 | 1165-lavender-thermal-guard.patch |
| `lv_cx_sets` | 1177,1347 | [PATCH] lavender 1347 gpu rail |
| `lv_ddr_bench` | 1138,1141 | 1141-lavender-rpm-clock-scaling.patch |
| `lv_ddr_khz` | 1008,1138,1141,1269,1347 | [PATCH] lavender 1347 gpu rail |
| `lv_em` | 1255 | [PATCH] lavender 1255 energy |
| `lv_em_eload` | 1255 | [PATCH] lavender 1255 energy |
| `lv_em_fit` | 1255 | [PATCH] lavender 1255 energy |
| `lv_em_ipc` | 1255 | [PATCH] lavender 1255 energy |
| `lv_em_margin` | 1255 | [PATCH] lavender 1255 energy |
| `lv_emmc_adesc` | 1313 | [PATCH] lavender 1313 emmc adma chain |
| `lv_emmc_kb` | 1313 | [PATCH] lavender 1313 emmc adma chain |
| `lv_emmc_log` | 1312 | [PATCH] lavender 1312 emmc wait |
| `lv_emmc_nap_us` | 1312 | [PATCH] lavender 1312 emmc wait |
| `lv_emmc_spin_us` | 1312 | [PATCH] lavender 1312 emmc wait |
| `lv_gold_l` | 1161,1174,1202 | 1202-lavender-silver-clock.patch |
| `lv_gpu_cx_min` | 1347 | [PATCH] lavender 1347 gpu rail |
| `lv_mix` | 1206,1215 | 1215-lavender-mix-default.patch |
| `lv_mix_4k_cpus` | 1208 | 1208-lavender-mix-core.patch |
| `lv_mix_at` | 1208,1214 | 1214-lavender-mix-user.patch |
| `lv_mix_auto` | 1248,1250,1254 | (mk_mixauto.py) |
| `lv_mix_e` | 1214 | lavender (mk_mixuser.py) |
| `lv_mix_e4k` | 1210 | 1210-lavender-mix-silver.patch |
| `lv_mix_epref` | 1214,1248 | [PATCH] lavender 1248 mixauto |
| `lv_mix_fg` | 1250 | [PATCH] lavender 1250 mixui |
| `lv_mix_kpref` | 1208,1214 | 1214-lavender-mix-user.patch |
| `lv_mix_load` | 1248,1250,1254 | [PATCH] lavender 1254 mixtrim |
| `lv_mix_pages` | 1206 | 1206-lavender-mix-mirror.patch |
| `lv_mix_pool` | 1206 | 1206-lavender-mix-mirror.patch |
| `lv_mix_slots` | 1206 | 1206-lavender-mix-mirror.patch |
| `lv_mix_starve` | 1249 | [PATCH] lavender 1249 mixstarve |
| `lv_mix_tlbi` | 1208,1214 | 1214-lavender-mix-user.patch |
| `lv_mix_tset` | 1214,1248,1250 | [PATCH] lavender 1250 mixui |
| `lv_mix_ureserve` | 1254 | [PATCH] lavender 1254 mixtrim |
| `lv_mix_uslices` | 1254 | (mk_mixtrim.py) |
| `lv_mix_verify` | 1206,1208 | 1208-lavender-mix-core.patch |
| `lv_modem_irq` | 1340 | [PATCH] lavender 1340 modem irq |
| `lv_modem_irq_hold` | 1340 | [PATCH] lavender 1340 modem irq |
| `lv_modem_irq_ms` | 1340 | [PATCH] lavender 1340 modem irq |
| `lv_modem_pool` | 1189 | 1189-lavender-gpu-pool-size.patch |
| `lv_ramp_step_ms` | 1327 | [PATCH] lavender 1327 sleep ramp |
| `lv_silver_dvfs` | 1345,2000 | 2000-tulip-silver-sdm636.patch |
| `lv_silver_l` | 1202,1210,2000 | 2000-tulip-silver-sdm636.patch |
| `lv_silver_lmax` | 2000 | 2000-tulip-silver-sdm636.patch |
| `lv_silver_min_l` | 1345 | [PATCH] lavender 1345 silver dvfs |
| `lv_silver_mv_lo` | 1345,2000 | 2000-tulip-silver-sdm636.patch |
| `lv_silver_mv_mid` | 1345 | [PATCH] lavender 1345 silver dvfs |
| `lv_silver_volt` | 1345,2000 | 2000-tulip-silver-sdm636.patch |
| `lv_tlbstat` | 1204,1343 | [PATCH] lavender 1343 idle defaults |
| `modem_diag` | 1075 | 1075-lavender-modem-diag-servers.patch |
| `modem_go` | 1043 | 1043-lavender-modem-fat.patch |
| `modem_mac` | 1081 | 1081-lavender-wlan-mac-persist.patch |
| `modem_macnv` | 1083,1084 | 1084-lavender-diag-handshake.patch |
| `modem_mode` | 1072 | 1072-lavender-modem-mode.patch |
| `modem_msa0` | 1056 | 1056-lavender-wlan-msa-zero.patch |
| `modem_part` | 1064 | 1064-lavender-qmux-bridge.patch |
| `modem_prov` | 1076 | 1076-lavender-uim-provisioning.patch |
| `modem_qdss` | 1050,1055 | 1055-lavender-wlan-smmu.patch |
| `modem_smmu` | 1055 | 1055-lavender-wlan-smmu.patch |
| `modem_smmu_cb` | 1055 | 1055-lavender-wlan-smmu.patch |
| `modem_wlfw` | 1051,1053 | 1053-lavender-wlfw-steps.patch |
| `modem_wlhost` | 1053 | 1053-lavender-wlfw-steps.patch |
| `modem_wlpwr` | 1052 | 1052-lavender-wlan-power.patch |
| `modem_wlrails` | 1138 | 1138-lavender-cleanup-wifi-logs.patch |
| `sweetcpufreq` | 1000 | 1000-lavender-console-display.patch |

## GPU & Metal (43)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `gpu_cached` | 1192 | 1192-lavender-gpu-smmu-wc.patch |
| `gpu_hangdump` | 1139 | 1139-lavender-gpu-hang-recover.patch |
| `gpu_hangdump_words` | 1221 | [PATCH] lavender 1221 hangdumpsmmu |
| `gpu_hwcg` | 1140,1178,1179,1182 | 1182-lavender-gpu-safe.patch |
| `gpu_hwcg_mask` | 1178,1179,1182 | 1182-lavender-gpu-safe.patch |
| `gpu_recover` | 1139 | 1139-lavender-gpu-hang-recover.patch |
| `lv_bhs` | 1009 | 1009-lavender-gpu-power.patch |
| `lv_contig_backoff_s` | 1172 | 1172-lavender-contig-backoff.patch |
| `lv_contig_min_kb` | 1172 | 1172-lavender-contig-backoff.patch |
| `lv_gfx_lvl` | 1009,1026,1171,1177,1179,1183,1347 | [PATCH] lavender 1347 gpu rail |
| `lv_gpu` | 1009,1011 | 1011-lavender-gpu-zap.patch |
| `lv_gpu_dvfs` | 1171,1177 | 1177-lavender-gpu-pll.patch |
| `lv_gpu_dvfs_down` | 1171 | 1171-lavender-gpu-dvfs.patch |
| `lv_gpu_dvfs_ms` | 1171 | 1171-lavender-gpu-dvfs.patch |
| `lv_gpu_dvfs_up` | 1171 | 1171-lavender-gpu-dvfs.patch |
| `lv_gpu_hbb` | 1187 | 1187-lavender-gpu-hbb.patch |
| `lv_gpu_hi` | 1177,1179 | 1179-lavender-gpu-647.patch |
| `lv_gpu_keptage` | 1505 | [PATCH] lavender: kept GPU buffers go after 60 s also in a program |
| `lv_gpu_memacc` | 2006 | 2006-tulip-gpu-memacc.patch |
| `lv_gpu_mhz` | 1026,1171,1177 | 1177-lavender-gpu-pll.patch |
| `lv_gpu_pool_mb` | 1189,2003 | 2003-tulip-wide-ram-gpu-pool.patch |
| `lv_gpu_cycle` | 2034 | 2034-tulip-gpu-power-cycle.patch |
| `lv_smmu_hupcf` | 2034 | 2034-tulip-gpu-power-cycle.patch |
| `lv_gpu_safe` | 1182 | 1182-lavender-gpu-safe.patch |
| `lv_gpu_wd_ms` | 1184 | 1184-lavender-gpu-watchdog.patch |
| `lv_gpumem` | 1013 | 1013-lavender-gpu-cp.patch |
| `lv_metal_class` | 1226,1359 | [PATCH] lavender 1359 metal default |
| `lv_metal_plugin` | 1226,1359 | [PATCH] lavender 1359 metal default |
| `lv_smmu_arena` | 1220 | lavender (mk_smmuarena.py) |
| `lv_smmu_impl` | 1012 | 1012-lavender-gpu-smmu.patch |
| `lv_smmu_smr` | 1012 | 1012-lavender-gpu-smmu.patch |
| `lv_smmu_surf` | 1196,1197,1209 | lavender (mk_smmusurf.py) |
| `lv_surf_bpe` | 1229 | lavender (mk_surfbpe.py) |
| `lv_surf_inval` | 1209 | 1209-lavender-gpu-written-surfaces.patch |
| `lv_surf_inval_log` | 1209 | 1209-lavender-gpu-written-surfaces.patch |
| `lv_surf_usecount` | 1308 | [PATCH] lavender 1308 iosurface use counts |
| `lv_surf_wclean` | 1225 | [PATCH] lavender 1225 unlockclean |
| `lv_surf_zflush` | 1224 | [PATCH] lavender 1224 zeroflush |
| `lv_vbif` | 1170 | 1170-lavender-gpu-vbif.patch |
| `lv_vbif_sweep` | 1170 | 1170-lavender-gpu-vbif.patch |
| `lv_venus_smmu` | 1322 | [PATCH] lavender 1322 venus stage 1 |
| `lv_zapzone` | 1011 | 1011-lavender-gpu-zap.patch |
| `sweetfb_gpucopy` | 1157 | 1157-lavender-gpu-copy-test.patch |
| `sweetsurf_arena` | 1029 | 1029-lavender-surface-arena.patch |
| `sweetsurf_contig` | 1172 | 1172-lavender-contig-backoff.patch |

## Ekran & Dokunmatik (46)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_bandlog` | 1366 | [PATCH] lavender 1366 display diag |
| `lv_bl_gamma` | 1358 | [PATCH] lavender 1358 bl curve |
| `lv_blank_keep` | 1367 | [PATCH] lavender 1367 blank keep |
| `lv_bllog` | 1320,1366 | [PATCH] lavender 1366 display diag |
| `lv_bootlogo` | 1319,1321,1326 | [PATCH] lavender 1326 logo lock screen |
| `lv_bootlogo_lock` | 1326,1339 | [PATCH] lavender 1339 logo wake |
| `lv_bootlogo_max` | 1319,1321,1326,1339 | [PATCH] lavender 1339 logo wake |
| `lv_bootlogo_off` | 1321,1326,1339 | [PATCH] lavender 1339 logo wake |
| `lv_bootlogo_period` | 1339 | [PATCH] lavender 1339 logo wake |
| `lv_fb_cachedread` | 1401 | [PATCH] lavender 1401 framebuffer 4:2:0 layers |
| `lv_fb_hwcam` | 1401 | [PATCH] lavender 1401 framebuffer 4:2:0 layers |
| `lv_fb_keeplayers` | 1401 | [PATCH] lavender 1401 framebuffer 4:2:0 layers |
| `lv_fb_matrix` | 1491 | [PATCH] lavender: 4:2:0 pictures in the colours they are tagged with |
| `lv_fb_planealign` | 1303 | [PATCH] lavender 1303 fb planealign |
| `lv_fb_uicache` | 1401 | [PATCH] lavender 1401 framebuffer 4:2:0 layers |
| `lv_logo_blpre` | 1372 | [PATCH] lavender 1372 logo backlight before the end |
| `lv_logo_blramp` | 1371 | [PATCH] lavender 1371 logo backlight ramp |
| `lv_logo_blwait` | 1357 | [PATCH] lavender 1357 logo settle |
| `lv_logo_settle` | 1357 | [PATCH] lavender 1357 logo settle |
| `lv_orient_ms` | 1352 | [PATCH] lavender 1352 orient time |
| `lv_orient_n` | 1352 | [PATCH] lavender 1352 orient time |
| `lv_shot_freeze` | 1156 | 1156-lavender-shot-freeze.patch |
| `lv_swipe_ms` | 1151 | 1151-lavender-swipe-8ms.patch |
| `sweetfb_fit` | 1004 | 1004-lavender-fit.patch |
| `sweetfb_hz` | 1028,1173 | 1173-lavender-vlock-60hz.patch |
| `sweetfb_lock` | 1028,1173 | 1173-lavender-vlock-60hz.patch |
| `sweetfb_lock_min_us` | 1173 | 1173-lavender-vlock-60hz.patch |
| `sweetfb_lock_us` | 1034 | 1034-lavender-lock-offset.patch |
| `sweetfb_mdp` | 1020 | 1020-lavender-mdp-direct.patch |
| `sweetfb_native` | 1003 | 1003-lavender-touch.patch |
| `sweetfb_qseed` | 1021 | 1021-lavender-qseed3-fit.patch |
| `sweetfb_show` | 1167 | 1167-lavender-scanout-surface.patch |
| `sweetfb_stayon` | 1042 | 1042-lavender-wled-backlight.patch |
| `sweetfb_sync` | 1144 | 1144-lavender-kthread-names.patch |
| `sweetfb_vhz` | 1028 | 1028-lavender-vsync-hz.patch |
| `sweettouch` | 1003,1004,1138 | 1138-lavender-cleanup-wifi-logs.patch |
| `sweettouch_down_max` | 1150,1152 | 1152-lavender-touch-trace.patch |
| `sweettouch_down_ms` | 1150,1152 | 1152-lavender-touch-trace.patch |
| `sweettouch_edge` | 1145,1150,1154 | 1154-lavender-touch-short.patch |
| `sweettouch_half_us` | 1154,1155 | 1155-lavender-touch-fast-default.patch |
| `sweettouch_irq` | 1262 | [PATCH] lavender 1262 touchirq |
| `sweettouch_len` | 1154 | 1154-lavender-touch-short.patch |
| `sweettouch_trace` | 1152 | 1152-lavender-touch-trace.patch |
| `sweettouchdiag` | 1004,1138 | 1138-lavender-cleanup-wifi-logs.patch |
| `sweetvolhome` | tulip_diag_inject.py | tulip_diag_inject.py |
| `tulipfb_top` | tulip_diag_inject.py | tulip_diag_inject.py |

## Kamera, ISP, AF, JPEG & CPP (94)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_act_slew` | 1447,1457 | (mk_actslew.py) |
| `lv_act_slew_us` | 1447,1457 | [PATCH] lavender: a lens code goes to the DW9800 only when it stands |
| `lv_act_wait` | 1457 | (mk_actwait.py) |
| `lv_af` | 1421,1423 | (mk_af.py) |
| `lv_af_code` | 1421,1462,1463,1499 | [PATCH] lavender: the AF finds the peak from three positions |
| `lv_af_hi` | 1421,1423,1499 | [PATCH] lavender: the AF finds the peak from three positions |
| `lv_af_lo` | 1421,1423 | [PATCH] lavender: the ISP's autofocus speaks H10ISP's focus commands |
| `lv_af_local` | 1462,1463,1476,1482 | (mk_aflocal.py) |
| `lv_af_log` | 1421,1462,1463,1476,1499 | [PATCH] lavender: the AF finds the peak from three positions |
| `lv_af_minluma` | 1476,1482 | (mk_afdark.py) |
| `lv_af_peak` | 1499 | (mk_afpeak.py) |
| `lv_af_settle` | 1421,1462,1463,1499 | [PATCH] lavender: the AF finds the peak from three positions |
| `lv_af_step` | 1421,1423,1499 | [PATCH] lavender: the AF finds the peak from three positions |
| `lv_af_zoomkeep` | 1482 | (mk_afzoom.py) |
| `lv_cam_ae` | 1400,2004 | 2004-tulip-camera.patch |
| `lv_cam_aetarget` | 1422,1451 | [PATCH] lavender: high frame rates - the sensor mode follows the |
| `lv_cam_afcap` | 1450 | [PATCH] lavender: the back camera reports its autofocus to H10ISP |
| `lv_cam_awb` | 1443,1451,1452 | [PATCH] lavender: one conversion for both outputs of a frame |
| `lv_cam_bands` | 1422,1453,1459,1478,1493 | [PATCH] lavender: the camera's colours through the sensor's colour |
| `lv_cam_bufs` | 1422 | [PATCH] lavender: a smooth camera preview - four raw buffers, the |
| `lv_cam_dual` | 1452 | (mk_ispdual.py) |
| `lv_cam_ebands` | 1453,1459,1471,1493,1494 | [PATCH] lavender: less colour noise in dark scenes |
| `lv_cam_ewt` | 1453,1471 | [PATCH] lavender: camera conversion on 1 Gold + 4 Silver bands by |
| `lv_cam_exp` | 1392 | [PATCH] lavender 1392 camera raw stage 2b |
| `lv_cam_front_rot` | 1463,1476,1482,1499 | (mk_frontrot.py) |
| `lv_cam_gain` | 1392,1393,2004 | 2004-tulip-camera.patch |
| `lv_cam_hfr` | 1451,1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_cam_hfr_max` | 1451,1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_cam_linger_ms` | 1464 | [PATCH] lavender: the sensor waits in standby after a live session, |
| `lv_cam_live_front` | 1400,1415,1451 | test: the front sensor on any channel |
| `lv_cam_maxexp` | 1400,1422,1451 | [PATCH] lavender: high frame rates - the sensor mode follows the |
| `lv_cam_mclk` | 1391,1393 | [PATCH] lavender 1393 camera raw front |
| `lv_cam_neon` | 1478,1493,1494 | (mk_ispneon.py) |
| `lv_cam_pool` | 1401,1492 | [PATCH] lavender: a video alone on the screen by the display; scaled |
| `lv_cam_rdi` | 1392,1393 | [PATCH] lavender 1393 camera raw front |
| `lv_cam_remode` | 1484,2004 | 2004-tulip-camera.patch |
| `lv_cam_smr` | 1392 | [PATCH] lavender 1392 camera raw stage 2b |
| `lv_cam_startwait_ms` | 1448,1464 | [PATCH] lavender: the sensor waits in standby after a live session, |
| `lv_cam_vfe_off` | 1438 | [PATCH] lavender: the VFE0 power domain stays up once the camera path |
| `lv_cam_warm` | 1424,1464 | [PATCH] lavender: the sensor waits in standby after a live session, |
| `lv_cam_wb_b` | 1400,1422,1443 | [PATCH] lavender: automatic white balance, one per camera |
| `lv_cam_wb_r` | 1400,1443,1451,1452 | [PATCH] lavender: one conversion for both outputs of a frame |
| `lv_cpp` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_c` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_clk` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_fw` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_wc` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_wy` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_cpp_y` | 1514 | [PATCH] lavender: the camera post processor (CPP): power, firmware, |
| `lv_isp` | 1377,1442 | [PATCH] lavender: the camera is on by default |
| `lv_isp_709` | 1459,1478,1493,1494 | (mk_isp709.py) |
| `lv_isp_ccm` | 1493,1494 | (mk_ispccm.py) |
| `lv_isp_ch` | 1384,1385,1386,1389,1402,1410,1415,1421 | [PATCH] lavender: autofocus of the main camera - DW9800 actuator and |
| `lv_isp_cnr` | 1494 | (mk_ispcnr.py) |
| `lv_isp_dgmax` | 1498 | [PATCH] lavender: the ISP digital gain stops at 8x |
| `lv_isp_drvlog` | 1386,1389,1398,1400,1443,1451,1452 | [PATCH] lavender: one conversion for both outputs of a frame |
| `lv_isp_flash` | 1440,1441 | [PATCH] lavender: the display flash lights in the scene's colour, and |
| `lv_isp_flash_wait` | 1441 | [PATCH] lavender: the display flash lights in the scene's colour, and |
| `lv_isp_focus` | 1415,1421,1423 | [PATCH] lavender: the ISP's autofocus speaks H10ISP's focus commands |
| `lv_isp_fps` | 1398,1400,1443,1451,1452 | [PATCH] lavender: one conversion for both outputs of a frame |
| `lv_isp_frames` | 1398,1400,1443,1451,1452 | [PATCH] lavender: one conversion for both outputs of a frame |
| `lv_isp_gyro_hz` | 1410,1415,1421 | [PATCH] lavender: autofocus of the main camera - DW9800 actuator and |
| `lv_isp_log` | 1377,1384,1385,1386,1389,1402,1410,1415 | [PATCH 1/2] lavender 1415 isp frame metadata sections |
| `lv_isp_meta` | 1415,1421,1423 | (mk_ispmeta.py) |
| `lv_isp_motion` | 1410,1415,1421 | (mk_ispmotion.py) |
| `lv_isp_platform` | 1388 | [PATCH] lavender 1388 isp platform |
| `lv_isp_sensor` | 1385,1386,1389,1398,1402,1410,1415,1421 | [PATCH] lavender: autofocus of the main camera - DW9800 actuator and |
| `lv_isp_stamp` | 1402,1410,1415 | [PATCH 1/2] lavender 1415 isp frame metadata sections |
| `lv_isp_still_wait` | 1439,1440 | [PATCH] lavender: a still taken with the display flash says the flash |
| `lv_isp_tlcap` | 1496 | [PATCH] lavender: a Time-lapse frame goes out on its own capture |
| `lv_isp_torch_ma` | 1389,1398,1402,1410,1451 | [PATCH] lavender: high frame rates - the sensor mode follows the |
| `lv_isp_wait` | 1418,1425,1439,1440,1446 | [PATCH] lavender: the ISP gives its queued buffers back on |
| `lv_jpeg` | 1404 | [PATCH] lavender 1404 jpeg |
| `lv_jpeg_hw` | 1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_hw_clk` | 1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_hw_fe` | 1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_log` | 1404,1460,1485,1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_neon` | 1485,1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_par` | 1460,1485,1510 | [PATCH] lavender: JPEG on the SoC encoder block (lv_jpeg_hw, on by |
| `lv_jpeg_pri` | 1460 | [PATCH] lavender: the JPEG encoder in strips on several cores, with |
| `lv_jpeg_swt` | 1460 | [PATCH] lavender: the JPEG encoder in strips on several cores, with |
| `lv_m2s` | 1403 | [PATCH] lavender 1403 m2 scaler |
| `lv_m2s_cw` | 1403,1472 | [PATCH] lavender: M2S 4:2:0 scaling (zoom) without a call per pixel |
| `lv_m2s_fast` | 1461 | [PATCH] lavender: M2S writes a GPU-pool destination through the |
| `lv_m2s_log` | 1403,1472,1474,1477 | [PATCH] lavender: M2S's P3 conversion and 10-bit packing with NEON |
| `lv_m2s_neon` | 1477 | (mk_m2sneon.py) |
| `lv_m2s_p3` | 1458 | [PATCH] lavender: the M2S scaler writes 10-bit packed 4:2:0 with the |
| `lv_m2s_p420` | 1458 | [PATCH] lavender: the M2S scaler writes 10-bit packed 4:2:0 with the |
| `lv_m2s_sbands` | 1472,1474,1477 | [PATCH] lavender: M2S's P3 conversion and 10-bit packing with NEON |
| `lv_m2s_scale` | 1472,1474,1477 | (mk_m2sscale.py) |
| `lv_m2s_shown` | 1474,1477 | (mk_m2sshown.py) |
| `lv_m2s_swt` | 1472,1474 | [PATCH] lavender: M2S does not draw for 30 ms into a picture the |
| `lv_vfe_pix` | 1512 | lavender (mk_vfepix.py) |
| `lv_vfe_video` | 1512 | [PATCH] lavender: the hardware ISP - VFE0 pixel path makes the camera |

## Video Codec (Venus & AVE) (43)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_ave` | 1406 | [PATCH] lavender 1406 ave |
| `lv_ave_chk` | 1420 | [PATCH] lavender DIAG: lv_ave_chk counts impossible-chroma blocks in |
| `lv_ave_hdrwait` | 1497 | [PATCH] lavender: the encoder does not write over a coded frame iOS |
| `lv_ave_log` | 1406,1416,1420 | [PATCH] lavender DIAG: lv_ave_chk counts impossible-chroma blocks in |
| `lv_d5_direct` | 1325,1328,1331 | [PATCH] lavender 1331 venus reconf |
| `lv_d5_hevc` | 1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_d5_log` | 1325,1328,1331 | [PATCH] lavender 1331 venus reconf |
| `lv_recorder` | 1382,1509 | [PATCH] lavender: lv_recorder on by default (a fresh root has |
| `lv_venc` | 1416,1420 | [PATCH] lavender DIAG: lv_ave_chk counts impossible-chroma blocks in |
| `lv_venc_fit` | 1416 | [PATCH 2/2] lavender 1416 ave venus sessions |
| `lv_venc_gop` | 1416 | [PATCH 2/2] lavender 1416 ave venus sessions |
| `lv_venc_hdr` | 1413 | [PATCH] lavender 1413 venus encoder sessions |
| `lv_venc_log` | 1413,1416,1454 | [PATCH] lavender: more than one picture in the encoder at a time |
| `lv_venc_nin` | 1454 | lavender (mk_vencnin.py) |
| `lv_venc_out` | 1413,1454 | [PATCH] lavender: more than one picture in the encoder at a time |
| `lv_venc_propms` | 1413,1454 | [PATCH] lavender: more than one picture in the encoder at a time |
| `lv_venc_qp` | 1413,1416,1420 | [PATCH] lavender DIAG: lv_ave_chk counts impossible-chroma blocks in |
| `lv_venc_qpmax` | 1467 | [PATCH] lavender: movies keep iOS's QP range (lv_venc_qpmin/qpmax) |
| `lv_venc_qpmin` | 1467 | [PATCH] lavender: movies keep iOS's QP range (lv_venc_qpmin/qpmax) |
| `lv_venc_qs` | 1416 | [PATCH 2/2] lavender 1416 ave venus sessions |
| `lv_venc_rc` | 1416 | [PATCH 2/2] lavender 1416 ave venus sessions |
| `lv_venc_test` | 1413,1454 | [PATCH] lavender: more than one picture in the encoder at a time |
| `lv_venc_wait` | 1416 | [PATCH 2/2] lavender 1416 ave venus sessions |
| `lv_venus` | 1322,1329 | [PATCH] lavender 1329 venus default |
| `lv_venus_codec` | 1323,1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_venus_cont` | 1323 | [PATCH] lavender 1323 venus stage 2 test decode |
| `lv_venus_dbg` | 1322,1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_venus_dyn` | 1323 | [PATCH] lavender 1323 venus stage 2 test decode |
| `lv_venus_enc_px` | 1434,1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_venus_enc_px2` | 1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_venus_fw` | 1322,1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_venus_hwctl` | 1322,1323 | [PATCH] lavender 1323 venus stage 2 test decode |
| `lv_venus_iommu` | 1324,1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_venus_irq` | 1328,1331 | [PATCH] lavender 1331 venus reconf |
| `lv_venus_irq_ms` | 1328,1331 | [PATCH] lavender 1331 venus reconf |
| `lv_venus_mem` | 1322,1325 | [PATCH] lavender 1325 venus d5500 |
| `lv_venus_nsid` | 1322,1323 | [PATCH] lavender 1323 venus stage 2 test decode |
| `lv_venus_rcg` | 1322,1323,1434,1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_venus_rcg_hi` | 1434,1455 | [PATCH] lavender: Slo-mo at 60 real frames a second by default, Venus |
| `lv_venus_rcg_top` | 1455 | (mk_venustop.py) |
| `lv_venus_reconf` | 1331 | [PATCH] lavender 1331 venus reconf |
| `lv_venus_ucalign` | 1322 | [PATCH] lavender 1322 venus stage 1 |
| `lv_vid_pool` | 1489 | [PATCH] lavender: an upright video is composed by the display |

## Depolama, eMMC & HFS+ (12)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_fsynclog` | 1315 | [PATCH] lavender 1315 fsync log |
| `lv_fwpa` | 1011,1013,1014,1015 | 1015-lavender-userland-install.patch |
| `lv_hfs_grow` | 1289 | [PATCH] lavender 1289 hfs grow |
| `lv_reboot_sync` | 1283 | [PATCH] lavender 1283 clean reboot |
| `lv_renameswap` | 1314 | [PATCH] lavender 1314 rename swap |
| `lv_rootrestore` | 1035,1105,1306,1396,1407 | [PATCH] lavender 1407 root ave log |
| `lv_swaplog` | 1158,1314 | [PATCH] lavender 1314 rename swap |
| `lv_sync_secs` | 2007 | 2007-tulip-hfs-safe.patch |
| `lv_uninstall` | 1015 | 1015-lavender-userland-install.patch |
| `lv_wlan_rxbufs` | 1364 | [PATCH] lavender 1364 wlan rx ring |
| `ufscache` | 1312 | [PATCH] lavender 1312 emmc wait |
| `ufswait` | 1312 | [PATCH] lavender 1312 emmc wait |

## Ses & Haptics (34)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `audio` | 1116 | 1116-lavender-audio-census.patch |
| `audio_freq` | 1129 | 1129-lavender-audio-tunables.patch |
| `audio_ios` | 1134,1501 | 1501-tulip-mgreset.patch |
| `audio_level` | 1129 | 1129-lavender-audio-tunables.patch |
| `audio_secs` | 1128,1129,1132 | 1132-lavender-audio-ranges.patch |
| `audio_spmi` | 1117 | 1117-lavender-audio-no-spmi.patch |
| `audio_step` | 1124,1126,1281 | [PATCH] lavender 1281 audio idle |
| `audio_vol` | 1135 | 1135-lavender-audio-vol.patch |
| `bt_rearm` | 1239 | [PATCH] lavender 1239 btrxarm |
| `lv_audio_irq` | 1341 | [PATCH] lavender 1341 idle irq |
| `lv_cdc_vol` | 1279 | [PATCH] lavender 1279 codec play |
| `lv_codec` | 1275,1278,1280 | [PATCH] lavender 1280 jack hal |
| `lv_codec_out` | 1278,1280 | [PATCH] lavender 1280 jack hal |
| `lv_ear` | 1276,1281 | [PATCH] lavender 1281 audio idle |
| `lv_ear_gain` | 1276,1279 | [PATCH] lavender 1279 codec play |
| `lv_ear_vol` | 1276,1279 | [PATCH] lavender 1279 codec play |
| `lv_hap_cfg` | 1223 | [PATCH] lavender 1223 haptics |
| `lv_hap_hold_ms` | 1223 | [PATCH] lavender 1223 haptics |
| `lv_hap_level` | 1223 | [PATCH] lavender 1223 haptics |
| `lv_hap_test` | 1223 | [PATCH] lavender 1223 haptics |
| `lv_haptics` | 1223 | [PATCH] lavender 1223 haptics |
| `lv_hph` | 1277,1280 | [PATCH] lavender 1280 jack hal |
| `lv_hph_vol` | 1277 | [PATCH] lavender 1277 jack |
| `lv_jack` | 1277 | [PATCH] lavender 1277 jack |
| `lv_jack_fake` | 1278,1280 | [PATCH] lavender 1280 jack hal |
| `lv_jack_sim` | 1280 | [PATCH] lavender 1280 jack hal |
| `lv_lpass_wait` | 1342 | [PATCH] lavender 1342 lpass clk |
| `lv_mgreset` | 1105,1118,1501 | 1501-tulip-mgreset.patch |
| `lv_mic` | 1274,1281 | [PATCH] lavender 1281 audio idle |
| `lv_mic_ch` | 1274 | [PATCH] lavender 1274 mic |
| `lv_mic_gain` | 1274 | [PATCH] lavender 1274 mic |
| `lv_mic_sd` | 1274 | [PATCH] lavender 1274 mic |
| `lv_mic_stereo` | 1274 | [PATCH] lavender 1274 mic |
| `tas_reg` | 1500 | 1500-tulip-tas2557.patch |

## Wi-Fi, Modem, BT & Konum (36)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `abp` | 1057,1059,1062,1063,1138 | 1138-lavender-cleanup-wifi-logs.patch |
| `abp_chip` | 1063,1065 | 1065-lavender-abp-boot-answers.patch |
| `abp_fused` | 1065,1066,1069 | 1069-lavender-abp-sahara-complete.patch |
| `abp_hold` | 1063,1064,1065,1066,1069 | 1069-lavender-abp-sahara-complete.patch |
| `abp_ifs` | 1057,1063 | 1063-lavender-abp-boot-stages.patch |
| `abp_images` | 1069 | 1069-lavender-abp-sahara-complete.patch |
| `abp_imgcode` | 1066,1069 | 1069-lavender-abp-sahara-complete.patch |
| `abp_log` | 1138 | 1138-lavender-cleanup-wifi-logs.patch |
| `abp_serial` | 1063,1064,1065,1066 | 1066-lavender-abp-image-size.patch |
| `abp_stage` | 1057 | 1057-lavender-abp-observe.patch |
| `bt` | 1085 | 1085-lavender-bt-b1.patch |
| `bt_debug` | 1114,1235,1239,1244,1282 | [PATCH] lavender 1282 bt idle |
| `lv_bt_speed` | 1222 | [PATCH] lavender 1222 btfast |
| `lv_loc_delay` | 1294 | [PATCH] lavender 1294 loc probe |
| `lv_loc_probe` | 1294 | [PATCH] lavender 1294 loc probe |
| `lv_pds` | 1293 | [PATCH] lavender 1293 pds emu |
| `lv_pds_err` | 1293 | [PATCH] lavender 1293 pds emu |
| `lv_pds_errmsg` | 1293 | [PATCH] lavender 1293 pds emu |
| `lv_pds_fix` | 1295 | [PATCH] lavender 1295 pds loc |
| `lv_pds_log` | 1293 | [PATCH] lavender 1293 pds emu |
| `lv_wlan_ajrssi` | 1309 | [PATCH] lavender 1309 wlan rssi bounds |
| `lv_wlan_busy` | 1297,1340 | [PATCH] lavender 1340 modem irq |
| `lv_wlan_bw` | 1361 | [PATCH] lavender 1361 wlan ht40 |
| `lv_wlan_deauth_test` | 1334 | [PATCH] lavender 1334 wlan keepalive |
| `lv_wlan_ht` | 1300 | [PATCH] lavender 1300 wlan ht |
| `lv_wlan_keepalive` | 1334 | [PATCH] lavender 1334 wlan keepalive |
| `lv_wlan_lqm` | 1302 | [PATCH] lavender 1302 wlan lqm |
| `lv_wlan_lqm_ms` | 1302 | [PATCH] lavender 1302 wlan lqm |
| `lv_wlan_noise` | 1297,1302,1361 | [PATCH] lavender 1361 wlan ht40 |
| `lv_wlan_nomission` | 1288 | [PATCH] lavender 1288 wlan nomission |
| `lv_wlan_rate` | 1297,1302,1361 | [PATCH] lavender 1361 wlan ht40 |
| `lv_wlan_rssiany` | 1307 | [PATCH] lavender 1307 wlan scan rssi |
| `lv_wlan_stage` | 1337 | [PATCH] lavender 1337 wlan raw |
| `lv_wlan_stat` | 1297 | [PATCH] lavender 1297 wlan stat |
| `lv_wlan_txslots` | 1297 | [PATCH] lavender 1297 wlan stat |
| `qmux_log` | 1071 | 1071-lavender-qmux-log.patch |

## USB, Sensorler & Debug (44)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_bsp` | 1199 | 1199-lavender-bsp.patch |
| `lv_bsp_bb` | 1199 | 1199-lavender-bsp.patch |
| `lv_bsp_log` | 1199 | 1199-lavender-bsp.patch |
| `lv_bsp_status` | 1199 | 1199-lavender-bsp.patch |
| `lv_exitlog` | 1230 | [PATCH] lavender 1230 exitlog |
| `lv_memhog` | 1218 | 1218-lavender-memhog.patch |
| `lv_memhog_delay` | 1218 | 1218-lavender-memhog.patch |
| `lv_opentrace` | 1379 | [PATCH] lavender 1379 opentrace |
| `lv_opentrace_n` | 1379 | [PATCH] lavender 1379 opentrace |
| `lv_rb_fastboot` | 1348 | [PATCH] lavender 1348 rb fastboot |
| `lv_reboot_guard` | 1330 | [PATCH] lavender 1330 reboot guard |
| `lv_serror` | 1047 | 1047-lavender-serror-record.patch |
| `lv_sklog` | 1232 | [PATCH] lavender 1232 sklog |
| `lv_sns_alscal` | 1292,1411 | [PATCH] lavender 1411 sensor sample times |
| `lv_sns_hid` | 1292 | [PATCH] lavender 1292 sns hid |
| `lv_sns_lphz` | 1292 | [PATCH] lavender 1292 sns hid |
| `lv_sns_maxhz` | 1411 | (mk_snsts.py) |
| `lv_sns_probe` | 1291 | [PATCH] lavender 1291 sns probe |
| `lv_sns_prox` | 1292 | [PATCH] lavender 1292 sns hid |
| `lv_sns_reg` | 1290,1292 | [PATCH] lavender 1292 sns hid |
| `lv_stall` | 1211,1330 | [PATCH] lavender 1330 reboot guard |
| `lv_stall_test` | 1211,1330 | [PATCH] lavender 1330 reboot guard |
| `lv_usb_guard` | 1330 | [PATCH] lavender 1330 reboot guard |
| `lv_usb_irq` | 1341 | [PATCH] lavender 1341 idle irq |
| `lv_usb_irq_ms` | 1341 | [PATCH] lavender 1341 idle irq |
| `lv_usb_mux` | 1353 | [PATCH] lavender 1353 usb mux |
| `lvusb` | 1001,tulip_diag_inject.py | tulip_diag_inject.py |
| `sk_cksum_tx` | 1232 | [PATCH] lavender 1232 sklog |
| `sk_debug` | 1232 | [PATCH] lavender 1232 sklog |
| `sk_opp_defunct` | 1232 | [PATCH] lavender 1232 sklog |
| `sk_verbose` | 1232 | [PATCH] lavender 1232 sklog |
| `sweetprof` | 1148 | 1148-lavender-prof.patch |
| `sweetprof_busy` | 1373 | [PATCH] lavender 1373 profiler busy process |
| `sweetprof_first` | 1148 | 1148-lavender-prof.patch |
| `sweetprof_full` | 1180 | 1180-lavender-prof-full.patch |
| `sweetprof_s` | 1148,1316,1373 | [PATCH] lavender 1373 profiler busy process |
| `sweetprof_us` | 1148,1316 | [PATCH] lavender 1316 profiler waits |
| `sweetprof_ustk` | 1475 | [PATCH] lavender: the profiler walks user stacks |
| `sweetprof_wait` | 1316,1373 | [PATCH] lavender 1373 profiler busy process |
| `sweetsample` | 1138,1148 | 1148-lavender-prof.patch |
| `sweetsample_first` | 1032 | 1032-lavender-sampler-timing.patch |
| `sweetsample_n` | 1032 | 1032-lavender-sampler-timing.patch |
| `sweetsample_s` | 1032 | 1032-lavender-sampler-timing.patch |
| `sweetstderr` | 1058,1061,1387 | [PATCH] lavender 1387 stderr list |

## Diger (4)

| Boot-Arg | Patch | Aciklama / Kaynak |
|---|---|---|
| `lv_metrics` | 1160,1165,1170 | 1170-lavender-gpu-vbif.patch |
| `lv_metrics_khz` | 1160,1165,1170 | 1170-lavender-gpu-vbif.patch |
| `lv_metrics_self` | 1343 | [PATCH] lavender 1343 idle defaults |
| `lv_metrics_top` | 1160,1165,1170 | 1170-lavender-gpu-vbif.patch |
