#!/bin/bash
# run.sh HOST OUTDIR: build the kernel of this checkout on HOST (an ssh name of a Mac or macOS VM, see kernel.sh); the
# kernel's files -> OUTDIR. From nothing 5.5 minutes (4 cores), after a small patch 1.
set -euo pipefail
H=$1 O=$(realpath -m "$2"); cd "$(dirname "$0")/../.."
tar cf - xnu/patches-tulip-adapted tools/tulip_diag_inject.py tools/ci tools/vmbuild |
	ssh -o BatchMode=yes "$H" 'mkdir -p ~/tulip && cd ~/tulip && rm -rf fork.new && mkdir fork.new && tar xf - -C fork.new && rm -rf fork && mv fork.new fork'
ssh -o BatchMode=yes -o ServerAliveInterval=30 "$H" "KERNEL_CONFIG=${KERNEL_CONFIG:-DEVELOPMENT} bash ~/tulip/fork/tools/vmbuild/kernel.sh"
mkdir -p "$O"
ssh -o BatchMode=yes "$H" 'tar cf - -C ~/tulip/out .' | tar xf - -C "$O"
ls -la "$O"
