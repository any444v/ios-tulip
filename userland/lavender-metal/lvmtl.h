/* lavender METAL-PLAN stage 3: the gallium (freedreno a5xx) side of LVMetal.
 * lvmtl.c is built into libOSMesa.8.dylib (the userland CI turns it into a Mesa patch); LVMetal finds these
 * functions with dlopen/dlsym (no link: without them LVMetal keeps its CPU-only path).
 * All functions take one process-wide lock: Metal command buffers commit from any thread.
 * Formats are MTLPixelFormat values; states use MTL enum values. */
#ifndef LVMTL_H
#define LVMTL_H
#include <stddef.h>
#include <stdint.h>

/* these bytes out of the CPU's caches, written back (memory the GPU reads or wrote). libsystem's sys_dcache_flush does nothing:
 * the iPhone's caches see what its GPU does, ours do not */
static inline void
lv_dcache_flush(const void *from, size_t size)
{
	uintptr_t p = (uintptr_t)from & ~(uintptr_t)63;
	const uintptr_t end = (uintptr_t)from + size;
	__asm__ volatile ("dsb ish" ::: "memory");
	for (; p < end; p += 64) {
		__asm__ volatile ("dc civac, %0" :: "r" (p) : "memory");
	}
	__asm__ volatile ("dsb sy" ::: "memory");
}

#define LVMTL_MAX_COLOR 8
#define LVMTL_MAX_BUF 16
/* SSBO slots of a draw or dispatch. The shaders say num_ssbos = 8: a5xx has the images in the same table, at num_ssbos + i,
 * and slot 17 was past what the hardware takes (run prdg). The 8 slots of the images are for buffers too where no image
 * is bound (Maps' buildings have 11 buffers in their two functions: the colour was among those left out). */
#define LVMTL_SSBO_SLOTS 8
#define LVMTL_ALL_SLOTS 16
/* the slot of the next buffer after `n` slots, `nimg` images being bound; -1: none is left */
static inline int
lvmtl_next_slot(unsigned n, unsigned nimg)
{
	if (n >= LVMTL_SSBO_SLOTS && n < LVMTL_SSBO_SLOTS + nimg) {
		n = LVMTL_SSBO_SLOTS + nimg;
	}
	return n < LVMTL_ALL_SLOTS ? (int)n : -1;
}
#define LVMTL_MAX_TEX 16
#define LVMTL_MAX_ATTR 16
#define LVMTL_MAX_VB 16             /* (WebGL gives each attribute its own buffer: 4 lost most of a scene) */

typedef struct lvmtl_res lvmtl_res;

struct lvmtl_sampler_desc {
	uint8_t s, t, r;                        /* MTLSamplerAddressMode */
	uint8_t mag, min, mip;                  /* MTLSamplerMinMagFilter, MTLSamplerMipFilter */
	uint8_t normalized, compare, aniso, border;
	float lod_min, lod_max;
};

struct lvmtl_blend_desc {
	struct {
		uint8_t enable, write_mask;     /* write_mask: MTLColorWriteMask (R 8, G 4, B 2, A 1) */
		uint8_t rgb_op, a_op;           /* MTLBlendOperation */
		uint8_t src_rgb, dst_rgb, src_a, dst_a;   /* MTLBlendFactor */
	} rt[LVMTL_MAX_COLOR];
	uint8_t alpha_to_coverage;
};

struct lvmtl_depth_desc {
	uint8_t compare, write;                 /* MTLCompareFunction (Always + no write: off) */
	struct {                                /* front and back faces */
		uint8_t on, compare;
		uint8_t fail, zfail, pass;      /* MTLStencilOperation */
		uint8_t read_mask, write_mask;
	} st[2];
};

struct lvmtl_pass {
	lvmtl_res *color[LVMTL_MAX_COLOR];
	unsigned level[LVMTL_MAX_COLOR], slice[LVMTL_MAX_COLOR];
	uint8_t load[LVMTL_MAX_COLOR];          /* MTLLoadAction: 0 don't care, 1 load, 2 clear */
	double clear[LVMTL_MAX_COLOR][4];
	lvmtl_res *depth;
	unsigned depth_level, depth_slice;
	uint8_t depth_load, stencil_load;       /* (stencil: in the depth attachment's own format, see lvmtl_texture_create) */
	double clear_depth;
	uint8_t clear_stencil;
	unsigned width, height;
};

struct lvmtl_stage {
	void *shader;                           /* lvmtl_shader_create */
	unsigned nbuf;                          /* pointer slots of the stage's argument UBO */
	uint64_t ptr[LVMTL_MAX_BUF];            /* (SSBO slot << 32) | offset, see lvmtl_draw.ssbo */
	lvmtl_res *tex[LVMTL_MAX_TEX];          /* by gallium slot (Iridium internal binding) */
	void *samp[LVMTL_MAX_TEX];              /* lvmtl_sampler_create, by gallium slot */
	unsigned ntex, nsamp;
	lvmtl_res *img[8];                      /* written textures (images), by gallium image slot */
	unsigned nimg;
};

struct lvmtl_draw {
	struct lvmtl_stage vs, fs;
	lvmtl_res *ssbo[LVMTL_ALL_SLOTS];       /* all buffers the draw reads, both stages (one SSBO space); NULL: an image's */
	unsigned nssbo;
	void *blend, *depth;                    /* lvmtl_blend_create / lvmtl_depth_create */
	uint8_t prim;                           /* MTLPrimitiveType */
	uint8_t cull, front_ccw, fill_lines;    /* cull: MTLCullMode; front_ccw: MTLWindingCounterClockwise */
	float viewport[6];                      /* x, y, w, h, znear, zfar (Metal: top-left origin) */
	int scissor[4];                         /* x, y, w, h; w == 0: none */
	float blend_color[4];
	lvmtl_res *index;                       /* NULL: not indexed */
	unsigned index_size, index_offset;
	unsigned start, count, instances, base_instance;
	int base_vertex;
	uint8_t stencil_ref[2];                 /* front, back */
	float bias, bias_slope, bias_clamp;     /* setDepthBias:slopeScale:clamp: */
	/* fbtex[n] = 1 + the fragment stage's texture slot that reads colour attachment n ([[color(n)]] as an input:
	 * no framebuffer fetch on a5xx, the slot gets a copy of the attachment made right before the draw); 0: none */
	uint8_t fbtex[LVMTL_MAX_COLOR];
	/* [[stage_in]]: the pipeline's vertex elements (lvmtl_velems_create; NULL: the vertex function fetches nothing)
	 * and the buffers they read, by lvmtl_attr.vb */
	void *velems;
	lvmtl_res *vb[LVMTL_MAX_VB];
	uint32_t vb_offset[LVMTL_MAX_VB];
	/* an indirect draw: start, count, instances and the bases are in here (as Metal's MTLDraw...IndirectArguments) */
	lvmtl_res *args;
	unsigned args_offset;
	/* setVisibilityResultMode:offset: - the samples that pass are added to the 8 bytes there (lvmtl_visible_begin) */
	lvmtl_res *visible;
	unsigned visible_offset;
};

static inline bool
lvmtl_reads_target(const struct lvmtl_draw *d)
{
	for (unsigned n = 0; n < LVMTL_MAX_COLOR; n++) {
		if (d->fbtex[n] != 0) {
			return true;
		}
	}
	return false;
}

/* one attribute of a MTLVertexDescriptor, by Metal attribute index */
struct lvmtl_attr {
	uint8_t format;                         /* MTLVertexFormat; 0: not described */
	uint8_t vb;                             /* which of lvmtl_draw.vb */
	uint16_t pad;
	uint32_t offset, stride;                /* stride 0: the same value for every vertex */
	uint32_t step;                          /* 0: per vertex; N: per N instances */
};

/* specialization constant (SPIR-V SpecId; value as its bit pattern) */
struct lvmtl_spec {
	uint32_t id, pad;
	uint64_t bits;
};

/* what a function binds: a record of the shader cache (tools/metalcache.py, format LVMC0003), or made by lvmtl_air_nir */
struct lvmc_emb {
	uint8_t s, t, r, mag, min, mip, norm, compare, aniso, border, p0, p1;   /* (MTL enum values) */
	float lod_min, lod_max;
} __attribute__((packed));

struct lvmc_rec {
	char name[64];
	uint32_t stage, nir_off, nir_size;
	uint8_t nbuf, ntex, nsamp, nemb;
	int8_t buf[16];
	struct { int16_t metal; uint8_t slot, pad; } __attribute__((packed)) tex[64];   /* metal <= -2000: function constant
	                                                            * -(metal + 2000); -(4000 + n): colour attachment n, read */
	struct { int16_t metal; uint8_t slot, emb; } __attribute__((packed)) samp[64];
	struct lvmc_emb emb[32];
	uint32_t lib;
} __attribute__((packed));

/* pseudo constants of a kernel for lvmtl_air_nir (ids 0-2: its threadgroup size, 3 + n: function constant n):
 * the length of [[threadgroup(n)]] */
#define LVMTL_SPEC_TGMEM 0x7f000000u
/* a vertex function made a kernel (a pipeline that rasterizes nothing: it is there for what it writes to buffers); its vertex
 * descriptor: ATTR + location: format | buffer << 8 | offset << 32, LAYOUT + buffer: stride | step function << 32 | step rate << 40.
 * Its groups are LVMTL_VERTEX_GROUP threads of one instance; two of its pointer slots are the draw's numbers: LVMTL_BUF_DRAW
 * first vertex | vertices << 32, + 1: base instance */
#define LVMTL_SPEC_VERTEX 0x7f010000u
#define LVMTL_SPEC_ATTR 0x7f020000u
#define LVMTL_SPEC_LAYOUT 0x7f030000u
#define LVMTL_VERTEX_GROUP 64
/* a fragment function that says what goes into stencil, which a5xx has no output for: 1 + n: only the pixels whose value has bit n */
#define LVMTL_SPEC_STENCIL 0x7f040000u
#define LVMTL_BUF_DRAW 62

/*
 * AIR -> NIR on the phone (lvair.c): a function's bitcode as it is in its metallib, with its constants. The NIR is
 * serialized (for lvmtl_shader_create, and to keep on disk); info: what it binds and the link names of its varyings.
 */
#define LVMTL_NULL_PTR (0xffffffffull << 32)
#define LVMTL_ARG_BUF 64
#define LVMTL_ARG_TEX 1000
struct lvmtl_air_info {
	struct lvmc_rec rec;                    /* (nir_off, nir_size, lib: not used; the slots are final: no slot map) */
	uint32_t vary[32];                      /* of user varying n: its name's hash, 0: none */
	uint16_t nullcmp;                       /* pointer slots compared with nullptr: an unbound one is LVMTL_NULL_PTR */
	uint8_t tgargs;                         /* how many [[threadgroup(n)]] arguments: their lengths are needed */
	/* what it reads of argument buffers: Metal's index of the buffer and where in it the handle is; in rec such a resource is n +
	 * LVMTL_ARG_BUF (buf) or LVMTL_ARG_TEX (tex, samp) */
	uint8_t nargs;
	uint8_t stencil;                        /* it has a [[stencil]] output: see LVMTL_SPEC_STENCIL */
	struct { uint8_t set, pad[3]; uint32_t offset; } arg[48];
	char error[161];                        /* why there is no NIR */
};
/* malloc'd, *size bytes; NULL: see info->error */
void *lvmtl_air_nir(const void *bitcode, size_t bitcode_size, const struct lvmtl_spec *spec, unsigned nspec,
                    struct lvmtl_air_info *info, size_t *size);
/* what an AIR function takes, a line an argument (air/air_to_nir.c, "reflection"); malloc'd, NULL: not readable */
char *lvmtl_air_reflect(const void *bitcode, size_t size);
/* a fragment function's NIR of lvmtl_air_nir, joined to the vertex function it is used with (their info.vary) */
void *lvmtl_shader_create_fs(const void *nir, size_t size, const uint32_t *vs_vary, const uint32_t *fs_vary);

/* 0: no GPU (software screen, or the device cannot be opened in this process) */
int lvmtl_init(void);
/* the structures both sides must agree on: libOSMesa is on the iOS root, LVMetal comes with the boot image */
#define LVMTL_ABI ((unsigned)(((sizeof(struct lvmtl_draw) * 31 + sizeof(struct lvmtl_dispatch)) * 31 + sizeof(struct lvmtl_pass)) * 31 + \
    sizeof(struct lvmtl_air_info)))
unsigned lvmtl_abi(void);
/* ir3's debug flags (IR3_DBG_*: 32 shows the compute shaders' code, 16 fragment, 1 vertex; errors always) */
void lvmtl_set_debug(unsigned ir3_flags);
void lvmtl_set_atomic(int n);         /* 0: 16-bit stores without atomics; N: atomics, source order N - 1 */
/* compute self-tests T1-T5 (one-thread kernels), results to stderr, stop at the first failure */
void lvmtl_cstest(void);
/* stage: 0 vertex, 1 fragment, 2 compute (a kernel: its threadgroup size is SpecIds 0-2, so it comes from SPIR-V) */
/* a shader from serialized NIR (lvlower.c output, made on the host) */
void *lvmtl_shader_create(int stage, const void *nir, size_t size);
/* the same; the NIR stays where it is for as long as the shader lives (no copy of it is made) */
void *lvmtl_shader_create_kept(int stage, const void *nir, size_t size);
/* a directory for compiled kernels ("lvbin-<id, 8 digits>-*"), id: of this build of libOSMesa */
void lvmtl_set_store(const char *dir, uint64_t id);
/* a shader from SPIR-V with specialization constants (Metal function constants): lvlower.c on the phone */
void *lvmtl_shader_spirv(int stage, const uint32_t *words, size_t nwords, const char *entry,
                         const struct lvmtl_spec *spec, unsigned nspec);
/* the same, with the slots the shader still uses after specialization: slotmap[0..127] textures, [128..255]
 * samplers, [256..383] images, each Iridium slot -> the gallium slot (0xff: not used); identity unless packed */
#define LVMTL_SLOTMAP_SIZE 384
/* the same lowering, serialized (for lvmtl_shader_create); malloc'd, *size bytes */
void *lvmtl_spirv_nir(int stage, const uint32_t *words, size_t nwords, const char *entry, const struct lvmtl_spec *spec,
                      unsigned nspec, uint8_t *slotmap, size_t *size);
void *lvmtl_shader_spirv2(int stage, const uint32_t *words, size_t nwords, const char *entry,
                          const struct lvmtl_spec *spec, unsigned nspec, uint8_t *slotmap);

/* a compute dispatch (Metal compute encoder): the kernel's stage as for draws, its buffers in one SSBO space */
struct lvmtl_dispatch {
	struct lvmtl_stage cs;
	lvmtl_res *ssbo[LVMTL_ALL_SLOTS];
	unsigned nssbo;
	unsigned grid[3], block[3];             /* threadgroups, threads per threadgroup */
	/* a YCbCr texture the kernel reads (no such format on a5xx): its two planes turned into `rgb` right before */
	struct lvmtl_yuv {
		lvmtl_res *rgb, *y, *cbcr;
		unsigned video;                 /* 0: full range */
	} yuv[4];
	unsigned nyuv;
	uint8_t pyr7;                           /* ksepGP7x7 (kernels/): in two steps, see pyr7_locked */
	lvmtl_res *args;                        /* not NULL: grid is in here */
	unsigned args_offset;
	uint8_t mid;                            /* between the draws of a pass */
};
void lvmtl_dispatch(const struct lvmtl_dispatch *d);
/* the same for a texture that draws sample, before their pass begins */
void lvmtl_yuv(const struct lvmtl_yuv *u);
void lvmtl_shader_destroy(void *shader, int stage);
/* what a vertex or fragment shader does: bit 0 it may discard, bit 1 it writes buffers or images, bit 2 it samples only right at its
 * texture coordinates 0, bit 3 (and 2) it gives one such texel as it is (an unknown one: 3) */
unsigned lvmtl_shader_flags(void *shader);
void *lvmtl_sampler_create(const struct lvmtl_sampler_desc *d);
void *lvmtl_blend_create(const struct lvmtl_blend_desc *d);
void *lvmtl_depth_create(const struct lvmtl_depth_desc *d);
void lvmtl_state_destroy(void *state, int kind);   /* 0 sampler, 1 blend, 2 depth, 3 vertex elements */
/* the vertex elements of a pipeline: each input of the vertex function `vs` from attr[its Metal attribute index].
 * NULL: the function has no inputs, or one of them is not described / has a format the GPU does not fetch */
void *lvmtl_velems_create(void *vs, const struct lvmtl_attr *attr, unsigned nattr);

/* buffers: CPU address in *map stays valid until destroy (persistent, coherent) */
lvmtl_res *lvmtl_buffer_create(size_t size, void **map);
/* textures: type MTLTextureType; usage MTLTextureUsage */
lvmtl_res *lvmtl_texture_create(unsigned format, unsigned type, unsigned w, unsigned h, unsigned depth,
                                unsigned layers, unsigned levels, unsigned usage);
/* zeros in every texel (a texture just made: its memory may have been another's) */
void lvmtl_texture_zero(lvmtl_res *tex);
/* MTLTextureSwizzle of each channel (0 zero, 1 one, 2-5 red to alpha): what sampling this resource gives */
void lvmtl_texture_swizzle(lvmtl_res *tex, const uint8_t swizzle[4]);
/* levels 1 ... from level 0 (generateMipmapsForTexture:) */
void lvmtl_texture_mips(lvmtl_res *tex);
/* a buffer's bytes into a texture, in order with the GPU's work (the blit encoder's copyFromBuffer:...toTexture:) */
void lvmtl_texture_from_buffer(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned z,
                               unsigned w, unsigned h, unsigned d, lvmtl_res *buf, size_t offset, size_t row_bytes,
                               size_t image_bytes);
/* a fragment shader that writes nothing: pipelines without a fragment function (depth only: shadows) */
void *lvmtl_shader_empty_fs(void);
lvmtl_res *lvmtl_texture_iosurface(uint32_t surface_id, unsigned format, unsigned w, unsigned h);
/*
 * The kernel shows an IOSurface that is given to the display before its picture is with the GPU, when that was promised (xnu patch
 * 2046). number 0: a promise, returns its number (0: no); else that one is kept now, the picture being on the surface `shown`.
 * surface 0: whether the kernel knows this.
 */
uint32_t lvmtl_surface_promise(uint32_t surface, uint32_t number, uint32_t shown);
/* one plane of a two-plane 4:2:0 surface (R8 luma, RG8 chroma) in place; NULL: copy it instead */
lvmtl_res *lvmtl_texture_buffer(lvmtl_res *buf, unsigned format, unsigned w, unsigned h, size_t offset, size_t row_bytes);
lvmtl_res *lvmtl_texture_iosurface_plane(uint32_t surface_id, unsigned format, unsigned w, unsigned h, uint32_t offset,
                                         uint32_t row_bytes);
void lvmtl_texture_upload(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned z,
                          unsigned w, unsigned h, unsigned d, const void *data, size_t row_bytes, size_t image_bytes);
/* read a texture back (after the GPU drew into it): waits for the GPU work that writes it */
/* a view of levels and slices of a texture (the memory is shared; NULL: it has not got them) */
/* format: how its bits are read, 0 as the texture's */
lvmtl_res *lvmtl_texture_view(lvmtl_res *tex, unsigned level, unsigned levels, unsigned slice, unsigned slices,
                              unsigned format);
/* one of the two numbers of a depth and stencil texture, tight: what 1: depth, 4 bytes a pixel; 2: stencil, 1 byte. write: into it */
void lvmtl_texture_aspect(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned w, unsigned h,
    void *data, size_t row_bytes, unsigned what, bool write);
void lvmtl_texture_download(lvmtl_res *tex, unsigned level, unsigned slice, unsigned x, unsigned y, unsigned w,
                            unsigned h, void *data, size_t row_bytes);
void lvmtl_res_destroy(lvmtl_res *res);
/* copy (or resolve) level/slice of src into dst, the whole size of dst (render pass resolveTexture, blits) */
void lvmtl_texture_copy(lvmtl_res *dst, unsigned dst_level, unsigned dst_slice, lvmtl_res *src, unsigned src_level,
                        unsigned src_slice);
/* a region of src into dst (blit encoder texture copies) */
void lvmtl_texture_copy_box(lvmtl_res *dst, unsigned dst_level, unsigned dst_slice, unsigned dx, unsigned dy, lvmtl_res *src,
                            unsigned src_level, unsigned src_slice, unsigned sx, unsigned sy, unsigned w, unsigned h);
/* src, turned by 90 degrees `turn` times (MTLTextureRotation), into the box of dst */
void lvmtl_texture_turn(lvmtl_res *dst, lvmtl_res *src, unsigned turn, unsigned x, unsigned y, unsigned w, unsigned h);

void lvmtl_pass_begin(const struct lvmtl_pass *p);
void lvmtl_draw(const struct lvmtl_draw *d);
/* after lvmtl_pass_begin: the places in `r` where this pass counts samples are 0 */
void lvmtl_visible_begin(lvmtl_res *r, const uint32_t *offsets, unsigned n);
void lvmtl_pass_end(void);
/*
 * Two draws with the same sum (0: not known) make the same pixels of the same pixels: it is made of the state, the vertices,
 * the parameters, and which picture each texture holds. made[k]: a texture the passes before the draw will have written, and
 * sums[k] what stands for its picture then (0: not known). seed: goes into the sum.
 */
uint64_t lvmtl_draw_sum(const struct lvmtl_draw *d, lvmtl_res *const *made, const uint64_t *sums, unsigned nmade, uint64_t seed);
const char *lvmtl_draw_sum_why(void);
/* whether a draw samples a texture, or a view of it */
int lvmtl_draw_reads(const struct lvmtl_draw *d, const lvmtl_res *r);
/* copy (blit encoder) between buffers */
void lvmtl_buffer_copy(lvmtl_res *dst, size_t dst_off, lvmtl_res *src, size_t src_off, size_t size);
/* the program has the address of the buffer (-contents), it may write there from now on */
/* did the GPU write there since this was asked last? (or may have; its work is waited for apart) */
bool lvmtl_buffer_news(lvmtl_res *r);
void lvmtl_buffer_seen(lvmtl_res *r);
/* flush the GPU work; wait != 0: return when done */
void lvmtl_flush(int wait);
/* flush without waiting; lvmtl_wait(what it returned) returns when that work is done */
void *lvmtl_flush_fence(void);
void lvmtl_submit(void *fence);     /* the driver may still hold it back: to the kernel now */
void lvmtl_wait(void *fence);
#endif
