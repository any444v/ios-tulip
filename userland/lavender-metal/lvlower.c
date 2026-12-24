/* lavender METAL-PLAN stage 3: SPIR-V (Iridium output of a metallib) -> NIR with our a5xx lowering, ready for the
 * driver's finalize_nir. Shared by spv2ir3 (host, offline) and lvmtl.c (phone, at pipeline creation with the
 * function's constant values as SPIR-V specializations). #included by both.
 *
 * Lowering for a5xx (no global memory, no 16-bit memory or varyings):
 *  - a 64-bit device pointer is (SSBO slot << 32 | offset): load/store_global -> load/store_ssbo(hi, lo);
 *  - the stage's argument UBO (Iridium: set 0 vertex / 1 fragment, binding 0) is constbuf 1;
 *  - textures and samplers: gallium slot = Iridium's internal binding;
 *  - SSBO/UBO loads in 32-bit words, half varyings passed as 32-bit.
 */
#ifdef __APPLE__
#include <sys/sysctl.h>
#endif
#include <stdlib.h>
#include <string.h>
#include "compiler/spirv/nir_spirv.h"
#include "compiler/nir/nir.h"
#include "compiler/nir/nir_builder.h"
#include "compiler/nir/nir_builtin_builder.h"

#ifndef LVMTL_SSBO_SLOTS
#define LVMTL_SSBO_SLOTS 8      /* (as lvmtl.h) */
#define LVMTL_ALL_SLOTS 16
#endif

static bool
lower_res(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   switch (in->intrinsic) {
   case nir_intrinsic_vulkan_resource_index: {
      b->cursor = nir_before_instr(&in->instr);
      /* per stage (Iridium: set 0 vertex, 1 fragment) binding 0 is the UBO of buffer pointers -> constbuf 1 */
      unsigned flat = nir_intrinsic_binding(in) + 1;
      nir_def *idx = nir_iadd_imm(b, in->src[0].ssa, flat);
      nir_def *v = nir_vec2(b, idx, nir_imm_int(b, 0));
      nir_def_replace(&in->def, v);
      return true;
   }
   case nir_intrinsic_load_vulkan_descriptor:
      nir_def_replace(&in->def, in->src[0].ssa);
      return true;
   case nir_intrinsic_load_global:
   case nir_intrinsic_load_global_constant: {
      b->cursor = nir_before_instr(&in->instr);
      nir_def *a = in->src[0].ssa;
      nir_def *slot = nir_unpack_64_2x32_split_y(b, a);
      nir_def *off = nir_unpack_64_2x32_split_x(b, a);
      nir_def *v = nir_load_ssbo(b, in->def.num_components, in->def.bit_size, slot, off,
                                 .align_mul = nir_intrinsic_align_mul(in),
                                 .align_offset = nir_intrinsic_align_offset(in),
                                 .access = nir_intrinsic_access(in));
      nir_def_replace(&in->def, v);
      return true;
   }
   case nir_intrinsic_store_global: {
      b->cursor = nir_before_instr(&in->instr);
      nir_def *a = in->src[1].ssa;
      nir_store_ssbo(b, in->src[0].ssa, nir_unpack_64_2x32_split_y(b, a), nir_unpack_64_2x32_split_x(b, a),
                     .write_mask = nir_intrinsic_write_mask(in),
                     .align_mul = nir_intrinsic_align_mul(in),
                     .align_offset = nir_intrinsic_align_offset(in),
                     .access = nir_intrinsic_access(in));
      nir_instr_remove(&in->instr);
      return true;
   }
   default:
      return false;
   }
}

/*
 * Metal keeps half denormals (from 6e-8), the a5xx flushes them in its half ALU. NRF's chroma denoiser has noise
 * thresholds in that range in dark parts of a picture: flushed to 0 there, every weight of its bilateral filter is 0
 * and the texel 0/0 - green blocks in the photos. Boot-arg lv_half32 (default 1): float ALU on halves runs in 32 bits
 * (the values stay 32-bit between such operations; they are rounded to 16 bits where they are stored or selected).
 */
static unsigned
half32_size(const nir_instr *in, void *data)
{
   (void)data;
   if (in->type != nir_instr_type_alu)
      return 0;
   const nir_alu_instr *a = nir_instr_as_alu(in);
   const nir_op_info *info = &nir_op_infos[a->op];
   if (info->is_conversion)
      return 0;
   bool fl = false, half = a->def.bit_size == 16;
   if (nir_alu_type_get_type_size(info->output_type) != 0 && info->output_type != nir_type_bool1)
      return 0;
   fl |= nir_alu_type_get_base_type(info->output_type) == nir_type_float;
   for (unsigned i = 0; i < info->num_inputs; i++) {
      if (nir_alu_type_get_type_size(info->input_types[i]) != 0)
         return 0;
      fl |= nir_alu_type_get_base_type(info->input_types[i]) == nir_type_float;
      half |= nir_src_bit_size(a->src[i].src) == 16;
   }
   return fl && half ? 32 : 0;
}

/* f2f32(f2f16(a@32)) -> a: what lowering the halves' operations left between two of them */
static bool
half32_unround(nir_builder *b, nir_alu_instr *a, void *data)
{
   (void)b; (void)data;
   if (a->op != nir_op_f2f32)
      return false;
   nir_alu_instr *in = nir_src_as_alu_instr(a->src[0].src);
   if (!in || (in->op != nir_op_f2f16 && in->op != nir_op_f2f16_rtne && in->op != nir_op_f2f16_rtz &&
               in->op != nir_op_f2fmp) || nir_src_bit_size(in->src[0].src) != 32)
      return false;
   for (unsigned c = 0; c < a->def.num_components; c++) {
      if (a->src[0].swizzle[c] != c || in->src[0].swizzle[c] != c)
         return false;
   }
   if (a->def.num_components != in->src[0].src.ssa->num_components)
      return false;
   nir_def_rewrite_uses(&a->def, in->src[0].src.ssa);
   return true;
}

static int
lower_num(const char *name, int value)     /* the boot-arg NAME=; `value` without it and off the phone */
{
#ifdef __APPLE__
   char ba[1024];
   size_t n = sizeof(ba) - 1;
   if (sysctlbyname("kern.bootargs", ba, &n, NULL, 0) == 0) {
      ba[n] = 0;
      const char *p = strstr(ba, name);
      if (p != NULL && (p == ba || p[-1] == ' '))
         value = atoi(p + strlen(name));
   }
#endif
   return value;
}

static int
lower_arg(const char *name)     /* the boot-arg NAME= is not 0 (or not there) */
{
   return lower_num(name, 1) != 0;
}

static int
half32_on(void)
{
   static int on = -1;
   if (on < 0) {
      const char *e = getenv("LVMTL_HALF32");           /* (LVMetal sets it: backboardd's shaders are not the camera's) */
      on = e ? atoi(e) != 0 : lower_arg("lv_half32=");
   }
   return on;
}

/*
 * A gather's 2x2 footprint begins at floor(u * width - 0.5). Metal's shaders gather from texel centres, where that is a whole
 * number: an error in the last bit of the coordinate takes the footprint one texel back. The camera's noise reduction then got a
 * few rows of its coarse levels shifted by a row: black strips along hard edges in the photo. The coordinate goes 1/64 of a texel
 * on: far more than the error, far less than any shader can mean.
 * Applied where the driver's shader is made (lvmtl.c), so for the cached NIR too. Boot-arg lv_tg4_nudge=0: off.
 */
static bool
tg4_nudge(nir_builder *b, nir_instr *instr, void *data)
{
   if (instr->type != nir_instr_type_tex)
      return false;
   nir_tex_instr *t = nir_instr_as_tex(instr);
   int i = nir_tex_instr_src_index(t, nir_tex_src_coord);
   if (t->op != nir_texop_tg4 || t->sampler_dim != GLSL_SAMPLER_DIM_2D || i < 0)
      return false;
   b->cursor = nir_before_instr(instr);
   nir_def *c = t->src[i].src.ssa;
   nir_def *size = nir_build_texture_query(b, t, nir_texop_txs, t->coord_components, nir_type_int32, false, true);
   nir_def *n[4];
   for (unsigned k = 0; k < t->coord_components; k++) {
      n[k] = nir_channel(b, c, k);
      if (k < 2) {
         nir_def *f = nir_fdiv(b, nir_imm_float(b, 1.0f / 64), nir_i2f32(b, nir_channel(b, size, k)));
         n[k] = nir_fadd(b, n[k], c->bit_size == 32 ? f : nir_f2fN(b, f, c->bit_size));
      }
   }
   nir_src_rewrite(&t->src[i].src, nir_vec(b, n, t->coord_components));
   return true;
}

/* a5xx has no 16-bit varyings (ldlv/bary half dst fails validation): pass them as 32-bit */
static bool
widen_io(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   gl_shader_stage st = b->shader->info.stage;
   if ((in->intrinsic == nir_intrinsic_load_input || in->intrinsic == nir_intrinsic_load_interpolated_input) &&
       st == MESA_SHADER_FRAGMENT && in->def.bit_size == 16) {
      nir_alu_type t = nir_intrinsic_dest_type(in);
      in->def.bit_size = 32;
      nir_intrinsic_set_dest_type(in, nir_alu_type_get_base_type(t) | 32);
      b->cursor = nir_after_instr(&in->instr);
      nir_def *n = nir_alu_type_get_base_type(t) == nir_type_float ? nir_f2f16(b, &in->def) : nir_u2u16(b, &in->def);
      nir_def_rewrite_uses_after(&in->def, n, n->parent_instr);
      return true;
   }
   if (in->intrinsic == nir_intrinsic_store_output && st == MESA_SHADER_VERTEX && in->src[0].ssa->bit_size == 16) {
      nir_alu_type t = nir_intrinsic_src_type(in);
      b->cursor = nir_before_instr(&in->instr);
      nir_def *w = nir_alu_type_get_base_type(t) == nir_type_float ? nir_f2f32(b, in->src[0].ssa)
                 : nir_alu_type_get_base_type(t) == nir_type_int ? nir_i2i32(b, in->src[0].ssa) : nir_u2u32(b, in->src[0].ssa);
      nir_src_rewrite(&in->src[0], w);
      nir_intrinsic_set_src_type(in, nir_alu_type_get_base_type(t) | 32);
      return true;
   }
   return false;
}

/* a5xx ldgb/ldib have no 16-bit form: SSBO loads in 32-bit words */
static nir_mem_access_size_align
mem32(nir_intrinsic_op intrin, uint8_t bytes, uint8_t bit_size, uint32_t align, uint32_t align_offset,
      bool offset_is_const, enum gl_access_qualifier access, const void *cb_data)
{
   if (intrin == nir_intrinsic_load_ssbo || intrin == nir_intrinsic_load_ubo)
      return (nir_mem_access_size_align){ .num_components = MAX2(1, MIN2(bytes / 4, 4)), .bit_size = 32,
                                          .align = 4, .shift = nir_mem_access_shift_method_scalar };
   /* stores: 16-bit data in 32-bit words (stgb has no 16-bit form either); a part of a word, or a word not 4-aligned,
    * becomes 32-bit atomic and/or on the words around it (may_lower_unaligned_stores_to_atomics) */
   if (intrin == nir_intrinsic_store_ssbo)            /* (not aligned: a word at a time, the pass wants no more) */
      return (nir_mem_access_size_align){ .num_components = nir_combined_align(align, align_offset) < 4 ? 1 :
                                             MAX2(1, MIN2(bytes / 4, 4)),
                                          .bit_size = 32, .align = 4, .shift = nir_mem_access_shift_method_scalar };
   return (nir_mem_access_size_align){ .num_components = MAX2(1, MIN2(bytes / (bit_size / 8), 4)),
                                       .bit_size = bit_size, .align = bit_size / 8,
                                       .shift = nir_mem_access_shift_method_scalar };
}

/*
 * The 16-bit stores come out of nir_lower_mem_access_bit_sizes as a pair of 32-bit atomics on the word around them
 * (and with the mask, then or with the data). The Adreno 512 takes the atomic's data register pair for the address
 * (SMMU fault at data | next register << 32, GPU hang: self-test T18, Pride's setup kernel), so the pair becomes a
 * plain load, merge, store of that word. Two threads storing the two halves of one word at once can lose one of the
 * stores; a thread writing its own record cannot. ANGLE's kernels write a 16-bit index each (WebGL's 8-bit indices: triangles
 * were missing): where the address may be another thread's half of the word (own_word) the atomics stay, one pair for each
 * slot, as global_atomic below. lv_lower_keep_atomics = 1 keeps the atomics as they are.
 */
int lv_lower_keep_atomics = 0;

/* how many low bits are 0 in all of an address that is not a constant, or the same number for every thread */
static unsigned
varying_zeros(nir_scalar v, unsigned depth)
{
   if (nir_scalar_is_const(v) || nir_scalar_is_undef(v))
      return 32;
   if (nir_scalar_is_intrinsic(v)) {
      switch (nir_scalar_intrinsic_op(v)) {
      case nir_intrinsic_load_ubo:
      case nir_intrinsic_load_push_constant:
         return nir_src_is_const(nir_instr_as_intrinsic(v.def->parent_instr)->src[0]) ? 32 : 0;        /* (the buffers' addresses) */
      default:
         return 0;
      }
   }
   if (!depth || !nir_scalar_is_alu(v))
      return 0;
   depth--;
#define SRC(n) varying_zeros(nir_scalar_chase_alu_src(v, n), depth)
   unsigned a, b;
   switch (nir_scalar_alu_op(v)) {
   case nir_op_mov:
   case nir_op_u2u32:
   case nir_op_u2u64:
   case nir_op_i2i32:
   case nir_op_i2i64:
   case nir_op_unpack_64_2x32_split_x:
   case nir_op_pack_64_2x32_split:
      return SRC(0);
   case nir_op_iadd:
      a = SRC(0);
      b = SRC(1);
      return MIN2(a, b);
   case nir_op_ishl: {
      nir_scalar by = nir_scalar_chase_alu_src(v, 1);
      a = SRC(0);
      return nir_scalar_is_const(by) ? MIN2(a + (nir_scalar_as_uint(by) & 63), 32) : a;
   }
   case nir_op_imul:
   case nir_op_amul:
      for (unsigned i = 0; i < 2; i++) {
         nir_scalar by = nir_scalar_chase_alu_src(v, i);
         if (nir_scalar_is_const(by)) {
            const uint64_t k = nir_scalar_as_uint(by);
            a = SRC(1 - i);
            return k ? MIN2(a + (unsigned)ffsll(k) - 1, 32) : 32;
         }
      }
      return 0;
   default:
      return 0;
   }
#undef SRC
}

/* no two threads store into one 32-bit word: the pass above has the word's address as iand(address, ~3), or knows it */
static bool
own_word(nir_def *word)
{
   nir_scalar w = nir_scalar_chase_movs(nir_get_scalar(word, 0));
   if (nir_scalar_is_alu(w) && nir_scalar_alu_op(w) == nir_op_iand) {
      nir_scalar m = nir_scalar_chase_alu_src(w, 1);
      if (nir_scalar_is_const(m) && (uint32_t)nir_scalar_as_uint(m) == ~3u)
         w = nir_scalar_chase_alu_src(w, 0);
   }
   return varying_zeros(w, 12) >= 2;
}

static bool
is_atomic_unused(nir_instr *i, nir_atomic_op op)
{
   if (!i || i->type != nir_instr_type_intrinsic)
      return false;
   nir_intrinsic_instr *in = nir_instr_as_intrinsic(i);
   return in->intrinsic == nir_intrinsic_ssbo_atomic && nir_intrinsic_atomic_op(in) == op &&
          nir_def_is_unused(&in->def) && in->def.bit_size == 32;
}

static bool
unatomic(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   /* (seen at the or: the and before it is already behind the pass's iterator) */
   if (lv_lower_keep_atomics || !is_atomic_unused(&in->instr, nir_atomic_op_ior))
      return false;
   nir_instr *prev = nir_instr_prev(&in->instr);
   if (!is_atomic_unused(prev, nir_atomic_op_iand))
      return false;
   nir_intrinsic_instr *andi = nir_instr_as_intrinsic(prev);
   if (andi->src[0].ssa != in->src[0].ssa || andi->src[1].ssa != in->src[1].ssa)
      return false;
   b->cursor = nir_after_instr(&in->instr);
   if (b->shader->info.stage == MESA_SHADER_COMPUTE && !own_word(in->src[1].ssa)) {
      const unsigned slots = *(const unsigned *)data;
      for (unsigned i = 0; i < slots; i++) {
         nir_if *nif = nir_push_if(b, nir_ieq_imm(b, in->src[0].ssa, i));
         nir_ssbo_atomic(b, 32, nir_imm_int(b, i), in->src[1].ssa, andi->src[2].ssa, .atomic_op = nir_atomic_op_iand);
         nir_ssbo_atomic(b, 32, nir_imm_int(b, i), in->src[1].ssa, in->src[2].ssa, .atomic_op = nir_atomic_op_ior);
         nir_pop_if(b, nif);
      }
      nir_instr_remove(prev);
      nir_instr_remove(&in->instr);
      return true;
   }
   nir_def *w = nir_load_ssbo(b, 1, 32, in->src[0].ssa, in->src[1].ssa, .align_mul = 4,
                              .access = nir_intrinsic_access(in));
   w = nir_ior(b, nir_iand(b, w, andi->src[2].ssa), in->src[2].ssa);
   nir_store_ssbo(b, w, in->src[0].ssa, in->src[1].ssa, .write_mask = 1, .align_mul = 4,
                  .access = nir_intrinsic_access(in));
   nir_instr_remove(prev);
   nir_instr_remove(&in->instr);
   return true;
}

/*
 * Metal's atomics in device memory. The slot of a device pointer is in a register; the Adreno 512 takes an SSBO atomic
 * with the slot in a register for one on a 64-bit address (the fault of T18: data | next register << 32), and does the
 * same atomic with the slot in the instruction (T3). So one atomic per slot, each behind a test of the pointer's.
 */
static bool
global_atomic(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   const unsigned slots = *(const unsigned *)data;
   if (in->intrinsic != nir_intrinsic_global_atomic && in->intrinsic != nir_intrinsic_global_atomic_swap)
      return false;
   bool swap = in->intrinsic == nir_intrinsic_global_atomic_swap, used = !nir_def_is_unused(&in->def);
   b->cursor = nir_before_instr(&in->instr);
   nir_def *slot = nir_unpack_64_2x32_split_y(b, in->src[0].ssa);
   nir_def *off = nir_unpack_64_2x32_split_x(b, in->src[0].ssa);
   nir_def *res = used ? nir_imm_intN_t(b, 0, in->def.bit_size) : NULL;
   for (unsigned i = 0; i < slots; i++) {
      nir_if *nif = nir_push_if(b, nir_ieq_imm(b, slot, i));
      nir_def *v = swap
         ? nir_ssbo_atomic_swap(b, in->def.bit_size, nir_imm_int(b, i), off, in->src[1].ssa, in->src[2].ssa,
                                .atomic_op = nir_intrinsic_atomic_op(in))
         : nir_ssbo_atomic(b, in->def.bit_size, nir_imm_int(b, i), off, in->src[1].ssa,
                           .atomic_op = nir_intrinsic_atomic_op(in));
      nir_pop_if(b, nif);
      if (used)
         res = nir_if_phi(b, v, res);
   }
   if (used)
      nir_def_rewrite_uses(&in->def, res);
   nir_instr_remove(&in->instr);
   return true;
}

/* writable textures (Metal access::write / read_write): image_deref_* -> image_* with the gallium image slot =
 * Iridium's internal binding (LVMetal binds them with set_shader_images) */
static bool
lower_image(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   switch (in->intrinsic) {
   case nir_intrinsic_image_deref_load:
   case nir_intrinsic_image_deref_store:
   case nir_intrinsic_image_deref_size:
   case nir_intrinsic_image_deref_samples:
   case nir_intrinsic_image_deref_atomic:
   case nir_intrinsic_image_deref_atomic_swap:
   case nir_intrinsic_image_deref_levels:
      break;
   default:
      return false;
   }
   nir_deref_instr *deref = nir_src_as_deref(in->src[0]);
   nir_variable *var = nir_deref_instr_get_variable(deref);
   if (!var)
      return false;
   b->cursor = nir_before_instr(&in->instr);
   nir_def *index = nir_imm_int(b, var->data.binding);
   if (deref->deref_type == nir_deref_type_array)
      index = nir_iadd(b, index, deref->arr.index.ssa);
   nir_rewrite_image_intrinsic(in, index, false);
   /* a load from a read_write texture: ir3 takes the raw path (ldgb, with dimension constants it does not set up for a
    * load that is not coherent, and no format conversion); as a sampled fetch it reads any format. What another thread
    * of the same dispatch wrote is not seen - Metal promises that only behind a texture fence */
   if (in->intrinsic == nir_intrinsic_image_load)
      nir_intrinsic_set_access(in, nir_intrinsic_access(in) | ACCESS_CAN_REORDER);
   return true;
}

/*
 * Slot packing (lv_spirv_lower with a map): VideoToolbox's transfer kernel declares 44 textures and 30 samplers, with
 * Iridium slots up to 74, of which a specialization (its function constants) keeps a few. After the constants have
 * removed the dead code, the slots still used are numbered again from 0 (textures, samplers, images apart) when one
 * of them is past the A512's limits; map->tex/samp/img[Iridium slot] = the new slot, 0xff not used. Otherwise the
 * map is the identity and the shader as before.
 * A kernel's slots are always packed: only then does the map say which of the declared textures a specialization
 * leaves unused (NRF's pyramid_downsample takes its luma or its chroma textures, by two function constants, and the
 * caller binds only those), and LVMetal skips a dispatch that has an empty texture or image slot below its highest
 * (Iridium's slots start past the buffers' binding 0, so an unpacked kernel with a buffer argument always has one).
 */
/*
 * Derivatives of 16-bit values, taken in 32 bits: a5xx's dsx/dsy on half registers gives something else (NanoUniverse's
 * globe, fwidth of a half: half of the picture was transparent; hakios saw the same on an Adreno 635).
 */
static bool
wide_deriv(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   switch (in->intrinsic) {
   case nir_intrinsic_ddx: case nir_intrinsic_ddx_fine: case nir_intrinsic_ddx_coarse:
   case nir_intrinsic_ddy: case nir_intrinsic_ddy_fine: case nir_intrinsic_ddy_coarse:
      break;
   default:
      return false;
   }
   if (in->def.bit_size != 16)
      return false;
   b->cursor = nir_before_instr(&in->instr);
   nir_intrinsic_instr *d = nir_intrinsic_instr_create(b->shader, in->intrinsic);
   d->num_components = in->num_components;
   d->src[0] = nir_src_for_ssa(nir_f2f32(b, in->src[0].ssa));
   nir_def_init(&d->instr, &d->def, in->num_components, 32);
   nir_builder_instr_insert(b, &d->instr);
   nir_def_replace(&in->def, nir_f2f16(b, &d->def));
   return true;
}

struct lv_slotmap {
   uint8_t tex[128], samp[128], img[128];
};

static void
lv_pack_slots(nir_shader *s, struct lv_slotmap *m, bool all)
{
   bool used_t[128] = { 0 }, used_s[128] = { 0 }, used_i[128] = { 0 };
   bool over = all || s->info.stage == MESA_SHADER_COMPUTE;
   nir_foreach_function_impl (impl, s) {
      nir_foreach_block (block, impl) {
         nir_foreach_instr (instr, block) {
            if (instr->type == nir_instr_type_tex) {
               nir_tex_instr *t = nir_instr_as_tex(instr);
               if (t->texture_index < 128)
                  used_t[t->texture_index] = true;
               over |= t->texture_index >= 16;
               if (nir_tex_instr_need_sampler(t)) {
                  if (t->sampler_index < 128)
                     used_s[t->sampler_index] = true;
                  over |= t->sampler_index >= 16;
               }
            } else if (instr->type == nir_instr_type_intrinsic) {
               nir_intrinsic_instr *in = nir_instr_as_intrinsic(instr);
               if (nir_intrinsic_has_image_dim(in) &&
                   nir_src_is_const(in->src[0])) {
                  unsigned i = nir_src_as_uint(in->src[0]);
                  if (i < 128)
                     used_i[i] = true;
                  over |= i >= 8;
               }
            }
         }
      }
   }
   unsigned nt = 0, ns = 0, ni = 0;
   for (unsigned i = 0; i < 128; i++) {
      m->tex[i] = over ? (used_t[i] ? nt++ : 0xff) : i;
      m->samp[i] = over ? (used_s[i] ? ns++ : 0xff) : i;
      m->img[i] = over ? (used_i[i] ? ni++ : 0xff) : i;
   }
   if (!over)
      return;
   nir_foreach_function_impl (impl, s) {
      nir_builder b = nir_builder_create(impl);
      nir_foreach_block (block, impl) {
         nir_foreach_instr (instr, block) {
            if (instr->type == nir_instr_type_tex) {
               nir_tex_instr *t = nir_instr_as_tex(instr);
               if (t->texture_index < 128 && m->tex[t->texture_index] != 0xff)
                  t->texture_index = m->tex[t->texture_index];
               if (nir_tex_instr_need_sampler(t) && t->sampler_index < 128 && m->samp[t->sampler_index] != 0xff)
                  t->sampler_index = m->samp[t->sampler_index];
            } else if (instr->type == nir_instr_type_intrinsic) {
               nir_intrinsic_instr *in = nir_instr_as_intrinsic(instr);
               if (nir_intrinsic_has_image_dim(in) && nir_src_is_const(in->src[0])) {
                  unsigned i = nir_src_as_uint(in->src[0]);
                  if (i < 128 && m->img[i] != 0xff) {
                     b.cursor = nir_before_instr(instr);
                     nir_src_rewrite(&in->src[0], nir_imm_int(&b, m->img[i]));
                  }
               }
            }
         }
      }
      nir_metadata_preserve(impl, nir_metadata_control_flow);
   }
   if (!all)
      fprintf(stderr, "lvlower: %u textures, %u samplers, %u images left of the slots (packed)\n", nt, ns, ni);
}

static int
tsize(const struct glsl_type *t, bool bindless)
{
   return glsl_count_attribute_slots(t, false);
}

/* An access outside of an image does nothing in Metal, and a load there gives 0. ir3 works out the address of an image access
 * by itself for a5xx, and the hardware takes it as it comes: MPS writes its output three slices at a time, the sixth of four
 * into whatever is behind the texture (the kernel told of mediaserverd's wild writes, one a second while the camera
 * started). So the coordinate is looked at first. The size is read where it is wanted (what is read twice is put together
 * later): held from the shader's beginning on it cost a big kernel its registers. */

static bool
image_bounds(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   if (in->intrinsic != nir_intrinsic_image_load && in->intrinsic != nir_intrinsic_image_store &&
       in->intrinsic != nir_intrinsic_image_atomic && in->intrinsic != nir_intrinsic_image_atomic_swap)
      return false;
   const enum glsl_sampler_dim dim = nir_intrinsic_image_dim(in);
   if (!nir_src_is_const(in->src[0]) || dim == GLSL_SAMPLER_DIM_BUF || dim == GLSL_SAMPLER_DIM_CUBE)
      return false;
   const unsigned nc = nir_image_intrinsic_coord_components(in);
   b->cursor = nir_before_instr(&in->instr);
   nir_def *size = nir_image_size(b, nc, 32, in->src[0].ssa, nir_imm_int(b, 0), .image_dim = dim,
                                  .image_array = nir_intrinsic_image_array(in));
   const bool gives = nir_intrinsic_infos[in->intrinsic].has_dest;
   nir_def *none = gives ? nir_imm_zero(b, in->def.num_components, in->def.bit_size) : NULL, *got = NULL;
   nir_push_if(b, nir_ball(b, nir_ult(b, nir_trim_vector(b, in->src[1].ssa, nc), size)));
   {
      nir_instr *in_place = nir_instr_clone(b->shader, &in->instr);
      nir_builder_instr_insert(b, in_place);
      if (gives)
         got = &nir_instr_as_intrinsic(in_place)->def;
   }
   nir_pop_if(b, NULL);
   if (gives)
      nir_def_rewrite_uses(&in->def, nir_if_phi(b, got, none));
   nir_instr_remove(&in->instr);
   return true;
}

/* one past the highest texture slot the shader reads */
static unsigned
textures_end(nir_shader *s)
{
   unsigned end = 0;
   nir_foreach_function_impl (impl, s) {
      nir_foreach_block (block, impl) {
         nir_foreach_instr (instr, block) {
            if (instr->type == nir_instr_type_tex)
               end = MAX2(end, nir_instr_as_tex(instr)->texture_index + 1);
         }
      }
   }
   return end;
}

/*
 * A buffer number known here and past the slots: the null pointer (LVMTL_NULL_PTR), on a way the program does not take or
 * where Metal says nothing about the outcome. Zeros and no write: the passes below keep tables by buffer number and would
 * read far behind them.
 */
static bool
lv_null_access(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   unsigned n;
   switch (in->intrinsic) {
   case nir_intrinsic_load_ssbo:
   case nir_intrinsic_ssbo_atomic:
   case nir_intrinsic_ssbo_atomic_swap:
   case nir_intrinsic_get_ssbo_size:
      n = 0;
      break;
   case nir_intrinsic_store_ssbo:
      n = 1;
      break;
   default:
      return false;
   }
   if (!nir_src_is_const(in->src[n]) || nir_src_as_uint(in->src[n]) < LVMTL_SSBO_SLOTS)
      return false;
   if (n == 0) {
      b->cursor = nir_before_instr(&in->instr);
      nir_def_rewrite_uses(&in->def, nir_imm_zero(b, in->def.num_components, in->def.bit_size));
   }
   nir_instr_remove(&in->instr);
   return true;
}

/* [[point_coord]] goes down from the point's upper edge; the driver replaces the varying as OpenGL has it, from the lower one up */
static bool
point_down(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   if (in->intrinsic != nir_intrinsic_load_interpolated_input && in->intrinsic != nir_intrinsic_load_input)
      return false;
   const int y = 1 - (int)nir_intrinsic_component(in);
   if (nir_intrinsic_io_semantics(in).location != VARYING_SLOT_PNTC || y < 0 || y >= in->def.num_components)
      return false;
   b->cursor = nir_after_instr(&in->instr);
   nir_def *v = nir_vector_insert_imm(b, &in->def, nir_fsub_imm(b, 1.0, nir_channel(b, &in->def, y)), y);
   nir_def_rewrite_uses_after(&in->def, v, v->parent_instr);
   return true;
}


/* what follows the front end, for SPIR-V (lv_spirv_lower_map) and AIR (lvair.c) alike: a5xx's I/O, memory and images,
 * the slots packed when there is a map. all: the slots packed whatever their numbers are */
static void
lv_lower_tail(nir_shader *s, gl_shader_stage stage, struct lv_slotmap *map, bool all, unsigned nbuf)
{
   /* a kernel of few buffers has them in the first slots; a draw's are of two functions */
   unsigned slots = stage == MESA_SHADER_COMPUTE && nbuf <= LVMTL_SSBO_SLOTS ? LVMTL_SSBO_SLOTS : LVMTL_ALL_SLOTS;
   NIR_PASS_V(s, nir_lower_variable_initializers, ~0);
   NIR_PASS_V(s, nir_split_var_copies);
   NIR_PASS_V(s, nir_split_per_member_structs);
   NIR_PASS_V(s, nir_lower_global_vars_to_local);
   NIR_PASS_V(s, nir_lower_var_copies);
   NIR_PASS_V(s, nir_lower_vars_to_ssa);
   NIR_PASS_V(s, nir_lower_system_values);
   NIR_PASS_V(s, nir_remove_dead_variables, nir_var_shader_in | nir_var_shader_out | nir_var_function_temp, NULL);

   if (stage == MESA_SHADER_COMPUTE) {
      /* kernels: no varyings; threadgroup memory explicit (ldl/stl); workgroup size from Iridium's SpecIds 0-2 */
      if (!s->info.shared_memory_explicit_layout)
         NIR_PASS_V(s, nir_lower_vars_to_explicit_types, nir_var_mem_shared, glsl_get_natural_size_align_bytes);
      NIR_PASS_V(s, nir_lower_explicit_io, nir_var_mem_shared, nir_address_format_32bit_offset);
      const struct nir_lower_compute_system_values_options cso = { 0 };
      NIR_PASS_V(s, nir_lower_compute_system_values, &cso);
      goto mem;
   }
   unsigned ni = 0, no = 0;
   nir_assign_io_var_locations(s, nir_var_shader_in, &ni, stage);
   nir_assign_io_var_locations(s, nir_var_shader_out, &no, stage);
   s->num_inputs = ni;
   s->num_outputs = no;
   /* as ir3_nir_lower_io_to_temporaries() (VS/FS) */
   NIR_PASS_V(s, nir_lower_io_to_temporaries, nir_shader_get_entrypoint(s), true, true);
   NIR_PASS_V(s, nir_split_var_copies);
   NIR_PASS_V(s, nir_lower_var_copies);
   NIR_PASS_V(s, nir_lower_global_vars_to_local);
   NIR_PASS_V(s, nir_lower_indirect_derefs, 0, UINT32_MAX);
   /* as ir3's own call: without use_interpolated_input every fragment input is a load_input, which ir3 reads flat
    * (ldlv, the provoking vertex's value): NRF's denoise quads came out as two flat triangles */
   NIR_PASS_V(s, nir_lower_io, nir_var_shader_in | nir_var_shader_out, tsize,
              nir_lower_io_lower_64bit_to_32 | nir_lower_io_use_interpolated_input_intrinsics);
   if (stage == MESA_SHADER_FRAGMENT)
      NIR_PASS_V(s, nir_shader_intrinsics_pass, point_down, nir_metadata_control_flow, NULL);

mem:

   NIR_PASS_V(s, nir_shader_intrinsics_pass, wide_deriv, nir_metadata_control_flow, NULL);
   NIR_PASS_V(s, nir_lower_explicit_io, nir_var_mem_push_const, nir_address_format_32bit_offset);
   NIR_PASS_V(s, nir_lower_explicit_io, nir_var_mem_ubo | nir_var_mem_ssbo, nir_address_format_32bit_index_offset);
   NIR_PASS_V(s, nir_lower_explicit_io, nir_var_mem_global, nir_address_format_64bit_global);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, global_atomic, nir_metadata_none, &slots);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, lower_res, nir_metadata_control_flow, NULL);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, widen_io, nir_metadata_control_flow, NULL);
   const nir_lower_mem_access_bit_sizes_options mo = { .callback = mem32, .modes = nir_var_mem_ssbo | nir_var_mem_ubo | nir_var_mem_shared,
                                                      .may_lower_unaligned_stores_to_atomics = true };
   NIR_PASS_V(s, nir_lower_mem_access_bit_sizes, &mo);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, unatomic, nir_metadata_none, &slots);
   NIR_PASS_V(s, nir_lower_samplers);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, lower_image, nir_metadata_control_flow, NULL);
   if (all)
      NIR_PASS_V(s, nir_shader_intrinsics_pass, image_bounds, nir_metadata_none, NULL);
   s->info.num_images = 8;
   if (half32_on()) {
      NIR_PASS_V(s, nir_lower_bit_size, half32_size, NULL);
      NIR_PASS_V(s, nir_shader_alu_pass, half32_unround, nir_metadata_control_flow, NULL);
   }
   NIR_PASS_V(s, nir_opt_dce);
   if (map) {
      /* what the function constants leave (VideoToolbox: most textures are behind constant branches) */
      bool progress;
      int rounds = 0;
      do {
         progress = false;
         NIR_PASS(progress, s, nir_copy_prop);
         NIR_PASS(progress, s, nir_opt_constant_folding);
         NIR_PASS(progress, s, nir_opt_dead_cf);
         NIR_PASS(progress, s, nir_opt_dce);
      } while (progress && ++rounds < 16);
      lv_pack_slots(s, map, all);
   }
   NIR_PASS_V(s, nir_shader_intrinsics_pass, lv_null_access, nir_metadata_control_flow, NULL);
   s->info.num_ubos = 16;
   s->info.num_ssbos = LVMTL_SSBO_SLOTS;
   nir_shader_gather_info(s, nir_shader_get_entrypoint(s));
   /* ir3 puts the images' texture descriptors behind num_textures, which gather_info counts from variables. AIR's NIR has
    * none (0: the image took texture 0's place, and a kernel read its own output instead of the picture) */
   s->info.num_textures = MAX2(s->info.num_textures, textures_end(s));
}

static nir_shader *
lv_spirv_lower_map(const uint32_t *words, size_t nwords, gl_shader_stage stage, const char *entry,
                   struct nir_spirv_specialization *spec, unsigned nspec, const nir_shader_compiler_options *nir_options,
                   struct lv_slotmap *map)
{
   const struct spirv_to_nir_options so = {
      .mediump_16bit_alu = true,
      .ubo_addr_format = nir_address_format_32bit_index_offset,
      .ssbo_addr_format = nir_address_format_32bit_index_offset,
      .phys_ssbo_addr_format = nir_address_format_64bit_global,
      .push_const_addr_format = nir_address_format_logical,
      .shared_addr_format = nir_address_format_32bit_offset,
      .global_addr_format = nir_address_format_64bit_global,
   };
   nir_shader *s = spirv_to_nir(words, nwords, spec, nspec, stage, entry, &so, nir_options);
   if (!s)
      return NULL;
   s->info.num_ubos = 0;
   s->info.num_ssbos = 0;

   NIR_PASS_V(s, nir_lower_variable_initializers, nir_var_function_temp);
   NIR_PASS_V(s, nir_lower_returns);
   NIR_PASS_V(s, nir_inline_functions);
   NIR_PASS_V(s, nir_copy_prop);
   NIR_PASS_V(s, nir_opt_deref);
   nir_remove_non_entrypoints(s);
   if (map) {
      /* the constants first: VideoToolbox's kernel is mostly variants its constants rule out (3.5 MB of SPIR-V) */
      bool progress;
      int rounds = 0;
      do {
         progress = false;
         NIR_PASS(progress, s, nir_copy_prop);
         NIR_PASS(progress, s, nir_opt_constant_folding);
         NIR_PASS(progress, s, nir_opt_dead_cf);
         NIR_PASS(progress, s, nir_opt_dce);
      } while (progress && ++rounds < 16);
   }
   lv_lower_tail(s, stage, map, false, 0);
   return s;
}

/*
 * A kernel's parameters as constants. A Metal kernel reads its `constant` arguments through a pointer: here an SSBO load by every
 * thread, about 6 ns a pixel each on the A512 (fitted over five of Portrait's kernels: the loads were most of their time, the
 * textures and the image writes next to nothing). The pointers themselves come from UBO 1 and are pushed to the constant registers;
 * a load whose address is such a pointer plus a constant below LV_PARAM_BYTES is taken from UBO 1 too, where the dispatch puts a
 * copy of the buffer's first bytes behind the pointers (bind_stage).
 * params: the pointers read so (need: how many bytes of each); writes: the pointers the kernel writes through (~0: not known).
 */
#define LV_PARAM_BYTES 512u     /* (CoreAnimation puts a colour matrix, 40 bytes, at 128; osu! reads up to 272) */
#define LV_PARAM_AT(p) (128u + (p) * LV_PARAM_BYTES)

struct lv_params {
   uint16_t params, writes;
   uint16_t need[16];           /* (up to LV_PARAM_BYTES, that too) */
};

static bool
lv_ptr64(nir_scalar s, unsigned *p, uint64_t *off)
{
   *off = 0;
   for (int i = 0; i < 16; i++) {
      s = nir_scalar_chase_movs(s);
      if (nir_scalar_is_intrinsic(s)) {
         nir_intrinsic_instr *in = nir_instr_as_intrinsic(s.def->parent_instr);
         if (in->intrinsic != nir_intrinsic_load_ubo || s.def->bit_size != 64 || !nir_src_is_const(in->src[0]) ||
             nir_src_as_uint(in->src[0]) != 1 || !nir_src_is_const(in->src[1]))
            return false;
         const unsigned at = nir_src_as_uint(in->src[1]) + s.comp * 8;
         *p = at / 8;
         return at % 8 == 0 && at < 128;
      }
      if (!nir_scalar_is_alu(s))
         return false;
      const nir_op op = nir_scalar_alu_op(s);
      if (op == nir_op_iadd) {
         nir_scalar a = nir_scalar_chase_alu_src(s, 0), b = nir_scalar_chase_alu_src(s, 1);
         if (nir_scalar_is_const(b)) {
            *off += nir_scalar_as_uint(b);
            s = a;
         } else if (nir_scalar_is_const(a)) {
            *off += nir_scalar_as_uint(a);
            s = b;
         } else {
            return false;
         }
         continue;
      }
      if (op == nir_op_pack_64_2x32_split || op == nir_op_pack_64_2x32) {
         nir_scalar lo, hi;
         if (op == nir_op_pack_64_2x32) {       /* (one source of two components) */
            const nir_alu_src *v = &nir_instr_as_alu(s.def->parent_instr)->src[0];
            lo = nir_get_scalar(v->src.ssa, v->swizzle[0]);
            hi = nir_get_scalar(v->src.ssa, v->swizzle[1]);
         } else {
            lo = nir_scalar_chase_alu_src(s, 0);
            hi = nir_scalar_chase_alu_src(s, 1);
         }
         lo = nir_scalar_chase_movs(lo);
         hi = nir_scalar_chase_movs(hi);
         if (!nir_scalar_is_intrinsic(lo) || !nir_scalar_is_intrinsic(hi) || lo.def != hi.def || hi.comp != lo.comp + 1)
            return false;
         nir_intrinsic_instr *in = nir_instr_as_intrinsic(lo.def->parent_instr);
         if (in->intrinsic != nir_intrinsic_load_ubo || lo.def->bit_size != 32 || !nir_src_is_const(in->src[0]) ||
             nir_src_as_uint(in->src[0]) != 1 || !nir_src_is_const(in->src[1]))
            return false;
         const unsigned at = nir_src_as_uint(in->src[1]) + lo.comp * 4;
         *p = at / 8;
         return at % 8 == 0 && at < 128;
      }
      return false;
   }
   return false;
}

/* half of a pointer, the low one (its constant offset too) or the high one */
static bool
lv_ptr_half(nir_scalar s, bool high, unsigned *p, uint64_t *off)
{
   s = nir_scalar_chase_movs(s);
   *off = 0;
   if (nir_scalar_is_alu(s))
      return nir_scalar_alu_op(s) == (high ? nir_op_unpack_64_2x32_split_y : nir_op_unpack_64_2x32_split_x) &&
             lv_ptr64(nir_scalar_chase_alu_src(s, 0), p, off);
   if (!nir_scalar_is_intrinsic(s))
      return false;
   nir_intrinsic_instr *in = nir_instr_as_intrinsic(s.def->parent_instr);
   if (in->intrinsic != nir_intrinsic_load_ubo || s.def->bit_size != 32 || !nir_src_is_const(in->src[0]) ||
       nir_src_as_uint(in->src[0]) != 1 || !nir_src_is_const(in->src[1]))
      return false;
   const unsigned at = nir_src_as_uint(in->src[1]) + s.comp * 4;
   *p = at / 8;
   return at % 8 == (high ? 4 : 0) && at < 128;
}

/* the low half of a pointer with constants added to it */
static bool
lv_ptr_low(nir_scalar lo, unsigned *p, uint64_t *off)
{
   uint64_t add = 0, b;
   for (int i = 0; i < 8; i++) {
      lo = nir_scalar_chase_movs(lo);
      if (!nir_scalar_is_alu(lo) || nir_scalar_alu_op(lo) != nir_op_iadd)
         break;
      nir_scalar x = nir_scalar_chase_alu_src(lo, 0), y = nir_scalar_chase_alu_src(lo, 1);
      if (nir_scalar_is_const(y)) {
         add += nir_scalar_as_uint(y);
         lo = x;
      } else if (nir_scalar_is_const(x)) {
         add += nir_scalar_as_uint(x);
         lo = y;
      } else {
         return false;
      }
   }
   if (!lv_ptr_half(lo, false, p, &b))
      return false;
   *off = b + add;
   return true;
}

/*
 * The address of an SSBO access (slot, offset: the halves of one pointer, constants added to either form). A 16-bit value is
 * loaded as the word around it, `offset & ~3`: the pointers themselves are multiples of 4 here (params_copy sees to that).
 */
static bool
lv_ptr(nir_src *slot, nir_src *offset, unsigned *p, uint64_t *off)
{
   nir_scalar lo = nir_scalar_chase_movs(nir_get_scalar(offset->ssa, 0));
   uint64_t a;
   unsigned ph;
   bool down = false;
   if (nir_scalar_is_alu(lo) && nir_scalar_alu_op(lo) == nir_op_iand) {
      nir_scalar x = nir_scalar_chase_alu_src(lo, 0), y = nir_scalar_chase_alu_src(lo, 1);
      if (!nir_scalar_is_const(y) || nir_scalar_as_uint(y) != 0xfffffffcu)
         return false;
      lo = x;
      down = true;
   }
   if (!lv_ptr_half(nir_get_scalar(slot->ssa, 0), true, &ph, &a) || !lv_ptr_low(lo, p, off) || ph != *p)
      return false;
   if (down)
      *off &= ~3ull;
   return true;
}

/* the pointer an access goes through whatever is added to it; -1: not found */
static int
lv_ptr_of(nir_src *slot)
{
   nir_scalar s = nir_scalar_chase_movs(nir_get_scalar(slot->ssa, 0));
   if (!nir_scalar_is_alu(s) || nir_scalar_alu_op(s) != nir_op_unpack_64_2x32_split_y)
      return -1;
   s = nir_scalar_chase_movs(nir_scalar_chase_alu_src(s, 0));
   for (int i = 0; i < 16; i++) {
      unsigned p;
      uint64_t off;
      if (lv_ptr64(s, &p, &off))
         return (int)p;
      if (!nir_scalar_is_alu(s) || nir_scalar_alu_op(s) != nir_op_iadd)
         return -1;
      nir_scalar a = nir_scalar_chase_movs(nir_scalar_chase_alu_src(s, 0)), b = nir_scalar_chase_movs(nir_scalar_chase_alu_src(s, 1));
      const bool pa = lv_ptr64(a, &p, &off), pb = lv_ptr64(b, &p, &off);
      if (pa == pb)
         return -1;             /* (two pointers, or a deeper sum: not worth finding) */
      s = pa ? a : b;
   }
   return -1;
}

static bool
lv_params_scan(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   struct lv_params *k = data;
   (void)b;
   const int src = in->intrinsic == nir_intrinsic_store_ssbo ? 1 :
                   in->intrinsic == nir_intrinsic_ssbo_atomic || in->intrinsic == nir_intrinsic_ssbo_atomic_swap ? 0 : -1;
   if (src >= 0) {
      const int p = lv_ptr_of(&in->src[src]);
      k->writes |= p >= 0 ? 1u << p : 0xffffu;
   }
   return false;
}

static bool
lv_params_lower(nir_builder *b, nir_intrinsic_instr *in, void *data)
{
   struct lv_params *k = data;
   unsigned p;
   uint64_t off;
   if (in->intrinsic != nir_intrinsic_load_ssbo || in->def.bit_size != 32 || !lv_ptr(&in->src[0], &in->src[1], &p, &off))
      return false;
   const unsigned size = in->def.num_components * 4;
   if (off % 4 != 0 || off + size > LV_PARAM_BYTES || (k->writes & (1u << p)))
      return false;
   b->cursor = nir_before_instr(&in->instr);
   const unsigned at = LV_PARAM_AT(p) + (unsigned)off;
   nir_def *v = nir_load_ubo(b, in->def.num_components, 32, nir_imm_int(b, 1), nir_imm_int(b, at), .align_mul = 4,
                             .align_offset = 0, .range_base = at, .range = size);
   nir_def_replace(&in->def, v);
   k->params |= 1u << p;
   k->need[p] = MAX2(k->need[p], off + size);
   return true;
}

/*
 * ... and the place of such a value in its word, `word >> ((address & 3) * 8)`: known. (CoreAnimation's gradients: a half,
 * loaded by every pixel of the wallpaper.)
 */
static bool
lv_params_shift(nir_builder *b, nir_alu_instr *a, void *data)
{
   const struct lv_params *k = data;
   if ((a->op != nir_op_ushr && a->op != nir_op_ishl && a->op != nir_op_ishr) || a->def.num_components != 1)
      return false;
   nir_scalar s = nir_scalar_chase_movs(nir_get_scalar(a->src[1].src.ssa, a->src[1].swizzle[0]));
   if (!nir_scalar_is_alu(s) || (nir_scalar_alu_op(s) != nir_op_ishl && nir_scalar_alu_op(s) != nir_op_imul))
      return false;
   nir_scalar by = nir_scalar_chase_alu_src(s, 1), lo = nir_scalar_chase_movs(nir_scalar_chase_alu_src(s, 0));
   if (!nir_scalar_is_const(by) || nir_scalar_as_uint(by) != (nir_scalar_alu_op(s) == nir_op_ishl ? 3 : 8))
      return false;
   if (nir_scalar_is_alu(lo) && nir_scalar_alu_op(lo) == nir_op_iand) {         /* (left out when nothing sees the difference) */
      nir_scalar three = nir_scalar_chase_alu_src(lo, 1);
      if (!nir_scalar_is_const(three) || nir_scalar_as_uint(three) != 3)
         return false;
      lo = nir_scalar_chase_alu_src(lo, 0);
   }
   unsigned p;
   uint64_t off;
   if (!lv_ptr_low(lo, &p, &off) || !(k->params & (1u << p)))
      return false;
   b->cursor = nir_before_instr(&a->instr);
   if ((off & 3) == 0) {
      nir_def_replace(&a->def, nir_mov_alu(b, a->src[0], 1));
      return true;
   }
   nir_src_rewrite(&a->src[1].src, nir_imm_int(b, (int)(off & 3) * 8));
   a->src[1].swizzle[0] = 0;
   return true;
}

/* true: some loads are constants now, k says which copies the dispatch has to bring */
static bool
lv_params_to_consts(nir_shader *s, struct lv_params *k)
{
   memset(k, 0, sizeof(*k));
   bool progress;
   int rounds = 0;
   do {
      progress = false;
      NIR_PASS(progress, s, nir_copy_prop);
      NIR_PASS(progress, s, nir_opt_constant_folding);
      NIR_PASS(progress, s, nir_opt_dce);
   } while (progress && ++rounds < 8);
   nir_shader_intrinsics_pass(s, lv_params_scan, nir_metadata_all, k);
   NIR_PASS_V(s, nir_shader_intrinsics_pass, lv_params_lower, nir_metadata_control_flow, k);
   if (k->params) {
      NIR_PASS_V(s, nir_shader_alu_pass, lv_params_shift, nir_metadata_control_flow, k);
      NIR_PASS_V(s, nir_copy_prop);
      NIR_PASS_V(s, nir_opt_dce);
   }
   return k->params != 0;
}

/*
 * Comparisons of a draw's parameters with constants or with each other, `if (g_IsMasking)`: the same for every pixel of the draw,
 * and known to the CPU, which has the parameters' copy. A shader made for how they come out has only the code that runs. (osu!
 * draws everything with one function of 500 instructions, nearly all of them behind such questions.) What is kept is the answers,
 * not the values: those of a fading picture are new in each frame, the answers are not.
 */
#define LV_CONDS 32

struct lv_conds {
   unsigned n;
   struct lv_cond {
      uint16_t op;              /* nir_op */
      uint16_t at[2];           /* the operand's place in UBO 1; 0: `value` */
      uint32_t value[2];
   } c[LV_CONDS];
};

static bool
lv_cond_of(const nir_alu_instr *a, struct lv_cond *c)
{
   switch (a->op) {
   case nir_op_ieq: case nir_op_ine: case nir_op_ilt: case nir_op_ige: case nir_op_ult: case nir_op_uge:
   case nir_op_feq: case nir_op_fneu: case nir_op_flt: case nir_op_fge:
      break;
   default:
      return false;
   }
   memset(c, 0, sizeof(*c));
   c->op = a->op;
   if (a->def.num_components != 1 || a->def.bit_size != 1)
      return false;
   for (unsigned i = 0; i < 2; i++) {
      const nir_scalar s = nir_scalar_chase_movs(nir_get_scalar(a->src[i].src.ssa, a->src[i].swizzle[0]));
      if (s.def->bit_size != 32)
         return false;
      if (nir_scalar_is_const(s)) {
         c->value[i] = nir_scalar_as_uint(s);
         continue;
      }
      if (!nir_scalar_is_intrinsic(s))
         return false;
      const nir_intrinsic_instr *in = nir_instr_as_intrinsic(s.def->parent_instr);
      if (in->intrinsic != nir_intrinsic_load_ubo || !nir_src_is_const(in->src[0]) || nir_src_as_uint(in->src[0]) != 1 ||
          !nir_src_is_const(in->src[1]))
         return false;
      const uint64_t at = nir_src_as_uint(in->src[1]) + s.comp * 4;
      if (at < LV_PARAM_AT(0) || at % 4 != 0 || at + 4 > LV_PARAM_AT(16))
         return false;
      c->at[i] = (uint16_t)at;
   }
   return c->at[0] || c->at[1];
}

static int
lv_cond_index(const struct lv_conds *k, const struct lv_cond *c)
{
   for (unsigned i = 0; i < k->n; i++) {
      if (!memcmp(&k->c[i], c, sizeof(*c)))
         return (int)i;
   }
   return -1;
}

static bool
lv_cond_note(nir_builder *b, nir_alu_instr *a, void *data)
{
   struct lv_conds *k = data;
   struct lv_cond c;
   (void)b;
   if (k->n < LV_CONDS && lv_cond_of(a, &c) && lv_cond_index(k, &c) < 0)
      k->c[k->n++] = c;
   return false;
}

struct lv_conds_set {
   const struct lv_conds *k;
   uint32_t is;
};

static bool
lv_cond_set(nir_builder *b, nir_alu_instr *a, void *data)
{
   const struct lv_conds_set *w = data;
   struct lv_cond c;
   int i;
   if (!lv_cond_of(a, &c) || (i = lv_cond_index(w->k, &c)) < 0)
      return false;
   b->cursor = nir_before_instr(&a->instr);
   nir_def_replace(&a->def, nir_imm_bool(b, w->is >> i & 1));
   return true;
}

/* after lv_params_to_consts: the questions there are */
static void
lv_conds_find(nir_shader *s, struct lv_conds *k)
{
   memset(k, 0, sizeof(*k));
   nir_shader_alu_pass(s, lv_cond_note, nir_metadata_all, k);
}

/* ... answered: bit i of `is` for question i */
static void
lv_conds_answer(nir_shader *s, const struct lv_conds *k, uint32_t is)
{
   struct lv_conds_set w = { k, is };
   NIR_PASS_V(s, nir_shader_alu_pass, lv_cond_set, nir_metadata_control_flow, &w);
   NIR_PASS_V(s, nir_opt_constant_folding);
   NIR_PASS_V(s, nir_opt_dead_cf);
   NIR_PASS_V(s, nir_opt_dce);
}

/* false: one of the numbers is none (NaN), or so small that the GPU may take it for 0 */
static bool
lv_conds_ask(const struct lv_conds *k, const uint8_t *ubo, uint32_t *is)
{
   *is = 0;
   for (unsigned i = 0; i < k->n; i++) {
      const struct lv_cond *c = &k->c[i];
      uint32_t u[2];
      float f[2];
      for (unsigned j = 0; j < 2; j++) {
         u[j] = c->value[j];
         if (c->at[j])
            memcpy(&u[j], ubo + c->at[j], 4);
      }
      memcpy(f, u, sizeof(f));
      const bool real = c->op == nir_op_feq || c->op == nir_op_fneu || c->op == nir_op_flt || c->op == nir_op_fge;
      for (unsigned j = 0; real && j < 2; j++) {
         const uint32_t e = u[j] & 0x7f800000u, m = u[j] & 0x007fffffu;
         if (m != 0 && (e == 0 || e == 0x7f800000u))
            return false;
      }
      bool r = false;
      switch (c->op) {
      case nir_op_ieq: r = u[0] == u[1]; break;
      case nir_op_ine: r = u[0] != u[1]; break;
      case nir_op_ilt: r = (int32_t)u[0] < (int32_t)u[1]; break;
      case nir_op_ige: r = (int32_t)u[0] >= (int32_t)u[1]; break;
      case nir_op_ult: r = u[0] < u[1]; break;
      case nir_op_uge: r = u[0] >= u[1]; break;
      case nir_op_feq: r = f[0] == f[1]; break;
      case nir_op_fneu: r = f[0] != f[1]; break;
      case nir_op_flt: r = f[0] < f[1]; break;
      case nir_op_fge: r = f[0] >= f[1]; break;
      }
      *is |= (uint32_t)r << i;
   }
   return true;
}

static nir_shader *
lv_spirv_lower(const uint32_t *words, size_t nwords, gl_shader_stage stage, const char *entry,
               struct nir_spirv_specialization *spec, unsigned nspec, const nir_shader_compiler_options *nir_options)
{
   return lv_spirv_lower_map(words, nwords, stage, entry, spec, nspec, nir_options, NULL);
}
