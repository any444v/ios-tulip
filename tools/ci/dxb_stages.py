#!/usr/bin/env python3
"""CI only: split darwin-xnu-build's build.sh into stages ($CI_STAGE), so that the workflow can keep
the results of the slow, rarely changing ones in caches.

  prepare  clone xnu, apply the patches
  tools    host tools (mig, ctfconvert/ctfmerge/ctfdump) -> fakeroot
  headers  AvailabilityVersions, xnu/libsyscall headers, libplatform, libfirehose_kernel -> fakeroot
  (unset)  everything that is still missing, then the kernel

Every build function of build.sh already skips itself when its output is in the fakeroot.
Usage: dxb_stages.py dxb/build.sh
"""
import sys

path = sys.argv[1]
text = open(path).read()

old = """    get_xnu
    patches
    venv
    build_bootstrap_cmds
    build_dtrace
    build_availabilityversions
    xnu_headers
    libsystem_headers
    libsyscall_headers
    build_libplatform
    build_libdispatch
"""
new = """    get_xnu
    # the patches go in once, in the first stage
    if [ ! -f "${WORK_DIR}/.ci_patched" ]; then
        patches
        touch "${WORK_DIR}/.ci_patched"
    fi
    if [ "${CI_STAGE:-}" = prepare ]; then exit 0; fi
    venv
    build_bootstrap_cmds
    build_dtrace
    if [ "${CI_STAGE:-}" = tools ]; then exit 0; fi
    build_availabilityversions
    xnu_headers
    libsystem_headers
    libsyscall_headers
    build_libplatform
    build_libdispatch
    if [ "${CI_STAGE:-}" = headers ]; then exit 0; fi
"""
assert text.count(old) == 1, "build.sh: main() has changed"
text = text.replace(old, new)

# this kernel has no x86_64 slice: do not install the headers twice
old = 'make installhdrs SDKROOT=macosx ARCH_CONFIGS="X86_64 ARM64"'
assert text.count(old) == 1, "build.sh: installhdrs has changed"
text = text.replace(old, 'make installhdrs SDKROOT=macosx ARCH_CONFIGS="ARM64"')

# the tag's commit alone: 18 MB instead of 189 MB (the version banner only needs the tag and its date)
old = 'git clone --branch "${XNU_VERSION}"'
assert text.count(old) == 1, "build.sh: get_xnu has changed"
text = text.replace(old, 'git clone --depth 1 --branch "${XNU_VERSION}"')

open(path, "w").write(text)
