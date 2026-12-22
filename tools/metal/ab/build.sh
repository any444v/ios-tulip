#!/bin/bash
# Build abcase (the PC half of the shader comparison) against a Mesa 25.0.7 tree.
# usage: MESA_SRC=/path/mesa-25.0.7 MESA_BUILD=/path/build build.sh
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd); A=$D/../../../userland/lavender-metal/air2rec
LDADD=-lSPIRV-Tools-shared MAIN=$D/abcase.c OUT=$MESA_BUILD/abcase bash "$A/build.sh"
