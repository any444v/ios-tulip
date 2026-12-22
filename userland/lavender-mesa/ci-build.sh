#!/bin/bash
# CI only: build Mesa in work/ with the base's mk-mesa-mac.sh (userland-lavender.yml). Part of the key of the
# Mesa cache, like the patches: a change here rebuilds Mesa. $MESA_CACHE is a directory kept between the runs.
set -euo pipefail
# mk-mesa-mac.sh expects to sit next to mesa/ (its patches and redwood-drm)
cp mesa/mk-mesa-mac.sh .
# lavender: Mesa with link-time optimisation and tuned for the Gold cores (A73), where backboardd runs
# tulip: MESA_LTO=thin is for quick test builds (the full LTO link alone takes 3-4 minutes on one core); it keeps
# the machine code of unchanged files
case ${MESA_LTO:-full} in
full) LTO="-Db_lto=true" ;;
thin) LTO="-Db_lto=true -Db_lto_mode=thin -Db_thinlto_cache=true -Db_thinlto_cache_dir=$MESA_CACHE/thinlto" ;;
*) echo "MESA_LTO: full or thin" >&2; exit 1 ;;
esac
sed -i '' "s#--buildtype=release -Db_ndebug=true#--buildtype=release -Db_ndebug=true $LTO -Dc_args=-mcpu=cortex-a73 -Dcpp_args=-mcpu=cortex-a73#" mk-mesa-mac.sh
grep -n "b_lto" mk-mesa-mac.sh
sed -i '' 's/venv\/bin\/pip -q install mako pyyaml packaging/venv\/bin\/pip -q install mako pyyaml packaging meson ninja/' mk-mesa-mac.sh
grep -n "pip -q install" mk-mesa-mac.sh
# tulip: the compilers go through ccache, so that a changed patch rebuilds only what it touches
sed -i '' "s/= \['\$CC/= ['ccache', '\$CC/" mk-mesa-mac.sh
[ "$(grep -c "= \['ccache', '\$CC" mk-mesa-mac.sh)" = 3 ]
# tulip: only the library, not Mesa's own test programs (each of them is an LTO link too)
sed -i '' 's#^ninja -C \$BUILD >#ninja -C $BUILD src/gallium/targets/osmesa/libOSMesa.8.dylib >#' mk-mesa-mac.sh
grep -n "^ninja.*libOSMesa" mk-mesa-mac.sh
export MESA_GEN_CACHE=$MESA_CACHE/gen      # nir-gen-cache.patch
mkdir -p build-mesa "$MESA_CACHE/thinlto"
# the script puts /opt/homebrew's bison first; on Intel Homebrew lives in /usr/local
export PATH="$(brew --prefix bison)/bin:$PATH"
# Mesa's isaspec generator writes the fields of an instruction in the order of a Python set: a fixed seed gives
# the same encoder, and so the same library, every time
export PYTHONHASHSEED=0
ccache -z >/dev/null
bash -x mk-mesa-mac.sh || {
	grep -n -E -B3 -A25 "error:|FAILED:" build-mesa/ninja.log 2>/dev/null | head -150
	tail -20 build-mesa/meson-setup.log 2>/dev/null
	exit 1
}
ccache -s
echo "slowest build steps, seconds:"
awk '!/^#/ { printf "%6.1f %s\n", ($2 - $1) / 1000, $4 }' build-mesa/build-*/.ninja_log | sort -rn > build-mesa/times.txt
head -5 build-mesa/times.txt
du -sh "$MESA_CACHE"/*
ls -la build-mesa/out
# lavender: the unstripped library, for the profiler's offsets (not installed on the phone)
mkdir -p sym
find build-mesa -name libOSMesa.8.dylib -not -path "*/out/*" -exec cp {} sym/ \;
ls -la sym
