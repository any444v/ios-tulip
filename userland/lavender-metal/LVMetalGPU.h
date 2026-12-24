/* lavender METAL-PLAN stage 3: LVMetal's GPU path (LVMetalGPU.m) - lvmtl in libOSMesa (dlopen) + the shader cache */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "lvmtl.h"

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
	uint64_t (*draw_sum)(const struct lvmtl_draw *, lvmtl_res *const *, const uint64_t *, unsigned, uint64_t);
	const char *(*draw_sum_why)(void);
	int (*draw_reads)(const struct lvmtl_draw *, const lvmtl_res *);
	void (*flush)(int);
	void *(*flush_fence)(void);
	void (*submit)(void *);
	uint32_t (*surface_promise)(uint32_t, uint32_t, uint32_t);
	void (*wait)(void *);
	void (*dispatch)(const struct lvmtl_dispatch *);
	lvmtl_res *(*texture_view)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned);
	void (*texture_download)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, void *, size_t);
	void (*texture_aspect)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, void *, size_t, unsigned, bool);
	void (*texture_copy)(lvmtl_res *, unsigned, unsigned, lvmtl_res *, unsigned, unsigned);
	void (*texture_copy_box)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, lvmtl_res *, unsigned, unsigned, unsigned,
	    unsigned, unsigned, unsigned);
	void (*texture_turn)(lvmtl_res *, lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned);
	unsigned (*shader_flags)(void *);
	void *(*velems_create)(void *, const struct lvmtl_attr *, unsigned);
	void *(*air_nir)(const void *, size_t, const struct lvmtl_spec *, unsigned, struct lvmtl_air_info *, size_t *);
	void *(*shader_create_fs)(const void *, size_t, const uint32_t *, const uint32_t *);
	void *(*shader_create_kept)(int, const void *, size_t);
	void (*texture_zero)(lvmtl_res *);
	void (*texture_swizzle)(lvmtl_res *, const uint8_t *);
	void (*texture_mips)(lvmtl_res *);
	void (*texture_from_buffer)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned,
	                            lvmtl_res *, size_t, size_t, size_t);
	void *(*shader_empty_fs)(void);
	void (*buffer_copy)(lvmtl_res *, size_t, lvmtl_res *, size_t, size_t);
	void (*buffer_seen)(lvmtl_res *);
	bool (*buffer_news)(lvmtl_res *);
	void (*visible_begin)(lvmtl_res *, const uint32_t *, unsigned);
	void (*yuv)(const struct lvmtl_yuv *);
	char *(*air_reflect)(const void *, size_t);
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
/* a metallib handed to the device: the AIR reflection of its visible ([[stitchable]]) functions is kept, and where its
 * functions' bitcode is (LVMetalAIR.m; owner keeps the bytes) (any thread) */
void lv_library_note(const void *bytes, size_t size, id owner);
/* checksum of the kept shader files; the Mesa build they are for */
uint64_t lv_sum64(const void *p, size_t n);
uint64_t lv_mesa_id(void);
NSString *lv_kept_file(NSString *kind, uint64_t key);

/* a function translated on the phone from its AIR (LVMetalAIR.m): what the shader cache has not got */
@interface LVAirShader : NSObject {
@public
	struct lvmtl_air_info _info;
	NSData *_nir;
	NSData *_specs;                  /* the function constants it was made with (lv_frame_log) */
	uint64_t _key;
	void *_emb[32];                  /* its own samplers (lv_air_cso makes them; kept for ever) */
}
@end
void lv_air_note(const void *bytes, size_t size, id owner);
/* `made` is `base` specialized: its bitcode is base's */
void lv_air_base(id made, id base);
/* specs: lv_function_specs's, a kernel's threadgroup size and memory lengths before them. nil: no bitcode of it, or
 * not translated (the reason is logged once) */
LVAirShader *lv_air_shader(id<MTLFunction> f, NSData *specs);
/* the function's bitcode, NULL: not to be had; *owner keeps it */
const uint8_t *lv_air_code(id<MTLFunction> f, size_t *size, id __strong *owner);
/* a pipeline's arguments (LVMetalReflect.m) */
id lv_render_reflection(MTLRenderPipelineDescriptor *d);
id lv_compute_reflection(id<MTLFunction> f);
/* the argument at a buffer index of a function */
id lv_function_argument(id<MTLFunction> f, NSUInteger index);
/* LVMetalArgs.m: Metal's functions make our argument encoders */
void lv_argument_hooks(void);
id lv_argument_encoder(id<MTLDevice> device, NSArray *list);
/* the gallium shader; a fragment function's is made for the vertex function it is drawn with (kept for ever) */
void *lv_air_cso(LVAirShader *s, LVAirShader *vs);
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
