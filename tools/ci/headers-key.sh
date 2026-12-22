#!/bin/bash
# CI only: a hash of everything in the patched xnu tree that the staged headers can depend on: all files
# except the plain sources, iokit/Kernel (its headers are never installed) and the kernel's file lists.
# A patch that only touches those keeps the hash.
#   headers-key.sh XNU_DIR [EXTRA_FILE...]
set -euo pipefail
XNU=$1; shift
{
	(cd "$XNU" && find . -name .git -prune -o -type f \
		! -name '*.c' ! -name '*.cpp' ! -name '*.s' ! -name '*.m' ! -name '*.mm' ! -name '*.md' \
		! -path './iokit/Kernel/*' ! -path './*/conf/files*' -print0 |
		LC_ALL=C sort -z | xargs -0 shasum -a 256)
	for f in "$@"; do shasum -a 256 < "$f"; done
} | shasum -a 256 | cut -c1-40
