#!/bin/bash
# setup.sh IOS_ROOT WORK: what the user space for the phone needs to be built on a Linux PC, without Xcode and Apple's SDK.
# Headers: Darwin's and libc++'s from the zig package (/usr/lib/zig), zlib's from the system, the few of IOKit, Foundation,
# Metal... from inc/ (written by hand). The link stubs are made here from the libraries of your own iOS root (IOS_ROOT, the
# mounted image); they and the Mesa archive stay in WORK and are not part of this repository.
# Needs: clang, lld, llvm, ldid, ccache, meson, ninja, zig, ipsw, bison, flex, uv.
set -e
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$1; W=$(realpath -m "$2"); ZIG=${ZIG:-/usr/lib/zig}
DSC=$ROOT/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64
[ -f "$DSC" ] && [ -n "$2" ] || { sed -n 2,7p "$0"; exit 1; }
mkdir -p "$W"/{dl,lib,sdk/usr/lib,sdk/System/Library,zinc}
ln -sfn "$ZIG/libc/include/any-darwin-any" "$W/sdk/usr/include"; ln -sfn ../../../lib/fw "$W/sdk/System/Library/Frameworks"
cp /usr/include/zlib.h /usr/include/zconf.h "$W/zinc/"; cp /usr/include/zlib_name_mangling.h "$W/zinc/" 2>/dev/null || true
exports() { ipsw dyld macho "$DSC" "$1" --symbols 2>/dev/null | rg -v 'non-external|private' | rg -o '\s(_\S+)\s*$' -r '$1' | sort -u; }
stub() {   # FILE INSTALL_NAME VERSION < symbols
	mkdir -p "$(dirname "$1")"
	awk -v n="$2" -v v="$3" 'BEGIN { printf "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-ios ]\ninstall-name: \047%s\047\ncurrent-version: %s\nexports:\n  - targets: [ arm64-ios ]\n    symbols: [ ", n, v }
		{ printf "%s\047%s\047", (NR > 1 ? ", " : ""), $1 } END { print " ]\n..." }' > "$1"
}
{ exports libc++.1.dylib; exports libc++abi.dylib; } | sort -u | stub "$W/lib/libc++.tbd" /usr/lib/libc++.1.dylib 1300 &
exports libobjc.A.dylib | stub "$W/lib/libobjc.tbd" /usr/lib/libobjc.A.dylib 228 &
exports libz.1.dylib | stub "$W/lib/libz.tbd" /usr/lib/libz.1.dylib 1.2.12 &
for f in Foundation CoreFoundation Metal IOSurface; do
	exports /System/Library/Frameworks/$f.framework/$f | stub "$W/lib/fw/$f.framework/$f.tbd" /System/Library/Frameworks/$f.framework/$f 1 &
done
exports /System/Library/Frameworks/IOKit.framework/Versions/A/IOKit | stub "$W/lib/fw/IOKit.framework/IOKit.tbd" /System/Library/Frameworks/IOKit.framework/Versions/A/IOKit 275 &
wait
# libSystem: zig's stub for macOS under iOS' name, without the parts iOS 16 does not have
python3 -I - "$ZIG/libc/darwin/libSystem.tbd" "$W/lib/libSystem.tbd" <<'P'
import re, sys
s = open(sys.argv[1]).read()
s = s.replace('arm64e-macos, arm64e-maccatalyst', 'arm64-ios').replace('arm64-macos', 'arm64-ios')
bad = ['libsystem_eligibility', 'libsystem_sanitizers', 'libsystem_trial']
docs = [d for d in re.split(r'(?m)^(?=--- !tapi-tbd)', s)
        if not any(re.search(r"install-name:\s+'/usr/lib/system/%s\.dylib'" % b, d) for b in bad)]
s = ''.join(docs)
for b in bad:
    s = re.sub(r"'/usr/lib/system/%s\.dylib',?\s*" % b, '', s)
open(sys.argv[2], 'w').write(s if s.rstrip().endswith('...') else s.rstrip() + '\n...\n')
P
for l in libSystem libc++ libobjc libz; do ln -sfn ../../../lib/$l.tbd "$W/sdk/usr/lib/$l.tbd"; done
[ -x "$W/venv/bin/python" ] || { uv venv -q "$W/venv" && uv pip install -q --python "$W/venv/bin/python" mako pyyaml packaging; }
F=$W/dl/mesa-25.0.7.tar.xz
[ -f "$F" ] || curl -sL --fail -o "$F" https://archive.mesa3d.org/mesa-25.0.7.tar.xz
echo "592272df3cf01e85e7db300c449df5061092574d099da275d19e97ef0510f8a6  $F" | sha256sum -c --quiet
for f in "$W"/lib/*.tbd "$W"/lib/fw/*/*.tbd; do
	[ "$(wc -c < "$f")" -gt 300 ] || { echo "no symbols in $f" >&2; exit 1; }
done
echo "ready: $W"
