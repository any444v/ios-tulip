/* lavender METAL-PLAN stage 3: offline SPIR-V (Iridium output of a metallib) -> NIR -> ir3 for Adreno 512.
 * usage: spv2ir3 file.spv entry v|f|k [-m] [-p] [-o out.nir] [-s id=value ...]
 *   -p prints the final NIR (IR3_SHADER_DEBUG=disasm for the code); -o writes the NIR after our lowering (before
 *   ir3_finalize_nir: nir_serialize); -s sets a specialization constant (value: 64-bit bit pattern, hex or decimal).
 * build: userland/metal/spv2ir3/build.sh (against a configured Mesa 25.0.x build tree)
 * The lowering is ../lvlower.c (shared with lvmtl.c on the phone). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "compiler/nir/nir_serialize.h"
#include "util/blob.h"
#include "compiler/glsl_types.h"
#include "ir3/ir3_compiler.h"
#include "ir3/ir3_nir.h"
#include "ir3/ir3_shader.h"
#include "common/freedreno_dev_info.h"
#include "../lvlower.c"

int
main(int argc, char **argv)
{
   if (argc < 4) {
      fprintf(stderr, "usage: %s file.spv entry v|f [-p]\n", argv[0]);
      return 2;
   }
   bool print = false;
   const char *out = NULL;
   struct nir_spirv_specialization spec[1027];
   unsigned nspec = 0;
   int pack = 0;   /* -m: pack the slots as on the phone (lvmtl_shader_spirv2) */
   for (int i = 4; i < argc; i++) {
      if (!strcmp(argv[i], "-m"))
         pack = 1;
      else if (!strcmp(argv[i], "-p"))
         print = true;
      else if (!strcmp(argv[i], "-o") && i + 1 < argc)
         out = argv[++i];
      else if (!strcmp(argv[i], "-s") && i + 1 < argc && nspec < 1024) {
         char *eq = strchr(argv[++i], '=');
         if (!eq) return 2;
         memset(&spec[nspec], 0, sizeof(spec[nspec]));
         spec[nspec].id = strtoul(argv[i], NULL, 0);
         spec[nspec].value.u64 = strtoull(eq + 1, NULL, 0);
         nspec++;
      }
   }
   /* a kernel's threadgroup size is SpecIds 0-2 (the phone sets it per dispatch); 0 would divide by zero in ir3 */
   if (argv[3][0] == 'k') {
      bool has = false;
      for (unsigned i = 0; i < nspec; i++)
         has |= spec[i].id == 0;
      for (unsigned i = 0; !has && i < 3; i++) {
         memset(&spec[nspec], 0, sizeof(spec[nspec]));
         spec[nspec].id = i;
         spec[nspec++].value.u64 = i < 2 ? 8 : 1;
      }
   }
   FILE *f = fopen(argv[1], "rb");
   if (!f) { perror(argv[1]); return 2; }
   fseek(f, 0, SEEK_END);
   long n = ftell(f);
   fseek(f, 0, SEEK_SET);
   uint32_t *words = malloc(n);
   if (fread(words, 1, n, f) != (size_t)n) return 2;
   fclose(f);
   gl_shader_stage stage = argv[3][0] == 'v' ? MESA_SHADER_VERTEX : argv[3][0] == 'k' ? MESA_SHADER_COMPUTE : MESA_SHADER_FRAGMENT;

   glsl_type_singleton_init_or_ref();
   struct fd_dev_id id = { .gpu_id = 512 };
   struct ir3_compiler_options copts = { 0 };
   struct ir3_compiler *c = ir3_compiler_create(NULL, &id, fd_dev_info_raw(&id), &copts);
   if (!c) { fprintf(stderr, "no compiler\n"); return 2; }

   struct lv_slotmap map;
   nir_shader *s = lv_spirv_lower_map(words, n / 4, stage, argv[2], spec, nspec, ir3_get_compiler_options(c),
                                      pack ? &map : NULL);
   if (!s) { fprintf(stderr, "FAIL spirv_to_nir\n"); return 1; }

   if (out) {
      struct blob b;
      blob_init(&b);
      nir_serialize(&b, s, true);
      FILE *o = fopen(out, "wb");
      if (!o || fwrite(b.data, 1, b.size, o) != b.size) { perror(out); return 2; }
      fclose(o);
      blob_finish(&b);
   }

   struct ir3_shader_nir_options no_opts = { 0 };
   ir3_finalize_nir(c, &no_opts, s);
   if (print)
      nir_print_shader(s, stderr);

   struct ir3_shader_options opts = { .api_wavesize = IR3_SINGLE_ONLY, .real_wavesize = IR3_SINGLE_ONLY };
   struct ir3_shader *sh = ir3_shader_from_nir(c, s, &opts, NULL);
   struct ir3_shader_key key = { 0 };
   bool created = false;
   struct ir3_shader_variant *var = ir3_shader_get_variant(sh, &key, false, false, &created);
   if (!var || !var->bin) { fprintf(stderr, "FAIL ir3 %s\n", argv[2]); return 1; }
   printf("OK %s instrs=%u regs=%u half=%u consts=%u\n", argv[2], var->info.instrs_count,
          var->info.max_reg + 1, var->info.max_half_reg + 1, var->constlen);
   return 0;
}
