#!/bin/bash
# Build LVMetal's shader cache (LVMetal.cache -> LVMetal.bundle/shaders.lvmc) for tulip on a Linux host.
#
# The cache is made from Apple's metallibs on the restored iOS root, so it stays local: put it into the
# userland folder mkboot-mixed-dualboot.sh packs (UDIR), never into git.
#
# Needs:
#   ROOT     the mounted iOS 16.7 root (for example: sudo mount -t hfsplus -o ro,loop ios16-root.img /mnt/ios)
#   INDIUM   a darlinghq/indium checkout (tested at debec446) with tools/metal/indium-tulip.patch applied,
#            built with: cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release && ninja -C build mtl2spv
#            (system LLVM with a shared libLLVM, vulkan-headers)
#   SPV2IR3  spv2ir3 built against Mesa 25.0.7 (the Mesa of our libOSMesa), e.g. the metal-host-tools
#            artifact of .github/workflows/metal-tools.yml
#   METALCACHE  tools/metalcache.py of zaken9090/ios-lavender (format LVMC0003)
#   llvm-dis, opt, llvm-as of the LLVM Iridium is built with (tools/metal/airinline.py)
#
# usage: ROOT=... INDIUM=... SPV2IR3=... METALCACHE=... mkmetalcache.sh OUT.cache
set -euo pipefail
OUT=${1:?usage: mkmetalcache.sh OUT.cache}
: "${ROOT:?}" "${INDIUM:?}" "${SPV2IR3:?}" "${METALCACHE:?}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

L=$ROOT/System/Library
# SpringBoard's Siri chip and orb, the lock poster gallery's Astronomy and Pride posters, VideoToolbox's
# transfer functions, and the MPSImage kernels SpringBoard asks for (blur of the switcher and snapshots)
cp "$L/PrivateFrameworks/SiriUICore.framework/default.metallib" "$WORK/SiriUICore.metallib"
cp "$L/Frameworks/MetalPerformanceShaders.framework/Frameworks/MPSImage.framework/default.metallib" "$WORK/MPSImage.metallib"
cp "$L/PrivateFrameworks/NanoUniverse.framework/default.metallib" "$WORK/NanoUniverse.metallib"
cp "$L/PrivateFrameworks/PridePoster.framework/default.metallib" "$WORK/PridePoster.metallib"
cp "$L/Frameworks/VideoToolbox.framework/default.metallib" "$WORK/VideoToolbox.metallib"
MPS=U8P3F3V,U8P3F3H,F11V,F11H,D8F18V,D8F18H,D2F10H,D2F10V,F9H,F9V,U16P3F3H,U16P3F3V
# The camera's still noise reduction (NRF), which a flash photo goes through: without its draws the photo stays
# zeros, an all-green HEIC. Its library is inside the dyld shared cache; the fragment functions pass their textures
# to internal functions and fill local arrays in loops, which Iridium takes only once inlined and unrolled;
# pyramid_downsample, the kernel that makes the levels, gathers with pixel coordinates (made normalized there too)
# from ushort textures (indium-tulip.patch).
# The same library fuses a low-light series (no flash, high gain: iOS takes four frames and merges them in bands):
# without these draws that photo is all green too.
NRF=RemixDenoise_vert,RemixLuma_frag,DenoiseChroma_frag,DenoiseLumaAlpha_frag,DenoiseRemixLumaChroma_frag,DenoiseLumaDenoiseRemixChroma_frag,pyramid_downsample
NRF=$NRF,FusionVert,FuseLumaBand_Frag,FuseLumaTopBand_Frag,FuseChromaBand_Frag,FuseChromaTopBand_Frag
python3 -I "$(dirname "$0")/dscmetallib.py" "$ROOT/System/Library/Caches/com.apple.dyld" DenoiseChroma_frag "$WORK/NRF-dsc.metallib"
python3 -I "$(dirname "$0")/airinline.py" "$WORK/NRF-dsc.metallib" "$WORK/NRF.metallib" "${NRF#RemixDenoise_vert,}"

# IRIDIUM_SKIP_FAILED (indium-tulip.patch): functions Iridium cannot translate yet are left out
# (SiriBlur, compositeSphere, VideoToolbox's functions with a branchy static initializer) instead of the
# whole library
IRIDIUM_SKIP_FAILED=1 python3 -I "$METALCACHE" "$OUT" --mtl2spv "$INDIUM/build/mtl2spv" --spv2ir3 "$SPV2IR3" \
	"$WORK/SiriUICore.metallib" "$WORK/MPSImage.metallib:$MPS" "$WORK/NanoUniverse.metallib" \
	"$WORK/PridePoster.metallib" "$WORK/VideoToolbox.metallib" "$WORK/NRF.metallib:$NRF"
