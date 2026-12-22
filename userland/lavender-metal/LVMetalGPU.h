/* lavender METAL-PLAN stage 3: LVMetal's GPU path (LVMetalGPU.m) - lvmtl in libOSMesa (dlopen) + the shader cache */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "lvmtl.h"

/* the cache record (tools/metalcache.py, format LVMC0002) */
struct lvmc_rec {
	char name[64];
	uint32_t stage, nir_off, nir_size;
	uint8_t nbuf, ntex, nsamp, nemb;
	int8_t buf[16];
	struct { int16_t metal; uint8_t slot, pad; } tex[64];      /* metal <= -2000: function constant -(metal + 2000);
	                                                            * -(4000 + n): colour attachment n, read */
	struct { int16_t metal; uint8_t slot, emb; } samp[64];
	struct { uint8_t s, t, r, mag, min, mip, norm, compare, aniso, border, p0, p1; float lod_min, lod_max; } emb[32];
	uint32_t lib;
} __attribute__((packed));

struct lvmtl_api {
	int (*init)(void);
	void *(*shader_create)(int, const void *, size_t);
	void *(*shader_spirv)(int, const uint32_t *, size_t, const char *, const struct lvmtl_spec *, unsigned);
	void *(*shader_spirv2)(int, const uint32_t *, size_t, const char *, const struct lvmtl_spec *, unsigned, uint8_t *);
	void *(*spirv_nir)(int, const uint32_t *, size_t, const char *, const struct lvmtl_spec *, unsigned, uint8_t *, size_t *);
	void *(*sampler_create)(const struct lvmtl_sampler_desc *);
	void *(*blend_create)(const struct lvmtl_blend_desc *);
	void *(*depth_create)(const struct lvmtl_depth_desc *);
	void (*state_destroy)(void *, int);
	lvmtl_res *(*buffer_create)(size_t, void **);
	lvmtl_res *(*texture_create)(unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned);
	lvmtl_res *(*texture_iosurface)(uint32_t, unsigned, unsigned, unsigned);
	lvmtl_res *(*texture_iosurface_plane)(uint32_t, unsigned, unsigned, unsigned, uint32_t, uint32_t);
	lvmtl_res *(*texture_buffer)(lvmtl_res *, unsigned, unsigned, unsigned, size_t, size_t);
	void (*texture_upload)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned,
	                       const void *, size_t, size_t);
	void (*res_destroy)(lvmtl_res *);
	void (*pass_begin)(const struct lvmtl_pass *);
	void (*draw)(const struct lvmtl_draw *);
	void (*pass_end)(void);
	void (*flush)(int);
	void *(*flush_fence)(void);
	void (*wait)(void *);
	void (*dispatch)(const struct lvmtl_dispatch *);
	lvmtl_res *(*texture_view)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned);
	void (*texture_download)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, void *, size_t);
	void (*texture_copy)(lvmtl_res *, unsigned, unsigned, lvmtl_res *, unsigned, unsigned);
	void (*texture_copy_box)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, lvmtl_res *, unsigned, unsigned, unsigned,
	    unsigned, unsigned, unsigned);
	void *(*velems_create)(void *, const struct lvmtl_attr *, unsigned);
};

/* NULL: CPU-only (no libOSMesa entry points, no GPU in this process, or boot-arg lv_metal_gpu=0) */
const struct lvmtl_api *lv_gpu(void);
/* the cache record of a function (stage 0 vertex, 1 fragment, 2 kernel), NULL when not cached */
const struct lvmc_rec *lv_shader_rec(NSString *name, unsigned stage);
/* the record of the function made on the host for exactly these constants (lv_function_specs), NULL when there is none */
#define LVMC_VARIANT 0xffffffffu        /* lvmc_rec.lib: nir_off and nir_size are the function's own SPIR-V */
const struct lvmc_rec *lv_variant_rec(NSString *name, unsigned stage, NSData *specs);
/* the gallium shader of a function: its constants (lv_function_specs) specialize the SPIR-V; none: the prebuilt NIR */
void *lv_shader(const struct lvmc_rec *rec, NSData *specs);
/* the same, and the shader's slot map (LVMTL_SLOTMAP_SIZE bytes: Iridium slot -> gallium slot, 0xff unused) */
void *lv_shader_map(const struct lvmc_rec *rec, NSData *specs, NSData **map);
/* a texture argument's Metal index: rec's, or the function constant it names (-1: not bound in this variant) */
int lv_tex_index(const struct lvmc_rec *rec, unsigned i, NSData *specs);
/* the function's constant values as struct lvmtl_spec (Iridium SpecIds), recorded by lv_metal_hooks; nil: none */
NSData *lv_function_specs(id<MTLFunction> f);
/* hooks on MTLFunctionConstantValues and the library's specializing calls (allowed processes only) */
void lv_metal_hooks(void);
/* the constants of functions specialized by the compiler service (see LVMetalGPU.m) */
void lv_spec_hooks(void);
/* a metallib handed to the device: the AIR reflection of its visible ([[stitchable]]) functions is kept (any thread) */
void lv_library_note(const void *bytes, size_t size);
/* -arguments / -returnType of visible functions from that reflection (Metal asks the compiler service, we have none) */
void lv_stitch_hooks(void);
/* uncaught ObjC exceptions: reason and the whole stack to stderr (allowed processes only) */
void lv_exception_handler(void);
int lv_bootarg(const char *name, int def);

@protocol LVGPUResource
- (lvmtl_res *)lv_gpuRes;     /* uploads pending CPU writes (textures) */
@end

/* a forwarded call nobody implements: its return value zeroed, whatever its type (void: nothing), the selector logged */
void lv_forward_zero(id obj, NSInvocation *inv);
