/* tulip GPU stage: a metallib's functions through the phone's path (../lvair.c) and ir3 for the Adreno 509, on the PC.
 * usage: air2rec LIB.metallib|FUNCTION.air [-f NAME] [-p] [-r] [-o OUT.nir] [-s ID=VALUE ...]
 *   one line a function: OK name stage instructions registers ..., or FAIL name stage: why
 *   -p prints the NIR, -r the record of what it binds, -o writes the serialized NIR (with -f)
 * Each function runs in a process of its own (an assertion in ir3 ends only that one), 10 s at most. */
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include "compiler/nir/nir_serialize.h"
#include "util/blob.h"
#include "compiler/glsl_types.h"
#include "ir3/ir3_compiler.h"
#include "ir3/ir3_nir.h"
#include "ir3/ir3_shader.h"
#include "common/freedreno_dev_info.h"
#include "../lvmtl.h"
#include "../lvlower.c"
#include "../lvair.c"

static struct lvmtl_spec spec[256];
static unsigned nspec;
static bool print, record;
static const char *out;

static int
one(const struct air_metallib_function *f)
{
   static const char *const stages[] = { "vertex", "fragment", "kernel" };
   struct fd_dev_id id = { .gpu_id = 509 };
   struct ir3_compiler_options copts = { 0 };
   struct ir3_compiler *c = ir3_compiler_create(NULL, &id, fd_dev_info_raw(&id), &copts);
   struct lvmtl_air_info info;
   nir_shader *s = lv_air_lower(f->bitcode, f->bitcode_size, spec, nspec, ir3_get_compiler_options(c), &info);
   if (!s) {
      printf("FAIL %s %s: %s\n", f->name, air_metallib_type_name(f->type), info.error);
      return 1;
   }
   if (record) {
      const struct lvmc_rec *r = &info.rec;
      for (unsigned i = 0; i < r->nbuf; i++)
         printf("  pointer %u: buffer %d\n", i, r->buf[i]);
      for (unsigned i = 0; i < r->ntex; i++)
         printf("  %s %u: texture %d\n", r->tex[i].slot & 0x80 ? "image" : "texture slot", r->tex[i].slot & 0x7f, r->tex[i].metal);
      for (unsigned i = 0; i < r->nsamp; i++) {
         const struct lvmc_emb *e = &r->emb[r->samp[i].emb];
         if (r->samp[i].metal >= 0)
            printf("  sampler slot %u: sampler %d\n", r->samp[i].slot, r->samp[i].metal);
         else
            printf("  sampler slot %u: its own (addr %u %u %u filter %u %u mip %u norm %u cmp %u lod %g..%g)\n", r->samp[i].slot,
                   e->s, e->t, e->r, e->mag, e->min, e->mip, e->norm, e->compare, e->lod_min, e->lod_max);
      }
      for (unsigned i = 0; i < 32; i++) {
         if (info.vary[i])
            printf("  varying %u: %08x\n", i, info.vary[i]);
      }
   }
   if (out) {
      struct blob b;
      blob_init(&b);
      nir_serialize(&b, s, true);
      FILE *o = fopen(out, "wb");
      if (!o || fwrite(b.data, 1, b.size, o) != b.size) {
         perror(out);
         return 2;
      }
      fclose(o);
      blob_finish(&b);
   }
   struct ir3_shader_nir_options no_opts = { 0 };
   ir3_finalize_nir(c, &no_opts, s);
   if (print)
      nir_print_shader(s, stdout);
   struct ir3_shader_options opts = { .api_wavesize = IR3_SINGLE_ONLY, .real_wavesize = IR3_SINGLE_ONLY };
   struct ir3_shader *sh = ir3_shader_from_nir(c, s, &opts, NULL);
   struct ir3_shader_key key = { 0 };
   bool created = false;
   struct ir3_shader_variant *v = ir3_shader_get_variant(sh, &key, false, false, &created);
   if (!v || !v->bin) {
      printf("FAIL %s %s: ir3 has no code for it\n", f->name, stages[info.rec.stage]);
      return 1;
   }
   printf("OK %s %s instrs=%u regs=%u half=%u consts=%u buffers=%u textures=%u samplers=%u pvtmem=%u\n", f->name,
          stages[info.rec.stage], v->info.instrs_count, v->info.max_reg + 1, v->info.max_half_reg + 1, v->constlen,
          info.rec.nbuf, info.rec.ntex, info.rec.nsamp, v->pvtmem_size);
   return 0;
}

int
main(int argc, char **argv)
{
   const char *want = NULL, *path = NULL;
   for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "-p"))
         print = true;
      else if (!strcmp(argv[i], "-r"))
         record = true;
      else if (!strcmp(argv[i], "-f") && i + 1 < argc)
         want = argv[++i];
      else if (!strcmp(argv[i], "-o") && i + 1 < argc)
         out = argv[++i];
      else if (!strcmp(argv[i], "-s") && i + 1 < argc && nspec < 256) {
         char *eq = strchr(argv[++i], '=');
         if (!eq)
            return 2;
         spec[nspec].id = strtoul(argv[i], NULL, 0);
         spec[nspec++].bits = strtoull(eq + 1, NULL, 0);
      } else
         path = argv[i];
   }
   FILE *f = path ? fopen(path, "rb") : NULL;
   if (!f) {
      fprintf(stderr, "usage: air2rec LIB.metallib [-f NAME] [-p] [-r] [-o OUT.nir] [-s ID=VALUE ...]\n");
      return 2;
   }
   fseek(f, 0, SEEK_END);
   const long n = ftell(f);
   fseek(f, 0, SEEK_SET);
   void *data = malloc(n);
   if (fread(data, 1, n, f) != (size_t)n)
      return 2;
   fclose(f);
   struct air_metallib lib;
   const char *err = NULL;
   struct air_metallib_function alone = { .name = path, .bitcode = data, .bitcode_size = n };     /* (lvgame dump) */
   if (n > 4 && *(const uint32_t *)data == 0x0B17C0DE) {
      lib.functions = &alone;
      lib.num_functions = 1;
   } else if (!air_metallib_parse(NULL, data, n, &lib, &err)) {
      fprintf(stderr, "%s: %s\n", path, err);
      return 2;
   }
   glsl_type_singleton_init_or_ref();
   unsigned bad = 0;
   for (unsigned i = 0; i < lib.num_functions; i++) {
      const struct air_metallib_function *fn = &lib.functions[i];
      if (want && strcmp(want, fn->name))
         continue;
      fflush(stdout);
      const pid_t p = fork();
      if (p == 0) {
         prctl(PR_SET_DUMPABLE, 0);     /* (no core file of an assertion) */
         alarm(10);
         const int r = one(fn);
         fflush(stdout);
         _exit(r);
      }
      int st = 0;
      while (waitpid(p, &st, 0) < 0 && errno == EINTR) { }
      if (WIFSIGNALED(st))
         printf("FAIL %s %s: %s\n", fn->name, air_metallib_type_name(fn->type),
                WTERMSIG(st) == SIGALRM ? "more than 10 s" : strsignal(WTERMSIG(st)));
      bad += st != 0;
   }
   return bad != 0;
}
