/*
 * lavender: METAL-PLAN stage 1b - the objects an MTLDevice hands out, on the CPU for now.
 *
 * Buffers are plain memory; textures own memory (or an IOSurface's, for CAMetalLayer drawables); a command
 * buffer runs its encoders' work at commit, on the CPU: render passes clear their attachments (loadAction
 * Clear), draws are counted and not drawn (no shaders yet: stage 3), blits copy. Pipeline, sampler and
 * depth-stencil states are placeholders. Every message an object does not implement is written to stderr
 * ("LVMetal: <class> -selector") and answered with nil / 0.
 *
 * Stage 3 (LVMetalGPU.m, when lv_gpu() answers): buffers are gallium buffers (persistent map), textures get a
 * gallium texture at first GPU use (IOSurfaces imported), pipelines take their shaders from the cache, render
 * encoders record draws (struct lvmtl_draw) and commit runs the passes on the GPU, then waits for it.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <sys/sysctl.h>
#include <os/lock.h>
#include <mach/mach.h>
#include <pthread.h>

#import "LVMetalObjects.h"

/* bytes per pixel of the formats seen so far (4 when not known) */
NSUInteger
lv_bpp(MTLPixelFormat f)
{
	switch (f) {
	case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint:
	case MTLPixelFormatR8Sint: case MTLPixelFormatStencil8: case MTLPixelFormatR8Unorm_sRGB:
		return 1;
	case MTLPixelFormatRG8Unorm: case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Uint:
	case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatDepth16Unorm: case MTLPixelFormatR16Snorm:
	case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
	case MTLPixelFormatRG8Unorm_sRGB: case MTLPixelFormatA1BGR5Unorm: case MTLPixelFormatABGR4Unorm: case MTLPixelFormatBGR5A1Unorm:
		return 2;
	case MTLPixelFormatRGBA16Float: case MTLPixelFormatRG32Float: case MTLPixelFormatBGRA10_XR:
	case MTLPixelFormatBGRA10_XR_sRGB: case MTLPixelFormatDepth32Float_Stencil8: case MTLPixelFormatRGBA16Unorm:
	case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRG32Uint:
	case MTLPixelFormatRG32Sint:
		return 8;
	case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint:
		return 16;
	default:
		return 4;
	}
}


/* block size of a format: 1x1 x lv_bpp for plain ones; PVRTC, EAC/ETC2 and ASTC in blocks (CLKUIMetalAtlas, mta) */
static void
lv_block(MTLPixelFormat f, NSUInteger *bw, NSUInteger *bh, NSUInteger *bb)
{
	static const uint8_t astc[15][2] = { {4,4}, {5,4}, {5,5}, {6,5}, {6,6}, {0,0}, {8,5}, {8,6}, {8,8}, {10,5}, {10,6},
		{10,8}, {10,10}, {12,10}, {12,12} };
	NSUInteger v = (NSUInteger)f;
	*bw = *bh = 1;
	*bb = lv_bpp(f);
	if (v >= 160 && v <= 167) {             /* PVRTC: 2 bpp 8x4, 4 bpp 4x4, 8 bytes */
		*bw = (v == 160 || v == 161 || v == 164 || v == 165) ? 8 : 4;
		*bh = 4;
		*bb = 8;
	} else if (v >= 170 && v <= 183) {      /* EAC / ETC2: 4x4, 8 or 16 bytes */
		*bw = *bh = 4;
		*bb = (v >= 174 && v <= 179) ? 16 : 8;
	} else if ((v >= 186 && v <= 200) || (v >= 204 && v <= 218) || (v >= 222 && v <= 236)) {   /* sRGB, LDR, HDR */
		NSUInteger i = v >= 222 ? v - 222 : v >= 204 ? v - 204 : v - 186;
		if (astc[i][0] != 0) {
			*bw = astc[i][0];
			*bh = astc[i][1];
			*bb = 16;
		}
	}
}

/*
 * ---- the layout of a texture's storage ----
 * ImageIO asks the default device for it (-newTextureLayoutWithDescriptor:isHeapOrBufferBacked:): an ATX file with
 * "pre-twiddled" ASTC (PaperBoardUI's poster snapshots, always) holds the blocks in the GPU's own order, written through
 * -copyFromLinearBytes: and put back through -copyFromTextureMemory: when CoreGraphics has to decode the file on the CPU.
 * With no layout ImageIO writes the blocks as they are and "puts back" nothing: it decoded an empty buffer, the ASTC
 * error colour - the switcher's cards under a flat (0.7 0.3 0.7) wallpaper blur.
 * Ours is the order glCompressedTexImage2D takes: level after level, slice after slice, rows of blocks - and watermark
 * 0, so the files of a process with no Metal device (blocks as they are, watermark not set) and ours are the same.
 */
typedef struct {
	uint64_t v[2];
} LVWatermark;

@implementation LVTextureLayout {
	NSUInteger _w, _h, _slices, _levels, _bw, _bh, _bb;
}
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)d
{
	if ((self = [super init])) {
		_w = d.width > 0 ? d.width : 1;
		_h = d.height > 0 ? d.height : 1;
		_slices = (d.arrayLength > 0 ? d.arrayLength : 1) * (d.depth > 0 ? d.depth : 1) *
		    (d.textureType == MTLTextureTypeCube || d.textureType == MTLTextureTypeCubeArray ? 6 : 1);
		_levels = d.mipmapLevelCount > 0 ? d.mipmapLevelCount : 1;
		lv_block(d.pixelFormat, &_bw, &_bh, &_bb);
	}
	return self;
}
/* blocks in a row and rows of blocks of a level */
- (void)lv_level:(NSUInteger)level across:(NSUInteger *)across down:(NSUInteger *)down
{
	NSUInteger w = _w >> level, h = _h >> level;
	*across = ((w > 0 ? w : 1) + _bw - 1) / _bw;
	*down = ((h > 0 ? h : 1) + _bh - 1) / _bh;
}
- (NSUInteger)lv_offsetOfLevel:(NSUInteger)level slice:(NSUInteger)slice
{
	NSUInteger off = 0, across, down;
	for (NSUInteger l = 0; l < level; l++) {
		[self lv_level:l across:&across down:&down];
		off += across * down * _bb * _slices;
	}
	[self lv_level:level across:&across down:&down];
	return off + slice * across * down * _bb;
}
- (NSUInteger)size
{
	return [self lv_offsetOfLevel:_levels slice:0];
}
/* memory in this order into a texture of the same descriptor */
- (void)lv_fill:(id<MTLTexture>)t from:(const void *)memory
{
	const BOOL solid = t.textureType == MTLTextureType3D;
	for (NSUInteger l = 0; l < _levels; l++) {
		const NSUInteger w = MAX(_w >> l, (NSUInteger)1), h = MAX(_h >> l, (NSUInteger)1);
		const NSUInteger slices = solid ? MAX(_slices >> l, (NSUInteger)1) : _slices;
		NSUInteger across, down;
		[self lv_level:l across:&across down:&down];
		for (NSUInteger s = 0; s < slices; s++) {
			[t replaceRegion:MTLRegionMake3D(0, 0, solid ? s : 0, w, h, 1) mipmapLevel:l slice:solid ? 0 : s
			    withBytes:(const uint8_t *)memory + [self lv_offsetOfLevel:l slice:s] bytesPerRow:across * _bb
			    bytesPerImage:across * down * _bb];
		}
	}
}
- (NSUInteger)alignment
{
	return 16;
}
- (MTLSize)copyGranularity
{
	return MTLSizeMake(_bw, _bh, 1);
}
- (LVWatermark)watermark
{
	return (LVWatermark){ { 0, 0 } };
}
- (void)initializeTextureMemory:(void *)memory
{
	(void)memory;
}
- (void)finalizeTextureMemory:(void *)memory
{
	(void)memory;
}
- (void)lv_copy:(BOOL)toTexture memory:(uint8_t *)memory slice:(NSUInteger)slice level:(NSUInteger)level region:(MTLRegion)r
         linear:(uint8_t *)linear offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr
{
	NSUInteger across, down;
	if (memory == NULL || linear == NULL || level >= _levels || slice >= _slices) {
		return;
	}
	[self lv_level:level across:&across down:&down];
	NSUInteger x = r.origin.x / _bw, y = r.origin.y / _bh;
	NSUInteger n = (r.size.width + _bw - 1) / _bw, rows = (r.size.height + _bh - 1) / _bh;
	if (x >= across || y >= down) {
		return;
	}
	n = n > across - x ? across - x : n;
	rows = rows > down - y ? down - y : rows;
	if (bpr == 0) {
		bpr = n * _bb;
	}
	uint8_t *t = memory + [self lv_offsetOfLevel:level slice:slice] + (y * across + x) * _bb;
	uint8_t *l = linear + offset;
	for (NSUInteger i = 0; i < rows; i++, t += across * _bb, l += bpr) {
		if (toTexture) {
			memcpy(t, l, n * _bb);
		} else {
			memcpy(l, t, n * _bb);
		}
	}
}
- (void)copyFromLinearBytes:(const void *)linear linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)bpr
        linearBytesPerImage:(NSUInteger)bpi toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region
{
	(void)bpi;
	[self lv_copy:YES memory:memory slice:slice level:level region:region linear:(uint8_t *)linear offset:offset bytesPerRow:bpr];
}
- (void)copyFromTextureMemory:(const void *)memory textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level
                textureRegion:(MTLRegion)region toLinearBytes:(void *)linear linearOffset:(NSUInteger)offset
            linearBytesPerRow:(NSUInteger)bpr linearBytesPerImage:(NSUInteger)bpi
{
	(void)bpi;
	[self lv_copy:NO memory:(uint8_t *)memory slice:slice level:level region:region linear:linear offset:offset bytesPerRow:bpr];
}
@end

/* ---- the base: device, label, a log of messages not implemented ---- */
@implementation LVObject
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
	if ((self = [super init])) {
		_device = device;
	}
	return self;
}

/* SPI WebKit calls for every buffer, texture and command buffer: whom the memory is charged to, protected content */
- (int)setOwnerWithIdentity:(mach_port_t)identity { (void)identity; return KERN_SUCCESS; }
- (void)setProtectionOptions:(uint64_t)o { (void)o; }

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
	NSMethodSignature *s = [super methodSignatureForSelector:sel];
	if (s != nil) {
		return s;
	}
	fprintf(stderr, "LVMetal: %s -%s (not there: nil)\n", object_getClassName(self), sel_getName(sel));
	return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

- (void)forwardInvocation:(NSInvocation *)inv
{
	lv_forward_zero(self, inv);
}

- (uint64_t)globalTraceObjectID { return (uint64_t)(uintptr_t)self; }
- (NSUInteger)protectionOptions { return 0; }   /* (MTLResourceOptions SPI, asked per heap / command buffer by CMCapture) */
@end

/* ---- MTLBuffer ---- */
/*
 * The memory comes with the first use (-lv_back: the CPU asks for the contents, the GPU for the buffer, a texture is
 * made on it), as on a device where an untouched page costs nothing. iOS makes whole sets of effects it only wants
 * prepared (mediaserverd at its start: AppleCVAPhoto's portrait pipeline for each of 39 models, 31 buffers each).
 * lv_mtl_lazybuf=0: at once.
 */
static bool lv_heaplog(void);

/*
 * A program's block, kept with the C runtime only, as Apple's drivers do: .NET's games build theirs by hand and leave out
 * the class, and any message to one (copy, retain) crashes (osu!, at its first frame).
 */
extern void *_Block_copy(const void *);
extern void _Block_release(const void *);

@interface LVHandler : NSObject {
@public
	void *_block;
}
@end

@implementation LVHandler
- (void)dealloc
{
	_Block_release(_block);
}
@end

static LVHandler *
lv_handler(const void *block)
{
	LVHandler *h = [LVHandler new];
	h->_block = _Block_copy(block);
	return h;
}

/* (the time base of CACurrentMediaTime) */
static CFTimeInterval
lv_now(void)
{
	return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static void
lv_call_notify(LVHandler *h, id event, uint64_t v)
{
	struct block { void *isa; int flags, reserved; void (*invoke)(const void *, id, uint64_t); };
	((struct block *)h->_block)->invoke(h->_block, event, v);
}

static void
lv_call_handlers(NSArray *list, id arg)
{
	struct block { void *isa; int flags, reserved; void (*invoke)(const void *, id); };
	for (LVHandler *h in list) {
		((struct block *)h->_block)->invoke(h->_block, arg);
	}
}

/*
 * Buffers on the program's own memory (newBufferWithBytesNoCopy:). The GPU cannot see that memory, so it has a copy: what the program
 * changed since is copied before a commit's work, in pieces of 16 KB told by their sums, and what the GPU wrote goes back after
 * it. Only those the command buffer uses are looked at: the memory of others may be gone, a program may free it as soon as the
 * work that uses it is done, whatever still holds the buffer.
 */
#define LV_USER_PIECE 16384u
static _Atomic unsigned lv_nusers;

static uint64_t
lv_sum(const uint8_t *p, size_t n)
{
	uint64_t h[4] = { 1, 2, 3, 4 };
	for (; n >= 32; n -= 32, p += 32) {
		uint64_t w[4];
		memcpy(w, p, 32);
		for (unsigned i = 0; i < 4; i++) {
			h[i] = (h[i] ^ w[i]) * 0x9e3779b97f4a7c15ull;
			h[i] ^= h[i] >> 29;
		}
	}
	for (; n != 0; n--) {
		h[0] = (h[0] ^ *p++) * 0x100000001b3ull;
	}
	return (h[0] ^ h[1] * 3) + (h[2] ^ h[3] * 5) * 7;
}

@implementation LVBuffer
- (instancetype)initWithDevice:(id<MTLDevice>)device user:(void *)p length:(NSUInteger)length options:(MTLResourceOptions)options
                        freed:(const void *)block
{
	if (p == NULL || length == 0) {
		return nil;
	}
	if ((self = [self initWithDevice:device length:length options:options bytes:p])) {
		if (block != NULL) {
			_userFree = lv_handler(block);
			_userAt = p;
		}
		_sums = calloc((length + LV_USER_PIECE - 1) / LV_USER_PIECE, sizeof(*_sums));
		if (_sums != NULL && _gpu != NULL && lv_gpu()->buffer_seen != NULL) {
			_user = p;
			lv_gpu()->buffer_seen(_gpu);
			lv_nusers++;
		}
	}
	return self;
}

/* the program's changes to the GPU */
- (void)lv_userIn
{
	const uint8_t *p = _user;
	for (NSUInteger at = 0, i = 0; at < _length; at += LV_USER_PIECE, i++) {
		const size_t n = MIN((NSUInteger)LV_USER_PIECE, _length - at);
		const uint64_t sum = lv_sum(p + at, n);
		if (sum != _sums[i]) {
			memcpy((uint8_t *)_mem + at, p + at, n);
			_sums[i] = sum;
		}
	}
}

- (instancetype)initWithDevice:(id<MTLDevice>)device length:(NSUInteger)length options:(MTLResourceOptions)options
                         bytes:(const void *)bytes
{
	if ((self = [super initWithDevice:device])) {
		static int lazy = -1;
		if (lazy < 0) {
			lazy = lv_bootarg("lv_mtl_lazybuf", 1);
		}
		_length = length;
		_resourceOptions = options;
		if (bytes != NULL || !lazy) {
			if ([self lv_back] == NULL) {
				return nil;
			}
			if (bytes != NULL) {
				memcpy(_mem, bytes, length);
			}
		}
	}
	return self;
}

- (void *)lv_back
{
	void *m = atomic_load_explicit(&_backed, memory_order_acquire);
	if (m != NULL) {
		return m;
	}
	@synchronized (self) {
		if (_mem == NULL) {
			size_t sz = (_length + 16383) & ~(size_t)16383;
			const struct lvmtl_api *g = lv_gpu();
			/* (64 more: a texture in it may have to begin 32 bytes later, lvmtl_texture_buffer) */
			if (g != NULL && (_gpu = g->buffer_create(sz >= 1u << 20 ? sz + 64 : sz ? sz : 16384, &_mem)) != NULL) {
				_freeWhenDone = NO;
			} else {
				if (posix_memalign(&_mem, 16384, sz ? sz : 16384) != 0) {
					_mem = NULL;
					return NULL;
				}
				_freeWhenDone = YES;
			}
			memset(_mem, 0, sz ? sz : 16384);
			atomic_store_explicit(&_backed, _mem, memory_order_release);
		}
	}
	return _mem;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device iosurface:(IOSurfaceRef)surface
{
	if (surface == NULL) {
		return nil;
	}
	if ((self = [self initWithDevice:device length:IOSurfaceGetAllocSize(surface) options:0 bytes:NULL])) {
		_surface = (IOSurfaceRef)CFRetain(surface);
		_surfaceSeed = IOSurfaceGetSeed(surface) + 1;   /* (filled at the first use) */
	}
	return self;
}

- (void)dealloc
{
	if (_known) {
		lv_handle_gone((uintptr_t)_mem);
	}
	if (_freeWhenDone) {
		free(_mem);
	}
	if (_gpu != NULL) {
		lv_gpu()->res_destroy(_gpu);
	}
	if (_surface != NULL) {
		CFRelease(_surface);
	}
	if (_user != NULL) {
		lv_nusers--;
	}
	if (_userFree != nil) {
		struct block { void *isa; int flags, reserved; void (*invoke)(const void *, void *, NSUInteger); };
		const struct block *const b = ((LVHandler *)_userFree)->_block;
		b->invoke(b, _userAt, _length);
	}
	free(_sums);
}

- (lvmtl_res *)lv_gpuRes { (void)[self lv_back]; return _gpu; }

/* the surface's bytes into the GPU's copy, when the surface changed since the copy was made or written back */
- (void)lv_surfaceIn
{
	if (_surface == NULL || IOSurfaceGetSeed(_surface) == _surfaceSeed || [self lv_back] == NULL) {
		return;
	}
	if (IOSurfaceLock(_surface, kIOSurfaceLockReadOnly, NULL) == 0) {
		const void *base = IOSurfaceGetBaseAddress(_surface);
		if (base != NULL) {
			memcpy(_mem, base, MIN(_length, IOSurfaceGetAllocSize(_surface)));
		}
		IOSurfaceUnlock(_surface, kIOSurfaceLockReadOnly, NULL);
	}
	_surfaceSeed = IOSurfaceGetSeed(_surface);
}

/* the GPU's copy back into the surface (after the kernels that may have written it) */
- (void)lv_surfaceOut
{
	if (_user != NULL) {
		for (NSUInteger at = 0, i = 0; at < _length; at += LV_USER_PIECE, i++) {
			const size_t n = MIN((NSUInteger)LV_USER_PIECE, _length - at);
			memcpy((uint8_t *)_user + at, (const uint8_t *)_mem + at, n);
			_sums[i] = lv_sum((const uint8_t *)_user + at, n);
		}
		_behind = false;
		return;
	}
	if (_surface == NULL || [self lv_back] == NULL) {
		return;
	}
	if (IOSurfaceLock(_surface, 0, NULL) == 0) {
		void *base = IOSurfaceGetBaseAddress(_surface);
		if (base != NULL) {
			memcpy(base, _mem, MIN(_length, IOSurfaceGetAllocSize(_surface)));
		}
		IOSurfaceUnlock(_surface, 0, NULL);
	}
	_surfaceSeed = IOSurfaceGetSeed(_surface);      /* (what the surface holds is the GPU's copy) */
}

- (void *)contents
{
	if (_surface != NULL) {
		return IOSurfaceGetBaseAddress(_surface);
	}
	if (_user != NULL) {
		return _user;
	}
	void *m = [self lv_back];
	if (!_seen) {
		_seen = YES;
		if (_gpu != NULL && lv_gpu()->buffer_seen != NULL) {
			lv_gpu()->buffer_seen(_gpu);
		}
	}
	return m;
}
- (NSUInteger)allocatedSize { return _length; }
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (void)didModifyRange:(NSRange)range { (void)range; }
/* textures on this buffer's memory (CMCapture's pools: heaps of buffers seen as linear textures) */
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr
{
	if (offset >= _length || [self lv_back] == NULL) {
		return nil;
	}
	if (lv_heaplog()) {
		fprintf(stderr, "LVMetal: buffer %p (%lu bytes): texture at %#lx: %lux%lu fmt %lu usage %lu, %lu bytes a row\n",
		    (__bridge void *)self, (unsigned long)_length, (unsigned long)offset, (unsigned long)d.width, (unsigned long)d.height,
		    (unsigned long)d.pixelFormat, (unsigned long)d.usage, (unsigned long)bpr);
	}
	return [[LVTexture alloc] initWithDevice:self.device descriptor:d memory:(uint8_t *)_mem + offset bytesPerRow:bpr owner:self];
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset
                                     bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{
	(void)bpi;
	return [self newTextureWithDescriptor:d offset:offset bytesPerRow:bpr];
}
- (uint64_t)gpuAddress { return lv_handle_buffer(self); }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (BOOL)isAliasable { return NO; }
- (void)makeAliasable { }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
@end

/* ---- MTLTexture ---- */
@implementation LVTexture
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane
{
	if ((self = [super initWithDevice:device])) {
		_textureType = d.textureType;
		_pixelFormat = d.pixelFormat;
		_width = d.width;
		_height = d.height;
		_depth = d.depth ? d.depth : 1;
		_mipmapLevelCount = d.mipmapLevelCount ? d.mipmapLevelCount : 1;
		_arrayLength = d.arrayLength ? d.arrayLength : 1;
		_sampleCount = d.sampleCount ? d.sampleCount : 1;
		_usage = d.usage;
		_storageMode = d.storageMode;
		_swizzle = d.swizzle;
		if (surface != NULL) {
			_iosurface = (IOSurfaceRef)CFRetain(surface);
			_slices = 1;
			_rows = d.height;
			_iosurfacePlane = plane;
			_rowBytes = IOSurfaceGetBytesPerRowOfPlane(surface, plane);
			if (_rowBytes == 0) {
				_rowBytes = IOSurfaceGetBytesPerRow(surface);
			}
			[self lv_apartFor:d];
		} else {
			NSUInteger bw, bh, bb;
			lv_block(_pixelFormat, &bw, &bh, &bb);
			_rowBytes = (((_width + bw - 1) / bw) * bb + 63) & ~(NSUInteger)63;
			_rows = (_height + bh - 1) / bh;
			/* slices: cube faces x array (levels after the first are not kept yet) */
			NSUInteger faces = (_textureType == MTLTextureTypeCube || _textureType == MTLTextureTypeCubeArray) ? 6 : 1;
			_slices = faces * _arrayLength * _depth;
			_memSize = MAX(_rowBytes * _rows * _slices, (NSUInteger)64);
		}
	}
	return self;
}

/*
 * A texture of a surface that is drawn apart from it, and copied there when the command buffer is committed. When the screen lies on
 * its side the surfaces shown stay upright, and CoreAnimation asks for textures that lie on them turned (MTLTextureDescriptor's
 * rotation), for itself and for the CAMetalLayer of the app in front; an Apple GPU writes its tiles out turned. Every other drawable
 * is drawn so too: tiled and compressed is faster with pictures of many layers (PPSSPP: 40 -> 52 fps). lv_metal_apart=1: only the
 * turned ones, 0: none.
 */
- (void)lv_apartFor:(MTLTextureDescriptor *)d
{
	static int mode = -1;
	static SEL rotation, drawable;
	if (mode < 0) {
		rotation = sel_registerName("rotation");
		drawable = sel_registerName("isDrawable");
		mode = lv_bootarg("lv_metal_apart", 2);
	}
	if (mode == 0 || _textureType != MTLTextureType2D || IOSurfaceGetPlaneCount(_iosurface) > 1 || lv_bpp(_pixelFormat) == 0 ||
	    ![d respondsToSelector:rotation]) {
		return;
	}
	_turn = (uint8_t)(((NSUInteger (*)(id, SEL))objc_msgSend)(d, rotation) & 3);
	_apart = _turn != 0 || (mode == 2 && _width * _height >= 200000 && (_usage == MTLTextureUsageUnknown || (_usage & MTLTextureUsageRenderTarget)) &&
	    [d respondsToSelector:drawable] && ((BOOL (*)(id, SEL))objc_msgSend)(d, drawable));
}

/* (its first use; format: what the surface holds) */
- (BOOL)lv_apart:(const struct lvmtl_api *)g format:(MTLPixelFormat)format
{
	const bool srgb = format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB;
	const unsigned plain = (unsigned)format - (srgb ? 1 : 0);
	const bool side = (_turn & 1) != 0;
	if (g->texture_turn == NULL) {
		return NO;
	}
	_shown = g->texture_iosurface(IOSurfaceGetID(_iosurface), plain, (unsigned)(side ? _height : _width), (unsigned)(side ? _width : _height));
	_own = _shown != NULL ? g->texture_create(plain, MTLTextureType2D, (unsigned)_width, (unsigned)_height, 1, 1, 1,
	    (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | (_usage & MTLTextureUsageShaderWrite))) : NULL;
	_gpu = _own != NULL && srgb ? g->texture_view(_own, 0, 1, 0, 1, (unsigned)format) : _own;
	static _Atomic unsigned told;
	if (atomic_fetch_add(&told, 1) < 8) {
		fprintf(stderr, "LVMetal: %lux%lu fmt %lu on IOSurface %u, turned %u: drawn apart%s\n", (unsigned long)_width, (unsigned long)_height,
		    (unsigned long)format, IOSurfaceGetID(_iosurface), _turn, _gpu != NULL ? "" : ": no");
	}
	if (_gpu == NULL) {
		return NO;
	}
	g->texture_zero(_own);
	return YES;
}

+ (void)lv_ownOut:(NSArray *)list
{
	const struct lvmtl_api *g = lv_gpu();
	for (LVTexture *t in list) {
		const bool side = (t->_turn & 1) != 0;
		const unsigned w = (unsigned)(side ? t->_height : t->_width), h = (unsigned)(side ? t->_width : t->_height);
		if (t->_turn != 0) {
			g->texture_turn(t->_shown, t->_own, t->_turn, 0, 0, w, h);
		} else {
			g->texture_copy_box(t->_shown, 0, 0, 0, 0, t->_own, 0, 0, 0, 0, w, h);
		}
	}
}

/* a linear texture on a buffer's memory (the camera pipeline's): rows of bpr bytes, the buffer kept alive */
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLTextureDescriptor *)d memory:(uint8_t *)mem
                   bytesPerRow:(NSUInteger)bpr owner:(id)owner
{
	MTLTextureDescriptor *one = [d copy];
	one.textureType = MTLTextureType2D;
	one.width = 1;
	one.height = 1;
	one.arrayLength = 1;
	one.depth = 1;
	if ((self = [self initWithDevice:device descriptor:one iosurface:NULL plane:0])) {
		_memSize = 0;
		NSUInteger bw, bh, bb;
		lv_block(d.pixelFormat, &bw, &bh, &bb);
		_textureType = MTLTextureType2D;
		_width = d.width;
		_height = d.height;
		_depth = 1;
		_arrayLength = 1;
		_slices = 1;
		_rows = (_height + bh - 1) / bh;
		_rowBytes = bpr;
		_mem = mem;
		_memOwner = owner;
	}
	return self;
}

- (void)dealloc
{
	if (_memOwner == nil) {
		free(_mem);
	}
	if (_iosurface != NULL) {
		CFRelease(_iosurface);
	}
	if (_gpu != NULL && !_gpuShared) {
		lv_gpu()->res_destroy(_gpu);
	}
	if (_own != NULL && _own != _gpu) {
		lv_gpu()->res_destroy(_own);
	}
	if (_shown != NULL) {
		lv_gpu()->res_destroy(_shown);
	}
}

/* a view of levels and slices of another texture (not from its first ones: those are the texture itself, see
 * newTextureViewWithPixelFormat:) */
- (instancetype)initViewOf:(LVTexture *)t format:(MTLPixelFormat)format type:(MTLTextureType)type levels:(NSRange)levels
                    slices:(NSRange)slices
{
	if ((self = [super initWithDevice:t.device])) {
		_parent = t->_parent ?: t;
		_viewLevel = t->_viewLevel + levels.location;
		_viewSlice = t->_viewSlice + slices.location;
		_textureType = type;
		_pixelFormat = format;
		_width = MAX(t->_width >> levels.location, 1u);
		_height = MAX(t->_height >> levels.location, 1u);
		_depth = 1;
		_mipmapLevelCount = levels.length;
		_slices = slices.length;
		_arrayLength = (type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray) ? MAX(slices.length / 6, 1u) : slices.length;
		_sampleCount = t->_sampleCount;
		_usage = t->_usage;
		_storageMode = t->_storageMode;
		_swizzle = t->_swizzle;
		NSUInteger bw, bh, bb;
		lv_block(_pixelFormat, &bw, &bh, &bb);
		_rowBytes = (((_width + bw - 1) / bw) * bb + 63) & ~(NSUInteger)63;
		_rows = (_height + bh - 1) / bh;
	}
	return self;
}

/*
 * Pixel format 500: a whole 4:2:0 surface read as RGB (Portrait's colour guide and composite, AppleCVAPhoto). The
 * planes are textures of their own, and each dispatch that reads this one turns them into RGB first (lv_yuv:). The big
 * ones share one picture for that: a pool of them would cost mediaserverd 13 MB each.
 */
- (void)lv_yuvPlanes:(const struct lvmtl_api *)g
{
	for (NSUInteger p = 0; p < 2; p++) {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:p == 0 ? MTLPixelFormatR8Unorm : MTLPixelFormatRG8Unorm
		    width:p == 0 ? _width : (_width + 1) / 2 height:p == 0 ? _height : (_height + 1) / 2 mipmapped:NO];
		d.usage = MTLTextureUsageShaderRead;
		_yuv[p] = [[LVTexture alloc] initWithDevice:self.device descriptor:d iosurface:_iosurface plane:p];
	}
	_yuvVideo = IOSurfaceGetPixelFormat(_iosurface) == '420v';
	const unsigned usage = (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
	if (_width * _height <= 512 * 512) {
		_gpu = g->texture_create(MTLPixelFormatRGBA16Float, MTLTextureType2D, (unsigned)_width, (unsigned)_height, 1, 1, 1, usage);
		return;
	}
	static NSMutableDictionary<NSString *, NSValue *> *shared;
	@synchronized ([LVTexture class]) {
		if (shared == nil) {
			shared = [NSMutableDictionary dictionary];
		}
		NSString *key = [NSString stringWithFormat:@"%lux%lu", (unsigned long)_width, (unsigned long)_height];
		if (shared[key] == nil) {
			lvmtl_res *r = g->texture_create(MTLPixelFormatRGBA16Float, MTLTextureType2D, (unsigned)_width, (unsigned)_height, 1, 1, 1, usage);
			if (r != NULL) {
				shared[key] = [NSValue valueWithPointer:r];
			}
		}
		_gpu = shared[key].pointerValue;
		_gpuShared = YES;
	}
}
/* a picture of its own for a texture that draws sample (Photos: a pass may show several of one size) */
- (lvmtl_res *)lv_yuvOwn
{
	@synchronized (self) {
		if (_gpuShared) {
			lvmtl_res *r = lv_gpu()->texture_create(MTLPixelFormatRGBA8Unorm, MTLTextureType2D, (unsigned)_width, (unsigned)_height, 1, 1, 1,
			    (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
			if (r != NULL) {
				_gpu = r;
				_gpuShared = NO;
			}
		}
		return _gpu;
	}
}
- (BOOL)lv_yuv:(struct lvmtl_yuv *)u
{
	if (_yuv[0] == nil) {
		return NO;
	}
	*u = (struct lvmtl_yuv){ .rgb = _gpu, .y = [_yuv[0] lv_gpuRes], .cbcr = [_yuv[1] lv_gpuRes], .video = _yuvVideo };
	return YES;
}

static void
lv_swizzle(const struct lvmtl_api *g, lvmtl_res *r, MTLTextureSwizzleChannels c)
{
	const uint8_t s[4] = { c.red, c.green, c.blue, c.alpha }, same[4] = { 2, 3, 4, 5 }, none[4] = { 0 };
	if (r != NULL && g->texture_swizzle != NULL && memcmp(s, same, 4) != 0 && memcmp(s, none, 4) != 0) {
		g->texture_swizzle(r, s);
	}
}

/* the gallium texture (made at first use: an IOSurface imported, else level 0 of our memory uploaded) */
- (lvmtl_res *)lv_gpuRes
{
	const struct lvmtl_api *g = lv_gpu();
	if (g == NULL) {
		return NULL;
	}
	if (_parent != nil) {
		lvmtl_res *whole = [_parent lv_gpuRes];         /* (what the CPU wrote there goes up too) */
		@synchronized (self) {
			if (_gpu == NULL && !_gpuTried && whole != NULL && g->texture_view != NULL) {
				_gpuTried = YES;
				_gpu = g->texture_view(whole, (unsigned)_viewLevel, (unsigned)_mipmapLevelCount, (unsigned)_viewSlice, (unsigned)_slices,
				    _pixelFormat != _parent->_pixelFormat ? (unsigned)_pixelFormat : 0);
				lv_swizzle(g, _gpu, _swizzle);
				if (_gpu == NULL) {
					fprintf(stderr, "LVMetal: no view of %lux%lu fmt %lu, level %lu, slice %lu\n", (unsigned long)_parent->_width,
					    (unsigned long)_parent->_height, (unsigned long)_pixelFormat, (unsigned long)_viewLevel, (unsigned long)_viewSlice);
				}
			}
			atomic_store_explicit(&_ready, _gpu, memory_order_release);
			return _gpu;
		}
	}
	@synchronized (self) {
		if (!_gpuTried) {
			_gpuTried = YES;
			if (_iosurface != NULL && (_gpu = lv_canvas_for(g, _iosurface, _pixelFormat, _width, _height, _turn,
			    (_usage & MTLTextureUsageRenderTarget) != 0)) != NULL) {
				_canvas = _gpuShared = YES;
				_apart = NO;
			} else if (_pixelFormat == 500 && _iosurface != NULL && IOSurfaceGetPlaneCount(_iosurface) == 2) {
				[self lv_yuvPlanes:g];
			} else if (_iosurface != NULL) {
				/*
				 * Extended range formats on an 8-bit 'BGRA' surface (tulip: the Astronomy poster draws BGR10_XR_sRGB into
				 * PosterBoard's BGRA surfaces): the GPU must write what the surface holds, 8 bits a channel, or
				 * CoreAnimation reads packed 10-bit values as bytes (wrapped rainbow colours). sRGB ones stay sRGB.
				 */
				unsigned gfmt = (unsigned)_pixelFormat;
				if (gfmt >= 552 && gfmt <= 555 && IOSurfaceGetPixelFormat(_iosurface) == 'BGRA') {
					gfmt = (gfmt == 553 || gfmt == 555) ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
				}
				if (_apart && ![self lv_apart:g format:gfmt]) {
					_apart = NO;
				}
				if (!_apart) {
					_gpu = g->texture_iosurface(IOSurfaceGetID(_iosurface), gfmt, (unsigned)_width, (unsigned)_height);
				}
				if (_gpu == NULL && _textureType == MTLTextureType2D && _pixelFormat == 540 &&
				    IOSurfaceGetPlaneCount(_iosurface) == 2) {
					/*
					 * The camera's preview frames (VideoToolbox's rotation kernel reads the whole 420v/420f surface as one
					 * YCbCr texture, pixel format 540): no such GPU format here, so an RGBA8 copy holding Cr, Y, Cb, 1 per
					 * pixel, made on the CPU when the surface changed (read-only: nothing written back).
					 */
					_gpu = g->texture_create(70, (unsigned)_textureType, (unsigned)_width, (unsigned)_height, 1, 1, 1,
					    (unsigned)(_usage | MTLTextureUsageShaderRead));
					_staged = _stagedYUV = _gpu != NULL;
					_stagedSeed = IOSurfaceGetSeed(_iosurface) + 1;
					fprintf(stderr, "LVMetal: IOSurface %u (%lux%lu, two planes) as a YCbCr texture: %s\n",
					    IOSurfaceGetID(_iosurface), (unsigned long)_width, (unsigned long)_height, _staged ? "staged" : "no");
				}
				if (_gpu == NULL && _textureType == MTLTextureType2D && g->texture_iosurface_plane != NULL &&
				    IOSurfaceGetPlaneCount(_iosurface) == 2 && _iosurfacePlane < 2 && lv_bootarg("lv_mtl_planes", 1) > 0) {
					/* lavender: the plane in place (R8 luma, RG8 chroma; rows of a multiple of 64 bytes) */
					const uint8_t *b0 = IOSurfaceGetBaseAddress(_iosurface);
					const uint8_t *bp = IOSurfaceGetBaseAddressOfPlane(_iosurface, _iosurfacePlane);
					if (b0 != NULL && bp != NULL && bp >= b0) {
						_gpu = g->texture_iosurface_plane(IOSurfaceGetID(_iosurface), (unsigned)_pixelFormat, (unsigned)_width,
						    (unsigned)_height, (uint32_t)(bp - b0), (uint32_t)IOSurfaceGetBytesPerRowOfPlane(_iosurface, _iosurfacePlane));
					}
					static unsigned said_in, said_staged;
					if (_gpu != NULL ? said_in++ < 8 : said_staged++ < 8) {
						fprintf(stderr, "LVMetal: IOSurface %u plane %lu (%lux%lu fmt %lu, %zu bytes a row): %s\n", IOSurfaceGetID(_iosurface),
						    (unsigned long)_iosurfacePlane, (unsigned long)_width, (unsigned long)_height, (unsigned long)_pixelFormat,
						    IOSurfaceGetBytesPerRowOfPlane(_iosurface, _iosurfacePlane), _gpu != NULL ? "in place" : "copied");
					}
				}
				if (_gpu == NULL && _textureType == MTLTextureType2D) {
					/* (a plane of a two-plane surface too: the camera's rotated preview planes, R32Uint views) */
					/*
					 * Rows the GPU cannot take (VideoToolbox's 650-pixel R8 surfaces: 656 bytes, not a multiple of 64):
					 * a GPU texture of its own, filled from the surface when the surface changed and written back after
					 * a commit that wrote it (CollectionsPoster crashed on the missing image, run vtk)
					 */
					_gpu = g->texture_create((unsigned)_pixelFormat, (unsigned)_textureType, (unsigned)_width, (unsigned)_height,
					    1, 1, 1, (unsigned)(_usage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
					_staged = _gpu != NULL;
					_stagedSeed = IOSurfaceGetSeed(_iosurface) + 1;     /* (filled at the first use) */
					fprintf(stderr, "LVMetal: IOSurface %u (%lux%lu fmt %lu, %zu bytes a row) staged: %s\n",
					    IOSurfaceGetID(_iosurface), (unsigned long)_width, (unsigned long)_height, (unsigned long)_pixelFormat,
					    IOSurfaceGetBytesPerRow(_iosurface), _staged ? "yes" : "no");
				}
			} else if (_memOwner != nil && ((LVBuffer *)_memOwner)->_gpu != NULL && g->texture_buffer != NULL &&
			    lv_bootarg("lv_mtl_linear", 1) > 0 &&
			    (_gpu = g->texture_buffer(((LVBuffer *)_memOwner)->_gpu, (unsigned)_pixelFormat, (unsigned)_width,
			    (unsigned)_height, (size_t)(_mem - (uint8_t *)((LVBuffer *)_memOwner)->_mem), _rowBytes)) != NULL) {
				_inBuffer = YES;
			} else {
				if (_memOwner != nil) {
					static int told;
					if (told++ < 8) {
						fprintf(stderr, "LVMetal: texture %lux%lu fmt %lu on a buffer of %lu bytes (at %lu, rows of %lu): a copy\n",
						    (unsigned long)_width, (unsigned long)_height, (unsigned long)_pixelFormat,
						    (unsigned long)((LVBuffer *)_memOwner).length, (unsigned long)[self bufferOffset], (unsigned long)_rowBytes);
					}
				}
				_gpu = g->texture_create((unsigned)_pixelFormat, (unsigned)_textureType, (unsigned)_width, (unsigned)_height,
				    (unsigned)_depth, (unsigned)_arrayLength, (unsigned)_mipmapLevelCount, (unsigned)_usage);
				_dirty = _mem != NULL;
				if (_gpu != NULL && !_dirty && g->texture_zero != NULL) {
					g->texture_zero(_gpu);
				}
			}
			lv_swizzle(g, _gpu, _swizzle);
			if (_gpu == NULL) {
				fprintf(stderr, "LVMetal: no GPU texture for %lux%lu fmt %lu type %lu%s\n", (unsigned long)_width,
				    (unsigned long)_height, (unsigned long)_pixelFormat, (unsigned long)_textureType,
				    _iosurface != NULL ? " (IOSurface)" : "");
			}
		}
		if (_staged && IOSurfaceGetSeed(_iosurface) != _stagedSeed) {
			if (IOSurfaceLock(_iosurface, kIOSurfaceLockReadOnly, NULL) == 0) {
				if (_stagedYUV) {
					const uint8_t *y = IOSurfaceGetBaseAddressOfPlane(_iosurface, 0);
					const uint8_t *c = IOSurfaceGetBaseAddressOfPlane(_iosurface, 1);
					size_t yb = IOSurfaceGetBytesPerRowOfPlane(_iosurface, 0), cb = IOSurfaceGetBytesPerRowOfPlane(_iosurface, 1);
					size_t w = _width & ~(NSUInteger)1, h = _height & ~(NSUInteger)1;
					uint32_t *rgba = malloc(w * h * 4);
					if (rgba != NULL && y != NULL && c != NULL) {
						for (size_t r = 0; r < h; r++) {
							const uint8_t *yr = y + r * yb, *cr = c + (r / 2) * cb;
							uint32_t *o = rgba + r * w;
							for (size_t x = 0; x < w; x++) {
								/* as Apple's YCbCr formats sample: G = Y, B = Cb, R = Cr */
								o[x] = (uint32_t)cr[x | 1] | (uint32_t)yr[x] << 8 | (uint32_t)cr[x & ~(size_t)1] << 16 | 0xff000000u;
							}
						}
						g->texture_upload(_gpu, 0, 0, 0, 0, 0, (unsigned)w, (unsigned)h, 1, rgba, (unsigned)(w * 4),
						    (unsigned)(w * 4 * h));
					}
					free(rgba);
				} else {
					g->texture_upload(_gpu, 0, 0, 0, 0, 0, (unsigned)_width, (unsigned)_height, 1, [self lv_stagedBase],
					    [self lv_stagedRowBytes], [self lv_stagedRowBytes] * _height);
					lv_stage_note("in", self, [self lv_stagedBase], [self lv_stagedRowBytes]);
				}
				IOSurfaceUnlock(_iosurface, kIOSurfaceLockReadOnly, NULL);
			}
			_stagedSeed = IOSurfaceGetSeed(_iosurface);
		}
		if (_inBuffer) {
			_dirty = NO;
		}
		if (_gpu != NULL && _dirty && _mem != NULL) {
			_dirty = NO;
			if (_textureType == MTLTextureType3D) {
				g->texture_upload(_gpu, 0, 0, 0, 0, 0, (unsigned)_width, (unsigned)_height, (unsigned)_depth, _mem, _rowBytes,
				    _rowBytes * _rows);
			} else {
				for (NSUInteger sl = 0; sl < _slices; sl++) {
					g->texture_upload(_gpu, 0, (unsigned)sl, 0, 0, 0, (unsigned)_width, (unsigned)_height, 1,
					    _mem + _rowBytes * _rows * sl, _rowBytes, _rowBytes * _rows);
				}
			}
		}
		if (!_staged && !_dirty && _yuv[0] == nil) {
			atomic_store_explicit(&_ready, _gpu, memory_order_release);
		}
		return _gpu;
	}
}

/* the staged textures that the command buffer being committed on this thread has written (-[LVCommandBuffer commit]). One
 * list for all the threads let one copy back a picture that another had only begun to draw. */
static __thread void *lv_staged_written;
static __thread void *lv_own_written;          /* the same for pictures drawn apart (_own) */
/*
 * tulip: this thread's commit draws on a surface of a still picture's size. iOS hands that to the encoder right after the
 * commit and leaves the wait to the kernel, which here knows nothing of the GPU's work: the first photo after a boot (its
 * kernels are still being compiled) was read before it was drawn and came out solid green. So such a commit does wait.
 */
#define LV_STILL_PIXELS 6000000ul
static __thread BOOL lv_still_written;
static __thread BOOL lv_surface_written;       /* an IOSurface since the last commit of this thread */

/* lv_mst=N: N lines of staged-texture traffic (surface, plane, view, bytes in the middle) */
static void
lv_stage_note(const char *what, LVTexture *t, const uint8_t *base, unsigned bpr)
{
	static int left = -1;
	if (left < 0) {
		left = (int)lv_bootarg("lv_mst", 0);
	}
	if (left <= 0 || base == NULL) {
		return;
	}
	left--;
	size_t mid = (size_t)(t->_height / 2) * bpr + bpr / 2;
	const uint8_t *m = base + (mid & ~(size_t)7);
	unsigned long sum = 0;
	for (unsigned r = 0; r < t->_height; r += (unsigned)MAX(t->_height / 16, 1u)) {
		for (unsigned x = 0; x < bpr; x += MAX(bpr / 16, 1u)) {
			sum += base[(size_t)r * bpr + x];
		}
	}
	/* a 3 x 3 grid (at 1/4, 1/2, 3/4 of each side) of first bytes: is it a picture, flat, or flat per triangle? */
	char grid[64];
	int gl = 0;
	NSUInteger bpp = MAX(lv_bpp(t->_pixelFormat), 1u);
	for (unsigned gy = 1; gy <= 3; gy++) {
		for (unsigned gx = 1; gx <= 3; gx++) {
			size_t o = (size_t)(t->_height * gy / 4) * bpr + (size_t)(t->_width * gx / 4) * bpp;
			gl += snprintf(grid + gl, sizeof(grid) - (size_t)gl, "%s%02x", gx == 1 && gy > 1 ? "/" : (gx > 1 ? " " : ""), base[o]);
		}
	}
	/* chroma planes (2 bytes a texel, Cb Cr) of 1000+ wide: 8 x 8 texel blocks no camera picture has (both above
	 * 200: magenta, both below 50: green), as xnu's lv_ave_chk counts them in what the encoder gets */
	char chk[96] = "";
	if (bpp == 2 && t->_iosurfacePlane == 1 && t->_width >= 1000) {
		unsigned mag = 0, grn = 0, fx = 0, fy = 0;
		for (unsigned by = 0; by + 8 <= t->_height; by += 8) {
			for (unsigned bx = 0; bx + 8 <= t->_width; bx += 8) {
				unsigned cb = 0, cr = 0;
				for (unsigned r = 0; r < 8; r += 2) {
					const uint8_t *c = base + (size_t)(by + r) * bpr + (size_t)bx * 2;
					for (unsigned k = 0; k < 8; k += 2) {
						cb += c[k * 2];
						cr += c[k * 2 + 1];
					}
				}
				cb /= 16;
				cr /= 16;
				if ((cb > 200 && cr > 200) || (cb < 50 && cr < 50)) {
					if (mag + grn == 0) {
						fx = bx;
						fy = by;
					}
					mag += cb > 200;
					grn += cb < 50;
				}
			}
		}
		snprintf(chk, sizeof(chk), ", blocks %u magenta %u green (first at texel %u,%u)", mag, grn, fx, fy);
	}
	fprintf(stderr, "LVMetal: staged %s: IOSurface %u plane %lu view %lux%lu fmt %lu, mid %02x %02x %02x %02x, sum of 256 %lu, grid %s%s\n",
	    what, IOSurfaceGetID(t->_iosurface), (unsigned long)t->_iosurfacePlane, (unsigned long)t->_width,
	    (unsigned long)t->_height, (unsigned long)t->_pixelFormat, m[0], m[1], m[2], m[3], sum, grid, chk);
}

static NSMutableArray *lv_written_seen;      /* (lv_mst: imported IOSurface targets, their content after the commit) */

/*
 * lv_mst DIAG: chroma (RG8 / R16Uint) textures NRF's passes write, noted per encoder; commit reads each back through
 * the GPU after that encoder ran (an imported surface read by the CPU shows its cache, not what the GPU wrote) and
 * counts the texels no camera picture has (Cb and Cr both below 50: green, both above 200: magenta).
 */
static char lv_diag_key;

/* lv_fusdiag: the low-light fusion's textures (R8 / R16Float / RG16Float levels), their range per channel */
static unsigned
lv_diag_bpp(MTLPixelFormat f)
{
	switch (f) {
	case MTLPixelFormatR8Unorm: return 1;
	case MTLPixelFormatRG8Unorm: return 2 | 0x100;      /* (0x100: two channels of 8 bits) */
	case MTLPixelFormatR16Float: return 2;
	case MTLPixelFormatRG16Float: return 4;
	default: return 0;
	}
}

static void
lv_diag_note(id enc, id<MTLTexture> t, NSString *label)
{
	BOOL fus = t != nil && lv_diag_bpp(t.pixelFormat) != 0 && lv_bootarg("lv_fusdiag", 0) > 0;
	if (!fus && (t == nil || (t.pixelFormat != MTLPixelFormatRG8Unorm && t.pixelFormat != MTLPixelFormatR16Uint) ||
	    lv_bootarg("lv_mst", 0) <= 0)) {
		return;
	}
	NSMutableArray *a = objc_getAssociatedObject(enc, &lv_diag_key);
	if (a == nil) {
		a = [NSMutableArray array];
		objc_setAssociatedObject(enc, &lv_diag_key, a, OBJC_ASSOCIATION_RETAIN);
	}
	[a addObject:@[ t, label ]];
}

static void
lv_diag_check(id enc, const struct lvmtl_api *g)
{
	NSArray *a = objc_getAssociatedObject(enc, &lv_diag_key);
	if (a.count == 0 || g->texture_download == NULL) {
		return;
	}
	static int left = -1;
	if (left < 0) {
		left = lv_bootarg("lv_fusdiag", 0) > 0 ? 800 : 120;
	}
	g->flush(1);
	for (NSArray *e in a) {
		id<MTLTexture> t = e[0];
		lvmtl_res *r = [(id)t respondsToSelector:@selector(lv_gpuRes)] ? [(id)t lv_gpuRes] : NULL;
		size_t w = t.width, h = t.height;
		uint8_t *px = r != NULL ? malloc(w * h * 2) : NULL;
		if (px == NULL || left <= 0) {
			free(px);
			continue;
		}
		left--;
		const unsigned bppk = (lv_bootarg("lv_fusdiag", 0) > 0 || t.pixelFormat != MTLPixelFormatRG8Unorm) ?
		    lv_diag_bpp(t.pixelFormat) : 0;
		const unsigned bpp = bppk & 0xff;
		const bool u8 = bpp == 1 || (bppk & 0x100);
		if (bpp != 0) {
			uint8_t *fp = realloc(px, w * h * bpp);
			if (fp == NULL) {
				free(px);
				continue;
			}
			px = fp;
			g->texture_download(r, 0, 0, 0, 0, (unsigned)w, (unsigned)h, px, w * bpp);
			const unsigned nc = u8 ? bpp : bpp / 2;
			double sum[2] = { 0, 0 }, lo[2] = { 1e9, 1e9 }, hi[2] = { -1e9, -1e9 };
			for (size_t i = 0; i < w * h; i++) {
				for (unsigned c = 0; c < nc; c++) {
					double v = u8 ? px[i * nc + c] / 255.0 : (double)((const __fp16 *)px)[i * nc + c];
					sum[c] += v;
					lo[c] = v < lo[c] ? v : lo[c];
					hi[c] = v > hi[c] ? v : hi[c];
				}
			}
			fprintf(stderr, "LVMetal: fusdiag %s %zux%zu fmt %lu: mean %.3f (%.3f..%.3f)%s", [e[1] UTF8String], w, h,
			    (unsigned long)t.pixelFormat, sum[0] / (w * h), lo[0], hi[0], nc > 1 ? "," : "\n");
			if (nc > 1) {
				fprintf(stderr, " %.3f (%.3f..%.3f)\n", sum[1] / (w * h), lo[1], hi[1]);
			}
			free(px);
			continue;
		}
		g->texture_download(r, 0, 0, 0, 0, (unsigned)w, (unsigned)h, px, w * 2);
		unsigned grn = 0, mag = 0, fx = 0, fy = 0;
		unsigned long sb = 0, sr = 0;
		for (size_t y = 0; y < h; y++) {
			for (size_t x = 0; x < w; x++) {
				unsigned cb = px[(y * w + x) * 2], cr = px[(y * w + x) * 2 + 1];
				sb += cb;
				sr += cr;
				if ((cb < 50 && cr < 50) || (cb > 200 && cr > 200)) {
					if (grn + mag == 0) {
						fx = (unsigned)x;
						fy = (unsigned)y;
					}
					grn += cb < 50;
					mag += cb > 200;
				}
			}
		}
		fprintf(stderr, "LVMetal: diag %s %zux%zu: %u green %u magenta texels (first at %u,%u), mean %lu %lu\n",
		    [e[1] UTF8String], w, h, grn, mag, fx, fy, sb / (w * h), sr / (w * h));
		free(px);
	}
	objc_setAssociatedObject(enc, &lv_diag_key, nil, OBJC_ASSOCIATION_RETAIN);
}

- (void)lv_gpuWillWrite
{
	[_parent lv_gpuWillWrite];
	if (_iosurface != NULL && IOSurfaceGetWidth(_iosurface) * IOSurfaceGetHeight(_iosurface) >= LV_STILL_PIXELS) {
		lv_still_written = YES;
	}
	lv_surface_written |= _iosurface != NULL;
	if (!_gpuWritten && !_staged && _iosurface != NULL) {
		IOSurfaceSetValue(_iosurface, CFSTR("lv-gpuw"), (__bridge CFNumberRef)@1);     /* the kernel makes it fresh for readers */
	}
	_gpuWritten = YES;
	if (!_staged && _iosurface != NULL && lv_bootarg("lv_mst", 0) > 0) {
		@synchronized ([LVTexture class]) {
			if (lv_written_seen == nil) {
				lv_written_seen = [NSMutableArray array];
			}
			if (![lv_written_seen containsObject:self]) {
				[lv_written_seen addObject:self];
			}
		}
	}
	if (_own != NULL && lv_own_written != NULL) {
		NSMutableArray *list = (__bridge NSMutableArray *)lv_own_written;
		if (![list containsObject:self]) {
			[list addObject:self];
		}
	}
	if (_staged && lv_staged_written != NULL) {
		NSMutableArray *list = (__bridge NSMutableArray *)lv_staged_written;
		if (![list containsObject:self]) {
			[list addObject:self];
		}
	}
}

+ (void)lv_stagedBack:(NSMutableArray *)written
{
	NSArray *list = [written copy], *seen = nil;
	[written removeAllObjects];
	@synchronized ([LVTexture class]) {
		seen = lv_written_seen;
		lv_written_seen = nil;
	}
	for (LVTexture *t in seen) {
		if (IOSurfaceLock(t->_iosurface, kIOSurfaceLockReadOnly, NULL) == 0) {
			lv_stage_note("written", t, [t lv_base], (unsigned)t->_rowBytes);
			IOSurfaceUnlock(t->_iosurface, kIOSurfaceLockReadOnly, NULL);
		}
	}
	const struct lvmtl_api *g = lv_gpu();
	for (LVTexture *t in list) {
		/* (under the texture's lock: a commit on another thread must not see the surface's new seed before _stagedSeed
		 * has it, or it would fill the GPU's copy from the surface again) */
		@synchronized (t) {
			if (g == NULL || g->texture_download == NULL || IOSurfaceLock(t->_iosurface, 0, NULL) != 0) {
				continue;
			}
			if (!t->_stagedYUV) {
				g->texture_download(t->_gpu, 0, 0, 0, 0, (unsigned)t->_width, (unsigned)t->_height, [t lv_stagedBase],
				    [t lv_stagedRowBytes]);
				lv_stage_note("back", t, [t lv_stagedBase], [t lv_stagedRowBytes]);
			}
			IOSurfaceUnlock(t->_iosurface, 0, NULL);
			t->_stagedSeed = IOSurfaceGetSeed(t->_iosurface);      /* (what it holds is the GPU copy) */
		}
	}
}

/* a staged texture's surface memory: its plane's in a surface of several planes */
- (uint8_t *)lv_stagedBase
{
	return IOSurfaceGetPlaneCount(_iosurface) > 1 ? (uint8_t *)IOSurfaceGetBaseAddressOfPlane(_iosurface, _iosurfacePlane)
	    : (uint8_t *)IOSurfaceGetBaseAddress(_iosurface);
}

- (unsigned)lv_stagedRowBytes
{
	return (unsigned)(IOSurfaceGetPlaneCount(_iosurface) > 1 ? IOSurfaceGetBytesPerRowOfPlane(_iosurface, _iosurfacePlane)
	    : IOSurfaceGetBytesPerRow(_iosurface));
}

- (uint8_t *)lv_base
{
	if (_iosurface != NULL) {
		return (uint8_t *)IOSurfaceGetBaseAddressOfPlane(_iosurface, _iosurfacePlane) ?: (uint8_t *)IOSurfaceGetBaseAddress(_iosurface);
	}
	if (_mem == NULL && _memSize != 0) {
		@synchronized (self) {
			_mem = _mem ?: calloc(1, _memSize);
		}
	}
	return _mem;
}

/*
 * CoreAnimation's wallpaper is four or five pictures over each other, and a third to a half of each is empty: lv_hide leaves
 * that out, and what is under the opaque parts. Looked at on the side, once for each picture that a third frame draws.
 */
static NSData *
lv_map_make(const uint8_t *px, size_t rowBytes, unsigned w, unsigned h)
{
	const unsigned cw = (w + LV_MAPPED - 1) / LV_MAPPED, ch = (h + LV_MAPPED - 1) / LV_MAPPED, words = (cw + 63) / 64;
	NSMutableData *const d = [NSMutableData dataWithLength:sizeof(struct lv_map) + (size_t)words * ch * 16];
	struct lv_map *const m = d.mutableBytes;
	uint32_t *const any = malloc(cw * 8), *const all = any + cw;
	if (m == NULL || any == NULL) {
		free(any);
		return nil;
	}
	*m = (struct lv_map){ .w = cw, .h = ch, .words = words };
	for (unsigned cy = 0; cy < ch; cy++) {
		memset(any, 0, cw * 4);
		memset(all, 0xff, cw * 4);
		for (unsigned y = cy * LV_MAPPED; y < MIN(h, (cy + 1) * LV_MAPPED); y++) {
			const uint32_t *const row = (const uint32_t *)(const void *)(px + y * rowBytes);
			for (unsigned cx = 0; cx < w / LV_MAPPED; cx++) {
				uint32_t o = 0, a = ~0u;
				for (unsigned x = 0; x < LV_MAPPED; x++) {
					o |= row[cx * LV_MAPPED + x];
					a &= row[cx * LV_MAPPED + x];
				}
				any[cx] |= o;
				all[cx] &= a;
			}
			for (unsigned x = w / LV_MAPPED * LV_MAPPED; x < w; x++) {
				any[cw - 1] |= row[x];
				all[cw - 1] &= row[x];
			}
		}
		for (unsigned cx = 0; cx < cw; cx++) {
			m->row[cy * words + cx / 64] |= (uint64_t)(any[cx] != 0) << cx % 64;
			m->row[(ch + cy) * words + cx / 64] |= (uint64_t)(all[cx] >> 24 != 255) << cx % 64;
		}
	}
	free(any);
	return d;
}

- (NSData *)lv_map
{
	if (_gpuWritten || _iosurface != NULL || _memOwner != nil || _parent != nil || _textureType != MTLTextureType2D || _mipmapLevelCount != 1 ||
	    _slices != 1 || _width * _height < 200000 || (_pixelFormat != MTLPixelFormatRGBA8Unorm && _pixelFormat != MTLPixelFormatBGRA8Unorm &&
	    _pixelFormat != MTLPixelFormatRGBA8Unorm_sRGB && _pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB)) {
		return nil;
	}
	@synchronized (self) {
		if (_map != nil || _mapMaking || _dirty || _mem == NULL || _mapMade >= 8 || ++_mapSeen < 3) {
			return _map;            /* (one that changes again and again: 8 times, then no more) */
		}
		if (_swizzle.red != 2 || _swizzle.green != 3 || _swizzle.blue != 4 || _swizzle.alpha != 5) {
			return nil;             /* (not the channels as they are) */
		}
		_mapMaking = YES;
		_mapMade++;
		const uint32_t fills = atomic_load(&_fills);
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			NSData *const map = lv_map_make(self->_mem, self->_rowBytes, (unsigned)self->_width, (unsigned)self->_height);
			@synchronized (self) {
				self->_mapMaking = NO;
				if (atomic_load(&self->_fills) == fills) {      /* (else it was written meanwhile) */
					self->_map = map;
				}
			}
		});
	}
	return nil;
}

/* what the texture holds is on the GPU, and the CPU's copy (if there is one at all) is behind it */
- (lvmtl_res *)lv_onGPU
{
	return (_iosurface == NULL || _apart) && _memOwner == nil && _gpu != NULL && (_gpuWritten || _mem == NULL) ? [self lv_gpuRes] : NULL;
}

- (IOSurfaceRef)iosurface { return _iosurface; }
- (NSUInteger)iosurfacePlane { return _iosurfacePlane; }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return NO; }
- (BOOL)isShareable { return NO; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (MTLResourceOptions)resourceOptions { return MTLResourceStorageModeShared; }
- (NSUInteger)allocatedSize { return _rowBytes * _height; }
- (NSUInteger)bufferBytesPerRow { return _rowBytes; }
- (id<MTLTexture>)parentTexture { return _parent; }
- (NSUInteger)parentRelativeLevel { return _viewLevel; }
- (NSUInteger)parentRelativeSlice { return _viewSlice; }
- (id<MTLBuffer>)buffer { return (id<MTLBuffer>)_memOwner; }
- (NSUInteger)bufferOffset { return _memOwner != nil ? (NSUInteger)(_mem - (uint8_t *)((LVBuffer *)_memOwner)->_mem) : 0; }
- (id<MTLResource>)rootResource { return nil; }
- (MTLTextureSwizzleChannels)swizzle { return _swizzle; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (BOOL)isAliasable { return NO; }
- (void)makeAliasable { }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }

- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes
          bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi
{
	if (_parent != nil) {
		[_parent replaceRegion:region mipmapLevel:level + _viewLevel slice:slice + _viewSlice withBytes:bytes bytesPerRow:bpr
		    bytesPerImage:bpi];
		return;
	}
	const BOOL solid = _textureType == MTLTextureType3D;
	const NSUInteger first = solid ? region.origin.z : slice;
	if (lv_capture_on() != 0) {
		lv_capture_note("region", _gpu, NULL, NULL, 0, 0, 0, [NSString stringWithFormat:@"\"box\":[%lu,%lu,%lu,%lu],\"level\":%lu,\"slice\":%lu,"
		    "\"fmt\":%lu,\"size\":[%lu,%lu],\"tex\":\"%p\"", (unsigned long)region.origin.x, (unsigned long)region.origin.y,
		    (unsigned long)region.size.width, (unsigned long)region.size.height, (unsigned long)level, (unsigned long)slice,
		    (unsigned long)_pixelFormat, (unsigned long)_width, (unsigned long)_height, (__bridge void *)self]);
	}
	const BOOL whole = _pixelFormat >= MTLPixelFormatPVRTC_RGB_2BPP && _pixelFormat <= MTLPixelFormatPVRTC_RGBA_4BPP_sRGB;
	if (bytes != NULL && (level != 0 || whole) && level < _mipmapLevelCount && _iosurface == NULL && _memOwner == nil) {
		/* (the CPU's copy has the first level only: the others go straight to the GPU's texture; and PVRTC, which has no rows) */
		lvmtl_res *r = [self lv_gpuRes];
		if (r != NULL) {
			NSUInteger bw, bh, bb;
			lv_block(_pixelFormat, &bw, &bh, &bb);
			const size_t row = bpr != 0 ? bpr : (region.size.width + bw - 1) / bw * bb;
			lv_gpu()->texture_upload(r, (unsigned)level, solid ? 0 : (unsigned)slice, (unsigned)region.origin.x, (unsigned)region.origin.y,
			    solid ? (unsigned)region.origin.z : 0, (unsigned)region.size.width, (unsigned)region.size.height,
			    solid ? (unsigned)region.size.depth : 1, bytes, row, bpi != 0 ? bpi : row * ((region.size.height + bh - 1) / bh));
		}
		return;
	}
	if (level != 0 || bytes == NULL || first >= _slices || region.origin.x >= _width || region.origin.y >= _height) {
		return;
	}
	const NSUInteger planes = solid ? MIN(region.size.depth, _slices - first) : 1;
	NSUInteger bw, bh, bb;
	lv_block(_pixelFormat, &bw, &bh, &bb);
	atomic_fetch_add(&_fills, 1);
	lvmtl_res *gpu = [self lv_onGPU];
	if (gpu != NULL) {
		/* straight into the GPU's texture: it holds what the CPU's copy does not */
		const NSUInteger w = MIN(region.size.width, _width - region.origin.x), h = MIN(region.size.height, _height - region.origin.y);
		const size_t row = bpr != 0 ? bpr : (w + bw - 1) / bw * bb;
		lv_gpu()->texture_upload(gpu, 0, solid ? 0 : (unsigned)slice, (unsigned)region.origin.x, (unsigned)region.origin.y,
		    solid ? (unsigned)first : 0, (unsigned)w, (unsigned)h, (unsigned)planes, bytes, row,
		    bpi != 0 ? bpi : row * ((h + bh - 1) / bh));
		return;
	}
	uint8_t *base = [self lv_base];
	if (base == NULL) {
		return;
	}
	NSUInteger ox = region.origin.x / bw * bb, oy = region.origin.y / bh, rows = (region.size.height + bh - 1) / bh;
	NSUInteger w = MIN((region.size.width + bw - 1) / bw * bb, _rowBytes - ox);
	const NSUInteger from = bpr != 0 ? bpr : (region.size.width + bw - 1) / bw * bb;       /* (PVRTC's is always 0) */
	for (NSUInteger z = 0; z < planes; z++) {
		uint8_t *to = base + _rowBytes * _rows * (first + z);
		for (NSUInteger y = 0; y < rows && oy + y < _rows; y++) {
			memcpy(to + (oy + y) * _rowBytes + ox, (const uint8_t *)bytes + z * bpi + y * from, MIN(w, from));
		}
	}
	@synchronized (self) {          /* (-lv_gpuRes of another thread is not to call it ready in between) */
		_dirty = YES;
		_map = nil;
		_mapSeen = 0;
		atomic_store_explicit(&_ready, NULL, memory_order_release);
	}
}

- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level withBytes:(const void *)bytes bytesPerRow:(NSUInteger)bpr
{
	[self replaceRegion:region mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:bpr bytesPerImage:0];
}

- (void)getBytes:(void *)out bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
{
	if (_parent != nil) {
		[_parent getBytes:out bytesPerRow:bpr bytesPerImage:bpi fromRegion:region mipmapLevel:level + _viewLevel
		    slice:slice + _viewSlice];
		return;
	}
	const BOOL solid = _textureType == MTLTextureType3D;
	const NSUInteger first = solid ? region.origin.z : slice;
	if (first >= _slices || out == NULL) {
		return;
	}
	const NSUInteger planes = solid ? MIN(region.size.depth, _slices - first) : 1;
	const struct lvmtl_api *g = lv_gpu();
	lvmtl_res *gpu = [self lv_onGPU] ?: (_gpuWritten && _iosurface == NULL ? _gpu : NULL);
	if (gpu == NULL && level != 0 && _iosurface == NULL && _memOwner == nil) {
		gpu = [self lv_gpuRes];
	}
	if (gpu != NULL && g->texture_download != NULL) {
		static int told;
		if (told++ < 4) {
			fprintf(stderr, "LVMetal: getBytes %lux%lu of a GPU-drawn %lux%lu texture (read back from the GPU)\n",
			    (unsigned long)region.size.width, (unsigned long)region.size.height, (unsigned long)_width, (unsigned long)_height);
		}
		for (NSUInteger z = 0; z < planes; z++) {
			g->texture_download(gpu, (unsigned)level, (unsigned)(first + z), (unsigned)region.origin.x, (unsigned)region.origin.y,
			    (unsigned)region.size.width, (unsigned)region.size.height, (uint8_t *)out + z * bpi, bpr);
		}
		return;
	}
	uint8_t *base = [self lv_base];
	NSUInteger bw, bh, bb;
	lv_block(_pixelFormat, &bw, &bh, &bb);
	if (level != 0 || base == NULL || region.origin.x >= _width) {
		return;
	}
	NSUInteger ox = region.origin.x / bw * bb, oy = region.origin.y / bh, rows = (region.size.height + bh - 1) / bh;
	NSUInteger w = MIN((region.size.width + bw - 1) / bw * bb, _rowBytes - ox);
	for (NSUInteger z = 0; z < planes; z++) {
		const uint8_t *from = base + _rowBytes * _rows * (first + z);
		/* the CPU caches a surface, and the kernel empties that cache only at a lock, which a program need not take here (WebGL's
		 * readPixels: 64 bytes here and there were of the picture before) */
		if (_iosurface != NULL && rows != 0 && oy < _rows) {
			lv_dcache_flush((void *)(from + oy * _rowBytes + ox), (MIN(rows, _rows - oy) - 1) * _rowBytes + w);
		}
		for (NSUInteger y = 0; y < rows && oy + y < _rows; y++) {
			memcpy((uint8_t *)out + z * bpi + y * bpr, from + (oy + y) * _rowBytes + ox, MIN(w, bpr ? bpr : w));
		}
	}
}

- (void)getBytes:(void *)out bytesPerRow:(NSUInteger)bpr fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
{
	[self getBytes:out bytesPerRow:bpr bytesPerImage:0 fromRegion:region mipmapLevel:level slice:0];
}

- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
{
	return [self newTextureViewWithPixelFormat:pixelFormat textureType:_textureType levels:NSMakeRange(0, _mipmapLevelCount)
	    slices:NSMakeRange(0, _slices)];
}

/* formats of whole numbers: a kernel reads the bits as they are (the photo's depth: RGBA8 pixels as R32Uint) */
static bool
lv_integer(MTLPixelFormat f)
{
	switch ((NSUInteger)f) {
	case 13: case 14: case 23: case 24: case 33: case 34: case 53: case 54: case 63: case 64: case 73: case 74: case 91:
	case 103: case 104: case 113: case 114: case 123: case 124:
		return true;
	default:
		return false;
	}
}

/* colours that are not compressed, of formats the GPU has: with MTLTextureUsagePixelFormatView one may be seen as another of its size */
static bool
lv_viewable(MTLPixelFormat f)
{
	switch ((NSUInteger)f) {
	case 10: case 11: case 12: case 13: case 14: case 20: case 22: case 23: case 24: case 25: case 30: case 31: case 32: case 33: case 34:
	case 53: case 54: case 55: case 60: case 62: case 63: case 64: case 65: case 70: case 71: case 72: case 73: case 74: case 80: case 81:
	case 90: case 103: case 104: case 105: case 110: case 112: case 113: case 114: case 115: case 123: case 124: case 125:
		return true;
	default:
		return false;
	}
}

/* a format and the same one with sRGB transfer (lv_mtl_srgbview=0: such a view is the texture itself, as it was) */
static bool
lv_srgb_pair(MTLPixelFormat a, MTLPixelFormat b)
{
	static int on = -1;
	if (on < 0) {
		on = lv_bootarg("lv_mtl_srgbview", 1);
	}
	const NSUInteger lo = MIN((NSUInteger)a, (NSUInteger)b), hi = MAX((NSUInteger)a, (NSUInteger)b);
	switch (lo) {
	case 10: case 30: case 70: case 80: case 178: case 180: case 182:
		return on && hi == lo + 1;
	default:
		return on && lo >= 186 && lo <= 200 && hi == lo + 18;  /* (ASTC: 186 is 4x4 sRGB, 204 its twin) */
	}
}

/*
 * views with another type / level / slice range: from the first level and slice on it is the texture itself (MPS CNN
 * filters view a 2D-array texture as 2D); further ones are views of their own (MPS's pyramids: level N from N - 1)
 */
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat textureType:(MTLTextureType)type
                                         levels:(NSRange)levels slices:(NSRange)slices
{
	/* (of the other formats an sRGB one and its plain twin are views of each other; the rest are still the texture's own) */
	const bool srgb = lv_srgb_pair(pixelFormat, _pixelFormat);
	/* the stencil of a texture that has depth too (X32_Stencil8, X24_Stencil8) */
	const bool stencil = (pixelFormat == 261 && _pixelFormat == 260) || (pixelFormat == 262 && _pixelFormat == 255);
	const bool other = (_usage & MTLTextureUsagePixelFormatView) && pixelFormat != _pixelFormat && lv_viewable(pixelFormat) &&
	    lv_viewable(_pixelFormat) && lv_bpp(pixelFormat) == lv_bpp(_pixelFormat);
	const bool bits = srgb || stencil || other || (pixelFormat != _pixelFormat && lv_integer(pixelFormat) != lv_integer(_pixelFormat) &&
	    lv_bpp(pixelFormat) == lv_bpp(_pixelFormat));
	if (bits && ((_iosurface != NULL && !_apart) || _memOwner != nil) && _mipmapLevelCount == 1 && _slices == 1) {
		/* on a surface or a buffer: one more texture on that memory */
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat width:_width height:_height
		    mipmapped:NO];
		d.usage = _usage;
		d.storageMode = _storageMode;
		return _iosurface != NULL ? [[LVTexture alloc] initWithDevice:self.device descriptor:d iosurface:_iosurface plane:_iosurfacePlane]
		    : [[LVTexture alloc] initWithDevice:self.device descriptor:d memory:_mem bytesPerRow:_rowBytes owner:_memOwner];
	}
	const bool can = (_iosurface == NULL || _apart) && _memOwner == nil && levels.length != 0 && slices.length != 0 &&
	    NSMaxRange(levels) <= _mipmapLevelCount && NSMaxRange(slices) <= _slices && _textureType != MTLTextureType3D &&
	    (!bits || srgb || stencil || other || (_usage & MTLTextureUsageShaderWrite) || !(_usage & MTLTextureUsageRenderTarget));        /* (a target may be compressed) */
	if (levels.location == 0 && slices.location == 0 && !bits) {
		return self;
	}
	static int told;
	if (told++ < 8) {
		fprintf(stderr, "LVMetal: texture view format %lu -> %lu, type %lu -> %lu, levels %lu+%lu, slices %lu+%lu, usage %lu: %s\n",
		    (unsigned long)_pixelFormat, (unsigned long)pixelFormat, (unsigned long)_textureType, (unsigned long)type,
		    (unsigned long)levels.location, (unsigned long)levels.length,
		    (unsigned long)slices.location, (unsigned long)slices.length, (unsigned long)_usage, can ? "a view" : "the whole texture");
	}
	return can ? [[LVTexture alloc] initViewOf:self format:bits ? pixelFormat : _pixelFormat type:type levels:levels slices:slices] : self;
}

- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat textureType:(MTLTextureType)type
                                         levels:(NSRange)levels slices:(NSRange)slices swizzle:(MTLTextureSwizzleChannels)sw
{
	id<MTLTexture> v = [self newTextureViewWithPixelFormat:pixelFormat textureType:type levels:levels slices:slices];
	const uint8_t s[4] = { sw.red, sw.green, sw.blue, sw.alpha }, same[4] = { 2, 3, 4, 5 };
	if (memcmp(s, same, 4) == 0 || _memOwner != nil || _textureType == MTLTextureType3D || (v == self && _parent != nil)) {
		return v;
	}
	LVTexture *t;
	if (_iosurface != NULL && !_apart) {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:v.pixelFormat width:_width height:_height
		    mipmapped:NO];
		d.usage = _usage;
		d.storageMode = _storageMode;
		t = [[LVTexture alloc] initWithDevice:self.device descriptor:d iosurface:_iosurface plane:_iosurfacePlane];
	} else {
		t = v == self ? [[LVTexture alloc] initViewOf:self format:_pixelFormat type:type levels:levels slices:slices] : (LVTexture *)v;
	}
	t->_swizzle = sw;
	return t;
}

/* clear to a colour (a render pass with loadAction Clear) */
- (void)lv_clear:(MTLClearColor)c
{
	uint8_t *base = [self lv_base];
	if (base == NULL) {
		return;
	}
	NSUInteger bpp = lv_bpp(_pixelFormat);
	uint8_t px[16] = { 0 };
	if (bpp == 4) {
		uint8_t r = (uint8_t)(c.red * 255.0 + 0.5), g = (uint8_t)(c.green * 255.0 + 0.5), b = (uint8_t)(c.blue * 255.0 + 0.5),
		    a = (uint8_t)(c.alpha * 255.0 + 0.5);
		BOOL bgr = _pixelFormat == MTLPixelFormatBGRA8Unorm || _pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB;
		px[0] = bgr ? b : r;
		px[1] = g;
		px[2] = bgr ? r : b;
		px[3] = a;
	} else if (bpp == 8 && _pixelFormat == MTLPixelFormatRGBA16Float) {
		__fp16 h[4] = { (__fp16)c.red, (__fp16)c.green, (__fp16)c.blue, (__fp16)c.alpha };
		memcpy(px, h, 8);
	}
	if (lv_bpp(_pixelFormat) != 0 && _rows != _height) {
		return;                         /* (block-compressed: not a render target) */
	}
	for (NSUInteger y = 0; y < _height * (_iosurface != NULL ? 1 : _slices); y++) {
		uint8_t *row = base + y * _rowBytes;
		for (NSUInteger x = 0; x < _width; x++) {
			memcpy(row + x * bpp, px, bpp);
		}
	}
}
@end

/* ---- placeholder states ---- */
@implementation LVState
@end

/* ---- stage 3: states with gallium objects ---- */
@implementation LVSampler
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLSamplerDescriptor *)d
{
	if ((self = [super initWithDevice:device])) {
		const struct lvmtl_api *g = lv_gpu();
		if (g != NULL) {
			struct lvmtl_sampler_desc sd = {
				.s = (uint8_t)d.sAddressMode, .t = (uint8_t)d.tAddressMode, .r = (uint8_t)d.rAddressMode,
				.mag = (uint8_t)d.magFilter, .min = (uint8_t)d.minFilter, .mip = (uint8_t)d.mipFilter,
				.normalized = d.normalizedCoordinates, .compare = (uint8_t)d.compareFunction,
				.aniso = (uint8_t)d.maxAnisotropy, .border = (uint8_t)d.borderColor,
				.lod_min = d.lodMinClamp, .lod_max = d.lodMaxClamp,
			};
			_cso = g->sampler_create(&sd);
			_edge = sd.normalized && sd.s == 0 && sd.t == 0;
		}
	}
	return self;
}
- (void)dealloc
{
	if (_cso != NULL) {
		lv_gpu()->state_destroy(_cso, 0);
	}
}
@end

@implementation LVDepthState
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLDepthStencilDescriptor *)d
{
	if ((self = [super initWithDevice:device])) {
		const struct lvmtl_api *g = lv_gpu();
		if (g != NULL) {
			struct lvmtl_depth_desc dd = { .compare = (uint8_t)d.depthCompareFunction, .write = d.depthWriteEnabled };
			for (int i = 0; i < 2; i++) {
				MTLStencilDescriptor *s = i == 0 ? d.frontFaceStencil : d.backFaceStencil;
				if (s == nil || (s.stencilCompareFunction == MTLCompareFunctionAlways && s.stencilFailureOperation == MTLStencilOperationKeep &&
				    s.depthFailureOperation == MTLStencilOperationKeep && s.depthStencilPassOperation == MTLStencilOperationKeep)) {
					continue;
				}
				dd.st[i].on = 1;
				dd.st[i].compare = (uint8_t)s.stencilCompareFunction;
				dd.st[i].fail = (uint8_t)s.stencilFailureOperation;
				dd.st[i].zfail = (uint8_t)s.depthFailureOperation;
				dd.st[i].pass = (uint8_t)s.depthStencilPassOperation;
				dd.st[i].read_mask = (uint8_t)s.readMask;
				dd.st[i].write_mask = (uint8_t)s.writeMask;
			}
			_cso = g->depth_create(&dd);
			_dd = dd;
		}
	}
	return self;
}
- (void *)lv_bit:(unsigned)n
{
	@synchronized (self) {
		if (_bits[n] == NULL && _cso != NULL) {
			struct lvmtl_depth_desc dd = _dd;
			if (dd.write && dd.compare != 7 /* Always */) {
				dd.compare = 2;         /* Equal: the first draw has put this very depth there */
			}
			dd.write = 0;
			dd.st[0].write_mask &= 1u << n;
			dd.st[1].write_mask &= 1u << n;
			_bits[n] = lv_gpu()->depth_create(&dd);
		}
		return _bits[n];
	}
}
- (void)dealloc
{
	if (_cso != NULL) {
		lv_gpu()->state_destroy(_cso, 2);
	}
	for (unsigned n = 0; n < 8; n++) {
		if (_bits[n] != NULL) {
			lv_gpu()->state_destroy(_bits[n], 2);
		}
	}
}
@end

@implementation LVFence
@end

/* a wait for an event that nobody has promised holds its queue back (LVCommandQueue lv_go): these are looked at again */
static os_unfair_lock lv_order_lock = OS_UNFAIR_LOCK_INIT;
static NSHashTable *lv_held;

static void
lv_held_go(void)
{
	os_unfair_lock_lock(&lv_order_lock);
	NSArray *qs = lv_held.count != 0 ? lv_held.allObjects : nil;
	os_unfair_lock_unlock(&lv_order_lock);
	for (LVCommandQueue *q in qs) {
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ [q lv_go]; });
	}
}

@implementation LVSharedEvent {
	NSCondition *_changed;
	uint64_t _value;
	_Atomic uint64_t _promise;       /* what it is, or will be when the work that is committed is done */
	NSMutableArray *_waiting;        /* @[ value, queue, block ] */
}
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
	if ((self = [super initWithDevice:device])) {
		_changed = [NSCondition new];
		_waiting = [NSMutableArray array];
	}
	return self;
}

- (uint64_t)signaledValue
{
	[_changed lock];
	const uint64_t v = _value;
	[_changed unlock];
	return v;
}

- (void)lv_promise:(uint64_t)v
{
	uint64_t was = _promise;
	while (was < v && !atomic_compare_exchange_weak(&_promise, &was, v)) {
	}
	lv_held_go();
}
- (BOOL)lv_promised:(uint64_t)v { return _promise >= v; }

- (void)setSignaledValue:(uint64_t)v
{
	[self lv_promise:v];
	NSMutableArray *reached = [NSMutableArray array];
	[_changed lock];
	_value = v;
	for (NSArray *w in _waiting) {
		if ([w[0] unsignedLongLongValue] <= v) {
			[reached addObject:w];
		}
	}
	[_waiting removeObjectsInArray:reached];
	[_changed broadcast];
	[_changed unlock];
	for (NSArray *w in reached) {
		LVHandler *h = w[2];
		dispatch_async(w[1], ^{ lv_call_notify(h, self, v); });
	}
}

- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value
                 block:(__unsafe_unretained MTLSharedEventNotificationBlock)block
{
	dispatch_queue_t q = listener.dispatchQueue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
	LVHandler *h = lv_handler((__bridge void *)block);
	[_changed lock];
	const uint64_t now = _value;
	if (now < value) {
		[_waiting addObject:@[ @(value), q, h ]];
	}
	[_changed unlock];
	if (now >= value) {
		dispatch_async(q, ^{ lv_call_notify(h, self, now); });
	}
}

- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)ms
{
	NSDate *end = ms > 86400000 ? NSDate.distantFuture : [NSDate dateWithTimeIntervalSinceNow:(double)ms / 1000];
	[_changed lock];
	while (_value < value && [_changed waitUntilDate:end]) {
	}
	const BOOL there = _value >= value;
	[_changed unlock];
	return there;
}

/* (a handle finds its event again in this process only) */
- (MTLSharedEventHandle *)newSharedEventHandle
{
	MTLSharedEventHandle *h = [[MTLSharedEventHandle alloc] init];
	objc_setAssociatedObject(h, @selector(newSharedEventHandle), self, OBJC_ASSOCIATION_RETAIN);
	return h;
}

- (unsigned int)eventPort { return 0; }
@end

@implementation LVBytes
- (LVBuffer *)put:(const void *)p length:(NSUInteger)l device:(id<MTLDevice>)device offset:(NSUInteger *)offset
{
	const NSUInteger room = 16384;
	if (l > room / 4) {
		*offset = 0;
		return [[LVBuffer alloc] initWithDevice:device length:l options:0 bytes:p];
	}
	if (_chunk == nil || _used + l > room) {
		_chunk = [[LVBuffer alloc] initWithDevice:device length:room options:0 bytes:NULL];
		_used = 0;
	}
	uint8_t *m = [_chunk lv_back];
	if (m == NULL) {
		*offset = 0;
		return nil;
	}
	if (p != NULL) {
		memcpy(m + _used, p, l);
	}
	*offset = _used;
	_used += (l + 63) & ~(NSUInteger)63;
	return _chunk;
}
@end

static unsigned lv_image_slots(const struct lvmc_rec *rec, const uint8_t *map);

/* its vertex function as a kernel: the function's constants and what the vertex descriptor says of [[stage_in]] */
static LVAirShader *
lv_vertex_kernel(MTLRenderPipelineDescriptor *d)
{
	NSMutableData *const specs = [lv_function_specs(d.vertexFunction) mutableCopy] ?: [NSMutableData data];
	struct lvmtl_spec s = { .id = LVMTL_SPEC_VERTEX, .bits = 1 };
	[specs appendBytes:&s length:sizeof(s)];
	MTLVertexDescriptor *const vd = d.vertexDescriptor;
	uint32_t used = 0;
	for (unsigned i = 0; i < 31 && vd != nil; i++) {
		MTLVertexAttributeDescriptor *a = vd.attributes[i];
		if (a != nil && a.format != MTLVertexFormatInvalid && a.bufferIndex < 31) {
			s.id = LVMTL_SPEC_ATTR + i;
			s.bits = (uint8_t)a.format | (uint64_t)a.bufferIndex << 8 | (uint64_t)a.offset << 32;
			[specs appendBytes:&s length:sizeof(s)];
			used |= 1u << a.bufferIndex;
		}
	}
	for (unsigned i = 0; i < 31; i++) {
		if (used & (1u << i)) {
			MTLVertexBufferLayoutDescriptor *l = vd.layouts[i];
			s.id = LVMTL_SPEC_LAYOUT + i;
			s.bits = (uint32_t)l.stride | (uint64_t)l.stepFunction << 32 | (uint64_t)MIN(l.stepRate, 0xffffffu) << 40;
			[specs appendBytes:&s length:sizeof(s)];
		}
	}
	LVAirShader *const v = lv_air_shader(d.vertexFunction, specs);
	return v != nil && v->_info.rec.stage == 2 && lv_air_cso(v, nil) != NULL ? v : nil;
}

@implementation LVPipeline
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLRenderPipelineDescriptor *)d
{
	if ((self = [super initWithDevice:device])) {
		_names = [NSString stringWithFormat:@"%@ / %@", d.vertexFunction.name ?: @"-", d.fragmentFunction.name ?: @"-"];
		const struct lvmtl_api *g = lv_gpu();
		if (g == NULL) {
			return self;
		}
		/* function constants (Iridium: spec constants; the cache has the defaults): what the functions carry */
		static int told;
		for (id f in @[ d.vertexFunction ?: (id)[NSNull null], d.fragmentFunction ?: (id)[NSNull null] ]) {
			if (f == [NSNull null] || told >= 6) {
				continue;
			}
			told++;
			NSDictionary *fc = [f respondsToSelector:@selector(functionConstantsDictionary)] ? [f functionConstantsDictionary] : nil;
			fprintf(stderr, "LVMetal: function %s (%s): %lu constants\n", [[f name] UTF8String], object_getClassName(f),
			    (unsigned long)fc.count);
			if (told == 1) {
				unsigned n = 0;
				for (Class c = object_getClass(f); c != Nil && c != [NSObject class]; c = class_getSuperclass(c)) {
					Method *ms = class_copyMethodList(c, &n);
					for (unsigned i = 0; i < n; i++) {
						const char *s = sel_getName(method_getName(ms[i]));
						if (strcasestr(s, "constant") != NULL || strcasestr(s, "special") != NULL) {
							fprintf(stderr, "LVMetal:   %s -%s\n", class_getName(c), s);
						}
					}
					free(ms);
					Ivar *iv = class_copyIvarList(c, &n);
					for (unsigned i = 0; i < n; i++) {
						fprintf(stderr, "LVMetal:   %s ivar %s %s\n", class_getName(c), ivar_getName(iv[i]),
						    ivar_getTypeEncoding(iv[i]) ?: "");
					}
					free(iv);
				}
			}
		}
		if (d.vertexFunction != nil && !d.rasterizationEnabled) {
			_vertices = lv_vertex_kernel(d);
			fprintf(stderr, "LVMetal: pipeline %s: rasterizes nothing, vertices as a kernel's threads: %s\n", _names.UTF8String,
			    _vertices != nil ? "yes" : "no");
			return self;
		}
		_rec[0] = lv_shader_rec(d.vertexFunction.name, 0);
		_rec[1] = lv_shader_rec(d.fragmentFunction.name, 1);
		for (int st = 0; st < 2; st++) {
			if (_rec[st] == NULL) {
				continue;
			}
			_fspecs[st] = lv_function_specs(st ? d.fragmentFunction : d.vertexFunction);
			NSData *mp = nil;
			_shader[st] = lv_shader_map(_rec[st], _fspecs[st], &mp);
			_map[st] = mp;
		}
		/* functions the cache has not got: both stages are translated here (they are joined by their varyings' names,
		 * which a function of the cache does not have) */
		static int air = -1;
		if (air < 0) {
			air = lv_bootarg("lv_metal_air", 1);
		}
		if (d.vertexFunction != nil && d.fragmentFunction != nil && (_shader[0] == NULL || _shader[1] == NULL || air == 2)) {
			LVAirShader *v = lv_air_shader(d.vertexFunction, lv_function_specs(d.vertexFunction));
			LVAirShader *f = v != nil ? lv_air_shader(d.fragmentFunction, lv_function_specs(d.fragmentFunction)) : nil;
			void *vs = f != nil && v->_info.rec.stage == 0 && f->_info.rec.stage == 1 ? lv_air_cso(v, nil) : NULL;
			void *fs = vs != NULL ? lv_air_cso(f, v) : NULL;
			if (fs != NULL) {
				_air[0] = v;
				_air[1] = f;
				_shader[0] = vs;
				_shader[1] = fs;
				for (int st = 0; st < 2; st++) {
					_rec[st] = &_air[st]->_info.rec;
					_map[st] = _fspecs[st] = nil;
					memcpy(_emb[st], _air[st]->_emb, sizeof(_emb[st]));
				}
				if (f->_info.stencil) {
					[self lv_stencilBits:d.fragmentFunction];
				}
			}
		}
		if (d.vertexFunction != nil && d.fragmentFunction == nil && d.rasterizationEnabled && g->shader_empty_fs != NULL) {
			/* depth only (shadows): the vertex function and a fragment function that writes nothing */
			static const struct lvmc_rec nothing = { .name = "-", .stage = 1 };
			if (_shader[0] == NULL) {
				LVAirShader *v = lv_air_shader(d.vertexFunction, lv_function_specs(d.vertexFunction));
				void *vs = v != nil && v->_info.rec.stage == 0 ? lv_air_cso(v, nil) : NULL;
				if (vs != NULL) {
					_air[0] = v;
					_shader[0] = vs;
					_rec[0] = &v->_info.rec;
					_map[0] = _fspecs[0] = nil;
					memcpy(_emb[0], v->_emb, sizeof(_emb[0]));
				}
			}
			_rec[1] = &nothing;
			_shader[1] = g->shader_empty_fs();
		}
		for (int st = 0; st < 2 && _shader[0] != NULL && _shader[1] != NULL; st++) {
			_maps[st] = _map[st].length >= LVMTL_SLOTMAP_SIZE ? _map[st].bytes : NULL;
			_nimg = MAX(_nimg, lv_image_slots(_rec[st], _maps[st]));
		}
		for (int st = 0; st < 2; st++) {
			for (unsigned e = 0; _rec[st] != NULL && _air[st] == nil && e < _rec[st]->nemb && e < 32; e++) {
				struct lvmtl_sampler_desc sd = { .s = _rec[st]->emb[e].s, .t = _rec[st]->emb[e].t, .r = _rec[st]->emb[e].r,
					.mag = _rec[st]->emb[e].mag, .min = _rec[st]->emb[e].min, .mip = _rec[st]->emb[e].mip,
					.normalized = _rec[st]->emb[e].norm, .compare = _rec[st]->emb[e].compare,
					.aniso = _rec[st]->emb[e].aniso, .border = _rec[st]->emb[e].border,
					.lod_min = _rec[st]->emb[e].lod_min, .lod_max = _rec[st]->emb[e].lod_max };
				_emb[st][e] = g->sampler_create(&sd);
			}
		}
		struct lvmtl_blend_desc bd;
		memset(&bd, 0, sizeof(bd));
		bd.alpha_to_coverage = d.alphaToCoverageEnabled;
		for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
			MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
			bd.rt[i].enable = c.blendingEnabled;
			bd.rt[i].write_mask = c.pixelFormat == MTLPixelFormatInvalid ? 0 : (uint8_t)c.writeMask;
			bd.rt[i].rgb_op = (uint8_t)c.rgbBlendOperation;
			bd.rt[i].a_op = (uint8_t)c.alphaBlendOperation;
			bd.rt[i].src_rgb = (uint8_t)c.sourceRGBBlendFactor;
			bd.rt[i].dst_rgb = (uint8_t)c.destinationRGBBlendFactor;
			bd.rt[i].src_a = (uint8_t)c.sourceAlphaBlendFactor;
			bd.rt[i].dst_a = (uint8_t)c.destinationAlphaBlendFactor;
		}
		_blend = g->blend_create(&bd);
		_bd = bd;
		/* [[stage_in]]: the vertex function's inputs come from the descriptor's attributes; each layout's buffer is one
		 * of the draw's vertex buffers (setVertexBuffer:offset:atIndex: of that index) */
		MTLVertexDescriptor *vd = d.vertexDescriptor;
		if (vd != nil && _shader[0] != NULL && g->velems_create != NULL) {
			struct lvmtl_attr at[LVMTL_MAX_ATTR];
			memset(at, 0, sizeof(at));
			for (unsigned i = 0; i < LVMTL_MAX_ATTR; i++) {
				MTLVertexAttributeDescriptor *a = vd.attributes[i];
				NSUInteger bi = a.bufferIndex;
				if (a == nil || a.format == MTLVertexFormatInvalid || bi >= 31) {
					continue;
				}
				unsigned k = 0;
				while (k < _nvb && _vbidx[k] != bi) {
					k++;
				}
				if (k == _nvb) {
					if (_nvb == LVMTL_MAX_VB) {
						continue;
					}
					_vbidx[_nvb++] = (uint8_t)bi;
				}
				MTLVertexBufferLayoutDescriptor *l = vd.layouts[bi];
				at[i].format = (uint8_t)a.format;
				at[i].vb = (uint8_t)k;
				at[i].offset = (uint32_t)a.offset;
				at[i].stride = l.stepFunction == MTLVertexStepFunctionConstant ? 0 : (uint32_t)l.stride;
				at[i].step = l.stepFunction == MTLVertexStepFunctionPerInstance ? (uint32_t)MAX(l.stepRate, 1u) : 0;
				fprintf(stderr, "LVMetal: pipeline %s: attribute %u format %u offset %u buffer %lu stride %u step %u\n",
				    _names.UTF8String, i, at[i].format, at[i].offset, (unsigned long)bi, at[i].stride, at[i].step);
			}
			_velems = g->velems_create(_shader[0], at, LVMTL_MAX_ATTR);
			memcpy(_at, at, sizeof(_at));
		}
		_caVertex = ([d.vertexFunction.name hasPrefix:@"fixed_vert_lph"] || [d.vertexFunction.name hasPrefix:@"downsample_blur_vert_lph"]) &&
		    _at[0].format == MTLVertexFormatFloat4 && _at[0].vb == 0 && _at[0].stride >= 16 && _rec[0] != NULL && _rec[0]->nbuf > 0;
		/* CoreAnimation's "luma boost": a pass over the whole screen that reads it and lifts the dark colours, for the
		 * OLED panels of the iPhone we say we are when they are dimmed. Not for this LCD, and OpenGL never had it. */
		static int boost = -1;
		if (boost < 0) {
			boost = lv_bootarg("lv_metal_boost", 0) != 0;
		}
		_unwanted = !boost && [d.fragmentFunction.name hasPrefix:@"luma_boost"];
		_opaque = !bd.rt[0].enable && bd.rt[0].write_mask == 15 && !bd.alpha_to_coverage && _shader[1] != NULL &&
		    g->shader_flags != NULL && (g->shader_flags(_shader[1]) & 3) == 0;
		if (_caVertex && _at[1].format == MTLVertexFormatFloat2 && _at[1].vb == 0 && _at[1].offset == _at[0].offset + 16 && _rec[0]->nbuf > 1 &&
		    _shader[1] != NULL && g->shader_flags != NULL) {
			NSString *const f = d.fragmentFunction.name;
			_taps = (g->shader_flags(_shader[1]) & 4) != 0 ? 2 : [f hasPrefix:@"downsample_4_"] ? 16 : [f hasPrefix:@"downsample_8_"] ? 32 : 0;
		}
		_texel = _taps == 2 && (g->shader_flags(_shader[1]) & 11) == 8;
		_over = bd.rt[0].enable && bd.rt[0].write_mask == 15 && !bd.alpha_to_coverage && bd.rt[0].rgb_op == 0 &&
		    bd.rt[0].a_op == 0 && bd.rt[0].src_rgb == 1 && bd.rt[0].src_a == 1 && bd.rt[0].dst_rgb == 5 && bd.rt[0].dst_a == 5;
		_plain = _nimg == 0 && _shader[0] != NULL && _shader[1] != NULL && g->shader_flags != NULL &&
		    ((g->shader_flags(_shader[0]) | g->shader_flags(_shader[1])) & 2) == 0;
		fprintf(stderr, "LVMetal: pipeline %s: vs %p fs %p, vertex elements %p (%u buffers)\n", _names.UTF8String,
		    _shader[0], _shader[1], _velems, _nvb);
	}
	return self;
}
- (void)lv_stencilBits:(id<MTLFunction>)fn
{
	NSMutableArray *const all = [NSMutableArray array];
	for (unsigned n = 0; n < 8; n++) {
		NSMutableData *const specs = [lv_function_specs(fn) mutableCopy] ?: [NSMutableData data];
		const struct lvmtl_spec s = { .id = LVMTL_SPEC_STENCIL, .bits = n + 1 };
		[specs appendBytes:&s length:sizeof(s)];
		LVAirShader *const f = lv_air_shader(fn, specs);
		void *const cso = f != nil && memcmp(&f->_info.rec, &_air[1]->_info.rec, sizeof(f->_info.rec)) == 0 ? lv_air_cso(f, _air[0]) : NULL;
		if (cso == NULL) {
			fprintf(stderr, "LVMetal: pipeline %s: the stencil its fragment function makes is not written\n", _names.UTF8String);
			memset(_bit, 0, sizeof(_bit));
			return;
		}
		_bit[n] = cso;
		[all addObject:f];
	}
	_bitAir = all;
	const struct lvmtl_blend_desc none = { .alpha_to_coverage = 0 };
	_noColour = lv_gpu()->blend_create(&none);
}
- (BOOL)lv_drawable { return _shader[0] != NULL && _shader[1] != NULL && _blend != NULL; }
- (void)dealloc
{
	const struct lvmtl_api *g = lv_gpu();
	if (g == NULL) {
		return;
	}
	for (int st = 0; st < 2; st++) {
		for (int e = 0; e < 32 && _air[st] == nil; e++) {
			if (_emb[st][e] != NULL) {
				g->state_destroy(_emb[st][e], 0);
			}
		}
	}
	if (_noColour != NULL) {
		g->state_destroy(_noColour, 1);
	}
	if (_blend != NULL) {
		g->state_destroy(_blend, 1);
	}
	if (_velems != NULL) {
		g->state_destroy(_velems, 3);
	}
}
@end

static void *
lv_default_sampler(void)
{
	static void *cso;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		struct lvmtl_sampler_desc sd = { .normalized = 1, .lod_max = 1000.0f };
		cso = lv_gpu()->sampler_create(&sd);
	});
	return cso;
}

static void *
lv_default_depth(void)
{
	static void *cso;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		struct lvmtl_depth_desc dd = { .compare = 7 };
		cso = lv_gpu()->depth_create(&dd);
	});
	return cso;
}

/*
 * Where a process's GPU time goes (boot-arg lv_metal_prof=SECONDS, default 0: off): every kernel and every pass is then
 * submitted and waited for by itself, and each period's sums are printed by name. The waits slow the process down: compare
 * the parts, not the total.
 */
static unsigned
lv_prof(void)
{
	static int every = -1;
	if (every < 0) {
		every = lv_bootarg("lv_metal_prof", 0);
	}
	return (unsigned)every;
}
static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *lv_prof_sum;
static NSMutableDictionary<NSNumber *, NSString *> *lv_prof_names;     /* a kernel's shader -> its name */
static os_unfair_lock lv_prof_lock = OS_UNFAIR_LOCK_INIT;

static void
lv_prof_name(void *shader, NSString *name)
{
	os_unfair_lock_lock(&lv_prof_lock);
	lv_prof_names = lv_prof_names ?: [NSMutableDictionary dictionary];
	lv_prof_names[@((uintptr_t)shader)] = name ?: @"?";
	os_unfair_lock_unlock(&lv_prof_lock);
}

static void
lv_prof_add(NSString *name, void *shader, double seconds)
{
	static CFAbsoluteTime since;
	NSArray *keys = nil;
	NSDictionary *sums = nil;
	const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	double took = 0;
	os_unfair_lock_lock(&lv_prof_lock);
	if (shader != NULL) {
		name = [NSString stringWithFormat:@"%@ %@", lv_prof_names[@((uintptr_t)shader)] ?: @"?", name];
	}
	lv_prof_sum = lv_prof_sum ?: [NSMutableDictionary dictionary];
	NSMutableArray<NSNumber *> *v = lv_prof_sum[name];
	if (v == nil) {
		v = lv_prof_sum[name] = [NSMutableArray arrayWithObjects:@0, @0.0, nil];
	}
	v[0] = @(v[0].unsignedIntValue + 1);
	v[1] = @(v[1].doubleValue + seconds);
	if (since == 0) {
		since = now;
	}
	if (now - since >= lv_prof()) {
		took = now - since;
		since = now;
		sums = lv_prof_sum;
		lv_prof_sum = nil;
	}
	os_unfair_lock_unlock(&lv_prof_lock);
	if (sums == nil) {
		return;
	}
	keys = [sums keysSortedByValueUsingComparator:^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
		return [b[1] compare:a[1]];
	}];
	double all = 0;
	for (NSString *k in keys) {
		all += ((NSArray<NSNumber *> *)sums[k])[1].doubleValue;
	}
	fprintf(stderr, "LVMetal: prof %.1f s: %.0f ms on the GPU in %lu kinds of work\n", took, all * 1e3, (unsigned long)keys.count);
	for (NSUInteger i = 0; i < keys.count && i < 48; i++) {
		NSArray<NSNumber *> *a = sums[keys[i]];
		fprintf(stderr, "LVMetal: prof %6.0f ms %4u x %6.2f ms  %s\n", a[1].doubleValue * 1e3, a[0].unsignedIntValue,
		    a[1].doubleValue * 1e3 / a[0].unsignedIntValue, [keys[i] UTF8String]);
	}
}

/* how many image slots a function's written textures take (map: its slots packed after specialization) */
static unsigned
lv_image_slots(const struct lvmc_rec *rec, const uint8_t *map)
{
	unsigned n = 0;
	for (unsigned i = 0; i < rec->ntex && i < 64; i++) {
		unsigned slot = rec->tex[i].slot;
		if (slot & 0x80) {
			slot = map != NULL ? map[256 + (slot & 0x7f)] : slot & 0x7f;
			n = slot < 8 && slot + 1 > n ? slot + 1 : n;
		}
	}
	return n;
}

/* the slot of buffer `b` in a draw's or dispatch's table (tab, n; ids: whose they are), -1: no room */
static int
lv_ssbo_slot(lvmtl_res **tab, unsigned *n, __unsafe_unretained id *ids, unsigned nimg, id b, lvmtl_res *r, NSMutableArray *keep)
{
	for (unsigned j = 0; j < *n; j++) {
		if (ids[j] == b) {
			return (int)j;
		}
	}
	const int j = lvmtl_next_slot(*n, nimg);
	if (j < 0) {
		static int told;
		if (told++ < 8) {
			fprintf(stderr, "LVMetal: more than %u buffers (and %u images) at once: one is not bound\n", *n, nimg);
		}
		return -1;
	}
	ids[j] = b;
	tab[j] = r;
	*n = (unsigned)j + 1;
	[keep addObject:b];
	return j;
}

/* a buffer's and a texture's GPU side: read as it is where nothing has to be done first */
static inline lvmtl_res *
lv_buf_gpu(__unsafe_unretained id o)
{
	static Class ours;
	if (ours == Nil) {
		ours = [LVBuffer class];
	}
	if (o != nil && object_getClass(o) == ours) {
		__unsafe_unretained LVBuffer *b = o;
		if (atomic_load_explicit(&b->_backed, memory_order_acquire) != NULL) {
			return b->_gpu;
		}
	}
	return [o respondsToSelector:@selector(lv_gpuRes)] ? [o lv_gpuRes] : NULL;
}

static inline lvmtl_res *
lv_tex_gpu(__unsafe_unretained id o)
{
	static Class ours;
	if (ours == Nil) {
		ours = [LVTexture class];
	}
	if (o != nil && object_getClass(o) == ours) {
		__unsafe_unretained LVTexture *t = o, *p = t;
		while (p != nil && atomic_load_explicit(&p->_ready, memory_order_acquire) != NULL) {
			p = p->_parent;         /* (what the CPU wrote into the whole goes up before a view is used) */
		}
		if (p == nil) {
			return atomic_load_explicit(&t->_ready, memory_order_relaxed);
		}
	}
	return [o respondsToSelector:@selector(lv_gpuRes)] ? [o lv_gpuRes] : NULL;
}

/* chunks of records that are free, for the next encoder (malloc gives memory of their size back to the kernel each time) */
static struct lv_rec *lv_rec_pool[64];
static unsigned lv_rec_pooled;
static os_unfair_lock lv_rec_lock = OS_UNFAIR_LOCK_INIT;

struct lv_rec *
lv_rec_next(struct lv_recs *r)
{
	if (r->n == r->chunks * LV_CHUNK) {
		struct lv_rec *c = NULL;
		if ((r->chunks & 7) == 0) {
			struct lv_rec **more = realloc(r->chunk, (r->chunks + 8) * sizeof(*more));
			if (more == NULL) {
				return NULL;
			}
			r->chunk = more;
		}
		os_unfair_lock_lock(&lv_rec_lock);
		if (lv_rec_pooled > 0) {
			c = lv_rec_pool[--lv_rec_pooled];
		}
		os_unfair_lock_unlock(&lv_rec_lock);
		if (c == NULL && (c = malloc(LV_CHUNK * sizeof(*c))) == NULL) {
			return NULL;
		}
		r->chunk[r->chunks++] = c;
	}
	struct lv_rec *to = lv_rec_at(r, r->n);
	memset(to, 0, sizeof(*to));
	return to;
}

void
lv_recs_free(struct lv_recs *r)
{
	os_unfair_lock_lock(&lv_rec_lock);
	while (r->chunks > 0 && lv_rec_pooled < sizeof(lv_rec_pool) / sizeof(lv_rec_pool[0])) {
		lv_rec_pool[lv_rec_pooled++] = r->chunk[--r->chunks];
	}
	os_unfair_lock_unlock(&lv_rec_lock);
	while (r->chunks > 0) {
		free(r->chunk[--r->chunks]);
	}
	free(r->chunk);
	memset(r, 0, sizeof(*r));
}

/* ---- the render encoder: state; draws recorded for commit (stage 3), else counted ---- */
@implementation LVRenderEncoder
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
	if ((self = [super initWithDevice:device])) {
		_keep = [NSMutableArray array];
		_winding = MTLWindingClockwise;
	}
	return self;
}
- (void)dealloc
{
	lv_recs_free(&_recs);
	free(_skip);
	free(_clip);
}
/* `o` lives as long as the encoder: into _keep, unless it was seen to be there */
static inline void
lv_keep(__unsafe_unretained LVRenderEncoder *e, __unsafe_unretained id o)
{
	const uintptr_t a = (uintptr_t)(__bridge void *)o;
	__unsafe_unretained id *const at = &e->_kept[(a >> 4 ^ a >> 10) & 63];
	if (*at != o) {
		*at = o;
		[e->_keep addObject:o];
	}
}
- (void)endEncoding
{
	self.ended = YES;
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)s
{
	_pipe = [(id)s isKindOfClass:[LVPipeline class]] ? (LVPipeline *)s : nil;
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{
	if (i < 31) { _buf[0][i] = b; _off[0][i] = o; }
}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{
	if (i < 31) { _buf[1][i] = b; _off[1][i] = o; }
}
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 31) { _off[0][i] = o; } }
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 31) { _off[1][i] = o; } }
- (void)lv_bytes:(const void *)p length:(NSUInteger)l index:(NSUInteger)i stage:(int)st
{
	if (i < 31) {
		_bytes = _bytes ?: [[LVBytes alloc] init];
		_buf[st][i] = [_bytes put:p length:l device:self.device offset:&_off[st][i]];
	}
}
- (void)setVertexBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i { [self lv_bytes:p length:l index:i stage:0]; }
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i { [self lv_bytes:p length:l index:i stage:1]; }
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { if (i < 31) { _tex[1][i] = t; } }
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { if (i < 31) { _tex[0][i] = t; } }
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { if (i < 16) { _samp[1][i] = s; } }
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { if (i < 16) { _samp[0][i] = s; } }
/* the texture and its sampler in one call (PhotosUICore's grid; without it every photo was drawn with no texture) */
- (void)setFragmentTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)i samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)k
{
	[self setFragmentTexture:t atIndex:i];
	[self setFragmentSamplerState:s atIndex:k];
}
/* the range setters (NRF binds its fragment textures with these: they went to forwardInvocation and were lost) */
- (void)setVertexBuffers:(id<MTLBuffer> const *)b offsets:(const NSUInteger *)o withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setVertexBuffer:b[k] offset:o != NULL ? o[k] : 0 atIndex:r.location + k];
	}
}
- (void)setFragmentBuffers:(id<MTLBuffer> const *)b offsets:(const NSUInteger *)o withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setFragmentBuffer:b[k] offset:o != NULL ? o[k] : 0 atIndex:r.location + k];
	}
}
- (void)setVertexTextures:(id<MTLTexture> const *)t withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setVertexTexture:t[k] atIndex:r.location + k];
	}
}
- (void)setFragmentTextures:(id<MTLTexture> const *)t withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setFragmentTexture:t[k] atIndex:r.location + k];
	}
}
- (void)setVertexSamplerStates:(id<MTLSamplerState> const *)st withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setVertexSamplerState:st[k] atIndex:r.location + k];
	}
}
- (void)setFragmentSamplerStates:(id<MTLSamplerState> const *)st withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setFragmentSamplerState:st[k] atIndex:r.location + k];
	}
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)st lodMinClamp:(float)a lodMaxClamp:(float)b atIndex:(NSUInteger)i
{
	(void)a; (void)b;
	[self setVertexSamplerState:st atIndex:i];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)st lodMinClamp:(float)a lodMaxClamp:(float)b atIndex:(NSUInteger)i
{
	(void)a; (void)b;
	[self setFragmentSamplerState:st atIndex:i];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)s
{
	_depth = [(id)s isKindOfClass:[LVDepthState class]] ? (LVDepthState *)s : nil;
}
- (void)setCullMode:(MTLCullMode)m { _cull = m; }
- (void)setFrontFacingWinding:(MTLWinding)w { _winding = w; }
- (void)setViewport:(MTLViewport)v { _viewport = v; _hasViewport = YES; }
- (void)setScissorRect:(MTLScissorRect)r { _scissor = r; _hasScissor = YES; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { _fill = m; }
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a
{
	_blendColor[0] = r; _blendColor[1] = g; _blendColor[2] = b; _blendColor[3] = a;
}
- (void)setStencilReferenceValue:(uint32_t)v { _stencilRef[0] = _stencilRef[1] = v; }
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b { _stencilRef[0] = f; _stencilRef[1] = b; }
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c { _bias = b; _biasSlope = s; _biasClamp = c; }
- (void)setDepthClipMode:(MTLDepthClipMode)m
{
	static int told;
	if (m != MTLDepthClipModeClip && told++ < 2) {
		fprintf(stderr, "LVMetal: depth clamping asked for: clipped instead\n");
	}
}
- (void)setViewports:(const MTLViewport *)v count:(NSUInteger)n { if (n > 0) { [self setViewport:v[0]]; } }
- (void)setScissorRects:(const MTLScissorRect *)r count:(NSUInteger)n { if (n > 0) { [self setScissorRect:r[0]]; } }
- (void)setVertexSamplerStates:(id<MTLSamplerState> const *)st lodMinClamps:(const float *)a lodMaxClamps:(const float *)b withRange:(NSRange)r
{
	(void)a; (void)b;
	[self setVertexSamplerStates:st withRange:r];
}
- (void)setFragmentSamplerStates:(id<MTLSamplerState> const *)st lodMinClamps:(const float *)a lodMaxClamps:(const float *)b withRange:(NSRange)r
{
	(void)a; (void)b;
	[self setFragmentSamplerStates:st withRange:r];
}
/* what a pass leaves is always kept, work runs in the order of its encoding, all memory is there at any time */
/* (the pass is the encoder's own copy; it runs at commit) */
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { if (i < 8) { self.pass.colorAttachments[i].storeAction = a; } }
- (void)setDepthStoreAction:(MTLStoreAction)a { self.pass.depthAttachment.storeAction = a; }
- (void)setStencilStoreAction:(MTLStoreAction)a { self.pass.stencilAttachment.storeAction = a; }
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)o atIndex:(NSUInteger)i { (void)o; (void)i; }
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)o { (void)o; }
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)o { (void)o; }
- (void)updateFence:(id<MTLFence>)f afterStages:(MTLRenderStages)s { (void)f; (void)s; }
- (void)waitForFence:(id<MTLFence>)f beforeStages:(MTLRenderStages)s { (void)f; (void)s; }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { (void)u; [self lv_use:r]; }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s { (void)u; (void)s; [self lv_use:r]; }
- (void)useResources:(id<MTLResource> const *)r count:(NSUInteger)n usage:(MTLResourceUsage)u
{
	(void)u;
	for (NSUInteger i = 0; i < n; i++) {
		[self lv_use:r[i]];
	}
}
- (void)useResources:(id<MTLResource> const *)r count:(NSUInteger)n usage:(MTLResourceUsage)u stages:(MTLRenderStages)s
{
	(void)s;
	[self useResources:r count:n usage:u];
}
- (void)lv_use:(id)r { if (r != nil) { lv_keep(self, r); } }
- (void)useHeap:(id<MTLHeap>)h { [self lv_use:h]; }
- (void)useHeap:(id<MTLHeap>)h stages:(MTLRenderStages)s { (void)s; [self lv_use:h]; }
- (void)useHeaps:(id<MTLHeap> const *)h count:(NSUInteger)n { (void)h; (void)n; }
- (void)useHeaps:(id<MTLHeap> const *)h count:(NSUInteger)n stages:(MTLRenderStages)s { (void)h; (void)n; (void)s; }
- (void)textureBarrier { }
- (void)memoryBarrierWithScope:(MTLBarrierScope)c afterStages:(MTLRenderStages)a beforeStages:(MTLRenderStages)b { (void)c; (void)a; (void)b; }
- (void)memoryBarrierWithResources:(id<MTLResource> const *)r count:(NSUInteger)n afterStages:(MTLRenderStages)a
                      beforeStages:(MTLRenderStages)b
{
	(void)r; (void)n; (void)a; (void)b;
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)o
{
	if (m == 0 /* Disabled */ || self.pass.visibilityResultBuffer == nil) {
		_visibleAt = 0;
		return;
	}
	const uint32_t at = (uint32_t)o;
	_visible = _visible ?: [NSMutableData data];
	const uint32_t *all = _visible.bytes;
	const NSUInteger n = _visible.length / 4;
	NSUInteger i = 0;
	while (i < n && all[i] != at) {
		i++;
	}
	if (i == n) {
		[_visible appendBytes:&at length:4];
	}
	_visibleAt = o + 1;
}
- (void)setVertexAmplificationCount:(NSUInteger)n viewMappings:(const MTLVertexAmplificationViewMapping *)m { (void)n; (void)m; }
- (NSUInteger)tileWidth { return 0; }
- (NSUInteger)tileHeight { return 0; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }

/* a draw that rasterizes nothing: a dispatch, in its place among the draws */
- (void)lv_vertices:(NSUInteger)start count:(NSUInteger)count instances:(NSUInteger)n
{
	__unsafe_unretained LVAirShader *const air = _pipe->_vertices;
	const struct lvmc_rec *const rec = &air->_info.rec;
	void *const shader = lv_air_cso(air, nil);
	struct lv_rec *const out = shader != NULL && count != 0 && n != 0 ? lv_rec_next(&_recs) : NULL;
	if (out == NULL) {
		return;
	}
	NSMutableData *const data = [NSMutableData dataWithLength:sizeof(struct lvmtl_dispatch)];
	struct lvmtl_dispatch *const d = data.mutableBytes;
	const unsigned nimg = lv_image_slots(rec, NULL);
	__unsafe_unretained id ssbo[LVMTL_ALL_SLOTS] = { nil };
	d->cs.shader = shader;
	d->cs.nbuf = MIN(rec->nbuf, LVMTL_MAX_BUF);
	for (unsigned i = 0; i < d->cs.nbuf; i++) {
		const unsigned m = (uint8_t)rec->buf[i];
		if (m == LVMTL_BUF_DRAW || m == LVMTL_BUF_DRAW + 1) {
			d->cs.ptr[i] = m == LVMTL_BUF_DRAW ? (uint32_t)start | (uint64_t)count << 32 : (uint32_t)_baseInstance;
			continue;
		}
		NSUInteger at = m < 31 ? _off[0][m] : 0;
		id b = m < 31 ? _buf[0][m] : m >= LVMTL_ARG_BUF ? lv_arg_object(&air->_info, m - LVMTL_ARG_BUF, _buf[0], _off[0], &at) : nil;
		lvmtl_res *r = lv_buf_gpu(b);
		if (r == NULL) {
			d->cs.ptr[i] = air->_info.nullcmp & (1u << i) ? LVMTL_NULL_PTR : 0;
			continue;
		}
		const int j = lv_ssbo_slot(d->ssbo, &d->nssbo, ssbo, nimg, b, r, nil);
		if (j >= 0) {
			lv_keep(self, b);
			d->cs.ptr[i] = (uint64_t)j << 32 | (uint32_t)at;
		}
	}
	for (unsigned i = 0; i < rec->ntex && i < 64; i++) {
		const int m = rec->tex[i].metal;
		const unsigned slot = rec->tex[i].slot;
		NSUInteger none;
		id tx = m >= LVMTL_ARG_TEX ? lv_arg_object(&air->_info, (unsigned)m - LVMTL_ARG_TEX, _buf[0], _off[0], &none) : m >= 0 && m < 31 ? _tex[0][m] : nil;
		lvmtl_res *tr = lv_tex_gpu(tx);
		if (tr == NULL) {
			return;         /* (a5xx reads an empty slot: crash) */
		}
		lv_keep(self, tx);
		if (slot & 0x80 ? (slot & 0x7f) < 8 : slot < LVMTL_MAX_TEX) {
			if (slot & 0x80) {
				d->cs.img[slot & 0x7f] = tr;
				d->cs.nimg = MAX(d->cs.nimg, (slot & 0x7f) + 1);
			} else {
				d->cs.tex[slot] = tr;
				d->cs.ntex = MAX(d->cs.ntex, slot + 1);
			}
		}
	}
	for (unsigned i = 0; i < rec->nsamp && i < 64; i++) {
		const int m = rec->samp[i].metal;
		const unsigned slot = rec->samp[i].slot;
		NSUInteger none;
		id sm = m >= LVMTL_ARG_TEX ? lv_arg_object(&air->_info, (unsigned)m - LVMTL_ARG_TEX, _buf[0], _off[0], &none) : m >= 0 && m < 16 ? _samp[0][m] : nil;
		if (slot < LVMTL_MAX_TEX) {
			const bool own = [sm isKindOfClass:[LVSampler class]];
			d->cs.samp[slot] = m < 0 ? air->_emb[rec->samp[i].emb & 31] : own ? ((LVSampler *)sm)->_cso : lv_default_sampler();
			d->cs.nsamp = MAX(d->cs.nsamp, slot + 1);
			if (own) {
				lv_keep(self, sm);
			}
		}
	}
	d->grid[0] = (unsigned)((count + LVMTL_VERTEX_GROUP - 1) / LVMTL_VERTEX_GROUP);
	d->grid[1] = (unsigned)n;
	d->grid[2] = 1;
	d->mid = 1;
	d->block[0] = LVMTL_VERTEX_GROUP;
	d->block[1] = d->block[2] = 1;
	lv_keep(self, _pipe);
	_kernels = _kernels ?: [NSMutableArray array];
	[_kernels addObject:data];
	out->kernel = d;
	_recs.n++;
	_gpuDraws++;
}

/* one draw as struct lvmtl_draw: Metal argument indices -> the shader's slots (cache record) */
- (void)lv_record:(MTLPrimitiveType)t start:(NSUInteger)start count:(NSUInteger)count instances:(NSUInteger)n
            index:(id<MTLBuffer>)ib indexType:(MTLIndexType)it indexOffset:(NSUInteger)io
{
	_draws++;
	if (_pipe != nil && _pipe->_vertices != nil) {
		if (ib == nil && _args == nil) {
			/* (the vertices of a primitive that is not whole are not run) */
			const NSUInteger each = t == MTLPrimitiveTypeLine ? 2 : t == MTLPrimitiveTypeTriangle ? 3 : 1;
			const NSUInteger least = t == MTLPrimitiveTypeLineStrip ? 2 : t == MTLPrimitiveTypeTriangleStrip ? 3 : 1;
			[self lv_vertices:start count:count < least ? 0 : count - count % each instances:n];
		} else if (!_pipe->_toldNoShaders) {
			_pipe->_toldNoShaders = YES;
			fprintf(stderr, "LVMetal: draw with pipeline %s: not run, it rasterizes nothing and has indices\n", _pipe->_names.UTF8String);
		}
		return;
	}
	if (_pipe != nil && ![_pipe lv_drawable] && !_pipe->_toldNoShaders) {
		/* what a process really draws with among the pipelines it makes: the functions to add to the cache */
		_pipe->_toldNoShaders = YES;
		fprintf(stderr, "LVMetal: draw with pipeline %s: not drawn, its functions are not in the cache\n",
		    _pipe->_names.UTF8String);
	}
	if (_pipe == nil || ![_pipe lv_drawable] || count == 0 || n == 0 || _pipe->_unwanted) {
		return;
	}
	static Class sampler, buffer, texture;
	if (sampler == Nil || buffer == Nil || texture == Nil) {
		sampler = [LVSampler class];
		buffer = [LVBuffer class];
		texture = [LVTexture class];
	}
	static int ccwflip = -1;
	if (ccwflip < 0) {
		ccwflip = lv_bootarg("lv_metal_ccwflip", 0) != 0;
	}
	struct lv_rec *const out = lv_rec_next(&_recs);
	if (out == NULL) {
		return;
	}
	struct lvmtl_draw *const d = &out->d;
	__unsafe_unretained id ssbo[LVMTL_ALL_SLOTS] = { nil };
	__unsafe_unretained LVTexture *picture = nil;
	unsigned pictures = 0;
	bool edge = false;
	const unsigned nimg = _pipe->_nimg;
	for (int st = 0; st < 2; st++) {
		const struct lvmc_rec *rec = _pipe->_rec[st];
		struct lvmtl_stage *sg = st ? &d->fs : &d->vs;
		sg->shader = _pipe->_shader[st];
		sg->nbuf = MIN(rec->nbuf, LVMTL_MAX_BUF);
		for (unsigned i = 0; i < sg->nbuf; i++) {
			unsigned m = (uint8_t)rec->buf[i];
			__unsafe_unretained id b = m < 31 ? _buf[st][m] : nil;
			__attribute__((objc_precise_lifetime)) id member = nil;
			NSUInteger at = m < 31 ? _off[st][m] : 0;
			if (m >= LVMTL_ARG_BUF && _pipe->_air[st] != nil) {
				b = member = lv_arg_object(&_pipe->_air[st]->_info, m - LVMTL_ARG_BUF, _buf[st], _off[st], &at);
			}
			lvmtl_res *r = lv_buf_gpu(b);
			if (r == NULL) {
				if (_pipe->_air[st] != nil && (_pipe->_air[st]->_info.nullcmp & (1u << i))) {
					sg->ptr[i] = LVMTL_NULL_PTR;
				}
				continue;
			}
			const int j = lv_ssbo_slot(d->ssbo, &d->nssbo, ssbo, nimg, b, r, nil);
			if (j >= 0) {
				lv_keep(self, b);
				sg->ptr[i] = ((uint64_t)j << 32) | (uint32_t)at;
			}
		}
		const uint8_t *map = _pipe->_maps[st];
		for (unsigned i = 0; i < rec->ntex && i < 64; i++) {
			int mi = lv_tex_index(rec, i, _pipe->_fspecs[st]);
			unsigned m = mi >= 0 ? (unsigned)mi : LV_KERNEL_TEXTURES, slot = rec->tex[i].slot;
			if (map != NULL) {      /* (the slots packed after specialization: 0xff not used) */
				unsigned to = map[(slot & 0x80 ? 256 : 0) + (slot & 0x7f)];
				if (to == 0xff) {
					continue;
				}
				slot = (slot & 0x80) | to;
			}
			if (mi <= -4000) {      /* the colour attachment the function reads: lvmtl_draw binds its copy */
				unsigned n = (unsigned)(-(mi + 4000));
				if (st == 1 && n < LVMTL_MAX_COLOR && !(slot & 0x80) && slot < LVMTL_MAX_TEX) {
					d->fbtex[n] = slot + 1;
				}
				continue;
			}
			__unsafe_unretained id tx = m < 31 ? _tex[st][m] : nil;
			__attribute__((objc_precise_lifetime)) id member = nil;
			if (m >= LVMTL_ARG_TEX && _pipe->_air[st] != nil) {
				NSUInteger none;
				tx = member = lv_arg_object(&_pipe->_air[st]->_info, m - LVMTL_ARG_TEX, _buf[st], _off[st], &none);
			}
			lvmtl_res *tr = lv_tex_gpu(tx);
			if (tx != nil) {
				lv_keep(self, tx);
				if ([tx isKindOfClass:[LVTexture class]] && ((LVTexture *)tx)->_yuv[0] != nil) {
					tr = [(LVTexture *)tx lv_yuvOwn];
					_yuvs = _yuvs ?: [NSMutableArray array];
					if (![_yuvs containsObject:tx]) {
						[_yuvs addObject:tx];
					}
				}
			}
			if (slot & 0x80) {          /* a written texture: an image */
				slot &= 0x7f;
				if (slot < 8) {
					sg->img[slot] = tr;
					sg->nimg = MAX(sg->nimg, slot + 1);
				}
				continue;
			}
			if (slot >= LVMTL_MAX_TEX) {
				continue;
			}
			sg->tex[slot] = tr;
			sg->ntex = MAX(sg->ntex, slot + 1);
			if (st == 1 && _pipe->_texel) {
				picture = pictures++ == 0 && tx != nil && object_getClass(tx) == texture ? tx : nil;
			}
		}
		for (unsigned i = 0; i < rec->nsamp && i < 64; i++) {
			int m = rec->samp[i].metal;
			unsigned slot = rec->samp[i].slot;
			if (map != NULL) {
				slot = map[128 + (slot & 0x7f)];
			}
			if (slot >= LVMTL_MAX_TEX) {
				continue;
			}
			void *cso = NULL;
			if (m < 0) {
				cso = _pipe->_emb[st][rec->samp[i].emb & 31];
			} else if (m < 16 || m >= LVMTL_ARG_TEX) {
				__unsafe_unretained id sm = m < 16 ? _samp[st][m] : nil;
				__attribute__((objc_precise_lifetime)) id member = nil;
				if (m >= LVMTL_ARG_TEX && _pipe->_air[st] != nil) {
					NSUInteger none;
					sm = member = lv_arg_object(&_pipe->_air[st]->_info, (unsigned)m - LVMTL_ARG_TEX, _buf[st], _off[st], &none);
				}
				if (sm != nil && (object_getClass(sm) == sampler || [sm isKindOfClass:sampler])) {
					__unsafe_unretained LVSampler *own = sm;
					cso = own->_cso;
					edge = st == 1 && own->_edge;
					lv_keep(self, sm);
				}
			}
			sg->samp[slot] = cso;
			sg->nsamp = MAX(sg->nsamp, slot + 1);
		}
		for (unsigned i = 0; i < sg->nsamp; i++) {
			if (sg->samp[i] == NULL) {
				sg->samp[i] = lv_default_sampler();
			}
		}
	}
	if (_pipe->_velems != NULL) {
		d->velems = _pipe->_velems;
		for (unsigned k = 0; k < _pipe->_nvb; k++) {
			unsigned m = _pipe->_vbidx[k];
			__unsafe_unretained id b = _buf[0][m];
			lvmtl_res *r = lv_buf_gpu(b);
			if (r != NULL) {
				d->vb[k] = r;
				d->vb_offset[k] = (uint32_t)_off[0][m];
				lv_keep(self, b);
			}
		}
	}
	lv_keep(self, _pipe);
	d->blend = _pipe->_blend;
	static int nozs = -1;
	if (nozs < 0) {
		nozs = lv_bootarg("lv_metal_nozs", 0);          /* (1: no depth and stencil tests, to see what they take away) */
	}
	d->depth = _depth != nil && _depth->_cso != NULL && !nozs ? _depth->_cso : lv_default_depth();
	if (_depth != nil) {
		lv_keep(self, _depth);
	}
	d->prim = (uint8_t)t;
	d->cull = (uint8_t)_cull;
	d->front_ccw = (_winding == MTLWindingCounterClockwise) ^ ccwflip;
	d->fill_lines = _fill == MTLTriangleFillModeLines;
	if (_hasViewport) {
		d->viewport[0] = _viewport.originX; d->viewport[1] = _viewport.originY;
		d->viewport[2] = _viewport.width; d->viewport[3] = _viewport.height;
		d->viewport[4] = _viewport.znear; d->viewport[5] = _viewport.zfar;
	} else {
		id<MTLTexture> rt = self.pass.colorAttachments[0].texture ?: self.pass.depthAttachment.texture;
		d->viewport[2] = rt.width; d->viewport[3] = rt.height; d->viewport[5] = 1.0f;
	}
	if (_hasScissor) {
		d->scissor[0] = (int)_scissor.x; d->scissor[1] = (int)_scissor.y;
		d->scissor[2] = (int)_scissor.width; d->scissor[3] = (int)_scissor.height;
	}
	memcpy(d->blend_color, _blendColor, sizeof(d->blend_color));
	d->stencil_ref[0] = (uint8_t)_stencilRef[0];
	d->stencil_ref[1] = (uint8_t)_stencilRef[1];
	d->bias = _bias;
	d->bias_slope = _biasSlope;
	d->bias_clamp = _biasClamp;
	d->base_vertex = (int)_baseVertex;
	d->base_instance = (unsigned)_baseInstance;
	d->start = (unsigned)start;
	d->count = (unsigned)count;
	d->instances = (unsigned)n;
	if (_visibleAt != 0) {
		d->visible = lv_buf_gpu(self.pass.visibilityResultBuffer);
		d->visible_offset = (unsigned)_visibleAt - 1;
	}
	if (_args != nil) {
		d->args = lv_buf_gpu(_args);
		d->args_offset = (unsigned)_argsOffset;
		if (d->args == NULL) {
			return;
		}
		lv_keep(self, _args);
	}
	if (ib != nil) {
		lvmtl_res *r = lv_buf_gpu(ib);
		if (r == NULL) {
			return;
		}
		d->index = r;
		d->index_size = it == MTLIndexTypeUInt32 ? 4 : 2;
		d->index_offset = (unsigned)io;
		lv_keep(self, ib);
	}
	out->plain = _pipe->_plain && _depth == nil;
	if (_pipe->_caVertex && d->args == NULL && d->count <= LV_CORNERS && d->instances == 1 && t == MTLPrimitiveTypeTriangle && d->base_vertex >= 0) {
		const unsigned m = (uint8_t)_pipe->_rec[0]->buf[0], v = _pipe->_vbidx[0];
		__unsafe_unretained LVBuffer *mb = m < 31 && _buf[0][m] != nil && object_getClass(_buf[0][m]) == buffer ? _buf[0][m] : nil;
		__unsafe_unretained LVBuffer *vb = _buf[0][v] != nil && object_getClass(_buf[0][v]) == buffer ? _buf[0][v] : nil;
		__unsafe_unretained LVBuffer *xb = ib != nil && object_getClass(ib) == buffer ? (LVBuffer *)ib : nil;
		if (mb != nil && mb->_mem != NULL && _off[0][m] + 64 <= mb.length && vb != nil && vb->_mem != NULL && (ib == nil || (xb != nil && xb->_mem != NULL &&
		    io + (start + count) * d->index_size <= xb.length))) {
			out->matrix = (const float *)((const uint8_t *)mb->_mem + _off[0][m]);
			out->pos = (const uint8_t *)vb->_mem + _off[0][v] + _pipe->_at[0].offset;
			out->stride = _pipe->_at[0].stride;
			out->idx = ib != nil ? (const uint8_t *)xb->_mem + io + start * d->index_size : NULL;
			const unsigned s = _pipe->_taps != 0 ? (uint8_t)_pipe->_rec[0]->buf[1] : 31;
			__unsafe_unretained LVBuffer *sb = s < 31 && _buf[0][s] != nil && object_getClass(_buf[0][s]) == buffer ? _buf[0][s] : nil;
			if (sb != nil && sb->_mem != NULL && _off[0][s] + 16 <= sb.length) {
				out->scale = (const float *)((const uint8_t *)sb->_mem + _off[0][s]);
				out->taps = _pipe->_taps;
			}
			const bool all = d->count == 6 && _depth == nil && _fill == MTLTriangleFillModeFill && _cull == MTLCullModeNone &&
			    !lvmtl_reads_target(d);
			out->opaque = all && _pipe->_opaque;
			out->picture = all && _pipe->_over && out->scale != NULL ? picture : nil;
			out->edge = edge;
		}
	}
	_recs.n++;
	_gpuDraws++;
	const bool bits = _pipe->_noColour != NULL && _depth != nil && (_depth->_dd.st[0].on || _depth->_dd.st[1].on);
	if (bits) {
		d->stencil_ref[0] = d->stencil_ref[1] = 0;
	}
	for (unsigned n = 0; n < (bits ? 8 : 0); n++) {
		void *const state = [_depth lv_bit:n];
		struct lv_rec *const more = state != NULL ? lv_rec_next(&_recs) : NULL;
		if (more == NULL) {
			break;
		}
		*more = *out;
		more->d.fs.shader = _pipe->_bit[n];
		more->d.blend = _pipe->_noColour;
		more->d.depth = state;
		more->d.stencil_ref[0] = more->d.stencil_ref[1] = 0xff;
		_recs.n++;
	}
	if (lv_capture_on() != 0) {
		const uint64_t sum = lv_capture_sum(d, _keep);
		_sums = _sums ?: [NSMutableArray array];
		for (unsigned n = 0; n < (bits ? 9 : 1); n++) {
			[_sums addObject:[NSData dataWithBytes:&sum length:sizeof(sum)]];
		}
	}
	/* what the first draws are (boot-arg lv_metal_drawlog, default 0: how many to log) */
	static int drawlog = -1, logged;
	if (drawlog < 0) {
		drawlog = lv_bootarg("lv_metal_drawlog", 0);
	}
	/* lv_mst: draws into big targets (the still), with what the fragment function gets */
	static int mst = -1;
	if (mst < 0) {
		mst = lv_bootarg("lv_mst", 0);
	}
	static int fusdiag = -1;
	if (fusdiag < 0) {
		fusdiag = lv_bootarg("lv_fusdiag", 0);
	}
	if (fusdiag > 0 && [_pipe->_names containsString:@"Fuse"]) {
		lv_diag_note(self, self.pass.colorAttachments[0].texture, [NSString stringWithFormat:@"%@ RT0", _pipe->_names]);
		for (unsigned k = 0; k < 31; k++) {
			if (_tex[1][k] != nil) {
				lv_diag_note(self, _tex[1][k], [NSString stringWithFormat:@"%@ tex %u", _pipe->_names, k]);
			}
		}
		/* the fragment uniforms (FusionRemixStageUniformsSBP and the internal ones), their first floats */
		for (unsigned b = 0; b < 2; b++) {
			id ub = _buf[1][b];
			if (![ub respondsToSelector:@selector(contents)]) {
				continue;
			}
			const uint32_t *u = (const uint32_t *)((const uint8_t *)[ub contents] + _off[1][b]);
			char line[900];
			int len = snprintf(line, sizeof(line), "LVMetal: fusdiag %s fs buf %u:", _pipe->_names.UTF8String, b);
			for (unsigned k = 0; k < 96 && len < (int)sizeof(line) - 24; k++) {
				float f;
				memcpy(&f, &u[k], 4);
				len += snprintf(line + len, sizeof(line) - (size_t)len, " %x=%g", u[k], f);
			}
			fprintf(stderr, "%s\n", line);
		}
	}
	if (mst > 0 && ([_pipe->_names containsString:@"Denoise"] || [_pipe->_names containsString:@"Remix"])) {
		for (NSUInteger i = 0; i < LVMTL_MAX_COLOR; i++) {
			lv_diag_note(self, self.pass.colorAttachments[i].texture, [NSString stringWithFormat:@"%@ RT%lu",
			    _pipe->_names, (unsigned long)i]);
		}
	}
	id<MTLTexture> rt = mst > 0 || logged < drawlog ? self.pass.colorAttachments[0].texture ?: self.pass.depthAttachment.texture : nil;
	if (mst > 0 && rt.width >= 1000) {
		char line[900];
		int len = snprintf(line, sizeof(line), "LVMetal: still draw %s -> %lux%lu fmt %lu IOSurface %u | fs:",
		    _pipe->_names.UTF8String, (unsigned long)rt.width, (unsigned long)rt.height, (unsigned long)rt.pixelFormat,
		    rt.iosurface != NULL ? IOSurfaceGetID(rt.iosurface) : 0);
		for (unsigned k = 0; k < 31 && len < (int)sizeof(line) - 60; k++) {
			id<MTLTexture> tk = _tex[1][k];
			if (tk != nil) {
				len += snprintf(line + len, sizeof(line) - (size_t)len, " %u:%lux%lu/%lu/%u", k, (unsigned long)tk.width,
				    (unsigned long)tk.height, (unsigned long)tk.pixelFormat, tk.iosurface != NULL ? IOSurfaceGetID(tk.iosurface) : 0);
			}
		}
		fprintf(stderr, "%s\n", line);
		/* the geometry: primitive, counts, index size, the first vertex buffer's first 6 float4s */
		len = snprintf(line, sizeof(line), "LVMetal: still draw   prim %u start %u count %u inst %u idx %u vb %u:", d->prim, d->start,
		    d->count, d->instances, d->index_size, _pipe->_nvb);
		id vb0 = _pipe->_nvb > 0 ? _buf[0][_pipe->_vbidx[0]] : nil;
		const float *vf = [vb0 respondsToSelector:@selector(contents)] ? (const float *)((const uint8_t *)[vb0 contents] +
		    _off[0][_pipe->_vbidx[0]]) : NULL;
		for (unsigned k = 0; vf != NULL && k < 24 && len < (int)sizeof(line) - 20; k++) {
			len += snprintf(line + len, sizeof(line) - (size_t)len, "%s%.2f", k % 4 == 0 ? " | " : " ", vf[k]);
		}
		fprintf(stderr, "%s\n", line);
	}
	if (logged < drawlog) {
		logged++;
		MTLRenderPassColorAttachmentDescriptor *c0 = self.pass.colorAttachments[0];
		fprintf(stderr, "LVMetal: draw %d %s prim %u start %u count %u inst %u idx %u | vp %.0f,%.0f %.0fx%.0f z %.1f-%.1f | rt %lux%lu "
		    "fmt %lu load %lu store %lu resolve %p | vs buf %u tex %u samp %u, fs buf %u tex %u samp %u, ssbo %u | cull %u ccw %u "
		    "depth %p | ptr0 %#llx %#llx\n", logged, _pipe->_names.UTF8String, d->prim, d->start, d->count, d->instances,
		    d->index_size, d->viewport[0], d->viewport[1], d->viewport[2], d->viewport[3], d->viewport[4], d->viewport[5],
		    (unsigned long)rt.width, (unsigned long)rt.height, (unsigned long)rt.pixelFormat, (unsigned long)c0.loadAction,
		    (unsigned long)c0.storeAction, (__bridge void *)c0.resolveTexture, d->vs.nbuf, d->vs.ntex, d->vs.nsamp,
		    d->fs.nbuf, d->fs.ntex, d->fs.nsamp, d->nssbo, d->cull, d->front_ccw, d->depth,
		    (unsigned long long)d->vs.ptr[0], (unsigned long long)d->vs.ptr[1]);
	}
}

- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)c
{
	[self lv_record:t start:s count:c instances:1 index:nil indexType:MTLIndexTypeUInt16 indexOffset:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)c instanceCount:(NSUInteger)n
{
	[self lv_record:t start:s count:c instances:n index:nil indexType:MTLIndexTypeUInt16 indexOffset:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)c indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
{
	[self lv_record:t start:0 count:c instances:1 index:b indexType:it indexOffset:o];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)c indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)n
{
	[self lv_record:t start:0 count:c instances:n index:b indexType:it indexOffset:o];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)c instanceCount:(NSUInteger)n
          baseInstance:(NSUInteger)bi
{
	_baseInstance = bi;
	[self lv_record:t start:s count:c instances:n index:nil indexType:MTLIndexTypeUInt16 indexOffset:0];
	_baseInstance = 0;
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)c indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)n
                   baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi
{
	_baseVertex = (NSUInteger)bv;
	_baseInstance = bi;
	[self lv_record:t start:0 count:c instances:n index:b indexType:it indexOffset:o];
	_baseVertex = _baseInstance = 0;
}
/* the counts are read when the commit comes to the draw: the program or the GPU may write them until then */
- (void)drawPrimitives:(MTLPrimitiveType)t indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o
{
	_args = b;
	_argsOffset = o;
	[self lv_record:t start:0 count:1 instances:1 index:nil indexType:MTLIndexTypeUInt16 indexOffset:0];
	_args = nil;
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexType:(MTLIndexType)it indexBuffer:(id<MTLBuffer>)ib
            indexBufferOffset:(NSUInteger)io indirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o
{
	_args = b;
	_argsOffset = o;
	[self lv_record:t start:0 count:1 instances:1 index:ib indexType:it indexOffset:io];
	_args = nil;
}
@end

/* which number of a pixel a copy between a buffer and this format is about: 1 depth, 2 stencil, 0: the pixel as it is */
static unsigned
lv_aspect(MTLPixelFormat f, MTLBlitOption o)
{
	const bool both = f == 255 || f == 260;         /* Depth24Unorm_Stencil8, Depth32Float_Stencil8 */
	return f == 253 /* Stencil8: kept beside a depth */ || (both && (o & 2)) ? 2 : both && (o & 1) ? 1 : 0;
}

@implementation LVBlitEncoder
- (void)endEncoding { }
- (void)lv_uses:(id)a and:(id)b
{
	_used = _used ?: [NSMutableArray array];
	for (int i = 0; i < 2; i++) {
		id t = i ? b : a;
		if (t != nil && ![_used containsObject:t]) {
			[_used addObject:t];
		}
	}
}
/* a buffer it reads or writes: kept in mind if it is on the program's own memory */
- (void)lv_usesBuffer:(id)b
{
	_outside = _outside || ![b isKindOfClass:[LVBuffer class]] || ((LVBuffer *)b)->_surface != NULL || ((LVBuffer *)b)->_user != NULL;
	if ([b isKindOfClass:[LVBuffer class]] && ((LVBuffer *)b)->_user != NULL) {
		_users = _users ?: [NSMutableArray array];
		[_users addObject:b];
	}
}
/* copies between textures and buffers of this program alone */
- (BOOL)lv_ownOnly
{
	for (id o in _used) {
		LVTexture *t = o;
		while ([t isKindOfClass:[LVTexture class]] && t->_parent != nil) {
			t = t->_parent;
		}
		if (![t isKindOfClass:[LVTexture class]] || t->_iosurface != NULL || t->_memOwner != nil) {
			return NO;
		}
	}
	return !_outside;
}
/*
 * Texture copies (NRF's still pipeline uses copyFromTexture:sourceSlice:...; it went to forwardInvocation and nothing
 * was copied). They run on the GPU when the command buffer is committed, in order with its passes and kernels.
 */
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
             sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds
       destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dor
{
	if (src == nil || dst == nil) {
		return;
	}
	[self lv_uses:src and:dst];
	_ops = _ops ?: [NSMutableArray array];
	[_ops addObject:^(const struct lvmtl_api *g) {
		lvmtl_res *sr = [(id)src respondsToSelector:@selector(lv_gpuRes)] ? [(id)src lv_gpuRes] : NULL;
		lvmtl_res *dr = [(id)dst respondsToSelector:@selector(lv_gpuRes)] ? [(id)dst lv_gpuRes] : NULL;
		static int said;
		if (sr == NULL || dr == NULL || g->texture_copy_box == NULL) {
			if (said++ < 8) {
				fprintf(stderr, "LVMetal: blit texture copy %lux%lu: no GPU texture (src %p dst %p)\n", (unsigned long)size.width,
				    (unsigned long)size.height, (void *)sr, (void *)dr);
			}
			return;
		}
		if ([(id)dst isKindOfClass:[LVTexture class]]) {
			[(LVTexture *)dst lv_gpuWillWrite];
		}
		if (lv_capture_on() != 0) {
			lv_capture_note("texture", dr, sr, NULL, 0, 0, 0, [NSString stringWithFormat:@"\"box\":[%lu,%lu,%lu,%lu,%lu,%lu],\"fmt\":%lu,"
			    "\"size\":[%lu,%lu,%lu,%lu]", (unsigned long)dor.x, (unsigned long)dor.y, (unsigned long)size.width, (unsigned long)size.height,
			    (unsigned long)so.x, (unsigned long)so.y, (unsigned long)dst.pixelFormat, (unsigned long)dst.width, (unsigned long)dst.height,
			    (unsigned long)src.width, (unsigned long)src.height]);
		}
		for (NSUInteger z = 0; z < MAX(size.depth, 1u); z++) {
			g->texture_copy_box(dr, (unsigned)dl, (unsigned)(ds + dor.z + z), (unsigned)dor.x, (unsigned)dor.y, sr, (unsigned)sl,
			    (unsigned)(ss + so.z + z), (unsigned)so.x, (unsigned)so.y, (unsigned)size.width, (unsigned)size.height);
		}
	}];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl sliceCount:(NSUInteger)sc levelCount:(NSUInteger)lc
{
	for (NSUInteger l = 0; l < lc; l++) {
		for (NSUInteger s = 0; s < sc; s++) {
			MTLSize size = MTLSizeMake(MAX(src.width >> (sl + l), 1u), MAX(src.height >> (sl + l), 1u),
			    src.textureType == MTLTextureType3D ? MAX(src.depth >> (sl + l), 1u) : 1);
			[self copyFromTexture:src sourceSlice:ss + s sourceLevel:sl + l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size
			    toTexture:dst destinationSlice:ds + s destinationLevel:dl + l destinationOrigin:MTLOriginMake(0, 0, 0)];
		}
	}
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst
{
	NSUInteger slices = src.textureType == MTLTextureType3D ? 1 : MAX(src.arrayLength, 1u) *
	    (src.textureType == MTLTextureTypeCube || src.textureType == MTLTextureTypeCubeArray ? 6 : 1);
	[self copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:0 sliceCount:slices
	    levelCount:MIN(src.mipmapLevelCount, dst.mipmapLevelCount)];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
             sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds
       destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dor options:(MTLBlitOption)o
{
	(void)o;
	[self copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size toTexture:dst destinationSlice:ds
	    destinationLevel:dl destinationOrigin:dor];
}
/*
 * Buffers: in order with the rest of the command buffer's work, as Metal has it (they were copied when the copy was
 * encoded). A buffer on an IOSurface is copied by the CPU, its memory being the surface's.
 */
- (void)lv_copyFrom:(LVBuffer *)src offset:(NSUInteger)so to:(LVBuffer *)dst offset:(NSUInteger)d size:(NSUInteger)n
{
	if (![src isKindOfClass:[LVBuffer class]] || ![dst isKindOfClass:[LVBuffer class]] || n == 0 || so + n > src.length ||
	    d + n > dst.length) {
		return;
	}
	[self lv_usesBuffer:src];
	[self lv_usesBuffer:dst];
	_ops = _ops ?: [NSMutableArray array];
	[_ops addObject:^(const struct lvmtl_api *g) {
		lvmtl_res *sr = [src lv_gpuRes], *dr = [dst lv_gpuRes];
		if (sr != NULL && dr != NULL && src->_surface == NULL && dst->_surface == NULL && g->buffer_copy != NULL) {
			g->buffer_copy(dr, d, sr, so, n);
			return;
		}
		g->flush(1);
		uint8_t *to = dst.contents;
		const uint8_t *from = src.contents;
		if (to != NULL && from != NULL) {
			memmove(to + d, from + so, n);
		}
	}];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)dst
     destinationOffset:(NSUInteger)d size:(NSUInteger)n
{
	[self lv_copyFrom:(LVBuffer *)src offset:so to:(LVBuffer *)dst offset:d size:n];
}
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v
{
	const NSUInteger piece = MIN(r.length, (NSUInteger)65536);
	if (piece == 0) {
		return;
	}
	LVBuffer *from = [[LVBuffer alloc] initWithDevice:self.device length:piece options:0 bytes:NULL];
	if ([from lv_back] == NULL) {
		return;
	}
	memset(from->_mem, v, piece);
	for (NSUInteger at = 0; at < r.length; at += piece) {
		[self lv_copyFrom:from offset:0 to:(LVBuffer *)b offset:r.location + at size:MIN(piece, r.length - at)];
	}
}
/* (Maps' glyphs and icons come this way) */
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi
            sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
     destinationOrigin:(MTLOrigin)o
{
	if (![(id)src isKindOfClass:[LVBuffer class]] || ![(id)dst isKindOfClass:[LVTexture class]]) {
		return;
	}
	if (dst.pixelFormat == 253) {
		[self copyFromBuffer:src sourceOffset:so sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:size toTexture:dst
		    destinationSlice:ds destinationLevel:dl destinationOrigin:o options:2];
		return;
	}
	[self lv_uses:dst and:nil];
	[self lv_usesBuffer:src];
	_ops = _ops ?: [NSMutableArray array];
	[_ops addObject:^(const struct lvmtl_api *g) {
		LVBuffer *b = (LVBuffer *)src;
		LVTexture *t = (LVTexture *)dst;
		lvmtl_res *dr = [t lv_gpuRes];
		NSUInteger bw, bh, bb;
		lv_block(t.pixelFormat, &bw, &bh, &bb);
		const NSUInteger row = bpr != 0 ? bpr : (size.width + bw - 1) / bw * bb;
		const NSUInteger image = bpi != 0 ? bpi : row * ((size.height + bh - 1) / bh);
		if (dr == NULL) {
			return;
		}
		[t lv_gpuWillWrite];
		if (lv_capture_on() != 0) {
			const uint8_t *from = b.contents;
			const bool in = from != NULL && so + image * MAX(size.depth, 1u) <= b.length;
			lv_capture_note("buffer", dr, [b lv_gpuRes], in ? from + so : NULL, row, MIN((size.width + bw - 1) / bw * bb, row),
			    (unsigned)((size.height + bh - 1) / bh), [NSString stringWithFormat:@"\"box\":[%lu,%lu,%lu,%lu],\"level\":%lu,\"slice\":%lu,"
			    "\"fmt\":%lu,\"size\":[%lu,%lu],\"off\":%lu,\"row\":%lu,\"image\":%lu,\"len\":%lu", (unsigned long)o.x, (unsigned long)o.y,
			    (unsigned long)size.width, (unsigned long)size.height, (unsigned long)dl, (unsigned long)ds, (unsigned long)t.pixelFormat,
			    (unsigned long)t.width, (unsigned long)t.height, (unsigned long)so, (unsigned long)row, (unsigned long)image,
			    (unsigned long)b.length]);
		}
		if (b->_surface != NULL) {
			g->flush(1);
			const uint8_t *from = b.contents;
			if (from != NULL && so + image * MAX(size.depth, 1u) <= b.length) {
				g->texture_upload(dr, (unsigned)dl, (unsigned)ds, (unsigned)o.x, (unsigned)o.y, (unsigned)o.z, (unsigned)size.width,
				    (unsigned)size.height, (unsigned)MAX(size.depth, 1u), from + so, row, image);
			}
			return;
		}
		if (g->texture_from_buffer != NULL) {
			g->texture_from_buffer(dr, (unsigned)dl, (unsigned)ds, (unsigned)o.x, (unsigned)o.y, (unsigned)o.z, (unsigned)size.width,
			    (unsigned)size.height, (unsigned)MAX(size.depth, 1u), [b lv_gpuRes], so, row, image);
		}
	}];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi
            sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
     destinationOrigin:(MTLOrigin)o options:(MTLBlitOption)opt
{
	const unsigned what = lv_aspect(dst.pixelFormat, opt);
	if (what != 0 && [(id)dst isKindOfClass:[LVTexture class]] && src != nil) {
		[self lv_uses:dst and:nil];
		_ops = _ops ?: [NSMutableArray array];
		[_ops addObject:^(const struct lvmtl_api *g) {
			lvmtl_res *const r = [(LVTexture *)dst lv_gpuRes];
			const NSUInteger bytes = size.width * (what == 2 ? 1 : 4), row = bpr != 0 ? bpr : bytes;
			if (r == NULL || g->texture_aspect == NULL || size.height == 0 || so + row * (size.height - 1) + bytes > src.length) {
				return;
			}
			g->flush(1);
			[(LVTexture *)dst lv_gpuWillWrite];
			g->texture_aspect(r, (unsigned)dl, (unsigned)ds, (unsigned)o.x, (unsigned)o.y, (unsigned)size.width, (unsigned)size.height,
			    (uint8_t *)src.contents + so, row, what, true);
		}];
		return;
	}
	[self copyFromBuffer:src sourceOffset:so sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:size toTexture:dst
	    destinationSlice:ds destinationLevel:dl destinationOrigin:o];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)o
             sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)d
 destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi
{
	if (![(id)src isKindOfClass:[LVTexture class]] || dst == nil) {
		return;
	}
	if (src.pixelFormat == 253) {
		[self copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:o sourceSize:size toBuffer:dst destinationOffset:d
		    destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:2];
		return;
	}
	[self lv_uses:src and:nil];
	[self lv_usesBuffer:dst];
	_back++;
	_ops = _ops ?: [NSMutableArray array];
	[_ops addObject:^(const struct lvmtl_api *g) {
		lvmtl_res *sr = [(LVTexture *)src lv_gpuRes];
		LVBuffer *own = [(id)dst isKindOfClass:[LVBuffer class]] ? (LVBuffer *)dst : nil;
		uint8_t *to = own != nil && own->_user != NULL ? own->_mem : dst.contents;
		NSUInteger bw, bh, bb;
		lv_block(src.pixelFormat, &bw, &bh, &bb);
		const NSUInteger row = bpr != 0 ? bpr : (size.width + bw - 1) / bw * bb, rows = (size.height + bh - 1) / bh;
		const NSUInteger image = bpi != 0 ? bpi : row * rows;
		if (sr == NULL || to == NULL || g->texture_download == NULL ||
		    d + image * (MAX(size.depth, 1u) - 1) + row * (rows - 1) + (size.width + bw - 1) / bw * bb > dst.length) {
			return;
		}
		for (NSUInteger z = 0; z < MAX(size.depth, 1u); z++) {
			g->texture_download(sr, (unsigned)sl, (unsigned)(ss + o.z + z), (unsigned)o.x, (unsigned)o.y, (unsigned)size.width,
			    (unsigned)size.height, to + d + z * image, row);
		}
	}];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)o
             sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)d
 destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi options:(MTLBlitOption)opt
{
	const unsigned what = lv_aspect(src.pixelFormat, opt);
	if (what != 0 && [(id)src isKindOfClass:[LVTexture class]] && dst != nil) {
		[self lv_uses:src and:nil];
		_back++;
		_ops = _ops ?: [NSMutableArray array];
		[_ops addObject:^(const struct lvmtl_api *g) {
			lvmtl_res *const r = [(LVTexture *)src lv_gpuRes];
			const NSUInteger bytes = size.width * (what == 2 ? 1 : 4), row = bpr != 0 ? bpr : bytes;
			if (r != NULL && g->texture_aspect != NULL && size.height != 0 && d + row * (size.height - 1) + bytes <= dst.length) {
				g->texture_aspect(r, (unsigned)sl, (unsigned)ss, (unsigned)o.x, (unsigned)o.y, (unsigned)size.width,
				    (unsigned)size.height, (uint8_t *)dst.contents + d, row, what, false);
			}
		}];
		return;
	}
	[self copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:o sourceSize:size toBuffer:dst destinationOffset:d
	    destinationBytesPerRow:bpr destinationBytesPerImage:bpi];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t
{
	if (![(id)t isKindOfClass:[LVTexture class]] || t.mipmapLevelCount < 2) {
		return;
	}
	[self lv_uses:t and:nil];
	_ops = _ops ?: [NSMutableArray array];
	[_ops addObject:^(const struct lvmtl_api *g) {
		lvmtl_res *r = [(LVTexture *)t lv_gpuRes];
		if (r != NULL && g->texture_mips != NULL) {
			g->texture_mips(r);
		}
	}];
}
- (void)synchronizeResource:(id<MTLResource>)r { (void)r; }
- (void)synchronizeTexture:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l { (void)t; (void)s; (void)l; }
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)t { (void)t; }
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l { (void)t; (void)s; (void)l; }
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)t { (void)t; }
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)t slice:(NSUInteger)s level:(NSUInteger)l { (void)t; (void)s; (void)l; }
- (void)updateFence:(id<MTLFence>)f { (void)f; }
- (void)waitForFence:(id<MTLFence>)f { (void)f; }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
@end

@implementation LVComputePipeline
- (instancetype)initWithDevice:(id<MTLDevice>)device function:(id<MTLFunction>)f
{
	if ((self = [super initWithDevice:device])) {
		_name = f.name ?: @"-";
		_byBlock = [NSMutableDictionary dictionary];
		_mapByBlock = [NSMutableDictionary dictionary];
		_specs = lv_function_specs(f);
		_rec = lv_variant_rec(f.name, 2, _specs) ?: lv_shader_rec(f.name, 2);
		const struct lvmtl_api *g = lv_gpu();
		if (g != NULL && _rec != NULL) {
			for (unsigned e = 0; e < _rec->nemb && e < 32; e++) {
				struct lvmtl_sampler_desc sd = { .s = _rec->emb[e].s, .t = _rec->emb[e].t, .r = _rec->emb[e].r,
					.mag = _rec->emb[e].mag, .min = _rec->emb[e].min, .mip = _rec->emb[e].mip,
					.normalized = _rec->emb[e].norm, .compare = _rec->emb[e].compare,
					.aniso = _rec->emb[e].aniso, .border = _rec->emb[e].border,
					.lod_min = _rec->emb[e].lod_min, .lod_max = _rec->emb[e].lod_max };
				_emb[e] = g->sampler_create(&sd);
			}
		}
		if (_rec == NULL || lv_bootarg("lv_metal_air", 1) == 2) {
			_fn = f;
			_airByBlock = [NSMutableDictionary dictionary];
		}
		fprintf(stderr, "LVMetal: compute pipeline %s: %s\n", _name.UTF8String, _rec != NULL ? "cached" : "not in the cache");
	}
	return self;
}
- (LVAirShader *)lv_airForBlock:(MTLSize)b memory:(const uint32_t *)lengths
{
	if (_fn == nil) {
		return nil;
	}
	struct lvmtl_spec one[11];
	memset(one, 0, sizeof(one));
	const NSUInteger dims[3] = { MAX(b.width, 1u), MAX(b.height, 1u), MAX(b.depth, 1u) };
	for (uint32_t i = 0; i < 11; i++) {
		one[i].id = i < 3 ? i : LVMTL_SPEC_TGMEM + i - 3;
		one[i].bits = i < 3 ? dims[i] : MAX(lengths[i - 3], 16u);
	}
	NSMutableData *sp = [NSMutableData dataWithBytes:one length:sizeof(one)];
	@synchronized (self) {
		id s = _airByBlock[sp];
		if (s == nil) {
			NSData *key = [sp copy];
			if (_specs != nil) {
				[sp appendData:_specs];
			}
			s = lv_air_shader(_fn, sp);
			if (s != nil && lv_air_cso(s, nil) == NULL) {
				s = nil;
			}
			_airByBlock[key] = s ?: [NSNull null];
		}
		return [s isKindOfClass:[LVAirShader class]] ? s : nil;
	}
}
- (void *)lv_shaderForBlock:(MTLSize)b
{
	if (_rec == NULL) {
		return NULL;
	}
	NSString *key = [NSString stringWithFormat:@"%lu,%lu,%lu", (unsigned long)b.width, (unsigned long)b.height,
	    (unsigned long)b.depth];
	@synchronized (self) {
		NSValue *v = _byBlock[key];
		if (v != nil) {
			return v.pointerValue;
		}
		NSMutableData *sp = [NSMutableData data];
		NSUInteger dims[3] = { b.width ? b.width : 1, b.height ? b.height : 1, b.depth ? b.depth : 1 };
		for (uint32_t i = 0; i < 3; i++) {
			struct lvmtl_spec one = { .id = i, .bits = dims[i] };
			[sp appendBytes:&one length:sizeof(one)];
		}
		if (_specs != nil) {
			[sp appendData:_specs];
		}
		NSData *mp = nil;
		void *s = lv_shader_map(_rec, sp, &mp);
		if (s == NULL) {
			return NULL;    /* (not made yet, or not at all: asked again next time) */
		}
		_byBlock[key] = [NSValue valueWithPointer:s];
		if (mp != nil) {
			_mapByBlock[key] = mp;
		}
		return s;
	}
}
- (NSData *)lv_mapForBlock:(MTLSize)b
{
	NSString *key = [NSString stringWithFormat:@"%lu,%lu,%lu", (unsigned long)b.width, (unsigned long)b.height,
	    (unsigned long)b.depth];
	@synchronized (self) {
		return _mapByBlock[key];
	}
}
- (NSUInteger)maxTotalThreadsPerThreadgroup { return (NSUInteger)lv_bootarg("lv_metal_maxthreads", 128); }   /* (512 hung the GPU, run prdl) */
- (NSUInteger)threadExecutionWidth { return 32; }
/* a kernel's imageblock (NRF's pyramid): each thread stores its own elements straight to the texture (the cache's
 * lowering), so no block memory is used; the answer is the size Metal would use, 8 bytes an element being the kernel's */
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)d { return d.width * d.height * 8; }
- (NSUInteger)staticThreadgroupMemoryLength { return 0; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
- (void)dealloc
{
	const struct lvmtl_api *g = lv_gpu();
	for (int e = 0; e < 32 && g != NULL; e++) {
		if (_emb[e] != NULL) {
			g->state_destroy(_emb[e], 0);
		}
	}
}
@end

/* ---- the compute encoder: state; dispatches recorded for commit (stage 3) ---- */
/*
 * lv_mtt=NAME: from the first time a kernel whose name starts with NAME gets a texture, the next 150
 * pipeline changes, texture bindings (with the caller of a nil) and dispatches of any kernel (what a caller binds)
 */
static int lv_tt_left = -1;
static bool
lv_tt_on(LVComputePipeline *p)
{
	static char want[32];
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		size_t n = 0;
		char *args = NULL;
		if (sysctlbyname("kern.bootargs", NULL, &n, NULL, 0) == 0 && n != 0 && (args = calloc(1, n + 1)) != NULL &&
		    sysctlbyname("kern.bootargs", args, &n, NULL, 0) == 0) {
			const char *k = strstr(args, "lv_mtt=");
			if (k != NULL) {
				sscanf(k + 7, "%31[^ ]", want);
			}
		}
		free(args);
	});
	if (want[0] == 0) {
		return false;
	}
	if (lv_tt_left < 0 && p != nil && strncmp(p->_name.UTF8String, want, strlen(want)) == 0) {
		lv_tt_left = 150;
	}
	if (lv_tt_left > 0) {
		lv_tt_left--;
		return true;
	}
	return false;
}
static void
lv_tt_texture(LVComputePipeline *p, id<MTLTexture> t, NSUInteger i)
{
	char line[700];
	int len = snprintf(line, sizeof(line), "LVMetal: trace %s: texture %lu = ", p != nil ? p->_name.UTF8String : "-",
	    (unsigned long)i);
	if (t == nil) {
		void *bt[10];
		int nb = backtrace(bt, 10);
		len += snprintf(line + len, sizeof(line) - (size_t)len, "nil");
		for (int k = 2; k < nb && len < (int)sizeof(line) - 80; k++) {
			Dl_info di;
			if (dladdr(bt[k], &di) != 0 && di.dli_sname != NULL) {
				len += snprintf(line + len, sizeof(line) - (size_t)len, " < %.50s+%#lx", di.dli_sname,
				    (unsigned long)((uintptr_t)bt[k] - (uintptr_t)di.dli_saddr));
			} else {
				len += snprintf(line + len, sizeof(line) - (size_t)len, " < %p", bt[k]);
			}
		}
	} else {
		IOSurfaceRef sf = [(id)t respondsToSelector:@selector(iosurface)] ? t.iosurface : NULL;
		snprintf(line + len, sizeof(line) - (size_t)len, "%s %p %lux%lu fmt %lu usage %lu, IOSurface %u plane %lu",
		    object_getClassName(t), (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height,
		    (unsigned long)t.pixelFormat, (unsigned long)t.usage, sf != NULL ? IOSurfaceGetID(sf) : 0,
		    sf != NULL ? (unsigned long)t.iosurfacePlane : 0ul);
	}
	fprintf(stderr, "%s\n", line);
}

@implementation LVComputeEncoder
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
	if ((self = [super initWithDevice:device])) {
		_records = [NSMutableArray array];
		_keep = [NSMutableArray array];
	}
	return self;
}
- (void)endEncoding { }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)s
{
	_pipe = [(id)s isKindOfClass:[LVComputePipeline class]] ? (LVComputePipeline *)s : nil;
	if (lv_tt_on(_pipe)) {
		fprintf(stderr, "LVMetal: trace encoder %p: pipeline %s\n", (__bridge void *)self,
		    _pipe != nil ? _pipe->_name.UTF8String : object_getClassName(s));
	}
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 31) { _buf[i] = b; _off[i] = o; } }
- (void)setBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { if (i < 31) { _off[i] = o; } }
- (void)setBuffers:(id<MTLBuffer> const *)bufs offsets:(const NSUInteger *)offs withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length && r.location + k < 31; k++) {
		_buf[r.location + k] = bufs[k];
		_off[r.location + k] = offs[k];
	}
}
- (void)setBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i
{
	if (i < 31) {
		_bytes = _bytes ?: [[LVBytes alloc] init];
		_buf[i] = [_bytes put:p length:l device:self.device offset:&_off[i]];
	}
}
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i
{
	if (i < LV_KERNEL_TEXTURES) {
		_tex[i] = t;
	}
	if (lv_tt_on(_pipe)) {
		lv_tt_texture(_pipe, t, i);
	}
}
- (void)setTextures:(id<MTLTexture> const[])t withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setTexture:t[k] atIndex:r.location + k];
	}
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { if (i < 16) { _samp[i] = s; } }
- (void)setSamplerStates:(id<MTLSamplerState> const *)st withRange:(NSRange)r
{
	for (NSUInteger k = 0; k < r.length; k++) {
		[self setSamplerState:st[k] atIndex:r.location + k];
	}
}
- (void)setSamplerState:(id<MTLSamplerState>)st lodMinClamp:(float)a lodMaxClamp:(float)b atIndex:(NSUInteger)i
{
	(void)a; (void)b;
	[self setSamplerState:st atIndex:i];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)l atIndex:(NSUInteger)i
{
	if (i < 8) {
		_tgmem[i] = (uint32_t)l;
	}
}
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
- (void)memoryBarrierWithScope:(MTLBarrierScope)s { (void)s; }
- (void)memoryBarrierWithResources:(id<MTLResource> const *)r count:(NSUInteger)n { (void)r; (void)n; }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)updateFence:(id<MTLFence>)f { (void)f; }
- (void)waitForFence:(id<MTLFence>)f { (void)f; }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u { (void)u; if (r != nil) { [_keep addObject:r]; } }
- (void)useResources:(id<MTLResource> const *)r count:(NSUInteger)n usage:(MTLResourceUsage)u
{
	for (NSUInteger i = 0; i < n; i++) {
		[self useResource:r[i] usage:u];
	}
}
- (void)useHeap:(id<MTLHeap>)h { if (h != nil) { [_keep addObject:h]; } }
- (void)useHeaps:(id<MTLHeap> const *)h count:(NSUInteger)n { (void)h; (void)n; }
- (void)setSamplerStates:(id<MTLSamplerState> const *)st lodMinClamps:(const float *)a lodMaxClamps:(const float *)b withRange:(NSRange)r
{
	(void)a; (void)b;
	[self setSamplerStates:st withRange:r];
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)o threadsPerThreadgroup:(MTLSize)t
{
	_args = b;
	_argsOffset = o;
	[self lv_record:MTLSizeMake(1, 1, 1) block:t];
	_args = nil;
}
- (MTLDispatchType)dispatchType { return MTLDispatchTypeSerial; }
- (void)setImageblockWidth:(NSUInteger)w height:(NSUInteger)h { (void)w; (void)h; }   /* (see imageblockMemoryLength...) */

- (void)lv_record:(MTLSize)groups block:(MTLSize)block
{
	self.dispatches++;
	LVAirShader *air = _pipe != nil && lv_gpu() != NULL ? [_pipe lv_airForBlock:block memory:_tgmem] : nil;
	if (_pipe != nil && _pipe->_rec == NULL && air == nil && !_pipe->_toldNoKernel) {
		_pipe->_toldNoKernel = YES;
		fprintf(stderr, "LVMetal: dispatch of kernel %s: not run, it is not in the cache\n", _pipe->_name.UTF8String);
	}
	if (_pipe == nil || (_pipe->_rec == NULL && air == nil) || lv_gpu() == NULL) {
		return;
	}
	if (air == nil && [_pipe->_name isEqualToString:@"kernelNccMatch"]) {
		/* (ours, kernels/kernelNccMatch.comp: only the first row of a group works; 16 x 7 threads, a wave and three
		 * quarters, stopped the GPU now and then) */
		groups.height = block.height = 1;
	}
	if (air == nil && [_pipe->_name isEqualToString:@"ksepGP7x7_4cf_0_1_half_half4"] && block.width > 32 && block.width % 32 == 0) {
		/* (ours too: no memory or barrier of the group, so a wave at a time; in groups of 128 it stopped the GPU) */
		groups.width *= block.width / 32;
		block.width = 32;
	}
	const struct lvmc_rec *rec = air != nil ? &air->_info.rec : _pipe->_rec;
	struct lvmtl_dispatch d;
	memset(&d, 0, sizeof(d));
	d.cs.shader = air != nil ? lv_air_cso(air, nil) : [_pipe lv_shaderForBlock:block];
	if (d.cs.shader == NULL) {
		return;
	}
	NSData *mapData = air != nil ? nil : [_pipe lv_mapForBlock:block];
	const uint8_t *map = mapData.length >= LVMTL_SLOTMAP_SIZE ? mapData.bytes : NULL;
	const unsigned nimg = lv_image_slots(rec, map);
	__unsafe_unretained id ssbo[LVMTL_ALL_SLOTS] = { nil };
	d.cs.nbuf = MIN(rec->nbuf, LVMTL_MAX_BUF);
	for (unsigned i = 0; i < d.cs.nbuf; i++) {
		unsigned m = (uint8_t)rec->buf[i];
		id b = m < 31 ? _buf[m] : nil;
		NSUInteger at = m < 31 ? _off[m] : 0;
		if (m >= LVMTL_ARG_BUF && air != nil) {
			b = lv_arg_object(&air->_info, m - LVMTL_ARG_BUF, _buf, _off, &at);
		}
		lvmtl_res *r = [b respondsToSelector:@selector(lv_gpuRes)] ? [b lv_gpuRes] : NULL;
		if (r == NULL) {
			if (air != nil && (air->_info.nullcmp & (1u << i))) {
				d.cs.ptr[i] = LVMTL_NULL_PTR;
			}
			continue;
		}
		const int j = lv_ssbo_slot(d.ssbo, &d.nssbo, ssbo, nimg, b, r, _keep);
		if (j >= 0) {
			d.cs.ptr[i] = ((uint64_t)j << 32) | (uint32_t)at;
		}
	}
	for (unsigned i = 0; i < rec->ntex && i < 64; i++) {
		int mi = lv_tex_index(rec, i, _pipe->_specs);
		unsigned m = mi >= 0 ? (unsigned)mi : LV_KERNEL_TEXTURES, slot = rec->tex[i].slot;
		if (map != NULL) {      /* (the slots packed after specialization: 0xff not used) */
			unsigned to = map[(slot & 0x80 ? 256 : 0) + (slot & 0x7f)];
			if (to == 0xff) {
				continue;
			}
			slot = (slot & 0x80) | to;
		}
		id tx = m < LV_KERNEL_TEXTURES ? _tex[m] : nil;
		NSUInteger none;
		if (m >= LVMTL_ARG_TEX && air != nil) {
			tx = lv_arg_object(&air->_info, m - LVMTL_ARG_TEX, _buf, _off, &none);
		}
		lvmtl_res *tr = [tx respondsToSelector:@selector(lv_gpuRes)] ? [tx lv_gpuRes] : NULL;
		if (tx != nil) {
			[_keep addObject:tx];
		}
		if (slot & 0x80) {          /* a written texture: an image */
			slot &= 0x7f;
			if ([tx isKindOfClass:[LVTexture class]]) {
				_wrote = _wrote ?: [NSMutableArray array];
				[_wrote addObject:tx];
			}
			if (slot < 8) {
				d.cs.img[slot] = tr;
				d.cs.nimg = MAX(d.cs.nimg, slot + 1);
			}
			continue;
		}
		if (slot >= LVMTL_MAX_TEX) {
			continue;
		}
		d.cs.tex[slot] = tr;
		d.cs.ntex = MAX(d.cs.ntex, slot + 1);
		if (d.nyuv < 4 && [tx isKindOfClass:[LVTexture class]] && [(LVTexture *)tx lv_yuv:&d.yuv[d.nyuv]]) {
			d.nyuv++;
		}
	}
	for (unsigned i = 0; i < rec->nsamp && i < 64; i++) {
		int m = rec->samp[i].metal;
		unsigned slot = rec->samp[i].slot;
		if (map != NULL) {
			slot = map[128 + (slot & 0x7f)];
		}
		if (slot >= LVMTL_MAX_TEX) {
			continue;
		}
		void *cso = NULL;
		if (m < 0) {
			cso = air != nil ? air->_emb[rec->samp[i].emb & 31] : _pipe->_emb[rec->samp[i].emb & 31];
		} else if (m < 16 && [_samp[m] isKindOfClass:[LVSampler class]]) {
			cso = ((LVSampler *)_samp[m])->_cso;
			[_keep addObject:_samp[m]];
		} else if (m >= LVMTL_ARG_TEX && air != nil) {
			NSUInteger none;
			id sm = lv_arg_object(&air->_info, (unsigned)m - LVMTL_ARG_TEX, _buf, _off, &none);
			if ([sm isKindOfClass:[LVSampler class]]) {
				cso = ((LVSampler *)sm)->_cso;
				[_keep addObject:sm];
			}
		}
		d.cs.samp[slot] = cso != NULL ? cso : lv_default_sampler();
		d.cs.nsamp = MAX(d.cs.nsamp, slot + 1);
	}
	/* a texture or image the kernel uses and nothing bound there: no dispatch (a5xx reads the empty slot: crash) */
	for (unsigned i = 0; i < d.cs.ntex + d.cs.nimg; i++) {
		if ((i < d.cs.ntex ? (void *)d.cs.tex[i] : (void *)d.cs.img[i - d.cs.ntex]) == NULL && map != NULL) {
			if (!_pipe->_toldUnbound) {
				_pipe->_toldUnbound = YES;
				fprintf(stderr, "LVMetal: %s: %s %u not bound, dispatch skipped\n", _pipe->_name.UTF8String,
				    i < d.cs.ntex ? "texture" : "image", i < d.cs.ntex ? i : i - d.cs.ntex);
				/* the function constants it was made with (SpecId = value), then what the encoder has at the kernel's
				 * texture indices and where the slot map puts them */
				const struct lvmtl_spec *sp = _pipe->_specs.bytes;
				for (NSUInteger k = 0; k < _pipe->_specs.length / sizeof(*sp); k++) {
					fprintf(stderr, "LVMetal:   constant SpecId %u = %#llx\n", sp[k].id, (unsigned long long)sp[k].bits);
				}
				for (unsigned k = 0; k < rec->ntex && k < 64; k++) {
					int mk = lv_tex_index(rec, k, _pipe->_specs);
					unsigned sl = rec->tex[k].slot;
					unsigned to = map[(sl & 0x80 ? 256 : 0) + (sl & 0x7f)];
					id tk = mk >= 0 && mk < LV_KERNEL_TEXTURES ? _tex[mk] : nil;
					fprintf(stderr, "LVMetal:   texture index %d: slot %#x -> %#x, bound %s %p, GPU %p\n", mk, sl, to,
					    tk != nil ? object_getClassName(tk) : "nil", (__bridge void *)tk,
					    [tk respondsToSelector:@selector(lv_gpuRes)] ? (void *)[tk lv_gpuRes] : NULL);
				}
			}
			return;
		}
	}
	d.grid[0] = (unsigned)groups.width;
	d.grid[1] = (unsigned)groups.height;
	d.grid[2] = (unsigned)groups.depth;
	d.block[0] = (unsigned)block.width;
	d.block[1] = (unsigned)block.height;
	d.block[2] = (unsigned)block.depth;
	d.pyr7 = air == nil && [_pipe->_name isEqualToString:@"ksepGP7x7_4cf_0_1_half_half4"];
	[_keep addObject:_pipe];
	if (_args != nil) {
		d.args = lv_buf_gpu(_args);
		d.args_offset = (unsigned)_argsOffset;
		if (d.args == NULL) {
			return;
		}
		[_keep addObject:_args];
	}
	[_records addObject:[NSData dataWithBytes:&d length:sizeof(d)]];
	if (lv_prof() != 0) {
		lv_prof_name(d.cs.shader, _pipe->_name);
	}
}
- (void)dispatchThreadgroups:(MTLSize)g threadsPerThreadgroup:(MTLSize)t
{
	if (lv_tt_left > 0 && lv_tt_on(_pipe)) {
		fprintf(stderr, "LVMetal: trace %s: dispatch %lux%lu groups of %lux%lu\n", _pipe != nil ? _pipe->_name.UTF8String : "-",
		    (unsigned long)g.width, (unsigned long)g.height, (unsigned long)t.width, (unsigned long)t.height);
		for (unsigned k = 0; k < 4; k++) {
			id b = _buf[k];
			const uint8_t *c = [b respondsToSelector:@selector(contents)] ? (const uint8_t *)[b contents] : NULL;
			if (c != NULL) {
				c += _off[k];
				fprintf(stderr, "LVMetal: trace   buffer %u (%s, offset %lu): %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x\n",
				    k, object_getClassName(b), (unsigned long)_off[k], c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8], c[9],
				    c[10], c[11], c[12], c[13], c[14], c[15]);
			}
		}
	}
	if (_pipe != nil && [_pipe->_name hasPrefix:@"pyramid"]) {
		lv_diag_note(self, _tex[4], @"pyramid_downsample tex 4");
		if (lv_bootarg("lv_fusdiag", 0) > 0) {
			lv_diag_note(self, _tex[0], @"pyramid_downsample tex 0");
			lv_diag_note(self, _tex[3], @"pyramid_downsample tex 3");
		}
	}
	[self lv_record:g block:t];
}
- (void)dispatchThreads:(MTLSize)n threadsPerThreadgroup:(MTLSize)t
{
	/* (non-uniform: whole threadgroups, the kernel's own bounds checks keep the extra threads out) */
	if (lv_tt_left > 0 && lv_tt_on(_pipe)) {
		fprintf(stderr, "LVMetal: trace %s: dispatch threads %lux%lu in %lux%lu\n", _pipe != nil ? _pipe->_name.UTF8String : "-",
		    (unsigned long)n.width, (unsigned long)n.height, (unsigned long)t.width, (unsigned long)t.height);
	}
	MTLSize g = MTLSizeMake((n.width + t.width - 1) / MAX(t.width, 1u), (n.height + t.height - 1) / MAX(t.height, 1u),
	    (n.depth + t.depth - 1) / MAX(t.depth, 1u));
	if (_pipe != nil && [_pipe->_name hasPrefix:@"pyramid"]) {
		lv_diag_note(self, _tex[4], @"pyramid_downsample tex 4");
	}
	[self lv_record:g block:t];
}
@end

/* ---- MTLCommandBuffer ---- */
/*
 * lv_metal_stat=1: where the commits' time goes, a line every two seconds (all threads together):
 * putting the work together, waiting for the GPU, copying staged pictures back, the handlers, and callers in waitUntilCompleted.
 */
static _Atomic unsigned long lv_stat_us[5], lv_stat_n[5];
static void
lv_stat_add(int what, CFAbsoluteTime s)
{
	static int on = -1;
	static _Atomic unsigned long last;
	if (on < 0) {
		on = (int)lv_bootarg("lv_metal_stat", 0);
	}
	if (!on) {
		return;
	}
	lv_stat_us[what] += (unsigned long)(s * 1e6);
	lv_stat_n[what]++;
	const unsigned long now = (unsigned long)(CFAbsoluteTimeGetCurrent() * 1e3), was = last;
	if (now - was >= 2000 && atomic_compare_exchange_strong(&last, &(unsigned long){ was }, now) && was != 0) {
		unsigned long us[5], n[5];
		for (int i = 0; i < 5; i++) {
			us[i] = atomic_exchange(&lv_stat_us[i], 0);
			n[i] = atomic_exchange(&lv_stat_n[i], 0);
		}
		fprintf(stderr, "LVMetal: stat %lu ms: %lu commits, work %lu ms, GPU wait %lu, back %lu, handlers %lu; %lu waitUntilCompleted %lu ms\n",
		    now - was, n[0], us[0] / 1000, us[1] / 1000, us[2] / 1000, us[3] / 1000, n[4], us[4] / 1000);
	}
}

/*
 * commit returns when its work is with the GPU, as Metal's does (lv_metal_async=0: it waits, as it did). The rest (the wait, the staged pictures
 * back to their surfaces, the handlers) is done by one queue in commit order; waitUntilCompleted waits for it. A handler
 * that waits for a later commit is on that queue itself: it does the ends up to that commit in place.
 */
static os_unfair_lock lv_pend_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray *lv_pending;
static _Atomic int lv_late;     /* command buffers not done that have a drawable to show then, or something for the CPU to put on a surface */
static char lv_done_key;
static void lv_finish_upto(LVCommandBuffer *cb);

static dispatch_queue_t
lv_done_queue(void)
{
	static dispatch_queue_t q;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		q = dispatch_queue_create("lv.metal.done", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
		    QOS_CLASS_USER_INTERACTIVE, 0));
		dispatch_queue_set_specific(q, &lv_done_key, &lv_done_key, NULL);
	});
	return q;
}

/* the handlers of work that is with the GPU, in commit order (not in the commit itself: the caller may hold a lock they take) */
static dispatch_queue_t
lv_sent_queue(void)
{
	static dispatch_queue_t q;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		q = dispatch_queue_create("lv.metal.sent", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
		    QOS_CLASS_USER_INTERACTIVE, 0));
	});
	return q;
}

/* every commit that did not wait is at its end (before work that reads the surfaces by itself) */
static void
lv_finish_all(void)
{
	os_unfair_lock_lock(&lv_pend_lock);
	const BOOL any = lv_pending.count != 0;
	os_unfair_lock_unlock(&lv_pend_lock);
	if (!any) {
		return;
	}
	if (dispatch_get_specific(&lv_done_key) != NULL) {
		lv_finish_upto(nil);
	} else {
		dispatch_sync(lv_done_queue(), ^{ });
	}
}

/*
 * One pass encoded by several threads: a render encoder for each, in the order they were asked for. Here they are passes of
 * their own, one after the other: the first does the load actions, the last the store actions, between them all is kept.
 */
@implementation LVParallelEncoder {
	NSMutableArray<LVRenderEncoder *> *_parts;
	MTLRenderPassDescriptor *_whole;
	__weak LVCommandBuffer *_cb;
}
- (instancetype)initWithCommandBuffer:(LVCommandBuffer *)cb pass:(MTLRenderPassDescriptor *)desc
{
	if ((self = [super initWithDevice:cb.device])) {
		_parts = [NSMutableArray array];
		_whole = [desc copy];
		_cb = cb;
	}
	return self;
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoder
{
	@synchronized (self) {
		id e = [_cb renderCommandEncoderWithDescriptor:_whole];
		if (e != nil) {
			[_parts addObject:e];
		}
		return e;
	}
}
static void
lv_between(MTLRenderPassAttachmentDescriptor *a, BOOL first, BOOL last)
{
	if (a.texture == nil) {
		return;
	}
	if (!first) {
		a.loadAction = MTLLoadActionLoad;
	}
	if (!last) {
		a.storeAction = MTLStoreActionStore;
	}
}
- (void)endEncoding
{
	if (_parts.count == 0) {
		[self renderCommandEncoder];            /* (a pass that only clears) */
	}
	for (NSUInteger i = 0; i < _parts.count; i++) {
		const BOOL first = i == 0, last = i + 1 == _parts.count;
		MTLRenderPassDescriptor *p = [_whole copy];
		for (unsigned k = 0; k < 8; k++) {
			lv_between(p.colorAttachments[k], first, last);
		}
		lv_between(p.depthAttachment, first, last);
		lv_between(p.stencilAttachment, first, last);
		_parts[i].pass = p;
		[_parts[i] endEncoding];
	}
}
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { if (i < 8) { _whole.colorAttachments[i].storeAction = a; } }
- (void)setDepthStoreAction:(MTLStoreAction)a { _whole.depthAttachment.storeAction = a; }
- (void)setStencilStoreAction:(MTLStoreAction)a { _whole.stencilAttachment.storeAction = a; }
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)o atIndex:(NSUInteger)i { (void)o; (void)i; }
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)o { (void)o; }
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)o { (void)o; }
- (void)insertDebugSignpost:(NSString *)s { (void)s; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }
@end

/* the buffers on the program's own memory that the passes use (each once) */
static void
lv_user_add(NSMutableArray<LVBuffer *> *to, __unsafe_unretained id o)
{
	if ([o isKindOfClass:[LVTexture class]]) {
		__unsafe_unretained LVTexture *t = o;
		while (t->_parent != nil) {
			t = t->_parent;
		}
		o = t->_memOwner;
	}
	if ([o isKindOfClass:[LVBuffer class]] && ((LVBuffer *)o)->_user != NULL && ![to containsObject:o]) {
		[to addObject:o];
	}
}

static NSArray<LVBuffer *> *
lv_users_of(NSArray *passes)
{
	NSMutableArray<LVBuffer *> *const a = [NSMutableArray array];
	for (id enc in passes) {
		if ([enc isKindOfClass:[LVComputeEncoder class]]) {
			for (id o in ((LVComputeEncoder *)enc)->_keep) {
				lv_user_add(a, o);
			}
		} else if ([enc isKindOfClass:[LVBlitEncoder class]]) {
			for (id o in ((LVBlitEncoder *)enc)->_users) {
				lv_user_add(a, o);
			}
			for (id o in ((LVBlitEncoder *)enc)->_used) {
				lv_user_add(a, o);
			}
		} else if ([enc isKindOfClass:[LVRenderEncoder class]]) {
			LVRenderEncoder *const e = enc;
			for (id o in e->_keep) {
				lv_user_add(a, o);
			}
			for (NSUInteger i = 0; i < 8; i++) {
				lv_user_add(a, e.pass.colorAttachments[i].texture);
			}
		}
	}
	return a;
}

/*
 * tulip: the window server's work is put together for the GPU in a thread of its own. A frame of an application that opens or of
 * the control centre takes CoreAnimation 6-9 ms and us 8-11, all in the display's thread: at 1113 MHz the control centre and the
 * notifications came with 38 frames a second, with this 51. The display's thread is at the next frame while the last one is
 * encoded: not only -commit returns before that, which is what
 * Metal's does, but -commitAndWaitUntilSubmitted too when only the display's surfaces are drawn on. The surface goes to the display
 * then before its picture is with the GPU: the kernel is promised that one, and waits for it (xnu patch 2046).
 * There is one such thread for all queues, so that the work goes to the GPU in the order of the commits as before.
 * lv_metal_pipe=0: every commit encodes its work itself; 2: in every program, whatever the kernel knows (tests).
 */
static NSMutableArray<LVCommandBuffer *> *lv_pipe;      /* (lv_order_lock) */
static dispatch_semaphore_t lv_pipe_some;
static pthread_t lv_pipe_thread;
/*
 * After every 64th pass of a frame CoreAnimation commits what there is (its set_surface; it may be the end of the frame too). So such
 * a command buffer's picture is not copied out to be shown when the next one comes within a few milliseconds: it was half a frame.
 * (Of the thread that encodes, both.)
 */
#define LV_FRAME_PART 64
static NSMutableArray<LVCommandBuffer *> *lv_owed;      /* those whose promise is to be kept with the next picture */
static CFTimeInterval lv_owed_until;

static void
lv_show_owed(void)
{
	const struct lvmtl_api *const g = lv_gpu();
	const uint32_t shown = lv_canvas_show(g, lv_owed.lastObject->_shownOn);
	void *const fence = g->flush_fence();
	g->submit(fence);
	for (LVCommandBuffer *cb in lv_owed) {
		[cb lv_keepPromise:shown];
	}
	[lv_owed removeAllObjects];
	dispatch_async(lv_done_queue(), ^{ g->wait(fence); });
}

static void *
lv_pipe_main(void *arg)
{
	(void)arg;
	pthread_setname_np("lv.metal.encode");
	lv_owed = [NSMutableArray array];
	for (;;) {
		const CFTimeInterval left = lv_owed_until - lv_now();
		if (dispatch_semaphore_wait(lv_pipe_some, lv_owed.count == 0 ? DISPATCH_TIME_FOREVER :
		    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(left, 0) * NSEC_PER_SEC))) != 0) {
			@autoreleasepool {
				lv_show_owed();
			}
			continue;
		}
		@autoreleasepool {
			os_unfair_lock_lock(&lv_order_lock);
			LVCommandBuffer *const cb = lv_pipe[0];
			[lv_pipe removeObjectAtIndex:0];
			os_unfair_lock_unlock(&lv_order_lock);
			[cb lv_commit];
			dispatch_group_leave(cb->_sent);
		}
	}
	return NULL;
}

static bool
lv_piped(void)
{
	static dispatch_once_t once;
	static bool on;
	dispatch_once(&once, ^{
		const struct lvmtl_api *const g = lv_gpu();
		const int mode = (int)lv_bootarg("lv_metal_pipe", 1);
		if (mode == 0 || lv_bootarg("lv_metal_async", 1) == 0 || g == NULL || g->surface_promise == NULL || g->submit == NULL ||
		    (mode != 2 && (strcmp(getprogname(), "backboardd") != 0 || g->surface_promise(0, 0, 0) == 0))) {
			return;
		}
		lv_pipe = [NSMutableArray array];
		lv_pipe_some = dispatch_semaphore_create(0);
		on = pthread_create(&lv_pipe_thread, NULL, lv_pipe_main, NULL) == 0;
		fprintf(stderr, "LVMetal: commits are encoded in a thread of their own: %s\n", on ? "yes" : "no");
	});
	return on;
}

static int
lv_priority_of(pthread_t t)
{
	thread_extended_info_data_t i;
	mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
	return thread_info(pthread_mach_thread_np(t), THREAD_EXTENDED_INFO, (thread_info_t)&i, &n) == KERN_SUCCESS ? i.pth_priority : 0;
}

/* the thread that encodes is as urgent as the one that gives the frames, whose priority is fixed */
static void
lv_pipe_like_me(void)
{
	static _Atomic int is;
	const int mine = lv_priority_of(pthread_self());
	if (mine == 0 || abs(mine - is) <= 1) {        /* (it goes up and down by one) */
		return;
	}
	is = mine;
	struct sched_param p = { .sched_priority = mine };
	pthread_setschedparam(lv_pipe_thread, SCHED_RR, &p);
	const int got = lv_priority_of(lv_pipe_thread);
	if (got != 0 && got != mine) {          /* (it counts from 31, the task's may be another) */
		p.sched_priority += mine - got;
		pthread_setschedparam(lv_pipe_thread, SCHED_RR, &p);
	}
	static int told;
	if (told++ < 4) {
		fprintf(stderr, "LVMetal: the encoding thread's priority: %d as %d\n", lv_priority_of(lv_pipe_thread), mine);
	}
}

@implementation LVCommandBuffer
/*
 * Before a commit that is not waited for: does it draw on one of the display's surfaces and write no other surface? Then its
 * picture is promised to the kernel.
 */
- (BOOL)lv_promiseFrame
{
	LVTexture *on = nil;
	_asked = YES;
	for (id enc in _passes) {
		LVRenderEncoder *const e = enc;
		/* (CoreAnimation measures how bright it is behind the status bar 5 times a second and copies that out after the picture:
		 * those frames, every 13th of a list being scrolled, were handed over 4 ms late) */
		if ([enc isKindOfClass:[LVBlitEncoder class]] && [(LVBlitEncoder *)enc lv_ownOnly]) {
			continue;
		}
		if (![enc isKindOfClass:[LVRenderEncoder class]]) {
			return NO;
		}
		for (NSUInteger i = 0; i < LVMTL_MAX_COLOR; i++) {
			MTLRenderPassColorAttachmentDescriptor *const a = e.pass.colorAttachments[i];
			LVTexture *t = (LVTexture *)a.texture;
			if (a.resolveTexture != nil || (t != nil && ![t isKindOfClass:[LVTexture class]])) {
				return NO;
			}
			while (t != nil && t->_parent != nil) {
				t = t->_parent;
			}
			if (t == nil || t->_iosurface == NULL) {
				continue;
			}
			if (!t->_gpuTried) {
				(void)[t lv_gpuRes];
			}
			if (!t->_canvas || (on != nil && on->_iosurface != t->_iosurface)) {
				return NO;
			}
			on = t;
		}
	}
	_ownOnly = on == nil && _passes.count != 0 && _drawables.count == 0 && _waits == nil && _signals == nil;
	if (on == nil || _drawables.count != 0 || _waits != nil) {
		return NO;
	}
	_promise = lv_gpu()->surface_promise(IOSurfaceGetID(on->_iosurface), 0, 0);
	if (_promise == 0) {
		return NO;
	}
	_shownOn = (IOSurfaceRef)CFRetain(on->_iosurface);
	return YES;
}

/*
 * The other programs' surfaces it reads are in use until it is with the GPU: CoreAnimation takes a commit that has returned for
 * that, and may give them back at once. (After that the GPU's order does.)
 */
- (void)lv_holdReads
{
	for (id enc in _passes) {
		NSArray *const all = [enc isKindOfClass:[LVRenderEncoder class]] ? ((LVRenderEncoder *)enc)->_keep :
		    [enc isKindOfClass:[LVComputeEncoder class]] ? ((LVComputeEncoder *)enc)->_keep :
		    [enc isKindOfClass:[LVBlitEncoder class]] ? ((LVBlitEncoder *)enc)->_used : nil;
		for (__unsafe_unretained id o in all) {
			if (![o isKindOfClass:[LVTexture class]]) {
				continue;
			}
			LVTexture *t = o;
			while (t->_parent != nil) {
				t = t->_parent;
			}
			if (t->_iosurface == NULL || t->_canvas || (_reads != nil && [_reads indexOfObjectIdenticalTo:t] != NSNotFound)) {
				continue;
			}
			_reads = _reads ?: [NSMutableArray array];
			[_reads addObject:t];
			IOSurfaceIncrementUseCount(t->_iosurface);
		}
	}
}

/* its picture is with the GPU, on the surface `shown` */
- (void)lv_keepPromise:(uint32_t)shown
{
	if (_promise != 0) {
		lv_gpu()->surface_promise(IOSurfaceGetID(_shownOn), _promise, shown);
		_promise = 0;
		CFRelease(_shownOn);
		_shownOn = NULL;
	}
}

/* its work is; owes: but it is not copied out to be shown yet */
- (void)lv_isWithGPU:(uint32_t)shown owes:(bool)owes
{
	for (LVTexture *t in _reads) {
		IOSurfaceDecrementUseCount(t->_iosurface);
	}
	_reads = nil;
	if (owes) {
		if (_promise != 0) {
			[lv_owed addObject:self];
		}
		return;
	}
	[self lv_keepPromise:shown];
	if (lv_owed.count != 0 && pthread_equal(pthread_self(), lv_pipe_thread)) {
		for (LVCommandBuffer *cb in lv_owed) {
			[cb lv_keepPromise:shown];
		}
		[lv_owed removeAllObjects];
	}
}

/* on the queue only: the ends of the commits in their order, up to and with cb (nil: all there are) */
static void
lv_finish_upto(LVCommandBuffer *cb)
{
	for (;;) {
		LVCommandBuffer *first = nil;
		os_unfair_lock_lock(&lv_pend_lock);
		if ((cb == nil || cb->_pending) && lv_pending.count != 0) {
			first = lv_pending[0];
			[lv_pending removeObjectAtIndex:0];
			first->_pending = NO;
		}
		os_unfair_lock_unlock(&lv_pend_lock);
		if (first == nil) {
			break;
		}
		[first lv_finish];
	}
}

- (void)lv_finish
{
	const struct lvmtl_api *g = lv_gpu();
	const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	g->wait(_fence);
	_fence = NULL;
	const CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
	if (_from != 0) {
		static FILE *f;
		f = f ?: fopen("/private/var/tmp/lvtimes.txt", "a");
		if (f != NULL) {        /* (ms: made at, encoded in, committed in, done after that; encoders) */
			fprintf(f, "%.2f %.2f %.2f %.2f %lu\n", fmod(_made, 1000) * 1e3, (_from - _made) * 1e3, (_till - _from) * 1e3, (t1 - _till) * 1e3,
			    (unsigned long)_passes.count);
			fflush(f);
		}
	}
	[LVTexture lv_stagedBack:_staged];
	for (LVBuffer *b in _surfaceBuffers) {
		[b lv_surfaceOut];
	}
	_staged = _surfaceBuffers = nil;
	const CFAbsoluteTime t2 = CFAbsoluteTimeGetCurrent();
	_ended = lv_now();
	if (_told != nil) {                      /* (those of the start come first; not for ever: one may wait for this end) */
		dispatch_group_wait(_told, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4));
	}
	_status = MTLCommandBufferStatusCompleted;
	lv_call_handlers(_scheduled, self);
	[self lv_show];
	lv_late -= _behind;
	lv_call_handlers(_completed, self);
	lv_stat_add(1, t1 - t0);
	lv_stat_add(2, t2 - t1);
	lv_stat_add(3, CFAbsoluteTimeGetCurrent() - t2);
	dispatch_group_leave(_done);
}

- (instancetype)initWithQueue:(LVCommandQueue *)queue
{
	if ((self = [super initWithDevice:queue.device])) {
		_commandQueue = queue;
		_passes = [NSMutableArray array];
		_completed = [NSMutableArray array];
		_scheduled = [NSMutableArray array];
		_drawables = [NSMutableArray array];
		_when = [NSMutableArray array];
		_status = MTLCommandBufferStatusNotEnqueued;
		_made = CFAbsoluteTimeGetCurrent();
	}
	return self;
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc
{
	LVRenderEncoder *e = [[LVRenderEncoder alloc] initWithDevice:self.device];
	e.pass = [desc copy];
	[_passes addObject:e];
	return e;
}

- (id<MTLParallelRenderCommandEncoder>)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc
{
	return desc == nil ? nil : [[LVParallelEncoder alloc] initWithCommandBuffer:self pass:desc];
}

- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
	LVBlitEncoder *e = [[LVBlitEncoder alloc] initWithDevice:self.device];
	[_passes addObject:e];           /* (its texture copies run in order with the passes) */
	return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
	LVComputeEncoder *e = [[LVComputeEncoder alloc] initWithDevice:self.device];
	[_passes addObject:e];           /* (in order with the render passes: commit runs them as encoded) */
	return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)t
{
	(void)t;
	return [self computeCommandEncoder];
}

- (NSMutableDictionary *)userDictionary
{
	@synchronized (self) {
		if (_userDictionary == nil) {
			_userDictionary = [NSMutableDictionary dictionary];
		}
		return _userDictionary;
	}
}

- (void)addScheduledHandler:(__unsafe_unretained MTLCommandBufferHandler)block
{
	LVHandler *const h = lv_handler((__bridge void *)block);
	if (_status >= MTLCommandBufferStatusScheduled) {       /* (too late for the list: CoreAnimation may do that) */
		dispatch_async(lv_sent_queue(), ^{
			lv_call_handlers(@[ h ], self);
		});
		return;
	}
	[_scheduled addObject:h];
}
- (void)addCompletedHandler:(__unsafe_unretained MTLCommandBufferHandler)block { [_completed addObject:lv_handler((__bridge void *)block)]; }
- (void)lv_present:(id<MTLDrawable>)d when:(CFTimeInterval)t
{
	if (d != nil) {
		[_drawables addObject:d];
		[_when addObject:@(t)];
	}
}
- (void)lv_show
{
	for (NSUInteger i = 0; i < _drawables.count; i++) {
		id<MTLDrawable> d = _drawables[i];
		const CFTimeInterval t = [_when[i] doubleValue];
		if (t > 0 && [(id)d respondsToSelector:@selector(presentAtTime:)]) {
			[d presentAtTime:t];
		} else if (t < 0 && [(id)d respondsToSelector:@selector(presentAfterMinimumDuration:)]) {
			[d presentAfterMinimumDuration:-t];
		} else {
			[d present];
		}
	}
}
- (void)presentDrawable:(id<MTLDrawable>)drawable { [self lv_present:drawable when:0]; }
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)t { [self lv_present:drawable when:MAX(t, 0)]; }
/*
 * Events: the GPU does all work in the order it is committed in, whatever the queue. So a wait has nothing to do but when its signal is
 * not there yet: then the commit is held back (-commit). The value is set when the work before it is done.
 */
- (void)encodeSignalEvent:(id<MTLEvent>)e value:(uint64_t)v
{
	if ([(id)e isKindOfClass:[LVSharedEvent class]]) {
		_signals = _signals ?: [NSMutableArray array];
		[_signals addObject:@[ e, @(v) ]];
	}
	[self addCompletedHandler:^(id<MTLCommandBuffer> cb) {
		(void)cb;
		if ([(id)e respondsToSelector:@selector(setSignaledValue:)]) {
			((id<MTLSharedEvent>)e).signaledValue = v;
		}
	}];
}
- (void)encodeWaitForEvent:(id<MTLEvent>)e value:(uint64_t)v
{
	if (![(id)e isKindOfClass:[LVSharedEvent class]] || [(LVSharedEvent *)e lv_promised:v]) {
		return;
	}
	for (NSArray *s in _signals) {          /* (its own, before this) */
		if (s[0] == (id)e && [s[1] unsignedLongLongValue] >= v) {
			return;
		}
	}
	_waits = _waits ?: [NSMutableArray array];
	[_waits addObject:@[ e, @(v) ]];
}
- (void)encodeWaitForEvent:(id<MTLEvent>)e value:(uint64_t)v timeout:(uint32_t)t { (void)t; [self encodeWaitForEvent:e value:v]; }
- (void)presentDrawable:(id<MTLDrawable>)d afterMinimumDuration:(CFTimeInterval)t { [self lv_present:d when:-MAX(t, 0)]; }
- (void)presentDrawable:(id<MTLDrawable>)d options:(id)o { (void)o; [self presentDrawable:d]; }
- (void)enqueue
{
	os_unfair_lock_lock(&lv_order_lock);
	if (_place == nil && _status == MTLCommandBufferStatusNotEnqueued) {
		[self lv_place];
		_status = MTLCommandBufferStatusEnqueued;
	}
	os_unfair_lock_unlock(&lv_order_lock);
}
/* (locked) */
- (void)lv_place
{
	LVCommandQueue *q = (LVCommandQueue *)_commandQueue;
	_place = [LVPlace new];
	_place->_cb = self;
	q->_order = q->_order ?: [NSMutableArray array];
	[q->_order addObject:_place];
}
/* (locked) may it go to the GPU, as far as its events are concerned? */
- (BOOL)lv_free
{
	if (!_late) {
		for (NSArray *w in _waits) {
			if (![(LVSharedEvent *)w[0] lv_promised:[w[1] unsignedLongLongValue]]) {
				return NO;
			}
		}
	}
	return YES;
}
- (void)dealloc
{
	if (_place != nil) {                    /* (never committed: those behind it need not wait) */
		[(LVCommandQueue *)_commandQueue lv_go];
	}
}
- (void)waitUntilScheduled
{
	if (_sent != nil) {
		dispatch_group_wait(_sent, DISPATCH_TIME_FOREVER);
	}
}
- (void)waitUntilCompleted
{
	const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	dispatch_group_t done = _done;
	[self waitUntilScheduled];
	if (done != nil) {
		if (dispatch_get_specific(&lv_done_key) != NULL) {
			lv_finish_upto(self);
		} else {
			dispatch_group_wait(done, DISPATCH_TIME_FOREVER);
		}
	}
	lv_stat_add(4, CFAbsoluteTimeGetCurrent() - t0);
}
/* (VideoToolbox commits this way: forwarded to nothing, its transfers never ran, run vtf) */
/*
 * Whether the work is submitted. CoreAnimation gives the pictures of applications (its 'asynchronous pages') that a frame used
 * free at once then, else in scheduled handlers it adds after this; and the next frame draws nothing in the place of a picture
 * that is not free. Without a result (whatever the register held) the card of an application being closed flickered black and
 * that of one being opened was not there at all.
 */
- (BOOL)commitAndWaitUntilSubmitted
{
	static dispatch_group_t last;           /* (lv_order_lock) the display's frame before this */
	static IOSurfaceID lastOn;              /* ... and what it was drawn on */
	const BOOL piped = lv_piped(), frame = piped && [self lv_promiseFrame];
	if (piped && !frame && _ownOnly) {
		/* (the first part of a frame, see LV_FRAME_PART, up to its picture: nobody else sees any of it) */
		lv_pipe_like_me();
		[self commit];
		return YES;
	}
	if (frame) {
		const IOSurfaceID on = IOSurfaceGetID(_shownOn);
		lv_pipe_like_me();
		[self commit];
		os_unfair_lock_lock(&lv_order_lock);
		dispatch_group_t before = last;
		last = _sent;
		/* (the second part of a frame does not wait for the first one) */
		const bool same = lastOn == on;
		lastOn = on;
		os_unfair_lock_unlock(&lv_order_lock);
		if (before != nil && !same) {   /* (one frame ahead, not more) */
			dispatch_group_wait(before, DISPATCH_TIME_FOREVER);
		}
		return YES;
	}
	[self commit];
	[self waitUntilScheduled];
	return YES;
}
- (NSError *)error { return nil; }
- (CFTimeInterval)kernelStartTime { return _begun; }
- (CFTimeInterval)kernelEndTime { return _gone; }
- (CFTimeInterval)GPUStartTime { return _ended != 0 ? MIN(_gone, _ended) : 0; }
- (CFTimeInterval)GPUEndTime { return _ended; }
- (BOOL)retainedReferences { return YES; }
- (void)pushDebugGroup:(NSString *)s { (void)s; }
- (void)popDebugGroup { }

/* stage 3: one pass on the GPU (clears, then the recorded draws). NO: an attachment had no GPU texture (CPU clear). */
- (BOOL)lv_runPass:(LVRenderEncoder *)e gpu:(const struct lvmtl_api *)g
{
	struct lvmtl_pass p;
	memset(&p, 0, sizeof(p));
	BOOL any = NO, all = YES;
	for (NSUInteger i = 0; i < LVMTL_MAX_COLOR; i++) {
		MTLRenderPassColorAttachmentDescriptor *a = e.pass.colorAttachments[i];
		id t = a.texture;
		if (t == nil) {
			continue;
		}
		lvmtl_res *r = [t respondsToSelector:@selector(lv_gpuRes)] ? [t lv_gpuRes] : NULL;
		if (r == NULL) {
			all = NO;
			if (a.loadAction == MTLLoadActionClear && [t isKindOfClass:[LVTexture class]]) {
				[(LVTexture *)t lv_clear:a.clearColor];
			}
			continue;
		}
		p.color[i] = r;
		if ([t isKindOfClass:[LVTexture class]]) {
			/* (a staged target - a plane of a camera surface - goes back to its surface after the commit) */
			[(LVTexture *)t lv_gpuWillWrite];
		}
		p.level[i] = (unsigned)a.level;
		p.slice[i] = (unsigned)(a.slice + a.depthPlane);
		p.load[i] = (uint8_t)a.loadAction;
		p.clear[i][0] = a.clearColor.red;
		p.clear[i][1] = a.clearColor.green;
		p.clear[i][2] = a.clearColor.blue;
		p.clear[i][3] = a.clearColor.alpha;
		if (!any) {
			p.width = (unsigned)MAX([(id<MTLTexture>)t width] >> a.level, 1u);
			p.height = (unsigned)MAX([(id<MTLTexture>)t height] >> a.level, 1u);
		}
		any = YES;
	}
	MTLRenderPassDepthAttachmentDescriptor *da = e.pass.depthAttachment;
	MTLRenderPassStencilAttachmentDescriptor *sa = e.pass.stencilAttachment;
	id dt = da.texture;
	if (sa.texture != nil && sa.texture != dt && [(id)sa.texture isKindOfClass:[LVTexture class]]) {
		/* a stencil texture of its own: the GPU keeps stencil beside depth, so with a depth texture both are one more */
		LVTexture *s = (LVTexture *)sa.texture;
		if (dt != nil) {
			if (s->_withDepth == nil) {
				MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
				    width:s.width height:s.height mipmapped:NO];
				d.usage = MTLTextureUsageRenderTarget;
				d.storageMode = MTLStorageModePrivate;
				s->_withDepth = [[LVTexture alloc] initWithDevice:self.device descriptor:d iosurface:NULL plane:0];
			}
			s = s->_withDepth;
		}
		dt = s;
	}
	lvmtl_res *dr = [dt respondsToSelector:@selector(lv_gpuRes)] ? [dt lv_gpuRes] : NULL;
	if (dr != NULL) {
		p.depth = dr;
		p.depth_load = da.texture != nil ? (uint8_t)da.loadAction : 0;
		p.clear_depth = da.clearDepth;
		p.stencil_load = sa.texture != nil ? (uint8_t)sa.loadAction : 0;
		p.clear_stencil = (uint8_t)sa.clearStencil;
		const NSUInteger level = da.texture != nil ? da.level : sa.level;
		p.depth_level = (unsigned)level;
		p.depth_slice = (unsigned)(da.texture != nil ? da.slice + da.depthPlane : sa.slice + sa.depthPlane);
		if ([dt isKindOfClass:[LVTexture class]]) {
			[(LVTexture *)dt lv_gpuWillWrite];
		}
		if (!any) {
			p.width = (unsigned)MAX([(id<MTLTexture>)dt width] >> level, 1u);
			p.height = (unsigned)MAX([(id<MTLTexture>)dt height] >> level, 1u);
		}
		any = YES;
	}
	if (!any) {
		for (NSData *k in e->_kernels) {
			g->dispatch(k.bytes);
		}
		return all;
	}
	lv_canvas_upright(g, e);
	for (NSUInteger i = 0; i < LVMTL_MAX_COLOR; i++) {
		LVTexture *t = (LVTexture *)e.pass.colorAttachments[i].texture;
		if (t == nil || ![t isKindOfClass:[LVTexture class]] || !t->_canvas) {
			continue;
		}
		if (p.load[i] == MTLLoadActionClear) {
			lv_canvas_drawn(t->_iosurface, t->_turn, 0, 0, 0, 0);
		}
		for (unsigned k = 0; k < e->_recs.n; k++) {
			const int *sc = lv_rec_at(&e->_recs, k)->d.scissor;
			lv_canvas_drawn(t->_iosurface, t->_turn, sc[0], sc[1], sc[2], sc[3]);
		}
	}
	if (e->_out) {
		return all;
	}
	for (LVTexture *t in e->_yuvs) {
		struct lvmtl_yuv u;
		/* (once for each change of the surface: a layer of the wallpaper, 1105 x 1160, is one of these in every frame) */
		const uint32_t seed = IOSurfaceGetSeed(t->_iosurface);
		if (t->_yuvMade && t->_yuvSeed == seed && !t->_gpuShared) {
			continue;
		}
		if (g->yuv != NULL && [t lv_yuv:&u]) {
			g->yuv(&u);
			t->_yuvMade = YES;
			t->_yuvSeed = seed;
		}
	}
	/*
	 * A photo-sized pass goes to the GPU in bands of about lv_metal_band kilopixels (0: whole), each a submission of its own:
	 * the fusion of a 12 megapixel photo takes up to 1.2 s a pass, and with the passes before it the GPU looked hung (the
	 * watchdog's 2 s). The screen's frames get in between them too.
	 */
	static int kpix = -1;
	if (kpix < 0) {
		kpix = lv_bootarg("lv_metal_band", 1500);
	}
	const uint64_t area = (uint64_t)p.width * p.height;
	unsigned bands = kpix > 0 && area >= 3000000 && dr == NULL && e->_kernels == nil ? (unsigned)(area / ((unsigned)kpix * 1000u)) : 1;
	for (unsigned k = 0; k < e->_recs.n && bands > 1; k++) {
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			bands = lv_rec_at(&e->_recs, k)->d.fbtex[i] != 0 ? 1 : bands;       /* (reads the target: in one go) */
		}
	}
	const unsigned rows = bands > 1 ? (p.height / bands + 31) & ~31u : p.height;
	const unsigned nrec = e->_recs.n;
	if (bands <= 1 && nrec > 1 && dr == NULL && p.color[0] != NULL && p.color[1] == NULL && p.color[2] == NULL && p.color[3] == NULL) {
		lv_find_covered(e, (int)p.width, (int)p.height);
	}
	const uint8_t *const skip = e->_skip;
	unsigned nclip = e->_nclip;
	for (unsigned top = 0; top < p.height; top += rows) {
		if (top != 0 || e->_from != 0) {
			memset(p.load, 1 /* load */, sizeof(p.load));
		}
		g->pass_begin(&p);
		if (top == 0 && e->_visible != nil) {
			lvmtl_res *const r = lv_buf_gpu(e.pass.visibilityResultBuffer);
			if (r != NULL) {
				g->visible_begin(r, e->_visible.bytes, (unsigned)(e->_visible.length / 4));
			}
		}
		for (unsigned at = e->_from; at < nrec; at++) {
			if (bands <= 1) {
				const struct lvmtl_dispatch *const kernel = lv_rec_at(&e->_recs, at)->kernel;
				if (kernel != NULL) {
					g->dispatch(kernel);
				} else if (skip == NULL || !skip[at]) {
					g->draw(&lv_rec_at(&e->_recs, at)->d);
				} else if (skip[at] == 2 && nclip > 0) {
					struct lvmtl_draw *const d = &lv_rec_at(&e->_recs, at)->d;
					const struct lv_clip *const c = &e->_clip[--nclip];
					int was[4];
					memcpy(was, d->scissor, sizeof(was));
					for (unsigned i = 0; i < c->n; i++) {
						const struct lv_box b = c->box[i];
						memcpy(d->scissor, (int[4]){ b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0 }, sizeof(was));
						g->draw(d);
					}
					memcpy(d->scissor, was, sizeof(was));
				}
				if (at + 1 == e->_cut) {
					g->pass_end();
					lv_memo_cut(g);
					memset(p.load, 1 /* load */, sizeof(p.load));
					g->pass_begin(&p);
				}
				continue;
			}
			struct lvmtl_draw d = lv_rec_at(&e->_recs, at)->d;
			if (d.scissor[2] == 0) {
				d.scissor[2] = (int)p.width;
				d.scissor[3] = (int)p.height;
			}
			const int y0 = MAX(d.scissor[1], (int)top), y1 = MIN(d.scissor[1] + d.scissor[3], (int)(top + rows));
			if (y1 > y0) {
				d.scissor[1] = y0;
				d.scissor[3] = y1 - y0;
				g->draw(&d);
			}
		}
		g->pass_end();
		if (area >= 3000000) {
			g->flush(0);
		}
	}
	if (lv_capture_on() != 0) {
		lv_capture(e, &p, g);
	}
	/*
	 * resolveTexture (storeAction MultisampleResolve / StoreAndMultisampleResolve): the pass draws into a memoryless
	 * (multisampled) target and the picture goes to the resolve texture - PridePoster's IOSurface (run prdc). Our
	 * targets are single-sampled: a copy.
	 */
	for (NSUInteger i = 0; i < LVMTL_MAX_COLOR && g->texture_copy != NULL; i++) {
		MTLRenderPassColorAttachmentDescriptor *a = e.pass.colorAttachments[i];
		id rt = a.resolveTexture;
		if (rt == nil || p.color[i] == NULL || ![rt respondsToSelector:@selector(lv_gpuRes)]) {
			continue;
		}
		lvmtl_res *rr = [rt lv_gpuRes];
		if (rr != NULL) {
			g->texture_copy(rr, (unsigned)a.resolveLevel, (unsigned)(a.resolveSlice + a.resolveDepthPlane), p.color[i],
			    p.level[i], p.slice[i]);
			if ([rt isKindOfClass:[LVTexture class]]) {
				[(LVTexture *)rt lv_gpuWillWrite];
			}
		}
	}
	return all;
}

/*
 * What the GPU drew, without the UI (boot-arg lv_metal_thumb, default 3: the first N commits): each IOSurface colour
 * attachment read back as a 32x16 ASCII picture of its brightness (" .:-=+*#%@"), plus how many sampled pixels are
 * not zero. (The poster's picture is otherwise seen only after PosterBoard composes it.)
 */
static void
lv_thumb(id enc, unsigned commit)
{
	static int want = -1;
	if (want < 0) {
		want = lv_bootarg("lv_metal_thumb", 3);
	}
	if ((int)commit > want) {
		return;
	}
	/* render passes: their colour attachments; kernels: every texture bound (MPS writes its result as an image) */
	NSMutableArray *ts = [NSMutableArray array];
	if ([enc isKindOfClass:[LVRenderEncoder class]]) {
		for (NSUInteger i = 0; i < LVMTL_MAX_COLOR; i++) {
			id t = ((LVRenderEncoder *)enc).pass.colorAttachments[i].texture;
			if (t != nil) {
				[ts addObject:t];
			}
			id rt = ((LVRenderEncoder *)enc).pass.colorAttachments[i].resolveTexture;
			if (rt != nil) {
				[ts addObject:rt];
			}
		}
	} else if ([enc isKindOfClass:[LVComputeEncoder class]]) {
		LVComputeEncoder *ce = enc;
		for (NSUInteger i = 0; i < 31; i++) {
			id t = ce->_tex[i];
			if (t != nil && ![ts containsObject:t]) {
				[ts addObject:t];
			}
			/* the kernel's buffers: did it write anything (first words, as the CPU sees them)? */
			id b = ce->_buf[i];
			if ([b isKindOfClass:[LVBuffer class]] && [(LVBuffer *)b lv_back] != NULL) {
				const uint32_t *w = (const uint32_t *)((const uint8_t *)((LVBuffer *)b)->_mem + ce->_off[i]);
				fprintf(stderr, "LVMetal: thumb commit %u kernel %s buf %lu (%lu bytes, off %lu): %08x %08x %08x %08x %08x %08x %08x %08x\n",
				    commit, ce->_pipe != nil ? ce->_pipe->_name.UTF8String : "-", (unsigned long)i,
				    (unsigned long)[(LVBuffer *)b length], (unsigned long)ce->_off[i], w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
			}
		}
	}
	for (NSUInteger i = 0; i < ts.count; i++) {
		id t = ts[i];
		BOOL lt = [t isKindOfClass:[LVTexture class]];
		fprintf(stderr, "LVMetal: thumb? commit %u %s tex %lu: %s %p %lux%lu fmt %lu usage %lu iosurface %p\n", commit,
		    object_getClassName(enc), (unsigned long)i, object_getClassName(t), (__bridge void *)t, (unsigned long)[(id<MTLTexture>)t width],
		    (unsigned long)[(id<MTLTexture>)t height], (unsigned long)[(id<MTLTexture>)t pixelFormat],
		    (unsigned long)[(id<MTLTexture>)t usage], lt ? (void *)((LVTexture *)t)->_iosurface : NULL);
		/* read back from the GPU's copy (a CPU look at the IOSurface may see stale caches) */
		const struct lvmtl_api *g = lv_gpu();
		if (!lt || g == NULL || g->texture_download == NULL || [(LVTexture *)t lv_gpuRes] == NULL) {
			continue;
		}
		LVTexture *tx = t;
		NSUInteger bpp = lv_bpp(tx.pixelFormat), w = tx.width, h = tx.height, rb = w * bpp;
		uint8_t *base = malloc(rb * h);
		if (base == NULL) {
			continue;
		}
		g->texture_download(tx->_gpu, 0, 0, 0, 0, (unsigned)w, (unsigned)h, base, rb);
		static const char shade[] = " .:-=+*#%@";
		unsigned nonzero = 0;
		char pic[16][33];
		for (int y = 0; y < 16; y++) {
			for (int x = 0; x < 32; x++) {
				const uint8_t *px = base + (y * h / 16 + h / 32) * rb + (x * w / 32 + w / 64) * bpp;
				unsigned v = bpp >= 3 ? (px[0] + px[1] + px[2]) / 3 : px[bpp - 1];
				nonzero += v != 0;
				pic[y][x] = shade[v * 9 / 255];
			}
			pic[y][32] = 0;
		}
		free(base);
		fprintf(stderr, "LVMetal: thumb commit %u %s %p tex %lu: %lux%lu fmt %lu, %u of 512 samples not 0\n", commit,
		    object_getClassName(enc), (__bridge void *)enc, (unsigned long)i, (unsigned long)w, (unsigned long)h, (unsigned long)tx.pixelFormat, nonzero);
		for (int y = 0; y < 16; y++) {
			fprintf(stderr, "LVMetal: thumb |%s|\n", pic[y]);
		}
	}
}

/*
 * A commit goes to the GPU at once, but for two cases. A buffer that has its place already (-enqueue: engines that encode with
 * several threads) waits for those in front of it in its queue, and one that waits for an event nobody has promised yet (neither set, nor
 * to be signaled by work that is committed) for that: half a second at most, the event may be another process' or another device's.
 */
- (void)lv_committed
{
	_done = dispatch_group_create();
	_sent = dispatch_group_create();
	dispatch_group_enter(_done);
	dispatch_group_enter(_sent);
	_status = MTLCommandBufferStatusCommitted;
}
- (void)commit
{
	LVCommandQueue *const q = (LVCommandQueue *)_commandQueue;
	const bool piped = lv_piped();
	_begun = lv_now();
	if (piped) {
		if (!_asked) {
			(void)[self lv_promiseFrame];
		}
		[self lv_holdReads];
	}
	os_unfair_lock_lock(&lv_order_lock);
	if (_place == nil && q->_order.count == 0 && !q->_going && (_waits == nil || [self lv_free])) {
		if (piped) {
			[self lv_committed];
			[lv_pipe addObject:self];
		}
		os_unfair_lock_unlock(&lv_order_lock);
		if (!piped) {
			[self lv_commit];
			return;
		}
		dispatch_semaphore_signal(lv_pipe_some);
		for (NSArray *s in _signals) {  /* (whatever is committed from now on comes after it) */
			[(LVSharedEvent *)s[0] lv_promise:[s[1] unsignedLongLongValue]];
		}
		return;
	}
	if (_place == nil) {
		[self lv_place];
	}
	_place->_ready = self;
	[self lv_committed];
	const BOOL waits = _waits != nil && ![self lv_free];
	os_unfair_lock_unlock(&lv_order_lock);
	if (waits) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
			os_unfair_lock_lock(&lv_order_lock);
			const BOOL held = self->_place != nil && ![self lv_free];
			self->_late = YES;
			os_unfair_lock_unlock(&lv_order_lock);
			if (held) {
				static int told;
				if (told++ < 8) {
					fprintf(stderr, "LVMetal: a commit waited 0.5 s for an event nobody signals: it goes on\n");
				}
				for (NSArray *w in self->_waits) {      /* (nor for the next ones so long) */
					[(LVSharedEvent *)w[0] lv_promise:UINT64_MAX];
				}
			}
			[q lv_go];
		});
	}
	[q lv_go];
}

/* the work at commit: on the GPU (stage 3) or on the CPU (clears only); then the handlers and the drawables */
- (void)lv_commit
{
	static unsigned told;
	NSUInteger draws = 0, gpuDraws = 0;
	const struct lvmtl_api *g = lv_gpu();
	CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	BOOL whole = YES;
	NSUInteger kernels = 0;
	NSMutableArray<LVBuffer *> *surfaceBuffers = nil;
	NSMutableArray *const staged = [NSMutableArray array];
	NSMutableArray *const own = [NSMutableArray array];
	lv_staged_written = (__bridge void *)staged;
	lv_own_written = (__bridge void *)own;
	lv_still_written = NO;
	lv_frame_log(_passes, _drawables);
	NSArray<LVBuffer *> *const users = g != NULL && lv_nusers != 0 ? lv_users_of(_passes) : nil;
	if (users.count != 0) {
		void *const mine = lv_staged_written, *const own_mine = lv_own_written;
		for (LVBuffer *b in users) {
			if (b->_behind) {
				lv_finish_all();        /* (what the GPU wrote there is back first) */
			}
			[b lv_userIn];
		}
		lv_staged_written = mine;
		lv_own_written = own_mine;
	}
	const bool memo = g != NULL && lv_frame_begin(g, _passes);
again:
	for (id enc in _passes) {
		if ([enc isKindOfClass:[LVComputeEncoder class]]) {
			LVComputeEncoder *ce = enc;
			kernels += ce.dispatches;
			for (LVTexture *t in ce->_wrote) {
				[t lv_gpuWillWrite];
			}
			/*
			 * Buffers on IOSurfaces (newBufferWithIOSurface:; the stabiliser's kernel that repeats a picture's last
			 * rows into its padding): the GPU has a copy. It is filled from the surface before the encoder's
			 * kernels - after what this command buffer drew so far has reached the surfaces - and goes back after
			 * the command buffer's work.
			 */
			NSMutableArray<LVBuffer *> *mine = nil;
			for (id o in ce->_keep) {
				if ([o isKindOfClass:[LVBuffer class]] && ((LVBuffer *)o)->_surface != NULL && ![mine containsObject:o]) {
					mine = mine ?: [NSMutableArray array];
					[mine addObject:o];
				}
			}
			if (mine != nil && g != NULL) {
				void *const mine_staged = lv_staged_written;
				lv_finish_all();                /* (earlier commits' pictures are back on their surfaces first) */
				lv_staged_written = mine_staged;
				g->flush(1);
				[LVTexture lv_stagedBack:staged];
				for (LVBuffer *b in surfaceBuffers) {
					[b lv_surfaceOut];
				}
				surfaceBuffers = surfaceBuffers ?: [NSMutableArray array];
				for (LVBuffer *b in mine) {
					[b lv_surfaceIn];
					if (![surfaceBuffers containsObject:b]) {
						[surfaceBuffers addObject:b];
					}
				}
			}
			/*
			 * Kernels run on the GPU (default since 2026-12-10: without them VideoToolbox's scaling of the app
			 * snapshots writes nothing and the switcher's cards are black). Boot-arg lv_metal_compute=0: none, as
			 * when they still faulted (runs prdl-prdo); lv_metal_compute=N: the first N dispatches of the process
			 * only (1 for a single look at a fault).
			 */
			static int compute = -2;
			if (compute == -2) {
				compute = lv_bootarg("lv_metal_compute", -1);
			}
			if (g != NULL && g->dispatch != NULL && compute != 0) {
				static int ran;
				for (NSData *r in ce->_records) {
					if (compute < 0 || ran++ < compute) {
						if (lv_prof() != 0) {
							const struct lvmtl_dispatch *pd = r.bytes;
							g->flush(1);
							const CFAbsoluteTime p0 = CFAbsoluteTimeGetCurrent();
							g->dispatch(pd);
							g->flush(1);
							lv_prof_add([NSString stringWithFormat:@"%ux%u by %ux%u", pd->grid[0] * pd->block[0],
							    pd->grid[1] * pd->block[1], pd->block[0], pd->block[1]], pd->cs.shader, CFAbsoluteTimeGetCurrent() - p0);
							continue;
						}
						g->dispatch(r.bytes);
						/* a network (0.1 s a kernel) in one submission passed the GPU watchdog's 2 s; the display's
						 * work gets in between too. lv_metal_split=N: so many kernels a submission, 0 all */
						static int split = -1;
						static _Atomic unsigned since;
						if (split < 0) {
							split = lv_bootarg("lv_metal_split", 8);
						}
						if (split > 0 && ++since % (unsigned)split == 0) {
							g->flush(0);
						}
					}
				}
				lv_diag_check(ce, g);
			}
			continue;
		}
		if ([enc isKindOfClass:[LVBlitEncoder class]]) {
			if (g != NULL) {
				for (void (^op)(const struct lvmtl_api *) in ((LVBlitEncoder *)enc)->_ops) {
					op(g);
				}
			}
			continue;
		}
		LVRenderEncoder *e = enc;
		draws += e.draws;
		gpuDraws += e.gpuDraws;
		if (g != NULL) {
			if (lv_prof() != 0 || lv_frame_timed) {
				g->flush(1);
				const CFAbsoluteTime p0 = CFAbsoluteTimeGetCurrent();
				whole &= [self lv_runPass:e gpu:g];
				g->flush(1);
				if (lv_frame_timed) {
					lv_frame_took((unsigned)[_passes indexOfObjectIdenticalTo:e], CFAbsoluteTimeGetCurrent() - p0,
					    e.pass.colorAttachments[0].texture);
					continue;
				}
				id<MTLTexture> pt = e.pass.colorAttachments[0].texture;
				lv_prof_add([NSString stringWithFormat:@"%@ %lux%lu fmt %lu, %lu draws", e->_pipe != nil ? e->_pipe->_names : @"(clear)",
				    (unsigned long)pt.width, (unsigned long)pt.height, (unsigned long)pt.pixelFormat, (unsigned long)e.draws], NULL,
				    CFAbsoluteTimeGetCurrent() - p0);
				continue;
			}
			whole &= [self lv_runPass:e gpu:g];
			lv_diag_check(e, g);
			continue;
		}
		for (NSUInteger i = 0; i < 8; i++) {
			MTLRenderPassColorAttachmentDescriptor *a = e.pass.colorAttachments[i];
			if (a.texture != nil && a.loadAction == MTLLoadActionClear && [(id)a.texture isKindOfClass:[LVTexture class]]) {
				[(LVTexture *)a.texture lv_clear:a.clearColor];
			}
		}
	}
	if (g != NULL && lv_hide_check(g, _passes)) {
		goto again;
	}
	if (memo) {
		lv_memo_end();
	}
	for (LVBuffer *b in users) {
		if (g->buffer_news(b->_gpu) && ![surfaceBuffers containsObject:b]) {
			surfaceBuffers = surfaceBuffers ?: [NSMutableArray array];
			[surfaceBuffers addObject:b];
			b->_behind = true;
		}
	}
	lv_own_written = NULL;
	uint32_t shown = 0;
	bool owes = false;
	if (g != NULL) {
		[LVTexture lv_ownOut:own];
		if (lv_piped()) {
			const bool before = lv_owed.count != 0, part = _promise != 0 && _passes.count % LV_FRAME_PART == 0;
			if (part && !before) {
				lv_owed_until = lv_now() + 0.006;
			}
			owes = part || (before && _promise == 0 && lv_now() < lv_owed_until);
		}
		if (!owes) {
			shown = lv_canvas_show(g, _shownOn != NULL ? _shownOn : lv_owed.lastObject != nil ? lv_owed.lastObject->_shownOn : NULL);
		}
	}
	static int async = -1, still = -1;
	if (async < 0) {
		still = (int)lv_bootarg("lv_metal_still", 1);   /* (0: stills are not waited for either) */
		async = (int)lv_bootarg("lv_metal_async", 1);
	}
	const CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
	if ((lv_memo_mode() & 8) != 0) {
		_from = t0;
		_till = t1;
	}
	lv_stat_add(0, t1 - t0);
	if (g != NULL && async && g->flush_fence != NULL && g->wait != NULL && lv_prof() == 0) {
		_fence = g->flush_fence();
		/* Others may read a surface as soon as this returns: the display, the scaler, the client of a snapshot. The kernel has
		 * them wait for the work it knows of, and the driver keeps small submissions back. */
		if ((lv_surface_written || surfaceBuffers != nil || _promise != 0 || _reads != nil) && g->submit != NULL) {
			g->submit(_fence);
		}
		[self lv_isWithGPU:shown owes:owes];
		/*
		 * So a drawable is shown now, as Metal does it (when the work is scheduled), not when the GPU has drawn it: the frame
		 * reaches the display's server up to a refresh earlier. (Often in a command buffer of its own, after the one that drew
		 * it.) Not when the CPU has a part in the picture after the GPU, here or in a command buffer before this one, nor past a
		 * drawable that still waits. lv_metal_early=0: after the GPU.
		 */
		static int early = -1, sched = -1;
		if (early < 0) {
			sched = (int)lv_bootarg("lv_metal_sched", 1);
			early = (int)lv_bootarg("lv_metal_early", 1);
		}
		const BOOL alone = whole && surfaceBuffers == nil && staged.count == 0 && g->submit != NULL && lv_late == 0;
		if (early != 0 && _drawables.count != 0 && alone) {
			g->submit(_fence);
			[self lv_show];
			[_drawables removeAllObjects];
			[_when removeAllObjects];
		}
		/*
		 * The scheduled handlers too, as Metal does it: programs show a drawable in one, or give free there what later work writes
		 * again (the GPU does all work in the order of the commits). lv_metal_sched=0: after the GPU.
		 */
		if (sched != 0 && _scheduled.count != 0 && alone) {
			g->submit(_fence);
			NSArray *const list = _scheduled;
			_scheduled = nil;
			_status = MTLCommandBufferStatusScheduled;
			dispatch_group_t running = _told = dispatch_group_create();
			dispatch_group_enter(running);
			dispatch_async(lv_sent_queue(), ^{
				lv_call_handlers(list, self);
				dispatch_group_leave(running);
			});
		}
		lv_surface_written = NO;
		_staged = staged;
		_surfaceBuffers = surfaceBuffers;
		if (still && lv_still_written) {
			/* the picture only: the handlers stay with the queue, in their order (the caller may hold a lock they take) */
			g->flush(1);
			[LVTexture lv_stagedBack:staged];
			for (LVBuffer *b in surfaceBuffers) {
				[b lv_surfaceOut];
			}
			_staged = _surfaceBuffers = nil;
		}
		lv_staged_written = NULL;
		extern volatile unsigned lv_commits;
		lv_commits++;
		if (_told == nil) {
			_status = MTLCommandBufferStatusCommitted;
		}
		dispatch_queue_t q = lv_done_queue();
		if (_done == nil) {
			_done = dispatch_group_create();
			dispatch_group_enter(_done);
		}
		_gone = lv_now();
		for (NSArray *s in _signals) {
			[(LVSharedEvent *)s[0] lv_promise:[s[1] unsignedLongLongValue]];
		}
		os_unfair_lock_lock(&lv_pend_lock);
		if (lv_pending == nil) {
			lv_pending = [NSMutableArray array];
		}
		[lv_pending addObject:self];
		_pending = YES;
		_behind = _drawables.count != 0 || _staged.count != 0 || _surfaceBuffers != nil || _scheduled.count != 0;
		lv_late += _behind;
		os_unfair_lock_unlock(&lv_pend_lock);
		dispatch_async(q, ^{
			lv_finish_upto(self);
		});
		return;
	}
	if (g != NULL) {
		g->flush(1);
		[self lv_isWithGPU:shown owes:owes];
		const CFAbsoluteTime t2 = CFAbsoluteTimeGetCurrent();
		[LVTexture lv_stagedBack:staged];
		for (LVBuffer *b in surfaceBuffers) {
			[b lv_surfaceOut];
		}
		lv_stat_add(1, t2 - t1);
		lv_stat_add(2, CFAbsoluteTimeGetCurrent() - t2);
	}
	lv_staged_written = NULL;
	extern volatile unsigned lv_commits;
	lv_commits++;
	told++;
	if (g != NULL) {
		for (id e in _passes) {
			lv_thumb(e, told);
		}
	}
	if (told <= 8 || (g != NULL && told % 600 == 0)) {
		fprintf(stderr, "LVMetal: commit %u: %lu encoders, %lu dispatches, %lu draws (%lu on the GPU%s), %lu drawables, %.1f ms\n", told,
		    (unsigned long)_passes.count, (unsigned long)kernels, (unsigned long)draws, (unsigned long)gpuDraws, whole ? "" : ", some targets CPU",
		    (unsigned long)_drawables.count, (CFAbsoluteTimeGetCurrent() - t0) * 1e3);
	}
	_gone = _ended = lv_now();
	_status = MTLCommandBufferStatusCompleted;
	lv_call_handlers(_scheduled, self);
	[self lv_show];
	lv_call_handlers(_completed, self);
	if (_done != nil) {
		dispatch_group_leave(_done);
	}
}
@end

/* ---- MTLHeap ---- */
NSUInteger
lv_texture_bytes(MTLTextureDescriptor *d)
{
	NSUInteger bpp = lv_bpp(d.pixelFormat);
	NSUInteger n = (d.width ? d.width : 1) * (d.height ? d.height : 1) * (d.depth ? d.depth : 1) *
	    (d.arrayLength ? d.arrayLength : 1) * (bpp ? bpp : 8);
	if (d.textureType == MTLTextureTypeCube || d.textureType == MTLTextureTypeCubeArray) {
		n *= 6;
	}
	if (d.mipmapLevelCount > 1) {
		n += n / 3;
	}
	return (n + 0xffff) & ~(NSUInteger)0xffff;
}

/* boot-arg lv_heaplog=N: the first N heaps and textures made in heaps or on buffers (which ones share memory) */
static bool
lv_heaplog(void)
{
	static int left = -1;
	if (left < 0) {
		left = lv_bootarg("lv_heaplog", 0);
	}
	return left > 0 && left-- > 0;
}

@implementation LVHeap
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLHeapDescriptor *)d
{
	if ((self = [super initWithDevice:device])) {
		_size = d.size;
		_options = d.resourceOptions;
		_type = d.type;
		if (lv_heaplog()) {
			fprintf(stderr, "LVMetal: heap %p: type %lu, %lu bytes, options %#lx\n", (__bridge void *)self, (unsigned long)_type,
			    (unsigned long)_size, (unsigned long)_options);
		}
	}
	return self;
}
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)(_options & MTLResourceCPUCacheModeMask); }
- (MTLHazardTrackingMode)hazardTrackingMode
{
	return (MTLHazardTrackingMode)((_options & MTLResourceHazardTrackingModeMask) >> MTLResourceHazardTrackingModeShift);
}
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLHeapType)type { return _type; }
- (NSUInteger)size { return _size; }
- (NSUInteger)usedSize { return _used; }
- (NSUInteger)currentAllocatedSize { return _size; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)a { (void)a; return _used < _size ? _size - _used : 0; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)s { (void)s; return MTLPurgeableStateNonVolatile; }
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	_used += (length + 0xffff) & ~(NSUInteger)0xffff;
	return [self.device newBufferWithLength:length options:options];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)o
{
	(void)o;
	return [self newBufferWithLength:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
{
	_used += lv_texture_bytes(d);
	return [self.device newTextureWithDescriptor:d];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)o
{
	id<MTLTexture> t = [self newTextureWithDescriptor:d];
	if (lv_heaplog()) {
		fprintf(stderr, "LVMetal: heap %p: texture %p at %#lx: %lux%lu fmt %lu usage %lu levels %lu\n", (__bridge void *)self,
		    (__bridge void *)t, (unsigned long)o, (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.pixelFormat,
		    (unsigned long)d.usage, (unsigned long)d.mipmapLevelCount);
	}
	return t;
}
@end

/* ---- MTLCommandQueue ---- */
@implementation LVPlace
@end

@implementation LVCommandQueue
/* those at the front that are committed and need not wait go to the GPU, one after the other, by one thread */
- (void)lv_go
{
	const bool piped = lv_piped();
	for (;;) {
		LVCommandBuffer *first = nil;
		__attribute__((objc_precise_lifetime)) LVCommandBuffer *there = nil;       /* (not let go under the lock: see its dealloc) */
		os_unfair_lock_lock(&lv_order_lock);
		if (!_going) {
			while (_order.count != 0 && _order[0]->_ready == nil && (there = _order[0]->_cb) == nil) {
				[_order removeObjectAtIndex:0];
			}
			LVPlace *const p = _order.firstObject;
			if (p != nil && p->_ready != nil && [p->_ready lv_free]) {
				first = p->_ready;
				p->_ready = nil;
				first->_place = nil;
				[_order removeObjectAtIndex:0];
				if (piped) {
					[lv_pipe addObject:first];
				} else {
					_going = YES;
				}
			}
			if (_order.count != 0) {
				lv_held = lv_held ?: [NSHashTable weakObjectsHashTable];
				[lv_held addObject:self];
			} else if (lv_held != nil) {
				[lv_held removeObject:self];
			}
		}
		os_unfair_lock_unlock(&lv_order_lock);
		if (first == nil) {
			return;
		}
		if (piped) {
			dispatch_semaphore_signal(lv_pipe_some);
			continue;
		}
		[first lv_commit];
		os_unfair_lock_lock(&lv_order_lock);
		_going = NO;
		os_unfair_lock_unlock(&lv_order_lock);
		dispatch_group_leave(first->_sent);
	}
}
- (id<MTLCommandBuffer>)commandBuffer { return [[LVCommandBuffer alloc] initWithQueue:self]; }
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)d { (void)d; return [self commandBuffer]; }
- (void)insertDebugCaptureBoundary { }
/* queue priorities (SPI; the capture pipeline's CMMTLCommandQueue forwards them): one GPU queue here, kept only */
- (void)setGPUPriority:(NSUInteger)p { _gpuPriority = p; }
- (NSUInteger)getGPUPriority { return _gpuPriority; }
- (void)setBackgroundGPUPriority:(NSUInteger)p { _bgPriority = p; }
- (NSUInteger)getBackgroundGPUPriority { return _bgPriority; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)p offset:(uint16_t)o { (void)o; _bgPriority = p; return YES; }
- (void)setCompletionQueue:(dispatch_queue_t)q { (void)q; }
- (void)setSubmissionQueue:(dispatch_queue_t)q { (void)q; }
@end
