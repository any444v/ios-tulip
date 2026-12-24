/* lavender METAL-PLAN stage 3: the gallium side of LVMetal (see lvmtl.h). Built into libOSMesa.8.dylib next to
 * src/gallium/targets/osmesa/osmesa_target.c (the userland CI makes a Mesa patch of this file: mkpatch.py).
 *
 * Conventions (Metal on gallium):
 *  - one pipe_context of its own on its own freedreno screen, forced to sysmem rendering: on a5xx the graphics
 *    SSBOs are emitted for the fragment stage only and not in the binning pass, and the vertex shaders read their
 *    vertices from SSBOs (Iridium: vertex pulling through device pointers). All buffers of a draw are bound as
 *    fragment SSBOs (one SSBO space, SB4_SSBO); the vertex shader's ldgb uses the same slots.
 *  - a device pointer is (SSBO slot << 32 | offset) (spv2ir3 lowering); the stage's argument UBO (constbuf 1)
 *    holds the pointers.
 *  - viewport: Metal's top-left origin -> scale y negative; clip z 0..1 (clip_halfz), pixel centres at .5.
 */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include "pipe/p_context.h"
#include "pipe/p_defines.h"
#include "pipe/p_screen.h"
#include "pipe/p_state.h"
#include "frontend/winsys_handle.h"
#include "util/u_inlines.h"
#include "util/u_upload_mgr.h"
#include "util/u_sampler.h"
#include "util/u_gen_mipmap.h"
#include "util/format/u_format.h"
#include "util/blob.h"
#include "util/mesa-sha1.h"
#define XXH_INLINE_ALL
#include "util/xxhash.h"
#include "compiler/nir/nir.h"
#include "compiler/nir/nir_serialize.h"
#include "compiler/glsl_types.h"
#include <xf86drm.h>
#include "freedreno/a5xx/lv5.h"

#include "lvmtl.h"
#include "lvlower.c"
#include "lvair.c"
#include "lvpvrtc.c"

#define LVMTL_EXPORT __attribute__((visibility("default")))

extern struct pipe_screen *osmesa_create_screen(void);
extern int fd_mesa_debug;
#define LV_FD_DBG_SYSMEM (1u << 9)

/*
 * A buffer that has textures in its memory (lvmtl_texture_buffer): what was written there, by whom, since the last
 * submission. The driver orders and flushes per resource and knows nothing of two resources on one memory: before a
 * view is used whose bytes another one wrote, the work so far is submitted (submissions run in order, each with its
 * caches flushed).
 */
struct lv_mem {
   unsigned ref, n;
   uint32_t surface;                   /* an IOSurface's id, 0: a buffer's memory */
   struct lv_mem *next;                /* (the surfaces' only) */
   struct {
      uint32_t off, end;
      const struct lvmtl_res *who;
   } w[24];
};

/*
 * Which picture a texture holds: a number no other picture has, a new one at every write. Only of textures nobody else can
 * write (not of those in a buffer's or a surface's memory). Shared by a texture and its views.
 */
static uint64_t stamps;
struct lv_stamp {
   unsigned ref;
   bool zero;                          /* just made, its zeros are still to be written (texture_zeros) */
   uint64_t n;
};
struct lvmtl_res {
   struct pipe_resource *pr;
   struct lv_stamp *stamp;             /* NULL: others may write it */
   struct pipe_transfer *xfer;
   struct pipe_sampler_view *view;
   struct lv_mem *mem;
   uint32_t off, end;                  /* its bytes of mem */
   const uint8_t *cpu;                 /* a buffer's bytes (mapped for good) */
   bool gpu_w;                         /* the GPU wrote it, or may have: its bytes here may be behind */
   bool news;                          /* ... since lvmtl_buffer_news */
   uint8_t *shadow;                    /* its bytes all the same (buffer_shadow), NULL: none kept */
   bool seen;                          /* the program has its address: it may write there itself */
   /* a view of one level and slice on (lvmtl_texture_view): its first ones, and how many (levels 0: no view) */
   uint8_t level, levels;
   uint16_t slice, slices;
   enum pipe_format as;                /* a view that reads the same bits in another format, else NONE (0) */
   bool mips;                          /* the levels after the first hold something (a view of one was made) */
   bool stencil8;                      /* Metal's Stencil8 (the GPU has stencil only beside depth) */
   uint8_t swz[4];                     /* sampled channels, 1 + PIPE_SWIZZLE_*; 0: as they are */
   bool imported;                      /* in an IOSurface's memory, which the CPU caches */
   uint8_t pvrtc;                      /* bits a pixel of what is put in (lvpvrtc.c); 0: not PVRTC */
   bool pvrtc_rgb;                     /* (no alpha) */
   bool a1_low;                        /* A1BGR5, alpha in the lowest bit: the GPU has it in the highest (a1_turn) */
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
/* from lvmtl_pass_begin to lvmtl_pass_end: there is one context, and its targets are the pass's. Command buffers are committed on
 * several threads at once (a photo's fusion beside Portrait's preview): without it one drew into the other's targets, and
 * a photo came out green or black in parts. */
static pthread_mutex_t pass_lock = PTHREAD_MUTEX_INITIALIZER;
static struct pipe_screen *screen;
static struct pipe_context *pctx;
static int query_fd = -1, inited;
static void *velems;

/* [[stage_in]] vertex functions: input slot (the driver's vertex element index) -> Metal attribute index, 0xff none;
 * integer: the function reads the attribute as an integer (else integer data is converted, as Metal does) */
struct vs_inputs {
   void *cso;
   uint8_t n, attr[LVMTL_MAX_ATTR], integer[LVMTL_MAX_ATTR];
};
static struct vs_inputs *vs_in;
static unsigned vs_in_n, vs_in_cap;

/*
 * What a shader does with its buffers (lv_params_to_consts): one whose parameters are constants needs their copy, which the
 * CPU makes; `slow` is the same shader with its loads left, made at first need for buffers the GPU wrote.
 */
#define PARAM_MASKS (LV_PARAM_BYTES / 256)      /* (a bit a word) */
struct cso_info {
   void *cso, *slow;
   uint8_t stage;       /* 0 vertex, 1 fragment, 2 compute */
   uint8_t flags;       /* lvmtl_shader_flags */
   struct lv_params k;
   const void *nir;     /* before lv_params_to_consts */
   size_t nir_size;
   bool borrowed;       /* nir is the caller's (lvmtl_shader_create_kept): not to be freed */
   bool raw;            /* nir is as it came to lvmtl_shader_create: without tg4_nudge */
   /* what lvmtl_draw_sum needs (shader_reads) */
   uint64_t id;         /* no other shader ever had it */
   bool known;          /* it reads nothing but its inputs, textures, and these words of its parameters (LV_PARAM_BYTES of each) */
   bool ids;            /* its vertex or instance number too */
   char why[28];        /* why not known (for a log) */
   uint64_t words[16 * PARAM_MASKS], half[16 * PARAM_MASKS];        /* (half: of this word its low 16 bits) */
   struct lv_answers *answers;                                      /* (lv_conds_find) NULL: it asks nothing */
};

/* a fragment function's questions to its parameters, and the shaders made for how the draws answered them (cso_answered) */
struct lv_answers {
   struct lv_conds q;
   unsigned n;
   struct {
      uint32_t is, seen;
      void *cso;
   } a[8];
};
extern bool ir3_lv_shader_ready(void *hwcso);           /* (freedreno-lvready.patch) */
static struct cso_info *cso_infos;
static unsigned cso_n, cso_cap;

static struct cso_info *
cso_find(const void *cso)
{
   static uint16_t hint[1024];          /* (where it was last time: every draw asks for both of its shaders) */
   uint16_t *h = &hint[(uint32_t)((uintptr_t)cso >> 4) * 2654435769u >> 22];
   if (*h < cso_n && cso_infos[*h].cso == cso)
      return &cso_infos[*h];
   for (unsigned i = 0; i < cso_n; i++) {
      if (cso_infos[i].cso == cso) {
         *h = i;
         return &cso_infos[i];
      }
   }
   return NULL;
}

static void
cso_note(const struct cso_info *in)
{
   if (cso_n == cso_cap) {
      cso_cap = cso_cap ? cso_cap * 2 : 64;
      cso_infos = realloc(cso_infos, cso_cap * sizeof(*cso_infos));
   }
   cso_infos[cso_n] = *in;
   cso_infos[cso_n++].id = ++stamps;
}

/* vertex elements with the buffers they need (lvmtl_draw.vb) */
struct lv_velems {
   void *cso;
   uint64_t id;                        /* no other one ever had it */
   uint32_t vbmask;
   struct {
      uint32_t from, to;               /* the bytes of an element that are fetched */
      uint32_t stride, step;           /* (lvmtl_attr) */
   } vb[LVMTL_MAX_VB];
};
static struct pipe_framebuffer_state fb;

#define LOCK pthread_mutex_lock(&lock)
#define UNLOCK pthread_mutex_unlock(&lock)

/* (locked) what is in a texture changes */
static inline void
tex_written(lvmtl_res *r)
{
   if (r && r->stamp)
      r->stamp->n = ++stamps;
}

static enum pipe_format
mtl_format(unsigned f)
{
   if (f >= 222 && f <= 236)
      f -= 18;                         /* ASTC, HDR: a file of the LDR profile is the same in both (ANGLE has only these) */
   switch (f) {
   case 1: return PIPE_FORMAT_A8_UNORM;
   case 10: return PIPE_FORMAT_R8_UNORM;
   case 11: return PIPE_FORMAT_R8_SRGB;
   case 12: return PIPE_FORMAT_R8_SNORM;
   case 13: return PIPE_FORMAT_R8_UINT;
   case 14: return PIPE_FORMAT_R8_SINT;
   case 20: return PIPE_FORMAT_R16_UNORM;
   case 22: return PIPE_FORMAT_R16_SNORM;
   case 23: return PIPE_FORMAT_R16_UINT;      /* (NRF's still path views a camera plane as R16Uint) */
   case 24: return PIPE_FORMAT_R16_SINT;
   case 25: return PIPE_FORMAT_R16_FLOAT;
   case 30: return PIPE_FORMAT_R8G8_UNORM;
   case 31: return PIPE_FORMAT_R8G8_SRGB;
   case 32: return PIPE_FORMAT_R8G8_SNORM;
   case 40: return PIPE_FORMAT_B5G6R5_UNORM;
   case 41: return PIPE_FORMAT_B5G5R5A1_UNORM;        /* (a1_low) */
   case 42: return PIPE_FORMAT_A4B4G4R4_UNORM;        /* (freedreno-a5xx-formats.patch) */
   case 43: return PIPE_FORMAT_B5G5R5A1_UNORM;
   case 33: return PIPE_FORMAT_R8G8_UINT;
   case 34: return PIPE_FORMAT_R8G8_SINT;
   case 53: return PIPE_FORMAT_R32_UINT;
   case 54: return PIPE_FORMAT_R32_SINT;
   case 62: return PIPE_FORMAT_R16G16_SNORM;
   case 63: return PIPE_FORMAT_R16G16_UINT;
   case 64: return PIPE_FORMAT_R16G16_SINT;
   case 72: return PIPE_FORMAT_R8G8B8A8_SNORM;
   case 73: return PIPE_FORMAT_R8G8B8A8_UINT;
   case 74: return PIPE_FORMAT_R8G8B8A8_SINT;
   case 55: return PIPE_FORMAT_R32_FLOAT;
   case 60: return PIPE_FORMAT_R16G16_UNORM;
   case 65: return PIPE_FORMAT_R16G16_FLOAT;
   case 70: return PIPE_FORMAT_R8G8B8A8_UNORM;
   case 71: return PIPE_FORMAT_R8G8B8A8_SRGB;
   case 80: return PIPE_FORMAT_B8G8R8A8_UNORM;
   case 81: return PIPE_FORMAT_B8G8R8A8_SRGB;
   case 90: return PIPE_FORMAT_R10G10B10A2_UNORM;
   case 91: return PIPE_FORMAT_R10G10B10A2_UINT;
   case 92: return PIPE_FORMAT_R11G11B10_FLOAT;
   case 93: return PIPE_FORMAT_R9G9B9E5_FLOAT;
   case 94: return PIPE_FORMAT_B10G10R10A2_UNORM;
   case 105: return PIPE_FORMAT_R32G32_FLOAT;
   case 103: return PIPE_FORMAT_R32G32_UINT;
   case 104: return PIPE_FORMAT_R32G32_SINT;
   case 110: return PIPE_FORMAT_R16G16B16A16_UNORM;
   case 112: return PIPE_FORMAT_R16G16B16A16_SNORM;
   case 113: return PIPE_FORMAT_R16G16B16A16_UINT;
   case 114: return PIPE_FORMAT_R16G16B16A16_SINT;  /* (CMImaging's corner detector) */
   case 115: return PIPE_FORMAT_R16G16B16A16_FLOAT;
   case 125: return PIPE_FORMAT_R32G32B32A32_FLOAT;
   case 123: return PIPE_FORMAT_R32G32B32A32_UINT;
   case 124: return PIPE_FORMAT_R32G32B32A32_SINT;
   case 160: case 162: case 164: case 166: return PIPE_FORMAT_R8G8B8A8_UNORM;   /* PVRTC: unpacked (lvpvrtc.c) */
   case 161: case 163: case 165: case 167: return PIPE_FORMAT_R8G8B8A8_SRGB;
   case 170: return PIPE_FORMAT_ETC2_R11_UNORM;
   case 172: return PIPE_FORMAT_ETC2_R11_SNORM;
   case 174: return PIPE_FORMAT_ETC2_RG11_UNORM;
   case 176: return PIPE_FORMAT_ETC2_RG11_SNORM;
   case 178: return PIPE_FORMAT_ETC2_RGBA8;
   case 179: return PIPE_FORMAT_ETC2_SRGBA8;
   case 180: return PIPE_FORMAT_ETC2_RGB8;
   case 181: return PIPE_FORMAT_ETC2_SRGB8;
   case 182: return PIPE_FORMAT_ETC2_RGB8A1;
   case 183: return PIPE_FORMAT_ETC2_SRGB8A1;
   case 186: return PIPE_FORMAT_ASTC_4x4_SRGB;
   case 187: return PIPE_FORMAT_ASTC_5x4_SRGB;
   case 188: return PIPE_FORMAT_ASTC_5x5_SRGB;
   case 189: return PIPE_FORMAT_ASTC_6x5_SRGB;
   case 190: return PIPE_FORMAT_ASTC_6x6_SRGB;
   case 192: return PIPE_FORMAT_ASTC_8x5_SRGB;
   case 193: return PIPE_FORMAT_ASTC_8x6_SRGB;
   case 194: return PIPE_FORMAT_ASTC_8x8_SRGB;
   case 195: return PIPE_FORMAT_ASTC_10x5_SRGB;
   case 196: return PIPE_FORMAT_ASTC_10x6_SRGB;
   case 197: return PIPE_FORMAT_ASTC_10x8_SRGB;
   case 198: return PIPE_FORMAT_ASTC_10x10_SRGB;
   case 199: return PIPE_FORMAT_ASTC_12x10_SRGB;
   case 200: return PIPE_FORMAT_ASTC_12x12_SRGB;
   case 204: return PIPE_FORMAT_ASTC_4x4;
   case 205: return PIPE_FORMAT_ASTC_5x4;
   case 206: return PIPE_FORMAT_ASTC_5x5;
   case 207: return PIPE_FORMAT_ASTC_6x5;
   case 208: return PIPE_FORMAT_ASTC_6x6;
   case 210: return PIPE_FORMAT_ASTC_8x5;
   case 211: return PIPE_FORMAT_ASTC_8x6;
   case 212: return PIPE_FORMAT_ASTC_8x8;
   case 213: return PIPE_FORMAT_ASTC_10x5;
   case 214: return PIPE_FORMAT_ASTC_10x6;
   case 215: return PIPE_FORMAT_ASTC_10x8;
   case 216: return PIPE_FORMAT_ASTC_10x10;
   case 217: return PIPE_FORMAT_ASTC_12x10;
   case 218: return PIPE_FORMAT_ASTC_12x12;
   case 250: return PIPE_FORMAT_Z16_UNORM;
   case 252: return PIPE_FORMAT_Z32_FLOAT;
   case 253: return PIPE_FORMAT_S8_UINT;
   case 255: return PIPE_FORMAT_Z24_UNORM_S8_UINT;
   case 260: return PIPE_FORMAT_Z32_FLOAT_S8X24_UINT;
   case 261: return PIPE_FORMAT_X32_S8X24_UINT;         /* (views: the stencil of the two above) */
   case 262: return PIPE_FORMAT_X24S8_UINT;
   /* extended range (CAMetalLayer): closest gallium formats, range clamped */
   case 552: case 553: return PIPE_FORMAT_R16G16B16A16_FLOAT;
   case 554: case 555: return PIPE_FORMAT_B10G10R10X2_UNORM;
   default: return PIPE_FORMAT_NONE;
   }
}

extern int fd_lv_pitch64;   /* (userland/mesa/freedreno-lvpitch64.patch) */
extern bool fd5_lv_buf_written;     /* (freedreno-a5xx-writeflush.patch) */
extern int ir3_lv_pack_nir; /* (userland/mesa/freedreno-a5xx-packnir.patch) */

LVMTL_EXPORT unsigned
lvmtl_abi(void)
{
   return LVMTL_ABI;
}

/* draws: 0 Gallium's, 1 lv5.c's (Gallium's where it leaves them), 2 both, compared (boot-arg lv_metal_direct=, or LVMTL_DIRECT) */
static int direct;
static void *no_blend, *no_zsa;        /* bound when the bound one is destroyed */

LVMTL_EXPORT int
lvmtl_init(void)
{
   LOCK;
   if (!inited) {
      inited = 1;
      ir3_lv_pack_nir = lower_arg("lv_mtl_packnir=");    /* a compiled shader's NIR serialized (0: kept whole) */
      fd_lv_pitch64 = 1;      /* (sysmem only here: IOSurfaces with rows of 64 bytes are drawn to as they are) */
      /* the GLSL type tables (NIR (de)serialization, spirv_to_nir): made by a GL context, which this process may not have */
      glsl_type_singleton_init_or_ref();
      query_fd = drmOpenWithType("msm", NULL, DRM_NODE_RENDER);
      if (query_fd >= 0)
         screen = osmesa_create_screen();
      if (screen && screen->get_compiler_options && screen->finalize_nir)
         pctx = screen->context_create(screen, NULL, 0);
      if (pctx) {
         fd_mesa_debug |= LV_FD_DBG_SYSMEM;
         velems = pctx->create_vertex_elements_state(pctx, 0, NULL);
         pctx->bind_vertex_elements_state(pctx, velems);
         pctx->set_sample_mask(pctx, ~0u);
         const struct pipe_blend_state b0 = { 0 };
         const struct pipe_depth_stencil_alpha_state z0 = { 0 };
         no_blend = pctx->create_blend_state(pctx, &b0);
         no_zsa = pctx->create_depth_stencil_alpha_state(pctx, &z0);
         direct = getenv("LVMTL_DIRECT") ? atoi(getenv("LVMTL_DIRECT")) : lower_num("lv_metal_direct=", 1);
         lv5_wfi = getenv("LVMTL_WFI") ? atoi(getenv("LVMTL_WFI")) : lower_num("lv_metal_wfi=", 1);
      }
      fprintf(stderr, "lvmtl: fd %d screen %p (%s) context %p\n", query_fd, (void *)screen,
              screen ? screen->get_name(screen) : "-", (void *)pctx);
   }
   int ok = pctx != NULL;
   UNLOCK;
   return ok;
}

static const gl_shader_stage gl_stages[3] = { MESA_SHADER_VERTEX, MESA_SHADER_FRAGMENT, MESA_SHADER_COMPUTE };
static const enum pipe_shader_type pipe_stages[3] = { PIPE_SHADER_VERTEX, PIPE_SHADER_FRAGMENT, PIPE_SHADER_COMPUTE };

/* what a vertex function fetches: its load_input slots and their attributes (SPIR-V Location = Metal attribute) */
static void
vs_scan(nir_shader *nir, struct vs_inputs *v)
{
   memset(v, 0, sizeof(*v));
   memset(v->attr, 0xff, sizeof(v->attr));
   nir_foreach_function_impl(impl, nir) {
      nir_foreach_block(block, impl) {
         nir_foreach_instr(instr, block) {
            if (instr->type != nir_instr_type_intrinsic)
               continue;
            nir_intrinsic_instr *li = nir_instr_as_intrinsic(instr);
            if (li->intrinsic != nir_intrinsic_load_input)
               continue;
            nir_io_semantics sem = nir_intrinsic_io_semantics(li);
            unsigned slot = nir_intrinsic_base(li);
            if (nir_src_is_const(li->src[0]))
               slot += nir_src_as_uint(li->src[0]);
            if (slot >= LVMTL_MAX_ATTR || sem.location < VERT_ATTRIB_GENERIC0)
               continue;
            v->attr[slot] = (uint8_t)MIN2(sem.location - VERT_ATTRIB_GENERIC0, 0xfe);
            v->integer[slot] = nir_alu_type_get_base_type(nir_intrinsic_dest_type(li)) != nir_type_float;
            v->n = MAX2(v->n, slot + 1);
         }
      }
   }
}

static const struct vs_inputs *
vs_find(void *cso)
{
   for (unsigned i = 0; i < vs_in_n; i++) {
      if (vs_in[i].cso == cso)
         return &vs_in[i];
   }
   return NULL;
}

/*
 * A store of what a kernel takes long to make: mediaserverd prepares a hundred and seventy of them at its start, 30 seconds of
 * the processor each time. Small files in the process' temporary directory: a kernel's finished NIR ("fin", below) and
 * the driver's code (ir3_disk_cache.c, through ir3_lv_cache_get and _put). A file: the head, then the data.
 */
struct store_head {
   uint64_t id, sum;
   uint8_t key[20];
   uint32_t size;
};
static char store_dir[1024];
static uint64_t store_id;
extern void *(*ir3_lv_cache_get)(const uint8_t *key, size_t *size);     /* (userland/mesa/freedreno-ir3-cache.patch) */
extern void (*ir3_lv_cache_put)(const uint8_t *key, const void *data, size_t size);
extern int ir3_lv_atomic_order;   /* (userland/mesa/freedreno-a5xx-atomic.patch) */

static uint64_t
store_sum(const void *p, size_t n)
{
   const uint8_t *b = p;
   uint64_t h = 1469598103934665603ull ^ n, w;
   for (; n >= 8; n -= 8, b += 8) {
      memcpy(&w, b, 8);
      h = (h ^ w) * 1099511628211ull;
      h ^= h >> 32;
   }
   for (; n; n--, b++)
      h = (h ^ *b) * 1099511628211ull;
   return h;
}

/* (what else the code hangs on, besides the build and the shader: into every file's id) */
static uint64_t
store_ident(void)
{
   const char *nop = getenv("FD_IR3_ENDNOP");
   return store_id * 31 + (unsigned)ir3_lv_atomic_order * 7u + (nop ? (unsigned)atoi(nop) + 1u : 0u);
}

static void
store_name(char *to, size_t n, const uint8_t *key, const char *end)
{
   uint64_t k;
   memcpy(&k, key, 8);
   snprintf(to, n, "%s/lvbin-%08x-%016llx.%s", store_dir, (unsigned)store_id, (unsigned long long)k, end);
}

static void *
store_get(const uint8_t *key, size_t *size)
{
   char name[1100];
   struct store_head h;
   void *data = NULL;
   *size = 0;
   store_name(name, sizeof(name), key, "bin");
   int fd = open(name, O_RDONLY | O_CLOEXEC);
   if (fd < 0)
      return NULL;
   if (read(fd, &h, sizeof(h)) == (ssize_t)sizeof(h) && h.id == store_ident() && !memcmp(h.key, key, sizeof(h.key)) &&
       h.size && h.size < (64u << 20) && (data = malloc(h.size))) {
      /* (a file cut short by a hard reset has another sum) */
      if (read(fd, data, h.size) != (ssize_t)h.size || store_sum(data, h.size) != h.sum) {
         free(data);
         data = NULL;
      } else {
         *size = h.size;
      }
   }
   close(fd);
   return data;
}

static void
store_put(const uint8_t *key, const void *data, size_t size)
{
   static int failed;
   char name[1100], tmp[1100], end[24];
   struct store_head h = { .id = store_ident(), .sum = store_sum(data, size), .size = (uint32_t)size };
   if (failed > 2)
      return;
   memcpy(h.key, key, sizeof(h.key));
   snprintf(end, sizeof(end), "%d", (int)getpid());
   store_name(name, sizeof(name), key, "bin");
   store_name(tmp, sizeof(tmp), key, end);
   int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
   bool ok = fd >= 0 && write(fd, &h, sizeof(h)) == (ssize_t)sizeof(h) && write(fd, data, size) == (ssize_t)size;
   if (fd >= 0)
      close(fd);
   if (ok && rename(tmp, name) == 0)
      return;
   if (failed++ == 0)
      fprintf(stderr, "lvmtl: a compiled shader is not kept in %s: %s\n", store_dir, strerror(errno));
   if (fd >= 0)
      unlink(tmp);
}

/* where to keep compiled shaders, and the id of this build (LVMetal's lv_mesa_id) */
LVMTL_EXPORT void
lvmtl_set_store(const char *dir, uint64_t id)
{
   if (!dir || !*dir || strlen(dir) >= sizeof(store_dir))
      return;
   LOCK;
   snprintf(store_dir, sizeof(store_dir), "%s", dir);
   for (size_t n = strlen(store_dir); n > 1 && store_dir[n - 1] == '/'; n--)
      store_dir[n - 1] = 0;
   store_id = id;
   ir3_lv_cache_get = store_get;
   ir3_lv_cache_put = store_put;
   UNLOCK;
}

/*
 * A kernel's NIR when nothing is left to do but its code: parameters made constants, the driver's clean-up done.
 */
struct fin_head {
   struct lv_params k;
   uint32_t consts;     /* lv_params_to_consts did something: the NIR before it is needed for cso_slow */
};

static int
arg_nudge(void)
{
   static int nudge = -1;
   if (nudge < 0)
      nudge = lower_arg("lv_tg4_nudge=");
   return nudge;
}

static int
arg_params(void)
{
   static int params = -1;
   if (params < 0)
      params = lower_arg("lv_params=");        /* (0: every thread loads the parameters, as before) */
   return params;
}

static void
fin_key(uint8_t *key, const void *data, size_t size)
{
   const uint32_t how[3] = { 0x316e6966 /* "fin1" */, (uint32_t)arg_nudge(), (uint32_t)arg_params() };
   struct mesa_sha1 ctx;
   _mesa_sha1_init(&ctx);
   _mesa_sha1_update(&ctx, how, sizeof(how));
   _mesa_sha1_update(&ctx, data, size);
   _mesa_sha1_final(&ctx, key);
}

/* ... returned as it reads back: the driver's key of its code is made from the NIR, and is to be the same next time */
static nir_shader *
fin_put(const uint8_t *key, const struct cso_info *info, nir_shader *nir)
{
   const struct fin_head h = { .k = info->k, .consts = info->nir != NULL };
   struct blob b;
   blob_init(&b);
   blob_write_bytes(&b, &h, sizeof(h));
   while (b.size % 16)
      blob_write_uint8(&b, 0);
   const size_t at = b.size;
   struct blob n;
   blob_init(&n);          /* (a blob of its own: its alignment counts from its start) */
   nir_serialize(&n, nir, true);
   blob_write_bytes(&b, n.data, n.size);
   if (!b.out_of_memory && !n.out_of_memory && b.size == at + n.size) {
      struct blob_reader r;
      blob_reader_init(&r, n.data, n.size);
      nir_shader *back = nir_deserialize(NULL, nir->options, &r);
      if (back && !r.overrun) {
         store_put(key, b.data, b.size);
         ralloc_free(nir);
         nir = back;
      } else {
         ralloc_free(back);
      }
   }
   blob_finish(&n);
   blob_finish(&b);
   return nir;
}

static void *
kernel_cso(nir_shader *nir, struct cso_info *info)
{
   struct pipe_compute_state cs = { .ir_type = PIPE_SHADER_IR_NIR, .prog = nir,
                                    .static_shared_mem = nir->info.shared_size };
   info->cso = pctx->create_compute_state(pctx, &cs);
   if (info->cso)
      cso_note(info);
   else if (!info->borrowed)
      free((void *)info->nir);
   return info->cso;
}

/* a kernel finished in an earlier process, NULL: not kept. data: its NIR as the caller has it, kept: for good */
static void *
fin_get(const uint8_t *key, const void *data, size_t size, bool kept)
{
   const size_t at = (sizeof(struct fin_head) + 15) & ~(size_t)15;
   size_t n;
   uint8_t *f = store_get(key, &n);
   struct fin_head h;
   void *cso = NULL;
   if (f && n > at) {
      memcpy(&h, f, sizeof(h));
      struct cso_info info = { .k = h.k };
      struct blob_reader r;
      blob_reader_init(&r, f + at, n - at);
      nir_shader *nir = nir_deserialize(NULL, screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_COMPUTE), &r);
      if (nir && !r.overrun && nir->info.stage == MESA_SHADER_COMPUTE) {
         if (h.consts) {
            info.nir = kept ? data : malloc(size);
            info.nir_size = size;
            info.borrowed = kept;
            info.raw = true;
            if (!kept)
               memcpy((void *)info.nir, data, size);
         }
         cso = kernel_cso(nir, &info);
      } else {
         ralloc_free(nir);
      }
   }
   free(f);
   return cso;
}

/* finalized NIR -> the driver's CSO for the stage. src (NULL: not known): what a kernel's NIR was read from */
struct cso_src {
   const void *data;
   size_t size;
   bool kept;
   const uint8_t *key;
};

/* a word of which the low half is used (a 16-bit parameter: what is beside it may be anything) */
static bool
low_half_only(const nir_def *def, unsigned depth)
{
   nir_foreach_use_including_if(u, def) {
      if (nir_src_is_if(u) || nir_src_parent_instr(u)->type != nir_instr_type_alu)
         return false;
      nir_alu_instr *a = nir_instr_as_alu(nir_src_parent_instr(u));
      const bool half = a->op == nir_op_u2u16 || a->op == nir_op_i2i16 || a->op == nir_op_unpack_32_2x16_split_x ||
                        (a->op == nir_op_unpack_32_2x16 && nir_def_components_read(&a->def) == 1);
      if (!half && (a->op != nir_op_mov || depth > 3 || !low_half_only(&a->def, depth + 1)))
         return false;
   }
   return true;
}

/*
 * What a vertex or fragment shader reads (lvmtl_draw_sum), after lv_params_to_consts: `known` when that is only its inputs,
 * textures and constants, of which `words` are those of its parameters.
 */
static void
shader_reads(nir_shader *nir, struct cso_info *info)
{
   info->known = !nir->info.writes_memory;
   nir_foreach_function_impl(impl, nir) {
      nir_foreach_block(block, impl) {
         nir_foreach_instr(instr, block) {
            if (instr->type != nir_instr_type_intrinsic)
               continue;
            nir_intrinsic_instr *in = nir_instr_as_intrinsic(instr);
            switch (in->intrinsic) {
            case nir_intrinsic_load_ubo: {
               const unsigned size = in->def.num_components * in->def.bit_size / 8;
               const uint64_t at = nir_src_is_const(in->src[1]) ? nir_src_as_uint(in->src[1]) : 0;
               if (!nir_src_is_const(in->src[0]) || nir_src_as_uint(in->src[0]) != 1 || at < LV_PARAM_AT(0) ||
                   at + size > LV_PARAM_AT(16) || at % 4 != 0) {
                  info->known = false;        /* (a pointer: it goes on to read what it points at) */
                  snprintf(info->why, sizeof(info->why), "a pointer, %u", (unsigned)at);
                  break;
               }
               const bool half = size == 4 && in->def.bit_size == 32 && low_half_only(&in->def, 0);
               for (unsigned w = (at - LV_PARAM_AT(0)) / 4; w < DIV_ROUND_UP(at + size - LV_PARAM_AT(0), 4); w++) {
                  STATIC_ASSERT(LV_PARAM_BYTES % 256 == 0);
                  const uint64_t bit = 1ull << (w % 64);
                  if (!half)
                     info->half[w / 64] &= ~bit;
                  else if (!(info->words[w / 64] & bit))
                     info->half[w / 64] |= bit;
                  info->words[w / 64] |= bit;
               }
               break;
            }
            case nir_intrinsic_load_deref:
            case nir_intrinsic_store_deref:
            case nir_intrinsic_copy_deref:
            case nir_intrinsic_interp_deref_at_centroid:
            case nir_intrinsic_interp_deref_at_sample:
            case nir_intrinsic_interp_deref_at_offset:
               for (unsigned i = 0; i < (in->intrinsic == nir_intrinsic_copy_deref ? 2 : 1); i++) {
                  const nir_deref_instr *v = nir_src_as_deref(in->src[i]);
                  if (nir_deref_mode_is_one_of(v, nir_var_system_value)) {
                     info->ids |= nir->info.stage == MESA_SHADER_VERTEX;
                  } else if (!nir_deref_mode_is_in_set(v, nir_var_shader_in | nir_var_shader_out | nir_var_shader_temp |
                                                             nir_var_function_temp | nir_var_mem_constant)) {
                     info->known = false;
                     snprintf(info->why, sizeof(info->why), "memory of mode %#x", (unsigned)v->modes);
                  }
               }
               break;
            case nir_intrinsic_load_vertex_id:
            case nir_intrinsic_load_vertex_id_zero_base:
            case nir_intrinsic_load_base_vertex:
            case nir_intrinsic_load_first_vertex:
            case nir_intrinsic_load_instance_id:
            case nir_intrinsic_load_base_instance:
               info->ids = true;
               break;
            case nir_intrinsic_load_input:
            case nir_intrinsic_load_interpolated_input:
            case nir_intrinsic_load_barycentric_pixel:
            case nir_intrinsic_load_barycentric_centroid:
            case nir_intrinsic_load_barycentric_sample:
            case nir_intrinsic_load_barycentric_at_offset:
            case nir_intrinsic_load_barycentric_at_sample:
            case nir_intrinsic_load_frag_coord:
            case nir_intrinsic_load_front_face:
            case nir_intrinsic_load_point_coord:
            case nir_intrinsic_load_output:
            case nir_intrinsic_store_output:
            case nir_intrinsic_load_constant:
            case nir_intrinsic_load_reg:
            case nir_intrinsic_store_reg:
            case nir_intrinsic_decl_reg:
            case nir_intrinsic_terminate:
            case nir_intrinsic_terminate_if:
            case nir_intrinsic_demote:
            case nir_intrinsic_demote_if:
            case nir_intrinsic_ddx:
            case nir_intrinsic_ddy:
            case nir_intrinsic_ddx_fine:
            case nir_intrinsic_ddy_fine:
            case nir_intrinsic_ddx_coarse:
            case nir_intrinsic_ddy_coarse:
               break;
            default:
               info->known = false;
               unsigned p;
               uint64_t off;
               if (in->intrinsic == nir_intrinsic_load_ssbo && lv_ptr(&in->src[0], &in->src[1], &p, &off))
                  snprintf(info->why, sizeof(info->why), "%ux%u bits at %u of %u", in->def.num_components, in->def.bit_size, (unsigned)off, p);
               else
                  snprintf(info->why, sizeof(info->why), "%s", nir_intrinsic_infos[in->intrinsic].name);
            }
         }
      }
   }
}

/* it samples, and only right where its first varying says (CoreAnimation's texture coordinates 0) */
static bool
samples_at_varying(nir_shader *nir)
{
   bool any = false;
   nir_foreach_function_impl(impl, nir) {
      nir_foreach_block(block, impl) {
         nir_foreach_instr(instr, block) {
            if (instr->type != nir_instr_type_tex)
               continue;
            const nir_tex_instr *t = nir_instr_as_tex(instr);
            const int c = nir_tex_instr_src_index(t, nir_tex_src_coord);
            if (c < 0 || nir_tex_instr_src_index(t, nir_tex_src_offset) >= 0)
               return false;
            for (unsigned i = 0; i < 2 && i < t->src[c].src.ssa->num_components; i++) {
               const nir_scalar s = nir_scalar_resolved(t->src[c].src.ssa, i);
               if (s.def->parent_instr->type != nir_instr_type_intrinsic)
                  return false;
               const nir_intrinsic_instr *in = nir_instr_as_intrinsic(s.def->parent_instr);
               if ((in->intrinsic != nir_intrinsic_load_interpolated_input && in->intrinsic != nir_intrinsic_load_input) ||
                   nir_intrinsic_io_semantics(in).location != VARYING_SLOT_VAR0 || nir_intrinsic_component(in) + s.comp != i)
                  return false;
            }
            any = true;
         }
      }
   }
   return any;
}

/* the function gives the colour attachment 0 one texel of its one texture, just as it is */
static bool
gives_texel(nir_shader *nir)
{
   const nir_tex_instr *tex = NULL;
   bool given = false;
   nir_foreach_function_impl(impl, nir) {
      nir_foreach_block(block, impl) {
         nir_foreach_instr(instr, block) {
            if (instr->type == nir_instr_type_tex) {
               if (tex)
                  return false;
               tex = nir_instr_as_tex(instr);
               continue;
            }
            const nir_intrinsic_instr *in = instr->type == nir_instr_type_intrinsic ? nir_instr_as_intrinsic(instr) : NULL;
            if (!in || in->intrinsic != nir_intrinsic_store_output || nir_intrinsic_io_semantics(in).location != FRAG_RESULT_DATA0)
               continue;
            if (given || !tex || (tex->op != nir_texop_tex && tex->op != nir_texop_txb) || nir_intrinsic_write_mask(in) != 15 ||
                nir_intrinsic_component(in) != 0 || in->src[0].ssa->num_components != 4)
               return false;
            for (unsigned i = 0; i < 4; i++) {
               const nir_scalar s = nir_scalar_resolved(in->src[0].ssa, i);
               if (s.def != &tex->def || s.comp != i)
                  return false;
            }
            given = true;
         }
      }
   }
   return given;
}

/* (of a copy: the inputs and outputs are still in variables of the function) */
static unsigned
sampling_flags(const nir_shader *nir)
{
   nir_shader *s = nir_shader_clone(NULL, nir);
   NIR_PASS_V(s, nir_lower_vars_to_ssa);
   const unsigned f = samples_at_varying(s) ? gives_texel(s) ? 12 : 4 : 0;
   ralloc_free(s);
   return f;
}

static int
arg_answers(void)
{
   static int on = -1;
   if (on < 0)
      on = lower_arg("lv_answers=");
   return on;
}

/* (after lv_params_to_consts) only for functions that go this way or that: elsewhere a shader more is not worth it */
static struct lv_answers *
answers_of(nir_shader *nir)
{
   bool branches = false;
   nir_foreach_function_impl(impl, nir) {
      foreach_list_typed(nir_cf_node, node, node, &impl->body)
         branches |= node->type != nir_cf_node_block;
   }
   struct lv_answers *w = branches ? calloc(1, sizeof(*w)) : NULL;
   if (!w)
      return NULL;
   lv_conds_find(nir, &w->q);
   if (w->q.n != 0)
      return w;
   free(w);
   return NULL;
}

static void *
make_cso(int stage, nir_shader *nir, const struct cso_src *src)
{
   if (arg_nudge())
      NIR_PASS_V(nir, nir_shader_instructions_pass, tg4_nudge, nir_metadata_control_flow, NULL);
   struct cso_info info = { .stage = stage };
   if (stage != 2) {
      nir_shader_gather_info(nir, nir_shader_get_entrypoint(nir));
      info.flags = (stage == 1 && nir->info.fs.uses_discard) | (nir->info.writes_memory ? 2 : 0) |
                   (stage == 1 ? sampling_flags(nir) : 0);
   }
   if (stage == 2 && arg_params() && src && src->kept) {
      if (lv_params_to_consts(nir, &info.k)) {
         info.nir = src->data;
         info.nir_size = src->size;
         info.borrowed = info.raw = true;
      }
   } else if ((stage == 2 || !nir->info.writes_memory) && arg_params()) {
      /* (CoreAnimation's vertex function: its matrix, six loads a vertex; the fragment one: a level bias, colours, an
       * edge's numbers, loaded for every pixel) */
      struct blob b;
      blob_init(&b);
      nir_serialize(&b, nir, false);
      if (!b.out_of_memory && lv_params_to_consts(nir, &info.k)) {
         void *copy = malloc(b.size);
         memcpy(copy, b.data, b.size);
         info.nir = copy;
         info.nir_size = b.size;
         info.answers = stage == 1 && arg_answers() ? answers_of(nir) : NULL;
      }
      blob_finish(&b);
   } else {
      info.k.writes = nir->info.writes_memory ? 0xffff : 0;    /* (a draw's: not looked into) */
   }
   if (stage != 2)
      shader_reads(nir, &info);
   char *err = screen->finalize_nir(screen, nir);
   if (err) {
      fprintf(stderr, "lvmtl: finalize: %s\n", err);
      free(err);
   }
   if (stage == 2) {
      if (src && src->key && !err)
         nir = fin_put(src->key, &info, nir);
      return kernel_cso(nir, &info);
   }
   struct pipe_shader_state s = { .type = PIPE_SHADER_IR_NIR, .ir.nir = nir };
   if (stage == 1) {
      info.cso = pctx->create_fs_state(pctx, &s);
      if (info.cso)
         cso_note(&info);
      else
         free((void *)info.nir);
      return info.cso;
   }
   struct vs_inputs in;
   vs_scan(nir, &in);      /* (before the driver takes the NIR) */
   void *cso = pctx->create_vs_state(pctx, &s);
   info.cso = cso;
   if (cso)
      cso_note(&info);
   else
      free((void *)info.nir);
   if (cso && in.n) {
      if (vs_in_n == vs_in_cap) {
         vs_in_cap = vs_in_cap ? vs_in_cap * 2 : 16;
         vs_in = realloc(vs_in, vs_in_cap * sizeof(*vs_in));
      }
      in.cso = cso;
      vs_in[vs_in_n++] = in;
   }
   return cso;
}

LVMTL_EXPORT unsigned
lvmtl_shader_flags(void *shader)
{
   LOCK;
   const struct cso_info *ci = cso_find(shader);
   const unsigned f = ci ? ci->flags : 3;
   UNLOCK;
   return f;
}

extern int ir3_shader_debug;   /* (enum ir3_shader_debug in ir3_compiler.h) */

static int cs_atomic_test;

/* LVMetal's lv_metal_atomic: 0 (default) no atomics for the 16-bit stores (lvlower.c); N > 0 keeps them, with the
 * atomic's sources in order N - 1 (the Mesa patch), and the self-tests include T18 */
LVMTL_EXPORT void
lvmtl_set_atomic(int n)
{
   cs_atomic_test = n > 0;
   lv_lower_keep_atomics = n > 0;
   ir3_lv_atomic_order = n > 0 ? n - 1 : 0;
   if (n > 0)
      fprintf(stderr, "lvmtl: atomics kept, source order %d\n", n - 1);
}
static unsigned lv_dbg;        /* bit 31: after a dispatch, wait and read its SSBOs back through the driver */

LVMTL_EXPORT void
lvmtl_set_debug(unsigned ir3_flags)
{
   lv_dbg = ir3_flags & 0x80000000u;
   ir3_shader_debug = (int)(ir3_flags & 0x7fffffffu);
   fprintf(stderr, "lvmtl: ir3_shader_debug %#x\n", ir3_flags);
}

static void *
shader_create(int stage, const void *data, size_t size, bool kept)
{
   if (stage < 0 || stage > 2)
      return NULL;
   gl_shader_stage st = gl_stages[stage];
   void *cso = NULL;
   uint8_t key[20];
   LOCK;
   const bool store = stage == 2 && store_dir[0] && !ir3_shader_debug;
   if (store) {
      fin_key(key, data, size);
      cso = fin_get(key, data, size, kept);
      if (cso) {
         UNLOCK;
         return cso;
      }
   }
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, pipe_stages[stage]);
   struct blob_reader r;
   blob_reader_init(&r, data, size);
   nir_shader *nir = nir_deserialize(NULL, o, &r);
   if (r.overrun)
      fprintf(stderr, "lvmtl: a shader of %zu bytes is cut short: not used\n", size);
   if (nir && !r.overrun && nir->info.stage == st) {
      const struct cso_src src = { .data = data, .size = size, .kept = kept, .key = store ? key : NULL };
      cso = make_cso(stage, nir, &src);
   } else if (nir) {
      ralloc_free(nir);
   }
   UNLOCK;
   return cso;
}

LVMTL_EXPORT void *
lvmtl_shader_create(int stage, const void *data, size_t size)
{
   return shader_create(stage, data, size, false);
}

LVMTL_EXPORT void *
lvmtl_shader_create_kept(int stage, const void *data, size_t size)
{
   return shader_create(stage, data, size, true);
}

LVMTL_EXPORT void *
lvmtl_shader_spirv2(int stage, const uint32_t *words, size_t nwords, const char *entry,
                    const struct lvmtl_spec *spec, unsigned nspec, uint8_t *slotmap)
{
   struct nir_spirv_specialization sp[1024];   /* (VideoToolbox: 3 + 202 values + 202 defined flags) */
   void *cso = NULL;
   if (stage < 0 || stage > 2)
      return NULL;
   if (nspec > 1024)
      nspec = 1024;
   memset(sp, 0, sizeof(sp));
   for (unsigned i = 0; i < nspec; i++) {
      sp[i].id = spec[i].id;
      sp[i].value.u64 = spec[i].bits;
   }
   /* (the translation needs no context: only the driver's part holds the lock, so a big kernel does not stop the
    *  process's other GPU work for seconds) */
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, pipe_stages[stage]);
   struct lv_slotmap map;
   nir_shader *nir = lv_spirv_lower_map(words, nwords, gl_stages[stage], entry, sp, nspec, o, slotmap ? &map : NULL);
   LOCK;
   if (nir)
      cso = make_cso(stage, nir, NULL);
   if (slotmap)
      memcpy(slotmap, &map, sizeof(map));
   UNLOCK;
   return cso;
}

/* the specialized, lowered NIR serialized (lvmtl_shader_create takes it): for LVMetal's disk cache of big kernels */
LVMTL_EXPORT void *
lvmtl_spirv_nir(int stage, const uint32_t *words, size_t nwords, const char *entry, const struct lvmtl_spec *spec,
                unsigned nspec, uint8_t *slotmap, size_t *size)
{
   struct nir_spirv_specialization sp[1024];   /* (VideoToolbox: 3 + 202 values + 202 defined flags) */
   *size = 0;
   if (stage < 0 || stage > 2)
      return NULL;
   if (nspec > 1024)
      nspec = 1024;
   memset(sp, 0, sizeof(sp));
   for (unsigned i = 0; i < nspec; i++) {
      sp[i].id = spec[i].id;
      sp[i].value.u64 = spec[i].bits;
   }
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, pipe_stages[stage]);
   struct lv_slotmap map;
   nir_shader *nir = lv_spirv_lower_map(words, nwords, gl_stages[stage], entry, sp, nspec, o, &map);
   if (!nir)
      return NULL;
   if (slotmap)
      memcpy(slotmap, &map, sizeof(map));
   struct blob b;
   blob_init(&b);
   nir_serialize(&b, nir, false);
   ralloc_free(nir);
   void *out = NULL;
   if (!b.out_of_memory) {
      out = malloc(b.size);
      if (out) {
         memcpy(out, b.data, b.size);
         *size = b.size;
      }
   }
   blob_finish(&b);
   return out;
}

LVMTL_EXPORT void *
lvmtl_shader_spirv(int stage, const uint32_t *words, size_t nwords, const char *entry,
                   const struct lvmtl_spec *spec, unsigned nspec)
{
   return lvmtl_shader_spirv2(stage, words, nwords, entry, spec, nspec, NULL);
}

/* what an AIR function takes, a line an argument (air/air_to_nir.c, "reflection"); malloc'd, NULL: not readable */
LVMTL_EXPORT char *
lvmtl_air_reflect(const void *bitcode, size_t size)
{
   void *mem = ralloc_context(NULL);
   const char *text = NULL, *why = NULL;
   char *out = air_module_reflection(mem, bitcode, size, &text, &why) >= 0 && text ? strdup(text) : NULL;
   ralloc_free(mem);
   return out;
}

/* AIR -> NIR (lvair.c): needs no context and holds no lock */
LVMTL_EXPORT void *
lvmtl_air_nir(const void *bitcode, size_t bitcode_size, const struct lvmtl_spec *spec, unsigned nspec,
              struct lvmtl_air_info *info, size_t *size)
{
   *size = 0;
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_COMPUTE);
   nir_shader *nir = lv_air_lower(bitcode, bitcode_size, spec, nspec, o, info);
   if (!nir)
      return NULL;
   struct blob b;
   blob_init(&b);
   nir_serialize(&b, nir, true);
   ralloc_free(nir);
   void *out = b.out_of_memory ? NULL : malloc(b.size);
   if (out) {
      memcpy(out, b.data, b.size);
      *size = b.size;
   }
   blob_finish(&b);
   return out;
}

LVMTL_EXPORT void *
lvmtl_shader_create_fs(const void *data, size_t size, const uint32_t *vs_vary, const uint32_t *fs_vary)
{
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_FRAGMENT);
   struct blob_reader r;
   blob_reader_init(&r, data, size);
   nir_shader *nir = nir_deserialize(NULL, o, &r);
   if (nir && (r.overrun || nir->info.stage != MESA_SHADER_FRAGMENT)) {
      ralloc_free(nir);
      nir = NULL;
   }
   if (!nir)
      return NULL;
   lv_air_link_stages(nir, vs_vary, fs_vary);
   LOCK;
   void *cso = make_cso(1, nir, NULL);
   UNLOCK;
   return cso;
}

LVMTL_EXPORT void
lvmtl_shader_destroy(void *shader, int stage)
{
   LOCK;
   struct cso_info *ci = cso_find(shader);
   if (stage != 2) {
      lv5_forget(pctx, shader);
      if (ci && ci->slow)
         lv5_forget(pctx, ci->slow);
   }
   if (ci) {
      if (ci->slow && ci->stage == 2)
         pctx->delete_compute_state(pctx, ci->slow);
      else if (ci->slow && ci->stage == 1)
         pctx->delete_fs_state(pctx, ci->slow);
      else if (ci->slow)
         pctx->delete_vs_state(pctx, ci->slow);
      for (unsigned i = 0; ci->answers && i < ci->answers->n; i++) {
         if (ci->answers->a[i].cso) {
            lv5_forget(pctx, ci->answers->a[i].cso);
            pctx->delete_fs_state(pctx, ci->answers->a[i].cso);
         }
      }
      free(ci->answers);
      if (!ci->borrowed)
         free((void *)ci->nir);
      *ci = cso_infos[--cso_n];
   }
   if (stage == 2)
      pctx->delete_compute_state(pctx, shader);
   else if (stage == 1)
      pctx->delete_fs_state(pctx, shader);
   else {
      for (unsigned i = 0; i < vs_in_n; i++) {
         if (vs_in[i].cso == shader) {
            vs_in[i] = vs_in[--vs_in_n];
            break;
         }
      }
      pctx->delete_vs_state(pctx, shader);
   }
   UNLOCK;
}

/* MTLVertexFormat -> the gallium format; integer data read by a float input is converted (the scaled formats) */
static enum pipe_format
vertex_format(unsigned f, int integer)
{
#define I(u, s) return integer ? PIPE_FORMAT_##u : PIPE_FORMAT_##s
   switch (f) {
   case 1: I(R8G8_UINT, R8G8_USCALED);
   case 2: I(R8G8B8_UINT, R8G8B8_USCALED);
   case 3: I(R8G8B8A8_UINT, R8G8B8A8_USCALED);
   case 4: I(R8G8_SINT, R8G8_SSCALED);
   case 5: I(R8G8B8_SINT, R8G8B8_SSCALED);
   case 6: I(R8G8B8A8_SINT, R8G8B8A8_SSCALED);
   case 7: return PIPE_FORMAT_R8G8_UNORM;
   case 8: return PIPE_FORMAT_R8G8B8_UNORM;
   case 9: return PIPE_FORMAT_R8G8B8A8_UNORM;
   case 10: return PIPE_FORMAT_R8G8_SNORM;
   case 11: return PIPE_FORMAT_R8G8B8_SNORM;
   case 12: return PIPE_FORMAT_R8G8B8A8_SNORM;
   case 13: I(R16G16_UINT, R16G16_USCALED);
   case 14: I(R16G16B16_UINT, R16G16B16_USCALED);
   case 15: I(R16G16B16A16_UINT, R16G16B16A16_USCALED);
   case 16: I(R16G16_SINT, R16G16_SSCALED);
   case 17: I(R16G16B16_SINT, R16G16B16_SSCALED);
   case 18: I(R16G16B16A16_SINT, R16G16B16A16_SSCALED);
   case 19: return PIPE_FORMAT_R16G16_UNORM;
   case 20: return PIPE_FORMAT_R16G16B16_UNORM;
   case 21: return PIPE_FORMAT_R16G16B16A16_UNORM;
   case 22: return PIPE_FORMAT_R16G16_SNORM;
   case 23: return PIPE_FORMAT_R16G16B16_SNORM;
   case 24: return PIPE_FORMAT_R16G16B16A16_SNORM;
   case 25: return PIPE_FORMAT_R16G16_FLOAT;
   case 26: return PIPE_FORMAT_R16G16B16_FLOAT;
   case 27: return PIPE_FORMAT_R16G16B16A16_FLOAT;
   case 28: return PIPE_FORMAT_R32_FLOAT;
   case 29: return PIPE_FORMAT_R32G32_FLOAT;
   case 30: return PIPE_FORMAT_R32G32B32_FLOAT;
   case 31: return PIPE_FORMAT_R32G32B32A32_FLOAT;
   case 32: I(R32_SINT, R32_SSCALED);
   case 33: I(R32G32_SINT, R32G32_SSCALED);
   case 34: I(R32G32B32_SINT, R32G32B32_SSCALED);
   case 35: I(R32G32B32A32_SINT, R32G32B32A32_SSCALED);
   case 36: I(R32_UINT, R32_USCALED);
   case 37: I(R32G32_UINT, R32G32_USCALED);
   case 38: I(R32G32B32_UINT, R32G32B32_USCALED);
   case 39: I(R32G32B32A32_UINT, R32G32B32A32_USCALED);
   case 40: return PIPE_FORMAT_R10G10B10A2_SNORM;
   case 41: return PIPE_FORMAT_R10G10B10A2_UNORM;
   case 42: return PIPE_FORMAT_B8G8R8A8_UNORM;
   case 45: I(R8_UINT, R8_USCALED);
   case 46: I(R8_SINT, R8_SSCALED);
   case 47: return PIPE_FORMAT_R8_UNORM;
   case 48: return PIPE_FORMAT_R8_SNORM;
   case 49: I(R16_UINT, R16_USCALED);
   case 50: I(R16_SINT, R16_SSCALED);
   case 51: return PIPE_FORMAT_R16_UNORM;
   case 52: return PIPE_FORMAT_R16_SNORM;
   case 53: return PIPE_FORMAT_R16_FLOAT;
   default: return PIPE_FORMAT_NONE;
   }
#undef I
}

LVMTL_EXPORT void *
lvmtl_velems_create(void *vs, const struct lvmtl_attr *attr, unsigned nattr)
{
   struct pipe_vertex_element e[LVMTL_MAX_ATTR];
   struct lv_velems *ve = NULL, used = { 0 };
   uint32_t vbmask = 0;
   memset(e, 0, sizeof(e));
   LOCK;
   const struct vs_inputs *v = vs_find(vs);
   unsigned n = v ? v->n : 0;
   for (unsigned i = 0; i < n; i++) {
      unsigned a = v->attr[i];
      if (a == 0xff)
         continue;            /* (a slot the function does not load: the driver skips it) */
      enum pipe_format f = a < nattr && attr[a].vb < LVMTL_MAX_VB ? vertex_format(attr[a].format, v->integer[i])
                                                                  : PIPE_FORMAT_NONE;
      if (f == PIPE_FORMAT_NONE || attr[a].offset > 0xffff ||
          !screen->is_format_supported(screen, f, PIPE_BUFFER, 0, 0, PIPE_BIND_VERTEX_BUFFER)) {
         fprintf(stderr, "lvmtl: vertex input %u (attribute %u, format %u): no fetch\n", i, a,
                 a < nattr ? attr[a].format : 0);
         n = 0;
         break;
      }
      e[i].src_offset = (uint16_t)attr[a].offset;
      e[i].vertex_buffer_index = attr[a].vb;
      e[i].src_format = f;
      e[i].src_stride = attr[a].stride;
      e[i].instance_divisor = attr[a].step;
      const uint32_t end = attr[a].offset + util_format_get_blocksize(f);
      const unsigned k = attr[a].vb;
      if (!(vbmask & (1u << k)) || attr[a].offset < used.vb[k].from)
         used.vb[k].from = attr[a].offset;
      used.vb[k].to = MAX2(used.vb[k].to, end);
      used.vb[k].stride = attr[a].stride;
      used.vb[k].step = attr[a].step;
      vbmask |= 1u << k;
   }
   if (n && vbmask) {
      ve = calloc(1, sizeof(*ve));
      *ve = used;
      ve->id = ++stamps;
      ve->cso = pctx->create_vertex_elements_state(pctx, n, e);
      ve->vbmask = vbmask;
      if (!ve->cso) {
         free(ve);
         ve = NULL;
      }
   }
   UNLOCK;
   return ve;
}

static const unsigned wrap[] = { PIPE_TEX_WRAP_CLAMP_TO_EDGE, PIPE_TEX_WRAP_MIRROR_CLAMP_TO_EDGE, PIPE_TEX_WRAP_REPEAT,
                                 PIPE_TEX_WRAP_MIRROR_REPEAT, PIPE_TEX_WRAP_CLAMP_TO_BORDER, PIPE_TEX_WRAP_CLAMP_TO_BORDER };

LVMTL_EXPORT void *
lvmtl_sampler_create(const struct lvmtl_sampler_desc *d)
{
   struct pipe_sampler_state s = { 0 };
   s.wrap_s = wrap[d->s % 6];
   s.wrap_t = wrap[d->t % 6];
   s.wrap_r = wrap[d->r % 6];
   s.mag_img_filter = d->mag ? PIPE_TEX_FILTER_LINEAR : PIPE_TEX_FILTER_NEAREST;
   s.min_img_filter = d->min ? PIPE_TEX_FILTER_LINEAR : PIPE_TEX_FILTER_NEAREST;
   s.min_mip_filter = d->mip == 0 ? PIPE_TEX_MIPFILTER_NONE : d->mip == 1 ? PIPE_TEX_MIPFILTER_NEAREST : PIPE_TEX_MIPFILTER_LINEAR;
   s.unnormalized_coords = !d->normalized;
   if (d->compare) {                /* (0, Never, is the default; only sample_compare looks at it) */
      s.compare_mode = PIPE_TEX_COMPARE_R_TO_TEXTURE;
      s.compare_func = d->compare;      /* MTLCompareFunction == PIPE_FUNC_* */
   }
   s.max_anisotropy = d->aniso > 1 ? d->aniso : 0;
   s.seamless_cube_map = 1;
   /* (a5xx has 4.8 bits for these and takes the low ones of what is given: 65504, constexpr samplers' "no limit", was 0,
    * so every level read was the first: Portrait's blur) */
   s.min_lod = CLAMP(d->lod_min, 0.0f, 15.0f);
   s.max_lod = CLAMP(d->lod_max, 0.0f, 15.0f);
   if (d->border == 1)
      s.border_color.f[3] = 1.0f;
   else if (d->border == 2)
      s.border_color.f[0] = s.border_color.f[1] = s.border_color.f[2] = s.border_color.f[3] = 1.0f;
   s.border_color_format = PIPE_FORMAT_R32G32B32A32_FLOAT;     /* (none: only the first component is taken) */
   LOCK;
   void *cso = pctx->create_sampler_state(pctx, &s);
   UNLOCK;
   return cso;
}

static const unsigned bfactor[] = {
   PIPE_BLENDFACTOR_ZERO, PIPE_BLENDFACTOR_ONE, PIPE_BLENDFACTOR_SRC_COLOR, PIPE_BLENDFACTOR_INV_SRC_COLOR,
   PIPE_BLENDFACTOR_SRC_ALPHA, PIPE_BLENDFACTOR_INV_SRC_ALPHA, PIPE_BLENDFACTOR_DST_COLOR, PIPE_BLENDFACTOR_INV_DST_COLOR,
   PIPE_BLENDFACTOR_DST_ALPHA, PIPE_BLENDFACTOR_INV_DST_ALPHA, PIPE_BLENDFACTOR_SRC_ALPHA_SATURATE,
   PIPE_BLENDFACTOR_CONST_COLOR, PIPE_BLENDFACTOR_INV_CONST_COLOR, PIPE_BLENDFACTOR_CONST_ALPHA,
   PIPE_BLENDFACTOR_INV_CONST_ALPHA, PIPE_BLENDFACTOR_SRC1_COLOR, PIPE_BLENDFACTOR_INV_SRC1_COLOR,
   PIPE_BLENDFACTOR_SRC1_ALPHA, PIPE_BLENDFACTOR_INV_SRC1_ALPHA,
};
static const unsigned bfunc[] = { PIPE_BLEND_ADD, PIPE_BLEND_SUBTRACT, PIPE_BLEND_REVERSE_SUBTRACT, PIPE_BLEND_MIN,
                                  PIPE_BLEND_MAX };

LVMTL_EXPORT void *
lvmtl_blend_create(const struct lvmtl_blend_desc *d)
{
   struct pipe_blend_state b = { 0 };
   b.independent_blend_enable = 1;
   b.alpha_to_coverage = d->alpha_to_coverage;
   b.max_rt = LVMTL_MAX_COLOR - 1;
   for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
      unsigned m = d->rt[i].write_mask;
      b.rt[i].colormask = ((m >> 3) & 1) | ((m >> 1) & 2) | ((m << 1) & 4) | ((m << 3) & 8);
      b.rt[i].blend_enable = d->rt[i].enable;
      b.rt[i].rgb_func = bfunc[d->rt[i].rgb_op % 5];
      b.rt[i].alpha_func = bfunc[d->rt[i].a_op % 5];
      b.rt[i].rgb_src_factor = bfactor[d->rt[i].src_rgb % 19];
      b.rt[i].rgb_dst_factor = bfactor[d->rt[i].dst_rgb % 19];
      b.rt[i].alpha_src_factor = bfactor[d->rt[i].src_a % 19];
      b.rt[i].alpha_dst_factor = bfactor[d->rt[i].dst_a % 19];
   }
   LOCK;
   void *cso = pctx->create_blend_state(pctx, &b);
   UNLOCK;
   return cso;
}

LVMTL_EXPORT void *
lvmtl_depth_create(const struct lvmtl_depth_desc *d)
{
   struct pipe_depth_stencil_alpha_state s = { 0 };
   s.depth_enabled = d->compare != 7 || d->write;
   s.depth_writemask = d->write;
   s.depth_func = d->compare;
   /* MTLStencilOperation -> PIPE_STENCIL_OP_* */
   static const uint8_t op[8] = { PIPE_STENCIL_OP_KEEP, PIPE_STENCIL_OP_ZERO, PIPE_STENCIL_OP_REPLACE, PIPE_STENCIL_OP_INCR,
                                  PIPE_STENCIL_OP_DECR, PIPE_STENCIL_OP_INVERT, PIPE_STENCIL_OP_INCR_WRAP,
                                  PIPE_STENCIL_OP_DECR_WRAP };
   for (int i = 0; i < 2 && (d->st[0].on || d->st[1].on); i++) {
      s.stencil[i].enabled = 1;        /* (a face without a descriptor: no test, nothing written) */
      s.stencil[i].func = d->st[i].on ? d->st[i].compare & 7 : PIPE_FUNC_ALWAYS;
      s.stencil[i].fail_op = d->st[i].on ? op[d->st[i].fail & 7] : PIPE_STENCIL_OP_KEEP;
      s.stencil[i].zfail_op = d->st[i].on ? op[d->st[i].zfail & 7] : PIPE_STENCIL_OP_KEEP;
      s.stencil[i].zpass_op = d->st[i].on ? op[d->st[i].pass & 7] : PIPE_STENCIL_OP_KEEP;
      s.stencil[i].valuemask = d->st[i].read_mask;
      s.stencil[i].writemask = d->st[i].on ? d->st[i].write_mask : 0;
   }
   LOCK;
   void *cso = pctx->create_depth_stencil_alpha_state(pctx, &s);
   UNLOCK;
   return cso;
}

LVMTL_EXPORT void
lvmtl_state_destroy(void *state, int kind)
{
   LOCK;
   if (kind == 0) {
      /* none stays bound (the next draw or kernel binds its own): a blit in between would read the freed one */
      void *none[LVMTL_MAX_TEX] = { 0 };
      pctx->bind_sampler_states(pctx, PIPE_SHADER_VERTEX, 0, LVMTL_MAX_TEX, none);
      pctx->bind_sampler_states(pctx, PIPE_SHADER_FRAGMENT, 0, LVMTL_MAX_TEX, none);
      pctx->bind_sampler_states(pctx, PIPE_SHADER_COMPUTE, 0, LVMTL_MAX_TEX, none);
      pctx->delete_sampler_state(pctx, state);
   }
   else if (kind == 1) {
      lv5_forget(pctx, state);
      pctx->bind_blend_state(pctx, no_blend);
      pctx->delete_blend_state(pctx, state);
   } else if (kind == 3) {
      struct lv_velems *ve = state;
      lv5_forget(pctx, ve->cso);
      pctx->bind_vertex_elements_state(pctx, velems);
      pctx->delete_vertex_elements_state(pctx, ve->cso);
      free(ve);
   }
   else {
      lv5_forget(pctx, state);
      pctx->bind_depth_stencil_alpha_state(pctx, no_zsa);
      pctx->delete_depth_stencil_alpha_state(pctx, state);
   }
   UNLOCK;
}

extern void fd_lv_map(struct pipe_resource *prsc);    /* (userland/mesa/freedreno-lvzero.patch) */

LVMTL_EXPORT lvmtl_res *
lvmtl_buffer_create(size_t size, void **map)
{
   struct pipe_resource t = { 0 };
   t.target = PIPE_BUFFER;
   t.format = PIPE_FORMAT_R8_UNORM;
   t.width0 = size ? size : 4;
   t.height0 = t.depth0 = t.array_size = 1;
   t.bind = PIPE_BIND_SHADER_BUFFER | PIPE_BIND_VERTEX_BUFFER | PIPE_BIND_INDEX_BUFFER | PIPE_BIND_CONSTANT_BUFFER;
   t.usage = PIPE_USAGE_DEFAULT;
   t.flags = PIPE_RESOURCE_FLAG_MAP_PERSISTENT | PIPE_RESOURCE_FLAG_MAP_COHERENT;
   lvmtl_res *r = calloc(1, sizeof(*r));
   /* (what the kernel takes its time for, before the lock: CoreAnimation draws a frame and the cards of apps on two threads) */
   r->pr = screen->resource_create(screen, &t);
   if (r->pr)
      fd_lv_map(r->pr);
   LOCK;
   if (r->pr)
      *map = pipe_buffer_map(pctx, r->pr, PIPE_MAP_READ | PIPE_MAP_WRITE | PIPE_MAP_PERSISTENT | PIPE_MAP_COHERENT |
                                       PIPE_MAP_UNSYNCHRONIZED, &r->xfer);
   UNLOCK;
   if (!r->pr || !*map) {
      lvmtl_res_destroy(r);
      return NULL;
   }
   r->cpu = *map;
   return r;
}

static const enum pipe_texture_target targets[] = { PIPE_TEXTURE_1D, PIPE_TEXTURE_1D_ARRAY, PIPE_TEXTURE_2D,
                                                    PIPE_TEXTURE_2D_ARRAY, PIPE_TEXTURE_2D, PIPE_TEXTURE_CUBE,
                                                    PIPE_TEXTURE_CUBE_ARRAY, PIPE_TEXTURE_3D };

LVMTL_EXPORT lvmtl_res *
lvmtl_texture_create(unsigned format, unsigned type, unsigned w, unsigned h, unsigned depth, unsigned layers,
                     unsigned levels, unsigned usage)
{
   struct pipe_resource t = { 0 };
   t.format = format == 253 ? PIPE_FORMAT_Z24_UNORM_S8_UINT : mtl_format(format);
   if (t.format == PIPE_FORMAT_NONE || type > 7)
      return NULL;
   t.target = targets[type];
   t.width0 = w;
   t.height0 = h ? h : 1;
   t.depth0 = depth ? depth : 1;
   t.array_size = (layers ? layers : 1) * (type == 5 || type == 6 ? 6 : 1);
   t.last_level = levels ? levels - 1 : 0;
   t.bind = PIPE_BIND_SAMPLER_VIEW;
   if (usage & 2)   /* MTLTextureUsageShaderWrite: an image for kernels */
      t.bind |= PIPE_BIND_SHADER_IMAGE;
   if (usage & 4)   /* MTLTextureUsageRenderTarget */
      t.bind |= util_format_is_depth_or_stencil(t.format) ? PIPE_BIND_DEPTH_STENCIL : PIPE_BIND_RENDER_TARGET;
   /* a picture that is only sampled, as OpenGL's: compressed (the driver does that to possible targets only; its uploads go
    * through a staging texture, and one filled again and again goes linear). A wallpaper's layer is 6 MB a frame. */
   if (usage == 1 && type == 2 && levels <= 1 && layers <= 1 && w >= 128 && h >= 128 && (format == 70 || format == 71 || format == 80 || format == 81))
      t.bind |= PIPE_BIND_RENDER_TARGET;
   t.usage = PIPE_USAGE_DEFAULT;
   lvmtl_res *r = calloc(1, sizeof(*r));
   /* (without the lock: a screen's functions may be called from any thread, and new memory takes milliseconds)
    * What a format cannot be is left out: ANGLE asks for ASTC textures as targets, too. */
   if (!screen->is_format_supported(screen, t.format, t.target, 0, 0, t.bind))
      t.bind &= ~(PIPE_BIND_RENDER_TARGET | PIPE_BIND_DEPTH_STENCIL | PIPE_BIND_SHADER_IMAGE);
   const bool ok = screen->is_format_supported(screen, t.format, t.target, 0, 0, t.bind);
   if (usage & 16)  /* MTLTextureUsagePixelFormatView: not compressed, the other format would not be */
      t.bind |= PIPE_BIND_CONST_BW;
   if (ok)
      r->pr = screen->resource_create(screen, &t);
   if (!r->pr) {
      free(r);
      return NULL;
   }
   r->stencil8 = format == 253;
   r->pvrtc = format < 160 || format > 167 ? 0 : (format - 160) & 2 ? 4 : 2;
   r->pvrtc_rgb = format < 164;
   r->a1_low = format == 41;
   r->stamp = calloc(1, sizeof(*r->stamp));
   if (r->stamp) {
      LOCK;
      r->stamp->ref = 1;
      tex_written(r);
      UNLOCK;
   }
   return r;
}

extern bool fd_lv_zero(struct pipe_resource *prsc);   /* (userland/mesa/freedreno-lvzero.patch) */

/* (locked) */
static void
texture_zeros(struct pipe_resource *pr)
{
   if (fd_lv_zero(pr))
      return;
   const unsigned row = util_format_get_stride(pr->format, pr->width0);
   const size_t image = (size_t)row * util_format_get_nblocksy(pr->format, pr->height0);
   void *none = calloc(1, image);
   for (unsigned i = 0; none && i < (pr->target == PIPE_TEXTURE_3D ? pr->depth0 : pr->array_size); i++) {
      struct pipe_box box;
      u_box_3d(0, 0, i, pr->width0, pr->height0, 1, &box);
      pctx->texture_subdata(pctx, pr, 0, PIPE_MAP_WRITE, &box, none, row, image);
   }
   free(none);
}

/* (locked) before anything but a pass on it or a write of the whole of it */
static inline void
zeros_now(lvmtl_res *r)
{
   if (r && r->stamp && r->stamp->zero) {
      r->stamp->zero = false;
      texture_zeros(r->pr);
   }
}

/* (locked) before a write of w x h at x, y */
static inline void
zeros_under(lvmtl_res *r, unsigned x, unsigned y, unsigned w, unsigned h)
{
   if (r->stamp && r->stamp->zero && x == 0 && y == 0 && w >= r->pr->width0 && h >= r->pr->height0)
      r->stamp->zero = false;
   zeros_now(r);
}

static void mem_order(lvmtl_res *const *r, unsigned n);
static void mem_written(const lvmtl_res *r);
/* a copy from src into dst, outside of passes (locked) */
static void
mem_copy(lvmtl_res *dst, lvmtl_res *src)
{
   lvmtl_res *const r[2] = { dst, src };
   if ((dst && dst->mem) || (src && src->mem))
      mem_order(r, 2);
   mem_written(dst);
}

/*
 * A texture just made: all of it zeros, as iOS' are. A target's are written at its first use: that is a pass nearly always, which
 * clears it itself (CoreAnimation's animations make new ones in every frame, and the processor took 2-3 ms for their zeros).
 */
LVMTL_EXPORT void
lvmtl_texture_zero(lvmtl_res *tex)
{
   const struct pipe_resource *pr = tex->pr;
   LOCK;
   tex_written(tex);
   if (tex->stamp && pr->target == PIPE_TEXTURE_2D && pr->last_level == 0 && pr->array_size == 1 && (pr->bind & PIPE_BIND_RENDER_TARGET) &&
       !util_format_is_depth_or_stencil(pr->format) && !util_format_is_compressed(pr->format))
      tex->stamp->zero = true;
   else
      texture_zeros(tex->pr);
   UNLOCK;
}

static struct lv_mem *surface_mems;

static bool
mem_conflict(const lvmtl_res *r)
{
   if (!r || !r->mem)
      return false;
   for (unsigned i = 0; i < r->mem->n; i++) {
      if (r->mem->w[i].who != r && r->mem->w[i].off < r->end && r->off < r->mem->w[i].end)
         return true;
   }
   return r->mem->n == ARRAY_SIZE(r->mem->w);
}

/* the resources of one memory that a draw or a dispatch uses: submit first when one was written through another view. (Textures just made:
 * their zeros, too.) */
static void
mem_order(lvmtl_res *const *r, unsigned n)
{
   struct lv_mem *all[8];
   unsigned na = 0;
   bool flush = false;
   for (unsigned i = 0; i < n; i++) {
      zeros_now(r[i]);
      flush |= mem_conflict(r[i]);
      if (r[i] && r[i]->mem) {
         unsigned k = 0;
         while (k < na && all[k] != r[i]->mem)
            k++;
         if (k == na && na < ARRAY_SIZE(all))
            all[na++] = r[i]->mem;
      }
   }
   if (!flush)
      return;
   pctx->flush(pctx, NULL, 0);
   for (unsigned k = 0; k < na; k++)
      all[k]->n = 0;
}

static void
mem_written(const lvmtl_res *r)
{
   if (!r || !r->mem)
      return;
   struct lv_mem *m = r->mem;
   for (unsigned i = 0; i < m->n; i++) {
      if (m->w[i].who == r)
         return;
   }
   if (m->n < ARRAY_SIZE(m->w)) {
      m->w[m->n].off = r->off;
      m->w[m->n].end = r->end;
      m->w[m->n++].who = r;
   }
}

static void
mem_release(lvmtl_res *r)
{
   struct lv_mem *m = r->mem;
   if (!m)
      return;
   for (unsigned i = 0; i < m->n; i++) {
      if (m->w[i].who == r)
         m->w[i].who = NULL;           /* (still a write, of nobody who could be asked again) */
   }
   if (--m->ref == 0) {
      for (struct lv_mem **p = &surface_mems; *p; p = &(*p)->next) {
         if (*p == m) {
            *p = m->next;
            break;
         }
      }
      free(m);
   }
}

/* (locked) the planes of one surface are seen through several views too: R8, RG8 and R16Uint of the same bytes */
static void
mem_of_surface(lvmtl_res *r, uint32_t surface, uint32_t off, uint32_t end)
{
   struct lv_mem *m = surface_mems;
   while (m && m->surface != surface)
      m = m->next;
   if (!m) {
      m = calloc(1, sizeof(*m));
      if (!m)
         return;
      m->surface = surface;
      m->next = surface_mems;
      surface_mems = m;
   }
   m->ref++;
   r->mem = m;
   r->off = off;
   r->end = end;
}

/*
 * lavender: a linear texture in a buffer's own memory, from offset with rows of row_bytes
 * (-[MTLBuffer newTextureWithDescriptor:offset:bytesPerRow:]). Views of one buffer share the bytes, as Metal has it:
 * Apple's HDR fusion writes a pyramid level as R16Float and reads it as R8 or RG8 (the order: mem_order).
 * NULL: not a buffer big enough to have a buffer object of its own (small ones are sub-allocated), or rows the GPU
 * cannot take.
 */
LVMTL_EXPORT lvmtl_res *
lvmtl_texture_buffer(lvmtl_res *buf, unsigned format, unsigned w, unsigned h, size_t offset, size_t row_bytes)
{
   if (!buf || !buf->pr || buf->pr->target != PIPE_BUFFER || buf->pr->width0 < (1u << 20) || !h)
      return NULL;
   /*
    * Apple's noise reduction puts the levels of its pyramids at multiples of 32. The Adreno 512 writes a linear
    * texture there, but samples it from the multiple of 64 below (each row began with the end of the row before: the
    * fused photo had coloured stripes and every edge twice). Such a texture begins 32 bytes later: the rows are
    * multiples of 64, so textures that did not overlap still do not, and all the views of a level move together.
    */
   if ((offset & 31) == 0)
      offset = align(offset, 64);
   if ((row_bytes & 63) != 0 || (offset & 63) != 0 || (uint64_t)offset + (uint64_t)row_bytes * h > buf->pr->width0)
      return NULL;
   struct pipe_resource t = { 0 };
   t.target = PIPE_TEXTURE_2D;
   t.format = mtl_format(format);
   if (t.format == PIPE_FORMAT_NONE || util_format_is_compressed(t.format) || util_format_is_depth_or_stencil(t.format) ||
       row_bytes < (size_t)util_format_get_blocksize(t.format) * w)
      return NULL;
   t.width0 = w;
   t.height0 = h;
   t.depth0 = t.array_size = 1;
   t.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_SHADER_IMAGE;
   lvmtl_res *r = calloc(1, sizeof(*r));
   struct winsys_handle hd = { .type = WINSYS_HANDLE_TYPE_KMS };
   LOCK;
   if (screen->is_format_supported(screen, t.format, t.target, 0, 0, t.bind | PIPE_BIND_RENDER_TARGET))
      t.bind |= PIPE_BIND_RENDER_TARGET;
   if (r && screen->is_format_supported(screen, t.format, t.target, 0, 0, t.bind) &&
       screen->resource_get_handle(screen, pctx, buf->pr, &hd, 0)) {
      hd.stride = row_bytes;
      hd.offset = offset;
      hd.modifier = 0;                 /* linear */
      r->pr = screen->resource_from_handle(screen, &t, &hd, 0);
      if (r->pr && !buf->mem && (buf->mem = calloc(1, sizeof(*buf->mem)))) {
         buf->mem->ref = 1;
         buf->end = buf->pr->width0;
      }
      if (r->pr && buf->mem) {
         r->mem = buf->mem;
         r->mem->ref++;
         r->off = offset;
         r->end = offset + row_bytes * h;
      }
   }
   UNLOCK;
   if (!r || !r->pr) {
      static int told;
      if (told++ < 8)
         fprintf(stderr, "lvmtl: no texture %ux%u fmt %u in a buffer of %u bytes (offset %zu, rows of %zu, handle %u, bind %x)\n",
                 w, h, format, buf->pr->width0, offset, row_bytes, hd.handle, t.bind);
      free(r);
      return NULL;
   }
   return r;
}

/*
 * lavender: one plane of a two-plane 8-bit 4:2:0 IOSurface ('420f', '420v') as a texture in the surface's own memory:
 * luma R8, chroma pairs RG8, from offset (bytes from the surface's base) with rows of row_bytes. Without it every such
 * plane a Metal client used (the camera's video stabilisation in mediaserverd) was copied in by the CPU before and out
 * after each command buffer: mediaserverd at 130-280 % CPU after a photo, and the capture graph's stop timed out
 * (mediaserverd SIGTRAP in -[BWGraph stop:]). NULL: not such a plane, or rows the GPU cannot take (the caller copies).
 */
LVMTL_EXPORT lvmtl_res *
lvmtl_texture_iosurface_plane(uint32_t surface_id, unsigned format, unsigned w, unsigned h, uint32_t offset, uint32_t row_bytes)
{
   struct redwood_drm_surface s = { .surface = surface_id };
   if (query_fd < 0 || redwood_drm_surface(query_fd, &s) != 0 || s.planes != 2)
      return NULL;
   if (s.pixel_format != 0x34323066 /* '420f' */ && s.pixel_format != 0x34323076 /* '420v' */)
      return NULL;
   if ((row_bytes & 63) != 0 || (offset & 63) != 0 || (uint64_t)s.offset + offset + (uint64_t)row_bytes * h > s.size)
      return NULL;
   struct pipe_resource t = { 0 };
   t.target = PIPE_TEXTURE_2D;
   t.format = mtl_format(format);
   if (t.format != PIPE_FORMAT_R8_UNORM && t.format != PIPE_FORMAT_R8G8_UNORM && t.format != PIPE_FORMAT_R16_UINT)
      return NULL;
   t.width0 = w;
   t.height0 = h;
   t.depth0 = t.array_size = 1;
   t.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_RENDER_TARGET | PIPE_BIND_SHADER_IMAGE;
   struct winsys_handle hd = { .type = WINSYS_HANDLE_TYPE_FD };
   hd.handle = surface_id;
   hd.stride = row_bytes;
   hd.offset = s.offset + offset;
   hd.size = s.size;
   lvmtl_res *r = calloc(1, sizeof(*r));
   LOCK;
   r->pr = screen->resource_from_handle(screen, &t, &hd, 0);
   if (r->pr)
      mem_of_surface(r, surface_id, offset, offset + row_bytes * h);
   r->imported = true;
   UNLOCK;
   if (!r->pr) {
      free(r);
      return NULL;
   }
   return r;
}

LVMTL_EXPORT uint32_t
lvmtl_surface_promise(uint32_t surface, uint32_t number, uint32_t shown)
{
   struct {
      uint32_t surface, number, shown, pad;
   } r = { surface, number, shown, 0 };         /* (the kernel's struct redwood_promise, its call 0x7d) */
   if (query_fd < 0 || drmCommandWriteRead(query_fd, 0x7d - DRM_COMMAND_BASE, &r, sizeof(r)) != 0)
      return 0;
   return surface ? r.number : 1;
}

LVMTL_EXPORT lvmtl_res *
lvmtl_texture_iosurface(uint32_t surface_id, unsigned format, unsigned width, unsigned height)
{
   struct redwood_drm_surface s = { .surface = surface_id };
   if (query_fd < 0 || redwood_drm_surface(query_fd, &s) != 0 || s.planes > 1)
      return NULL;
   struct pipe_resource t = { 0 };
   t.target = PIPE_TEXTURE_2D;
   t.format = mtl_format(format);
   /* a texture may be smaller than its surface (the depth solver keeps one surface for all the levels of its pyramid) */
   t.width0 = width && width < s.width ? width : s.width;
   t.height0 = height && height < s.height ? height : s.height;
   t.depth0 = t.array_size = 1;
   t.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_RENDER_TARGET | PIPE_BIND_SHADER_IMAGE;
   struct winsys_handle h = { .type = WINSYS_HANDLE_TYPE_FD };
   h.handle = surface_id;
   h.stride = s.row_bytes;
   h.offset = s.offset;
   h.size = s.size;
   lvmtl_res *r = calloc(1, sizeof(*r));
   LOCK;
   r->pr = t.format != PIPE_FORMAT_NONE ? screen->resource_from_handle(screen, &t, &h, 0) : NULL;
   r->imported = true;
   if (r->pr)
      mem_of_surface(r, surface_id, 0, s.size);         /* (a program may have several textures on one surface: WebKit's canvas) */
   UNLOCK;
   if (!r->pr) {
      fprintf(stderr, "lvmtl: surface %u (%ux%u fmt %x rb %u) as %u: no\n", surface_id, s.width, s.height,
              s.pixel_format, s.row_bytes, format);
      free(r);
      return NULL;
   }
   return r;
}

/* (locked) the levels after the first hold something: they are sampled from now on */
static void
levels_filled(lvmtl_res *tex)
{
   if (!tex->mips) {
      tex->mips = true;
      pipe_sampler_view_reference(&tex->view, NULL);
   }
}

/* (locked) bytes into a level and slice, clipped to it */
/* one row of A1BGR5 pixels: the alpha bit from the lowest place to the highest (in), and back (out) */
static void
a1_turn(uint16_t *to, const uint8_t *from, unsigned n, bool in)
{
   for (unsigned i = 0; i < n; i++) {
      uint16_t v;
      memcpy(&v, from + i * 2, 2);
      to[i] = in ? v >> 1 | v << 15 : v << 1 | v >> 15;
   }
}

static void
texture_fill(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned z, unsigned w, unsigned h,
             unsigned d, const void *data, size_t row_bytes, size_t image_bytes)
{
   struct pipe_box box;
   level += tex->level;
   slice += tex->slice;
   if (tex->stencil8 || level > tex->pr->last_level)
      return;
   const unsigned lw = u_minify(tex->pr->width0, level), lh = u_minify(tex->pr->height0, level);
   if (x >= lw || y >= lh)
      return;
   uint32_t *plain = NULL;
   if (tex->pvrtc) {                   /* (Metal takes whole levels only) */
      if (x || y || w < lw || h < lh || d > 1)
         return;
      const size_t size = (size_t)MAX2(lw, tex->pvrtc == 2 ? 16 : 8) * MAX2(lh, 8) * tex->pvrtc / 8;
      data = plain = pvr_decode(data, size, lw, lh, tex->pvrtc == 2);
      if (!plain)
         return;
      for (size_t i = 0; tex->pvrtc_rgb && i < (size_t)lw * lh; i++)
         plain[i] |= 0xff000000u;
      row_bytes = (size_t)lw * 4;
      image_bytes = row_bytes * lh;
   }
   w = MIN2(w, lw - x);
   h = MIN2(h, lh - y);
   if (tex->a1_low) {
      const unsigned n = tex->pr->target == PIPE_TEXTURE_3D ? d : 1;
      plain = malloc((size_t)w * h * n * 2);
      if (!plain)
         return;
      for (size_t i = 0; i < (size_t)h * n; i++)
         a1_turn((uint16_t *)plain + i * w, (const uint8_t *)data + i / h * image_bytes + i % h * row_bytes, w, true);
      data = plain;
      row_bytes = (size_t)w * 2;
      image_bytes = row_bytes * h;
   }
   if (tex->pr->target == PIPE_TEXTURE_3D) {
      const unsigned ld = u_minify(tex->pr->depth0, level);
      if (z >= ld)
         goto out;
      u_box_3d(x, y, z, w, h, MIN2(d, ld - z), &box);
   } else {
      if (slice >= tex->pr->array_size)
         goto out;
      u_box_3d(x, y, slice, w, h, 1, &box);
   }
   if (level)
      levels_filled(tex);
   zeros_under(tex, x, y, w, h);
   tex_written(tex);
   mem_copy(tex, NULL);
   if (tex->imported) {                /* (in place, through the cache: out of it for the GPU) */
      struct pipe_transfer *xfer = NULL;
      uint8_t *to = pctx->texture_map(pctx, tex->pr, level, PIPE_MAP_WRITE, &box, &xfer);
      if (!to)
         goto out;
      const struct util_format_description *fd = util_format_description(tex->pr->format);
      const unsigned rows = DIV_ROUND_UP(h, fd->block.height);
      const size_t len = DIV_ROUND_UP(w, fd->block.width) * (size_t)(fd->block.bits / 8);
      for (unsigned r = 0; r < rows; r++)
         memcpy(to + (size_t)r * xfer->stride, (const uint8_t *)data + r * row_bytes, len);
      if (rows)
         lv_dcache_flush(to, (size_t)(rows - 1) * xfer->stride + len);
      pctx->texture_unmap(pctx, xfer);
      goto out;
   }
   pctx->texture_subdata(pctx, tex->pr, level, PIPE_MAP_WRITE, &box, data, row_bytes, image_bytes);
out:
   free(plain);
}

LVMTL_EXPORT void
lvmtl_texture_upload(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned z, unsigned w,
                     unsigned h, unsigned d, const void *data, size_t row_bytes, size_t image_bytes)
{
   LOCK;
   texture_fill(tex, level, slice, x, y, z, w, h, d, data, row_bytes, image_bytes);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_from_buffer(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned z, unsigned w,
                          unsigned h, unsigned d, lvmtl_res *buf, size_t offset, size_t row_bytes, size_t image_bytes)
{
   if (!tex || !buf || !buf->cpu || offset >= buf->pr->width0)
      return;
   LOCK;
   if (buf->gpu_w && !buf->shadow) {   /* what the GPU wrote there has to be there first */
      struct pipe_fence_handle *f = NULL;
      pctx->flush(pctx, &f, 0);
      if (f) {
         screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
         screen->fence_reference(screen, &f, NULL);
      }
   }
   const struct util_format_description *fd = util_format_description(tex->pr->format);
   const size_t rows = (h + fd->block.height - 1) / fd->block.height;
   const size_t last = (w + fd->block.width - 1) / fd->block.width * (fd->block.bits / 8);
   const size_t left = buf->pr->width0 - offset;
   if (tex->pvrtc ? left >= (size_t)MAX2(w, tex->pvrtc == 2 ? 16 : 8) * MAX2(h, 8) * tex->pvrtc / 8 : rows && offset + (d ? d - 1 : 0) * image_bytes + (rows - 1) * row_bytes + last <= buf->pr->width0)
      texture_fill(tex, level, slice, x, y, z, w, h, d, (buf->shadow ? buf->shadow : buf->cpu) + offset, row_bytes, image_bytes);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_mips(lvmtl_res *tex)
{
   if (!tex || !tex->pr->last_level || util_format_is_depth_or_stencil(tex->pr->format))
      return;
   LOCK;
   levels_filled(tex);
   tex_written(tex);
   const unsigned layers = tex->pr->target == PIPE_TEXTURE_3D ? 1 : tex->pr->array_size;
   for (unsigned i = 0; i < layers; i++) {
      if (!util_gen_mipmap(pctx, tex->pr, tex->pr->format, 0, tex->pr->last_level, i,
                           tex->pr->target == PIPE_TEXTURE_3D ? tex->pr->depth0 - 1 : i, PIPE_TEX_FILTER_LINEAR)) {
         static int told;
         if (told++ < 4)
            fprintf(stderr, "lvmtl: no mip levels made for a %s texture\n", util_format_short_name(tex->pr->format));
         break;
      }
   }
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_swizzle(lvmtl_res *tex, const uint8_t s[4])
{
   static const uint8_t to[6] = { PIPE_SWIZZLE_0, PIPE_SWIZZLE_1, PIPE_SWIZZLE_X, PIPE_SWIZZLE_Y, PIPE_SWIZZLE_Z, PIPE_SWIZZLE_W };
   if (!tex)
      return;
   LOCK;
   uint8_t was[4], now[4];
   memcpy(was, tex->swz, 4);
   for (int i = 0; i < 4; i++) {
      const uint8_t c = to[s[i] < 6 ? s[i] : 0];
      now[i] = 1 + (c <= PIPE_SWIZZLE_W && was[c] ? was[c] - 1 : c);
   }
   memcpy(tex->swz, now, 4);
   pipe_sampler_view_reference(&tex->view, NULL);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_download(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned w, unsigned h,
                       void *data, size_t row_bytes)
{
   struct pipe_box box;
   struct pipe_transfer *xfer = NULL;
   level += tex->level;
   slice += tex->slice;
   if (level > tex->pr->last_level || tex->pvrtc)
      return;
   u_box_3d(x, y, slice, w, h, 1, &box);
   LOCK;
   zeros_now(tex);
   mem_copy(NULL, tex);
   const uint8_t *src = pctx->texture_map(pctx, tex->pr, level, PIPE_MAP_READ, &box, &xfer);
   if (src) {
      const struct util_format_description *fd = util_format_description(tex->pr->format);
      unsigned bw = fd->block.width, bh = fd->block.height, bb = fd->block.bits / 8;
      unsigned rows = (h + bh - 1) / bh, len = (w + bw - 1) / bw * bb;
      /*
       * A surface's own memory (linear: read in place) is cached here, and what the cache held of it from before the GPU drew was
       * read in place of the picture, 64 bytes here and there: WebGL's readPixels. The kernel empties the cache only at a lock.
       */
      if (rows && tex->imported)
         lv_dcache_flush((void *)src, (size_t)(rows - 1) * xfer->stride + len);
      for (unsigned r = 0; r < rows; r++) {
         if (tex->a1_low)
            a1_turn((uint16_t *)((uint8_t *)data + r * row_bytes), src + r * xfer->stride, MIN2(len, row_bytes) / 2, false);
         else
            memcpy((uint8_t *)data + r * row_bytes, src + r * xfer->stride, MIN2(len, row_bytes));
      }
      pctx->texture_unmap(pctx, xfer);
   }
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_aspect(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned w, unsigned h, void *data,
                     size_t row_bytes, unsigned what, bool write)
{
   struct pipe_box box;
   struct pipe_transfer *xfer = NULL;
   const enum pipe_format f = tex->pr->format;
   level += tex->level;
   slice += tex->slice;
   if (level > tex->pr->last_level || slice >= tex->pr->array_size || !util_format_is_depth_and_stencil(f))
      return;
   const unsigned lw = u_minify(tex->pr->width0, level), lh = u_minify(tex->pr->height0, level);
   if (x >= lw || y >= lh)
      return;
   w = MIN2(w, lw - x);
   h = MIN2(h, lh - y);
   u_box_3d(x, y, slice, w, h, 1, &box);
   LOCK;
   if (write) {
      if (level)
         levels_filled(tex);
      tex_written(tex);
   }
   uint8_t *px = pctx->texture_map(pctx, tex->pr, level, write ? PIPE_MAP_READ | PIPE_MAP_WRITE : PIPE_MAP_READ, &box, &xfer);
   for (unsigned r = 0; px && r < h; r++, px += xfer->stride) {
      uint8_t *mine = (uint8_t *)data + r * row_bytes;
      if (what == 2 && write)
         util_format_pack_s_8uint(f, px, mine, w);
      else if (what == 2)
         util_format_unpack_s_8uint(f, mine, px, w);
      else if (write)
         util_format_pack_z_float(f, px, (const float *)mine, w);
      else
         util_format_unpack_z_float(f, (float *)mine, px, w);
   }
   if (px)
      pctx->texture_unmap(pctx, xfer);
   UNLOCK;
}

/* what a copy asks for: all the format has and no more, or freedreno draws the copy (fd5_blitter.c, can_do_blit) */
static unsigned
copy_mask(enum pipe_format f)
{
   return util_format_get_mask(f);
}

extern struct pipe_resource *fd_lv_blocks(struct pipe_resource *prsc, unsigned level, unsigned layer);   /* (lavender-mesa/freedreno-lvblocks.patch) */

/*
 * (locked) blocks of a compressed texture into another: whole ones, the last of a row or column of a level may stand over its edge.
 * The memory of both is seen as whole numbers for that, by resources the driver does not know to be the same: submitted before, for
 * what came earlier, and after.
 */
static void
copy_blocks(lvmtl_res *dst, unsigned dl, unsigned ds, unsigned dx, unsigned dy, lvmtl_res *src, unsigned sl, unsigned ss, unsigned sx,
            unsigned sy, unsigned w, unsigned h)
{
   const struct util_format_block *d = &util_format_description(dst->pr->format)->block, *s = &util_format_description(src->pr->format)->block;
   if (d->bits != s->bits || d->width != s->width || d->height != s->height)
      return;
   struct pipe_resource *to = fd_lv_blocks(dst->pr, dl, ds), *from = fd_lv_blocks(src->pr, sl, ss);
   if (to && from) {
      struct pipe_blit_info b;
      memset(&b, 0, sizeof(b));
      w = DIV_ROUND_UP(w, d->width), h = DIV_ROUND_UP(h, d->height);
      b.dst.resource = to, b.src.resource = from;
      b.dst.format = b.src.format = to->format;
      u_box_3d(dx / d->width, dy / d->height, 0, w, h, 1, &b.dst.box);
      u_box_3d(sx / d->width, sy / d->height, 0, w, h, 1, &b.src.box);
      b.mask = PIPE_MASK_RGBA;
      b.filter = PIPE_TEX_FILTER_NEAREST;
      pctx->flush(pctx, NULL, 0);
      pctx->blit(pctx, &b);
      pctx->flush(pctx, NULL, 0);
   }
   pipe_resource_reference(&to, NULL);
   pipe_resource_reference(&from, NULL);
}

/* (Metal copies the bits as they are, whatever the two formats make of them) */
static enum pipe_format
copy_as(const lvmtl_res *dst, const lvmtl_res *src)
{
   const enum pipe_format d = dst->pr->format, s = src->pr->format;
   return util_format_get_blocksize(d) == util_format_get_blocksize(s) && util_format_get_mask(d) == util_format_get_mask(s) ? s : d;
}

/* a region of src into dst (blit encoder copyFromTexture:...): w x h at (sx, sy) to (dx, dy), clipped to both */
LVMTL_EXPORT void
lvmtl_texture_copy_box(lvmtl_res *dst, unsigned dst_level, unsigned dst_slice, unsigned dx, unsigned dy, lvmtl_res *src,
                       unsigned src_level, unsigned src_slice, unsigned sx, unsigned sy, unsigned w, unsigned h)
{
   if (!dst || !src)
      return;
   dst_level += dst->level;
   dst_slice += dst->slice;
   src_level += src->level;
   src_slice += src->slice;
   unsigned dw = u_minify(dst->pr->width0, dst_level), dh = u_minify(dst->pr->height0, dst_level);
   unsigned sw = u_minify(src->pr->width0, src_level), sh = u_minify(src->pr->height0, src_level);
   if (dst_level > dst->pr->last_level || src_level > src->pr->last_level || dx >= dw || dy >= dh || sx >= sw || sy >= sh)
      return;
   w = MIN2(w, MIN2(dw - dx, sw - sx));
   h = MIN2(h, MIN2(dh - dy, sh - sy));
   struct pipe_blit_info b;
   memset(&b, 0, sizeof(b));
   b.dst.resource = dst->pr;
   b.dst.level = dst_level;
   b.dst.format = copy_as(dst, src);
   u_box_3d(dx, dy, dst_slice, w, h, 1, &b.dst.box);
   b.src.resource = src->pr;
   b.src.level = src_level;
   b.src.format = src->pr->format;
   u_box_3d(sx, sy, src_slice, w, h, 1, &b.src.box);
   b.mask = copy_mask(dst->pr->format);
   b.filter = PIPE_TEX_FILTER_NEAREST;
   LOCK;
   if (dst_level)
      levels_filled(dst);
   zeros_now(src);
   zeros_under(dst, dx, dy, w, h);
   tex_written(dst);
   mem_copy(dst, src);
   if (util_format_is_compressed(dst->pr->format) || util_format_is_compressed(src->pr->format))
      copy_blocks(dst, dst_level, dst_slice, dx, dy, src, src_level, src_slice, sx, sy, w, h);
   else
      pctx->blit(pctx, &b);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_texture_copy(lvmtl_res *dst, unsigned dst_level, unsigned dst_slice, lvmtl_res *src, unsigned src_level,
                   unsigned src_slice)
{
   if (!dst || !src)
      return;
   dst_level += dst->level;
   dst_slice += dst->slice;
   src_level += src->level;
   src_slice += src->slice;
   struct pipe_blit_info b;
   memset(&b, 0, sizeof(b));
   unsigned w = MIN2(u_minify(dst->pr->width0, dst_level), u_minify(src->pr->width0, src_level));
   unsigned h = MIN2(u_minify(dst->pr->height0, dst_level), u_minify(src->pr->height0, src_level));
   b.dst.resource = dst->pr;
   b.dst.level = dst_level;
   b.dst.format = copy_as(dst, src);
   u_box_3d(0, 0, dst_slice, w, h, 1, &b.dst.box);
   b.src.resource = src->pr;
   b.src.level = src_level;
   b.src.format = src->pr->format;
   u_box_3d(0, 0, src_slice, w, h, 1, &b.src.box);
   b.mask = copy_mask(dst->pr->format);
   b.filter = PIPE_TEX_FILTER_NEAREST;
   LOCK;
   if (dst_level)
      levels_filled(dst);
   zeros_now(src);
   zeros_under(dst, 0, 0, w, h);
   tex_written(dst);
   mem_copy(dst, src);
   if (util_format_is_compressed(dst->pr->format) || util_format_is_compressed(src->pr->format))
      copy_blocks(dst, dst_level, dst_slice, 0, 0, src, src_level, src_slice, 0, 0, w, h);
   else
      pctx->blit(pctx, &b);
   UNLOCK;
}

/*
 * What a texture made with a rotation (MTLTextureDescriptor.rotation, private: CoreAnimation's when the screen lies on its side, and
 * a CAMetalLayer's then) holds, onto the surface it stands for, which is upright: dst's box x, y, w, h of src turned by 90 degrees
 * `turn` times. A triangle over it all, its coordinates turned.
 */
LVMTL_EXPORT void
lvmtl_texture_turn(lvmtl_res *dst, lvmtl_res *src, unsigned turn, unsigned x, unsigned y, unsigned w, unsigned h)
{
   static void *vs[4], *fs, *samp, *blend, *depth;
   turn &= 3;
   if (!dst || !src || x >= dst->pr->width0 || y >= dst->pr->height0)
      return;
   LOCK;
   if (!vs[turn]) {
      const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_VERTEX);
      nir_builder b = nir_builder_init_simple_shader(MESA_SHADER_VERTEX, o, "lv turn");
      nir_def *id = nir_load_vertex_id_zero_base(&b), *zero = nir_imm_int(&b, 0), *one = nir_imm_float(&b, 1.0f);
      /* (0,0), (2,0), (0,2): from the upper left of dst */
      nir_def *u = nir_u2f32(&b, nir_ishl_imm(&b, nir_iand_imm(&b, id, 1), 1)), *v = nir_u2f32(&b, nir_iand_imm(&b, id, 2));
      nir_def *pos = nir_vec4(&b, nir_fadd_imm(&b, nir_fmul_imm(&b, u, 2.0), -1.0), nir_fsub(&b, one, nir_fmul_imm(&b, v, 2.0)),
                              nir_imm_float(&b, 0.0f), one);
      nir_def *const nu = nir_fsub(&b, one, u), *const nv = nir_fsub(&b, one, v);
      nir_def *at = turn == 0 ? nir_vec2(&b, u, v) : turn == 1 ? nir_vec2(&b, v, nu) : turn == 2 ? nir_vec2(&b, nu, nv) : nir_vec2(&b, nv, u);
      nir_store_output(&b, pos, zero, .base = 0, .write_mask = 15, .src_type = nir_type_float32,
                       .io_semantics = { .location = VARYING_SLOT_POS, .num_slots = 1 });
      nir_store_output(&b, at, zero, .base = 1, .write_mask = 3, .src_type = nir_type_float32,
                       .io_semantics = { .location = VARYING_SLOT_VAR0, .num_slots = 1 });
      b.shader->num_outputs = 2;
      vs[turn] = make_cso(0, b.shader, NULL);
   }
   if (!fs) {
      const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_FRAGMENT);
      nir_builder b = nir_builder_init_simple_shader(MESA_SHADER_FRAGMENT, o, "lv turn");
      nir_def *at = nir_load_interpolated_input(&b, 2, 32, nir_load_barycentric_pixel(&b, 32, .interp_mode = INTERP_MODE_SMOOTH),
                                                nir_imm_int(&b, 0), .base = 0, .dest_type = nir_type_float32,
                                                .io_semantics = { .location = VARYING_SLOT_VAR0, .num_slots = 1 });
      nir_tex_instr *tx = nir_tex_instr_create(b.shader, 1);
      tx->op = nir_texop_tex;
      tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
      tx->coord_components = 2;
      tx->dest_type = nir_type_float32;
      tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, at);
      nir_def_init(&tx->instr, &tx->def, 4, 32);
      nir_builder_instr_insert(&b, &tx->instr);
      nir_store_output(&b, &tx->def, nir_imm_int(&b, 0), .base = 0, .write_mask = 15, .src_type = nir_type_float32,
                       .io_semantics = { .location = FRAG_RESULT_DATA0, .num_slots = 1 });
      b.shader->num_inputs = b.shader->num_outputs = 1;
      b.shader->info.num_textures = 1;
      fs = make_cso(1, b.shader, NULL);
   }
   zeros_now(src);
   UNLOCK;
   if (!samp) {
      const struct lvmtl_sampler_desc sd = { .normalized = 1 };
      struct lvmtl_blend_desc bd = { .rt = { [0] = { .write_mask = 15 } } };
      const struct lvmtl_depth_desc dd = { .compare = 7 };
      blend = lvmtl_blend_create(&bd);
      depth = lvmtl_depth_create(&dd);
      samp = lvmtl_sampler_create(&sd);
   }
   if (!vs[turn] || !fs || !samp || !blend)
      return;
   w = MIN2(w, dst->pr->width0 - x);
   h = MIN2(h, dst->pr->height0 - y);
   struct lvmtl_pass p;
   memset(&p, 0, sizeof(p));
   p.color[0] = dst;
   p.width = dst->pr->width0;
   p.height = dst->pr->height0;
   p.load[0] = w < p.width || h < p.height;
   struct lvmtl_draw d;
   memset(&d, 0, sizeof(d));
   d.vs.shader = vs[turn];
   d.fs.shader = fs;
   d.fs.tex[0] = src;
   d.fs.samp[0] = samp;
   d.fs.ntex = d.fs.nsamp = 1;
   d.blend = blend;
   d.depth = depth;
   d.prim = 3;
   d.viewport[2] = p.width;
   d.viewport[3] = p.height;
   d.viewport[5] = 1;
   d.scissor[0] = x;
   d.scissor[1] = y;
   d.scissor[2] = w;
   d.scissor[3] = h;
   d.count = 3;
   d.instances = 1;
   lvmtl_pass_begin(&p);
   lvmtl_draw(&d);
   lvmtl_pass_end();
}

LVMTL_EXPORT void
lvmtl_res_destroy(lvmtl_res *r)
{
   if (!r)
      return;
   LOCK;
   if (r->xfer)
      pipe_buffer_unmap(pctx, r->xfer);
   free(r->shadow);
   pipe_sampler_view_reference(&r->view, NULL);
   pipe_resource_reference(&r->pr, NULL);
   mem_release(r);
   if (r->stamp && --r->stamp->ref == 0)
      free(r->stamp);
   UNLOCK;
   free(r);
}

/*
 * -[MTLTexture newTextureViewWithPixelFormat:textureType:levels:slices:] past the first level or slice: the same memory,
 * bound from there on (MPS makes its pyramids so: each level is drawn from the one before it). format: another one of as
 * many bytes a pixel, 0 the texture's own.
 */
LVMTL_EXPORT lvmtl_res *
lvmtl_texture_view(lvmtl_res *tex, unsigned level, unsigned levels, unsigned slice, unsigned slices, unsigned format)
{
   if (!tex || !levels || !slices || level + levels > tex->pr->last_level + 1u || slice + slices > tex->pr->array_size)
      return NULL;
   lvmtl_res *r = calloc(1, sizeof(*r));
   if (!r)
      return NULL;
   LOCK;
   pipe_resource_reference(&r->pr, tex->pr);
   r->stamp = tex->stamp;
   if (r->stamp)
      r->stamp->ref++;
   r->level = level;
   r->levels = levels;
   r->slice = slice;
   r->slices = slices;
   r->stencil8 = tex->stencil8;
   r->as = format && !r->stencil8 ? mtl_format(format) : PIPE_FORMAT_NONE;
   r->imported = tex->imported;
   r->pvrtc = tex->pvrtc;
   r->pvrtc_rgb = tex->pvrtc_rgb;
   r->a1_low = tex->a1_low;
   if (level && !tex->mips) {
      tex->mips = true;
      pipe_sampler_view_reference(&tex->view, NULL);
   }
   UNLOCK;
   return r;
}

static struct pipe_surface *
surface(lvmtl_res *r, unsigned level, unsigned slice)
{
   struct pipe_surface t = { 0 };
   t.format = r->as ? r->as : r->pr->format;
   t.u.tex.level = r->level + level;
   t.u.tex.first_layer = t.u.tex.last_layer = r->slice + slice;
   return pctx->create_surface(pctx, r->pr, &t);
}

static void
fb_release(void)
{
   for (int i = 0; i < PIPE_MAX_COLOR_BUFS; i++)
      pipe_surface_reference(&fb.cbufs[i], NULL);
   pipe_surface_reference(&fb.zsbuf, NULL);
   memset(&fb, 0, sizeof(fb));
}

static lvmtl_res *pass_color[LVMTL_MAX_COLOR];

static void shadow_drop(lvmtl_res *r);

LVMTL_EXPORT void
lvmtl_pass_begin(const struct lvmtl_pass *p)
{
   union pipe_color_union cc[LVMTL_MAX_COLOR];
   unsigned clear = 0;
   pthread_mutex_lock(&pass_lock);
   LOCK;
   for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
      lvmtl_res *const r = p->color[i];
      if (r && r->stamp && r->stamp->zero && p->width >= r->pr->width0 && p->height >= r->pr->height0) {
         r->stamp->zero = false;
         if (p->load[i] != 2) {
            clear |= PIPE_CLEAR_COLOR0 << i;
            memset(&cc[i], 0, sizeof(cc[i]));
         }
      }
   }
   mem_order(p->color, LVMTL_MAX_COLOR);
   for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
      pass_color[i] = p->color[i];
      mem_written(p->color[i]);
      tex_written(p->color[i]);
   }
   tex_written(p->depth);
   fb_release();
   fb.width = p->width;
   fb.height = p->height;
   fb.layers = 1;
   for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
      if (!p->color[i])
         continue;
      if (p->level[i])
         levels_filled(p->color[i]);
      fb.cbufs[i] = surface(p->color[i], p->level[i], p->slice[i]);
      fb.nr_cbufs = i + 1;
      if (p->load[i] == 2) {
         clear |= PIPE_CLEAR_COLOR0 << i;
         const enum pipe_format f = fb.cbufs[i]->format;
         for (unsigned k = 0; k < 4; k++) {
            const double v = p->clear[i][k];
            if (util_format_is_pure_uint(f))
               cc[i].ui[k] = v <= 0 ? 0 : v >= UINT32_MAX ? UINT32_MAX : (uint32_t)v;
            else if (util_format_is_pure_sint(f))
               cc[i].i[k] = v <= INT32_MIN ? INT32_MIN : v >= INT32_MAX ? INT32_MAX : (int32_t)v;
            else
               cc[i].f[k] = (float)v;
         }
      }
   }
   if (p->depth) {
      if (p->depth_level)
         levels_filled(p->depth);
      fb.zsbuf = surface(p->depth, p->depth_level, p->depth_slice);
      if (p->depth_load == 2)
         clear |= PIPE_CLEAR_DEPTH;
      if (p->stencil_load == 2 && util_format_has_stencil(util_format_description(p->depth->pr->format)))
         clear |= PIPE_CLEAR_STENCIL;
   }
   pctx->set_framebuffer_state(pctx, &fb);
   /* gallium clears all colour buffers with one colour: one call per distinct buffer */
   for (int i = 0; i < LVMTL_MAX_COLOR; i++)
      if (clear & (PIPE_CLEAR_COLOR0 << i))
         pctx->clear(pctx, (PIPE_CLEAR_COLOR0 << i) | (i == 0 ? (clear & PIPE_CLEAR_DEPTHSTENCIL) : 0), NULL, &cc[i],
                     p->clear_depth, p->clear_stencil);
   if ((clear & PIPE_CLEAR_DEPTHSTENCIL) && !(clear & PIPE_CLEAR_COLOR0))
      pctx->clear(pctx, clear & PIPE_CLEAR_DEPTHSTENCIL, NULL, &cc[0], p->clear_depth, p->clear_stencil);
   UNLOCK;
}

void fd5_lv_visible(struct pipe_context *pctx, struct pipe_resource *dst, unsigned offset, int what);
static lvmtl_res *visible;           /* the samples of what is drawn now are counted for ... */
static unsigned visible_at;

/* (locked) */
static void
count_samples(lvmtl_res *r, unsigned offset)
{
   if (r == visible && (!r || offset == visible_at))
      return;
   if (visible)
      fd5_lv_visible(pctx, visible->pr, visible_at, 2);
   visible = r;
   visible_at = offset;
   if (r)
      fd5_lv_visible(pctx, r->pr, offset, 1);
}

LVMTL_EXPORT void
lvmtl_visible_begin(lvmtl_res *r, const uint32_t *offsets, unsigned n)
{
   LOCK;
   mem_order(&r, 1);
   for (unsigned i = 0; i < n; i++) {
      if ((uint64_t)offsets[i] + 8 <= r->pr->width0)
         fd5_lv_visible(pctx, r->pr, offsets[i], 0);
   }
   r->gpu_w = r->news = true;
   shadow_drop(r);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_pass_end(void)
{
   LOCK;
   count_samples(NULL, 0);
   UNLOCK;
   pthread_mutex_unlock(&pass_lock);
}

static struct pipe_sampler_view *
view(lvmtl_res *r)
{
   if (!r->view) {
      struct pipe_sampler_view t;
      u_sampler_view_default_template(&t, r->pr, r->stencil8 ? PIPE_FORMAT_X24S8_UINT : r->as ? r->as : r->pr->format);
      if (r->levels) {
         t.u.tex.first_level = r->level;
         t.u.tex.last_level = r->level + r->levels - 1;
         t.u.tex.first_layer = r->slice;
         t.u.tex.last_layer = r->slice + r->slices - 1;
         if (r->slices == 1 && (t.target == PIPE_TEXTURE_2D_ARRAY || t.target == PIPE_TEXTURE_CUBE ||
                                t.target == PIPE_TEXTURE_CUBE_ARRAY))
            t.target = PIPE_TEXTURE_2D;
      } else if (!r->mips) {
         t.u.tex.last_level = 0;       /* (only level 0 is filled) */
      }
      if (r->swz[0]) {
         t.swizzle_r = r->swz[0] - 1;
         t.swizzle_g = r->swz[1] - 1;
         t.swizzle_b = r->swz[2] - 1;
         t.swizzle_a = r->swz[3] - 1;
      }
      r->view = pctx->create_sampler_view(pctx, r->pr, &t);
   }
   return r->view;
}

static void *
rasterizer(const struct lvmtl_draw *d)
{
   static struct {
      unsigned key;
      float bias, slope, clamp;
      void *cso;
   } rast[64];
   static unsigned next;
   const bool bias = d->bias != 0 || d->bias_slope != 0;
   const unsigned key = (d->cull % 3) | (d->front_ccw & 1) << 2 | (d->fill_lines & 1) << 3 | (d->scissor[2] ? 16 : 0) | (bias ? 32 : 0);
   unsigned at = 0;
   while (at < ARRAY_SIZE(rast) && rast[at].cso &&
          (rast[at].key != key || (bias && (rast[at].bias != d->bias || rast[at].slope != d->bias_slope ||
                                            rast[at].clamp != d->bias_clamp))))
      at++;
   if (at == ARRAY_SIZE(rast)) {       /* (an app that changes the bias all the time: the oldest one goes) */
      at = next++ % ARRAY_SIZE(rast);
      lv5_forget(pctx, rast[at].cso);
      pctx->bind_rasterizer_state(pctx, NULL);
      pctx->delete_rasterizer_state(pctx, rast[at].cso);
      rast[at].cso = NULL;
   }
   if (!rast[at].cso) {
      struct pipe_rasterizer_state r = { 0 };
      r.cull_face = d->cull == 1 ? PIPE_FACE_FRONT : d->cull == 2 ? PIPE_FACE_BACK : PIPE_FACE_NONE;
      r.front_ccw = d->front_ccw & 1;
      r.fill_front = r.fill_back = d->fill_lines ? PIPE_POLYGON_MODE_LINE : PIPE_POLYGON_MODE_FILL;
      r.scissor = d->scissor[2] != 0;
      r.half_pixel_center = 1;
      r.bottom_edge_rule = 0;
      r.clip_halfz = 1;
      r.depth_clip_near = r.depth_clip_far = 1;
      r.point_size_per_vertex = 1;
      r.point_quad_rasterization = 1;
      r.line_width = 1;
      r.point_size = 1;
      r.flatshade_first = 1;            /* Metal: the provoking vertex is the first */
      if (bias) {
         r.offset_tri = 1;
         r.offset_units = d->bias;
         r.offset_scale = d->bias_slope;
         r.offset_clamp = d->bias_clamp;
      }
      rast[at].key = key;
      rast[at].bias = d->bias;
      rast[at].slope = d->bias_slope;
      rast[at].clamp = d->bias_clamp;
      rast[at].cso = pctx->create_rasterizer_state(pctx, &r);
   }
   return rast[at].cso;
}

/*
 * The attachment a fragment function reads: a copy of colour buffer n as it is before this draw (the blit ends the
 * batch that draws to it; one draw of that kind per frame in SiriUICore's orb). Same format, so an sRGB target reads
 * back linear, as Metal's [[color(n)]] does. Only the draw's scissor rectangle `sc` (x, y, w, h; no width: all) is copied:
 * no other pixel is shaded.
 */
static lvmtl_res fb_copy[LVMTL_MAX_COLOR];

static lvmtl_res *
fb_copy_of(unsigned n, const int sc[4])
{
   struct pipe_surface *cb = n < fb.nr_cbufs ? fb.cbufs[n] : NULL;
   if (!cb)
      return NULL;
   lvmtl_res *c = &fb_copy[n];
   unsigned w = u_minify(cb->texture->width0, cb->u.tex.level), h = u_minify(cb->texture->height0, cb->u.tex.level);
   if (!c->pr || c->pr->format != cb->format || c->pr->width0 != w || c->pr->height0 != h) {
      pipe_sampler_view_reference(&c->view, NULL);
      pipe_resource_reference(&c->pr, NULL);
      struct pipe_resource t = { 0 };
      t.format = cb->format;
      t.target = PIPE_TEXTURE_2D;
      t.width0 = w;
      t.height0 = h;
      t.depth0 = t.array_size = 1;
      t.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_RENDER_TARGET;
      c->pr = screen->resource_create(screen, &t);
      if (!c->pr)
         return NULL;
   }
   struct pipe_blit_info b;
   memset(&b, 0, sizeof(b));
   b.dst.resource = c->pr;
   b.dst.format = c->pr->format;
   const unsigned x = sc[2] ? MIN2((unsigned)sc[0], w) : 0, y = sc[2] ? MIN2((unsigned)sc[1], h) : 0;
   w = sc[2] ? MIN2((unsigned)sc[2], w - x) : w;
   h = sc[2] ? MIN2((unsigned)sc[3], h - y) : h;
   if (!w || !h)
      return c;
   u_box_3d(x, y, 0, w, h, 1, &b.dst.box);
   b.src.resource = cb->texture;
   b.src.level = cb->u.tex.level;
   b.src.format = cb->format;
   u_box_3d(x, y, cb->u.tex.first_layer, w, h, 1, &b.src.box);
   b.mask = util_format_get_mask(cb->format);     /* (more than the format has: the 2D engine does not take it) */
   b.filter = PIPE_TEX_FILTER_NEAREST;
   pctx->blit(pctx, &b);
   return c;
}

/*
 * Reading the target itself in place of the copy: what was drawn is in memory after a texture barrier (which does not end
 * the batch when we draw straight to memory, freedreno-texbarrier.patch), and a draw whose triangles do not lie over
 * each other reads every pixel before it writes it. So for CoreAnimation's quads (a label's shadow over the wallpaper,
 * twenty a frame); meshes and views of a target get the copy. (A compressed target read by anything but a quad is made
 * linear for good, freedreno-a5xx-ubwcloop.patch.)
 */
static lvmtl_res *
fb_in_place(unsigned n, const struct lvmtl_draw *d)
{
   struct pipe_surface *cb = n < fb.nr_cbufs ? fb.cbufs[n] : NULL;
   lvmtl_res *r = pass_color[n];
   static int on = -1;
   if (on < 0) {
      const char *e = getenv("LVMTL_FB_COPY");
      on = !(e && atoi(e));
   }
   if (!on || !(fd_mesa_debug & LV_FD_DBG_SYSMEM) || !cb || !r || d->count != 6 || d->instances > 1 || cb->u.tex.level || cb->u.tex.first_layer || r->levels ||
       r->mips || r->swz[0] || r->stencil8 || cb->texture != r->pr || r->pr->target != PIPE_TEXTURE_2D ||
       r->pr->nr_samples > 1 || cb->format != (r->as ? r->as : r->pr->format))
      return NULL;
   return r;
}

/*
 * Out of memory the CPU does not cache (the GPU's: write-combined). A read there takes about 200 ns for its 64 bytes, and
 * as long again for the next one, unless the loads go up in order and are 8 bytes or wider: memcpy's do not.
 */
static inline void
copy_uncached(void *to, const void *from, size_t n)
{
   uint8_t *t = to;
   const uint8_t *f = from;
#ifdef __aarch64__
   for (; n >= 16; n -= 16, t += 16, f += 16)
      __asm__ volatile("ldr q0, [%1]\n str q0, [%0]" : : "r"(t), "r"(f) : "v0", "memory");
   if (n & 8) {
      uint64_t x;
      __asm__ volatile("ldr %0, [%1]" : "=r"(x) : "r"(f));
      memcpy(t, &x, 8);
      n -= 8, t += 8, f += 8;
   }
#endif
   memcpy(t, f, n);
}

/*
 * A buffer's bytes as they are at this place of the GPU's work, NULL: not known here.
 * Veldrid (osu!) never writes a uniform buffer itself: it copies each change there with a blit from a buffer of its own, in the
 * same command buffer. What such a copy brings is known, so a second set of the bytes is kept beside the buffer, as long
 * as copies are all that ever writes it. Without that every pixel loaded the parameters from memory.
 */
static const uint8_t *
buffer_bytes(const lvmtl_res *r)
{
   return !r || !r->cpu || r->mem ? NULL : r->shadow ? r->shadow : r->gpu_w ? NULL : r->cpu;
}

#define SHADOW_MOST 65536u

static void
shadow_drop(lvmtl_res *r)
{
   free(r->shadow);
   r->shadow = NULL;
}

/* the GPU will copy these bytes into dst (before gpu_w is set for it) */
static void
buffer_shadow(lvmtl_res *dst, size_t dst_off, const lvmtl_res *src, size_t src_off, size_t size)
{
   const uint8_t *from = buffer_bytes(src);
   const size_t all = dst->pr->width0;
   if (!from || dst->seen || dst->mem || !dst->cpu || all > SHADOW_MOST || dst_off + size > all || src_off + size > src->pr->width0) {
      shadow_drop(dst);
      return;
   }
   if (!dst->shadow) {
      if (dst->gpu_w || !(dst->shadow = malloc(all)))
         return;
      copy_uncached(dst->shadow, dst->cpu, all);
   }
   if (src == dst)
      memmove(dst->shadow + dst_off, from + src_off, size);
   else
      copy_uncached(dst->shadow + dst_off, from + src_off, size);
}

/* a shader wrote it */
static void
buffer_written(lvmtl_res *r)
{
   r->gpu_w = r->news = true;
   fd5_lv_buf_written = true;
   shadow_drop(r);
}

LVMTL_EXPORT bool
lvmtl_buffer_news(lvmtl_res *r)
{
   if (!r)
      return false;
   LOCK;
   const bool news = r->news;
   r->news = false;
   UNLOCK;
   return news;
}

/* the program asked for the buffer's address: from now on it may write there, unseen */
LVMTL_EXPORT void
lvmtl_buffer_seen(lvmtl_res *r)
{
   if (!r)
      return;
   LOCK;
   r->seen = true;
   shadow_drop(r);
   UNLOCK;
}

/* the first bytes of each parameter buffer, for the constants behind the pointers; false: one of them is not to be had here */
static bool
params_copy(const struct lv_params *k, const struct lvmtl_stage *s, lvmtl_res *const *ssbo, unsigned nssbo, uint8_t *to)
{
   for (unsigned p = 0; p < 16; p++) {
      if (!(k->params & (1u << p)))
         continue;
      if (p >= s->nbuf)
         return false;
      const unsigned slot = s->ptr[p] >> 32, off = (uint32_t)s->ptr[p];
      const lvmtl_res *r = slot < nssbo ? ssbo[slot] : NULL;
      const uint8_t *from = buffer_bytes(r);
      if (!from || (off & 3) != 0 || (uint64_t)off + k->need[p] > r->pr->width0)
         return false;
      copy_uncached(to + LV_PARAM_AT(p), from + off, k->need[p]);
   }
   return true;
}

/* the shader as it was before its parameters became constants */
static void *
cso_slow(struct cso_info *ci)
{
   if (ci->slow || !ci->nir)
      return ci->slow;
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, pipe_stages[ci->stage]);
   struct blob_reader r;
   blob_reader_init(&r, ci->nir, ci->nir_size);
   nir_shader *nir = nir_deserialize(NULL, o, &r);
   if (ci->raw && arg_nudge())
      NIR_PASS_V(nir, nir_shader_instructions_pass, tg4_nudge, nir_metadata_control_flow, NULL);
   char *err = screen->finalize_nir(screen, nir);
   free(err);
   if (ci->stage == 2) {
      struct pipe_compute_state cs = { .ir_type = PIPE_SHADER_IR_NIR, .prog = nir, .static_shared_mem = nir->info.shared_size };
      ci->slow = pctx->create_compute_state(pctx, &cs);
   } else {
      struct pipe_shader_state ss = { .type = PIPE_SHADER_IR_NIR, .ir.nir = nir };
      ci->slow = ci->stage == 1 ? pctx->create_fs_state(pctx, &ss) : pctx->create_vs_state(pctx, &ss);
   }
   if (!ci->borrowed)
      free((void *)ci->nir);
   ci->nir = NULL;
   static int told;
   if (told++ < 8)
      fprintf(stderr, "lvmtl: a %s's parameters come from the GPU: loaded by its threads\n",
              ci->stage == 2 ? "kernel" : ci->stage == 1 ? "fragment function" : "vertex function");
   return ci->slow;
}

/*
 * The shader for a draw with these parameters: the one with only the code they let run, once enough draws answered its questions
 * alike and the driver has made it (in a thread of its own); else the general one.
 */
static void *
cso_answered(struct cso_info *ci, const uint8_t *params)
{
   struct lv_answers *w = ci->answers;
   uint32_t is;
   if (!w || !lv_conds_ask(&w->q, params, &is))
      return ci->cso;
   unsigned i = 0;
   while (i < w->n && w->a[i].is != is)
      i++;
   if (i == w->n) {
      if (w->n == ARRAY_SIZE(w->a))
         return ci->cso;
      w->n++;
      w->a[i].is = is;
   }
   if (w->a[i].cso)
      return ir3_lv_shader_ready(w->a[i].cso) ? w->a[i].cso : ci->cso;
   if (++w->a[i].seen != 16 || !ci->nir)
      return ci->cso;
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_FRAGMENT);
   struct blob_reader r;
   blob_reader_init(&r, ci->nir, ci->nir_size);
   nir_shader *nir = nir_deserialize(NULL, o, &r);
   struct lv_params k;
   lv_params_to_consts(nir, &k);
   lv_conds_answer(nir, &w->q, is);
   free(screen->finalize_nir(screen, nir));
   struct pipe_shader_state ss = { .type = PIPE_SHADER_IR_NIR, .ir.nir = nir };
   w->a[i].cso = pctx->create_fs_state(pctx, &ss);
   static int told;
   if (told++ < 32)
      fprintf(stderr, "lvmtl: a fragment function of %u questions, answered %#x: a shader of its own (%u)\n", w->q.n, is, i + 1);
   return ci->cso;
}

/* a draw's stage: its parameters' copy in `to` (its size in *size, 0: the pointers only), or the shader without need of one */
static void *
stage_shader(struct cso_info *ci, const struct lvmtl_stage *s, lvmtl_res *const *ssbo, unsigned nssbo, uint8_t *to, unsigned *size)
{
   *size = 0;
   if (!ci || !ci->k.params)
      return s->shader;
   if (!params_copy(&ci->k, s, ssbo, nssbo, to))
      return cso_slow(ci);
   memcpy(to, s->ptr, MIN2(s->nbuf, 16) * 8);
   for (unsigned p = 0; p < 16; p++) {
      if (ci->k.params & (1u << p))
         *size = align(LV_PARAM_AT(p) + ci->k.need[p], 16);
   }
   return cso_answered(ci, to);
}

/* the buffers a shader writes: what the CPU sees of them may be behind from now on */
static void
params_written(const struct cso_info *ci, const struct lvmtl_stage *s, lvmtl_res *const *ssbo, unsigned nssbo)
{
   if (!ci || !ci->k.writes)
      return;
   for (unsigned p = 0; p < 16 && p < s->nbuf && ci->k.writes != 0xffff; p++) {
      const unsigned slot = s->ptr[p] >> 32;
      if ((ci->k.writes & (1u << p)) && slot < nssbo && ssbo[slot])
         buffer_written(ssbo[slot]);
   }
   for (unsigned i = 0; i < nssbo && ci->k.writes == 0xffff; i++) {
      if (ssbo[i])
         buffer_written(ssbo[i]);
   }
}

static void
bind_stage(enum pipe_shader_type st, const struct lvmtl_stage *s, const uint8_t *params, unsigned size)
{
   if (size) {                         /* the pointers, then the copies (dispatch_locked, stage_shader) */
      struct pipe_constant_buffer cb = { .buffer_size = size };
      u_upload_data(pctx->const_uploader, 0, cb.buffer_size, 16, params, &cb.buffer_offset, &cb.buffer);
      pctx->set_constant_buffer(pctx, st, 1, true, &cb);
   } else if (s->nbuf) {
      struct pipe_constant_buffer cb = { 0 };
      u_upload_data(pctx->const_uploader, 0, s->nbuf * 8, 16, s->ptr, &cb.buffer_offset, &cb.buffer);
      cb.buffer_size = s->nbuf * 8;
      pctx->set_constant_buffer(pctx, st, 1, true, &cb);
   }
   struct pipe_sampler_view *v[LVMTL_MAX_TEX] = { 0 };
   for (unsigned i = 0; i < s->ntex; i++)
      v[i] = s->tex[i] ? view(s->tex[i]) : NULL;
   pctx->set_sampler_views(pctx, st, 0, s->ntex, LVMTL_MAX_TEX - s->ntex, false, v);
   /* every slot: freedreno reads all the bound ones for the border colours, also those this shader does not use */
   void *smp[LVMTL_MAX_TEX] = { 0 };
   for (unsigned i = 0; i < s->nsamp; i++)
      smp[i] = s->samp[i];
   pctx->bind_sampler_states(pctx, st, 0, LVMTL_MAX_TEX, smp);
   /* (those of an earlier draw go: their slots may be buffers' now) */
   static unsigned had[PIPE_SHADER_TYPES];
   if (s->nimg || had[st]) {
      struct pipe_image_view iv[8];
      const unsigned n = MIN2(s->nimg, 8);
      memset(iv, 0, sizeof(iv));
      for (unsigned i = 0; i < s->nimg && i < 8; i++) {
         if (!s->img[i])
            continue;
         iv[i].resource = s->img[i]->pr;
         iv[i].format = s->img[i]->as ? s->img[i]->as : s->img[i]->pr->format;
         iv[i].access = iv[i].shader_access = PIPE_IMAGE_ACCESS_READ_WRITE;
         iv[i].u.tex.last_layer = s->img[i]->pr->array_size - 1;
         if (s->img[i]->levels) {
            iv[i].u.tex.level = s->img[i]->level;
            iv[i].u.tex.first_layer = s->img[i]->slice;
            iv[i].u.tex.last_layer = s->img[i]->slice + s->img[i]->slices - 1;
         }
      }
      pctx->set_shader_images(pctx, st, 0, n, had[st] > n ? had[st] - n : 0, iv);
      had[st] = n;
   }
}

static const enum mesa_prim prims[] = { MESA_PRIM_POINTS, MESA_PRIM_LINES, MESA_PRIM_LINE_STRIP, MESA_PRIM_TRIANGLES,
                                        MESA_PRIM_TRIANGLE_STRIP };

/* a draw as lvmtl_draw prepared it: the shaders, their constant buffers, the fragment stage with its framebuffer textures */
struct draw_job {
   const struct lvmtl_draw *d;
   const struct lvmtl_stage *fs;
   void *vs_cso, *fs_cso, *rast;
   const uint8_t *vsp, *fsp;
   unsigned vs_size, fs_size, nvb;
   float scale[3], translate[3];
};

static void
draw_gallium(const struct draw_job *j)
{
   const struct lvmtl_draw *d = j->d;
   const struct lv_velems *ve = d->velems;

   pctx->bind_vs_state(pctx, j->vs_cso);
   pctx->bind_fs_state(pctx, j->fs_cso);
   pctx->bind_blend_state(pctx, d->blend);
   pctx->bind_depth_stencil_alpha_state(pctx, d->depth);
   pctx->bind_rasterizer_state(pctx, j->rast);
   if (ve) {
      struct pipe_vertex_buffer vb[LVMTL_MAX_VB];
      memset(vb, 0, sizeof(vb));
      for (unsigned i = 0; i < j->nvb; i++) {
         /* (a slot no element reads still gets a buffer: the driver walks all of them) */
         lvmtl_res *r = d->vb[i] ? d->vb[i] : d->vb[ffs(ve->vbmask) - 1];
         pipe_resource_reference(&vb[i].buffer.resource, r->pr);   /* (set_vertex_buffers takes the reference) */
         vb[i].buffer_offset = d->vb[i] ? d->vb_offset[i] : 0;
      }
      pctx->set_vertex_buffers(pctx, j->nvb, vb);
      pctx->bind_vertex_elements_state(pctx, ve->cso);
   } else {
      pctx->bind_vertex_elements_state(pctx, velems);
   }

   struct pipe_viewport_state vp = { 0 };
   memcpy(vp.scale, j->scale, sizeof(vp.scale));
   memcpy(vp.translate, j->translate, sizeof(vp.translate));
   vp.swizzle_x = PIPE_VIEWPORT_SWIZZLE_POSITIVE_X;
   vp.swizzle_y = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Y;
   vp.swizzle_z = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Z;
   vp.swizzle_w = PIPE_VIEWPORT_SWIZZLE_POSITIVE_W;
   pctx->set_viewport_states(pctx, 0, 1, &vp);
   if (d->scissor[2]) {
      struct pipe_scissor_state sc = { d->scissor[0], d->scissor[1], d->scissor[0] + d->scissor[2],
                                       d->scissor[1] + d->scissor[3] };
      pctx->set_scissor_states(pctx, 0, 1, &sc);
   }
   struct pipe_blend_color bc;
   memcpy(bc.color, d->blend_color, sizeof(bc.color));
   pctx->set_blend_color(pctx, &bc);
   pctx->set_stencil_ref(pctx, (struct pipe_stencil_ref){ .ref_value = { d->stencil_ref[0], d->stencil_ref[1] } });

   struct pipe_shader_buffer sb[LVMTL_ALL_SLOTS] = { 0 };
   for (unsigned i = 0; i < d->nssbo; i++) {
      if (!d->ssbo[i])
         continue;
      sb[i].buffer = d->ssbo[i]->pr;
      sb[i].buffer_size = d->ssbo[i]->pr->width0;
   }
   pctx->set_shader_buffers(pctx, PIPE_SHADER_FRAGMENT, 0, d->nssbo, sb, 0);
   pctx->set_shader_buffers(pctx, PIPE_SHADER_VERTEX, 0, d->nssbo, sb, 0);
   bind_stage(PIPE_SHADER_VERTEX, &d->vs, j->vsp, j->vs_size);
   bind_stage(PIPE_SHADER_FRAGMENT, j->fs, j->fsp, j->fs_size);
   u_upload_unmap(pctx->const_uploader);

   struct pipe_draw_info info = { 0 };
   struct pipe_draw_start_count_bias dc = { 0 };
   info.mode = prims[d->prim];
   info.start_instance = d->base_instance;
   info.instance_count = d->instances ? d->instances : 1;
   dc.start = d->start;
   dc.count = d->count;
   if (d->index) {
      info.index_size = d->index_size;
      info.index.resource = d->index->pr;
      dc.start = d->start + d->index_offset / d->index_size;
      dc.index_bias = d->base_vertex;
      /* Metal's strips always begin anew after the highest index (Maps: each letter of a label, each piece of a road) */
      info.primitive_restart = d->prim == 2 || d->prim == 4;
      info.restart_index = d->index_size == 4 ? 0xffffffffu : 0xffffu;
   }
   pctx->draw_vbo(pctx, &info, 0, NULL, &dc, 1);
   if (ve) {               /* (the batch holds the buffers it reads; the context lets them go) */
      pctx->set_vertex_buffers(pctx, 0, NULL);
      pctx->bind_vertex_elements_state(pctx, velems);
   }
}

static void
direct_stage(struct lv5_stage *t, void *cso, const struct lvmtl_stage *s, const uint8_t *params, unsigned size)
{
   t->cso = cso;
   t->ubo = size ? (const void *)params : s->ptr;        /* (as bind_stage) */
   t->ubo_size = size ? size : s->nbuf * 8;
   t->nview = s->ntex;
   for (unsigned i = 0; i < s->ntex; i++)
      t->view[i] = s->tex[i] ? view(s->tex[i]) : NULL;
   t->nsamp = s->nsamp;
   for (unsigned i = 0; i < s->nsamp; i++)
      t->samp[i] = s->samp[i];
}

/* false: Gallium's */
static bool
draw_direct(const struct draw_job *j)
{
   STATIC_ASSERT(LV5_TEX == LVMTL_MAX_TEX && LV5_SSBO == LVMTL_ALL_SLOTS && LV5_VB == LVMTL_MAX_VB && LV5_UBO == LV_PARAM_AT(16));
   const struct lvmtl_draw *d = j->d;
   const struct lv_velems *ve = d->velems;
   struct lv5_draw v;

   direct_stage(&v.st[0], j->vs_cso, &d->vs, j->vsp, j->vs_size);
   direct_stage(&v.st[1], j->fs_cso, j->fs, j->fsp, j->fs_size);
   v.blend = d->blend;
   v.zsa = d->depth;
   v.rast = j->rast;
   v.velems = ve ? ve->cso : NULL;
   memcpy(v.scale, j->scale, sizeof(v.scale));
   memcpy(v.translate, j->translate, sizeof(v.translate));
   v.scissor[0] = d->scissor[0];
   v.scissor[1] = d->scissor[1];
   v.scissor[2] = d->scissor[0] + d->scissor[2];
   v.scissor[3] = d->scissor[1] + d->scissor[3];
   memcpy(v.blend_color, d->blend_color, sizeof(v.blend_color));
   memcpy(v.stencil_ref, d->stencil_ref, sizeof(v.stencil_ref));
   v.nssbo = d->nssbo;
   for (unsigned i = 0; i < d->nssbo; i++)
      v.ssbo[i] = d->ssbo[i] ? d->ssbo[i]->pr : NULL;
   for (unsigned i = 0; ve && i < LV5_VB; i++) {
      const bool used = (ve->vbmask >> i) & 1;
      v.vb[i] = used ? d->vb[i]->pr : NULL;
      v.vb_offset[i] = used ? d->vb_offset[i] : 0;
   }
   v.index = d->index ? d->index->pr : NULL;
   v.index_size = d->index_size;
   v.index_offset = d->index_offset;
   v.mode = prims[d->prim];
   v.start = d->start;
   v.count = d->count;
   v.instances = d->instances ? d->instances : 1;
   v.base_instance = d->base_instance;
   v.base_vertex = d->base_vertex;
   v.restart = d->prim == 2 || d->prim == 4;
   return lv5_draw(pctx, &v);
}

/*
 * The arguments of an indirect draw or dispatch, at this place of the GPU's work: what it wrote there is waited for. (Draws whose
 * counts the GPU reads itself would save the wait, but the vertex and instance numbers begin at a base that is in the buffer, too.)
 */
static bool
read_args(lvmtl_res *r, unsigned offset, uint32_t *to, unsigned n)
{
   if (!r->cpu || (uint64_t)offset + n * 4 > r->pr->width0)
      return false;
   const uint8_t *from = buffer_bytes(r);
   if (!from) {
      struct pipe_fence_handle *f = NULL;
      pctx->flush(pctx, &f, 0);
      if (f) {
         screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
         screen->fence_reference(screen, &f, NULL);
      }
      from = r->cpu;
   }
   memcpy(to, from + offset, n * 4);
   return true;
}

LVMTL_EXPORT void
lvmtl_draw(const struct lvmtl_draw *d)
{
   if (!d->vs.shader || !d->fs.shader || d->prim > 4)
      return;
   LOCK;
   struct lvmtl_draw got;
   if (d->args) {
      uint32_t a[5];
      if (!read_args(d->args, d->args_offset, a, d->index ? 5 : 4) || !a[0] || !a[1]) {
         UNLOCK;
         return;
      }
      got = *d;
      got.count = a[0];
      got.instances = a[1];
      if (d->index) {
         got.index_offset += a[2] * d->index_size;
         got.base_vertex = (int)a[3];
         got.base_instance = a[4];
      } else {
         got.start = a[2];
         got.base_instance = a[3];
      }
      d = &got;
   }
   /* a [[stage_in]] function draws only with its vertex elements and every buffer they read: the driver takes the
    * buffer of each input it fetches without a check (mediaserverd fell there, run ph1213zk) */
   const struct lv_velems *ve = d->velems;
   unsigned nvb = ve ? util_last_bit(ve->vbmask) : 0;
   int fetch_ok = ve != NULL || vs_find(d->vs.shader) == NULL;
   for (unsigned i = 0; i < nvb; i++) {
      if ((ve->vbmask & (1u << i)) && !d->vb[i])
         fetch_ok = 0;
   }
   if (!fetch_ok) {
      static int told;
      if (told < 4) {
         told++;
         fprintf(stderr, "lvmtl: draw skipped: the vertex function's inputs have no %s\n",
                 ve ? "buffer" : "vertex descriptor");
      }
      UNLOCK;
      return;
   }
   mem_order(d->vs.tex, d->vs.ntex);
   mem_order(d->fs.tex, d->fs.ntex);
   mem_order(d->ssbo, d->nssbo);
   for (unsigned i = 0; i < 8; i++) {
      zeros_now(i < d->vs.nimg ? d->vs.img[i] : NULL);
      zeros_now(i < d->fs.nimg ? d->fs.img[i] : NULL);
   }
   for (unsigned n = 0; n < LVMTL_MAX_COLOR; n++)
      mem_written(pass_color[n]);      /* (again: a submission in the middle of the pass forgot it) */
   struct lvmtl_stage fs = d->fs;
   bool barrier = false;
   for (unsigned n = 0; n < LVMTL_MAX_COLOR; n++) {
      unsigned slot = d->fbtex[n];
      if (slot && slot <= LVMTL_MAX_TEX) {
         lvmtl_res *own = fb_in_place(n, d);
         barrier |= own != NULL;
         fs.tex[slot - 1] = own ? own : fb_copy_of(n, d->scissor);
         fs.ntex = MAX2(fs.ntex, slot);
      }
   }
   if (barrier)
      lv5_barrier(pctx);
   static uint8_t vsp[LV_PARAM_AT(16)], fsp[LV_PARAM_AT(16)];        /* (what lies between two parameters stays the same) */
   unsigned vs_size, fs_size;
   struct cso_info *vi = cso_find(d->vs.shader), *fi = cso_find(d->fs.shader);
   void *vs_cso = stage_shader(vi, &d->vs, d->ssbo, d->nssbo, vsp, &vs_size);
   void *fs_cso = stage_shader(fi, &d->fs, d->ssbo, d->nssbo, fsp, &fs_size);
   if (!vs_cso || !fs_cso) {
      UNLOCK;
      return;
   }
   struct draw_job j = { .d = d, .fs = &fs, .vs_cso = vs_cso, .fs_cso = fs_cso, .rast = rasterizer(d), .vsp = vsp, .fsp = fsp,
                         .vs_size = vs_size, .fs_size = fs_size, .nvb = nvb };
   j.scale[0] = d->viewport[2] * 0.5f;
   j.translate[0] = d->viewport[0] + j.scale[0];
   j.scale[1] = -d->viewport[3] * 0.5f;
   j.translate[1] = d->viewport[1] - j.scale[1];
   j.scale[2] = d->viewport[5] - d->viewport[4];
   j.translate[2] = d->viewport[4];
   count_samples(d->visible && (uint64_t)d->visible_offset + 8 <= d->visible->pr->width0 ? d->visible : NULL, d->visible_offset);
   if (!direct || d->vs.nimg || fs.nimg) {
      draw_gallium(&j);
   } else if (direct == 2) {
      lv5_check_begin(pctx);
      draw_gallium(&j);
      if (lv5_check_middle(pctx)) {
         const bool drawn = draw_direct(&j);
         lv5_check_end(pctx, drawn);
         if (!drawn)
            draw_gallium(&j);
      }
   } else if (!draw_direct(&j)) {
      draw_gallium(&j);
   }
   params_written(vi, &d->vs, d->ssbo, d->nssbo);
   params_written(fi, &d->fs, d->ssbo, d->nssbo);
   for (unsigned i = 0; i < 8; i++) {
      tex_written(i < d->vs.nimg ? d->vs.img[i] : NULL);
      tex_written(i < d->fs.nimg ? d->fs.img[i] : NULL);
   }
   UNLOCK;
}

/* why the last sum was 0 (for a log) */
static const char *sum_why = "";

LVMTL_EXPORT const char *
lvmtl_draw_sum_why(void)
{
   return sum_why;
}

/* (locked) one stage of a draw, for its sum: its parameters and textures. NULL: not to be known */
static uint8_t *
sum_stage(uint8_t *to, const uint8_t *end, const struct cso_info *ci, const struct lvmtl_draw *d, const struct lvmtl_stage *s,
          lvmtl_res *const *made, const uint64_t *sums, unsigned nmade)
{
   static char why[48];
   snprintf(why, sizeof(why), "the %s shader (%s)", ci && ci->stage ? "fragment" : "vertex", ci ? ci->why : "?");
   sum_why = why;
   if (!ci || !ci->known || s->nimg || (size_t)(end - to) < 16 * LV_PARAM_BYTES + s->ntex * 24 + s->nsamp * (sizeof(struct pipe_sampler_state) + 8))
      return NULL;
   sum_why = "a parameter";
   for (unsigned p = 0; p < 16; p++) {
      const uint64_t *words = &ci->words[p * PARAM_MASKS], *half = &ci->half[p * PARAM_MASKS];
      unsigned size = 0;
      for (unsigned m = 0; m < PARAM_MASKS; m++)
         size = words[m] ? (m * 64 + util_last_bit64(words[m])) * 4 : size;
      if (!size)
         continue;
      const unsigned slot = p < s->nbuf ? s->ptr[p] >> 32 : ~0u, off = (uint32_t)s->ptr[p];
      const lvmtl_res *r = slot < d->nssbo ? d->ssbo[slot] : NULL;
      uint32_t w[LV_PARAM_BYTES / 4];
      const uint8_t *from = buffer_bytes(r);
      if (!from || (off & 3) != 0 || (uint64_t)off + size > r->pr->width0)
         return NULL;
      copy_uncached(w, from + off, size);
      for (unsigned m = 0; m < PARAM_MASKS; m++) {
         u_foreach_bit64(i, words[m]) {
            uint32_t *const v = &w[m * 64 + i];
            if (half[m] & (1ull << i))
               *v &= 0xffff;
            memcpy(to, v, 4);
            to += 4;
         }
      }
   }
   to = (uint8_t *)align_uintptr((uintptr_t)to, 8);
   sum_why = "a texture";
   for (unsigned i = 0; i < s->ntex; i++) {
      const lvmtl_res *t = s->tex[i];
      uint64_t x[3] = { 0 };
      if (t) {
         unsigned k = nmade;
         while (k > 0 && made[k - 1]->pr != t->pr)
            k--;
         x[0] = k > 0 ? sums[k - 1] : t->stamp ? t->stamp->n : 0;
         if (!x[0])
            return NULL;
         x[1] = (uint64_t)t->as << 32 | t->level << 24 | t->levels << 16 | t->mips << 1 | t->stencil8;
         memcpy(&x[2], t->swz, 4);
         x[2] |= (uint64_t)t->slice << 32 | (uint64_t)t->slices << 48;
      }
      memcpy(to, x, sizeof(x));
      to += sizeof(x);
   }
   for (unsigned i = 0; i < s->nsamp; i++, to += align(sizeof(struct pipe_sampler_state), 8)) {
      memset(to, 0, align(sizeof(struct pipe_sampler_state), 8));
      if (s->samp[i])
         memcpy(to, s->samp[i], sizeof(struct pipe_sampler_state));
   }
   return to;
}

/* a buffer's bytes for the CPU, NULL: not all of them are there */
static const uint8_t *
sum_bytes(const lvmtl_res *r, uint64_t off, uint64_t size)
{
   const uint8_t *from = buffer_bytes(r);
   return from && off + size <= r->pr->width0 ? from + off : NULL;
}

LVMTL_EXPORT uint64_t
lvmtl_draw_sum(const struct lvmtl_draw *d, lvmtl_res *const *made, const uint64_t *sums, unsigned nmade, uint64_t seed)
{
   static uint64_t room[4096];
   uint8_t *to = (uint8_t *)room;
   const uint8_t *const end = (uint8_t *)(room + ARRAY_SIZE(room));
   const struct lv_velems *ve = d->velems;
   uint64_t sum = 0;
   sum_why = "its kind";
   if (!d->vs.shader || !d->fs.shader || !d->blend || !d->depth || !d->count || d->args || d->visible || d->count > 512 || lvmtl_reads_target(d))
      return 0;
   struct {
      uint64_t vs, fs, velems;
      struct pipe_blend_state blend;    /* (the driver's objects begin with what they were made of) */
      struct pipe_depth_stencil_alpha_state depth;
      float viewport[6];
      int scissor[4];
      float blend_color[4], bias[3];
      uint8_t prim, cull, front_ccw, fill_lines, stencil_ref[2], indexed, pad;
      uint32_t count, instances, base_instance;
   } h;
   memset(&h, 0, sizeof(h));
   memcpy(&h.blend, d->blend, sizeof(h.blend));
   memcpy(&h.depth, d->depth, sizeof(h.depth));
   h.velems = ve ? ve->id : 0;
   memcpy(h.viewport, d->viewport, sizeof(h.viewport));
   memcpy(h.scissor, d->scissor, sizeof(h.scissor));
   memcpy(h.blend_color, d->blend_color, sizeof(h.blend_color));
   h.bias[0] = d->bias;
   h.bias[1] = d->bias_slope;
   h.bias[2] = d->bias_clamp;
   h.prim = d->prim;
   h.cull = d->cull;
   h.front_ccw = d->front_ccw;
   h.fill_lines = d->fill_lines;
   memcpy(h.stencil_ref, d->stencil_ref, 2);
   h.indexed = d->index != NULL;
   h.count = d->count;
   h.instances = d->instances;
   h.base_instance = d->base_instance;

   LOCK;
   const struct cso_info *vi = cso_find(d->vs.shader), *fi = cso_find(d->fs.shader);
   if (!vi || !fi || (vi->flags | fi->flags) & 2)
      goto out;
   h.vs = vi->id;
   h.fs = fi->id;
   sum_why = "the vertices";
   /* the vertices, from the first one used on: where in its buffer the program put them does not matter */
   uint32_t first = d->start, last = d->start + d->count - 1;
   if (d->index) {
      union { uint16_t s[1024]; uint32_t l[512]; } ix;
      const uint8_t *from = sum_bytes(d->index, d->index_offset + (uint64_t)d->start * d->index_size, d->count * d->index_size);
      if (!from)
         goto out;
      copy_uncached(&ix, from, d->count * d->index_size);
      if (d->index_size == 2) {
         for (unsigned i = d->count; i-- > 0;)
            ix.l[i] = ix.s[i];
      }
      first = ~0u;
      last = 0;
      for (unsigned i = 0; i < d->count; i++) {
         if ((d->prim == 2 || d->prim == 4) && ix.l[i] == (d->index_size == 4 ? ~0u : 0xffffu))
            goto out;
         first = MIN2(first, ix.l[i]);
         last = MAX2(last, ix.l[i]);
      }
      for (unsigned i = 0; i < d->count; i++)
         ix.l[i] -= first;
      memcpy(to, ix.l, d->count * 4);
      to += align(d->count * 4, 8);
      if (d->base_vertex < 0)
         goto out;
      first += d->base_vertex;
      last += d->base_vertex;
   }
   if (vi->ids) {
      memcpy(to, &first, 4);
      memcpy(to + 4, &d->base_vertex, 4);
      to += 8;
   }
   for (unsigned i = 0; ve && i < LVMTL_MAX_VB; i++) {
      if (!(ve->vbmask & (1u << i)))
         continue;
      const uint32_t step = ve->vb[i].step, inst = d->instances ? d->instances : 1;
      const uint64_t a = !ve->vb[i].stride ? 0 : step ? d->base_instance : first;
      const uint64_t n = !ve->vb[i].stride ? 1 : step ? DIV_ROUND_UP(inst, step) : (uint64_t)last - first + 1;
      const uint64_t size = (n - 1) * ve->vb[i].stride + ve->vb[i].to - ve->vb[i].from;
      const uint8_t *from = size + 8 <= (size_t)(end - to)
                               ? sum_bytes(d->vb[i], d->vb_offset[i] + a * ve->vb[i].stride + ve->vb[i].from, size) : NULL;
      if (!from)
         goto out;
      copy_uncached(to, from, size);
      memset(to + size, 0, align64(size, 8) - size);
      const uint32_t used = ve->vb[i].to - ve->vb[i].from;
      for (uint64_t k = 0; k + 1 < n && used < ve->vb[i].stride; k++)
         memset(to + k * ve->vb[i].stride + used, 0, ve->vb[i].stride - used);     /* (what nobody set) */
      to += align64(size, 8);
   }
   if (!(to = sum_stage(to, end, vi, d, &d->vs, made, sums, nmade)) || !(to = sum_stage(to, end, fi, d, &d->fs, made, sums, nmade)))
      goto out;
   sum = XXH64(room, to - (uint8_t *)room, XXH64(&h, sizeof(h), seed)) | 1;
out:
   UNLOCK;
   return sum;
}

LVMTL_EXPORT int
lvmtl_draw_reads(const struct lvmtl_draw *d, const lvmtl_res *r)
{
   for (unsigned st = 0; st < 2; st++) {
      const struct lvmtl_stage *s = st ? &d->fs : &d->vs;
      for (unsigned i = 0; i < s->ntex; i++) {
         if (s->tex[i] && s->tex[i]->pr == r->pr)
            return 1;
      }
      for (unsigned i = 0; i < s->nimg && i < 8; i++) {
         if (s->img[i] && s->img[i]->pr == r->pr)
            return 1;
      }
   }
   return 0;
}

static void dispatch_locked(const struct lvmtl_dispatch *d);
LVMTL_EXPORT void *
lvmtl_shader_empty_fs(void)
{
   static void *cso;
   LOCK;
   if (!cso) {
      const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_FRAGMENT);
      nir_builder b = nir_builder_init_simple_shader(MESA_SHADER_FRAGMENT, o, "lv empty");
      struct pipe_shader_state s = { .type = PIPE_SHADER_IR_NIR, .ir.nir = b.shader };
      cso = pctx->create_fs_state(pctx, &s);
   }
   UNLOCK;
   return cso;
}

static nir_shader *cs_begin(nir_builder *b, const char *name);
static void *cs_end(nir_builder *b);

/* one texel of texture `slot` */
static nir_def *
yuv_fetch(nir_builder *b, unsigned slot, nir_def *xy)
{
   nir_tex_instr *tx = nir_tex_instr_create(b->shader, 2);
   tx->op = nir_texop_txf;
   tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
   tx->coord_components = 2;
   tx->dest_type = nir_type_float32;
   tx->texture_index = slot;
   tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, xy);
   tx->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_int(b, 0));
   nir_def_init(&tx->instr, &tx->def, 4, 32);
   nir_builder_instr_insert(b, &tx->instr);
   return &tx->def;
}

/*
 * Metal's YCbCr pixel formats read as RGB (BT.601: AppleCVAPhoto's composite kernel takes its luma from what it read
 * as 0.299, 0.587, 0.114). Each pixel gets the chroma of its own 2x2 block, so a picture the kernel leaves alone and
 * averages again comes out as it was.
 */
static void
yuv_locked(const struct lvmtl_yuv *u)
{
   static void *cso[2];
   const unsigned v = u->video != 0;
   if (!u->rgb || !u->y || !u->cbcr)
      return;
   if (!cso[v]) {
      nir_builder b;
      cs_begin(&b, v ? "lv_yuv_video" : "lv_yuv_full");
      b.shader->info.workgroup_size[0] = b.shader->info.workgroup_size[1] = 16;    /* (8x8 took up to twice as long) */
      nir_def *id = nir_load_global_invocation_id(&b, 32), *zero = nir_imm_int(&b, 0);
      nir_def *xy = nir_channels(&b, id, 3);
      nir_def *y = nir_channel(&b, yuv_fetch(&b, 0, xy), 0);
      nir_def *c = yuv_fetch(&b, 1, nir_ushr_imm(&b, xy, 1));
      nir_def *cb = nir_fadd_imm(&b, nir_channel(&b, c, 0), -128.0 / 255), *cr = nir_fadd_imm(&b, nir_channel(&b, c, 1), -128.0 / 255);
      if (v) {
         y = nir_fmul_imm(&b, nir_fadd_imm(&b, y, -16.0 / 255), 255.0 / 219);
         cb = nir_fmul_imm(&b, cb, 255.0 / 224);
         cr = nir_fmul_imm(&b, cr, 255.0 / 224);
      }
      nir_def *red = nir_fadd(&b, y, nir_fmul_imm(&b, cr, 1.402));
      nir_def *green = nir_fadd(&b, y, nir_fadd(&b, nir_fmul_imm(&b, cb, -0.344136), nir_fmul_imm(&b, cr, -0.714136)));
      nir_def *blue = nir_fadd(&b, y, nir_fmul_imm(&b, cb, 1.772));
      nir_image_store(&b, zero, nir_vec4(&b, nir_channel(&b, id, 0), nir_channel(&b, id, 1), zero, zero), nir_undef(&b, 1, 32),
                      nir_vec4(&b, red, green, blue, nir_imm_float(&b, 1.0f)), zero,
                      .image_dim = GLSL_SAMPLER_DIM_2D, .format = PIPE_FORMAT_NONE, .src_type = nir_type_float32);
      cso[v] = cs_end(&b);
      if (!cso[v])
         return;
   }
   struct lvmtl_dispatch d;
   memset(&d, 0, sizeof(d));
   d.cs.shader = cso[v];
   d.cs.tex[0] = u->y;
   d.cs.tex[1] = u->cbcr;
   d.cs.ntex = 2;
   d.cs.img[0] = u->rgb;
   d.cs.nimg = 1;
   d.block[0] = d.block[1] = 16;
   d.block[2] = d.grid[2] = 1;
   d.grid[0] = DIV_ROUND_UP(u->rgb->pr->width0, 16);
   d.grid[1] = DIV_ROUND_UP(u->rgb->pr->height0, 16);
   dispatch_locked(&d);
}

/*
 * The 7x7 pyramid step in two: seven texels across into a picture of the output's width and the source's height, then seven down.
 * The sums, the weights, the sampler (so the edges) are the kernel's. Its threads walk over 29 columns of seven texels each; on
 * the large level that missed the texture cache all the time (Portrait: 32 ms, 18 with every read in the cache). Here a thread
 * is a pixel: seven reads side by side and one write.
 * false: not this time (the parameters are not to be had, no memory): the kernel itself runs.
 */
static bool
pyr7_locked(const struct lvmtl_dispatch *d)
{
   static void *cso[2];
   static int on = -1;
   static lvmtl_res *tmp[8];
   static unsigned turn;
   if (on < 0)
      on = lower_arg("lv_pyr7=");
   struct lv_params k = { .params = 3 };
   k.need[0] = 16;                     /* unused, the size, columns, log2 of the group */
   k.need[1] = 56;                     /* the weights: across, down */
   uint8_t pc[LV_PARAM_AT(16)];
   if (!on || !params_copy(&k, &d->cs, d->ssbo, d->nssbo, pc))
      return false;
   lvmtl_res *src = NULL, *dst = NULL;
   void *samp = NULL;
   for (unsigned i = 0; i < d->cs.ntex && !src; i++)
      src = d->cs.tex[i];
   for (unsigned i = 0; i < d->cs.nimg && !dst; i++)
      dst = d->cs.img[i];
   for (unsigned i = 0; i < d->cs.nsamp && !samp; i++)
      samp = d->cs.samp[i];
   uint32_t size;
   memcpy(&size, pc + LV_PARAM_AT(0) + 4, 4);
   const unsigned w = size & 0xffff, h = size >> 16;
   if (!src || !dst || !samp || !w || !h || src->pr->target != PIPE_TEXTURE_2D)
      return false;
   const unsigned sh = u_minify(src->pr->height0, src->levels ? src->level : 0);
   for (unsigned v = 0; v < 2; v++) {
      if (cso[v])
         continue;
      nir_builder b;
      cs_begin(&b, v ? "lv_pyr7_down" : "lv_pyr7_across");
      b.shader->info.workgroup_size[0] = b.shader->info.workgroup_size[1] = 16;
      nir_def *id = nir_load_global_invocation_id(&b, 32), *zero = nir_imm_int(&b, 0);
      nir_def *x = nir_channel(&b, id, 0), *y = nir_channel(&b, id, 1);
      nir_def *lim = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 32), .align_mul = 16, .range_base = 32, .range = 8);
      nir_push_if(&b, nir_iand(&b, nir_ult(&b, x, nir_channel(&b, lim, 0)), nir_ult(&b, y, nir_channel(&b, lim, 1))));
      nir_def *at = nir_iadd_imm(&b, nir_ishl_imm(&b, v ? y : x, 1), -3), *sum = NULL;
      for (unsigned i = 0; i < 7; i++) {
         nir_def *along = nir_i2f32(&b, nir_iadd_imm(&b, at, i));
         nir_tex_instr *tx = nir_tex_instr_create(b.shader, 2);
         tx->op = nir_texop_txl;
         tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
         tx->coord_components = 2;
         tx->dest_type = nir_type_float32;
         tx->texture_index = tx->sampler_index = 0;
         tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, v ? nir_vec2(&b, nir_u2f32(&b, x), along) : nir_vec2(&b, along, nir_u2f32(&b, y)));
         tx->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_float(&b, 0.0f));
         nir_def_init(&tx->instr, &tx->def, 4, 32);
         nir_builder_instr_insert(&b, &tx->instr);
         nir_def *f = nir_load_ubo(&b, 1, 32, nir_imm_int(&b, 1), nir_imm_int(&b, i * 4), .align_mul = 4, .range_base = i * 4, .range = 4);
         sum = sum ? nir_ffma(&b, &tx->def, f, sum) : nir_fmul(&b, &tx->def, f);
      }
      nir_image_store(&b, zero, nir_vec4(&b, x, y, zero, zero), nir_undef(&b, 1, 32), sum, zero,
                      .image_dim = GLSL_SAMPLER_DIM_2D, .format = PIPE_FORMAT_NONE, .src_type = nir_type_float32);
      nir_pop_if(&b, NULL);
      cso[v] = cs_end(&b);
      if (!cso[v])
         return false;
   }
   lvmtl_res *t = NULL;
   for (unsigned i = 0; i < ARRAY_SIZE(tmp) && !t; i++) {
      if (tmp[i] && tmp[i]->pr->width0 == w && tmp[i]->pr->height0 == sh)
         t = tmp[i];
   }
   if (!t) {
      struct pipe_resource r = { .target = PIPE_TEXTURE_2D, .format = PIPE_FORMAT_R16G16B16A16_FLOAT, .width0 = w, .height0 = sh,
                                 .depth0 = 1, .array_size = 1, .usage = PIPE_USAGE_DEFAULT,
                                 .bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_SHADER_IMAGE };
      struct pipe_resource *pr = screen->resource_create(screen, &r);
      if (!pr)
         return false;
      lvmtl_res **at = &tmp[turn++ % ARRAY_SIZE(tmp)];
      if (*at) {                       /* (work in flight holds its own reference) */
         pipe_sampler_view_reference(&(*at)->view, NULL);
         pipe_resource_reference(&(*at)->pr, NULL);
      } else {
         *at = calloc(1, sizeof(**at));
      }
      t = *at;
      t->pr = pr;
   }
   for (unsigned v = 0; v < 2; v++) {
      struct lvmtl_dispatch p;
      memset(&p, 0, sizeof(p));
      const uint32_t lim[2] = { w, v ? h : sh };
      p.cs.shader = cso[v];
      memcpy(p.cs.ptr, pc + LV_PARAM_AT(1) + (v ? 28 : 0), 28);
      memcpy(&p.cs.ptr[4], lim, 8);
      p.cs.nbuf = 5;
      p.cs.tex[0] = v ? t : src;
      p.cs.ntex = 1;
      p.cs.samp[0] = samp;
      p.cs.nsamp = 1;
      p.cs.img[0] = v ? dst : t;
      p.cs.nimg = 1;
      p.block[0] = p.block[1] = 16;
      p.block[2] = p.grid[2] = 1;
      p.grid[0] = DIV_ROUND_UP(w, 16);
      p.grid[1] = DIV_ROUND_UP(lim[1], 16);
      dispatch_locked(&p);
   }
   return true;
}

/* a kernel: its stage (pointer UBO, textures, samplers), all buffers as writable SSBOs, then launch_grid */
static void
dispatch_locked(const struct lvmtl_dispatch *d)
{
   for (unsigned i = 0; i < d->nyuv; i++)
      yuv_locked(&d->yuv[i]);
   for (unsigned i = 0; i < d->cs.nimg && i < 8; i++)
      tex_written(d->cs.img[i]);
   if (d->pyr7 && pyr7_locked(d))
      return;
   mem_order(d->cs.tex, d->cs.ntex);
   mem_order(d->cs.img, MIN2(d->cs.nimg, 8));
   mem_order(d->ssbo, d->nssbo);
   for (unsigned i = 0; i < d->cs.nimg && i < 8; i++)
      mem_written(d->cs.img[i]);
   for (unsigned i = 0; i < d->nssbo; i++)
      mem_written(d->ssbo[i]);          /* (which of them a kernel writes is not known here) */
   void *shader = d->cs.shader;
   struct cso_info *ci = cso_find(shader);
   uint8_t pc[LV_PARAM_AT(16)] = { 0 };
   const uint8_t *params = NULL;
   const unsigned params_size = ci ? LV_PARAM_AT(util_last_bit(ci->k.params)) : 0;
   if (ci && ci->k.params) {
      if (params_copy(&ci->k, &d->cs, d->ssbo, d->nssbo, pc)) {
         memcpy(pc, d->cs.ptr, MIN2(d->cs.nbuf, 16) * 8);
         params = pc;
      } else {
         shader = cso_slow(ci);
         if (!shader)
            return;
      }
   }
   pctx->bind_compute_state(pctx, shader);
   struct pipe_shader_buffer sb[LVMTL_ALL_SLOTS] = { 0 };
   for (unsigned i = 0; i < d->nssbo; i++) {
      if (!d->ssbo[i])
         continue;
      sb[i].buffer = d->ssbo[i]->pr;
      sb[i].buffer_size = d->ssbo[i]->pr->width0;
   }
   pctx->set_shader_buffers(pctx, PIPE_SHADER_COMPUTE, 0, d->nssbo, sb, (1u << d->nssbo) - 1);
   struct lvmtl_stage cs = d->cs;
   bind_stage(PIPE_SHADER_COMPUTE, &cs, params, params ? params_size : 0);
   params_written(cso_find(d->cs.shader), &d->cs, d->ssbo, d->nssbo);
   u_upload_unmap(pctx->const_uploader);
   struct pipe_grid_info g = { 0 };
   g.work_dim = 3;
   for (int i = 0; i < 3; i++) {
      g.block[i] = d->block[i] ? d->block[i] : 1;
      g.grid[i] = d->grid[i];
   }
   if (lv_dbg) {
      static int said;
      if (said++ < 24) {
         /* what the kernel gets: a NULL in a slot it reads is a zero descriptor (GPU fault at a low address) */
         for (unsigned i = 0; i < d->cs.ntex; i++)
            fprintf(stderr, "lvmtl: dispatch tex %u: %p %ux%u fmt %d\n", i, (void *)d->cs.tex[i],
                    d->cs.tex[i] ? d->cs.tex[i]->pr->width0 : 0, d->cs.tex[i] ? d->cs.tex[i]->pr->height0 : 0,
                    d->cs.tex[i] ? (int)d->cs.tex[i]->pr->format : -1);
         for (unsigned i = 0; i < d->cs.nimg; i++)
            fprintf(stderr, "lvmtl: dispatch img %u: %p %ux%u fmt %d\n", i, (void *)d->cs.img[i],
                    d->cs.img[i] ? d->cs.img[i]->pr->width0 : 0, d->cs.img[i] ? d->cs.img[i]->pr->height0 : 0,
                    d->cs.img[i] ? (int)d->cs.img[i]->pr->format : -1);
         for (unsigned i = 0; i < d->cs.nsamp; i++)
            fprintf(stderr, "lvmtl: dispatch samp %u: %p\n", i, d->cs.samp[i]);
         fprintf(stderr, "lvmtl: dispatch ubo %u ptrs: %llx %llx %llx\n", d->cs.nbuf, (unsigned long long)d->cs.ptr[0],
                 (unsigned long long)d->cs.ptr[1], (unsigned long long)d->cs.ptr[2]);
         /* the kernel's parameters as the GPU will see them (first 256 bytes of each SSBO) */
         for (unsigned i = 0; i < d->nssbo && i < 2; i++) {
            uint32_t w[64] = { 0 };
            unsigned n = d->ssbo[i] ? MIN2(d->ssbo[i]->pr->width0, 256) : 0;
            if (n)
               pipe_buffer_read(pctx, d->ssbo[i]->pr, 0, n, w);
            for (unsigned k = 0; k < n / 4; k += 16)
               fprintf(stderr, "lvmtl: dispatch ssbo %u +%03x: %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x\n",
                       i, k * 4, w[k], w[k + 1], w[k + 2], w[k + 3], w[k + 4], w[k + 5], w[k + 6], w[k + 7], w[k + 8],
                       w[k + 9], w[k + 10], w[k + 11], w[k + 12], w[k + 13], w[k + 14], w[k + 15]);
         }
      }
   }
   pctx->launch_grid(pctx, &g);
   if (lv_dbg) {
      static int told;
      if (told++ < 24) {
         struct pipe_fence_handle *f = NULL;
         pctx->flush(pctx, &f, 0);
         if (f) {
            screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
            screen->fence_reference(screen, &f, NULL);
         }
         for (unsigned i = 0; i < d->nssbo && i < 4; i++) {
            uint32_t w[4] = { 0 };
            if (d->ssbo[i] && d->ssbo[i]->pr->width0 >= 16)
               pipe_buffer_read(pctx, d->ssbo[i]->pr, 0, 16, w);
            /* the whole buffer: how many words are not zero, and the first of them */
            unsigned nz = 0, first = ~0u, fv = 0;
            if (d->ssbo[i]) {
               struct pipe_transfer *x = NULL;
               const uint32_t *all = pipe_buffer_map(pctx, d->ssbo[i]->pr, PIPE_MAP_READ, &x);
               for (unsigned k = 0; all && k < d->ssbo[i]->pr->width0 / 4; k++) {
                  if (all[k]) {
                     if (!nz) {
                        first = k;
                        fv = all[k];
                     }
                     nz++;
                  }
               }
               if (all)
                  pipe_buffer_unmap(pctx, x);
            }
            fprintf(stderr, "lvmtl: dispatch %d grid %ux%ux%u block %ux%ux%u ssbo %u/%u (%u bytes): %08x %08x %08x %08x | %u words not 0, first at %u: %08x\n",
                    told, g.grid[0], g.grid[1], g.grid[2], g.block[0], g.block[1], g.block[2], i, d->nssbo,
                    d->ssbo[i] ? d->ssbo[i]->pr->width0 : 0, w[0], w[1], w[2], w[3], nz, first, fv);
         }
      }
   }
}

LVMTL_EXPORT void
lvmtl_dispatch(const struct lvmtl_dispatch *d)
{
   if (!d->cs.shader || !d->grid[0] || !d->grid[1] || !d->grid[2])
      return;
   LOCK;
   struct lvmtl_dispatch got;
   if (d->args) {
      got = *d;
      if (!read_args(d->args, d->args_offset, got.grid, 3) || !got.grid[0] || !got.grid[1] || !got.grid[2]) {
         UNLOCK;
         return;
      }
      d = &got;
   }
   if (d->mid)
      count_samples(NULL, 0);
   dispatch_locked(d);
   if (d->mid)
      lv5_split(pctx);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_yuv(const struct lvmtl_yuv *u)
{
   LOCK;
   yuv_locked(u);
   UNLOCK;
}

/*
 * Compute self-tests (lvmtl_cstest, LVMetal boot-arg lv_metal_cstest=1): one-thread kernels built here, each run
 * alone and waited for, stopping at the first that fails (a GPU fault resets the GPU once, not twenty times).
 * Which of them breaks tells where a5xx compute goes wrong (Pride's and MPS's kernels faulted at FAR 0x41a800):
 *  T1 store_ssbo, constant SSBO slot      T2 store_ssbo, SSBO slot from a UBO (dynamic, as our pointers)
 *  T3 atomic or on an SSBO                T4 image store                       T5 texture fetch (txl) into an SSBO
 */
static nir_shader *
cs_begin(nir_builder *b, const char *name)
{
   const nir_shader_compiler_options *o = screen->get_compiler_options(screen, PIPE_SHADER_IR_NIR, PIPE_SHADER_COMPUTE);
   *b = nir_builder_init_simple_shader(MESA_SHADER_COMPUTE, o, "%s", name);
   b->shader->info.workgroup_size[0] = b->shader->info.workgroup_size[1] = b->shader->info.workgroup_size[2] = 1;
   b->shader->info.num_ssbos = LVMTL_SSBO_SLOTS;
   b->shader->info.num_ubos = 2;
   b->shader->info.num_images = 8;
   b->shader->info.num_textures = 4;
   return b->shader;
}

static void *
cs_end(nir_builder *b)
{
   const struct nir_lower_compute_system_values_options cso = { 0 };
   NIR_PASS_V(b->shader, nir_lower_compute_system_values, &cso);
   nir_shader_gather_info(b->shader, nir_shader_get_entrypoint(b->shader));
   b->shader->info.num_ssbos = LVMTL_SSBO_SLOTS;
   b->shader->info.num_images = 8;
   return make_cso(2, b->shader, NULL);
}

static unsigned cs_grid[3] = { 1, 1, 1 }, cs_block[3] = { 1, 1, 1 };
static uint32_t cs_ubo[4];      /* what the kernel's constbuf 1 holds (T10, T11) */

/* 2048 threads, each wrote gid + add at its 40-byte record: count them */
static int
cs_count(const char *name, struct pipe_resource *big, uint32_t add)
{
   uint32_t *all = malloc(2048 * 40);
   if (!all)
      return 0;
   pipe_buffer_read(pctx, big, 0, 2048 * 40, all);
   unsigned good = 0, nz = 0, firstbad = ~0u;
   for (unsigned i = 0; i < 2048 * 10; i++) {
      nz += all[i] != 0;
      if (i % 10 == 0 && all[i] == i / 10 + add)
         good++;
      else if (i % 10 == 0 && firstbad == ~0u)
         firstbad = i / 10;
   }
   fprintf(stderr, "lvmtl: cstest %s: %s, %u/2048 threads right, %u nonzero words, first wrong thread %d (%08x)\n",
           name, good == 2048 ? "PASS" : "FAIL", good, nz, (int)firstbad, firstbad < 2048 ? all[firstbad * 10] : 0);
   free(all);
   return good == 2048;
}

static unsigned cs_again;       /* cs_run: so many more dispatches behind the first, in the same submission */
static int
cs_run(const char *name, void *cso, struct pipe_resource *ssbo, struct pipe_resource *img, struct pipe_resource *tex,
       void *samp, uint32_t want)
{
   if (!cso) {
      fprintf(stderr, "lvmtl: cstest %s: no shader\n", name);
      return 0;
   }
   uint32_t zero[4] = { 0 };
   pipe_buffer_write(pctx, ssbo, 0, 16, zero);
   pctx->bind_compute_state(pctx, cso);
   struct pipe_shader_buffer sb = { .buffer = ssbo, .buffer_size = ssbo->width0 };
   pctx->set_shader_buffers(pctx, PIPE_SHADER_COMPUTE, 0, 1, &sb, 1);
   uint32_t ubo[4] = { cs_ubo[0], cs_ubo[1], cs_ubo[2], cs_ubo[3] };
   struct pipe_constant_buffer cb = { .buffer_size = 16, .user_buffer = ubo };
   u_upload_data(pctx->const_uploader, 0, 16, 16, ubo, &cb.buffer_offset, &cb.buffer);
   cb.user_buffer = NULL;
   pctx->set_constant_buffer(pctx, PIPE_SHADER_COMPUTE, 1, true, &cb);
   u_upload_unmap(pctx->const_uploader);
   struct pipe_image_view iv[2];
   memset(iv, 0, sizeof(iv));
   unsigned nimg = 0;
   if (img) {
      iv[1].resource = img;
      iv[1].format = img->format;
      iv[1].access = iv[1].shader_access = PIPE_IMAGE_ACCESS_READ_WRITE;
      nimg = 2;
   }
   pctx->set_shader_images(pctx, PIPE_SHADER_COMPUTE, 0, nimg, 8 - nimg, iv);
   struct pipe_sampler_view *v[3] = { NULL, NULL, NULL };
   if (tex) {
      struct pipe_sampler_view t;
      u_sampler_view_default_template(&t, tex, tex->format);
      v[2] = pctx->create_sampler_view(pctx, tex, &t);
   }
   pctx->set_sampler_views(pctx, PIPE_SHADER_COMPUTE, 0, 3, 0, false, v);
   void *s4[4] = { samp, samp, samp, samp };
   pctx->bind_sampler_states(pctx, PIPE_SHADER_COMPUTE, 0, 4, s4);
   struct pipe_grid_info g = { 0 };
   g.work_dim = 3;
   for (int i = 0; i < 3; i++) {
      g.block[i] = cs_block[i];
      g.grid[i] = cs_grid[i];
   }
   pctx->launch_grid(pctx, &g);
   for (unsigned i = 0; i < cs_again; i++)
      pctx->launch_grid(pctx, &g);
   struct pipe_fence_handle *f = NULL;
   pctx->flush(pctx, &f, 0);
   if (f) {
      screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
      screen->fence_reference(screen, &f, NULL);
   }
   uint32_t got[4] = { 0 };
   pipe_buffer_read(pctx, ssbo, 0, 16, got);
   if (img) {
      struct pipe_box box;
      struct pipe_transfer *x = NULL;
      u_box_2d(0, 0, 1, 1, &box);
      const uint32_t *p = pctx->texture_map(pctx, img, 0, PIPE_MAP_READ, &box, &x);
      if (p) {
         got[0] = p[0];
         pctx->texture_unmap(pctx, x);
      }
   }
   if (v[2])
      pipe_sampler_view_reference(&v[2], NULL);
   int ok = got[0] == want;
   fprintf(stderr, "lvmtl: cstest %s: %s (got %08x, want %08x)\n", name, ok ? "PASS" : "FAIL", got[0], want);
   return ok;
}

LVMTL_EXPORT void
lvmtl_cstest(void)
{
   LOCK;
   struct pipe_resource t = { 0 };
   t.target = PIPE_BUFFER;
   t.format = PIPE_FORMAT_R8_UNORM;
   t.width0 = 4096;
   t.height0 = t.depth0 = t.array_size = 1;
   t.bind = PIPE_BIND_SHADER_BUFFER | PIPE_BIND_CONSTANT_BUFFER;
   struct pipe_resource *ssbo = screen->resource_create(screen, &t);
   struct pipe_resource ti = { 0 };
   ti.target = PIPE_TEXTURE_2D;
   ti.format = PIPE_FORMAT_R8G8B8A8_UNORM;
   ti.width0 = ti.height0 = 4;
   ti.depth0 = ti.array_size = 1;
   ti.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_SHADER_IMAGE;
   struct pipe_resource *img = screen->resource_create(screen, &ti);
   struct pipe_resource *tex = screen->resource_create(screen, &ti);
   uint32_t texels[16];
   for (int i = 0; i < 16; i++)
      texels[i] = 0x44332211;
   struct pipe_box box;
   u_box_2d(0, 0, 4, 4, &box);
   pctx->texture_subdata(pctx, tex, 0, PIPE_MAP_WRITE, &box, texels, 16, 64);
   struct pipe_sampler_state ss = { 0 };
   ss.wrap_s = ss.wrap_t = ss.wrap_r = PIPE_TEX_WRAP_CLAMP_TO_EDGE;
   ss.min_img_filter = ss.mag_img_filter = PIPE_TEX_FILTER_NEAREST;
   ss.max_lod = 16.0f;
   void *samp = pctx->create_sampler_state(pctx, &ss);
   nir_builder b;
   int ok = ssbo && img && tex;

   if (ok) {      /* T1 */
      cs_begin(&b, "lv_t1");
      nir_store_ssbo(&b, nir_imm_int(&b, 0xdeadbeef), nir_imm_int(&b, 0), nir_imm_int(&b, 0), .write_mask = 1,
                     .align_mul = 4);
      ok = cs_run("T1 store_ssbo const slot", cs_end(&b), ssbo, NULL, NULL, samp, 0xdeadbeef);
   }
   if (ok) {      /* T2 */
      cs_begin(&b, "lv_t2");
      nir_def *slot = nir_load_ubo(&b, 1, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 4, .range = ~0);
      nir_store_ssbo(&b, nir_imm_int(&b, 0x12345678), slot, nir_imm_int(&b, 0), .write_mask = 1, .align_mul = 4);
      ok = cs_run("T2 store_ssbo slot from UBO", cs_end(&b), ssbo, NULL, NULL, samp, 0x12345678);
   }
   if (ok) {      /* T3 */
      cs_begin(&b, "lv_t3");
      nir_ssbo_atomic(&b, 32, nir_imm_int(&b, 0), nir_imm_int(&b, 0), nir_imm_int(&b, 0x0f0f0f0f),
                      .atomic_op = nir_atomic_op_ior);
      ok = cs_run("T3 atomic or", cs_end(&b), ssbo, NULL, NULL, samp, 0x0f0f0f0f);
   }
   if (ok) {      /* T4 */
      cs_begin(&b, "lv_t4");
      nir_def *zero = nir_imm_int(&b, 0);
      nir_image_store(&b, nir_imm_int(&b, 1), nir_vec4(&b, zero, zero, zero, zero), nir_undef(&b, 1, 32),
                      nir_imm_vec4(&b, 1.0f, 0.0f, 0.0f, 1.0f), zero, .image_dim = GLSL_SAMPLER_DIM_2D,
                      .format = PIPE_FORMAT_NONE, .src_type = nir_type_float32);
      ok = cs_run("T4 image store", cs_end(&b), ssbo, img, NULL, samp, 0xff0000ff);
   }
   if (ok) {      /* T5 */
      cs_begin(&b, "lv_t5");
      nir_tex_instr *tx = nir_tex_instr_create(b.shader, 2);
      tx->op = nir_texop_txl;
      tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
      tx->dest_type = nir_type_float32;
      tx->coord_components = 2;
      tx->texture_index = 2;
      tx->sampler_index = 3;
      tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, nir_imm_vec2(&b, 0.5f, 0.5f));
      tx->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_float(&b, 0.0f));
      nir_def_init(&tx->instr, &tx->def, 4, 32);
      nir_builder_instr_insert(&b, &tx->instr);
      nir_def *r = nir_f2u32(&b, nir_fmul_imm(&b, nir_channel(&b, &tx->def, 0), 255.0f));
      nir_store_ssbo(&b, r, nir_imm_int(&b, 0), nir_imm_int(&b, 0), .write_mask = 1, .align_mul = 4);
      ok = cs_run("T5 texture fetch", cs_end(&b), ssbo, NULL, tex, samp, 0x11);
   }
   /* T6-T8: as the MPS kernel that faulted (block 32x4, grid 9x23; BGRA image 281x91, R8 texture 281x609) */
   struct pipe_resource *big = NULL, *img2 = NULL, *tex2 = NULL;
   if (ok) {
      t.width0 = 9 * 23 * 128 * 4;
      big = screen->resource_create(screen, &t);
      ti.format = PIPE_FORMAT_B8G8R8A8_UNORM;
      ti.width0 = 281;
      ti.height0 = 91;
      img2 = screen->resource_create(screen, &ti);
      ti.format = PIPE_FORMAT_R8_UNORM;
      ti.width0 = 281;
      ti.height0 = 609;
      ti.bind = PIPE_BIND_SAMPLER_VIEW | PIPE_BIND_RENDER_TARGET;
      tex2 = screen->resource_create(screen, &ti);
      cs_block[0] = 32; cs_block[1] = 4; cs_block[2] = 1;
      cs_grid[0] = 9; cs_grid[1] = 23; cs_grid[2] = 1;
      ok = big && img2 && tex2;
   }
   if (ok) {      /* T6: every thread writes its slot of a big SSBO */
      nir_shader *sh = cs_begin(&b, "lv_t6");
      sh->info.workgroup_size[0] = 32;
      sh->info.workgroup_size[1] = 4;
      nir_def *id = nir_load_global_invocation_id(&b, 32);
      nir_def *i = nir_iadd(&b, nir_channel(&b, id, 0), nir_imul_imm(&b, nir_channel(&b, id, 1), 9 * 32));
      nir_store_ssbo(&b, nir_iadd_imm(&b, i, 0x1000), nir_imm_int(&b, 0), nir_ishl_imm(&b, i, 2), .write_mask = 1,
                     .align_mul = 4);
      ok = cs_run("T6 32x4 groups x 9x23, big SSBO", cs_end(&b), big, NULL, NULL, samp, 0x1000);
   }
   if (ok) {      /* T7: every thread writes its pixel of a 281x91 BGRA image (guarded as MPS) */
      nir_shader *sh = cs_begin(&b, "lv_t7");
      sh->info.workgroup_size[0] = 32;
      sh->info.workgroup_size[1] = 4;
      nir_def *id = nir_load_global_invocation_id(&b, 32);
      nir_def *x = nir_channel(&b, id, 0), *y = nir_channel(&b, id, 1);
      nir_push_if(&b, nir_iand(&b, nir_ult_imm(&b, x, 281), nir_ult_imm(&b, y, 91)));
      nir_image_store(&b, nir_imm_int(&b, 1), nir_vec4(&b, x, y, nir_imm_int(&b, 0), nir_imm_int(&b, 0)),
                      nir_undef(&b, 1, 32), nir_imm_vec4(&b, 0.0f, 1.0f, 0.0f, 1.0f), nir_imm_int(&b, 0),
                      .image_dim = GLSL_SAMPLER_DIM_2D, .format = PIPE_FORMAT_NONE, .src_type = nir_type_float32);
      nir_pop_if(&b, NULL);
      ok = cs_run("T7 big BGRA image store", cs_end(&b), big, img2, NULL, samp, 0xff00ff00);
   }
   if (ok) {      /* T8: every thread samples a 281x609 R8 texture (made as a render target) into the SSBO */
      nir_shader *sh = cs_begin(&b, "lv_t8");
      sh->info.workgroup_size[0] = 32;
      sh->info.workgroup_size[1] = 4;
      nir_def *id = nir_load_global_invocation_id(&b, 32);
      nir_def *i = nir_iadd(&b, nir_channel(&b, id, 0), nir_imul_imm(&b, nir_channel(&b, id, 1), 9 * 32));
      nir_def *uv = nir_fmul(&b, nir_u2f32(&b, nir_trim_vector(&b, id, 2)), nir_imm_vec2(&b, 1.0f / 281, 1.0f / 609));
      nir_tex_instr *tx = nir_tex_instr_create(b.shader, 2);
      tx->op = nir_texop_txl;
      tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
      tx->dest_type = nir_type_float32;
      tx->coord_components = 2;
      tx->texture_index = 2;
      tx->sampler_index = 3;
      tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, uv);
      tx->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_float(&b, 0.0f));
      nir_def_init(&tx->instr, &tx->def, 4, 32);
      nir_builder_instr_insert(&b, &tx->instr);
      nir_def *r = nir_iadd_imm(&b, nir_f2u32(&b, nir_fmul_imm(&b, nir_channel(&b, &tx->def, 0), 255.0f)), 0x77);
      nir_store_ssbo(&b, r, nir_imm_int(&b, 0), nir_ishl_imm(&b, i, 2), .write_mask = 1, .align_mul = 4);
      ok = cs_run("T8 sample 281x609 R8 render target", cs_end(&b), big, NULL, tex2, samp, 0x77);
   }
   cs_block[0] = cs_block[1] = cs_block[2] = 1;
   cs_grid[0] = cs_grid[1] = cs_grid[2] = 1;
   if (ok) {      /* T10: a value read from the UBO (not 0) into the SSBO */
      cs_ubo[0] = 0x0000abcd;
      cs_begin(&b, "lv_t10");
      nir_def *v = nir_load_ubo(&b, 1, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 4, .range = ~0);
      nir_store_ssbo(&b, v, nir_imm_int(&b, 0), nir_imm_int(&b, 0), .write_mask = 1, .align_mul = 4);
      ok = cs_run("T10 UBO value into the SSBO", cs_end(&b), ssbo, NULL, NULL, samp, 0x0000abcd);
   }
   if (ok) {      /* T11: as Pride's setup: a 64-bit pointer from the UBO (slot 0, offset 16) + 64-bit maths, then a store */
      cs_ubo[0] = 16;
      cs_ubo[1] = 0;
      cs_begin(&b, "lv_t11");
      nir_def *u = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 8, .range = ~0);
      nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
      nir_def *gid = nir_channel(&b, nir_load_workgroup_id(&b), 0);
      nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
      nir_store_ssbo(&b, nir_imm_int(&b, 0x5a5a5a5a), nir_unpack_64_2x32_split_y(&b, addr),
                     nir_unpack_64_2x32_split_x(&b, addr), .write_mask = 1, .align_mul = 4);
      /* (cs_run checks word 0: copy word 4 there in a second store from the same address maths, offset -16) */
      nir_def *back = nir_iadd(&b, addr, nir_imm_int64(&b, -16));
      nir_store_ssbo(&b, nir_imm_int(&b, 0x5a5a5a5a), nir_unpack_64_2x32_split_y(&b, back),
                     nir_unpack_64_2x32_split_x(&b, back), .write_mask = 1, .align_mul = 4);
      ok = cs_run("T11 64-bit pointer from the UBO", cs_end(&b), ssbo, NULL, NULL, samp, 0x5a5a5a5a);
   }
   if (ok && big) {   /* T14: as setup with many threads: ptr from the UBO + u64(wg.x*32 + local.x) * 40, 64 groups */
      cs_ubo[0] = 0;
      cs_ubo[1] = 0;
      cs_block[0] = 32;
      cs_grid[0] = 64;
      nir_shader *sh = cs_begin(&b, "lv_t14");
      sh->info.workgroup_size[0] = 32;
      nir_def *u = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 8, .range = ~0);
      nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
      nir_def *gid = nir_iadd(&b, nir_ishl_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 5),
                              nir_channel(&b, nir_load_local_invocation_id(&b), 0));
      nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
      nir_store_ssbo(&b, nir_iadd_imm(&b, gid, 1), nir_unpack_64_2x32_split_y(&b, addr),
                     nir_unpack_64_2x32_split_x(&b, addr), .write_mask = 1, .align_mul = 4);
      uint32_t *all = calloc(2048, 40);
      if (all)
         pipe_buffer_write(pctx, big, 0, 2048 * 40, all);   /* T6 left its numbers there */
      ok = cs_run("T14 2048 threads, 64-bit address maths", cs_end(&b), big, NULL, NULL, samp, 1);
      if (all) {
         pipe_buffer_read(pctx, big, 0, 2048 * 40, all);
         unsigned good = 0, nz = 0, firstbad = ~0u;
         for (unsigned i = 0; i < 2048 * 10; i++) {
            nz += all[i] != 0;
            if (i % 10 == 0 && all[i] == i / 10 + 1)
               good++;
            else if (i % 10 == 0 && firstbad == ~0u)
               firstbad = i / 10;
         }
         fprintf(stderr, "lvmtl: cstest T14 %u/2048 threads right, %u nonzero words, first wrong thread %d (%08x)\n",
                 good, nz, (int)firstbad, firstbad < 2048 ? all[firstbad * 10] : 0);
         ok = ok && good == 2048;
         free(all);
      }
      cs_block[0] = 1;
      cs_grid[0] = 1;
   }
   /*
    * T15-T17: what Pride's setup does beyond T14 (setup writes nothing): T15 also reads a word of an SSBO (ldgb) through
    * a pointer from the UBO; T16 = T15 through lvmtl_dispatch with two buffers (particles + params, ptrs 0 and 1<<32,
    * as setup); T17 = T14 with a long program (setup: 734 instructions).
    */
   uint32_t *zero = calloc(2048, 40);
   if (ok && big && zero) {
      const uint32_t hundred = 0x100;
      pipe_buffer_write(pctx, big, 0, 2048 * 40, zero);
      pipe_buffer_write(pctx, big, 100000, 4, &hundred);
      cs_ubo[0] = 0;
      cs_ubo[1] = 0;
      cs_block[0] = 32;
      cs_grid[0] = 64;
      nir_shader *sh = cs_begin(&b, "lv_t15");
      sh->info.workgroup_size[0] = 32;
      nir_def *u = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 8, .range = ~0);
      nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
      nir_def *pa = nir_iadd(&b, ptr, nir_imm_int64(&b, 100000));
      nir_def *ld = nir_load_ssbo(&b, 1, 32, nir_unpack_64_2x32_split_y(&b, pa), nir_unpack_64_2x32_split_x(&b, pa),
                                  .align_mul = 4);
      nir_def *gid = nir_iadd(&b, nir_ishl_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 5),
                              nir_channel(&b, nir_load_local_invocation_id(&b), 0));
      nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
      nir_store_ssbo(&b, nir_iadd(&b, gid, ld), nir_unpack_64_2x32_split_y(&b, addr),
                     nir_unpack_64_2x32_split_x(&b, addr), .write_mask = 1, .align_mul = 4);
      cs_run("T15 ldgb through a UBO pointer", cs_end(&b), big, NULL, NULL, samp, 0x100);
      ok = cs_count("T15", big, 0x100);
   }
   if (ok && big && zero) {   /* T16: setup's shape through dispatch_locked: params (0x100 at +8) in a second buffer */
      struct pipe_resource tp = t;
      tp.width0 = 16384;
      struct pipe_resource *pr = screen->resource_create(screen, &tp);
      void *cso = NULL;
      if (pr) {
         const uint32_t params[4] = { 0x43bb8000, 0x444b0000, 0x100, 64 };
         pipe_buffer_write(pctx, pr, 0, 16, params);
         pipe_buffer_write(pctx, big, 0, 2048 * 40, zero);
         nir_shader *sh = cs_begin(&b, "lv_t16");
         sh->info.workgroup_size[0] = 32;
         nir_def *u = nir_load_ubo(&b, 4, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 16, .range = ~0);
         nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
         nir_def *pp = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 2), nir_channel(&b, u, 3));
         nir_def *pa = nir_iadd(&b, pp, nir_imm_int64(&b, 8));
         nir_def *ld = nir_load_ssbo(&b, 1, 32, nir_unpack_64_2x32_split_y(&b, pa), nir_unpack_64_2x32_split_x(&b, pa),
                                     .align_mul = 8);
         nir_def *gid = nir_iadd(&b, nir_ishl_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 5),
                                 nir_channel(&b, nir_load_local_invocation_id(&b), 0));
         nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
         nir_store_ssbo(&b, nir_iadd(&b, gid, ld), nir_unpack_64_2x32_split_y(&b, addr),
                        nir_unpack_64_2x32_split_x(&b, addr), .write_mask = 1, .align_mul = 4);
         cso = cs_end(&b);
      }
      if (cso) {
         struct lvmtl_res r0 = { .pr = big }, r1 = { .pr = pr };
         struct lvmtl_dispatch d;
         memset(&d, 0, sizeof(d));
         d.cs.shader = cso;
         d.cs.nbuf = 2;
         d.cs.ptr[0] = 0;
         d.cs.ptr[1] = 1ull << 32;
         d.ssbo[0] = &r0;
         d.ssbo[1] = &r1;
         d.nssbo = 2;
         d.grid[0] = 64;
         d.grid[1] = d.grid[2] = 1;
         d.block[0] = 32;
         d.block[1] = d.block[2] = 1;
         dispatch_locked(&d);
         struct pipe_fence_handle *f = NULL;
         pctx->flush(pctx, &f, 0);
         if (f) {
            screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
            screen->fence_reference(screen, &f, NULL);
         }
         ok = cs_count("T16 setup's shape through lvmtl_dispatch", big, 0x100);
         pctx->delete_compute_state(pctx, cso);
      } else {
         ok = 0;
      }
      pipe_resource_reference(&pr, NULL);
   }
   if (ok && big && zero) {   /* T17: T14 with a long program: 200 rounds of a hash into word 1 */
      pipe_buffer_write(pctx, big, 0, 2048 * 40, zero);
      nir_shader *sh = cs_begin(&b, "lv_t17");
      sh->info.workgroup_size[0] = 32;
      nir_def *u = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 8, .range = ~0);
      nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
      nir_def *gid = nir_iadd(&b, nir_ishl_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 5),
                              nir_channel(&b, nir_load_local_invocation_id(&b), 0));
      nir_def *h = gid;
      for (int k = 0; k < 200; k++)
         h = nir_ixor(&b, nir_imul_imm(&b, h, 0x27d4eb2d + k), nir_ushr_imm(&b, h, 15));
      nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
      nir_store_ssbo(&b, nir_iadd_imm(&b, gid, 1), nir_unpack_64_2x32_split_y(&b, addr),
                     nir_unpack_64_2x32_split_x(&b, addr), .write_mask = 1, .align_mul = 4);
      nir_def *a4 = nir_iadd(&b, addr, nir_imm_int64(&b, 4));
      nir_store_ssbo(&b, h, nir_unpack_64_2x32_split_y(&b, a4), nir_unpack_64_2x32_split_x(&b, a4), .write_mask = 1,
                     .align_mul = 4);
      cs_run("T17 long program", cs_end(&b), big, NULL, NULL, samp, 1);
      ok = cs_count("T17", big, 1);
   }
   /* (hangs the GPU with the orders tried so far, and three hangs in a row took the phone down: only on request,
    *  lv_metal_atomic=N tests source order N - 1) */
   if (cs_atomic_test && ok && big && zero) {
      unsigned add = 1 + 0x1000 * ir3_lv_atomic_order;
      /*
       * T18: setup's 16-bit stores (lowered to atomic and + atomic or on the 32-bit word, sharing one offset pair):
       * 2048 threads, slot and offset from 64-bit maths on a UBO pointer (setup hangs the GPU, FAR 0x1d70affff0300)
       */
      pipe_buffer_write(pctx, big, 0, 2048 * 40, zero);
      nir_shader *sh = cs_begin(&b, "lv_t18");
      sh->info.workgroup_size[0] = 32;
      nir_def *u = nir_load_ubo(&b, 2, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 8, .range = ~0);
      nir_def *ptr = nir_pack_64_2x32_split(&b, nir_channel(&b, u, 0), nir_channel(&b, u, 1));
      nir_def *gid = nir_iadd(&b, nir_ishl_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 5),
                              nir_channel(&b, nir_load_local_invocation_id(&b), 0));
      nir_def *addr = nir_iadd(&b, ptr, nir_imul(&b, nir_u2u64(&b, gid), nir_imm_int64(&b, 40)));
      nir_def *hi = nir_unpack_64_2x32_split_y(&b, addr), *lo = nir_unpack_64_2x32_split_x(&b, addr);
      nir_ssbo_atomic(&b, 32, hi, lo, nir_imm_int(&b, (int)0xffff0000), .atomic_op = nir_atomic_op_iand);
      nir_ssbo_atomic(&b, 32, hi, lo, nir_iand_imm(&b, nir_iadd_imm(&b, gid, add), 0xffff),
                      .atomic_op = nir_atomic_op_ior);
      char nm[64];
      snprintf(nm, sizeof(nm), "T18 atomic and + or, source order %d", ir3_lv_atomic_order);
      cs_run(nm, cs_end(&b), big, NULL, NULL, samp, add);
      ok = cs_count(nm, big, add);
   }
   /*
    * T19: ASTC decoding (CoreAnimation's ASTC snapshots come out tinted purple, PosterBoard's gallery needs ASTC):
    * void-extent 4x4 blocks of known colours, fetched and packed as RGBA8 - the decoded value and the channel order.
    * A void-extent block: bits 0-8 0x1fc, bit 9 LDR, 10-11 set, the extents all ones, RGBA as UNORM16 in bits 64-127.
    */
   if (big) {
      const uint16_t colours[3][4] = { { 0xffff, 0x8000, 0x4000, 0xffff }, { 0xffff, 0xffff, 0xffff, 0xffff },
                                       { 0xf2f2, 0xf2f2, 0xf7f7, 0xffff } };
      for (int c = 0; c < 3; c++) {
         struct pipe_resource ta = ti;
         ta.format = PIPE_FORMAT_ASTC_4x4;
         ta.width0 = ta.height0 = 4;      /* one block: the template is T8's 281x609 here, whose centre was never written */
         ta.bind = PIPE_BIND_SAMPLER_VIEW;
         struct pipe_resource *astc = screen->is_format_supported(screen, ta.format, ta.target, 0, 0, ta.bind) ?
            screen->resource_create(screen, &ta) : NULL;
         if (!astc) {
            fprintf(stderr, "lvmtl: cstest T19 ASTC: not supported\n");
            break;
         }
         uint64_t blk[2];
         blk[0] = 0xfffffffffffffdfcull;
         blk[1] = (uint64_t)colours[c][0] | (uint64_t)colours[c][1] << 16 | (uint64_t)colours[c][2] << 32 |
                  (uint64_t)colours[c][3] << 48;
         struct pipe_box ab;
         u_box_2d(0, 0, 4, 4, &ab);
         pctx->texture_subdata(pctx, astc, 0, PIPE_MAP_WRITE, &ab, blk, 16, 16);
         cs_begin(&b, "lv_t19");
         nir_tex_instr *tx = nir_tex_instr_create(b.shader, 2);
         tx->op = nir_texop_txl;
         tx->sampler_dim = GLSL_SAMPLER_DIM_2D;
         tx->dest_type = nir_type_float32;
         tx->coord_components = 2;
         tx->texture_index = 2;
         tx->sampler_index = 3;
         tx->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, nir_imm_vec2(&b, 0.5f, 0.5f));
         tx->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_float(&b, 0.0f));
         nir_def_init(&tx->instr, &tx->def, 4, 32);
         nir_builder_instr_insert(&b, &tx->instr);
         nir_store_ssbo(&b, nir_pack_unorm_4x8(&b, &tx->def), nir_imm_int(&b, 0), nir_imm_int(&b, 0), .write_mask = 1,
                        .align_mul = 4);
         uint32_t want = (uint32_t)(colours[c][0] >> 8) | (uint32_t)(colours[c][1] >> 8) << 8 |
                         (uint32_t)(colours[c][2] >> 8) << 16 | (uint32_t)(colours[c][3] >> 8) << 24;
         char nm[64];
         snprintf(nm, sizeof(nm), "T19 ASTC void-extent colour %d (RGBA8, R low)", c);
         cs_run(nm, cs_end(&b), ssbo, NULL, astc, samp, want);
         pipe_resource_reference(&astc, NULL);
      }
   }
   free(zero);
   cs_block[0] = 1;
   cs_grid[0] = 1;
   memset(cs_ubo, 0, sizeof(cs_ubo));
   if (ok) {      /* T13: T1 into a buffer made as LVMetal's (persistent + coherent, mapped all the time) */
      struct pipe_resource tp = t;
      tp.width0 = 16384;
      tp.flags = PIPE_RESOURCE_FLAG_MAP_PERSISTENT | PIPE_RESOURCE_FLAG_MAP_COHERENT;
      tp.bind |= PIPE_BIND_VERTEX_BUFFER | PIPE_BIND_INDEX_BUFFER;
      struct pipe_resource *pb = screen->resource_create(screen, &tp);
      struct pipe_transfer *px = NULL;
      uint32_t *pm = pb ? pipe_buffer_map(pctx, pb, PIPE_MAP_READ | PIPE_MAP_WRITE | PIPE_MAP_PERSISTENT |
                                          PIPE_MAP_COHERENT | PIPE_MAP_UNSYNCHRONIZED, &px) : NULL;
      if (pm) {
         memset(pm, 0, 16384);
         cs_begin(&b, "lv_t13");
         nir_store_ssbo(&b, nir_imm_int(&b, 0x13131313), nir_imm_int(&b, 0), nir_imm_int(&b, 0), .write_mask = 1,
                        .align_mul = 4);
         ok = cs_run("T13 store into a persistent mapped buffer", cs_end(&b), pb, NULL, NULL, samp, 0x13131313);
         fprintf(stderr, "lvmtl: cstest T13 CPU view of the persistent map: %08x\n", pm[0]);
         pipe_buffer_unmap(pctx, px);
      }
      pipe_resource_reference(&pb, NULL);
   }
   /*
    * T21 (before T20, which may hang): the size of a written texture asked in a kernel (ir3 getsize on the image's
    * texture state; so far only fragment functions asked a size, of sampled textures). The NRF pyramid kernel
    * compares its position with the output's size before it writes: a size of 0 would make it write nothing.
    * One thread writes (width - 256, height) / 255 of T7's 281x91 BGRA image into its first pixel: 25, 91.
    */
   if (ok && img2) {
      cs_begin(&b, "lv_t21");
      nir_def *zero = nir_imm_int(&b, 0);
      nir_def *size = nir_image_size(&b, 2, 32, nir_imm_int(&b, 1), zero, .image_dim = GLSL_SAMPLER_DIM_2D,
                                     .format = PIPE_FORMAT_NONE);
      nir_def *w = nir_fmul_imm(&b, nir_i2f32(&b, nir_iadd_imm(&b, nir_channel(&b, size, 0), -256)), 1.0 / 255);
      nir_def *h = nir_fmul_imm(&b, nir_i2f32(&b, nir_channel(&b, size, 1)), 1.0 / 255);
      nir_image_store(&b, nir_imm_int(&b, 1), nir_vec4(&b, zero, zero, zero, zero), nir_undef(&b, 1, 32),
                      nir_vec4(&b, w, h, nir_imm_float(&b, 0.0f), nir_imm_float(&b, 1.0f)), zero,
                      .image_dim = GLSL_SAMPLER_DIM_2D, .format = PIPE_FORMAT_NONE, .src_type = nir_type_float32);
      ok = cs_run("T21 size of a written texture", cs_end(&b), ssbo, img2, NULL, samp, 0xff195b00);
   }
   /*
    * T20: threadgroup memory (ir3 stl / ldl) and the threadgroup barrier, which no kernel run so far has used
    * (Metal threadgroup variables; a kernel imageblock would need them if its threads read each other's elements).
    * 2048 threads in groups of 32, 64 and 128: each stores its neighbour's number (thread x ^ 1 of the group) into the
    * neighbour's word of the group's memory, all meet at the barrier, then each copies its own word - written by
    * the neighbour - into its record (ir3: stl.u32, fence.l.r.w, bar.g.l, ldl.u32). Last on purpose: a hang here
    * costs one GPU reset and no other test.
    */
   /* threads of a group, and where its words are: the far end of 16 KB shows whether groups share memory */
   static const struct { const char *name; unsigned n, at; } t20[] = {
      { "T20 32 threads", 32, 0 }, { "T20 64 threads", 64, 0 }, { "T20 64 threads, 16 KB", 64, 16384 - 256 },
      { "T20 128 threads", 128, 0 }, { "T20 128 threads, 16 KB", 128, 16384 - 512 },
   };
   for (unsigned t = 0; t < ARRAY_SIZE(t20) && big; t++) {
      uint32_t *clear = calloc(2048, 40);
      if (!clear)
         break;
      pipe_buffer_write(pctx, big, 0, 2048 * 40, clear);
      free(clear);
      cs_block[0] = t20[t].n;
      cs_grid[0] = 2048 / t20[t].n;
      nir_shader *sh = cs_begin(&b, "lv_t20");
      sh->info.workgroup_size[0] = t20[t].n;
      sh->info.shared_size = t20[t].at + t20[t].n * 4;
      nir_def *first = nir_imul_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), t20[t].n);
      nir_def *x = nir_channel(&b, nir_load_local_invocation_id(&b), 0);
      nir_def *other = nir_ixor(&b, x, nir_imm_int(&b, 1));
      nir_store_shared(&b, nir_iadd_imm(&b, nir_iadd(&b, first, other), 0x2000), nir_iadd_imm(&b, nir_ishl_imm(&b, other, 2), t20[t].at),
                       .write_mask = 1, .align_mul = 4);
      nir_barrier(&b, .execution_scope = SCOPE_WORKGROUP, .memory_scope = SCOPE_WORKGROUP,
                  .memory_semantics = NIR_MEMORY_ACQ_REL, .memory_modes = nir_var_mem_shared);
      nir_def *v = nir_load_shared(&b, 1, 32, nir_iadd_imm(&b, nir_ishl_imm(&b, x, 2), t20[t].at), .align_mul = 4);
      nir_store_ssbo(&b, v, nir_imm_int(&b, 0), nir_imul_imm(&b, nir_iadd(&b, first, x), 40), .write_mask = 1,
                     .align_mul = 4);
      cs_run(t20[t].name, cs_end(&b), big, NULL, NULL, samp, 0x2000);
      cs_count(t20[t].name, big, 0x2000);
      cs_block[0] = 1;
      cs_grid[0] = 1;
   }
   /*
    * T24: groups of 32 threads that use the far end of 16 KB for a while: each keeps its number there over 600 rounds
    * of arithmetic and a barrier. With the size told to the GPU too small (fd5_lv_shared 1, as Mesa had it) and right.
    */
   extern int fd5_lv_shared;
   for (int wrong = 1; wrong >= 0 && big; wrong--) {
      uint32_t *clear = calloc(2048, 40);
      if (!clear)
         break;
      pipe_buffer_write(pctx, big, 0, 2048 * 40, clear);
      free(clear);
      cs_block[0] = 32;
      cs_grid[0] = 2048 / 32;
      nir_shader *sh = cs_begin(&b, "lv_t24");
      sh->info.workgroup_size[0] = 32;
      sh->info.shared_size = 16384;
      nir_def *x = nir_channel(&b, nir_load_local_invocation_id(&b), 0);
      nir_def *me = nir_iadd(&b, nir_imul_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), 32), x);
      nir_def *at = nir_iadd_imm(&b, nir_ishl_imm(&b, x, 2), 16384 - 128);
      nir_store_shared(&b, nir_iadd_imm(&b, me, 0x2000), at, .write_mask = 1, .align_mul = 4);
      nir_def *h = me;
      for (unsigned k = 0; k < 600; k++)
         h = nir_ixor(&b, nir_imul_imm(&b, h, 0x27d4eb2d + k), nir_ushr_imm(&b, h, 15));
      nir_store_ssbo(&b, h, nir_imm_int(&b, 0), nir_iadd_imm(&b, nir_imul_imm(&b, me, 40), 4), .write_mask = 1, .align_mul = 4);
      nir_barrier(&b, .execution_scope = SCOPE_WORKGROUP, .memory_scope = SCOPE_WORKGROUP,
                  .memory_semantics = NIR_MEMORY_ACQ_REL, .memory_modes = nir_var_mem_shared | nir_var_mem_ssbo);
      nir_store_ssbo(&b, nir_load_shared(&b, 1, 32, at, .align_mul = 4), nir_imm_int(&b, 0), nir_imul_imm(&b, me, 40),
                     .write_mask = 1, .align_mul = 4);
      const char *name = wrong ? "T24 16 KB a group, 2 told" : "T24 16 KB a group";
      fd5_lv_shared = wrong;
      const int64_t t0 = os_time_get_nano();
      cs_run(name, cs_end(&b), big, NULL, NULL, samp, 0x2000);
      fprintf(stderr, "lvmtl: cstest %s: %lld us\n", name, (long long)(os_time_get_nano() - t0) / 1000);
      cs_count(name, big, 0x2000);
      fd5_lv_shared = 0;
      cs_block[0] = 1;
      cs_grid[0] = 1;
   }
   /*
    * T22: T20's 128 threads with what the network and pyramid kernels have besides, one thing at a time:
    * 1 half4 values (stl.u16 x 4), 2 a branch that splits the threads between the barriers, 4 a loop around them,
    * 8 a program longer than the 512 instructions loaded ahead, 16 six dispatches behind one another
    */
   /* and T23: many values live across the barrier (32), which hang when the threads do not all fit the registers */
   static const struct { const char *name; unsigned how, rounds, threads; } t22[] = {
      { "T22 half4", 1, 0, 128 }, { "T22 branch", 2, 0, 128 }, { "T22 loop", 4, 0, 128 },
      { "T22 six dispatches", 16, 0, 128 }, { "T22 half4 branch loop", 7, 0, 128 },
      { "T23 long", 8, 300, 128 }, { "T23 long, 64 threads", 8, 300, 64 }, { "T23 many registers", 32, 80, 128 },
      { "T23 many registers, 64 threads", 32, 150, 64 },
   };
   for (unsigned t = 0; t < ARRAY_SIZE(t22) && big; t++) {
      const unsigned how = t22[t].how;
      uint32_t *clear = calloc(2048, 40);
      if (!clear)
         break;
      pipe_buffer_write(pctx, big, 0, 2048 * 40, clear);
      free(clear);
      const unsigned threads = t22[t].threads;
      cs_block[0] = threads;
      cs_grid[0] = 2048 / threads;
      cs_ubo[2] = 3;
      nir_shader *sh = cs_begin(&b, "lv_t22");
      sh->info.workgroup_size[0] = threads;
      sh->info.shared_size = threads * 8;
      nir_def *u = nir_load_ubo(&b, 4, 32, nir_imm_int(&b, 1), nir_imm_int(&b, 0), .align_mul = 16, .range = ~0);
      nir_def *first = nir_imul_imm(&b, nir_channel(&b, nir_load_workgroup_id(&b), 0), threads);
      nir_def *x = nir_channel(&b, nir_load_local_invocation_id(&b), 0);
      nir_def *other = nir_ixor(&b, x, nir_imm_int(&b, 1));
      nir_def *give = nir_iadd_imm(&b, nir_iadd(&b, first, other), 0x2000);
      nir_def *rec = nir_imul_imm(&b, nir_iadd(&b, first, x), 40);
      nir_variable *n = nir_local_variable_create(b.impl, glsl_uint_type(), "n");
      nir_variable *got = nir_local_variable_create(b.impl, glsl_uint_type(), "got");
      nir_store_var(&b, n, nir_imm_int(&b, 0), 1);
      nir_def *many[160];
      for (unsigned k = 0; how & 32 && k < t22[t].rounds; k++)
         many[k] = nir_ixor(&b, nir_imul_imm(&b, nir_iadd_imm(&b, rec, k), 0x1003 + k), nir_channel(&b, u, 0));
      nir_loop *loop = how & 4 ? nir_push_loop(&b) : NULL;
      if (how & 1) {
         nir_def *h = nir_u2u16(&b, give);
         nir_store_shared(&b, nir_vec4(&b, h, h, h, h), nir_ishl_imm(&b, other, 3), .write_mask = 0xf, .align_mul = 8);
      } else {
         nir_store_shared(&b, give, nir_ishl_imm(&b, other, 3), .write_mask = 1, .align_mul = 4);
      }
      nir_barrier(&b, .execution_scope = SCOPE_WORKGROUP, .memory_scope = SCOPE_WORKGROUP,
                  .memory_semantics = NIR_MEMORY_ACQ_REL, .memory_modes = nir_var_mem_shared);
      nir_def *v = how & 1 ? nir_u2u32(&b, nir_channel(&b, nir_load_shared(&b, 4, 16, nir_ishl_imm(&b, x, 3), .align_mul = 8), 3))
                           : nir_load_shared(&b, 1, 32, nir_ishl_imm(&b, x, 3), .align_mul = 4);
      nir_store_var(&b, got, v, 1);
      if (how & 8) {
         nir_def *h = v;
         for (unsigned k = 0; k < t22[t].rounds; k++)
            h = nir_ixor(&b, nir_imul_imm(&b, h, 0x27d4eb2d + k), nir_ushr_imm(&b, h, 15));
         nir_store_ssbo(&b, h, nir_imm_int(&b, 0), nir_iadd_imm(&b, rec, 4), .write_mask = 1, .align_mul = 4);
      }
      if (how & 32) {
         nir_def *h = v;
         for (unsigned k = 0; k < t22[t].rounds; k++)
            h = nir_iadd(&b, nir_ushr_imm(&b, h, 1), many[k]);
         nir_store_ssbo(&b, h, nir_imm_int(&b, 0), nir_iadd_imm(&b, rec, 4), .write_mask = 1, .align_mul = 4);
      }
      if (how & 2) {
         nir_push_if(&b, nir_ult_imm(&b, x, 26));
         nir_store_ssbo(&b, nir_imm_int(&b, 7), nir_imm_int(&b, 0), nir_iadd_imm(&b, rec, 8), .write_mask = 1, .align_mul = 4);
         nir_pop_if(&b, NULL);
      }
      nir_barrier(&b, .execution_scope = SCOPE_WORKGROUP, .memory_scope = SCOPE_WORKGROUP,
                  .memory_semantics = NIR_MEMORY_ACQ_REL, .memory_modes = nir_var_mem_shared);
      if (loop) {
         nir_store_var(&b, n, nir_iadd_imm(&b, nir_load_var(&b, n), 1), 1);
         nir_break_if(&b, nir_uge(&b, nir_load_var(&b, n), nir_channel(&b, u, 2)));
         nir_pop_loop(&b, loop);
      }
      nir_store_ssbo(&b, nir_load_var(&b, got), nir_imm_int(&b, 0), rec, .write_mask = 1, .align_mul = 4);
      NIR_PASS_V(sh, nir_lower_vars_to_ssa);
      cs_again = how & 16 ? 5 : 0;
      cs_run(t22[t].name, cs_end(&b), big, NULL, NULL, samp, 0x2000);
      cs_count(t22[t].name, big, 0x2000);
      cs_again = 0;
      cs_block[0] = 1;
      cs_grid[0] = 1;
   }
   pipe_resource_reference(&big, NULL);
   pipe_resource_reference(&img2, NULL);
   pipe_resource_reference(&tex2, NULL);
   fprintf(stderr, "lvmtl: cstest done\n");
   pctx->delete_sampler_state(pctx, samp);
   pipe_resource_reference(&ssbo, NULL);
   pipe_resource_reference(&img, NULL);
   pipe_resource_reference(&tex, NULL);
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_buffer_copy(lvmtl_res *dst, size_t dst_off, lvmtl_res *src, size_t src_off, size_t size)
{
   struct pipe_box box;
   u_box_1d(src_off, size, &box);
   LOCK;
   pctx->resource_copy_region(pctx, dst->pr, 0, dst_off, 0, 0, src->pr, 0, &box);
   buffer_shadow(dst, dst_off, src, src_off, size);
   dst->gpu_w = dst->news = true;
   UNLOCK;
}

LVMTL_EXPORT void
lvmtl_flush(int wait)
{
   struct pipe_fence_handle *f = NULL;
   LOCK;
   pctx->flush(pctx, wait ? &f : NULL, 0);
   if (f) {
      screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
      screen->fence_reference(screen, &f, NULL);
   }
   UNLOCK;
}

/* flush and hand out what to wait for with lvmtl_wait: the caller goes on at once */
LVMTL_EXPORT void *
lvmtl_flush_fence(void)
{
   struct pipe_fence_handle *f = NULL;
   LOCK;
   pctx->flush(pctx, &f, 0);
   UNLOCK;
   return f;
}

/* The driver keeps small submissions back, to join them, until somebody waits for one: hand this one to the kernel now. */
LVMTL_EXPORT void
lvmtl_submit(void *fence)
{
   if (fence)
      screen->fence_finish(screen, NULL, fence, 0);
}

LVMTL_EXPORT void
lvmtl_wait(void *fence)
{
   struct pipe_fence_handle *f = fence;
   if (f) {
      screen->fence_finish(screen, NULL, f, OS_TIMEOUT_INFINITE);
      screen->fence_reference(screen, &f, NULL);
   }
}
