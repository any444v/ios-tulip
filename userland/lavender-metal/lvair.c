/* tulip GPU stage, step 1: a Metal function's AIR (the LLVM bitcode of a metallib) -> NIR as lvmtl.c takes it, on the
 * phone and without LLVM. The front end is hakios' (air/, MIT); this file turns its model of the bindings into LVMetal's:
 *  - it reads and writes "constant buffer n" / "SSBO n" with n Metal's own buffer index: here each buffer the function
 *    still uses gets a pointer slot of the stage's argument UBO (constbuf 1), as in the shaders made on the host;
 *  - textures, samplers and images are packed from slot 0; the record (struct lvmc_rec) says which Metal index a slot is;
 *  - a [[color(n)]] input is a texel fetch of a copy of the attachment (no framebuffer fetch on a5xx: lvmtl_draw.fbtex);
 *  - a null texture reads as zeros.
 * The rest of the lowering is lvlower.c's (lv_lower_tail). #included by lvmtl.c and by the host tool air2rec.
 */
#include "air/nir_air.h"

struct lv_air {
   const struct air_shader_info *info;
   int8_t slot_of[128];                /* the front end's buffer index (Metal's, then argument buffers' members) -> pointer slot, -1: none yet */
   struct lvmtl_air_info *out;
   uint8_t nbuf;
   uint16_t nullcmp;
   int8_t buf[16];
   unsigned fb_base;                   /* texture slots fb_base + n: colour attachment n (before packing) */
   uint8_t fb_used;
   int null_tex;                       /* the texture slot that stands for Metal's null texture, -1: none */
   const struct lvmtl_spec *spec;
   unsigned nspec;
   char err[128];
};

static void
lv_air_fail(struct lv_air *a, const char *what, unsigned n)
{
   if (!a->err[0])
      snprintf(a->err, sizeof(a->err), "%s %u", what, n);
}

/* the value of a pseudo constant LVMetal passes (LVMTL_SPEC_*), def without one */
static uint64_t
lv_air_spec(const struct lv_air *a, uint32_t id, uint64_t def)
{
   for (unsigned i = 0; i < a->nspec; i++) {
      if (a->spec[i].id == id)
         return a->spec[i].bits;
   }
   return def;
}

/* a resource of an argument buffer: its number in the function's list of those, -1: too many */
static int
lv_air_arg(struct lv_air *a, unsigned set, unsigned offset)
{
   struct lvmtl_air_info *o = a->out;
   for (unsigned i = 0; i < o->nargs; i++) {
      if (o->arg[i].set == set && o->arg[i].offset == offset)
         return (int)i;
   }
   if (o->nargs == ARRAY_SIZE(o->arg) || set > 30) {
      lv_air_fail(a, "too many resources in argument buffers, buffer", set);
      return -1;
   }
   o->arg[o->nargs].set = (uint8_t)set;
   o->arg[o->nargs].offset = offset;
   return o->nargs++;
}

/* the pointer (SSBO slot << 32 | offset) of Metal's buffer n, as its two halves */
static bool
lv_air_ptr(nir_builder *b, struct lv_air *a, nir_src *index, nir_def **slot, nir_def **off)
{
   if (!nir_src_is_const(*index)) {
      lv_air_fail(a, "a computed buffer index in block", index->ssa->index);
      return false;
   }
   const unsigned n = nir_src_as_uint(*index);
   if (n >= ARRAY_SIZE(a->slot_of)) {
      lv_air_fail(a, "too many buffers, index", n);
      return false;
   }
   if (a->slot_of[n] < 0) {
      unsigned metal = n;
      for (unsigned i = 0; i < a->info->num_resources; i++) {
         const struct air_resource *r = &a->info->resources[i];
         if ((r->kind == AIR_RESOURCE_CONSTANT_BUFFER || r->kind == AIR_RESOURCE_DEVICE_BUFFER) && r->index == n &&
             r->argbuf_set != ~0u) {
            const int k = r->argbuf_whole ? 0 : lv_air_arg(a, r->argbuf_set, r->argbuf_offset);
            if (k < 0)
               return false;
            metal = r->argbuf_whole ? r->argbuf_set : LVMTL_ARG_BUF + (unsigned)k;
            break;
         }
      }
      if (metal == n && n >= 31) {
         lv_air_fail(a, "a buffer index past Metal's:", n);
         return false;
      }
      if (a->nbuf == 16) {
         lv_air_fail(a, "more than 16 buffers, index", n);
         return false;
      }
      a->buf[a->nbuf] = (int8_t)metal;
      a->slot_of[n] = (int8_t)a->nbuf++;
   }
   const unsigned at = 8u * a->slot_of[n];
   nir_def *p = nir_load_ubo(b, 1, 64, nir_imm_int(b, 1), nir_imm_int(b, at), .align_mul = 8, .align_offset = 0,
                             .range_base = at, .range = 8);
   *slot = nir_unpack_64_2x32_split_y(b, p);
   *off = nir_unpack_64_2x32_split_x(b, p);
   return true;
}

/* a number of the draw whose vertices are a kernel's threads: 0 the first vertex, 1 how many, 2 the base instance */
static nir_def *
lv_air_draw(nir_builder *b, struct lv_air *a, unsigned what)
{
   const unsigned n = 126 + what / 2;
   if (a->slot_of[n] < 0) {
      if (a->nbuf == 16) {
         lv_air_fail(a, "more than 16 buffers, a draw's number", what);
         return nir_imm_int(b, 0);
      }
      a->buf[a->nbuf] = (int8_t)(LVMTL_BUF_DRAW + what / 2);
      a->slot_of[n] = (int8_t)a->nbuf++;
   }
   const unsigned at = 8u * a->slot_of[n];
   nir_def *p = nir_load_ubo(b, 1, 64, nir_imm_int(b, 1), nir_imm_int(b, at), .align_mul = 8, .align_offset = 0,
                             .range_base = at, .range = 8);
   return what & 1 ? nir_unpack_64_2x32_split_y(b, p) : nir_unpack_64_2x32_split_x(b, p);
}

static nir_def *
lv_air_fbread(nir_builder *b, unsigned slot)
{
   nir_def *xy = nir_f2i32(b, nir_trim_vector(b, nir_load_frag_coord(b), 2));
   nir_tex_instr *t = nir_tex_instr_create(b->shader, 2);
   t->op = nir_texop_txf;
   t->sampler_dim = GLSL_SAMPLER_DIM_2D;
   t->dest_type = nir_type_float32;
   t->coord_components = 2;
   t->texture_index = slot;
   t->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, xy);
   t->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_int(b, 0));
   nir_def_init(&t->instr, &t->def, 4, 32);
   nir_builder_instr_insert(b, &t->instr);
   return &t->def;
}

static bool
lv_air_intrin(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   struct lv_air *a = data;
   nir_def *slot, *off, *v;
   b->cursor = nir_before_instr(&in->instr);
   switch (in->intrinsic) {
   case nir_intrinsic_load_first_vertex:
   case nir_intrinsic_load_draw_id:                /* (stands for the vertex count: lv_air_lower) */
   case nir_intrinsic_load_base_instance:
      if (b->shader->info.stage != MESA_SHADER_COMPUTE)
         return false;
      nir_def_replace(&in->def, lv_air_draw(b, a, in->intrinsic == nir_intrinsic_load_first_vertex ? 0 :
                                            in->intrinsic == nir_intrinsic_load_draw_id ? 1 : 2));
      return true;
   case nir_intrinsic_load_ubo:
      if (a->info->threadgroup_bases_ubo && nir_src_is_const(in->src[0]) &&
          nir_src_as_uint(in->src[0]) == a->info->threadgroup_bases_ubo - 1) {
         /* where [[threadgroup(1)]] and on begin: known, since a kernel is made for its threadgroup memory lengths */
         if (!nir_src_is_const(in->src[1]) || in->def.num_components != 1 || nir_src_as_uint(in->src[1]) / 4 >= 7) {
            lv_air_fail(a, "a runtime constant, block", in->def.index);
            return false;
         }
         const unsigned arg = nir_src_as_uint(in->src[1]) / 4 + 1;
         uint32_t at = a->info->threadgroup_arg_base;
         for (unsigned i = 0; i < arg; i++)
            at += ALIGN_POT((uint32_t)lv_air_spec(a, LVMTL_SPEC_TGMEM + i, 16), 16);
         nir_def_replace(&in->def, nir_imm_int(b, (int)at));
         return true;
      }
      FALLTHROUGH;
   case nir_intrinsic_load_ssbo:
      if (!lv_air_ptr(b, a, &in->src[0], &slot, &off))
         return false;
      v = nir_load_ssbo(b, in->def.num_components, in->def.bit_size, slot, nir_iadd(b, off, in->src[1].ssa),
                        .align_mul = nir_intrinsic_align_mul(in), .align_offset = nir_intrinsic_align_offset(in),
                        .access = nir_intrinsic_access(in));
      nir_def_replace(&in->def, v);
      return true;
   case nir_intrinsic_store_ssbo:
      if (!lv_air_ptr(b, a, &in->src[1], &slot, &off))
         return false;
      nir_store_ssbo(b, in->src[0].ssa, slot, nir_iadd(b, off, in->src[2].ssa),
                     .write_mask = nir_intrinsic_write_mask(in), .align_mul = nir_intrinsic_align_mul(in),
                     .align_offset = nir_intrinsic_align_offset(in), .access = nir_intrinsic_access(in));
      nir_instr_remove(&in->instr);
      return true;
   case nir_intrinsic_ssbo_atomic:
   case nir_intrinsic_ssbo_atomic_swap: {
      /* (as a device pointer's atomic: lvlower.c's global_atomic makes one per slot of it) */
      if (!lv_air_ptr(b, a, &in->src[0], &slot, &off))
         return false;
      nir_def *at = nir_pack_64_2x32_split(b, nir_iadd(b, off, in->src[1].ssa), slot);
      v = in->intrinsic == nir_intrinsic_ssbo_atomic
         ? nir_global_atomic(b, in->def.bit_size, at, in->src[2].ssa, .atomic_op = nir_intrinsic_atomic_op(in))
         : nir_global_atomic_swap(b, in->def.bit_size, at, in->src[2].ssa, in->src[3].ssa,
                                  .atomic_op = nir_intrinsic_atomic_op(in));
      nir_def_rewrite_uses(&in->def, v);
      nir_instr_remove(&in->instr);
      return true;
   }
   case nir_intrinsic_get_ssbo_size:
      /* (asked only to compare a buffer with nullptr: LVMTL_NULL_PTR) */
      if (!lv_air_ptr(b, a, &in->src[0], &slot, &off))
         return false;
      a->nullcmp |= 1u << a->slot_of[nir_src_as_uint(in->src[0])];
      nir_def_replace(&in->def, nir_bcsel(b, nir_ieq_imm(b, slot, 0xffffffffu), nir_imm_int(b, 0), nir_imm_int(b, 0x7ffffff0)));
      return true;
   case nir_intrinsic_load_output: {
      const nir_io_semantics sem = nir_intrinsic_io_semantics(in);
      if (!sem.fb_fetch_output)
         return false;
      const unsigned n = sem.location - FRAG_RESULT_DATA0;
      if (n >= LVMTL_MAX_COLOR) {
         lv_air_fail(a, "reads colour attachment", n);
         return false;
      }
      a->fb_used |= 1u << n;
      v = lv_air_fbread(b, a->fb_base + n);
      nir_def_replace(&in->def, nir_channels(b, v, nir_component_mask(in->def.num_components)));
      return true;
   }
   case nir_intrinsic_load_point_coord: {
      nir_variable *pc = nir_find_variable_with_location(b->shader, nir_var_shader_in, VARYING_SLOT_PNTC);
      if (!pc)
         pc = nir_create_variable_with_location(b->shader, nir_var_shader_in, VARYING_SLOT_PNTC, glsl_vec_type(2));
      nir_def_replace(&in->def, nir_load_var(b, pc));
      return true;
   }
   case nir_intrinsic_image_load:
      nir_intrinsic_set_access(in, nir_intrinsic_access(in) | ACCESS_CAN_REORDER);      /* (see lower_image) */
      if (in->def.bit_size == 16) {
         const nir_alu_type t = nir_alu_type_get_base_type(nir_intrinsic_dest_type(in));
         in->def.bit_size = 32;
         nir_intrinsic_set_dest_type(in, t | 32);
         b->cursor = nir_after_instr(&in->instr);
         v = t == nir_type_float ? nir_f2f16(b, &in->def) : nir_u2u16(b, &in->def);
         nir_def_rewrite_uses_after(&in->def, v, v->parent_instr);
      }
      return true;
   case nir_intrinsic_image_store:
      /* (stib takes full registers only) */
      if (in->src[3].ssa->bit_size == 16) {
         const nir_alu_type t = nir_alu_type_get_base_type(nir_intrinsic_src_type(in));
         v = in->src[3].ssa;
         v = t == nir_type_float ? nir_f2f32(b, v) : t == nir_type_int ? nir_i2i32(b, v) : nir_u2u32(b, v);
         nir_src_rewrite(&in->src[3], v);
         nir_intrinsic_set_src_type(in, t | 32);
         return true;
      }
      return false;
   default:
      return false;
   }
}

/* the value for stencil: one bit of it decides about the pixel (LVMTL_SPEC_STENCIL), or nothing does and it is only kept in use,
 * for the function's resources to have the same places in all of them */
static bool
lv_air_stencil(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   nir_variable *v = in->intrinsic == nir_intrinsic_store_deref ? nir_intrinsic_get_var(in, 0) : NULL;
   if (!v || v->data.mode != nir_var_shader_out || v->data.location != FRAG_RESULT_STENCIL)
      return false;
   const unsigned n = *(const unsigned *)data;
   b->cursor = nir_before_instr(&in->instr);
   nir_def *s = nir_u2u32(b, nir_channel(b, in->src[1].ssa, 0));
   nir_demote_if(b, n ? nir_ieq_imm(b, nir_iand_imm(b, s, 1u << (n - 1)), 0) : nir_ieq_imm(b, s, 0xffffffffu));
   nir_instr_remove(&in->instr);
   return true;
}

/* after the lowering: an image whose number is not known (a5xx's code has it in the instruction) */
static bool
lv_air_chosen(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   if (nir_intrinsic_has_image_dim(in) && !nir_src_is_const(in->src[0]))
      lv_air_fail(data, "an image or its level picked at run time, block", in->instr.block->index);
   return false;
}

/* what ir3 has no code for, and the null texture */
static bool
lv_air_instr(nir_builder *b, nir_instr *instr, void *data)
{
   struct lv_air *a = data;
   if (instr->type == nir_instr_type_tex) {
      nir_tex_instr *t = nir_instr_as_tex(instr);
      if (a->null_tex < 0 || t->texture_index != (unsigned)a->null_tex)
         return false;
      b->cursor = nir_before_instr(instr);
      nir_def_replace(&t->def, nir_imm_zero(b, t->def.num_components, t->def.bit_size));
      return true;
   }
   if (instr->type != nir_instr_type_alu)
      return false;
   nir_alu_instr *alu = nir_instr_as_alu(instr);
   if (alu->op != nir_op_uclz)
      return false;
   b->cursor = nir_before_instr(instr);
   nir_def *x = nir_ssa_for_alu_src(b, alu, 0), *r;
   if (x->bit_size == 64) {
      nir_def *hi = nir_unpack_64_2x32_split_y(b, x), *lo = nir_unpack_64_2x32_split_x(b, x);
      r = nir_bcsel(b, nir_ieq_imm(b, hi, 0), nir_isub_imm(b, 63, nir_ufind_msb(b, lo)),
                    nir_isub_imm(b, 31, nir_ufind_msb(b, hi)));
   } else {
      r = nir_isub_imm(b, (int)x->bit_size - 1, nir_ufind_msb(b, nir_u2u32(b, x)));
   }
   nir_def_replace(&alu->def, r);
   return true;
}

/* allocas come as scratch memory: a small one becomes an array of words, which the usual passes turn into registers */
static void
lv_air_scratch(nir_shader *s)
{
   if (s->scratch_size == 0 || s->scratch_size > 1024)
      return;
   nir_function_impl *impl = nir_shader_get_entrypoint(s);
   for (int look = 1; look >= 0; look--) {
      nir_variable *var = look ? NULL : nir_local_variable_create(impl,
         glsl_array_type(glsl_uint_type(), DIV_ROUND_UP(s->scratch_size, 4), 0), "scratch");
      nir_builder b = nir_builder_create(impl);
      nir_foreach_block(block, impl) {
         nir_foreach_instr_safe(instr, block) {
            if (instr->type != nir_instr_type_intrinsic)
               continue;
            nir_intrinsic_instr *in = nir_instr_as_intrinsic(instr);
            const bool load = in->intrinsic == nir_intrinsic_load_scratch;
            if (!load && in->intrinsic != nir_intrinsic_store_scratch)
               continue;
            const unsigned bits = load ? in->def.bit_size : in->src[0].ssa->bit_size;
            const unsigned comps = load ? in->def.num_components : in->src[0].ssa->num_components;
            if (look) {
               /* each value in words of its own, or a part of one word */
               if (bits >= 32 ? nir_intrinsic_align(in) < 4 : nir_intrinsic_align(in) < bits / 8)
                  return;
               continue;
            }
            b.cursor = nir_before_instr(instr);
            nir_def *at = nir_u2u32(&b, in->src[load ? 0 : 1].ssa), *got[NIR_MAX_VEC_COMPONENTS];
            for (unsigned c = 0; c < comps; c++) {
               if (!load && !(nir_intrinsic_write_mask(in) & (1u << c)))
                  continue;
               nir_def *byte = nir_iadd_imm(&b, at, c * bits / 8), *word = nir_ushr_imm(&b, byte, 2);
               nir_deref_instr *d = nir_build_deref_array(&b, nir_build_deref_var(&b, var), word);
               if (bits == 64) {
                  nir_deref_instr *d2 = nir_build_deref_array(&b, nir_build_deref_var(&b, var), nir_iadd_imm(&b, word, 1));
                  if (load) {
                     got[c] = nir_pack_64_2x32_split(&b, nir_load_deref(&b, d), nir_load_deref(&b, d2));
                  } else {
                     nir_def *v = nir_channel(&b, in->src[0].ssa, c);
                     nir_store_deref(&b, d, nir_unpack_64_2x32_split_x(&b, v), 1);
                     nir_store_deref(&b, d2, nir_unpack_64_2x32_split_y(&b, v), 1);
                  }
               } else if (bits == 32) {
                  if (load)
                     got[c] = nir_load_deref(&b, d);
                  else
                     nir_store_deref(&b, d, nir_channel(&b, in->src[0].ssa, c), 1);
               } else {
                  nir_def *sh = nir_ishl_imm(&b, nir_iand_imm(&b, byte, 3), 3), *w = nir_load_deref(&b, d);
                  if (load) {
                     got[c] = nir_u2uN(&b, nir_ushr(&b, w, sh), bits);
                  } else {
                     nir_def *m = nir_ishl(&b, nir_imm_int(&b, (1 << bits) - 1), sh);
                     nir_def *v = nir_ishl(&b, nir_u2u32(&b, nir_channel(&b, in->src[0].ssa, c)), sh);
                     nir_store_deref(&b, d, nir_ior(&b, nir_iand(&b, w, nir_inot(&b, m)), v), 1);
                  }
               }
            }
            if (load)
               nir_def_rewrite_uses(&in->def, nir_vec(&b, got, comps));
            nir_instr_remove(instr);
         }
      }
   }
   nir_metadata_preserve(impl, nir_metadata_control_flow);
   s->scratch_size = 0;
}

/* the link name of a varying ("user(x)", "generated(...)") as a number: the two stages are made apart and joined by it */
static uint32_t
lv_air_name(const char *n)
{
   uint32_t h = 2166136261u;
   for (; n && *n; n++)
      h = (h ^ (uint8_t)*n) * 16777619u;
   return h ? h : 1;
}

static void
lv_air_sampler(const struct air_sampler_state *a, struct lvmc_emb *e)
{
   /* MTLSamplerAddressMode of AIR's clamp_to_zero, clamp_to_edge, repeat, mirrored_repeat, clamp_to_border */
   static const uint8_t addr[8] = { 4, 0, 2, 3, 5 };
   /* MTLCompareFunction of AIR's none, less, less_equal, greater, greater_equal, equal, not_equal, always, never */
   static const uint8_t cmp[16] = { 0, 1, 3, 4, 6, 2, 5, 7, 0 };
   e->s = addr[a->address[0] & 7];
   e->t = addr[a->address[1] & 7];
   e->r = addr[a->address[2] & 7];
   e->mag = a->mag_filter != AIR_SAMPLER_NEAREST;
   e->min = a->min_filter != AIR_SAMPLER_NEAREST;
   e->mip = (uint8_t)a->mip_filter;
   e->norm = !a->pixel_coord;
   e->compare = cmp[a->compare_func & 15];
   e->aniso = (uint8_t)a->max_anisotropy;
   e->border = (uint8_t)a->border_color;
   e->lod_min = _mesa_half_to_float(a->lod_min);
   e->lod_max = _mesa_half_to_float(a->lod_max);
}

/* the record of what the function binds, from the front end's list and the packed slots; false: more than it can say */
static bool
lv_air_record(struct lv_air *a, const struct lv_slotmap *map, struct lvmtl_air_info *out)
{
   struct lvmc_rec *r = &out->rec;
   r->nbuf = a->nbuf;
   out->nullcmp = a->nullcmp;
   memcpy(r->buf, a->buf, sizeof(r->buf));
   for (unsigned i = 0; i < a->info->num_resources; i++) {
      const struct air_resource *s = &a->info->resources[i];
      const bool image = s->kind == AIR_RESOURCE_IMAGE;
      if (s->kind != AIR_RESOURCE_TEXTURE && !image && s->kind != AIR_RESOURCE_SAMPLER)
         continue;
      const unsigned n = s->kind != AIR_RESOURCE_SAMPLER && s->size > 1 ? s->size : 1;
      for (unsigned k = 0; k < n && s->index + k < 128; k++) {
         const unsigned at = s->index + k;
         const uint8_t to = image ? map->img[at] : s->kind == AIR_RESOURCE_TEXTURE ? map->tex[at] : map->samp[at];
         if (to == 0xff || s->null_texture)
            continue;
         int metal = (int)at;
         if (s->argbuf_set != ~0u) {
            const int m = lv_air_arg(a, s->argbuf_set, s->argbuf_offset + 8 * k);
            if (m < 0)
               return false;
            metal = LVMTL_ARG_TEX + m;
         }
         if (s->level_of_plus1) {
            lv_air_fail(a, "an image level picked at run time, texture", s->level_of_plus1 - 1);
            return false;
         }
         if (to >= (image ? 8 : LVMTL_MAX_TEX)) {
            lv_air_fail(a, image ? "more than 8 images, texture" : "more than 16 textures or samplers, index", at);
            return false;
         }
         if (s->kind == AIR_RESOURCE_SAMPLER) {
            if (s->inline_sampler && r->nemb == 32) {
               lv_air_fail(a, "more than 32 samplers of its own:", r->nemb);
               return false;
            }
            r->samp[r->nsamp].metal = s->inline_sampler ? -1 : (int16_t)metal;
            r->samp[r->nsamp].slot = to;
            if (s->inline_sampler) {
               r->samp[r->nsamp].emb = r->nemb;
               lv_air_sampler(&s->sampler, &r->emb[r->nemb++]);
            }
            r->nsamp++;
         } else {
            r->tex[r->ntex].metal = (int16_t)metal;
            r->tex[r->ntex++].slot = to | (image ? 0x80 : 0);
         }
      }
   }
   for (unsigned n = 0; n < LVMTL_MAX_COLOR; n++) {
      if (!(a->fb_used & (1u << n)) || map->tex[a->fb_base + n] == 0xff)
         continue;
      if (map->tex[a->fb_base + n] >= LVMTL_MAX_TEX) {
         lv_air_fail(a, "no texture slot for reading colour attachment", n);
         return false;
      }
      r->tex[r->ntex].metal = (int16_t)-(4000 + (int)n);
      r->tex[r->ntex++].slot = map->tex[a->fb_base + n];
   }
   for (unsigned i = 0; i < a->info->num_varyings; i++) {
      const unsigned v = a->info->varyings[i].slot - VARYING_SLOT_VAR0;
      if (v < 32)
         out->vary[v] = lv_air_name(a->info->varyings[i].name);
   }
   return true;
}

/* the bits of one component of an MSL type */
static unsigned
lv_air_width(const char *type)
{
   static const struct { const char *name; unsigned bits; } t[] = {
      { "half", 16 }, { "short", 16 }, { "ushort", 16 }, { "bool", 8 }, { "char", 8 }, { "uchar", 8 },
      { "long", 64 }, { "ulong", 64 }, { "size_t", 64 },
   };
   for (unsigned i = 0; i < ARRAY_SIZE(t); i++) {
      if (!strncmp(type, t[i].name, strlen(t[i].name)))
         return t[i].bits;
   }
   return 32;
}

/*
 * A struct put together byte by byte in a word that starts undefined (undef & 0xffffff00 | a, then & 0xffff00ff | b ...):
 * every bit ends up known, but nothing folds while the first word is not a number. It may be any: 0. (Not in a vecN, a
 * bcsel or a phi: nir_opt_undef and nir_opt_remove_phis make more of it there.)
 */
static bool
lv_air_undef(nir_builder *b, nir_alu_instr *alu, void *data)
{
   if (alu->op != nir_op_iand && alu->op != nir_op_ior)
      return false;
   bool done = false;
   for (unsigned i = 0; i < 2; i++) {
      if (alu->src[i].src.ssa->parent_instr->type != nir_instr_type_undef)
         continue;
      b->cursor = nir_before_instr(&alu->instr);
      nir_src_rewrite(&alu->src[i].src, nir_imm_zero(b, alu->src[i].src.ssa->num_components, alu->def.bit_size));
      done = true;
   }
   return done;
}

/*
 * bitcode: one function's module, as it is in the metallib. spec: its constants (LVMetal's ids: 3 + index, vectors'
 * components 0x40000 + 4 * index + n), for a kernel also its threadgroup size (0-2) and memory lengths (LVMTL_SPEC_TGMEM).
 * NULL and out->error: this function is not for this path.
 */
static nir_shader *
lv_air_lower(const void *bitcode, size_t size, const struct lvmtl_spec *spec, unsigned nspec,
             const nir_shader_compiler_options *nir_options, struct lvmtl_air_info *out)
{
   memset(out, 0, sizeof(*out));
   void *mem = ralloc_context(NULL);
   struct lv_air a = { .fb_base = 120, .null_tex = -1, .spec = spec, .nspec = nspec };
   memset(a.slot_of, -1, sizeof(a.slot_of));
   a.out = out;

   struct air_constant_value *fc = NULL;
   const unsigned nfc = air_module_function_constants(mem, bitcode, size, &fc);
   for (unsigned i = 0; i < nfc; i++) {
      for (unsigned k = 0; k < nspec; k++) {
         if (spec[k].id == 3 + fc[i].index) {
            const unsigned bits = lv_air_width(fc[i].type);
            const uint64_t mask = bits == 64 ? ~0ull : (1ull << bits) - 1;
            fc[i].bits = (fc[i].bits & ~mask) | (spec[k].bits & mask);
            fc[i].supplied = true;
         } else if (spec[k].id >= 0x40000 && spec[k].id < LVMTL_SPEC_TGMEM && (spec[k].id - 0x40000) / 4 == fc[i].index) {
            const unsigned c = (spec[k].id - 0x40000) % 4, bits = lv_air_width(fc[i].type), at = c * bits;
            const uint64_t mask = bits == 64 ? ~0ull : (1ull << bits) - 1;
            uint64_t *w = at < 64 ? &fc[i].bits : &fc[i].more[at / 64 - 1];
            *w = (*w & ~(mask << at % 64)) | (spec[k].bits & mask) << at % 64;
            fc[i].supplied = true;
         }
      }
   }
   struct air_shader_info info;
   const char *err = NULL;
   struct air_stage_in in = { 0 };
   const bool vertices = lv_air_spec(&a, LVMTL_SPEC_VERTEX, 0) != 0;
   for (unsigned k = 0; k < nspec && vertices; k++) {
      const uint32_t id = spec[k].id;
      const uint64_t v = spec[k].bits;
      if (id >= LVMTL_SPEC_ATTR && id < LVMTL_SPEC_ATTR + 31 && in.num_attributes < 31)
         in.attributes[in.num_attributes++] = (struct air_stage_in_attribute){ id - LVMTL_SPEC_ATTR, v & 0xff, v >> 32, v >> 8 & 0xff };
      else if (id >= LVMTL_SPEC_LAYOUT && id < LVMTL_SPEC_LAYOUT + 31 && in.num_layouts < 31)
         in.layouts[in.num_layouts++] = (struct air_stage_in_layout){ id - LVMTL_SPEC_LAYOUT, (uint32_t)v, v >> 32 & 0xff, v >> 40 };
   }
   const struct air_to_nir_options o = { .constants = fc, .num_constants = nfc, .vertex_as_kernel = vertices,
                                         .stage_in = vertices ? &in : NULL };
   nir_shader *s = air_to_nir(mem, bitcode, size, NULL, &o, nir_options, &info, &err);
   if (!s) {
      snprintf(out->error, sizeof(out->error), "%s", err ? err : "?");
      ralloc_free(mem);
      return NULL;
   }
   a.info = &info;
   const gl_shader_stage stage = s->info.stage;
   out->rec.stage = stage == MESA_SHADER_VERTEX ? 0 : stage == MESA_SHADER_FRAGMENT ? 1 : 2;
   snprintf(out->rec.name, sizeof(out->rec.name), "%s", info.entry_point ? info.entry_point : "");
   if (stage != MESA_SHADER_VERTEX && stage != MESA_SHADER_FRAGMENT && stage != MESA_SHADER_COMPUTE) {
      lv_air_fail(&a, "a stage a5xx or LVMetal has not got:", stage);
      goto fail;
   }
   for (unsigned i = 0; i < info.num_resources; i++) {
      if (info.resources[i].null_texture)
         a.null_tex = (int)info.resources[i].index;
   }
   if (info.num_runtime_addresses) {
      lv_air_fail(&a, "buffers compared as addresses:", info.num_runtime_addresses);
      goto fail;
   }
   if (stage == MESA_SHADER_COMPUTE) {
      for (unsigned i = 0; i < 3; i++)
         s->info.workgroup_size[i] = (uint16_t)MAX2(lv_air_spec(&a, i, i < 2 ? 8 : 1), 1);
      s->info.workgroup_size_variable = false;
      if (info.has_threadgroup_arg) {
         uint32_t end = info.threadgroup_arg_base;
         for (unsigned i = 0; i < MAX2(info.num_threadgroup_args, 1); i++)
            end += ALIGN_POT((uint32_t)lv_air_spec(&a, LVMTL_SPEC_TGMEM + i, 16), 16);
         s->info.shared_size = end;
         out->tgargs = (uint8_t)MAX2(info.num_threadgroup_args, 1);
      }
      s->info.shared_memory_explicit_layout = true;      /* (offsets already: load_shared) */
   }
   if (vertices && stage == MESA_SHADER_COMPUTE) {
      /* (the last group has threads past the last vertex) */
      s->info.workgroup_size[0] = LVMTL_VERTEX_GROUP;
      s->info.workgroup_size[1] = s->info.workgroup_size[2] = 1;
      nir_builder b = nir_builder_at(nir_before_impl(nir_shader_get_entrypoint(s)));
      nir_push_if(&b, nir_uge(&b, nir_channel(&b, nir_load_global_invocation_id(&b, 32), 0), nir_load_draw_id(&b)));
      nir_jump(&b, nir_jump_return);
      nir_pop_if(&b, NULL);
      nir_metadata_preserve(b.impl, nir_metadata_none);
   }
   s->info.num_ubos = s->info.num_ssbos = 0;
   NIR_PASS_V(s, nir_lower_returns);         /* (a kernel that returns early and calls nothing: the front end leaves it) */
   NIR_PASS_V(s, nir_lower_reg_intrinsics_to_ssa);
   lv_air_scratch(s);
   NIR_PASS_V(s, nir_split_var_copies);
   NIR_PASS_V(s, nir_lower_var_copies);
   NIR_PASS_V(s, nir_lower_vars_to_ssa);
   bool progress;
   int rounds = 0;
   /*
    * The function constants' dead branches go first: what they bind is not bound then. A condition is often a constant
    * joined with a value (select i1 false, x, false; a phi of one block): folding alone leaves those, and every variant
    * of CoreAnimation's one fragment function kept all of its code and the reads of three colour attachments.
    * (lower_vars_to_ssa again: the words of lv_air_scratch have constant places only once those are folded.)
    */
   do {
      progress = false;
      NIR_PASS(progress, s, nir_lower_vars_to_ssa);
      NIR_PASS(progress, s, nir_copy_prop);
      NIR_PASS(progress, s, nir_opt_remove_phis);
      NIR_PASS(progress, s, nir_opt_constant_folding);
      NIR_PASS(progress, s, nir_opt_algebraic);
      NIR_PASS(progress, s, nir_opt_undef);
      NIR_PASS(progress, s, nir_shader_alu_pass, lv_air_undef, nir_metadata_control_flow, NULL);
      NIR_PASS(progress, s, nir_opt_dead_cf);
      NIR_PASS(progress, s, nir_opt_dce);
   } while (progress && ++rounds < 32);
   if (stage == MESA_SHADER_FRAGMENT && nir_find_variable_with_location(s, nir_var_shader_out, FRAG_RESULT_STENCIL)) {
      unsigned bit = (unsigned)lv_air_spec(&a, LVMTL_SPEC_STENCIL, 0);
      out->stencil = 1;
      NIR_PASS_V(s, nir_shader_intrinsics_pass, lv_air_stencil, nir_metadata_control_flow, &bit);
      NIR_PASS_V(s, nir_opt_dce);
      NIR_PASS_V(s, nir_remove_dead_variables, nir_var_shader_out, NULL);
   }
   NIR_PASS_V(s, nir_shader_intrinsics_pass, lv_air_intrin, nir_metadata_control_flow, &a);
   NIR_PASS_V(s, nir_shader_instructions_pass, lv_air_instr, nir_metadata_control_flow, &a);
   if (a.err[0])
      goto fail;
   struct lv_slotmap map;
   lv_lower_tail(s, stage, &map, true, a.nbuf);
   nir_shader_intrinsics_pass(s, lv_air_chosen, nir_metadata_all, &a);
   if (a.err[0] || !lv_air_record(&a, &map, out))
      goto fail;
   ralloc_steal(NULL, s);
   ralloc_free(mem);
   return s;

fail:
   snprintf(out->error, sizeof(out->error), "%s", a.err);
   ralloc_free(mem);
   return NULL;
}

struct lv_air_link {
   const uint32_t *vs, *fs;
};

static bool
lv_air_link_in(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   const struct lv_air_link *l = data;
   if (in->intrinsic != nir_intrinsic_load_input && in->intrinsic != nir_intrinsic_load_interpolated_input)
      return false;
   nir_io_semantics sem = nir_intrinsic_io_semantics(in);
   const unsigned v = sem.location - VARYING_SLOT_VAR0;
   if (sem.location < VARYING_SLOT_VAR0 || v >= 32)
      return false;
   for (unsigned i = 0; i < 32 && l->fs[v]; i++) {
      if (l->vs[i] == l->fs[v]) {
         sem.location = VARYING_SLOT_VAR0 + i;
         nir_intrinsic_set_io_semantics(in, sem);
         return i != v;
      }
   }
   b->cursor = nir_before_instr(&in->instr);       /* (the vertex function does not write it: undefined in Metal) */
   nir_def_replace(&in->def, nir_imm_zero(b, in->def.num_components, in->def.bit_size));
   return true;
}

/* [[clip_distance]]: a5xx clips nothing by itself, the fragment stage drops the pixels behind a plane */
static void
lv_air_clip(nir_shader *fs, unsigned slot)
{
   nir_function_impl *impl = nir_shader_get_entrypoint(fs);
   nir_builder b = nir_builder_at(nir_before_impl(impl));
   nir_def *at = nir_load_barycentric_pixel(&b, 32, .interp_mode = INTERP_MODE_SMOOTH);
   nir_def *d = nir_load_interpolated_input(&b, 4, 32, at, nir_imm_int(&b, 0), .base = fs->num_inputs++, .component = 0,
                                            .dest_type = nir_type_float32,
                                            .io_semantics = { .location = slot, .num_slots = 1 });
   nir_def *low = nir_fmin(&b, nir_fmin(&b, nir_channel(&b, d, 0), nir_channel(&b, d, 1)),
                           nir_fmin(&b, nir_channel(&b, d, 2), nir_channel(&b, d, 3)));
   nir_demote_if(&b, nir_flt_imm(&b, low, 0.0));
   nir_metadata_preserve(impl, nir_metadata_control_flow);
}

/* a fragment function's inputs at the slots where the vertex function it is used with writes them, by their link names */
static void
lv_air_link_stages(nir_shader *fs, const uint32_t *vs_vary, const uint32_t *fs_vary)
{
   const struct lv_air_link l = { vs_vary, fs_vary };
   NIR_PASS_V(fs, nir_shader_intrinsics_pass, lv_air_link_in, nir_metadata_control_flow, (void *)&l);
   for (unsigned k = 0; k < 2; k++) {
      if (vs_vary[30 + k] == lv_air_name(k ? AIR_CLIP_NAME1 : AIR_CLIP_NAME0))
         lv_air_clip(fs, AIR_CLIP_VARYING0 + k);
   }
   nir_shader_gather_info(fs, nir_shader_get_entrypoint(fs));
}
