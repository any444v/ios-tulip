/*
 * tulip GPU step 4: LVMetal's draws written for the Adreno 5xx straight from lvmtl.c, past Gallium's state objects (lv5.c).
 * Batches, clears, copies, kernels and submissions stay freedreno's. mkpatch.py puts these files into Mesa's
 * src/gallium/drivers/freedreno/a5xx.
 */
#ifndef LV5_H
#define LV5_H
#include <stdbool.h>
#include <stdint.h>

struct pipe_context;
struct pipe_resource;
struct pipe_sampler_view;

#define LV5_TEX 16
#define LV5_SSBO 16
#define LV5_VB 16
#define LV5_UBO (128 + 16 * 512)       /* the most a stage's constant buffer holds (lvlower.c: LV_PARAM_AT(16)) */

struct lv5_stage {
   void *cso;                          /* the shader (create_vs_state, create_fs_state) */
   const void *ubo;                    /* constant buffer 1, in the CPU's memory */
   unsigned ubo_size;
   struct pipe_sampler_view *view[LV5_TEX];
   void *samp[LV5_TEX];
   unsigned nview, nsamp;
};

struct lv5_draw {
   struct lv5_stage st[2];             /* vertex, fragment */
   void *blend, *zsa, *rast, *velems;  /* Gallium's state objects, for the register values in them */
   float scale[3], translate[3];       /* the viewport */
   uint16_t scissor[4];                /* minx, miny, maxx, maxy; taken when `rast` has a scissor */
   float blend_color[4];
   uint8_t stencil_ref[2];
   struct pipe_resource *ssbo[LV5_SSBO];
   unsigned nssbo;
   struct pipe_resource *vb[LV5_VB];
   uint32_t vb_offset[LV5_VB];
   struct pipe_resource *index;        /* NULL: not indexed */
   unsigned index_size, index_offset;
   unsigned mode, start, count, instances, base_instance;
   int base_vertex;
   bool restart;
};

/* false: nothing was written, Gallium has to make this draw (what lv5.c leaves to it: see there) */
bool lv5_draw(struct pipe_context *pctx, const struct lv5_draw *d);
/* pctx->texture_barrier, after which lv5_draw still knows the state it left */
void lv5_barrier(struct pipe_context *pctx);
/* a state object or shader is about to be destroyed: another one may come to its address */
void lv5_forget(struct pipe_context *pctx, void *cso);
/* what is drawn next goes into a batch of its own, after everything recorded so far */
void lv5_split(struct pipe_context *pctx);
/* a WAIT_FOR_IDLE before constants change, as freedreno does (default 1) */
extern int lv5_wfi;

/*
 * The check: the same draw is written by Gallium first and by lv5_draw after it, over the same place, and what the
 * GPU's registers and state memories hold at the draw is compared. begin, Gallium's draw, middle (false: no comparison
 * possible, Gallium's draw stays), lv5_draw, end.
 */
void lv5_check_begin(struct pipe_context *pctx);
bool lv5_check_middle(struct pipe_context *pctx);
void lv5_check_end(struct pipe_context *pctx, bool drawn);
#endif
