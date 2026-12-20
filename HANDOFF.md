# ios-tulip — Devir Teslim Notu

Son güncelleme: 2026-12-16

## Proje ve Dallar

Redmi Note 6 Pro (`tulip`, SDM636, Adreno 509) üzerinde gerçek **iOS 16.7.16 (`20H392`, iPhone X `D22AP` userland)**.

- **`tulip-16k-mixed` (aktif dal):** `ios-lavender` tabanlı 16K Gold + 4K Silver (`TOPAZ_MIXED=1`, `MACHINE_CONFIG=SWEET`), Adreno 509 GPU, Wi-Fi, ses, modem ve çalışan Safari.
- **`main` (eski 4K `VINCE` dalı — DOKUNULMAZ):** İlk çalışan CPU-render portun hatırası/referansı olarak olduğu gibi bırakıldı.

> **Upstream isimlendirme kuralı:** ADT içindeki `compatible = "xiaomi,lavender"` (çekirdek sürücüleri buna göre eşleşiyor) ve upstream yama/klasör adları (`1xxx-lavender-*.patch`, `userland/lavender-*`) upstream `ios-lavender` senkronizasyonunu bozmamak için değiştirilmedi.

## Mevcut Durum (`tulip-16k-mixed`)

### Çalışıyor
- **Boot zinciri:** ABL → `shim-tulip` (`TULIP_KA=0x48000000`, Gold0 `0x100` 16K açılış 1747 MHz → XNU DVFS 2.2 GHz Gold / 1.84 GHz Silver) → XNU (`xnu-8796.141.3`) → eMMC HFS+ root → `launchd` → SpringBoard
- **SMP (8 çekirdek, `TOPAZ_MIXED`):** 4× Gold (`0x100..0x103`, 16K) + 4× Silver (`0x000..0x003`, 4K, `lv_mix_e=1 lv_mix_auto=1 lv_silver_dvfs=1 lv_silver_lmax=96`)
- **Wide RAM:** `dram-base=0x40000000`, `dram-size=0xbeac0000`, `tulip-ram-holes=(0x85600000, 0xb1000000)` (`2002-tulip-wide-ram`, `2003-tulip-wide-ram-gpu-pool`)
- **GPU (Adreno 509):** `gpu=1 lv_gpu_dvfs=1 lv_gpu_hi=430 lv_gpu_dvfs_up=35` + `userland/lavender-gpu` ve `userland/lavender-mesa`
- **Klavye:** `userland/lavender-gpu` içindeki `patch_imageindex.py` (`256→2048`, `1024→4096`) ve `patch_tcflush.py` (`gltcflush=1`) düzeltmeleriyle çalışıyor
- **Safari / WebKit.GPU (ÇÖZÜLDÜ — 2026-12-16):** Web sayfaları siyah ekran yerine normal çiziliyor (detay aşağıda ve `docs/SAFARI-BLACK-SCREEN-FIX.md` dosyasında)
- **Ekran & Giriş:** `@2x` iPhone XR/11 tuvali (`828×1792`, `display-scale=2`, `artwork-device-subtype=1792`, köşe yarıçapı yok), `sweetfb_hz=60`, `sweetbl=1`, `sweetkeys=1`
- **Bağlantı & Ses:** `wifi=1`, `modem=1`, `adsp=1`, `audio=1`, `audio_ios=1` (`1500-tulip-tas2557`)

### Açık / Devam Eden İşler
1. **LVMetal shader paketi:** `userland/lavender-metal` derleniyor ancak `shaders.lvmc` henüz pakete gömülmedi.
2. **Kamera / ISP / Video donanım decode:** `lv_isp=0 lv_ave=0` ile kapalı.
3. **Upstream bildirimi:** Safari siyah ekran (`artwork-display-gamut=sRGB` + `MobileGestalt` önbelleği) bulgusu başka `ios-lavender` türevi portlar için faydalı olabilir.

## Safari Siyah Ekran Kök Nedeni ve Çözümü (2026-12-16)

Tam analiz: [docs/SAFARI-BLACK-SCREEN-FIX.md](docs/SAFARI-BLACK-SCREEN-FIX.md).

- **Belirti:** SpringBoard ve diğer uygulamalar normalken Safari sayfa alanı (`com.apple.WebKit.GPU`) tamamen siyahtı (`IOSurface` tile'ları `uppn=0, nz=0`).
- **Elenenler:** 4 çekirdek / Silver / 4K shadow (`4cpu-nomix`), tüm tulip çekirdek yamaları (ham `ios-lavender` çekirdeğiyle de siyahtı) ve `EAGLContext` / `libtopaz-gl.dylib` yüklemesi.
- **Kök neden:** `tulip-mixed-gpu.adt` içinde `/product:artwork-display-gamut = b'P3\x00'` (iPhone X `D22AP.adt` mirası) kalmıştı. iOS/QuartzCore bu yüzden `WebKit.GPU` yüzeylerinde 2-plane 10-bit geniş renk formatı (`35` / `0x23`, 4+1=5 bayt) istiyordu; `SweetSurface` ise tek plane `BGRA` sunduğu için doğrulama `-1` dönüyordu. `ios-lavender/tools/mkadt.py` satır 162'de bu alan bilerek `"sRGB"` yapılmıştı.
- **Kalıcı düzeltme:**
  1. `tools/mkadt_tulip_mixed.py` içine `artwork-display-gamut = "sRGB"` eklendi ve `tulip-mixed-gpu.adt` yeniden üretildi.
  2. **Kritik not (MobileGestalt önbelleği):** iOS ilk açılışta `ArtworkDisplayGamut` değerini `/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist` dosyasına önbellekliyor. Yalnızca `sRGB` ADT'li boot imajı atmak, önceden `P3` ile açılmış rootfs'te siyah ekranı tek başına çözmedi. Temiz `ios16-root-fixed.simg` flaşlayıp (veya o `.plist` dosyasını silip) `sRGB` ADT ile boot edilince Safari anında düzeldi.

## Çekirdek ve Userland Yapısı

- **Kernel CI:** `.github/workflows/xnu-tulip-mixed.yml` → `kernel.development.sweet`
- **Yama dizini:** `xnu/patches-tulip-adapted/`
  - `0001..1454`: `ios-lavender` senkronu
  - `1500-tulip-tas2557`: TAS2557 hoparlör amplifikatörü
  - `1501-tulip-mgreset`: MobileGestalt sıfırlama desteği
  - `1502-tulip-usb-susphy`: USB SUSPHY düzeltmesi
  - `2000-tulip-silver-sdm636`: SDM636 Silver çekirdek desteği
  - `2001-tulip-mix-kernel-threads-only`: 4K/16K karma iş parçacığı kuralı
  - `2002-tulip-wide-ram`: Wide RAM düzeni
  - `2003-tulip-wide-ram-gpu-pool`: Wide RAM GPU havuzu
- **Userland CI:** `.github/workflows/userland-lavender.yml` → `topaz-userland`
- **Rootfs CI & Yerel Yama:** `.github/workflows/ios-root.yml` (iPhone X `16.7.16` `20H392` IPSW) + `~/sweet-root-fixes.py` (`dyld_shared_cache_arm64.07` offset `0xa1640` `+[CIContext(Internal) internalContextWithEAGLContext:options:]` → `mov x0, xzr; ret` + `com.apple.remotemanagementd`).

## Altın `CMDLINE` ve Repack Komutları

`CMDLINE` sınırı **≤ 484 bayt** (`mkpayload_tulip.py` sonuna ` lv_fwpa=0x42840000` = 19 bayt ekler; toplam sınır 503 bayt). Aşağıdaki referans `CMDLINE` **425 bayt**:

```bash
K=kernel-out-sync1454/xnu-tulip-mixed-kernel/kernel.development.sweet
UDIR=userland-out-sync1454/topaz-userland
CMDLINE="debug=0xc serial=3 keepsyms=1 rd=ufsroot0 ufsrw=1 rootrw=1 unentitled_ios_sim_launch=1 ignition_level=1 wdt_test=no_user_checkin launchd_unsecure_cache=1 wdt=-1 sweetfb_hz=60 cpus=8 lv_silver_lmax=96 lv_silver_dvfs=1 lv_mix_e=1 lv_mix_auto=1 lv_mix_slots=65536 sweetkeys=1 sweetbl=1 modem=1 wifi=1 adsp=1 audio=1 audio_ios=1 lv_stall=8 gpu=1 lv_gpu_dvfs=1 lv_gpu_hi=430 lv_gpu_dvfs_up=35 lv_cpu_mv_2208=1000 lv_isp=0 lv_ave=0"

python3 tools/mkpayload_tulip.py "$K" tulip-mixed-gpu.adt payload.bin \
  --fw /mnt/c/vendor-fw --userland "$UDIR" --cmdline "$CMDLINE"
TULIP_KA=0x48000000 python3 shim-tulip/build.py \
  '/mnt/c/Users/emint/Desktop/boot.img' shim-tulip/tools payload.bin
```

> `--userland "$UDIR"` olmadan paketlenen imajlarda `libOSMesa.8.dylib` bulunamadığı için dyld erken çöker; her zaman `--userland` ile paketle.

## Log Çekme (TWRP / Recovery)

`tulip-16k-mixed` çekirdek konsol logu (`kmsg`) `userdata` sonundaki halka tampona yazılır:

```cmd
adb shell "dd if=/dev/block/bootdevice/by-name/userdata bs=4096 skip=5830650 count=1025 2>/dev/null | strings" > kmsg.txt
```

## Öğrenilen Dersler

- `artwork-display-gamut` gibi ADT özellikleri iOS'ta `MobileGestalt` tarafından ilk açılışta önbelleklenir; ADT değiştirdikten sonra mevcut rootfs'te değişiklik görünmüyorsa `com.apple.MobileGestalt.plist` temizlenmelidir.
- `DYLD_INTERPOSE`, `dyld_shared_cache` içi çağrıları (`QuartzCore → IOSurfaceLock`) yakalamaz.
- `CMDLINE` 484 baytı geçerse `mkpayload_tulip.py` `lv_fwpa` eklediğinde sınır aşılır; yeni boot-arg eklerken `echo -n "$CMDLINE" | wc -c` ile kontrol et.
- `git apply` için her zaman `-U3` bağlam kullan; push öncesi `git branch --show-current` ile `tulip-16k-mixed` dalında olduğunu doğrula (`main`'e dokunma).

## 2026-12-19 — Userdata/HFS+ Cozuldu & 1514-1543 Sync
- **Userdata / HFS+ Cozuldu (0 hata):** Journaled `ios16-root-journaled.simg` + `2007-tulip-hfs-safe.patch` (16 MiB log ring rezervi + 15s `TULIP SYNC`) + `lv_hfs_grow=1` -> `iOSRoot 22747 MiB` (~8.5 GB bos, `device 22763 MiB`), `hfs_mark_inconsistent = 0`.
- **Kernel `1514..1543` (`50525660362`):** CPP (`cpp_firmware_v1_12_0.fw`), HDR (`1517`), 10-bit VFE0/AE (`1535`/`1536`), renk (`1542`, `GRBG` korundu, `1523` `cam_lib_name`), kilit fix (`1524`/`1540`), `lv_panel_sleep=1`.
- **Userland (`50526111044`):** Yeni `libOSMesa` (`ul-part1`) + `LVMetal` (`ul-part2`, `lv_tg4_nudge`, 6/6 NRF cache) + `tools/irfix.py` + `BOOT-ARGS.md` (486 arg).

## 2026-12-20 — XTRM CPU OC (2.457 / 2.016 GHz) & Camera
- **Gold 2.457 GHz (`2008`, CI `50548701128`)**: `L=128`, `1028 mV apc acc 3`, `CV_TOP_MV=1080`, `ta_cost[]+=131`. Live verified: `487 s` @ `2457 MHz`, max `68-75°C`, 0 crashes (`LVF downs: 237`).
- **Silver 2.016 GHz (`2009`, CI `50667997451`)**: `L=96/105` (`1843/2016 MHz`), `960/1028 mV`, APM (`+0x04/+0x0c`) + `pwrcl` mem-acc (`0x179d1360/1364`). Live verified: `430 s` @ `2016 MHz 100%`, `1028 mV apc acc 3`, 0 crashes (`LVS downs: 73`).
- **Stability**: `lv_stall=0`, `lv_therm_ios=0`, GPU `lv_gpu_hi=430` (`rec 0/0`), HFS+ clean (`22.7 GB`, 0 corrupt).
- **Camera**: `lv_vfe_still=0` (no shutter freeze), `tulip-mixed-gpu-cam.adt` (`/arm-io/isp` + `/product/camera`) restores Camera icon & Settings; rear+front video OK.
