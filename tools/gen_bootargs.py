import re, pathlib as P
A, R = {}, re.compile(r'PE_parse_boot_argn?\("([^"]+)"')
fs = sorted(P.Path("xnu/patches-tulip-adapted").glob("*.patch")) + [P.Path("tools/tulip_diag_inject.py")]
for p in fs:
    ls = p.read_text(errors="ignore").splitlines()
    sb = next((l[9:].strip() for l in ls[:12] if l.startswith("Subject:")), p.name)
    for l in ls:
        if l.startswith("-"): continue
        for m in R.finditer(l):
            c = re.findall(r'/\*(.*?)\*/', l)
            A.setdefault(m.group(1), []).append((p.name.split("-")[0], (c[0].strip() if c else sb)[:95].replace("|","/")))
cats = [
 ("Guc, Uyku & Pil", ("sleep","idle","batt","wled","wake","wlan_off","wlan_ps","rpm","ddr_off","gpu_off","therm","temp","vtemp","tcal","vadc")),
 ("CPU, DVFS & Mixed 16K+4K", ("cpu","silver","gold","mix","em_","lv_em","amp_","cx_","ddr","bench","tlbstat")),
 ("GPU & Metal", ("gpu","gfx","metal","smmu","surf","vbif","zap","bhs","contig")),
 ("Ekran & Dokunmatik", ("fb","touch","logo","bl","blank","orient","swipe","volhome","bandlog","shot_freeze")),
 ("Kamera, ISP, AF, JPEG & CPP", ("cam","isp","af","act","jpeg","cpp","vfe","m2s")),
 ("Video Codec (Venus & AVE)", ("venus","venc","ave","d5_","vid_","recorder")),
 ("Depolama, eMMC & HFS+", ("hfs","emmc","ufs","sync","fsync","rename","swap","rootrestore","uninstall","fwpa")),
 ("Ses & Haptics", ("audio","mic","ear","hph","jack","cdc","codec","tas_","hap","lpass","mgreset")),
 ("Wi-Fi, Modem, BT & Konum", ("wlan","modem","abp","qmux","bt","pds","loc")),
 ("USB, Sensorler & Debug", ("usb","sns","prof","sample","bsp","sk_","sklog","exitlog","opentrace","serror","stall","reboot","rb_","stderr","memhog")),
]
out = ["# Tulip (`tulip-16k-mixed`) Boot-Args Referansi\n", f"Toplam **{len(A)}** benzersiz boot-arg.\n"]
used = set()
for t, ks0 in cats:
    ks = [k for k in sorted(A) if k not in used and any(w in k for w in ks0)]
    used.update(ks)
    out += [f"## {t} ({len(ks)})\n", "| Boot-Arg | Patch | Aciklama / Kaynak |", "|---|---|---|"]
    out += [f"| `{k}` | {','.join(dict.fromkeys(x[0] for x in A[k]))} | {A[k][-1][1]} |" for k in ks] + [""]
rem = [k for k in sorted(A) if k not in used]
if rem:
    out += [f"## Diger ({len(rem)})\n", "| Boot-Arg | Patch | Aciklama / Kaynak |", "|---|---|---|"]
    out += [f"| `{k}` | {','.join(dict.fromkeys(x[0] for x in A[k]))} | {A[k][-1][1]} |" for k in rem]
P.Path("BOOT-ARGS.md").write_text("\n".join(out)+"\n")
print("BOOT-ARGS.md OK:", len(A), "args, other:", len(rem))
