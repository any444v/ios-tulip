#!/bin/bash
# Build air2rec (AIR -> NIR -> ir3 on the PC, see air2rec.c) against a Mesa 25.0.7 tree with this repo's patches.
# usage: MESA_SRC=/path/mesa-25.0.7 MESA_BUILD=/path/build [OUT=/path/air2rec] [MAIN=other.c] build.sh
set -euo pipefail
M=${MESA_SRC:?}; B=${MESA_BUILD:?}; D=$(cd "$(dirname "$0")" && pwd); OUT=${OUT:-$B/air2rec}; MAIN=${MAIN:-$D/air2rec.c}
O=$OUT.d
mkdir -p "$O"
INC=(-I"$D/../air")
for d in src/freedreno/ir3 src/freedreno src/freedreno/common include src src/compiler/nir src/compiler src/util/format \
	src/compiler/spirv src/freedreno/registers src/freedreno/registers/adreno src/compiler/isaspec src/freedreno/isa; do
	INC+=(-I"$B/$d" -I"$M/$d")
done
FL=(-std=gnu11 -D_GNU_SOURCE -DHAVE_PTHREAD -DHAVE_SECURE_GETENV -DHAVE_STRTOK_R -DHAVE_POSIX_MEMALIGN -DHAVE_ENDIAN_H
	-DHAVE_STRUCT_TIMESPEC -DMESA_DEBUG=1 -DHAVE___BUILTIN_CLZ -DHAVE___BUILTIN_FFS -DHAVE___BUILTIN_POPCOUNT
	-DHAVE___BUILTIN_EXPECT -DHAVE_FUNC_ATTRIBUTE_PACKED -DUSE_GCC_ATOMIC_BUILTINS -g -O1 -Wno-override-init
	-Wno-incompatible-pointer-types-discards-qualifiers)
pids=()
for f in "$MAIN" "$D"/../air/air_*.c; do
	ccache clang "${FL[@]}" "${INC[@]}" -c "$f" -o "$O/$(basename "$f" .c).o" & pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
LIBS=()
for l in libvtn.a libfreedreno_ir3.a libir3decode.a libir3encode.a libfreedreno_common.a libnir.a libcompiler.a \
	libisaspec.a libmesa_util.a libmesa_util_c11.a libmesa_util_sse41.a libblake3.a; do
	LIBS+=("$(find "$B/src" -name "$l" | head -1)")
done
clang++ -o "$OUT" "$O"/*.o -Wl,--start-group "${LIBS[@]}" -Wl,--end-group -lz -lzstd -lpthread -ldl -lm -lexpat ${LDADD:-}
ls -la "$OUT"
