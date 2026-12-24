/* lavender: METAL-PLAN stage 1b - the objects LVMetalDevice hands out (LVMetalObjects.m) */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <stdatomic.h>
#import "LVMetalGPU.h"

NSUInteger lv_bpp(MTLPixelFormat f);

@interface LVObject : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, copy) NSString *label;
- (instancetype)initWithDevice:(id<MTLDevice>)device;
@end

/* the layout of a texture's storage (MTLTextureLayout, Metal SPI; ImageIO's ASTC "twiddler") */
@interface LVTextureLayout : NSObject
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)d;
- (NSUInteger)size;
- (void)lv_fill:(id<MTLTexture>)t from:(const void *)memory;
@end

@interface LVBuffer : LVObject <MTLBuffer, LVGPUResource> {
@public
	void *_mem;                     /* (from -lv_back: the first use) */
	void *_Atomic _backed;          /* ... the same, to be read without the lock */
	BOOL _freeWhenDone;
	lvmtl_res *_gpu;                /* stage 3: the memory is a gallium buffer's (persistent map) */
	/* newBufferWithIOSurface: the contents are the surface's memory; the GPU works on a copy (_mem), kept in step
	 * by the command buffer that uses it (lv_surfaceIn before its kernels, lv_surfaceOut after them) */
	IOSurfaceRef _surface;
	uint32_t _surfaceSeed;
	BOOL _seen;                     /* somebody asked for the address (lvmtl_buffer_seen) */
	BOOL _known;                    /* by its address (lv_handle_buffer) */
	/* newBufferWithBytesNoCopy: the contents are the program's own memory; again the GPU works on a copy (lv_users_in) */
	void *_user;
	void *_userAt;
	id _userFree;
	_Atomic bool _behind;           /* what the GPU wrote is still to come back */
	uint64_t *_sums;                /* of each 16 KB of the program's memory when they were last the same */
}
- (instancetype)initWithDevice:(id<MTLDevice>)device user:(void *)p length:(NSUInteger)length options:(MTLResourceOptions)options
                        freed:(const void *)block;
@property (nonatomic, readonly) NSUInteger length;
@property (nonatomic, readonly) MTLResourceOptions resourceOptions;
- (instancetype)initWithDevice:(id<MTLDevice>)device length:(NSUInteger)length options:(MTLResourceOptions)options
                         bytes:(const void *)bytes;
- (instancetype)initWithDevice:(id<MTLDevice>)device iosurface:(IOSurfaceRef)surface;
- (void *)lv_back;
- (void)lv_surfaceIn;
- (void)lv_surfaceOut;
@end

/* where a picture is empty (all channels 0) and where it is opaque, in cells of LV_MAPPED x LV_MAPPED texels */
#define LV_MAPPED 8
struct lv_map {
	unsigned w, h, words;           /* cells; 64-bit words a row */
	uint64_t row[];                 /* h rows of bits "something is there", then h rows of bits "not all of it is opaque" */
};

@interface LVTexture : LVObject <MTLTexture, LVGPUResource> {
@public
	uint8_t *_mem;                  /* the CPU's copy, from its first use of it (-lv_base): most textures are the GPU's alone */
	uint64_t _handle;               /* in argument buffers (lv_handle) */
	size_t _memSize;
	IOSurfaceRef _iosurface;
	NSUInteger _iosurfacePlane, _rowBytes, _slices, _rows;
	lvmtl_res *_gpu;                /* stage 3: made at first GPU use; CPU writes uploaded when _dirty */
	lvmtl_res *_Atomic _ready;      /* _gpu while nothing has to be done before a use (lv_tex_gpu); else NULL */
	BOOL _dirty, _gpuTried;
	BOOL _gpuWritten;               /* the GPU drew into it (render target, image): getBytes reads the GPU's copy */
	BOOL _staged;                   /* an IOSurface the GPU cannot take as it is: a GPU copy, kept in step (lv_gpuRes) */
	uint32_t _stagedSeed;
	BOOL _stagedYUV;                /* a whole 4:2:0 two-plane surface (pixel format 540): a Y Cb Cr 1 RGBA8 copy */
	id _memOwner;                   /* a texture on a buffer's memory (newTextureWithDescriptor:offset:bytesPerRow:): the buffer */
	BOOL _inBuffer;                 /* _gpu is that memory itself, not a copy */
	LVTexture *_parent;             /* a view of that texture, from this level and slice on */
	NSUInteger _viewLevel, _viewSlice;
	MTLTextureSwizzleChannels _swizzle;     /* what sampling gives for each channel */
	LVTexture *_withDepth;          /* a stencil texture used beside a depth texture: the one the GPU has for both */
	LVTexture *_yuv[2];             /* pixel format 500: the surface's planes, made RGB in _gpu before each use */
	BOOL _yuvVideo, _gpuShared;     /* video range; _gpu belongs to all such textures of this size */
	BOOL _yuvMade;                  /* _gpu is its own and holds the picture of the surface's seed _yuvSeed */
	uint32_t _yuvSeed;
	BOOL _canvas;                   /* a surface of the display's: _gpu is the canvas (LVMetalDisplay.m) */
	uint8_t _turn;                  /* MTLTextureDescriptor.rotation: the surface is upright, the texture lies on its side */
	BOOL _apart;                    /* drawn apart: _gpu is _own (or a view of it), which goes to the surface, _shown, at the commit */
	lvmtl_res *_own, *_shown;
	NSData *_map;                   /* of a picture that is only sampled: struct lv_map (-lv_map; nil: not made) */
	uint8_t _mapSeen, _mapMade;     /* asked for so often since the last change; made so many times */
	BOOL _mapMaking;
	uint32_t _Atomic _fills;        /* CPU writes so far */
}
@property (nonatomic, readonly) MTLTextureType textureType;
@property (nonatomic, readonly) MTLPixelFormat pixelFormat;
@property (nonatomic, readonly) NSUInteger width, height, depth, mipmapLevelCount, arrayLength, sampleCount;
@property (nonatomic, readonly) MTLTextureUsage usage;
@property (nonatomic, readonly) MTLStorageMode storageMode;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLTextureDescriptor *)d memory:(uint8_t *)mem
                   bytesPerRow:(NSUInteger)bpr owner:(id)owner;
- (void)lv_clear:(MTLClearColor)c;
- (lvmtl_res *)lv_yuvOwn;
- (BOOL)lv_yuv:(struct lvmtl_yuv *)u;
- (NSData *)lv_map;
- (void)lv_gpuWillWrite;        /* the command buffer being made writes it (a staged copy goes back after the commit) */
+ (void)lv_ownOut:(NSArray *)list;             /* before the commit's flush: pictures drawn apart go to their surfaces */
+ (void)lv_stagedBack:(NSMutableArray *)list;  /* after the commit's flush: staged copies its work wrote back into their surfaces */
@end

@interface LVState : LVObject <MTLRenderPipelineState, MTLComputePipelineState, MTLSamplerState, MTLDepthStencilState>
@end

/* stage 3: states with gallium objects */
@interface LVSampler : LVState {
@public
	void *_cso;
	uint64_t _handle;               /* in argument buffers (lv_handle) */
	BOOL _edge;                     /* outside a texture it gives the nearest texel */
}
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLSamplerDescriptor *)d;
@end

@interface LVDepthState : LVState {
@public
	void *_cso;
	struct lvmtl_depth_desc _dd;     /* (for a capture) */
	void *_bits[8];
}
/* the state for one bit of a stencil value the fragment function makes (LVPipeline's _bit), after a draw with this one that wrote
 * zeros there and all of the depth */
- (void *)lv_bit:(unsigned)n;

- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLDepthStencilDescriptor *)d;
@end

/* MTLFence: work here goes to the GPU in the order it was encoded, there is nothing to wait for */
@interface LVFence : LVObject <MTLFence>
@end

/*
 * MTLSharedEvent within the process. The system's own (_MTLSharedEvent, from IOSurface) keeps its value in memory the kernel
 * shares with it, which ours does not do: reading it took down WebKit's GPU process at the first WebGL picture.
 */
@interface LVSharedEvent : LVObject <MTLSharedEvent>
@property (readonly) unsigned int eventPort;
- (void)lv_promise:(uint64_t)v;
- (BOOL)lv_promised:(uint64_t)v;
@end

/* small data given with set...Bytes: one buffer for all of an encoder's */
@interface LVBytes : NSObject {
	LVBuffer *_chunk;
	NSUInteger _used;
}
- (LVBuffer *)put:(const void *)p length:(NSUInteger)l device:(id<MTLDevice>)device offset:(NSUInteger *)offset;
@end

@interface LVPipeline : LVState {
@public
	const struct lvmc_rec *_rec[2];  /* vertex, fragment */
	void *_shader[2], *_blend, *_emb[2][32];
	NSData *_map[2], *_fspecs[2];    /* the shaders' slot maps (lv_shader_map) and function constants */
	NSString *_names;
	/* [[stage_in]]: the vertex descriptor as gallium vertex elements, and the Metal buffer indices they read */
	void *_velems;
	uint8_t _vbidx[LVMTL_MAX_VB];
	unsigned _nvb;
	LVAirShader *_air[2];            /* both functions translated here (LVMetalAIR.m), or none: then _rec is theirs */
	LVAirShader *_vertices;          /* it rasterizes nothing: the vertex function as a kernel, for what it writes to buffers */
	void *_bit[8], *_noColour;       /* its fragment function writes stencil: once more for each bit (LVMTL_SPEC_STENCIL) */
	NSArray *_bitAir;
	BOOL _toldNoShaders;             /* (one line when something draws with it and its functions are not cached) */
	struct lvmtl_blend_desc _bd;     /* (for a capture) */
	BOOL _caVertex, _opaque;         /* CoreAnimation's vertex function (matrix: its first buffer, position: attribute 0) */
	uint8_t _taps;                   /* so far from its texture coordinates 0 it samples at most, in texels (0: not known) */
	BOOL _plain;            /* its functions write nothing but the target */
	BOOL _texel, _over;     /* its colour is a texel of the one texture it reads; it is blended as "source over" */
	BOOL _unwanted;         /* its draws are left out (CoreAnimation's luma boost) */
	const uint8_t *_maps[2];         /* the bytes of _map (NULL: none), and how many image slots the functions take */
	unsigned _nimg;
	struct lvmtl_attr _at[LVMTL_MAX_ATTR];
}
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLRenderPipelineDescriptor *)d;
- (BOOL)lv_drawable;                     /* both shaders there */
@end

/*
 * A pass's draws, in order. (Each was an NSData in an array, and everything it uses was put into another array for every
 * draw: that took twice as long as making the GPU's commands of it.)
 */
#define LV_CHUNK 16
struct lv_rec;
struct lv_recs {
	struct lv_rec **chunk;
	unsigned n, chunks;
};
struct lv_box { int x0, y0, x1, y1; };          /* x1 <= x0: nothing */
/* a draw most of which nobody sees: only these parts of it, which do not overlap */
#define LV_CLIPS 7
struct lv_clip {
	unsigned draw, n;
	struct lv_box box[LV_CLIPS];
};
struct lv_rec *lv_rec_next(struct lv_recs *r);  /* room for the next one, all zero (NULL: no memory); r->n is the caller's to raise */
void lv_recs_free(struct lv_recs *r);

@interface LVRenderEncoder : LVObject <MTLRenderCommandEncoder> {
@public
	struct lv_recs _recs;
	NSMutableArray *_keep;           /* what the records point at */
	__unsafe_unretained id _kept[64];       /* some of what is in _keep, by address (lv_keep) */
	id _buf[2][31];                  /* bound buffers (vertex, fragment) */
	NSUInteger _off[2][31];
	id _tex[2][31], _samp[2][16];
	LVPipeline *_pipe;
	LVDepthState *_depth;
	MTLCullMode _cull;
	MTLWinding _winding;
	MTLTriangleFillMode _fill;
	MTLViewport _viewport;
	BOOL _hasViewport;
	MTLScissorRect _scissor;
	BOOL _hasScissor;
	float _blendColor[4];
	uint32_t _stencilRef[2];         /* front, back */
	float _bias, _biasSlope, _biasClamp;
	NSUInteger _baseVertex, _baseInstance;  /* of the draw being recorded */
	__unsafe_unretained id _args;           /* ... an indirect one: its buffer */
	NSMutableData *_visible;                /* where the pass counts the samples that pass (uint32_t each) */
	NSUInteger _visibleAt;                  /* ... of the next draws, 1 more; 0: not counted */
	NSMutableArray *_kernels;               /* struct lvmtl_dispatch of the draws that rasterize nothing (lv_rec.kernel) */
	NSUInteger _argsOffset;
	LVBytes *_bytes;
	NSMutableArray *_yuvs;           /* textures of pixel format 500 its draws sample: made RGB before the pass */
	NSMutableArray *_sums;           /* (a capture: what each draw's vertices and indices were when it was encoded) */
	/* found out by lv_frame_begin before the pass runs */
	uint8_t *_skip;                  /* a byte a draw; 1: nothing of it is seen, 2: what _clip says */
	struct lv_clip *_clip;           /* the last draw's first */
	unsigned _nclip;
	BOOL _skipKnown;                 /* (and _skip NULL: none is covered) */
	BOOL _out;                       /* nothing of the pass is needed (the picture kept from an earlier frame has it, say) */
	unsigned _from, _cut;            /* the draws before this one are in that picture; the picture to keep is made after so many (0: no) */
}
@property (nonatomic, strong) MTLRenderPassDescriptor *pass;
@property (nonatomic) NSUInteger draws, gpuDraws;
@property (nonatomic) BOOL ended;
@end

@class LVCommandBuffer;
@interface LVParallelEncoder : LVObject <MTLParallelRenderCommandEncoder>
- (instancetype)initWithCommandBuffer:(LVCommandBuffer *)cb pass:(MTLRenderPassDescriptor *)desc;
@end

@interface LVBlitEncoder : LVObject <MTLBlitCommandEncoder> {
@public
	NSMutableArray *_ops;           /* texture copies, run by commit in order with the other encoders' work */
	NSMutableArray *_used;          /* the textures they read and write */
	NSMutableArray *_users;         /* the buffers among them on the program's own memory */
	unsigned _back;                 /* how many of them go to memory the CPU reads */
	bool _outside;                  /* a buffer among them is not this program's own (a surface, given memory) */
}
- (BOOL)lv_ownOnly;
@end

/* stage 3: a kernel; its gallium shader per threadgroup size (Iridium: SpecIds 0-2) */
@interface LVComputePipeline : LVState <MTLComputePipelineState> {
@public
	const struct lvmc_rec *_rec;
	NSMutableDictionary *_byBlock, *_mapByBlock;
	void *_emb[32];
	NSString *_name;
	NSData *_specs;
	id<MTLFunction> _fn;             /* not in the cache: translated here for each threadgroup size */
	NSMutableDictionary *_airByBlock;
	BOOL _toldNoKernel, _toldUnbound;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device function:(id<MTLFunction>)f;
- (void *)lv_shaderForBlock:(MTLSize)b;
- (NSData *)lv_mapForBlock:(MTLSize)b;   /* the slot map of that shader (nil: identity) */
/* the same made here, for these lengths of the threadgroup's memory */
- (LVAirShader *)lv_airForBlock:(MTLSize)b memory:(const uint32_t *)lengths;
@end

/* (MPS binds the second half of its arrays of textures from index 48 on) */
#define LV_KERNEL_TEXTURES 128
@interface LVComputeEncoder : LVObject <MTLComputeCommandEncoder> {
@public
	NSMutableArray *_records;        /* NSData of struct lvmtl_dispatch */
	__unsafe_unretained id _args;           /* of the indirect dispatch being recorded */
	NSUInteger _argsOffset;
	NSMutableArray *_keep;
	NSMutableArray *_wrote;          /* LVTexture its kernels write: marked at the commit */
	id _buf[31];
	NSUInteger _off[31];
	id _tex[LV_KERNEL_TEXTURES], _samp[16];
	uint32_t _tgmem[8];
	LVComputePipeline *_pipe;
	LVBytes *_bytes;
}
@property (nonatomic) NSUInteger dispatches;
@end

/* MTLHeap: every resource is its own allocation (no aliasing); the heap only counts (the capture pipeline uses heaps) */
@interface LVHeap : LVObject <MTLHeap> {
	NSUInteger _size, _used;
	MTLResourceOptions _options;
	MTLHeapType _type;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLHeapDescriptor *)d;
@end
NSUInteger lv_texture_bytes(MTLTextureDescriptor *d);

/* LVMetalArgs.m: argument buffers */
uint64_t lv_handle_buffer(LVBuffer *b);
void lv_handle_gone(uint64_t start);
uint64_t lv_handle(id o, uint64_t *own);
/* what a function's in->arg[n] names, with the encoder's buffers and their offsets; nil: nothing */
id lv_arg_object(const struct lvmtl_air_info *in, unsigned n, id const __strong *bufs, const NSUInteger *offs, NSUInteger *offset);

/* a command buffer's place among those of its queue, kept from -enqueue on (or from a commit that has to wait) */
@class LVCommandBuffer;
@interface LVPlace : NSObject {
@public
	__weak LVCommandBuffer *_cb;
	LVCommandBuffer *_ready;        /* committed */
}
@end

@interface LVCommandQueue : LVObject <MTLCommandQueue> {
@public
	NSUInteger _gpuPriority, _bgPriority;
	NSMutableArray<LVPlace *> *_order;
	BOOL _going;
}
- (void)lv_go;
@end

@interface LVCommandBuffer : LVObject <MTLCommandBuffer> {
	CFAbsoluteTime _made, _from, _till;      /* made, commit begun and ended (lv_memo_mode 8) */
	NSMutableArray *_passes, *_completed, *_scheduled, *_drawables;
	NSMutableDictionary *_userDictionary;
	/* a commit that did not wait for the GPU (lv_metal_async=0: none): what its end still has to do */
	void *_fence;
	NSMutableArray *_staged, *_surfaceBuffers;
	BOOL _pending;
	dispatch_group_t _done;
	dispatch_group_t _told;                  /* the scheduled handlers were given to their queue at the commit: until they have run */
@public
	NSMutableArray *_when;                   /* of each drawable: 0 as soon as it is done, > 0 at that time, < 0 so long after the last */
	BOOL _behind;                           /* (lv_late) counted */
	LVPlace *_place;
	dispatch_group_t _sent;                  /* a commit that was held back: until its work is with the GPU */
	NSMutableArray *_waits, *_signals;       /* @[ event, value ] */
	IOSurfaceRef _shownOn;                   /* (+1) the display's surface this draws on, given to the display before it is with the GPU: */
	uint32_t _promise;                       /* the number of that promise to the kernel; 0: none */
	BOOL _asked;                             /* whether it can be promised */
	BOOL _ownOnly;                           /* it draws on textures of this program alone (lv_promiseFrame) */
	NSMutableArray<LVTexture *> *_reads;     /* textures on other programs' surfaces, not to be drawn on before it is */
	BOOL _late;                              /* waited long enough for its events */
	CFTimeInterval _begun, _gone, _ended;    /* the commit, its end, the GPU's end (seconds of mach_absolute_time) */
}
@property (nonatomic, readonly, strong) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) MTLCommandBufferStatus status;
- (instancetype)initWithQueue:(LVCommandQueue *)queue;
- (void)lv_commit;
- (void)lv_keepPromise:(uint32_t)shown;
@end

/* one pass to a file (LVMetalCapture.m); lv_capture_on: from how many draws on, 0: this process has none to write */
/* LVMetalDisplay.m: the display's surfaces, drawn on in one texture of our own */
lvmtl_res *lv_canvas_for(const struct lvmtl_api *g, IOSurfaceRef s, MTLPixelFormat format, NSUInteger w, NSUInteger h, unsigned turn,
    bool target);
void lv_canvas_drawn(IOSurfaceRef s, unsigned turn, int x, int y, int w, int h);
uint32_t lv_canvas_show(const struct lvmtl_api *g, IOSurfaceRef promised);
void lv_canvas_upright(const struct lvmtl_api *g, LVRenderEncoder *e);
/* what of the passes need not be drawn: a beginning as in the last frames (the wallpaper) is copied, and what later draws hide
 * is left out; true: lv_memo_end is to be called when they have run */
bool lv_frame_begin(const struct lvmtl_api *g, NSArray *passes);
bool lv_hide_check(const struct lvmtl_api *g, NSArray *passes);         /* after they ran; true: run them again (lv_memo_mode 16) */
void lv_memo_cut(const struct lvmtl_api *g);
void lv_memo_end(void);
int lv_memo_mode(void);          /* (8: LVCommandBuffer writes when each frame was made, was committed and was done) */

/* a draw as recorded; of CoreAnimation's own vertex functions also where its corners are */
#define LV_CORNERS 96            /* (of a draw of so many vertices at most) */
struct lv_rec {
	struct lvmtl_draw d;
	const float *matrix;            /* 4 x 4, columns; NULL: not such a draw */
	const uint8_t *pos;             /* vertex 0's position, four floats */
	const uint8_t *idx;
	const float *scale;             /* texture coordinates 0 (after the position) are times [0], [1], plus [2], [3] */
	uint32_t stride;
	uint8_t taps;                   /* LVPipeline's */
	bool opaque;                    /* writes every pixel it covers whatever was there */
	bool plain;                     /* writes nothing but pixels of the target */
	bool edge;                      /* its sampler's _edge */
	const struct lvmtl_dispatch *kernel;    /* not a draw: the vertices of a pipeline that rasterizes nothing, as a kernel's threads */
	__unsafe_unretained LVTexture *picture;         /* it lays this texture over what is there, texel for texel; nil: not such a draw */
};
static inline struct lv_rec *
lv_rec_at(const struct lv_recs *r, unsigned i)
{
	return &r->chunk[i / LV_CHUNK][i % LV_CHUNK];
}
/* skip[i] = 1: draw i of a pass on one w x h colour target is covered by later ones */
unsigned lv_covered(const struct lv_recs *records, int w, int h, uint8_t *skip);
/* the same into e->_skip, for a pass on one colour target and nothing else */
void lv_find_covered(LVRenderEncoder *e, int w, int h);
void lv_frame_log(NSArray *passes, NSArray *drawables);
extern bool lv_frame_timed;              /* its command buffer now: every pass submitted and waited for by itself */
void lv_frame_took(unsigned pass, double seconds, id<MTLTexture> target);
int lv_capture_on(void);
uint64_t lv_capture_sum(const struct lvmtl_draw *d, NSArray *keep);
void lv_capture(LVRenderEncoder *e, const struct lvmtl_pass *p, const struct lvmtl_api *g);
/* what fills a texture, for the same file: rows x len bytes at `bytes` (NULL: not known), more: JSON members */
void lv_capture_note(const char *what, lvmtl_res *to, lvmtl_res *from, const void *bytes, size_t row, size_t len, unsigned rows,
    NSString *more);
