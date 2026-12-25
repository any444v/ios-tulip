#!/bin/bash
# kernel.sh: the kernel of .github/workflows/xnu-tulip-mixed.yml on a Mac (or a macOS VM) that has the Command Line Tools
# but no Xcode. tools/vmbuild/run.sh copies this repository's part to ~/tulip/fork and calls it.
#   ~/tulip/dxb       the build: sources, objects, headers; kept, so that the next build compiles only what changed
#   ~/tulip/iigobj    *.iig.cpo of a kernel built with Apple's iig, put there by hand: `ar x kernel.development.sweet.a` of a CI
#                     run's artifact. They stay good as long as no patch touches iokit/DriverKit/*.iig
#   ~/tulip/out       the result
set -euo pipefail
W=$HOME/tulip F=$W/fork V=$W/fork/tools/vmbuild
SDK=${SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk}
export KERNEL_CONFIG=${KERNEL_CONFIG:-DEVELOPMENT} MACHINE_CONFIG=SWEET ARCHS=arm64 TOPAZ_MIXED=1 MACOS_VERSION=13.5
export GITHUB_WORKSPACE=$F KDKROOT=$W/no-kdk XCODEBUILD=$V/xcodebuild IIG=$V/iig IIG_SDK=$SDK IIG_OBJECTS=$W/iigobj
# the Command Line Tools know no platform directory; the makefiles only take its name
export PLATFORMPATH=/Platforms/MacOSX.platform
# the banner as in CI
export KERNEL_BUILD_DATE="Mon Aug 14 05:06:07 UTC 2023" KERNEL_BUILD_OBJROOT=xnu-8796.141.3
export CCACHE_DIR=$W/ccache CCACHE_BIN=$W/bin/ccache CCACHE_MAXSIZE=5G
export CCACHE_COMPILERCHECK="string:$(clang --version | head -1)"
export CCACHE=$V/cc
[ "$(ls $IIG_OBJECTS/*.iig.cpo 2>/dev/null | wc -l)" -eq 17 ] || { echo "$IIG_OBJECTS: the 17 *.iig.cpo are missing (see the top of kernel.sh)"; exit 1; }
if grep -lE '^\+\+\+ .*\.iig' $F/xnu/patches-tulip-adapted/*.patch; then echo "a patch changes an .iig file: this needs Apple's iig"; exit 1; fi
T0=$SECONDS
say() { echo "== $((SECONDS - T0)) s: $*"; }

DXB_SHA=663906528d1cd5ea8fde7de6f16de73db9511549 TOPAZ_SHA=e4772911e116ab4ab6c4ac1f38e6106fefe8b483
fetch() { # DIR URL COMMIT
	[ -d "$1/.git" ] && return
	git init -q "$1" && git -C "$1" fetch -q --depth 1 "$2" "$3" && git -C "$1" checkout -q FETCH_HEAD
}
mkdir -p $KDKROOT $W/out $W/bin $W/src
fetch $W/src/dxb https://github.com/blacktop/darwin-xnu-build $DXB_SHA
fetch $W/src/topaz https://github.com/MakrSas/ios-topaz $TOPAZ_SHA
[ -d $W/src/xnu ] || git clone -q --depth 1 --branch $KERNEL_BUILD_OBJROOT https://github.com/apple-oss-distributions/xnu.git $W/src/xnu
if [ ! -x $CCACHE_BIN ]; then
	RUNNER_TEMP=$W/tmp GITHUB_PATH=/dev/null GITHUB_ENV=/dev/null bash -c \
		'mkdir -p $RUNNER_TEMP; "$0" "$1" 5G vm' $F/tools/ci/get-ccache.sh $CCACHE_DIR
	cp $W/tmp/ccache-bin/ccache $CCACHE_BIN
fi

# 1. a fresh patched tree, only when a patch or a script changed
key=$(cd $F && find xnu/patches-tulip-adapted tools/tulip_diag_inject.py tools/ci/dxb_stages.py tools/vmbuild/kernel.sh -type f -print0 |
	LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -c1-40)
if [ "$(cat $W/dxb/.key 2>/dev/null)" != "$key" ]; then
	P=$W/prep; rm -rf $P; mkdir -p $P $W/dxb
	cp -cR $W/src/dxb/. $P/; rm -rf $P/.git
	cp -cR $W/src/xnu $P/xnu
	cp $W/src/topaz/xnu/patches/*.patch $W/src/topaz/xnu/patches/*.sh $P/patches/
	cp $F/xnu/patches-tulip-adapted/*.patch $P/patches/
	python3 $F/tools/ci/dxb_stages.py $P/build.sh
	python3 - $P/build.sh <<'PY'
import sys
p = sys.argv[1]; t = open(p).read()
def sub(old, new, count=1):
    global t
    assert t.count(old) >= 1, old
    t = t.replace(old, new) if count == 0 else t.replace(old, new, count)
# as in the workflow
sub('        cd "${WORK_DIR}"', '        python3 "${GITHUB_WORKSPACE}/tools/tulip_diag_inject.py" || exit 1\n        cd "${WORK_DIR}"')
old = 'warning "Skipping patch ${PATCH}'
assert t.count(old) == 1
sub(old, '[[ $(basename "$PATCH") != [0-9]* ]] || { echo "patch does not apply: $PATCH: $APPLY_CHECK"; exit 1; }\n                ' + old)
sub('ARCHS="x86_64 arm64e" VALID_ARCHS="x86_64 arm64e"', 'ARCHS="arm64" VALID_ARCHS="arm64" OTHER_CFLAGS="-mkernel -nostdinc -Wno-packed -mcpu=cortex-a53"')
# for the Command Line Tools
sub('            xcodebuild ', '            "${XCODEBUILD}" ', 0)
sub('install_deps() {', 'install_deps() {\n    return 0')
# (nothing uses the type data, the debug bundle and the library)
sub('make install -j8 VERBOSE=YES', 'make install -j6 VERBOSE=YES DO_CTFMERGE=0 BUILD_DSYM=0 BUILD_STATIC_LINK=0', 0)
sub('SDKROOT=macosx ', 'SDKROOT="${SDKROOT_PATH:-macosx}" ', 0)
open(p, "w").write(t)
PY
	# the banner names CI's user, not the one here
	sed -i '' 's/`whoami`/"runner\\n"/' $P/xnu/config/newvers.pl
	(cd $P && CI_STAGE=prepare bash build.sh > $W/prepare.log 2>&1 < /dev/null) || { tail -30 $W/prepare.log; exit 1; }
	grep -c 'Applying patch' $W/prepare.log | sed 's/$/ patches applied/'
	# into the build's tree: a file keeps its time unless its content changed
	python3 $V/sync.py $P $W/dxb
	rm -rf $P
	echo $key > $W/dxb/.key
	say "sources patched"
fi

# 2. the headers again when one of theirs changed; all from the start when a stand-in or the compiler changed
cd $W/dxb
vm=$( (cat $V/iig $V/xcodebuild $V/cc; echo $SDK; clang --version) | shasum | cut -c1-40)
[ "$(cat .vm 2>/dev/null)" = "$vm" ] || rm -rf build fakeroot .hdr
echo $vm > .vm
hdr=$($F/tools/ci/headers-key.sh xnu)
[ "$(cat .hdr 2>/dev/null)" = "$hdr" ] || rm -f fakeroot/.xnu_headers_installed
export SDKROOT_PATH=$SDK
CI_STAGE=headers bash build.sh > $W/headers.log 2>&1 < /dev/null || { tail -40 $W/headers.log; exit 1; }
echo $hdr > .hdr
say "host tools and headers there"

# 3. the kernel; make goes by the files' times
K=kernel.$(echo $KERNEL_CONFIG | tr A-Z a-z).sweet
rm -f build/xnu.obj/$K
$CCACHE_BIN -z > /dev/null
bash build.sh > $W/build.log 2>&1 < /dev/null || { grep -aE 'error:|Error [0-9]|Undefined|not found' $W/build.log | grep -av 'Error 0' | head -30; exit 1; }
echo "$($CCACHE_BIN --print-stats | awk '/^(direct_cache_hit|preprocessed_cache_hit)/{h+=$2}/^cache_miss/{m+=$2}END{print h+m+0, "files compiled,", h+0, "of them from the cache"}')"
[ -s build/xnu.obj/${KERNEL_CONFIG}_ARM64_SWEET/$K ] || { echo "no kernel there; the end of ~/tulip/build.log:"; tail -5 $W/build.log | cut -c1-300; exit 1; }
rm -rf $W/out/*; cp build/xnu.obj/*_SWEET/$K build/xnu.obj/*_SWEET/$K.unstripped $W/out/
say "done: $(ls -la $W/out/$K | awk '{print $5}') bytes"
