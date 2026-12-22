/* tulip GPU stage: both makes of one Metal function, ready for lvab (the phone) to run side by side.
 * usage: abcase LIB.metallib LIB.spv FUNCTION OUT NBUF SCALE [-s ID=VALUE ...]
 *   A: Iridium's SPIR-V (mtl2spv) through lvlower.c, B: the AIR through lvair.c. A vertex function becomes a kernel
 *   that runs it for 48 vertices and writes its outputs into Metal buffer 31; a fragment function gets a vertex shader
 *   that draws one big triangle with a different slope in every component of its inputs (OUT.q).
 *   NBUF: how many pointers A's record has. SCALE: of the inputs' values.
 *   writes OUT.a, OUT.b (serialized NIR), OUT.r (B's record), OUT.m (A's slot map); the arguments' reflection and
 *   the stage (0-2) go to stdout. Build: build.sh (as ../../../userland/lavender-metal/air2rec) */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>
#include "compiler/nir/nir_serialize.h"
#include "util/blob.h"
#include "compiler/glsl_types.h"
#include "ir3/ir3_compiler.h"
#include "ir3/ir3_nir.h"
#include "ir3/ir3_shader.h"
#include "common/freedreno_dev_info.h"
#include "../../../userland/lavender-metal/lvmtl.h"
#include "../../../userland/lavender-metal/lvlower.c"
#include "../../../userland/lavender-metal/lvair.c"
#include "../../../userland/lavender-metal/air/air_module.h"

#define VERTS 16
#define INSTS 3
#define SLOTS 34                /* position, then the varyings by Iridium's location */

static struct ir3_compiler *comp;

static const char *
str(const struct air_md *n, unsigned i)
{
   return n && i < n->num_ops && n->ops[i] && n->ops[i]->kind == AIR_MD_STRING ? air_md_string(n->ops[i]) : NULL;
}

/* what the stages exchange, in AIR's order: Iridium's location of each varying, and its place in B */
struct vary {
   const char *name;            /* its link name; NULL: a builtin output */
   unsigned loc, b_slot;
};

static unsigned
varyings(const struct air_module *m, bool fs, struct vary *v, unsigned max)
{
   const struct air_md *entry = NULL;
   for (unsigned i = 0; i < m->num_named_md; i++) {
      if (!strcmp(m->named_md[i].name, fs ? "air.fragment" : "air.vertex") && m->named_md[i].num_ops)
         entry = m->named_md[i].ops[0];
   }
   const struct air_md *list = entry && entry->num_ops > 2 ? entry->ops[fs ? 2 : 1] : NULL;
   unsigned n = 0, at = 0, slot = VARYING_SLOT_VAR0;
   for (unsigned i = 0; list && i < list->num_ops && n < max; i++) {
      const struct air_md *e = list->ops[i];
      const char *name = NULL;
      bool pos = false, vary = false;
      unsigned builtin = 0;
      for (unsigned k = 0; e && k < e->num_ops; k++) {
         const char *s = str(e, k);
         if (!s)
            continue;
         pos |= !strcmp(s, "air.position");
         if (!strcmp(s, fs ? "air.fragment_input" : "air.vertex_output")) {
            vary = true;
            name = str(e, k + 1);
         }
         builtin = !strcmp(s, "air.point_size") ? VARYING_SLOT_PSIZ :
                   !strcmp(s, "air.render_target_array_index") ? VARYING_SLOT_LAYER :
                   !strcmp(s, "air.viewport_array_index") ? VARYING_SLOT_VIEWPORT :
                   !strcmp(s, "air.clip_distance") ? AIR_CLIP_VARYING0 : builtin;
      }
      if (pos || (fs && !vary))
         continue;
      v[n].name = name;
      v[n].b_slot = vary ? slot++ : builtin;
      v[n].loc = at++;
      if (name && !strncmp(name, "user(locn", 9))
         v[n].loc = strtoul(name + 9, NULL, 10);
      n++;
   }
   return n;
}

struct tocs {
   unsigned nbuf;
   uint8_t to[128];             /* gl_varying_slot -> output slot, 0xff: not looked at */
   nir_def *slot, *off, *vid, *iid;
};

static bool
tocs(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   struct tocs *t = data;
   b->cursor = nir_before_instr(&in->instr);
   nir_def *v[4];
   switch (in->intrinsic) {
   case nir_intrinsic_load_vertex_id:
   case nir_intrinsic_load_vertex_id_zero_base:
      nir_def_replace(&in->def, t->vid);
      return true;
   case nir_intrinsic_load_instance_id:
      nir_def_replace(&in->def, t->iid);
      return true;
   case nir_intrinsic_load_first_vertex:
   case nir_intrinsic_load_base_vertex:
   case nir_intrinsic_load_base_instance:
      nir_def_replace(&in->def, nir_imm_int(b, 0));
      return true;
   case nir_intrinsic_load_input: {
      const nir_io_semantics sem = nir_intrinsic_io_semantics(in);
      const bool fl = nir_alu_type_get_base_type(nir_intrinsic_dest_type(in)) == nir_type_float;
      const unsigned at = sem.location - VERT_ATTRIB_GENERIC0;
      for (unsigned i = 0; i < in->def.num_components; i++) {
         const unsigned c = nir_intrinsic_component(in) + i;
         if (fl) {
            nir_def *k = nir_iand_imm(b, nir_imul_imm(b, nir_iadd_imm(b, t->vid, 1 + at * 4 + c), 2654435761u >> 8), 0x3ff);
            v[i] = nir_fmul_imm(b, nir_u2f32(b, k), 1.0 / 1024);
         } else {
            v[i] = nir_iand_imm(b, nir_iadd_imm(b, t->vid, at + c), 3);
         }
         if (in->def.bit_size == 16)
            v[i] = fl ? nir_f2f16(b, v[i]) : nir_u2u16(b, v[i]);
      }
      nir_def_replace(&in->def, nir_vec(b, v, in->def.num_components));
      return true;
   }
   case nir_intrinsic_store_output: {
      const nir_io_semantics sem = nir_intrinsic_io_semantics(in);
      const unsigned s = sem.location < 128 ? t->to[sem.location] : 0xff;
      nir_def *x = in->src[0].ssa;
      if (s != 0xff && s < SLOTS) {
         if (x->bit_size == 16)
            x = nir_f2f32(b, x);
         for (unsigned c = 0; c < x->num_components; c++) {
            if (!(nir_intrinsic_write_mask(in) & (1u << c)))
               continue;
            /* (a clip distance no plane has: only the new path writes it) */
            const nir_scalar k = nir_scalar_chase_movs(nir_get_scalar(x, c));
            if (sem.location == AIR_CLIP_VARYING0 && nir_scalar_is_const(k) && nir_scalar_as_float(k) == 1.0)
               continue;
            /* (the old path has clip distance n in the slot n further on, the new one four to a slot) */
            const unsigned n = sem.num_slots > 1 && nir_src_is_const(in->src[1]) ? nir_src_as_uint(in->src[1]) : 0;
            const unsigned at = 4 * (nir_intrinsic_component(in) + c + n) + 16 * s;
            nir_store_ssbo(b, nir_channel(b, x, c), t->slot, nir_iadd_imm(b, t->off, at), .write_mask = 1, .align_mul = 4,
                           .align_offset = 0);
         }
      }
      nir_instr_remove(&in->instr);
      return true;
   }
   default:
      return false;
   }
}

static void
vs_to_cs(nir_shader *s, unsigned nbuf, struct tocs *t)
{
   s->info.stage = MESA_SHADER_COMPUTE;
   memset(&s->info.cs, 0, sizeof(s->info.cs));
   s->info.workgroup_size[0] = VERTS * INSTS;
   s->info.workgroup_size[1] = s->info.workgroup_size[2] = 1;
   s->info.workgroup_size_variable = false;
   s->info.inputs_read = s->info.outputs_written = 0;
   nir_foreach_variable_with_modes_safe(v, s, nir_var_shader_in | nir_var_shader_out)
      exec_node_remove(&v->node);
   nir_function_impl *impl = nir_shader_get_entrypoint(s);
   nir_builder b = nir_builder_at(nir_before_impl(impl));
   nir_def *i = nir_channel(&b, nir_load_local_invocation_id(&b), 0);
   nir_def *p = nir_load_ubo(&b, 1, 64, nir_imm_int(&b, 1), nir_imm_int(&b, 8 * nbuf), .align_mul = 8, .align_offset = 0,
                             .range_base = 8 * nbuf, .range = 8);
   t->slot = nir_unpack_64_2x32_split_y(&b, p);
   t->off = nir_iadd(&b, nir_unpack_64_2x32_split_x(&b, p), nir_imul_imm(&b, i, 16 * SLOTS));
   t->vid = nir_iand_imm(&b, i, VERTS - 1);
   t->iid = nir_udiv_imm(&b, i, VERTS);
   nir_shader_intrinsics_pass(s, tocs, nir_metadata_none, t);
   nir_opt_dce(s);
   nir_shader_gather_info(s, impl);
}

/* lvab reads four attachments back: what the function leaves alone would be whatever was in memory */
static void
fill_outputs(nir_shader *s)
{
   nir_function_impl *impl = nir_shader_get_entrypoint(s);
   nir_builder b = nir_builder_at(nir_after_impl(impl));
   uint8_t has[4] = { 0 };
   nir_foreach_block_safe(block, impl) {
      nir_foreach_instr_safe(instr, block) {
         nir_intrinsic_instr *in = instr->type == nir_instr_type_intrinsic ? nir_instr_as_intrinsic(instr) : NULL;
         if (!in || in->intrinsic != nir_intrinsic_store_output)
            continue;
         const unsigned l = nir_intrinsic_io_semantics(in).location;
         const unsigned n = l == FRAG_RESULT_COLOR ? 0 : l - FRAG_RESULT_DATA0;
         if (n >= 4)
            continue;
         nir_def *v = in->src[0].ssa;
         has[n] = 15;
         if (nir_intrinsic_component(in) != 0 || nir_intrinsic_write_mask(in) != BITFIELD_MASK(v->num_components)) {
            fprintf(stderr, "abcase: a colour written in parts\n");
            exit(1);
         }
         if (v->num_components < 4) {
            b.cursor = nir_before_instr(instr);
            nir_src_rewrite(&in->src[0], nir_pad_vector_imm_int(&b, v, 0, 4));
            in->num_components = 4;
            nir_intrinsic_set_write_mask(in, 15);
         }
      }
   }
   b.cursor = nir_after_impl(impl);
   for (unsigned i = 0; i < 4; i++) {
      if (has[i])
         continue;
      const nir_io_semantics sem = { .location = FRAG_RESULT_DATA0 + i, .num_slots = 1 };
      nir_store_output(&b, nir_imm_zero(&b, 4, 32), nir_imm_int(&b, 0), .base = s->num_outputs++, .write_mask = 15,
                       .src_type = nir_type_float32, .io_semantics = sem);
   }
   nir_shader_gather_info(s, impl);
}

struct reads {
   uint32_t locs, ints;
};

static bool
reads(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   struct reads *r = data;
   if (in->intrinsic != nir_intrinsic_load_input && in->intrinsic != nir_intrinsic_load_interpolated_input)
      return false;
   const nir_io_semantics sem = nir_intrinsic_io_semantics(in);
   if (sem.location < VARYING_SLOT_VAR0 || sem.location >= VARYING_SLOT_VAR0 + 32)
      return false;
   r->locs |= 1u << (sem.location - VARYING_SLOT_VAR0);
   if (in->intrinsic == nir_intrinsic_load_input &&
       nir_alu_type_get_base_type(nir_intrinsic_dest_type(in)) != nir_type_float)
      r->ints |= 1u << (sem.location - VARYING_SLOT_VAR0);
   return false;
}

static nir_shader *
quad(const struct reads *r, float scale)
{
   nir_builder bb = nir_builder_init_simple_shader(MESA_SHADER_VERTEX, ir3_get_compiler_options(comp), "quad"), *b = &bb;
   nir_def *id = nir_load_vertex_id(b);
   nir_def *x = nir_bcsel(b, nir_ieq_imm(b, id, 1), nir_imm_float(b, 3), nir_imm_float(b, -1));
   nir_def *y = nir_bcsel(b, nir_ieq_imm(b, id, 2), nir_imm_float(b, 3), nir_imm_float(b, -1));
   nir_def *w = nir_fadd_imm(b, nir_fmul_imm(b, nir_u2f32(b, id), 0.25), 1);
   nir_variable *v = nir_create_variable_with_location(b->shader, nir_var_shader_out, VARYING_SLOT_POS, glsl_vec4_type());
   nir_store_var(b, v, nir_vec4(b, nir_fmul(b, x, w), nir_fmul(b, y, w), nir_fmul_imm(b, w, 0.5), w), 15);
   u_foreach_bit(l, r->locs) {
      const bool in = r->ints & (1u << l);
      nir_def *c[4];
      for (unsigned i = 0; i < 4; i++) {
         const unsigned k = l * 4 + i;
         if (in) {
            c[i] = nir_imm_int(b, (l + i) & 3);
            continue;
         }
         /* (x and y run over -1..1 on the screen: values of 0..1, every component with its own slopes) */
         const float a = 0.3f + 0.1f * (float)(k * 7 % 5);
         const float sx = (i & 1 ? 0.04f : 0.2f) + 0.03f * (float)(k * 5 % 4), sy = (i & 1 ? 0.2f : 0.04f) + 0.03f * (float)(k * 3 % 4);
         c[i] = nir_fmul_imm(b, nir_fadd_imm(b, nir_fadd(b, nir_fmul_imm(b, x, sx), nir_fmul_imm(b, y, -sy)), a), scale);
      }
      v = nir_create_variable_with_location(b->shader, nir_var_shader_out, VARYING_SLOT_VAR0 + l,
                                            in ? glsl_vector_type(GLSL_TYPE_INT, 4) : glsl_vec4_type());
      if (in)
         v->data.interpolation = INTERP_MODE_FLAT;
      nir_store_var(b, v, nir_vec(b, c, 4), 15);
   }
   struct lv_slotmap map;
   lv_lower_tail(b->shader, MESA_SHADER_VERTEX, &map, true, 0);
   return b->shader;
}

static void
save(const char *out, const char *ext, const void *d, size_t n)
{
   char p[1024];
   snprintf(p, sizeof(p), "%s.%s", out, ext);
   FILE *f = fopen(p, "wb");
   if (!f || fwrite(d, 1, n, f) != n || fclose(f)) {
      perror(p);
      exit(2);
   }
}

/* writes it, and lets ir3 (its assertions are on here, not on the phone) see what the phone's will get */
static void
finish(nir_shader *s, const char *out, const char *ext)
{
   struct blob bl;
   blob_init(&bl);
   nir_serialize(&bl, s, true);
   save(out, ext, bl.data, bl.size);
   struct ir3_shader_nir_options no_opts = { 0 };
   ir3_finalize_nir(comp, &no_opts, s);
   struct ir3_shader_options opts = { .api_wavesize = IR3_SINGLE_ONLY, .real_wavesize = IR3_SINGLE_ONLY };
   struct ir3_shader *sh = ir3_shader_from_nir(comp, s, &opts, NULL);
   struct ir3_shader_key key = { 0 };
   bool created = false;
   struct ir3_shader_variant *v = ir3_shader_get_variant(sh, &key, false, false, &created);
   if (!v || !v->bin) {
      fprintf(stderr, "abcase: ir3 has no code for %s\n", ext);
      exit(1);
   }
   fprintf(stderr, "abcase: %s %u instructions\n", ext, v->info.instrs_count);
}

static void *
load(const char *path, size_t *n)
{
   FILE *f = fopen(path, "rb");
   if (!f) {
      perror(path);
      exit(2);
   }
   fseek(f, 0, SEEK_END);
   *n = ftell(f);
   fseek(f, 0, SEEK_SET);
   void *d = malloc(*n);
   if (fread(d, 1, *n, f) != *n)
      exit(2);
   fclose(f);
   return d;
}

static bool
dimensions(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   unsigned *n = data;
   if (in->intrinsic == nir_intrinsic_load_local_invocation_index)
      *n = 3;
   else if (in->intrinsic == nir_intrinsic_load_workgroup_id || in->intrinsic == nir_intrinsic_load_local_invocation_id ||
            in->intrinsic == nir_intrinsic_load_global_invocation_id)
      *n = MAX2(*n, util_last_bit(nir_def_components_read(&in->def)));
   return false;
}

int
main(int argc, char **argv)
{
   if (argc < 7) {
      fprintf(stderr, "usage: abcase LIB.metallib LIB.spv FUNCTION OUT NBUF SCALE [-s ID=VALUE ...]\n");
      return 2;
   }
   prctl(PR_SET_DUMPABLE, 0);
   alarm(40);
   const char *out = argv[4];
   const unsigned nbuf = atoi(argv[5]);
   struct lvmtl_spec spec[64];
   struct nir_spirv_specialization sp[64];
   unsigned nspec = 0;
   memset(sp, 0, sizeof(sp));
   for (int i = 7; i < argc; i++) {
      char *eq = !strcmp(argv[i], "-s") && i + 1 < argc ? strchr(argv[++i], '=') : NULL;
      if (!eq || nspec == 64)
         return 2;
      sp[nspec].id = spec[nspec].id = strtoul(argv[i], NULL, 0);
      sp[nspec].value.u64 = spec[nspec].bits = strtoull(eq + 1, NULL, 0);
      nspec++;
   }
   size_t nl, nw;
   const void *ld = load(argv[1], &nl);
   const uint32_t *words = load(argv[2], &nw);
   struct air_metallib lib;
   const char *err = NULL;
   if (!air_metallib_parse(NULL, ld, nl, &lib, &err)) {
      fprintf(stderr, "abcase: %s\n", err);
      return 2;
   }
   const struct air_metallib_function *f = NULL;
   for (unsigned i = 0; i < lib.num_functions && !f; i++)
      f = !strcmp(lib.functions[i].name, argv[3]) ? &lib.functions[i] : NULL;
   if (!f) {
      fprintf(stderr, "abcase: no function %s\n", argv[3]);
      return 2;
   }
   glsl_type_singleton_init_or_ref();
   struct fd_dev_id id = { .gpu_id = 509 };
   struct ir3_compiler_options copts = { 0 };
   comp = ir3_compiler_create(NULL, &id, fd_dev_info_raw(&id), &copts);
   const nir_shader_compiler_options *no = ir3_get_compiler_options(comp);

   static struct lvmtl_air_info info;
   nir_shader *b = lv_air_lower(f->bitcode, f->bitcode_size, spec, nspec, no, &info);
   if (!b) {
      fprintf(stderr, "abcase: B: %s\n", info.error);
      return 1;
   }
   const unsigned stage = info.rec.stage;
   static struct lv_slotmap map;
   nir_shader *a = lv_spirv_lower_map(words, nw / 4, b->info.stage, argv[3], sp, nspec, no, &map);
   if (!a) {
      fprintf(stderr, "abcase: A: no NIR\n");
      return 1;
   }
   struct air_module *m = air_module_read(NULL, f->bitcode, f->bitcode_size, &err);
   struct vary v[40];
   const unsigned nv = stage < 2 ? varyings(m, stage == 1, v, 40) : 0;
   if (stage == 0) {
      struct tocs ta = { .nbuf = nbuf }, tb = { .nbuf = info.rec.nbuf };
      memset(ta.to, 0xff, sizeof(ta.to));
      memset(tb.to, 0xff, sizeof(tb.to));
      ta.to[VARYING_SLOT_POS] = tb.to[VARYING_SLOT_POS] = 0;
      for (unsigned i = 0; i < nv; i++) {
         if (v[i].loc < 32)
            ta.to[VARYING_SLOT_VAR0 + v[i].loc] = tb.to[v[i].b_slot] = 1 + v[i].loc;
         if (v[i].b_slot == AIR_CLIP_VARYING0)
            tb.to[AIR_CLIP_VARYING0 + 1] = 2 + v[i].loc;
      }
      vs_to_cs(a, nbuf, &ta);
      vs_to_cs(b, info.rec.nbuf, &tb);
   } else if (stage == 1) {
      uint32_t at[32] = { 0 };
      for (unsigned i = 0; i < nv; i++) {
         if (v[i].loc < 32 && v[i].name)
            at[v[i].loc] = lv_air_name(v[i].name);
      }
      lv_air_link_stages(b, at, info.vary);
      struct reads r = { 0 };
      nir_shader_intrinsics_pass(a, reads, nir_metadata_all, &r);
      nir_shader_intrinsics_pass(b, reads, nir_metadata_all, &r);
      fill_outputs(a);
      fill_outputs(b);
      finish(quad(&r, strtof(argv[6], NULL)), out, "q");
   }
   finish(a, out, "a");
   finish(b, out, "b");
   save(out, "r", &info.rec, sizeof(info.rec));
   save(out, "m", &map, sizeof(map));
   /* how many of its position's parts a kernel looks at: threads it cannot tell apart would race for the same memory */
   unsigned dims = 0;
   if (stage == 2)
      nir_shader_intrinsics_pass(b, dimensions, nir_metadata_all, &dims);
   const char *text = NULL;
   if (air_module_reflection(NULL, f->bitcode, f->bitcode_size, &text, &err) < 0)
      return 1;
   printf("stage\t%u\t%u\t%u\n%s", stage, info.tgargs, dims, text);
   return 0;
}
