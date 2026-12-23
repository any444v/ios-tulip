#!/bin/bash
# build.sh WORK OUT [thin|full]: libOSMesa.8.dylib, LVMetal and the test tools lvab and lvtex of this checkout, built on a
# Linux PC, into OUT/topaz-userland and OUT/mesa-symbols (as the artifacts of userland-lavender.yml look). WORK: made by
# setup.sh. BASE: the MakrSas/ios-topaz checkout at the commit named in userland-lavender.yml. thin: seconds when little
# changed; full: about two minutes, for an image. ONLY=metal: without Mesa; ONLY=gl: only libtopaz-gl, libtopaz-inject and backboardd.
set -e
HERE=$(cd "$(dirname "$0")" && pwd); T=$(cd "$HERE/../.." && pwd); W=$(realpath "$1"); O=$(realpath -m "$2"); LTO=${3:-thin}
BASE=${BASE:-$T/../refs/ios-topaz}; M=$T/userland/lavender-metal
mkdir -p "$O"/{topaz-userland,mesa-symbols}; TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CC=(clang -target arm64-apple-ios16.0 -isysroot "$W/sdk" "-I$HERE/inc" "-I$W/zinc")

mesa() {
	cd "$W"; mkdir -p tl mesa
	cp -r "$BASE/userland/mesa" "$TMP/mesa"
	cp "$T"/userland/lavender-mesa/*.patch "$TMP/mesa/"
	python3 "$M/mkpatch.py" > "$TMP/mesa/osmesa-zlvmetal.patch"
	python3 "$T/userland/lavender-gpu/patch_mesacpu.py" "$TMP" > /dev/null
	tar xJf dl/mesa-25.0.7.tar.xz -C "$TMP"
	for p in "$TMP"/mesa/*.patch; do patch -s --no-backup-if-mismatch -d "$TMP/mesa-25.0.7" -p1 < "$p"; done
	cp -r "$TMP/mesa/redwood-drm" "$TMP/mesa-25.0.7/src/redwood-drm"
	rsync -a --checksum --no-times --delete "$TMP/mesa-25.0.7/" mesa/      # (unchanged files keep their time)
	export PATH=$W/venv/bin:$PATH PYTHONHASHSEED=0 MESA_GEN_CACHE=$W/gen
	local c="'-target', 'arm64-apple-ios16.0', '-isysroot', '$W/sdk', '-I$HERE/inc', '-I$W/zinc', '-Wno-deprecated-declarations', '-Wno-error=incompatible-pointer-types-discards-qualifiers'"
	local x="'-nostdinc++', '-isystem', '${ZIG:-/usr/lib/zig}/libcxx/include', '-isystem', '${ZIG:-/usr/lib/zig}/libcxxabi/include', '-include', '$HERE/inc/cxxcfg.h', '-fuse-cxa-atexit'"
	cat > cross.ini <<INI
[binaries]
c = ['ccache', 'clang', $c]
cpp = ['ccache', 'clang++', $x, $c]
objc = ['ccache', 'clang', $c]
c_ld = 'lld'
cpp_ld = 'lld'
objc_ld = 'lld'
ar = 'llvm-ar'
ranlib = 'llvm-ranlib'
strip = 'llvm-strip'
pkg-config = 'false'

[host_machine]
system = 'darwin'
subsystem = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'

[properties]
needs_exe_wrapper = true
INI
	local b=b-$LTO l="-Db_lto=true"
	[ "$LTO" = thin ] && l="$l -Db_lto_mode=thin -Db_thinlto_cache=true -Db_thinlto_cache_dir=$W/tl"
	[ -f "$b/build.ninja" ] || nice meson setup "$b" mesa --cross-file cross.ini --wrap-mode=nofallback \
		--prefix=/topaz --libdir=lib --buildtype=release -Db_ndebug=true $l -Dc_args=-mcpu=cortex-a73 -Dcpp_args=-mcpu=cortex-a73 \
		-Dplatforms= -Dgallium-drivers=softpipe,freedreno -Dfreedreno-kmds=msm -Dvulkan-drivers= -Dglx=disabled -Degl=disabled -Dgbm=disabled \
		-Dosmesa=true -Dllvm=disabled -Dshared-glapi=enabled -Dgles1=disabled -Dgles2=enabled -Dopengl=true \
		-Dzstd=disabled -Dxmlconfig=disabled -Dexpat=disabled -Dshader-cache=disabled -Dvalgrind=disabled \
		-Dlibunwind=disabled -Dglvnd=disabled -Dvideo-codecs= -Dtools= -Dgallium-vdpau=disabled -Dgallium-va=disabled \
		-Dgallium-xa=disabled -Dlmsensors=disabled -Dbuild-tests=false > setup.log 2>&1 || { tail -15 setup.log; return 1; }
	nice ninja -j"${J:-$(($(nproc) * 2 / 3))}" -C "$b" src/gallium/targets/osmesa/libOSMesa.8.dylib > ninja.log 2>&1 ||
		{ rg -A12 'error:|FAILED:' ninja.log | cut -c1-300 | head -60; return 1; }
	local so=$b/src/gallium/targets/osmesa/libOSMesa.8.dylib
	cp "$so" "$O/mesa-symbols/"; cp "$so" "$O/topaz-userland/"
	ldid -S "$O/mesa-symbols/libOSMesa.8.dylib"
	llvm-strip -x "$O/topaz-userland/libOSMesa.8.dylib"
	llvm-install-name-tool -id /usr/lib/libOSMesa.8.dylib "$O/topaz-userland/libOSMesa.8.dylib"
	ldid -S "$O/topaz-userland/libOSMesa.8.dylib"
	# every function LVMetal looks up has to be there: without lvmtl_wait each commit waited for the GPU, and nothing said so
	llvm-nm -gU "$O/topaz-userland/libOSMesa.8.dylib" | rg -o ' _(lvmtl_\w+)$' -r '$1' | sort -u > "$TMP/exports"
	rg -v '#define' "$M/LVMetalGPU.m" | rg -o '\bSYM\((\w+)\)' -r 'lvmtl_$1' | sort -u | comm -23 - "$TMP/exports" > "$TMP/missing"
	[ -s "$TMP/missing" ] && { echo "error: libOSMesa does not export:" $(cat "$TMP/missing"); return 1; }
	echo "libOSMesa ok ($LTO)"
}

metal() {
	local f p=()
	for f in LVMetal LVMetalObjects LVMetalGPU LVMetalAIR LVMetalCapture LVMetalDisplay LVMetalReflect LVMetalArgs; do
		ccache "${CC[@]}" -O2 -fobjc-arc -Wno-protocol -Wno-objc-protocol-property-synthesis -Wno-objc-property-no-attribute \
			-Wno-incomplete-implementation -Wno-deprecated-declarations -c "$M/$f.m" -o "$TMP/$f.o" & p+=($!)
	done
	for f in "${p[@]}"; do wait "$f"; done
	"${CC[@]}" -fuse-ld=lld -bundle -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework IOKit \
		-framework CoreFoundation -lobjc -o "$O/topaz-userland/LVMetal" "$TMP"/LVMetal*.o
	ldid -S "$O/topaz-userland/LVMetal"; cp "$M/Info.plist" "$O/topaz-userland/LVMetal.plist"
	"${CC[@]}" -fuse-ld=lld -O1 -o "$O/mesa-symbols/lvab" "$T/tools/metal/ab/lvab.c"
	"${CC[@]}" -fuse-ld=lld -O1 -fobjc-arc -framework Foundation -framework Metal -framework CoreFoundation -lobjc \
		-o "$O/mesa-symbols/lvtex" "$T/tools/metal/ab/lvtex.m"
	ldid -S "$O/mesa-symbols/lvab"; ldid -S "$O/mesa-symbols/lvtex"
	echo "LVMetal, lvab, lvtex ok"
}

# ONLY=gl, after a build with Mesa into the same OUT: libtopaz-gl, libtopaz-inject and the backboardd wrapper, patched as the workflow does it
gl() {
	local G=$TMP/work/gpu y=$T/.github/workflows/userland-lavender.yml py to
	mkdir -p "$TMP/work"; cp -r "$BASE/userland/gpu" "$G"; cp "$T"/userland/lavender-gpu/* "$G/"
	while read -r py to; do
		python3 "$T/$py" "$TMP/$to" > "$TMP/patch.log" || { cat "$TMP/patch.log"; echo "error: $py"; return 1; }
	done < <(rg -o '^ *python3 (userland/lavender-gpu/patch_\w+\.py) (work/gpu/\w+\.c)$' -r '$1 $2' "$y")
	sed -i -e 's#/topaz/lib/#/usr/lib/#g' -e 's#/topaz/backboardd.env#/usr/lib/topaz-backboardd.env#g' \
		-e 's#/usr/libexec/real/backboardd#/usr/sbin/backboardd#g' "$G"/*.c
	llvm-nm -gU "$O/topaz-userland/libOSMesa.8.dylib" | awk '$3 ~ /^_gl/ { print substr($3, 2) }' > "$TMP/exported-gl.txt"
	python3 "$G/mkeagl.py" "$G/eagl_slots.txt" "$W/mesa/src/mapi/glapi/registry/gl.xml" "$TMP/exported-gl.txt" "$G/eagl.c" > "$G/eagl_gen.h"
	local l=(-O2 -fuse-ld=lld -framework CoreFoundation -framework IOKit -lobjc) o=$O/topaz-userland
	"${CC[@]}" "${l[@]}" -framework IOSurface -dynamiclib -install_name /usr/lib/libtopaz-gl.dylib "-I$G" "$o/libOSMesa.8.dylib" \
		-o "$o/libtopaz-gl.dylib" "$G/eagl.c" "$G/gl_osmesa.c"
	"${CC[@]}" "${l[@]}" -dynamiclib -install_name /usr/lib/libtopaz-inject.dylib -o "$o/libtopaz-inject.dylib" "$G/topaz_inject.c"
	"${CC[@]}" -O2 -fuse-ld=lld -o "$o/backboardd" "$G/bbd_wrap.c"
	ldid -S "$o/libtopaz-gl.dylib"; ldid -S "$o/libtopaz-inject.dylib"; ldid -S "$o/backboardd"
	echo "libtopaz-gl, libtopaz-inject, backboardd ok"
}

[ "$ONLY" = gl ] && { gl; ls -la "$O/topaz-userland"; exit; }
( metal ) & a=$!
[ "$ONLY" = metal ] || ( mesa ) & b=$!
wait $a; wait $b
ls -la "$O"/*
