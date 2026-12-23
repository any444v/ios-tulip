#!/usr/bin/env python3
"""lavender METAL-PLAN stage 3: the Mesa patch that builds lvmtl.c (+ lvmtl.h, lvlower.c) into libOSMesa.8.dylib.
tulip: with it lvair.c and the AIR front end (air/, from hakios): Metal's shaders translated on the phone.

usage: mkpatch.py > work/mesa/osmesa-zlvmetal.patch   (named to apply after the base's osmesa patches)
"""
import os

here = os.path.dirname(os.path.abspath(__file__))
out = []
air = sorted("air/" + n for n in os.listdir(os.path.join(here, "air")) if n.endswith((".c", ".h")))
a5xx = ["a5xx/" + n for n in ("lv5.c", "lv5.h", "lv5check.c")]         # the draws' own command layer, a part of the driver
for name in ["lvmtl.h", "lvmtl.c", "lvlower.c", "lvair.c", "lvpvrtc.c"] + air + a5xx:
    lines = open(os.path.join(here, name), newline="").read().replace("\r\n", "\n").split("\n")
    if lines[-1] == "":
        lines.pop()
    out.append("--- /dev/null")
    out.append(f"+++ b/src/gallium/{'drivers/freedreno' if name in a5xx else 'targets/osmesa'}/{name}")
    out.append(f"@@ -0,0 +1,{len(lines)} @@")
    out += ["+" + l for l in lines]
sources = "\n".join(f"+  '{n}'," for n in air if n.endswith(".c"))
out += ("""--- a/src/gallium/targets/osmesa/meson.build
+++ b/src/gallium/targets/osmesa/meson.build
@@ -25,11 +25,@NEW@ @@
 libosmesa = shared_library(
   osmesa_lib_name,
-  'osmesa_target.c',
+  'osmesa_target.c', 'lvmtl.c',
@AIR@
   gnu_symbol_visibility : 'hidden',
   link_args : [ld_args_gc_sections, osmesa_link_args],
   vs_module_defs : osmesa_def,
   include_directories : [
     inc_include, inc_src, inc_gallium, inc_gallium_aux, inc_gallium_winsys,
-    inc_gallium_drivers,
+    inc_gallium_drivers, inc_nir, inc_compiler,
   ],
   link_depends : osmesa_link_deps,
""".replace("@AIR@", sources).replace("@NEW@", str(11 + sources.count("\n") + 1))).rstrip("\n").split("\n")
out += """--- a/src/gallium/drivers/freedreno/meson.build
+++ b/src/gallium/drivers/freedreno/meson.build
@@ -160,8 +160,10 @@
   'a5xx/fd5_screen.h',
   'a5xx/fd5_texture.c',
   'a5xx/fd5_texture.h',
   'a5xx/fd5_zsa.c',
   'a5xx/fd5_zsa.h',
+  'a5xx/lv5.c',
+  'a5xx/lv5.h',
   'a6xx/fd6_barrier.cc',
   'a6xx/fd6_barrier.h',
   'a6xx/fd6_blend.cc',
""".rstrip("\n").split("\n")
print("\n".join(out))
