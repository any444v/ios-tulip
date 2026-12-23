/*
 * tulip GPU step 4: a draw of LVMetal's as Adreno 5xx commands (see lv5.h).
 *
 * Through Gallium a draw costs 12 us and more of the phone's processor: a dozen calls bind its state object by object, the
 * driver finds out what changed by flags (everything that was bound again), and builds the registers of the two shaders
 * each time. Here lvmtl.c hands over the draw whole. What a pair of shaders needs set is written once and copied from
 * then on; the rest is compared by value with what the last draw left, and only what differs is written.
 *
 * What the last draw left is known only while nobody else writes into the same commands: the place where lv5_draw stopped
 * and the batch's number are kept, and when either is another one, everything is written again. The other way round,
 * Gallium is told that all of its state is to be written again.
 *
 * Left to Gallium (lv5_draw returns false): images, multisampled targets, queries, stream output, a compressed target that
 * is read by anything but a quad, compressed textures read in another format, more than the tables here hold.
 */
#include "pipe/p_state.h"
#include "util/format/u_format.h"
#include "util/half_float.h"
#include "util/u_inlines.h"
#include "util/u_memory.h"
#include "util/u_prim.h"
#include "util/u_upload_mgr.h"

#include "freedreno_batch.h"
#include "freedreno_context.h"
#include "freedreno_query_hw.h"
#include "freedreno_resource.h"
#include "freedreno_state.h"

#include "fd5_blend.h"
#include "fd5_context.h"
#include "fd5_draw.h"
#include "fd5_emit.h"
#include "fd5_format.h"
#include "fd5_program.h"
#include "fd5_rasterizer.h"
#include "fd5_resource.h"
#include "fd5_texture.h"
#include "fd5_zsa.h"
#include "lv5.h"

int lv5_wfi = 1;

/* ---- a pair of shaders: the commands that set it up, written by fd5_program_emit into memory of ours ---- */

struct lv5_ring {
   struct fd_ringbuffer base;
   struct fd_bo *bo[16];
   unsigned nbo;
   bool over;
};

static void
rec_bo(struct fd_ringbuffer *ring, struct fd_bo *bo)
{
   struct lv5_ring *r = (struct lv5_ring *)ring;
   for (unsigned i = 0; i < r->nbo; i++) {
      if (r->bo[i] == bo)
         return;
   }
   if (r->nbo < ARRAY_SIZE(r->bo))
      r->bo[r->nbo++] = bo;
   else
      r->over = true;
}

static void
rec_reloc(struct fd_ringbuffer *ring, const struct fd_reloc *reloc)
{
   *ring->cur++ = (uint32_t)reloc->iova;
   *ring->cur++ = (uint32_t)(reloc->iova >> 32);
   rec_bo(ring, reloc->bo);
}

static void
rec_grow(struct fd_ringbuffer *ring, uint32_t size)
{
   (void)size;
   ((struct lv5_ring *)ring)->over = true;
   ring->cur = ring->start;
}

static const struct fd_ringbuffer_funcs rec_funcs = { .grow = rec_grow, .emit_bo = rec_bo, .emit_reloc = rec_reloc };

/* what ir3_const.h wants of its includer; used for the immediates only */
static void
emit_const_user(struct fd_ringbuffer *ring, const struct ir3_shader_variant *v, uint32_t regid, uint32_t sizedwords,
                const uint32_t *dwords)
{
   OUT_PKT7(ring, CP_LOAD_STATE4, 3 + sizedwords);
   OUT_RING(ring, CP_LOAD_STATE4_0_DST_OFF(regid / 4) | CP_LOAD_STATE4_0_STATE_SRC(SS4_DIRECT) |
                     CP_LOAD_STATE4_0_STATE_BLOCK(fd4_stage2shadersb(v->type)) | CP_LOAD_STATE4_0_NUM_UNIT(sizedwords / 4));
   OUT_RING(ring, CP_LOAD_STATE4_1_EXT_SRC_ADDR(0) | CP_LOAD_STATE4_1_STATE_TYPE(ST4_CONSTANTS));
   OUT_RING(ring, CP_LOAD_STATE4_2_EXT_SRC_ADDR_HI(0));
   for (unsigned i = 0; i < sizedwords; i++)
      OUT_RING(ring, dwords[i]);
}

static void
emit_const_bo(struct fd_ringbuffer *ring, const struct ir3_shader_variant *v, uint32_t regid, uint32_t offset,
              uint32_t sizedwords, struct fd_bo *bo)
{
   OUT_PKT7(ring, CP_LOAD_STATE4, 3);
   OUT_RING(ring, CP_LOAD_STATE4_0_DST_OFF(regid / 4) | CP_LOAD_STATE4_0_STATE_SRC(SS4_INDIRECT) |
                     CP_LOAD_STATE4_0_STATE_BLOCK(fd4_stage2shadersb(v->type)) | CP_LOAD_STATE4_0_NUM_UNIT(sizedwords / 4));
   OUT_RELOC(ring, bo, offset, CP_LOAD_STATE4_1_STATE_TYPE(ST4_CONSTANTS), 0);
}

static bool
is_stateobj(struct fd_ringbuffer *ring)
{
   return false;
}

static void
emit_const_ptrs(struct fd_ringbuffer *ring, const struct ir3_shader_variant *v, uint32_t dst_offset, uint32_t num,
                struct fd_bo **bos, uint32_t *offsets)
{
   unreachable("lv5: not through here");
}

#include "ir3_const.h"

struct lv5_prog {
   struct lv5_prog *next;
   void *cso[2];
   const struct ir3_shader_variant *v[2];       /* NULL: they do not compile */
   uint32_t *dw;
   unsigned ndw, nbo, max_loc;
   struct fd_bo *bo[16];
   struct fd_bo *pvt[2];                        /* the private memory the commands name: another one, they are written again */
   struct {
      unsigned n;
      struct {
         uint16_t dst, src, size;               /* vec4s; bytes; dwords */
      } r[IR3_MAX_UBO_PUSH_RANGES];
      int ptr_dst;                              /* vec4 of the constant buffers' addresses, -1: the shader has them all */
      unsigned nptr;
      int data;                                 /* which of those is the shader's own data */
   } c[2];
   uint32_t reads[2];                           /* the textures they read */
   unsigned const_dw;
   uint32_t comp;                               /* RB_RENDER_COMPONENTS of what the fragment shader writes */
   int dp_dst;                                  /* vec4 of the vertex shader's driver parameters, -1: none */
   unsigned dp_size;
};

static struct lv5_prog *progs[256];

static unsigned
prog_at(const void *vs, const void *fs)
{
   const uintptr_t h = (uintptr_t)vs / 32 * 31 + (uintptr_t)fs / 32;
   return (h ^ h >> 8 ^ h >> 16) & 255;
}

static void
prog_write(struct fd_context *ctx, struct lv5_prog *g) assert_dt
{
   static uint32_t room[8192];
   struct lv5_ring r = { .base = { .cur = room, .start = room, .end = room + ARRAY_SIZE(room), .funcs = &rec_funcs, .size = sizeof(room) } };
   struct fd5_program_state st = { .bs = g->v[0], .vs = g->v[0], .fs = g->v[1] };
   struct fd5_emit emit = { .prog = &st, .key = { .vs = g->cso[0], .fs = g->cso[1] } };

   fd5_program_emit(ctx, &r.base, &emit);
   ir3_emit_immediates(g->v[0], &r.base);
   ir3_emit_immediates(g->v[1], &r.base);
   free(g->dw);
   g->dw = NULL;
   g->ndw = r.base.cur - r.base.start;
   if (r.over || !(g->dw = malloc(g->ndw * 4))) {
      g->v[0] = NULL;
      return;
   }
   memcpy(g->dw, room, g->ndw * 4);
   memcpy(g->bo, r.bo, sizeof(g->bo));
   g->nbo = r.nbo;
   g->max_loc = fd5_context(ctx)->max_loc;
   for (unsigned s = 0; s < 2; s++)
      g->pvt[s] = ctx->pvtmem[g->v[s]->pvtmem_per_wave].bo;
}

static struct lv5_prog *
prog_make(struct fd_context *ctx, void *vs, void *fs) assert_dt
{
   struct lv5_prog *g = CALLOC_STRUCT(lv5_prog);
   struct ir3_cache_key key;

   if (!g)
      return NULL;
   memset(&key, 0, sizeof(key));
   key.vs = vs;
   key.fs = fs;
   g->cso[0] = vs;
   g->cso[1] = fs;
   g->dp_dst = -1;
   struct ir3_program_state *st = ir3_cache_lookup(ctx->shader_cache, &key, &ctx->debug);
   if (st) {
      g->v[0] = fd5_program_state(st)->vs;
      g->v[1] = fd5_program_state(st)->fs;
   }
   for (unsigned s = 0; s < 2 && g->v[0]; s++) {
      const struct ir3_shader_variant *v = g->v[s];
      const struct ir3_const_state *cs = ir3_const_state(v);
      const unsigned len = 16 * v->constlen;
      const struct ir3_shader *sh = ir3_get_shader(g->cso[s]);

      g->reads[s] = sh && sh->nir ? sh->nir->info.textures_used[0] : ~0u;
      for (unsigned i = 0; i < cs->ubo_state.num_enabled; i++) {
         const struct ir3_ubo_range *u = &cs->ubo_state.range[i];
         if (u->ubo.block != 1 || u->ubo.block == cs->consts_ubo.idx || len <= u->offset || u->start >= u->end)
            continue;                  /* (buffer 0 is never bound; the shader's data comes with the immediates) */
         g->c[s].r[g->c[s].n].dst = u->offset / 16;
         g->c[s].r[g->c[s].n].src = u->start;
         g->c[s].r[g->c[s].n].size = MIN2(u->end - u->start, len - u->offset) / 4;
         g->const_dw += 4 + g->c[s].r[g->c[s].n++].size;
      }
      g->c[s].ptr_dst = -1;
      g->c[s].data = cs->consts_ubo.idx;
      if (ir3_const_can_upload(&cs->allocs, IR3_CONST_ALLOC_UBO_PTRS, v->constlen) && cs->num_ubos) {
         g->c[s].ptr_dst = cs->allocs.consts[IR3_CONST_ALLOC_UBO_PTRS].offset_vec4;
         g->c[s].nptr = cs->num_ubos;
         g->const_dw += 4 + 2 * align(cs->num_ubos, 2);
      }
      if (s == 0 && v->need_driver_params) {
         g->dp_dst = cs->allocs.consts[IR3_CONST_ALLOC_DRIVER_PARAMS].offset_vec4;
         g->dp_size = MIN2(cs->num_driver_params, (v->constlen - g->dp_dst) * 4);
         g->const_dw += 4 + g->dp_size;
      }
   }
   if (g->v[0]) {
      g->comp = fd5_mrt_components(g->v[1]);
      prog_write(ctx, g);
   }
   struct lv5_prog **at = &progs[prog_at(vs, fs)];
   g->next = *at;
   *at = g;
   return g;
}

static struct lv5_prog *
prog_of(struct fd_context *ctx, void *vs, void *fs) assert_dt
{
   struct lv5_prog *g = progs[prog_at(vs, fs)];
   while (g && (g->cso[0] != vs || g->cso[1] != fs))
      g = g->next;
   if (!g)
      g = prog_make(ctx, vs, fs);
   if (!g || !g->v[0])
      return NULL;
   if (unlikely(g->pvt[0] != ctx->pvtmem[g->v[0]->pvtmem_per_wave].bo || g->pvt[1] != ctx->pvtmem[g->v[1]->pvtmem_per_wave].bo))
      prog_write(ctx, g);
   return g->v[0] ? g : NULL;
}

/* ---- the border colours: a table of our own, each colour once and for good ---- */

struct border {                        /* (fd5_emit.c: struct bcolor_entry) */
   uint32_t fp32[4];
   uint16_t ui16[4];
   int16_t si16[4];
   uint16_t fp16[4], rgb565, rgb5a1, rgba4;
   uint8_t pad0[2], ui8[4];
   int8_t si8[4];
   uint32_t rgb10a2, z24;
   uint16_t srgb[4];
   uint8_t pad1[56];
} PACKED;

#define BORDERS 32
static struct fd_bo *border_bo;
static float border_of[BORDERS][4];
static unsigned nborder;

static int
border_slot(struct fd_context *ctx, const struct pipe_sampler_state *s)
{
   const float *f = s->border_color.f;
   STATIC_ASSERT(sizeof(struct border) == 0x80);

   for (unsigned i = 0; i < nborder; i++) {
      if (memcmp(border_of[i], f, 16) == 0)
         return i;
   }
   if (nborder == BORDERS || s->border_color_format != PIPE_FORMAT_R32G32B32A32_FLOAT)
      return -1;
   if (!border_bo && !(border_bo = fd_bo_new(ctx->screen->dev, BORDERS * sizeof(struct border), 0, "lv5 border colours")))
      return -1;
   struct border e;
   memset(&e, 0, sizeof(e));
   for (unsigned c = 0; c < 4; c++) {
      const float u = CLAMP(f[c], 0, 1), n = CLAMP(f[c], -1, 1);
      e.fp32[c] = fui(f[c]);
      e.fp16[c] = _mesa_float_to_half(f[c]);
      e.srgb[c] = _mesa_float_to_half(u);
      e.ui16[c] = u * 0xffff;
      e.si16[c] = n * 0x7fff;
      e.ui8[c] = u * 0xff;
      e.si8[c] = n * 0x7f;
      if (c < 3)
         e.rgb565 |= c == 1 ? (int)(u * 0x3f) << 5 : (int)(u * 0x1f) << (c ? 11 : 0);
      e.rgb5a1 |= c == 3 ? (u > 0.5f ? 0x8000 : 0) : (int)(u * 0x1f) << (c * 5);
      e.rgb10a2 |= c == 3 ? (uint32_t)(u * 0x3) << 30 : (uint32_t)(u * 0x3ff) << (c * 10);
      e.rgba4 |= (int)(u * 0xf) << (c * 4);
      if (c == 0)
         e.z24 = u * 0xffffff;
   }
   memcpy((struct border *)fd_bo_map(border_bo) + nborder, &e, sizeof(e));
   memcpy(border_of[nborder], f, 16);
   return nborder++;
}

/* ---- what the last draw left ---- */

static struct {
   unsigned seqno;                     /* of the batch */
   const uint32_t *cur;                /* where it stopped; NULL: nothing is known */
   const struct lv5_prog *prog;
   const void *zsa, *blend, *rast, *velems;
   bool border;
   uint32_t render_cntl, depth_plane, lrz, prim_cntl, restart, stencil[2], scissor[2], vfd[2], color[4], vp[6];
   unsigned nssbo, nvb;
   uint32_t ssbo[LV5_SSBO * 4], vb[LV5_VB * 4];
   struct {
      unsigned nsamp, ntex, ubo_size;
      uint32_t samp[LV5_TEX * 4], tex[LV5_TEX * 12];
      uint8_t ubo[LV5_UBO];
      struct pipe_resource *up;        /* its constant buffer in the GPU's memory (shaders that load from it) */
      unsigned up_offset;
   } st[2];
   uint32_t dp[4];
   uint32_t bound, comp;                        /* RB_RENDER_COMPONENTS: of the targets there are; as it was sent */
} was;

void
lv5_forget(struct pipe_context *pctx, void *cso)
{
   (void)pctx;
   was.cur = NULL;
   for (unsigned i = 0; i < ARRAY_SIZE(progs); i++) {
      for (struct lv5_prog **p = &progs[i], *g; (g = *p) != NULL;) {
         if (g->cso[0] == cso || g->cso[1] == cso) {
            *p = g->next;
            free(g->dw);
            free(g);
         } else {
            p = &g->next;
         }
      }
   }
}

/* A batch that has read a buffer goes before the one that writes it, whatever is drawn in it later: the draws after a kernel in
 * the middle of a pass need another (fd_launch_grid puts the old one back). */
void
lv5_split(struct pipe_context *pctx) in_dt
{
   struct fd_context *ctx = fd_context(pctx);

   if (!ctx->batch)
      return;
   fd_batch_finish_queries(ctx->batch);
   fd_batch_reference(&ctx->batch, NULL);
   fd_context_all_dirty(ctx);
   was.cur = NULL;
}

void
lv5_barrier(struct pipe_context *pctx) in_dt
{
   struct fd_context *ctx = fd_context(pctx);
   struct fd_batch *batch = ctx->batch;
   const bool known = batch && was.cur && was.seqno == batch->seqno && was.cur == batch->draw->cur;

   pctx->texture_barrier(pctx, 0);
   if (known && ctx->batch == batch)
      was.cur = batch->draw->cur;      /* (events and cache maintenance: no state) */
}

/* for lv5check.c: the last draw wrote everything; its buffers */
static bool lv5_all;
static unsigned lv5_nssbo;

/* ---- the draw ---- */

/* resources the batch has not yet, and the targets when the batch or the depth state is new (freedreno_draw.c:
 * batch_draw_tracking_for_dirty_bits) */
static void
track(struct fd_context *ctx, struct fd_batch *batch, const struct lv5_draw *d, bool targets) assert_dt
{
   struct pipe_resource *r[2 * LV5_TEX + LV5_SSBO + LV5_VB + 1];
   unsigned n = 0;

#define USE(p)                                                                                                               \
   do {                                                                                                                      \
      struct pipe_resource *_p = (p);                                                                                        \
      if (_p && unlikely(!fd_batch_references_resource(batch, fd_resource(_p))))                                             \
         r[n++] = _p;                                                                                                        \
   } while (0)
   for (unsigned s = 0; s < 2; s++) {
      for (unsigned i = 0; i < d->st[s].nview; i++) {
         if (d->st[s].view[i])
            USE(d->st[s].view[i]->texture);
      }
   }
   for (unsigned i = 0; i < d->nssbo; i++)
      USE(d->ssbo[i]);
   if (d->velems) {
      for (unsigned i = 0; i < LV5_VB; i++)
         USE(d->vb[i]);
   }
   USE(d->index);
#undef USE
   if (!n && !targets)
      return;

   fd_screen_lock(ctx->screen);
   if (targets) {
      const struct pipe_framebuffer_state *pfb = &batch->framebuffer;
      const struct pipe_depth_stencil_alpha_state *zsa = d->zsa;
      unsigned buffers = 0, restore = 0;

      if (pfb->zsbuf && (zsa->depth_enabled || zsa->stencil[0].enabled)) {
         struct fd_resource *rsc = fd_resource(pfb->zsbuf->texture);
         const bool both = pfb->zsbuf->texture->format == PIPE_FORMAT_Z24_UNORM_S8_UINT;
         const unsigned mine = (zsa->depth_enabled ? FD_BUFFER_DEPTH : 0) | (zsa->stencil[0].enabled ? FD_BUFFER_STENCIL : 0);
         if (rsc->valid)
            restore |= both ? FD_BUFFER_DEPTH | FD_BUFFER_STENCIL : mine;
         else
            batch->invalidated |= mine;
         batch->gmem_reason |= (zsa->depth_enabled ? FD_GMEM_DEPTH_ENABLED : 0) |
                               (zsa->stencil[0].enabled ? FD_GMEM_STENCIL_ENABLED : 0);
         if (zsa->stencil[0].enabled || zsa->depth_writemask) {
            buffers |= mine;
            fd_batch_resource_write(batch, rsc);
         } else {
            fd_batch_resource_read(batch, rsc);
         }
      }
      for (unsigned i = 0; i < pfb->nr_cbufs; i++) {
         if (!pfb->cbufs[i])
            continue;
         struct fd_resource *rsc = fd_resource(pfb->cbufs[i]->texture);
         if (rsc->valid)
            restore |= PIPE_CLEAR_COLOR0 << i;
         else
            batch->invalidated |= PIPE_CLEAR_COLOR0 << i;
         buffers |= PIPE_CLEAR_COLOR0 << i;
         fd_batch_resource_write(batch, rsc);
      }
      batch->restore |= restore & (FD_BUFFER_ALL & ~batch->invalidated);
      batch->resolve |= buffers;
      if (batch->query_buf)
         fd_batch_resource_write(batch, fd_resource(batch->query_buf));
   }
   for (unsigned i = 0; i < n; i++)
      fd_batch_resource_read(batch, fd_resource(r[i]));
   fd_screen_unlock(ctx->screen);
}

/* a stage's samplers and textures as the texture unit takes them (fd5_emit.c: emit_textures); -1: Gallium's */
static int
textures(struct fd_context *ctx, const struct lv5_stage *s, uint32_t *samp, unsigned *nsamp, uint32_t *tex, unsigned *ntex)
{
   unsigned ns = s->nsamp, nt = s->nview;
   int border = 0;

   while (ns && !s->samp[ns - 1])
      ns--;
   while (nt && !s->view[nt - 1])
      nt--;
   for (unsigned i = 0; i < ns; i++, samp += 4) {
      const struct fd5_sampler_stateobj *p = s->samp[i];
      if (!p) {
         memset(samp, 0, 16);
         continue;
      }
      samp[0] = p->texsamp0;
      samp[1] = p->texsamp1;
      samp[2] = p->texsamp2;
      samp[3] = p->texsamp3;
      if (p->needs_border) {
         const int slot = border_slot(ctx, &p->base);
         if (slot < 0)
            return -1;
         samp[2] |= A5XX_TEX_SAMP_2_BCOLOR_OFFSET(slot);
         border = 1;
      }
   }
   for (unsigned i = 0; i < nt; i++, tex += 12) {
      const struct fd5_pipe_sampler_view *v = fd5_pipe_sampler_view(s->view[i]);
      if (!v) {
         memset(tex, 0, 48);
         continue;
      }
      struct fd_resource *rsc = fd_resource(v->base.texture);
      const unsigned tile = rsc->layout.tile_mode;
      uint32_t c3 = v->texconst3, offset = v->offset;
      if (unlikely(ctx->screen->a5xx_ubwc_ok) && v->base.target != PIPE_BUFFER && v->base.format != PIPE_FORMAT_X32_S8X24_UINT) {
         const unsigned level = fd_sampler_first_level(&v->base), layer = v->base.u.tex.first_layer;
         if (fd_resource_ubwc_enabled(rsc, level)) {
            c3 = A5XX_TEX_CONST_3_ARRAY_PITCH(rsc->layout.layer_size) | A5XX_TEX_CONST_3_MIN_LAYERSZ(rsc->layout.layer_size) |
                 A5XX_TEX_CONST_3_TILE_ALL | A5XX_TEX_CONST_3_FLAG;
            offset = fd_resource_ubwc_offset(rsc, level, layer);
         } else {
            offset = fd_resource_offset(rsc, level, layer);
         }
      }
      struct fd_resource *mem = v->base.format == PIPE_FORMAT_X32_S8X24_UINT ? rsc->stencil : rsc;
      const uint64_t iova = fd_bo_get_iova(mem->bo) + offset;
      tex[0] = (tile != TILE5_LINEAR && v->texconst0_tiled ? v->texconst0_tiled : v->texconst0) | A5XX_TEX_CONST_0_TILE_MODE(tile);
      tex[1] = v->texconst1;
      tex[2] = v->texconst2;
      tex[3] = c3;
      tex[4] = (uint32_t)iova;
      tex[5] = (uint32_t)(iova >> 32) | v->texconst5;
      tex[6] = v->texconst6;
      tex[7] = v->texconst7;
      tex[8] = v->texconst8;
      tex[9] = v->texconst9;
      tex[10] = v->texconst10;
      tex[11] = v->texconst11;
   }
   *nsamp = ns;
   *ntex = nt;
   return border;
}

#define P4(reg, n) (*p++ = pm4_pkt4_hdr(reg, n))
#define P7(op, n) (*p++ = pm4_pkt7_hdr(op, n))
/* a register written when its value is another one */
#define P1(reg, last, value)                                                                                                 \
   do {                                                                                                                      \
      const uint32_t _v = (value);                                                                                           \
      if (all || (last) != _v) {                                                                                             \
         P4(reg, 1);                                                                                                         \
         *p++ = (last) = _v;                                                                                                 \
      }                                                                                                                      \
   } while (0)

static inline uint32_t *
load(uint32_t *p, enum a4xx_state_block block, enum a4xx_state_type type, unsigned dst, unsigned units, const uint32_t *data,
     unsigned dwords)
{
   P7(CP_LOAD_STATE4, 3 + dwords);
   *p++ = CP_LOAD_STATE4_0_DST_OFF(dst) | CP_LOAD_STATE4_0_STATE_SRC(SS4_DIRECT) | CP_LOAD_STATE4_0_STATE_BLOCK(block) |
          CP_LOAD_STATE4_0_NUM_UNIT(units);
   *p++ = CP_LOAD_STATE4_1_STATE_TYPE(type);
   *p++ = 0;
   memcpy(p, data, dwords * 4);
   return p + dwords;
}

static inline uint32_t *
wait_idle(uint32_t *p, struct fd_batch *batch)
{
   if (batch->needs_wfi && lv5_wfi) {
      P7(CP_WAIT_FOR_IDLE, 0);
      batch->needs_wfi = false;
   }
   return p;
}

static inline uint32_t *
put_draw(uint32_t *p, struct fd_context *ctx, const struct lv5_draw *d, unsigned start, unsigned count)
{
   const unsigned prim = ctx->screen->primtypes[d->mode];
   if (d->index) {
      const uint64_t at = fd_bo_get_iova(fd_resource(d->index)->bo) + d->index_offset + (uint64_t)start * d->index_size;
      P7(CP_DRAW_INDX_OFFSET, 7);
      *p++ = DRAW4(prim, DI_SRC_SEL_DMA, fd4_size2indextype(d->index_size), IGNORE_VISIBILITY);
      *p++ = d->instances;
      *p++ = count;
      *p++ = 0;
      *p++ = (uint32_t)at;
      *p++ = (uint32_t)(at >> 32);
      *p++ = d->index->width0 / d->index_size;
   } else {
      P7(CP_DRAW_INDX_OFFSET, 3);
      *p++ = DRAW4(prim, DI_SRC_SEL_AUTO_INDEX, INDEX4_SIZE_32_BIT, IGNORE_VISIBILITY);
      *p++ = d->instances;
      *p++ = count;
   }
   return p;
}

bool
lv5_draw(struct pipe_context *pctx, const struct lv5_draw *d) in_dt
{
   struct fd_context *ctx = fd_context(pctx);
   const struct pipe_framebuffer_state *pfb = &ctx->framebuffer;
   const struct fd5_zsa_stateobj *zsa = d->zsa;
   const struct fd5_blend_stateobj *blend = d->blend;
   const struct fd5_rasterizer_stateobj *rast = d->rast;
   const struct fd_vertex_stateobj *ve = d->velems;
   struct { uint32_t samp[LV5_TEX * 4], tex[LV5_TEX * 12]; unsigned nsamp, ntex; } t[2];
   bool border = false, split = false;

   if (!FD_DBG(SYSMEM) || pfb->samples > 1 || ctx->occlusion_queries_active || ctx->streamout.num_targets || ctx->cond_query ||
       !list_is_empty(&ctx->acc_active_queries) || !zsa || !blend || !rast)
      return false;
   struct lv5_prog *g = prog_of(ctx, d->st[0].cso, d->st[1].cso);
   if (!g)
      return false;
   for (unsigned s = 0; s < 2; s++) {
      const struct lv5_stage *st = &d->st[s];
      if (st->ubo_size > LV5_UBO)
         return false;
      for (unsigned i = 0; i < st->nview; i++) {
         if (!st->view[i])
            continue;
         struct fd_resource *rsc = fd_resource(st->view[i]->texture);
         if (!rsc->layout.ubwc)
            continue;
         if (!fd5_ubwc_format_ok(st->view[i]->format))
            return false;              /* (it has to lose its compression first) */
         for (unsigned c = 0; c < pfb->nr_cbufs; c++) {
            if (pfb->cbufs[c] && pfb->cbufs[c]->texture == st->view[i]->texture && (g->reads[s] & (1u << i))) {
               /* freedreno_draw.c, a5xx_ubwc_feedback: a quad's two triangles apart, the caches emptied before each */
               if (s == 0 || d->mode != MESA_PRIM_TRIANGLES || d->count != 6)
                  return false;
               split = true;
            }
         }
      }
   }
   const struct ir3_shader_variant *vp = g->v[0], *fp = g->v[1];
   if (vp->inputs_count && !ve) {
      for (unsigned i = 0; i < vp->inputs_count; i++) {
         if (!vp->inputs[i].sysval && vp->inputs[i].compmask)
            return false;
      }
   }

   if (split && !d->index && g->dp_dst >= 0)
      return false;                    /* (the second triangle would need its vertices' numbers set again) */
   unsigned count = d->count;
   if (!(d->restart && d->index) && !u_trim_pipe_prim(d->mode, &count))
      return true;

   struct fd_batch *batch = fd_context_batch(ctx);
   bool all = was.cur == NULL || was.seqno != batch->seqno || was.cur != batch->draw->cur;
   track(ctx, batch, d, all || was.zsa != zsa);
   while (unlikely(batch->flushed)) {  /* (by the tracking: once at most, see fd_draw_vbo) */
      fd_batch_reference(&batch, NULL);
      batch = fd_context_batch(ctx);
      all = true;
      track(ctx, batch, d, true);
   }
   /* (after the tracking: a resource may have lost its compression in it) */
   for (unsigned s = 0; s < 2; s++) {
      const int b = textures(ctx, &d->st[s], t[s].samp, &t[s].nsamp, t[s].tex, &t[s].ntex);
      if (b < 0) {
         fd_batch_reference(&batch, NULL);
         return false;
      }
      border |= b > 0;
   }

   /* shaders that load from their constant buffer need it in memory */
   for (unsigned s = 0; s < 2; s++) {
      if (g->c[s].ptr_dst < 0)
         continue;
      if (!all && was.prog == g && was.st[s].up && was.st[s].ubo_size == d->st[s].ubo_size &&
          memcmp(was.st[s].ubo, d->st[s].ubo, d->st[s].ubo_size) == 0)
         continue;
      if (d->st[s].ubo_size) {
         u_upload_data(pctx->const_uploader, 0, d->st[s].ubo_size, 16, d->st[s].ubo, &was.st[s].up_offset, &was.st[s].up);
         if (!was.st[s].up) {
            fd_batch_reference(&batch, NULL);
            return false;
         }
         fd_screen_lock(ctx->screen);
         fd_batch_resource_read(batch, fd_resource(was.st[s].up));
         fd_screen_unlock(ctx->screen);
      } else {
         pipe_resource_reference(&was.st[s].up, NULL);
      }
   }

   struct fd_ringbuffer *ring = batch->draw;
   const unsigned need = 400 + g->ndw + g->const_dw + 2 * (8 + 16 * LV5_TEX) + 8 + 4 * LV5_SSBO + 9 * LV5_VB;
   if (need * 4 > ring->size) {
      fd_batch_reference(&batch, NULL);
      return false;
   }

   batch->num_draws++;
   batch->num_vertices += count * d->instances;
   batch->subpass->num_draws++;
   fd_batch_needs_flush(batch);
   batch->cost += ctx->draw_cost;

   BEGIN_RING(ring, need);
   uint32_t *p = ring->cur;
   const bool prog = all || was.prog != g;

   lv5_all = all;
   if (all) {
      uint32_t comp = 0, flags = 0;
      was.st[0].nsamp = was.st[0].ntex = was.st[1].nsamp = was.st[1].ntex = was.nssbo = 0;
      for (unsigned i = 0; i < pfb->nr_cbufs; i++) {
         if (!pfb->cbufs[i])
            continue;
         comp |= 0xfu << (4 * i);
         if (unlikely(ctx->screen->a5xx_ubwc_ok) &&
             fd_resource_ubwc_enabled(fd_resource(pfb->cbufs[i]->texture), pfb->cbufs[i]->u.tex.level))
            flags |= BIT(i);
      }
      was.bound = comp;
      P4(REG_A5XX_RB_RENDER_CNTL, 1);
      *p++ = 0x8 | A5XX_RB_RENDER_CNTL_FLAG_MRTS(flags) | A5XX_RB_RENDER_CNTL_FLAG_MRTS2(flags);
      P4(REG_A5XX_GRAS_SC_CNTL, 1);
      *p++ = 0x00000008;
      P4(REG_A5XX_TPL1_CS_TEX_COUNT, 1);
      *p++ = 0;
   }

   P1(REG_A5XX_RB_RENDER_COMPONENTS, was.comp, was.bound & g->comp);

   if (all || was.zsa != zsa) {
      uint32_t alpha = zsa->rb_alpha_control;
      if (util_format_is_pure_integer(pipe_surface_format(pfb->cbufs[0])))
         alpha &= ~A5XX_RB_ALPHA_CONTROL_ALPHA_TEST;
      P4(REG_A5XX_RB_ALPHA_CONTROL, 1);
      *p++ = alpha;
      P4(REG_A5XX_RB_STENCIL_CONTROL, 1);
      *p++ = zsa->rb_stencil_control;
      P4(REG_A5XX_RB_DEPTH_CNTL, 1);
      *p++ = zsa->rb_depth_cntl;
   }
   if (pfb->zsbuf) {
      const struct fd_resource *rsc = fd_resource(pfb->zsbuf->texture);
      P1(REG_A5XX_GRAS_LRZ_CNTL, was.lrz,
         fp->writes_pos || fp->no_earlyz || fp->has_kill || !rsc->lrz || !rsc->lrz_valid ? 0 : zsa->gras_lrz_cntl);
   }
   const uint32_t ref[2] = { zsa->rb_stencilrefmask | A5XX_RB_STENCILREFMASK_STENCILREF(d->stencil_ref[0]),
                             zsa->rb_stencilrefmask_bf | A5XX_RB_STENCILREFMASK_BF_STENCILREF(d->stencil_ref[1]) };
   if (all || memcmp(ref, was.stencil, sizeof(ref)) != 0) {
      P4(REG_A5XX_RB_STENCILREFMASK, 2);
      *p++ = was.stencil[0] = ref[0];
      *p++ = was.stencil[1] = ref[1];
   }
   const bool fragz = fp->no_earlyz || fp->has_kill || zsa->base.alpha_enabled || fp->writes_pos;
   const uint32_t plane = COND(fragz, A5XX_RB_DEPTH_PLANE_CNTL_FRAG_WRITES_Z) |
                          COND(fragz && fp->fragcoord_compmask != 0, A5XX_RB_DEPTH_PLANE_CNTL_UNK1);
   if (all || plane != was.depth_plane) {
      P4(REG_A5XX_RB_DEPTH_PLANE_CNTL, 1);
      *p++ = plane;
      P4(REG_A5XX_GRAS_SU_DEPTH_PLANE_CNTL, 1);
      *p++ = COND(fragz, A5XX_GRAS_SU_DEPTH_PLANE_CNTL_FRAG_WRITES_Z) |
             COND(fragz && fp->fragcoord_compmask != 0, A5XX_GRAS_SU_DEPTH_PLANE_CNTL_UNK1);
      was.depth_plane = plane;
   }

   unsigned x0 = 0, y0 = 0, x1 = pfb->width - 1, y1 = pfb->height - 1;
   if (rast->base.scissor) {
      if (d->scissor[0] == d->scissor[2] || d->scissor[1] == d->scissor[3]) {
         x0 = y0 = 1;
         x1 = y1 = 0;
      } else {
         x0 = d->scissor[0];
         y0 = d->scissor[1];
         x1 = MAX2(d->scissor[2], 1) - 1;
         y1 = MAX2(d->scissor[3], 1) - 1;
      }
   }
   const uint32_t sc[2] = { A5XX_GRAS_SC_SCREEN_SCISSOR_TL_0_X(x0) | A5XX_GRAS_SC_SCREEN_SCISSOR_TL_0_Y(y0),
                            A5XX_GRAS_SC_SCREEN_SCISSOR_TL_0_X(x1) | A5XX_GRAS_SC_SCREEN_SCISSOR_TL_0_Y(y1) };
   if (all || memcmp(sc, was.scissor, sizeof(sc)) != 0) {
      P4(REG_A5XX_GRAS_SC_SCREEN_SCISSOR_TL_0, 2);
      *p++ = was.scissor[0] = sc[0];
      *p++ = was.scissor[1] = sc[1];
      P4(REG_A5XX_GRAS_SC_VIEWPORT_SCISSOR_TL_0, 2);
      *p++ = sc[0];                    /* (the same fields) */
      *p++ = sc[1];
      batch->max_scissor.minx = MIN2(batch->max_scissor.minx, x0);
      batch->max_scissor.miny = MIN2(batch->max_scissor.miny, y0);
      batch->max_scissor.maxx = MAX2(batch->max_scissor.maxx, x1);
      batch->max_scissor.maxy = MAX2(batch->max_scissor.maxy, y1);
   }

   const uint32_t vport[6] = { fui(d->translate[0]), fui(d->scale[0]), fui(d->translate[1]),
                               fui(d->scale[1]),     fui(d->translate[2]), fui(d->scale[2]) };
   if (all || memcmp(vport, was.vp, sizeof(vport)) != 0) {
      p = wait_idle(p, batch);
      P4(REG_A5XX_GRAS_CL_VPORT_XOFFSET_0, 6);
      memcpy(p, vport, sizeof(vport));
      memcpy(was.vp, vport, sizeof(vport));
      p += 6;
   }

   if (prog) {
      ring->cur = p;
      for (unsigned i = 0; i < g->nbo; i++)
         fd_ringbuffer_attach_bo(ring, g->bo[i]);
      p = wait_idle(p, batch);         /* (the immediates are constants) */
      memcpy(p, g->dw, g->ndw * 4);
      p += g->ndw;
      const uint32_t mrt = pfb->nr_cbufs * !rast->base.rasterizer_discard;
      P4(REG_A5XX_RB_FS_OUTPUT_CNTL, 1);
      *p++ = A5XX_RB_FS_OUTPUT_CNTL_MRT(mrt) | COND(fp->writes_pos, A5XX_RB_FS_OUTPUT_CNTL_FRAG_WRITES_Z);
      P4(REG_A5XX_SP_FS_OUTPUT_CNTL, 1);
      *p++ = A5XX_SP_FS_OUTPUT_CNTL_MRT(mrt) | A5XX_SP_FS_OUTPUT_CNTL_DEPTH_REGID(ir3_find_output_regid(fp, FRAG_RESULT_DEPTH)) |
             A5XX_SP_FS_OUTPUT_CNTL_SAMPLEMASK_REGID(regid(63, 0));
   }
   if (all || was.rast != rast) {
      P4(REG_A5XX_GRAS_SU_CNTL, 1);
      *p++ = rast->gras_su_cntl | A5XX_GRAS_SU_CNTL_LINE_MODE(BRESENHAM);
      P4(REG_A5XX_GRAS_SU_POINT_MINMAX, 2);
      *p++ = rast->gras_su_point_minmax;
      *p++ = rast->gras_su_point_size;
      P4(REG_A5XX_GRAS_SU_POLY_OFFSET_SCALE, 3);
      *p++ = rast->gras_su_poly_offset_scale;
      *p++ = rast->gras_su_poly_offset_offset;
      *p++ = rast->gras_su_poly_offset_clamp;
      P4(REG_A5XX_PC_RASTER_CNTL, 1);
      *p++ = rast->pc_raster_cntl;
      P4(REG_A5XX_GRAS_CL_CNTL, 1);
      *p++ = rast->gras_cl_clip_cntl;
   }
   P1(REG_A5XX_PC_PRIMITIVE_CNTL, was.prim_cntl,
      rast->pc_primitive_cntl | A5XX_PC_PRIMITIVE_CNTL_STRIDE_IN_VPC(g->max_loc) |
         COND(d->restart && d->index, A5XX_PC_PRIMITIVE_CNTL_PRIMITIVE_RESTART));

   /* the constants: whole ranges, those whose bytes changed */
   for (unsigned s = 0; s < 2; s++) {
      const struct lv5_stage *st = &d->st[s];
      const enum a4xx_state_block block = s ? SB4_FS_SHADER : SB4_VS_SHADER;
      const bool size = prog || st->ubo_size != was.st[s].ubo_size;
      bool other = size;
      for (unsigned i = 0; i < g->c[s].n; i++) {
         const unsigned src = g->c[s].r[i].src, n = g->c[s].r[i].size * 4;
         const unsigned have = src < st->ubo_size ? MIN2(n, st->ubo_size - src) : 0;
         if (!size && memcmp((const uint8_t *)st->ubo + src, was.st[s].ubo + src, have) == 0)
            continue;
         p = wait_idle(p, batch);
         uint32_t *const to = p + 4;
         p = load(p, block, ST4_CONSTANTS, g->c[s].r[i].dst, n / 16, (const uint32_t *)((const uint8_t *)st->ubo + src), have / 4);
         if (have < n) {               /* (past the end: zeros) */
            to[-4] = pm4_pkt7_hdr(CP_LOAD_STATE4, 3 + n / 4);
            memset(p, 0, n - have);
            p = to + n / 4;
         }
         other = true;
      }
      if (g->c[s].ptr_dst >= 0) {
         const struct ir3_shader_variant *v = g->v[s];
         const unsigned n = align(g->c[s].nptr, 2);
         p = wait_idle(p, batch);
         P7(CP_LOAD_STATE4, 3 + 2 * n);
         *p++ = CP_LOAD_STATE4_0_DST_OFF(g->c[s].ptr_dst) | CP_LOAD_STATE4_0_STATE_SRC(SS4_DIRECT) |
                CP_LOAD_STATE4_0_STATE_BLOCK(block) | CP_LOAD_STATE4_0_NUM_UNIT(n / 2);
         *p++ = CP_LOAD_STATE4_1_STATE_TYPE(ST4_CONSTANTS);
         *p++ = 0;
         for (unsigned i = 0; i < n; i++) {
            uint64_t at = i < g->c[s].nptr ? (0xbad00000ull | (i << 16)) * 0x100000001ull : ~0ull;
            if (i < g->c[s].nptr && (int)i == g->c[s].data)
               at = fd_bo_get_iova(v->bo) + v->info.constant_data_offset;
            else if (i == 1 && was.st[s].up)
               at = fd_bo_get_iova(fd_resource(was.st[s].up)->bo) + was.st[s].up_offset;
            *p++ = (uint32_t)at;
            *p++ = (uint32_t)(at >> 32);
         }
         other = true;
      }
      if (other) {
         memcpy(was.st[s].ubo, st->ubo, st->ubo_size);
         was.st[s].ubo_size = st->ubo_size;
      }
   }
   if (g->dp_dst >= 0) {
      struct ir3_driver_params_vs vsp = {
         .vtxid_base = d->index ? d->base_vertex : d->start,
         .instid_base = d->base_instance,
         .vtxcnt_max = ctx->streamout.max_tf_vtx,
         .is_indexed_draw = d->index ? ~0 : 0,
      };
      const uint32_t dp[4] = { vsp.vtxid_base, vsp.instid_base, vsp.vtxcnt_max, vsp.is_indexed_draw };
      if (prog || memcmp(dp, was.dp, sizeof(dp)) != 0) {
         p = wait_idle(p, batch);
         p = load(p, SB4_VS_SHADER, ST4_CONSTANTS, g->dp_dst, g->dp_size / 4, (const uint32_t *)&vsp, g->dp_size);
         memcpy(was.dp, dp, sizeof(dp));
      }
   }

   if (all || was.blend != blend) {
      for (unsigned i = 0; i < MAX2(pfb->nr_cbufs, 1); i++) {
         const enum pipe_format f = pipe_surface_format(pfb->cbufs[i]);
         uint32_t control = blend->rb_mrt[i].control;
         if (util_format_is_pure_integer(f)) {
            control &= A5XX_RB_MRT_CONTROL_COMPONENT_ENABLE__MASK;
            control |= A5XX_RB_MRT_CONTROL_ROP_CODE(ROP_COPY);
         }
         if (!util_format_has_alpha(f))
            control &= ~A5XX_RB_MRT_CONTROL_BLEND2;
         P4(REG_A5XX_RB_MRT_CONTROL(i), 1);
         *p++ = control;
         P4(REG_A5XX_RB_MRT_BLEND_CONTROL(i), 1);
         *p++ = blend->rb_mrt[i].blend_control;
      }
      P4(REG_A5XX_SP_BLEND_CNTL, 1);
      *p++ = blend->sp_blend_cntl;
      P4(REG_A5XX_RB_BLEND_CNTL, 1);
      *p++ = blend->rb_blend_cntl | A5XX_RB_BLEND_CNTL_SAMPLE_MASK(ctx->sample_mask);
   }
   if (all || memcmp(d->blend_color, was.color, sizeof(was.color)) != 0) {
      P4(REG_A5XX_RB_BLEND_RED, 8);
      for (unsigned c = 0; c < 4; c++) {        /* (the fields are the same for the four) */
         const float f = d->blend_color[c];
         *p++ = A5XX_RB_BLEND_RED_FLOAT(f) | A5XX_RB_BLEND_RED_UINT(CLAMP(f, 0.f, 1.f) * 0xff) |
                A5XX_RB_BLEND_RED_SINT(CLAMP(f, -1.f, 1.f) * 0x7f);
         *p++ = A5XX_RB_BLEND_RED_F32(f);
      }
      memcpy(was.color, d->blend_color, sizeof(was.color));
   }

   for (unsigned s = 0; s < 2; s++) {
      const enum a4xx_state_block block = s ? SB4_FS_TEX : SB4_VS_TEX;
      if (t[s].nsamp && (all || t[s].nsamp != was.st[s].nsamp || memcmp(t[s].samp, was.st[s].samp, t[s].nsamp * 16) != 0)) {
         p = load(p, block, ST4_SHADER, 0, t[s].nsamp, t[s].samp, t[s].nsamp * 4);
         memcpy(was.st[s].samp, t[s].samp, t[s].nsamp * 16);
         was.st[s].nsamp = t[s].nsamp;
      }
      if (t[s].ntex && (all || t[s].ntex != was.st[s].ntex || memcmp(t[s].tex, was.st[s].tex, t[s].ntex * 48) != 0)) {
         p = load(p, block, ST4_CONSTANTS, 0, t[s].ntex, t[s].tex, t[s].ntex * 12);
         memcpy(was.st[s].tex, t[s].tex, t[s].ntex * 48);
      }
      if (all || t[s].ntex != was.st[s].ntex) {
         P4(s ? REG_A5XX_TPL1_FS_TEX_COUNT : REG_A5XX_TPL1_VS_TEX_COUNT, 1);
         *p++ = was.st[s].ntex = t[s].ntex;
      }
   }
   if (border && (all || !was.border)) {
      ring->cur = p;
      fd_ringbuffer_attach_bo(ring, border_bo);
      P4(REG_A5XX_TPL1_TP_BORDER_COLOR_BASE_ADDR_LO, 2);
      *p++ = (uint32_t)fd_bo_get_iova(border_bo);
      *p++ = (uint32_t)(fd_bo_get_iova(border_bo) >> 32);
   }
   was.border = border || (!all && was.border);

   lv5_nssbo = d->nssbo;
   if (d->nssbo) {
      uint32_t size[2 * LV5_SSBO], addr[2 * LV5_SSBO];
      unsigned n = d->nssbo;
      while (n && !d->ssbo[n - 1])
         n--;
      for (unsigned i = 0; i < n; i++) {
         const uint64_t at = d->ssbo[i] ? fd_bo_get_iova(fd_resource(d->ssbo[i])->bo) : 0;
         const uint32_t w = d->ssbo[i] ? d->ssbo[i]->width0 : 0;
         size[2 * i] = A5XX_SSBO_1_0_WIDTH(w & MASK(16));
         size[2 * i + 1] = A5XX_SSBO_1_1_HEIGHT(w >> 16);
         addr[2 * i] = (uint32_t)at;
         addr[2 * i + 1] = (uint32_t)(at >> 32);
      }
      if (n && (all || n != was.nssbo || memcmp(size, was.ssbo, n * 8) != 0 || memcmp(addr, was.ssbo + 2 * LV5_SSBO, n * 8) != 0)) {
         p = load(p, SB4_SSBO, ST4_CONSTANTS, 0, n, size, 2 * n);
         p = load(p, SB4_SSBO, ST4_UBO, 0, n, addr, 2 * n);
         memcpy(was.ssbo, size, n * 8);
         memcpy(was.ssbo + 2 * LV5_SSBO, addr, n * 8);
         was.nssbo = n;
      }
   }

   /* the vertices */
   unsigned j = 0;
   const bool layout = prog || was.velems != ve;
   for (unsigned i = 0; ve && i < vp->inputs_count; i++) {
      if (vp->inputs[i].sysval || !vp->inputs[i].compmask)
         continue;
      const struct pipe_vertex_element *e = &ve->pipe[i];
      struct pipe_resource *vb = d->vb[e->vertex_buffer_index];
      const uint32_t off = d->vb_offset[e->vertex_buffer_index] + e->src_offset;
      const uint64_t at = fd_bo_get_iova(fd_resource(vb)->bo) + off;
      const uint32_t fetch[4] = { (uint32_t)at, (uint32_t)(at >> 32), vb->width0 - off, e->src_stride };
      if (layout || memcmp(fetch, was.vb + 4 * j, sizeof(fetch)) != 0) {
         P4(REG_A5XX_VFD_FETCH(j), 4);
         memcpy(p, fetch, sizeof(fetch));
         memcpy(was.vb + 4 * j, fetch, sizeof(fetch));
         p += 4;
      }
      if (layout) {
         P4(REG_A5XX_VFD_DECODE(j), 2);
         *p++ = A5XX_VFD_DECODE_INSTR_IDX(j) | A5XX_VFD_DECODE_INSTR_FORMAT(fd5_pipe2vtx(e->src_format)) |
                COND(e->instance_divisor, A5XX_VFD_DECODE_INSTR_INSTANCED) |
                A5XX_VFD_DECODE_INSTR_SWAP(fd5_pipe2swap(e->src_format)) | A5XX_VFD_DECODE_INSTR_UNK30 |
                COND(!util_format_is_pure_integer(e->src_format), A5XX_VFD_DECODE_INSTR_FLOAT);
         *p++ = MAX2(1, e->instance_divisor);
         P4(REG_A5XX_VFD_DEST_CNTL(j), 1);
         *p++ = A5XX_VFD_DEST_CNTL_INSTR_WRITEMASK(vp->inputs[i].compmask) | A5XX_VFD_DEST_CNTL_INSTR_REGID(vp->inputs[i].regid);
      }
      j++;
   }
   P1(REG_A5XX_VFD_CONTROL_0, was.nvb, A5XX_VFD_CONTROL_0_VTXCNT(j));
   const uint32_t vfd[2] = { d->index ? d->base_vertex : d->start, d->base_instance };
   if (all || memcmp(vfd, was.vfd, sizeof(vfd)) != 0) {
      P4(REG_A5XX_VFD_INDEX_OFFSET, 2);
      *p++ = was.vfd[0] = vfd[0];
      *p++ = was.vfd[1] = vfd[1];
   }
   P1(REG_A5XX_PC_RESTART_INDEX, was.restart, d->restart && d->index ? (d->index_size == 4 ? 0xffffffff : 0xffff) : 0xffffffff);

   was.seqno = batch->seqno;
   was.prog = g;
   was.zsa = zsa;
   was.blend = blend;
   was.rast = rast;
   was.velems = ve;

   if (unlikely(split)) {
      for (unsigned half = 0; half < 2; half++) {
         ring->cur = p;
         pctx->texture_barrier(pctx, 0);
         BEGIN_RING(ring, 16);
         p = ring->cur;
         if (half && !d->index) {
            P4(REG_A5XX_VFD_INDEX_OFFSET, 1);
            *p++ = was.vfd[0] = d->start + 3;
         }
         p = put_draw(p, ctx, d, d->start + 3 * half, 3);
      }
   } else {
      p = put_draw(p, ctx, d, d->start, count);
   }
   ring->cur = p;
   was.cur = p;
   fd_reset_wfi(batch);
   if (!ctx->last.dirty)
      fd_context_all_dirty(ctx);       /* (whatever Gallium wrote before is not what the GPU has now) */

   fd_batch_check_size(batch);
   fd_batch_reference(&batch, NULL);
   return true;
}

#include "lv5check.c"
