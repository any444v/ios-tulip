/*
 * tulip GPU step 4: the check of lv5.c against freedreno's own a5xx draws (part of lv5.c; lv5.h says how it is called).
 * The two command streams of a draw are played into a model of the GPU's registers and state memories: Gallium's, which is
 * made to write everything, into an empty one, lv5's into one that goes on from draw to draw as the GPU's does.
 * At the draw every register and constant Gallium set has to have the same value in both.
 */
#define SIM_BLOCK 2048                 /* dwords of a state memory */
#define SIM_DRAWS 4

struct sim {
   uint32_t reg[0x10000];
   uint32_t mem[16][4][SIM_BLOCK];
   uint8_t rset[0x10000], mset[16][4][SIM_BLOCK];       /* 0: not written, 1: known, 2: past the end of a buffer: any */
   uint32_t draw[SIM_DRAWS][8];
   unsigned ndraw, bad;
};

static struct {
   struct sim *gl, *own;
   uint32_t *start, *end;
   unsigned seqno, patches;
   bool wfi;
   uint64_t draws, wrong, left;
} chk;

/* what the CPU sees at an address of the GPU's, among the buffers a draw's constants can be in */
static const uint8_t *
sim_at(struct fd_context *ctx, uint64_t iova, unsigned *room) assert_dt
{
   struct pipe_resource *r[5] = { ctx->constbuf[PIPE_SHADER_VERTEX].cb[1].buffer, ctx->constbuf[PIPE_SHADER_FRAGMENT].cb[1].buffer,
                                  fd5_context(ctx)->border_color_buf, was.st[0].up, was.st[1].up };
   for (unsigned i = 0; i < ARRAY_SIZE(r); i++) {
      if (!r[i])
         continue;
      struct fd_bo *bo = fd_resource(r[i])->bo;
      const uint64_t base = fd_bo_get_iova(bo);
      if (iova >= base && iova < base + fd_bo_size(bo)) {
         *room = base + fd_bo_size(bo) - iova;
         return (const uint8_t *)fd_bo_map(bo) + (iova - base);
      }
   }
   if (border_bo && iova >= fd_bo_get_iova(border_bo) && iova < fd_bo_get_iova(border_bo) + fd_bo_size(border_bo)) {
      *room = fd_bo_get_iova(border_bo) + fd_bo_size(border_bo) - iova;
      return (const uint8_t *)fd_bo_map(border_bo) + (iova - fd_bo_get_iova(border_bo));
   }
   return NULL;
}

static void
sim_load(struct fd_context *ctx, struct sim *m, const uint32_t *p, unsigned n) assert_dt
{
   const unsigned dst = p[0] & 0x3fff, src = (p[0] >> 16) & 3, block = (p[0] >> 18) & 15, units = p[0] >> 22, type = p[1] & 3;
   const bool shader = block >= SB4_VS_SHADER && block <= SB4_CS_SHADER, tex = block <= SB4_CS_TEX;
   const unsigned size = shader ? (type == ST4_CONSTANTS ? 4 : 32) : tex ? (type == ST4_CONSTANTS ? 12 : 4) : 2;
   const uint64_t at = (p[1] & ~3u) | (uint64_t)p[2] << 32;

   if (shader && type != ST4_CONSTANTS) {       /* instructions: where they are, how many */
      m->mem[block][type][0] = (uint32_t)at;
      m->mem[block][type][1] = (uint32_t)(at >> 32);
      m->mem[block][type][2] = units;
      m->mset[block][type][0] = m->mset[block][type][1] = m->mset[block][type][2] = 1;
      return;
   }
   unsigned room = 0;
   const uint32_t *from = src == SS4_DIRECT ? p + 3 : (const uint32_t *)sim_at(ctx, at, &room);
   if (src == SS4_DIRECT && n != 3 + units * size)
      m->bad++;
   /* the end of what was put into the constant buffer: after it the memory holds anything */
   for (unsigned s = 0; s < 2 && src != SS4_DIRECT; s++) {
      const struct pipe_constant_buffer *cb = &ctx->constbuf[s ? PIPE_SHADER_FRAGMENT : PIPE_SHADER_VERTEX].cb[1];
      if (block != (s ? SB4_FS_SHADER : SB4_VS_SHADER) || !cb->buffer || !from)
         continue;
      const uint64_t base = fd_bo_get_iova(fd_resource(cb->buffer)->bo) + cb->buffer_offset;
      if (at >= base)
         room = at < base + cb->buffer_size ? MIN2(room, base + cb->buffer_size - at) : 0;
   }
   for (unsigned i = 0; i < units * size; i++) {
      const unsigned d = dst * size + i;
      if (d >= SIM_BLOCK) {
         m->bad++;
         return;
      }
      const bool any = src != SS4_DIRECT && from && 4 * i >= room;
      m->mem[block][type][d] = any ? 0 : from ? from[i] : (uint32_t)at + 4 * i;
      m->mset[block][type][d] = any ? 2 : 1;
   }
}

static void
sim_play(struct fd_context *ctx, struct sim *m, const uint32_t *p, const uint32_t *end) assert_dt
{
   m->ndraw = m->bad = 0;
   while (p < end) {
      const uint32_t h = *p++;
      if (h >> 28 == 4) {
         const unsigned reg = (h >> 8) & 0x3ffff, n = h & 0x7f;
         for (unsigned i = 0; i < n; i++) {
            m->reg[(reg + i) & 0xffff] = p[i];
            m->rset[(reg + i) & 0xffff] = 1;
         }
         p += n;
      } else if (h >> 28 == 7) {
         const unsigned op = (h >> 16) & 0x7f, n = h & 0x3fff;
         if (op == CP_LOAD_STATE4) {
            sim_load(ctx, m, p, n);
         } else if (op == CP_DRAW_INDX_OFFSET) {
            if (m->ndraw < SIM_DRAWS) {
               memset(m->draw[m->ndraw], 0, sizeof(m->draw[0]));
               memcpy(m->draw[m->ndraw], p, MIN2(n, 8) * 4);
               m->draw[m->ndraw][0] &= ~CP_DRAW_INDX_OFFSET_0_VIS_CULL__MASK;
               m->draw[m->ndraw][7] = m->reg[REG_A5XX_VFD_INDEX_OFFSET];
            }
            m->ndraw++;
         } else if (op == CP_CONTEXT_REG_BUNCH) {
            for (unsigned i = 0; i + 1 < n; i += 2) {
               m->reg[p[i] & 0xffff] = p[i + 1];
               m->rset[p[i] & 0xffff] = 1;
            }
         } else if (op != CP_WAIT_FOR_IDLE && op != CP_EVENT_WRITE && op != CP_NOP) {
            m->bad++;
         }
         p += n;
      } else {
         m->bad++;
         return;
      }
   }
}

static bool
sim_reg_free(struct fd_context *ctx, unsigned r) assert_dt
{
   if (r >= 0xb78 && r < 0xb80)        /* the driver's marks in the scratch registers */
      return true;
   if (r == REG_A5XX_TPL1_TP_BORDER_COLOR_BASE_ADDR_LO || r == REG_A5XX_TPL1_TP_BORDER_COLOR_BASE_ADDR_HI)
      return true;                     /* (by what they point to: sim_border) */
   for (unsigned i = MAX2(ctx->framebuffer.nr_cbufs, 1); i < 8; i++) {
      if (r == REG_A5XX_RB_MRT_CONTROL(i) || r == REG_A5XX_RB_MRT_BLEND_CONTROL(i))
         return true;                  /* (targets that are not there) */
   }
   return false;
}

static const uint8_t *
sim_border(struct fd_context *ctx, const struct sim *m, uint32_t samp2) assert_dt
{
   unsigned room = 0;
   const uint64_t at = (m->reg[REG_A5XX_TPL1_TP_BORDER_COLOR_BASE_ADDR_LO] |
                        (uint64_t)m->reg[REG_A5XX_TPL1_TP_BORDER_COLOR_BASE_ADDR_HI] << 32) + (samp2 & ~0x7fu);
   const uint8_t *p = sim_at(ctx, at, &room);
   return room >= 0x80 ? p : NULL;
}

void
lv5_check_begin(struct pipe_context *pctx) in_dt
{
   struct fd_context *ctx = fd_context(pctx);
   struct fd_batch *batch = fd_context_batch(ctx);

   if (!chk.gl) {
      chk.gl = calloc(1, sizeof(struct sim));
      chk.own = calloc(1, sizeof(struct sim));
   }
   fd_context_all_dirty(ctx);
   BEGIN_RING(batch->draw, 7000);
   chk.start = batch->draw->cur;
   chk.end = batch->draw->end;
   chk.seqno = batch->seqno;
   chk.patches = batch->draw_patches.size;
   chk.wfi = batch->needs_wfi;
   fd_batch_reference(&batch, NULL);
}

bool
lv5_check_middle(struct pipe_context *pctx) in_dt
{
   struct fd_context *ctx = fd_context(pctx);
   struct fd_batch *batch = ctx->batch;

   if (!batch || batch->seqno != chk.seqno || batch->flushed || batch->draw->end != chk.end || !chk.gl || !chk.own ||
       batch->draw->cur < chk.start) {
      chk.left++;
      return false;
   }
   /* (Gallium's draw packets are finished when the batch is sent) */
   for (unsigned i = chk.patches / sizeof(struct fd_cs_patch); i < util_dynarray_num_elements(&batch->draw_patches, struct fd_cs_patch); i++) {
      const struct fd_cs_patch *patch = util_dynarray_element(&batch->draw_patches, struct fd_cs_patch, i);
      *patch->cs = patch->val;
   }
   memset(chk.gl, 0, sizeof(*chk.gl));
   sim_play(ctx, chk.gl, chk.start, batch->draw->cur);
   batch->draw->cur = chk.start;
   batch->draw_patches.size = chk.patches;
   batch->needs_wfi = chk.wfi;
   return true;
}

void
lv5_check_end(struct pipe_context *pctx, bool drawn) in_dt
{
   struct fd_context *ctx = fd_context(pctx);
   struct fd_batch *batch = ctx->batch;
   struct sim *a = chk.gl, *b = chk.own;
   unsigned wrong = 0;
   static unsigned told;
#define TELL(...)                                                                                                            \
   do {                                                                                                                      \
      if (wrong++ < 12 && told < 200) {                                                                                      \
         told++;                                                                                                             \
         fprintf(stderr, __VA_ARGS__);                                                                                       \
      }                                                                                                                      \
   } while (0)

   if (!drawn || !batch || batch->seqno != chk.seqno || batch->draw->end != chk.end) {
      chk.left++;
      if (drawn)
         was.cur = NULL;               /* (the model did not see this draw) */
      else
         fd_context_all_dirty(ctx);    /* (Gallium makes the draw again, from nothing) */
   } else {
      if (lv5_all)
         memset(b, 0, sizeof(*b));
      sim_play(ctx, b, chk.start, batch->draw->cur);
      chk.draws++;
      if (a->bad || b->bad)
         TELL("lv5check: commands the model does not know: %u, %u\n", a->bad, b->bad);
      if (a->ndraw != b->ndraw || memcmp(a->draw, b->draw, MIN2(a->ndraw, SIM_DRAWS) * sizeof(a->draw[0])) != 0) {
         TELL("lv5check: draws %u, %u\n", a->ndraw, b->ndraw);
         for (unsigned i = 0; i < 8 && a->ndraw && b->ndraw; i++)
            TELL("lv5check:   %08x %08x\n", a->draw[0][i], b->draw[0][i]);
      }
      for (unsigned r = 0; r < 0x10000; r++) {
         if (a->rset[r] && !sim_reg_free(ctx, r) && (!b->rset[r] || a->reg[r] != b->reg[r]))
            TELL("lv5check: register %04x: %08x, %08x%s\n", r, a->reg[r], b->reg[r], b->rset[r] ? "" : " (not written)");
      }
      for (unsigned k = 0; k < 16; k++) {
         for (unsigned t = 0; t < 4; t++) {
            for (unsigned i = 0; i < SIM_BLOCK; i++) {
               uint32_t x = a->mem[k][t][i], y = b->mem[k][t][i];
               if (a->mset[k][t][i] != 1 || (k == SB4_SSBO && i >= 2 * lv5_nssbo))
                  continue;            /* (buffers of an earlier draw, still bound) */
               if (k <= SB4_CS_TEX && t == ST4_SHADER && i % 4 == 2 && b->mset[k][t][i]) {
                  const struct fd5_sampler_stateobj *smp = fd5_sampler_stateobj(
                     ctx->tex[k == SB4_FS_TEX ? PIPE_SHADER_FRAGMENT : PIPE_SHADER_VERTEX].samplers[i / 4]);
                  if (smp && smp->needs_border) {
                     const uint8_t *p = sim_border(ctx, a, x), *q = sim_border(ctx, b, y);
                     if (!p || !q || memcmp(p, q, sizeof(struct border) - 56) != 0)
                        TELL("lv5check: border colour of sampler %u: %p %p\n", i / 4, p, q);
                  }
                  x &= 0x7f;           /* (the place in the table: only for samplers with a border) */
                  y &= 0x7f;
               }
               if (b->mset[k][t][i] && x != y && k >= SB4_VS_SHADER && k <= SB4_FS_SHADER && t == ST4_CONSTANTS) {
                  /* a constant buffer's address: another place, the same bytes */
                  const unsigned s = k == SB4_FS_SHADER;
                  const struct lv5_prog *g = was.prog;
                  if (g && g->c[s].ptr_dst >= 0 && i / 2 == g->c[s].ptr_dst * 2u + 1) {
                     const struct pipe_constant_buffer *cb = &ctx->constbuf[s ? PIPE_SHADER_FRAGMENT : PIPE_SHADER_VERTEX].cb[1];
                     unsigned ra = 0, rb = 0;
                     const unsigned lo = i & ~1u;
                     const uint8_t *p = sim_at(ctx, a->mem[k][t][lo] | (uint64_t)a->mem[k][t][lo + 1] << 32, &ra);
                     const uint8_t *q = sim_at(ctx, b->mem[k][t][lo] | (uint64_t)b->mem[k][t][lo + 1] << 32, &rb);
                     if (p && q && ra >= cb->buffer_size && rb >= cb->buffer_size && memcmp(p, q, cb->buffer_size) == 0)
                        continue;
                  }
               }
               if (!b->mset[k][t][i] || x != y)
                  TELL("lv5check: state %u/%u[%u]: %08x, %08x%s\n", k, t, i, x, y, b->mset[k][t][i] ? "" : " (not written)");
            }
         }
      }
      if (wrong) {
         chk.wrong++;
         TELL("lv5check: draw %llu: %u differences (all %d, mode wfi %d)\n", (unsigned long long)chk.draws, wrong, lv5_all, lv5_wfi);
      }
   }
   const uint64_t n = chk.draws + chk.left;
   if (n >= 64 && (n & (n - 1)) == 0)
      fprintf(stderr, "lv5check: %llu draws compared, %llu differ, %llu left to Gallium\n", (unsigned long long)chk.draws,
              (unsigned long long)chk.wrong, (unsigned long long)chk.left);
#undef TELL
}
