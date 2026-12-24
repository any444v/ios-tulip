/* tulip GPU stage, step 6: what games and WebGL ask of Metal, each against what it must give; the shaders are compiled here.
 * usage: lvgame [text]     only the tests whose name has the text ("dump DIR [FILE.metal]": each function's bitcode as a file, for the PC)
 * To get a Metal device the program must have a name of boot-arg lv_metal_procs (any with *).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/runtime.h>
#include <math.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stdatomic.h>

static id<MTLDevice> dev;
static id<MTLCommandQueue> q;
static id<MTLLibrary> lib;
static const char *only;
static int bad;

static NSString *const source = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; };\n"
"struct P { float4 p [[position]]; float size [[point_size]]; };\n"
"vertex V full(uint i [[vertex_id]]) { float2 a = float2(i & 1, i >> 1); return { float4(a * 4 - 1, 0, 1), float2(a.x * 2, 1 - a.y * 2) }; }\n"
"vertex P dot(uint i [[vertex_id]]) { return { float4(0, 0, 0, 1), 64 }; }\n"
"fragment float4 at(float2 c [[point_coord]]) { return float4(c, 0, 1); }\n"
"fragment float4 one(constant float4 &c [[buffer(0)]]) { return c; }\n"
"fragment float4 pick(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, v.uv); }\n"
"fragment float4 mixed(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, v.uv) * 0.5 + 0.25; }\n"
"fragment float4 deep(V v [[stage_in]], depth2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return float4(t.sample(s, v.uv)); }\n"
"struct M { float4 c[[color(0)]], d[[color(1)]], e[[color(2)]], f[[color(3)]], g[[color(4)]], h[[color(5)]], i[[color(6)]], j[[color(7)]]; };\n"
"fragment M eight() { M m; m.c = float4(1, 0, 0, 1) / 8; m.d = float4(2, 0, 0, 1) / 8; m.e = float4(3, 0, 0, 1) / 8; m.f = float4(4, 0, 0, 1) / 8;"
" m.g = float4(5, 0, 0, 1) / 8; m.h = float4(6, 0, 0, 1) / 8; m.i = float4(7, 0, 0, 1) / 8; m.j = float4(8, 0, 0, 1) / 8; return m; }\n"
"fragment float4 fixed8(V v [[stage_in]], array<texture2d<float>, 8> t [[texture(0)]], array<sampler, 8> s [[sampler(0)]]) {"
" return t[1].sample(s[1], v.uv) + t[6].sample(s[6], v.uv); }\n"
"fragment float4 loop8(V v [[stage_in]], array<texture2d<float>, 8> t [[texture(0)]], array<sampler, 8> s [[sampler(0)]]) {"
" float4 c = 0; for (int i = 0; i < 8; i++) c += t[i].sample(s[i], v.uv); return c; }\n"
"fragment float4 any8(V v [[stage_in]], array<texture2d<float>, 8> t [[texture(0)]], array<sampler, 8> s [[sampler(0)]], constant int &n [[buffer(0)]]) {"
" return t[n].sample(s[n], v.uv); }\n"
"float4 help(thread const array<texture2d<float>, 4> &t, thread const array<sampler, 4> &s, float2 uv) {"
" float4 c = 0; for (int i = 0; i < 4; i++) c += t[i].sample(s[i], uv) * float(i + 1); return c; }\n"
"fragment float4 passed(V v [[stage_in]], array<texture2d<float>, 4> t [[texture(0)]], array<sampler, 4> s [[sampler(0)]]) { return help(t, s, v.uv); }\n"
"struct In { float4x4 m; float3 light; float bias[3]; packed_float3 p; int n; };\n"
"kernel void work(device float4 *out [[buffer(0)]], constant In &in [[buffer(3)]], texture2d<float, access::sample> t [[texture(1)]],"
" texture2d<float, access::write> w [[texture(2)]], sampler s [[sampler(0)]], threadgroup float *g [[threadgroup(0)]], uint i [[thread_position_in_grid]]) {"
" g[i & 1] = in.bias[1]; out[i] = in.m * float4(in.light, 1) + t.sample(s, float2(0), level(0)) + g[i & 1] + float4(float3(in.p), in.n); w.write(out[i], uint2(0)); }\n";

static bool
wanted(const char *name)
{
	return only == NULL || strstr(name, only) != NULL;
}

static void
result(const char *name, unsigned wrong, unsigned of, NSString *first)
{
	printf("%s %-44s %u of %u wrong%s%s\n", wrong ? "BAD " : "ok  ", name, wrong, of, wrong ? ": " : "", wrong ? first.UTF8String : "");
	bad += wrong != 0;
}

static id<MTLTexture>
tex(MTLPixelFormat f, NSUInteger w, NSUInteger h, NSUInteger usage)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	d.pixelFormat = f;
	d.width = w;
	d.height = h;
	d.usage = usage;
	d.storageMode = f >= MTLPixelFormatDepth16Unorm ? MTLStorageModePrivate : MTLStorageModeShared;
	return [dev newTextureWithDescriptor:d];
}

static id<MTLRenderPipelineState>
pipeline(NSString *v, NSString *f, MTLPixelFormat color, unsigned n)
{
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [lib newFunctionWithName:v];
	d.fragmentFunction = [lib newFunctionWithName:f];
	for (unsigned i = 0; i < n; i++) {
		d.colorAttachments[i].pixelFormat = color;
	}
	NSError *e = nil;
	id p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
	if (p == nil) {
		printf("     %s: no pipeline: %s\n", f.UTF8String, e.localizedDescription.UTF8String);
	}
	return p;
}

static MTLRenderPassDescriptor *
pass(id<MTLTexture> t, MTLClearColor c)
{
	MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new];
	p.colorAttachments[0].texture = t;
	p.colorAttachments[0].loadAction = MTLLoadActionClear;
	p.colorAttachments[0].storeAction = MTLStoreActionStore;
	p.colorAttachments[0].clearColor = c;
	return p;
}

static NSData *
bytes(id<MTLTexture> t, NSUInteger bpp)
{
	const NSUInteger row = (t.width * bpp + 255) & ~255ul;
	id<MTLBuffer> b = [dev newBufferWithLength:row * t.height options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	[e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
	    toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * t.height];
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	static NSMutableData *kept;     /* (until the next: its .bytes are used after the last use of the object) */
	NSMutableData *out = kept = [NSMutableData data];
	for (NSUInteger y = 0; y < t.height; y++) {
		[out appendBytes:(const uint8_t *)b.contents + y * row length:t.width * bpp];
	}
	return out;
}

/* a function drawn over all of a 32x32 target with eight 4x4 textures (the n-th: red n * 8 + 8, green 200, blue 0, opaque) */
static uint32_t
drawn(NSString *f, const void *arg, size_t size, NSArray *textures, id<MTLSamplerState> smp)
{
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 32, 32, 7);
	id<MTLRenderPipelineState> p = pipeline(@"full", f, t.pixelFormat, 1);
	if (p == nil) {
		return 0;
	}
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 0, 1, 1 })];
	[e setRenderPipelineState:p];
	if (size != 0) {
		[e setFragmentBytes:arg length:size atIndex:0];
	}
	for (NSUInteger i = 0; i < textures.count; i++) {
		[e setFragmentTexture:textures[i] atIndex:i];
		[e setFragmentSamplerState:smp atIndex:i];
	}
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	const uint32_t *px = bytes(t, 4).bytes;
	return px[16 * 32 + 16];
}

static void
arrays(void)
{
	NSMutableArray *t = [NSMutableArray array];
	for (unsigned i = 0; i < 8; i++) {
		uint32_t px[16];
		for (unsigned k = 0; k < 16; k++) {
			px[k] = 0xff00c800u | (i * 8 + 8);
		}
		[t addObject:tex(MTLPixelFormatRGBA8Unorm, 4, 4, 1)];
		[t[i] replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:px bytesPerRow:16];
	}
	id<MTLSamplerState> s = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
	static const struct { const char *name; NSString *f; int arg; uint32_t red; } k[] = {
		{ "texture array, fixed numbers", @"fixed8", 0, 16 + 56 }, { "texture array in a loop", @"loop8", 0, 8 * 36 > 255 ? 255 : 8 * 36 },
		{ "texture array, a number from a buffer: 0", @"any8", 0, 8 }, { "texture array, a number from a buffer: 5", @"any8", 5, 48 },
		{ "texture array given to a function", @"passed", 0, 8 * 1 + 16 * 2 + 24 * 3 + 32 * 4 },
	};
	for (unsigned i = 0; i < sizeof(k) / sizeof(k[0]); i++) {
		if (wanted(k[i].name)) {
			const uint32_t got = drawn(k[i].f, &k[i].arg, sizeof(int), t, s);
			result(k[i].name, abs((int)(got & 255) - (int)k[i].red) > 1, 1, [NSString stringWithFormat:@"%08x, red is to be %u", got, k[i].red]);
		}
	}
}

static void
targets(void)
{
	if (!wanted("eight targets")) {
		return;
	}
	id<MTLRenderPipelineState> p = pipeline(@"full", @"eight", MTLPixelFormatRGBA8Unorm, 8);
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor new];
	NSMutableArray *t = [NSMutableArray array];
	for (unsigned i = 0; i < 8; i++) {
		[t addObject:tex(MTLPixelFormatRGBA8Unorm, 32, 32, 7)];
		d.colorAttachments[i].texture = t[i];
		d.colorAttachments[i].loadAction = MTLLoadActionClear;
		d.colorAttachments[i].storeAction = MTLStoreActionStore;
	}
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:d];
	[e setRenderPipelineState:p];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	unsigned wrong = 0;
	NSString *first = nil;
	for (int i = 0; i < 8; i++) {
		const uint8_t *px = bytes(t[i], 4).bytes;
		if (abs(px[16 * 32 * 4 + 64] - (i + 1) * 255 / 8) > 1 && wrong++ == 0) {
			first = [NSString stringWithFormat:@"the %d. has red %u", i, px[16 * 32 * 4 + 64]];
		}
	}
	result("eight targets", wrong, 8, first);
}

/* a small format cleared, and drawn over, with red 1, green 1/3, blue 2/3, alpha 1 */
static void
small(const char *name, MTLPixelFormat f, uint16_t want)
{
	if (!wanted(name)) {
		return;
	}
	unsigned wrong = 0;
	NSString *first = nil;
	for (int how = 0; how < 2; how++) {
		id<MTLTexture> t = tex(f, 16, 16, 7);
		id<MTLRenderPipelineState> p = pipeline(@"full", @"one", f, 1);
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, how ? (MTLClearColor){ 0, 0, 0, 0 } : (MTLClearColor){ 1, 1. / 3, 2. / 3, 1 })];
		if (how) {
			const float c[4] = { 1, 1.f / 3, 2.f / 3, 1 };
			[e setRenderPipelineState:p];
			[e setFragmentBytes:c length:sizeof(c) atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		[cb commit];
		NSData *d = bytes(t, 2);
		const uint16_t *px = d.bytes;
		if (px[100] != want && wrong++ == 0) {
			first = [NSString stringWithFormat:@"%s: %04x, not %04x", how ? "drawn" : "cleared", px[100], want];
		}
		const uint32_t s = drawn(@"pick", NULL, 0, @[ t ], [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]]);
		if ((abs((int)(s & 255) - 255) > 9 || abs((int)(s >> 8 & 255) - 85) > 9 || abs((int)(s >> 16 & 255) - 170) > 9) && wrong++ == 0) {
			first = [NSString stringWithFormat:@"sampled: %08x, not ffaa55ff", s];
		}
	}
	result(name, wrong, 4, first);
}

static void
points(void)
{
	if (!wanted("point_coord")) {
		return;
	}
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 64, 64, 7);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 0, 1, 1 })];
	[e setRenderPipelineState:pipeline(@"dot", @"at", t.pixelFormat, 1)];
	[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:1];
	[e endEncoding];
	[cb commit];
	NSData *d = bytes(t, 4);
	const uint8_t *px = d.bytes;
	unsigned wrong = 0;
	NSString *first = nil;
	for (int y = 0; y < 64; y++) {
		for (int x = 0; x < 64; x++) {
			const uint8_t *g = px + (y * 64 + x) * 4;
			if ((abs(g[0] - (int)((x + 0.5) * 255 / 64)) > 2 || abs(g[1] - (int)((y + 0.5) * 255 / 64)) > 2) && wrong++ == 0) {
				first = [NSString stringWithFormat:@"(%d, %d) has %u %u", x, y, g[0], g[1]];
			}
		}
	}
	result("point_coord", wrong, 64 * 64, first);
}

/* a pass cleared green, encoded in three parts: each a stripe of its own; none: only the clear */
static void
parts(const char *name, unsigned n)
{
	if (!wanted(name)) {
		return;
	}
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 64, 64, 7);
	id<MTLRenderPipelineState> p = pipeline(@"full", @"one", t.pixelFormat, 1);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLParallelRenderCommandEncoder> all = [cb parallelRenderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 1, 0, 1 })];
	NSMutableArray *es = [NSMutableArray array];
	for (unsigned i = 0; i < n; i++) {
		[es addObject:[all renderCommandEncoder]];
	}
	for (unsigned i = n; i-- != 0;) {        /* (encoded the other way round) */
		id<MTLRenderCommandEncoder> e = es[i];
		const float c[4] = { 1, 0, (i + 1) / 4.f, 1 };
		[e setRenderPipelineState:p];
		[e setFragmentBytes:c length:sizeof(c) atIndex:0];
		[e setScissorRect:(MTLScissorRect){ 0, i * 16, 64, 24 }];         /* (over the next one's, which comes after it) */
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
	}
	[all endEncoding];
	[cb commit];
	NSData *d = bytes(t, 4);
	const uint32_t *px = d.bytes;
	unsigned wrong = 0;
	NSString *first = nil;
	for (unsigned y = 0; y < 64; y++) {
		const unsigned i = MIN(y / 16, n ? n - 1 : 0);
		const uint32_t want = n != 0 && y < i * 16 + 24 ? 0xff0000ffu | (uint32_t)lroundf((i + 1) / 4.f * 255) << 16 : 0xff00ff00u;
		if (px[y * 64 + 5] != want && wrong++ == 0) {
			first = [NSString stringWithFormat:@"row %u has %08x, not %08x", y, px[y * 64 + 5], want];
		}
	}
	result(name, wrong, 64, first);
}

/* CoreAnimation's way for a compressed picture (an app's launch image): the memory is filled as the device's layout says */
@protocol LVLayouts
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)d isHeapOrBufferBacked:(BOOL)backed;
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)d
                                deallocator:(void (^)(void *pointer, NSUInteger length))deallocator;
- (NSUInteger)size;
- (void)initializeTextureMemory:(void *)memory;
- (void)finalizeTextureMemory:(void *)memory;
- (void)copyFromLinearBytes:(const void *)linear linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)bpr
        linearBytesPerImage:(NSUInteger)bpi toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region;
@end

/* a texture made on memory with `d`: blocks of 16 bytes 4x4 or so (one level, one slice), or RGBA8 for all levels and slices */
static id<MTLTexture>
inmemory(MTLPixelFormat f, MTLTextureType type, unsigned w, unsigned h, unsigned levels, unsigned slices, NSData *d)
{
	MTLTextureDescriptor *td = [MTLTextureDescriptor new];
	td.pixelFormat = f;
	td.textureType = type;
	td.width = w;
	td.height = h;
	td.mipmapLevelCount = levels;
	td.arrayLength = slices;
	td.usage = MTLTextureUsageShaderRead;
	id<LVLayouts> how = (id)dev, layout = [how newTextureLayoutWithDescriptor:td isHeapOrBufferBacked:NO];
	const size_t page = 16384, n = ([layout size] + page - 1) / page * page;
	void *m = NULL;
	if (layout == nil || posix_memalign(&m, page, n) != 0) {
		return nil;
	}
	[layout initializeTextureMemory:m];
	size_t at = 0;
	for (unsigned l = 0; l < levels; l++) {
		const unsigned lw = MAX(w >> l, 1u), lh = MAX(h >> l, 1u);
		for (unsigned s = 0; s < slices; s++) {
			const size_t all = levels * slices == 1 ? d.length : lw * lh * 4;
			const size_t row = f == MTLPixelFormatRGBA8Unorm ? lw * 4 : 0;
			[layout copyFromLinearBytes:d.bytes linearOffset:at linearBytesPerRow:row linearBytesPerImage:0 toTextureMemory:m
			    textureSlice:s textureLevel:l textureRegion:MTLRegionMake2D(0, 0, lw, lh)];
			at += all;
		}
	}
	[layout finalizeTextureMemory:m];
	__block unsigned freed = 0;
	id<MTLTexture> t = [how newTextureWithBytesNoCopy:m length:n descriptor:td deallocator:^(void *p, NSUInteger length) {
		freed += p == m && length == n;
		memset(p, 0x55, length);
		free(p);
	}];
	if (t == nil) {
		return nil;
	}
	/* (the deallocator is called once, at the latest when the texture is gone: ours copies, and is done at once) */
	return freed <= 1 ? t : nil;
}

/* ... with levels and slices: every one read back */
static void
onmemory(const char *name, unsigned w, unsigned h, unsigned levels, unsigned slices)
{
	if (!wanted(name)) {
		return;
	}
	NSMutableData *d = [NSMutableData data];
	for (unsigned l = 0; l < levels; l++) {
		for (unsigned i = 0; i < MAX(w >> l, 1u) * MAX(h >> l, 1u) * slices; i++) {
			const uint32_t v = (uint32_t)(d.length / 4) * 2654435761u;
			[d appendBytes:&v length:4];
		}
	}
	id<MTLTexture> t = inmemory(MTLPixelFormatRGBA8Unorm, slices > 1 ? MTLTextureType2DArray : MTLTextureType2D, w, h, levels, slices, d);
	id<MTLBuffer> b = [dev newBufferWithLength:d.length options:MTLResourceStorageModeShared];
	memset(b.contents, 0, d.length);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	size_t at = 0;
	for (unsigned l = 0; t != nil && l < levels; l++) {
		const unsigned lw = MAX(w >> l, 1u), lh = MAX(h >> l, 1u);
		for (unsigned s = 0; s < slices; s++) {
			[e copyFromTexture:t sourceSlice:s sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(lw, lh, 1)
			    toBuffer:b destinationOffset:at destinationBytesPerRow:lw * 4 destinationBytesPerImage:lw * lh * 4];
			at += lw * lh * 4;
		}
	}
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	unsigned wrong = 0;
	NSString *first = nil;
	const uint32_t *is = b.contents, *want = d.bytes;
	for (unsigned i = 0; i < d.length / 4; i++) {
		if (is[i] != want[i] && wrong++ == 0) {
			first = [NSString stringWithFormat:@"pixel %u: %08x, not %08x%s", i, is[i], want[i], t == nil ? " (no texture)" : ""];
		}
	}
	result(name, wrong, (unsigned)d.length / 4, first);
}

/* blocks of one colour (red 1, blue 1/2) in a compressed format, w x h */
static void
packed(const char *name, MTLPixelFormat f, unsigned bw, unsigned bh, unsigned w, unsigned h, bool pvr)
{
	if (!wanted(name)) {
		return;
	}
	const unsigned least = pvr ? 2 : 1, nx = MAX((w + bw - 1) / bw, least), ny = MAX((h + bh - 1) / bh, least), size = pvr ? 8 : 16;
	static const uint8_t one[16] = { 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0, 0xff, 0x7f, 0xff, 0xff };
	static const uint8_t two[8] = { 0, 0, 0, 0, 0x10, 0xfc, 0x10, 0xfc };      /* (both colours opaque: r 31, g 0, b 16) */
	NSMutableData *d = [NSMutableData data];
	for (unsigned i = 0; i < nx * ny; i++) {
		[d appendBytes:pvr ? two : one length:size];
	}
	unsigned wrong = 0;
	NSString *first = nil;
	for (int how = 0; how < (pvr ? 2 : 3); how++) {
		id<MTLTexture> t = how < 2 ? tex(f, w, h, 1) : inmemory(f, MTLTextureType2D, w, h, 1, 1, d);
		if (how == 0) {
			[t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:d.bytes bytesPerRow:pvr ? 0 : nx * size];
		} else if (how == 1) {
			id<MTLBuffer> b = [dev newBufferWithBytes:d.bytes length:d.length options:MTLResourceStorageModeShared];
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
			[e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pvr ? 0 : nx * size sourceBytesPerImage:pvr ? 0 : d.length sourceSize:MTLSizeMake(w, h, 1)
			    toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
			[e endEncoding];
			[cb commit];
		}
		const uint32_t s = drawn(@"pick", NULL, 0, @[ t ], [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]]);
		if (((s & 0xff00ffff) != 0xff0000ff || abs((int)(s >> 16 & 255) - 128) > 13) && wrong++ == 0) {
			first = [NSString stringWithFormat:@"%s: %08x, not ff8000ff", how == 2 ? "made on memory" : how ? "from a buffer" : "from memory", s];
		}
	}
	result(name, wrong, pvr ? 2 : 3, first);
}

/* a depth texture of 2x2, cleared to 0.2, read with both filters */
static void
depths(const char *name, MTLPixelFormat f)
{
	if (!wanted(name)) {
		return;
	}
	unsigned wrong = 0;
	NSString *first = nil;
	for (int how = 0; how < 4; how++) {
		const NSUInteger w = how & 1 ? 64 : 2;
		id<MTLTexture> t = tex(f, w, w, 5);
		MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor new];
		d.depthAttachment.texture = t;
		d.depthAttachment.loadAction = MTLLoadActionClear;
		d.depthAttachment.storeAction = MTLStoreActionStore;
		d.depthAttachment.clearDepth = 0.2;
		id<MTLCommandBuffer> cb = [q commandBuffer];
		[[cb renderCommandEncoderWithDescriptor:d] endEncoding];
		[cb commit];
		MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
		sd.minFilter = sd.magFilter = how & 2 ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
		const uint32_t s = drawn(@"deep", NULL, 0, @[ t ], [dev newSamplerStateWithDescriptor:sd]);
		if (abs((int)(s & 255) - 51) > 1 && wrong++ == 0) {
			first = [NSString stringWithFormat:@"%lux%lu %s: %u, not 51", (unsigned long)w, (unsigned long)w, how & 2 ? "linear" : "nearest", s & 255];
		}
	}
	result(name, wrong, 4, first);
}

/* a packed texture asked for in every manner: usage, storage, levels, a view of it */
static void
manners(const char *name, MTLPixelFormat f)
{
	if (!wanted(name)) {
		return;
	}
	/* (red, half of green and blue 0: not the error's magenta) */
	static const uint8_t one[16] = { 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f, 0, 0, 0xff, 0xff };
	uint8_t d[16 * 16];
	for (unsigned i = 0; i < 16; i++) {
		memcpy(d + i * 16, one, 16);
	}
	static const uint8_t usage[] = { 0, 1, 3, 5, 17, 21 };
	unsigned wrong = 0, of = 0;
	NSMutableString *which = [NSMutableString string];
	for (unsigned i = 0; i < 6 * 2 * 2 * 3; i++) {
		const unsigned u = usage[i % 6], hidden = i / 6 % 2, levels = i / 12 % 2 ? 5 : 1, view = i / 24;
		MTLTextureDescriptor *td = [MTLTextureDescriptor new];
		td.pixelFormat = f;
		td.width = td.height = 16;
		td.mipmapLevelCount = levels;
		td.usage = u;
		td.storageMode = hidden ? MTLStorageModePrivate : MTLStorageModeShared;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td];
		for (unsigned l = 0; l < levels; l++) {
			const NSUInteger w = MAX(16u >> l, 1u), rows = (w + 3) / 4;
			if (!hidden) {
				[t replaceRegion:MTLRegionMake2D(0, 0, w, w) mipmapLevel:l withBytes:d bytesPerRow:rows * 16];
			} else {
				id<MTLBuffer> b = [dev newBufferWithBytes:d length:sizeof(d) options:MTLResourceStorageModeShared];
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
				[e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:rows * 16 sourceBytesPerImage:rows * rows * 16 sourceSize:MTLSizeMake(w, w, 1)
				    toTexture:t destinationSlice:0 destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
				[e endEncoding];
				[cb commit];
			}
		}
		if (view != 0) {
			t = [t newTextureViewWithPixelFormat:view == 1 ? f : f == 204 ? 186 : f == 186 ? 204 : f textureType:MTLTextureType2D levels:NSMakeRange(0, levels)
			    slices:NSMakeRange(0, 1)];
		}
		const uint32_t s = drawn(@"pick", NULL, 0, @[ t ], [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]]);
		of++;
		const bool srgb = f < 204 ? view != 2 : f == 204 && view == 2;       /* (its 1.0 is 0xfd or 0xfe; 0x7f is 0.21) */
		if ((s & 0xfcff00fcu) != 0xfc0000fcu || abs((int)(s >> 8 & 255) - (srgb ? 54 : 127)) > 3) {
			wrong++;
			[which appendFormat:@" usage %u%s%s%s: %08x;", u, hidden ? " private" : "", levels > 1 ? " levels" : "", view == 0 ? "" : view == 1 ? " view" : " twin", s];
		}
	}
	result(name, wrong, of, which);
}

/* from one texture to another on the GPU: every level and slice of w x h, then a region into the middle; bit for bit */
static void
copies(const char *name, MTLPixelFormat from, MTLPixelFormat to, unsigned bw, unsigned bh, unsigned size, unsigned w, unsigned h)
{
	if (!wanted(name)) {
		return;
	}
	unsigned levels = 1, wrong = 0, of = 0;
	while (MAX(w, h) >> levels != 0 && levels < 6) {
		levels++;
	}
	NSMutableString *which = [NSMutableString string];
	MTLTextureDescriptor *td = [MTLTextureDescriptor new];
	td.textureType = MTLTextureType2DArray;
	td.arrayLength = 2;
	td.width = w;
	td.height = h;
	td.mipmapLevelCount = levels;
	td.usage = MTLTextureUsageShaderRead;
	td.pixelFormat = from;
	id<MTLTexture> a = [dev newTextureWithDescriptor:td];
	td.pixelFormat = to;
	td.storageMode = MTLStorageModePrivate;
	id<MTLTexture> b = [dev newTextureWithDescriptor:td], c = [dev newTextureWithDescriptor:td];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	NSMutableArray<NSData *> *all = [NSMutableArray array];
	NSMutableArray<id<MTLBuffer>> *got = [NSMutableArray array];
	srandom(1);
	for (unsigned l = 0; l < levels; l++) {
		const unsigned lw = MAX(w >> l, 1u), lh = MAX(h >> l, 1u), nx = (lw + bw - 1) / bw, ny = (lh + bh - 1) / bh;
		for (unsigned s = 0; s < 2; s++) {
			NSMutableData *d = [NSMutableData dataWithLength:nx * ny * size];
			for (unsigned i = 0; i < nx * ny * size; i++) {
				((uint8_t *)d.mutableBytes)[i] = (uint8_t)(random() >> 8);
			}
			[all addObject:d];
			[a replaceRegion:MTLRegionMake2D(0, 0, lw, lh) mipmapLevel:l slice:s withBytes:d.bytes bytesPerRow:nx * size bytesPerImage:nx * ny * size];
			[e copyFromTexture:a sourceSlice:s sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(lw, lh, 1)
			    toTexture:b destinationSlice:s destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
			id<MTLBuffer> t = [dev newBufferWithLength:nx * ny * size options:MTLResourceStorageModeShared];
			[got addObject:t];
			[e copyFromTexture:b sourceSlice:s sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(lw, lh, 1)
			    toBuffer:t destinationOffset:0 destinationBytesPerRow:nx * size destinationBytesPerImage:nx * ny * size];
		}
	}
	/* (blocks 1,1 to 3,2 of slice 1 to 2,3 of slice 0) */
	const bool region = w >= 6 * bw && h >= 6 * bh;
	id<MTLBuffer> part = [dev newBufferWithLength:2 * size options:MTLResourceStorageModeShared];
	if (region) {
		[e copyFromTexture:b sourceSlice:1 sourceLevel:0 sourceOrigin:MTLOriginMake(bw, bh, 0) sourceSize:MTLSizeMake(3 * bw, 2 * bh, 1)
		    toTexture:c destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(2 * bw, 3 * bh, 0)];
		[e copyFromTexture:c sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(3 * bw, 4 * bh, 0) sourceSize:MTLSizeMake(2 * bw, bh, 1)
		    toBuffer:part destinationOffset:0 destinationBytesPerRow:2 * size destinationBytesPerImage:2 * size];
	}
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	for (unsigned i = 0; i < all.count; i++) {
		of++;
		unsigned bad = 0;
		for (unsigned j = 0; j < all[i].length; j++) {
			bad += ((const uint8_t *)all[i].bytes)[j] != ((const uint8_t *)got[i].contents)[j];
		}
		if (bad != 0) {
			wrong++;
			unsigned at = 0;
			while (((const uint8_t *)all[i].bytes)[at] == ((const uint8_t *)got[i].contents)[at]) {
				at++;
			}
			uint32_t is, was;
			memcpy(&is, (const uint8_t *)got[i].contents + at / 4 * 4, 4);
			memcpy(&was, (const uint8_t *)all[i].bytes + at / 4 * 4, 4);
			[which appendFormat:@" level %u slice %u: %u of %lu, from %u (%08x, not %08x);", i / 2, i % 2, bad, (unsigned long)all[i].length, at, is, was];
		}
	}
	if (region) {
		of++;
		const unsigned nx = (w + bw - 1) / bw;
		if (memcmp((const uint8_t *)all[1].bytes + (2 * nx + 2) * size, part.contents, 2 * size) != 0) {
			wrong++;
			[which appendString:@" region;"];
		}
	}
	result(name, wrong, of, which);
}

/* targets of many sizes, only cleared (red 1, green and blue 0, alpha 1; depth 0.2): each pixel's first bytes */
static void
wipes(const char *name, MTLPixelFormat f, NSUInteger bpp, uint32_t want)
{
	if (!wanted(name)) {
		return;
	}
	static const uint8_t size[] = { 1, 2, 4, 8, 15, 16, 17, 24, 31, 32, 33, 48, 63, 64, 65, 100 };
	unsigned wrong = 0, of = 0;
	NSMutableString *which = [NSMutableString string];
	for (unsigned i = 0; i < sizeof(size); i++) {
		for (unsigned k = 0; k < sizeof(size); k++) {
			const NSUInteger w = size[i], h = size[k];
			id<MTLTexture> t = tex(f, w, h, 7);
			id<MTLCommandBuffer> cb = [q commandBuffer];
			MTLRenderPassDescriptor *rp = f < MTLPixelFormatDepth16Unorm ? pass(t, (MTLClearColor){ 1, 0, 0, 1 }) : [MTLRenderPassDescriptor new];
			if (f >= MTLPixelFormatDepth16Unorm) {
				rp.depthAttachment.texture = t;
				rp.depthAttachment.loadAction = MTLLoadActionClear;
				rp.depthAttachment.storeAction = MTLStoreActionStore;
				rp.depthAttachment.clearDepth = 0.2;
			}
			[[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
			[cb commit];
			NSData *d = bytes(t, bpp);
			const uint8_t *px = d.bytes;
			unsigned here = 0;
			for (NSUInteger p = 0; p < w * h; p++) {
				uint32_t v = 0;
				memcpy(&v, px + p * bpp, MIN(bpp, sizeof(v)));
				here += v != want;
				if (v != want && wrong == 0 && here == 1) {
					[which appendFormat:@"%lux%lu (%lu, %lu) is %08x, not %08x;", (unsigned long)w, (unsigned long)h, (unsigned long)(p % w), (unsigned long)(p / w), v, want];
				}
			}
			of++;
			if (here != 0) {
				wrong++;
				[which appendFormat:@" %lux%lu:%u", (unsigned long)w, (unsigned long)h, here];
			}
		}
	}
	result(name, wrong, of, which);
}

static void
tell(NSArray *args, const char *what)
{
	for (id a in args) {
		printf("     %s: %s\n", what, [[[a description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String]);
	}
}

/* what engines do beside drawing: counts the GPU makes, buffers on their own memory, the order of command buffers */
static NSString *const more = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void counts(device uint *o [[buffer(0)]], constant uint *in [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = in[i]; }\n"
"kernel void add(device atomic_uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { atomic_fetch_add_explicit(o, 1, memory_order_relaxed); }\n"
"kernel void times3(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = o[i] * 3 + 1; }\n"
/* a 1 x 1 square a point: the vertex number says where, the instance how bright */
"struct P { float4 p [[position]]; float size [[point_size]]; float c [[flat]]; };\n"
"vertex P spot(uint v [[vertex_id]], uint i [[instance_id]]) { return { float4((v + 0.5) / 16 - 1, (i + 0.5) / 16 - 1, 0, 1), 1, (v + 1) / 255.0 }; }\n"
"fragment float4 lit(P p [[stage_in]]) { return float4(p.c, 0, 0, 1); }\n";

static id<MTLLibrary> lib2;

static id<MTLComputePipelineState>
kernel_of(NSString *name)
{
	NSError *e = nil;
	id p = [dev newComputePipelineStateWithFunction:[lib2 newFunctionWithName:name] error:&e];
	if (p == nil) {
		printf("     %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String);
	}
	return p;
}

/* draws of points in a 32x32 target, their counts from a buffer the CPU (how 0), a kernel (1) or a blit (2) has filled */
static void
indirect(const char *name, int how, bool indexed)
{
	if (!wanted(name)) {
		return;
	}
	const uint32_t args[5] = { 5, 3, indexed ? 2 : 4, indexed ? 6 : 7, 7 };       /* count, instances, first; index: base vertex; base instance */
	const uint32_t none[5] = { 0 };
	const uint16_t ix[8] = { 9, 9, 0, 1, 2, 3, 4, 9 };
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 32, 32, 7);
	id<MTLBuffer> a = [dev newBufferWithBytes:how == 0 ? args : none length:sizeof(args) options:0], from = [dev newBufferWithBytes:args length:sizeof(args) options:0];
	id<MTLBuffer> ib = [dev newBufferWithBytes:ix length:sizeof(ix) options:0];
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [lib2 newFunctionWithName:@"spot"];
	d.fragmentFunction = [lib2 newFunctionWithName:@"lit"];
	d.colorAttachments[0].pixelFormat = t.pixelFormat;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:nil];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	if (how == 1) {
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		[c setComputePipelineState:kernel_of(@"counts")];
		[c setBuffer:a offset:0 atIndex:0];
		[c setBuffer:from offset:0 atIndex:1];
		[c dispatchThreadgroups:MTLSizeMake(5, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c endEncoding];
	} else if (how == 2) {
		id<MTLBlitCommandEncoder> c = [cb blitCommandEncoder];
		[c copyFromBuffer:from sourceOffset:0 toBuffer:a destinationOffset:0 size:sizeof(args)];
		[c endEncoding];
	}
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 0, 0, 1 })];
	[e setRenderPipelineState:p];
	[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:2 instanceCount:1];
	if (indexed) {
		[e drawIndexedPrimitives:MTLPrimitiveTypePoint indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0 indirectBuffer:a indirectBufferOffset:0];
	} else {
		[e drawPrimitives:MTLPrimitiveTypePoint indirectBuffer:a indirectBufferOffset:0];
	}
	[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:30 vertexCount:2 instanceCount:1];
	[e endEncoding];
	[cb commit];
	const uint8_t *px = bytes(t, 4).bytes;
	unsigned wrong = 0;
	NSString *first = @"";
	const unsigned lo = indexed ? 6 : 4, hi = lo + 5;
	for (unsigned y = 0; y < 32; y++) {
		for (unsigned x = 0; x < 32; x++) {
			const unsigned i = 31 - y;
			const bool on = (i == 0 && (x < 2 || x >= 30)) || (i >= 7 && i < 10 && x >= lo && x < hi);
			const unsigned got = px[(y * 32 + x) * 4], want = on ? x + 1 : 0;
			if (got != want && wrong++ == 0) {
				first = [NSString stringWithFormat:@"vertex %u of instance %u: %u, not %u", x, i, got, want];
			}
		}
	}
	result(name, wrong, 32 * 32, first);
}

static void
engines(void)
{
	if (only != NULL && !wanted("engine: ") && strncmp(only, "engine", 6) != 0) {
		return;
	}
	NSError *err = nil;
	lib2 = [(id)dev newLibraryWithSource:more options:nil error:&err];
	if (lib2 == nil) {
		result("engine: shaders", 1, 1, err.localizedDescription);
		return;
	}
	indirect("engine: indirect draw", 0, false);
	indirect("engine: indirect draw, a kernel's counts", 1, false);
	indirect("engine: indirect draw, copied counts", 2, false);
	indirect("engine: indirect indexed draw", 0, true);
	indirect("engine: indirect indexed draw, a kernel's", 1, true);
	/* a kernel says how many groups of another there are */
	{
		const uint32_t g[3] = { 3, 2, 2 };
		id<MTLBuffer> a = [dev newBufferWithLength:64 options:0], from = [dev newBufferWithBytes:g length:sizeof(g) options:0], n = [dev newBufferWithLength:64 options:0];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		[c setComputePipelineState:kernel_of(@"counts")];
		[c setBuffer:a offset:0 atIndex:0];
		[c setBuffer:from offset:0 atIndex:1];
		[c dispatchThreadgroups:MTLSizeMake(3, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c setComputePipelineState:kernel_of(@"add")];
		[c setBuffer:n offset:0 atIndex:0];
		[c dispatchThreadgroupsWithIndirectBuffer:a indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		[c endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		const uint32_t got = *(const uint32_t *)n.contents;
		result("engine: indirect dispatch", got != 48, 1, [NSString stringWithFormat:@"%u threads, not 48", got]);
		result("engine: GPU times", !(cb.GPUStartTime > 0 && cb.GPUEndTime >= cb.GPUStartTime && cb.GPUEndTime - cb.GPUStartTime < 2), 1,
		    [NSString stringWithFormat:@"%f to %f", cb.GPUStartTime, cb.GPUEndTime]);
	}
	/* a buffer on memory of ours: what we write there later is seen, what the GPU writes comes back, and we are told of its end */
	{
		const NSUInteger size = 65536;
		uint32_t *m = NULL;
		posix_memalign((void **)&m, 16384, size);
		memset(m, 0, size);
		__block unsigned freed = 0;
		id<MTLComputePipelineState> p = kernel_of(@"times3");
		unsigned wrong = 0;
		NSString *first = @"";
		@autoreleasepool {
			id<MTLBuffer> b = [dev newBufferWithBytesNoCopy:m length:size options:0 deallocator:^(void *at, NSUInteger n) { freed += at == m && n == size; }];
			for (unsigned round = 0; round < 3; round++) {
				for (unsigned i = 0; i < size / 4; i += 1 + round * 700) {
					m[i] = i + round;
				}
				uint32_t want[2] = { m[4096] * 9 + 4, m[16383] * 9 + 4 };
				for (unsigned k = 0; k < 2; k++) {
					id<MTLCommandBuffer> cb = [q commandBuffer];
					id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
					[c setComputePipelineState:p];
					[c setBuffer:b offset:0 atIndex:0];
					[c dispatchThreadgroups:MTLSizeMake(size / 4 / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
					[c endEncoding];
					[cb commit];
					if (k == 1) {
						[cb waitUntilCompleted];
					}
				}
				if ((m[4096] != want[0] || m[16383] != want[1]) && wrong++ == 0) {
					first = [NSString stringWithFormat:@"round %u: %u %u, not %u %u", round, m[4096], m[16383], want[0], want[1]];
				}
			}
			if (b.contents != m && wrong++ == 0) {
				first = @"its contents are elsewhere";
			}
			b = nil;
		}
		usleep(50000);
		result("engine: a buffer on the program's memory", wrong, 4, first);
		result("engine: its end is told", freed != 1, 1, [NSString stringWithFormat:@"%u times", freed]);
		free(m);
	}
	/* clears of one texture by four command buffers: enqueued 0 1 2 3, committed the other way round, from other threads */
	{
		unsigned wrong = 0;
		for (unsigned round = 0; round < 8; round++) {
			id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 16, 16, 7);
			NSMutableArray *cbs = [NSMutableArray array];
			for (unsigned i = 0; i < 4; i++) {
				id<MTLCommandBuffer> cb = [q commandBuffer];
				[cb enqueue];
				[cbs addObject:cb];
			}
			@autoreleasepool {
				[[q commandBuffer] enqueue];    /* (one that is never committed) */
			}
			for (unsigned i = 4; i-- > 0;) {
				id<MTLCommandBuffer> cb = cbs[i];
				id e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ (i + 1) / 255.0, 0, 0, 1 })];
				[e endEncoding];
			}
			if (round & 1) {
				dispatch_apply(4, dispatch_get_global_queue(0, 0), ^(size_t i) { [cbs[3 - i] commit]; });
			} else {
				for (unsigned i = 4; i-- > 0;) {
					[cbs[i] commit];
				}
			}
			[cbs[0] waitUntilCompleted];
			[cbs[3] waitUntilCompleted];
			wrong += ((const uint8_t *)bytes(t, 4).bytes)[0] != 4;
		}
		result("engine: the order of -enqueue", wrong, 8, @"not the last one's colour");
	}
	/* a wait for what another queue signals later, for what the CPU sets later, and for what nobody ever does */
	{
		id<MTLCommandQueue> q2 = [dev newCommandQueue];
		for (unsigned how = 0; how < 3; how++) {
			id<MTLSharedEvent> ev = [dev newSharedEvent];
			id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 16, 16, 7);
			id<MTLCommandBuffer> late = [q2 commandBuffer], early = [q commandBuffer];
			[late encodeWaitForEvent:ev value:7];
			[(id)[late renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 2 / 255.0, 0, 0, 1 })] endEncoding];
			[(id)[early renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 1 / 255.0, 0, 0, 1 })] endEncoding];
			if (how == 0) {
				[early encodeSignalEvent:ev value:7];
			}
			const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
			[late commit];
			usleep(20000);
			[early commit];
			if (how == 1) {
				[early waitUntilCompleted];
				ev.signaledValue = 7;
			}
			[late waitUntilCompleted];
			const double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1e3;
			const unsigned got = ((const uint8_t *)bytes(t, 4).bytes)[0];
			result(how == 0 ? "engine: an event of another queue" : how == 1 ? "engine: an event of the CPU" : "engine: an event of nobody",
			    got != 2 || (how == 2 ? ms > 900 : ms > 200), 1, [NSString stringWithFormat:@"colour %u, %.0f ms", got, ms]);
		}
	}
	/* a listener's block */
	{
		id<MTLSharedEvent> ev = [dev newSharedEvent];
		dispatch_semaphore_t s = dispatch_semaphore_create(0);
		__block uint64_t got = 0;
		MTLSharedEventListener *l = [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_get_global_queue(0, 0)];
		[ev notifyListener:l atValue:3 block:^(id<MTLSharedEvent> e, uint64_t v) { (void)e; got = v; dispatch_semaphore_signal(s); }];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		[cb encodeSignalEvent:ev value:3];
		[cb commit];
		const bool late = dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) != 0;
		result("engine: a listener", late || got != 3, 1, [NSString stringWithFormat:@"%s, value %llu", late ? "never called" : "called", got]);
	}
}

static NSString *const sets = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; float4 c [[flat]]; };\n"
"struct A { constant float4 *u [[id(0)]]; constant float4 *w [[id(1)]] [2]; texture2d<float> t [[id(3)]]; sampler s [[id(4)]]; float k [[id(5)]]; float m [[id(6)]] [4]; };\n"
"struct B { device uint *out [[id(0)]]; constant uint *in [[id(1)]]; };\n"
"struct C { array<texture2d<float>, 4> t [[id(0)]]; array<sampler, 4> s [[id(4)]]; };\n"
"vertex V wide(uint i [[vertex_id]], constant A &a [[buffer(5)]]) { float2 q = float2(i & 1, i >> 1);"
" return { float4(q * 4 - 1, 0, 1), float2(q.x * 2, 1 - q.y * 2), a.u[1] }; }\n"
"fragment float4 all(V v [[stage_in]], constant A &a [[buffer(2)]], constant float4 &own [[buffer(0)]]) {"
" return a.u[0] + a.w[0][0] + a.w[1][2] + a.t.sample(a.s, v.uv) * a.k + v.c + own + a.m[int(own.x * 4)]; }\n"
"fragment float4 four(V v [[stage_in]], constant C &a [[buffer(1)]]) { float4 c = 0; for (int i = 0; i < 4; i++) c += a.t[i].sample(a.s[i], v.uv); return c; }\n"
"kernel void twice(constant B &b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b.out[i] = b.in[i] * 2; }\n";

static NSString *const shaded = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void shade(depth2d<float> d [[texture(0)]], sampler s [[sampler(0)]], device float4 *o [[buffer(0)]], constant float &r [[buffer(1)]], uint2 i [[thread_position_in_grid]]) {"
" float2 at = (float2(i) + 0.5f) / float2(d.get_width(), d.get_height());"
" o[i.y * d.get_width() + i.x] = float4(d.sample_compare(s, at, r, level(0)), d.sample(s, at, level(0)), d.read(i), 0); }\n";

/* shadow maps: a value compared with every texel, in each of the eight ways; the depth itself with the same sampler */
static void
shadow(void)
{
	if (only != NULL && strncmp(only, "shadow", 6) != 0) {
		return;
	}
	enum { n = 8 };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:shaded options:nil error:&err];
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"shade"] error:&err];
	static const NSUInteger formats[] = { 250 /* Depth16Unorm */, 252 /* Depth32Float */ };
	for (unsigned f = 0; f < 2; f++) {
		id<MTLTexture> t = tex(formats[f], n, n, 1);
		uint16_t z16[n * n];
		float z[n * n];
		for (unsigned k = 0; k < n * n; k++) {
			z16[k] = (uint16_t)(k * 65535 / (n * n - 1));
			z[k] = z16[k] / 65535.0f;
		}
		[t replaceRegion:MTLRegionMake2D(0, 0, n, n) mipmapLevel:0 withBytes:f ? (const void *)z : z16 bytesPerRow:n * (f ? 4 : 2)];
		unsigned wrong = 0;
		NSString *say = @"";
		for (unsigned fn = 0; fn < 8; fn++) {
			MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
			sd.compareFunction = fn;
			id<MTLSamplerState> s = [dev newSamplerStateWithDescriptor:sd];
			const float r = z[27];
			id<MTLBuffer> o = [dev newBufferWithLength:n * n * 16 options:0];
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
			[c setComputePipelineState:p];
			[c setTexture:t atIndex:0];
			[c setSamplerState:s atIndex:0];
			[c setBuffer:o offset:0 atIndex:0];
			[c setBytes:&r length:4 atIndex:1];
			[c dispatchThreadgroups:MTLSizeMake(n, n, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
			[c endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			const float (*got)[4] = o.contents;
			for (unsigned k = 0; k < n * n; k++) {
				const bool yes = (fn & 1 && r < z[k]) || (fn & 2 && k == 27) || (fn & 4 && r > z[k]);
				if ((got[k][0] != yes || fabsf(got[k][1] - z[k]) > 1e-5f || fabsf(got[k][2] - z[k]) > 1e-5f) && wrong++ == 0) {
					say = [NSString stringWithFormat:@"function %u, %u: %f %f %f, not %u %f", fn, k, got[k][0], got[k][1], got[k][2], yes, z[k]];
				}
			}
		}
		result(f ? "shadow: Depth32Float compared" : "shadow: Depth16Unorm compared", wrong, n * n * 8, say);
	}
}

static void
lv_flush(const uint8_t *p, size_t n)
{
	for (size_t i = 0; i < n; i += 64) {
		__asm__ volatile("dc civac, %0" : : "r"(p + i));
	}
	__asm__ volatile("dsb sy");
}

static NSString *const evenly = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 full(uint i [[vertex_id]]) { return float4(float2(i & 1, i >> 1) * 4 - 1, 0, 1); }\n"
"fragment float4 row(float4 p [[position]], constant float *v [[buffer(0)]]) { float a = v[uint(p.x)]; return float4(a, 1 - a, a * 0.5f, a); }\n";

/* surfaces made one after the other lie side by side in memory: what the GPU clears or draws in one leaves the others alone */
static void
neighbours(void)
{
	if (only != NULL && strncmp(only, "neighbours", 10) != 0) {
		return;
	}
	enum { n = 24 };
	static const unsigned sizes[][2] = { { 32, 32 }, { 2, 2 }, { 16, 16 }, { 100, 7 }, { 17, 5 }, { 1, 1 }, { 64, 3 }, { 300, 33 } };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:evenly options:nil error:&err];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [l newFunctionWithName:@"full"];
	pd.fragmentFunction = [l newFunctionWithName:@"row"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> fill = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
	id<MTLBuffer> zeros = [dev newBufferWithLength:8192 options:0];
	for (unsigned how = 0; how < 2; how++) {
		IOSurfaceRef sf[n];
		id<MTLTexture> t[n];
		for (unsigned k = 0; k < n; k++) {
			sf[k] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ @"IOSurfaceWidth": @(sizes[k % 8][0]), @"IOSurfaceHeight": @(sizes[k % 8][1]),
			    @"IOSurfaceBytesPerElement": @4, @"IOSurfacePixelFormat": @((unsigned)'BGRA') });
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:sizes[k % 8][0]
			    height:sizes[k % 8][1] mipmapped:NO];
			d.usage = 5;
			t[k] = [dev newTextureWithDescriptor:d iosurface:sf[k] plane:0];
		}
		unsigned wrong = 0;
		NSString *say = @"";
		for (unsigned k = 0; k < n; k++) {
			for (unsigned i = 0; i < n; i++) {
				IOSurfaceLock(sf[i], 0, NULL);
				memset(IOSurfaceGetBaseAddress(sf[i]), 0x55, IOSurfaceGetAllocSize(sf[i]));
				IOSurfaceUnlock(sf[i], 0, NULL);
			}
			id<MTLCommandBuffer> cb = [q commandBuffer];
			MTLRenderPassDescriptor *p = pass(t[k], (MTLClearColor){ 0, 0, 0, 0 });
			p.colorAttachments[0].loadAction = how ? MTLLoadActionLoad : MTLLoadActionClear;
			id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
			if (how) {
				[e setRenderPipelineState:fill];
				[e setFragmentBuffer:zeros offset:0 atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
			}
			[e endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			for (unsigned i = 0; i < n; i++) {
				if (i == k) {
					continue;
				}
				IOSurfaceLock(sf[i], kIOSurfaceLockReadOnly, NULL);
				/* (what the cache has of it is what was written above: the memory is looked at) */
				lv_flush(IOSurfaceGetBaseAddress(sf[i]), IOSurfaceGetAllocSize(sf[i]));
				const uint8_t *b = IOSurfaceGetBaseAddress(sf[i]);
				unsigned lost = 0;
				for (size_t q0 = 0; q0 < IOSurfaceGetAllocSize(sf[i]); q0++) {
					lost += b[q0] != 0x55;
				}
				IOSurfaceUnlock(sf[i], kIOSurfaceLockReadOnly, NULL);
				if (lost != 0 && wrong++ == 0) {
					say = [NSString stringWithFormat:@"the %u-th, %ux%u, takes %u bytes of the %u-th, %ux%u", k, sizes[k % 8][0], sizes[k % 8][1], lost,
					    i, sizes[i % 8][0], sizes[i % 8][1]];
				}
			}
		}
		for (unsigned k = 0; k < n; k++) {
			t[k] = nil;
			CFRelease(sf[k]);
		}
		result(how ? "neighbours: a draw stays inside" : "neighbours: a clear stays inside", wrong, n * (n - 1), say);
	}
}

static NSString *const placed = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 full(uint i [[vertex_id]]) { return float4(float2(i & 1, i >> 1) * 4 - 1, 0, 1); }\n"
"fragment float4 place(float4 p [[position]]) { uint2 a = uint2(p.xy); return float4(a.x & 255, a.y & 255, (a.x >> 8) * 16 + (a.y >> 8), 255) / 255; }\n"
"fragment float4 same(float4 p [[position]], texture2d<float> t [[texture(0)]]) { return t.read(uint2(p.xy)); }\n";

/* a layer's drawable: a surface with CoreAnimation's name for it, which the kernel may put into the display's memory, when it is made or
 * when it gets the name. The processor and the GPU see the same pixels there, both ways, and it can be made and let go again and again */
static void
drawables(void)
{
	if (only != NULL && strncmp(only, "drawables", 9) != 0) {
		return;
	}
	static const unsigned sizes[][2] = { { 828, 1792 }, { 1792, 828 }, { 500, 900 }, { 1280, 720 } };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:placed options:nil error:&err];
	id<MTLRenderPipelineState> way[2];
	for (unsigned i = 0; i < 2; i++) {
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [l newFunctionWithName:@"full"];
		pd.fragmentFunction = [l newFunctionWithName:i ? @"same" : @"place"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		way[i] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
	}
	for (unsigned named = 0; named < 3; named++) {          /* never, from the start, a moment later */
		unsigned wrong = 0, all = 0, pool = 0;
		NSString *say = @"";
		for (unsigned k = 0; k < 24; k++) {
			const unsigned w = sizes[k % 4][0], h = sizes[k % 4][1];
			NSMutableDictionary *how = [@{ @"IOSurfaceWidth": @(w), @"IOSurfaceHeight": @(h), @"IOSurfaceBytesPerElement": @4,
			    @"IOSurfacePixelFormat": @((unsigned)'BGRA') } mutableCopy];
			if (named == 1) {
				how[@"IOSurfaceName"] = @"CAMetalLayer Display Drawable";
			}
			IOSurfaceRef sf[2] = { IOSurfaceCreate((__bridge CFDictionaryRef)how), NULL };
			if (named == 2) {
				IOSurfaceSetValue(sf[0], CFSTR("IOSurfaceName"), CFSTR("CAMetalLayer Display Drawable"));
			}
			CFTypeRef in = IOSurfaceCopyValue(sf[0], CFSTR("lv-pool"));
			if (in != NULL) {
				pool++;
				CFRelease(in);
			}
			[how removeObjectForKey:@"IOSurfaceName"];
			sf[1] = IOSurfaceCreate((__bridge CFDictionaryRef)how);
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h
			    mipmapped:NO];
			d.usage = 5;
			id<MTLTexture> t[2] = { [dev newTextureWithDescriptor:d iosurface:sf[0] plane:0], [dev newTextureWithDescriptor:d iosurface:sf[1] plane:0] };
			/* k even: the GPU draws into the drawable; odd: the processor writes there, and the GPU copies it to the other */
			const bool cpu = (k / 4) & 1;
			const size_t row = IOSurfaceGetBytesPerRow(sf[0]);
			if (cpu) {
				IOSurfaceLock(sf[0], 0, NULL);
				uint8_t *b = IOSurfaceGetBaseAddress(sf[0]);
				for (unsigned y = 0; y < h; y++) {
					uint32_t *o = (uint32_t *)(b + y * row);
					for (unsigned x = 0; x < w; x++) {
						o[x] = 0xff000000u | (x & 255) << 16 | (y & 255) << 8 | ((x >> 8) * 16 + (y >> 8));
					}
				}
				IOSurfaceUnlock(sf[0], 0, NULL);
			}
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t[cpu], (MTLClearColor){ 0, 0, 0, 0 })];
			[e setRenderPipelineState:way[cpu]];
			[e setFragmentTexture:t[0] atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
			[e endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			IOSurfaceLock(sf[cpu], kIOSurfaceLockReadOnly, NULL);
			const uint8_t *b = IOSurfaceGetBaseAddress(sf[cpu]);
			const size_t back = IOSurfaceGetBytesPerRow(sf[cpu]);
			unsigned bad = 0;
			for (unsigned y = 0; y < h; y += 3) {
				uint32_t line[2560];
				memcpy(line, b + y * back, w * 4);
				for (unsigned x = 0; x < w; x++) {
					const uint32_t want = 0xff000000u | (x & 255) << 16 | (y & 255) << 8 | ((x >> 8) * 16 + (y >> 8));
					if (line[x] != want && bad++ == 0 && wrong == 0) {
						say = [NSString stringWithFormat:@"%ux%u, %s, at %u,%u: %08x for %08x", w, h, cpu ? "written by the processor" :
						    "drawn by the GPU", x, y, line[x], want];
					}
				}
			}
			IOSurfaceUnlock(sf[cpu], kIOSurfaceLockReadOnly, NULL);
			wrong += bad != 0;
			all++;
			t[0] = t[1] = nil;
			CFRelease(sf[0]);
			CFRelease(sf[1]);
		}
		result([NSString stringWithFormat:@"drawables: %s (%u of %u in the display's memory)", named == 0 ? "without a name" : named == 1 ?
		    "with the name from the start" : "named a moment later", pool, all].UTF8String, wrong, all, say);
	}
}

static NSString *const slowly = @"#include <metal_stdlib>\nusing namespace metal;\n"
"vertex float4 full(uint i [[vertex_id]]) { return float4(float2(i & 1, i >> 1) * 4 - 1, 0, 1); }\n"
"fragment float4 slow(float4 p [[position]], constant uint &n [[buffer(0)]]) {\n"
"  float2 a = p.xy / 512; for (uint i = 0; i < n; i++) a = fract(a * a + a.yx * 1.7 + 0.3); return float4(a, 0, 1); }\n";

@protocol LVSubmits
- (BOOL)commitAndWaitUntilSubmitted;
@end

/* the handlers of a command buffer: scheduled ones when the work is with the GPU, not when it is done, each once and in order;
 * -commitAndWaitUntilSubmitted (CoreAnimation's commit) tells that it is, else CoreAnimation takes its pictures for still in use */
static void
handlers(void)
{
	if (only != NULL && strncmp(only, "handlers", 8) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:slowly options:nil error:&err];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [l newFunctionWithName:@"full"];
	pd.fragmentFunction = [l newFunctionWithName:@"slow"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> way = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:512 height:512 mipmapped:NO];
	d.usage = MTLTextureUsageRenderTarget;
	id<MTLTexture> to = [dev newTextureWithDescriptor:d];
	enum { N = 8 };
	static _Atomic unsigned turn, ran[3][N], when[3][N];    /* scheduled, added after the commit, completed */
	static double at[3][N];
	unsigned wrong = way == nil, all = 0;
	NSString *say = way == nil ? [NSString stringWithFormat:@"no pipeline: %@", err] : @"";
	double early = 0, whole = 0;
	id<MTLCommandBuffer> last = nil;
	for (unsigned k = 0; k < N && way != nil; k++) {
		id<MTLCommandBuffer> cb = last = [q commandBuffer];
		id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(to, (MTLClearColor){ 0, 0, 0, 0 })];
		const uint32_t n = 400;
		[e setRenderPipelineState:way];
		[e setFragmentBytes:&n length:4 atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		[e endEncoding];
		void (^note)(unsigned) = ^(unsigned what) {
			at[what][k] = CFAbsoluteTimeGetCurrent();
			when[what][k] = ++turn;
			ran[what][k]++;
		};
		[cb addScheduledHandler:^(id<MTLCommandBuffer> c) { note(0); }];
		[cb addCompletedHandler:^(id<MTLCommandBuffer> c) { note(2); }];
		if (k & 1) {
			if (![(id<LVSubmits>)cb commitAndWaitUntilSubmitted]) {
				wrong++;
				say = @"commitAndWaitUntilSubmitted: NO";
			}
			[cb addScheduledHandler:^(id<MTLCommandBuffer> c) { note(1); }];
		} else {
			[cb commit];
		}
	}
	[last waitUntilCompleted];
	for (unsigned i = 0; i < 100 && ran[1][N - 1] == 0; i++) {
		usleep(1000);
	}
	for (unsigned k = 0; k < N && way != nil; k++) {
		all++;
		early += at[2][k] - at[0][k];
		whole = at[2][k] - at[0][0];
		const bool ok = ran[0][k] == 1 && ran[1][k] == (k & 1) && ran[2][k] == 1 && when[0][k] < when[2][k] &&
		    (k == 0 || (when[0][k - 1] < when[0][k] && when[2][k - 1] < when[2][k]));
		if (!ok) {
			wrong++;
			say = [NSString stringWithFormat:@"buffer %u: ran %u %u %u, turns %u %u %u", k, ran[0][k], ran[1][k], ran[2][k], when[0][k],
			    when[1][k], when[2][k]];
		}
	}
	/* (all eight are given over long before the last one is done) */
	if (way != nil && (whole < 0.02 || at[0][N - 1] - at[0][0] > whole / 2)) {
		wrong++;
		say = [NSString stringWithFormat:@"the last scheduled handler ran %.1f ms after the first, all the work took %.1f ms",
		    (at[0][N - 1] - at[0][0]) * 1e3, whole * 1e3];
	}
	result([NSString stringWithFormat:@"handlers: scheduled %.1f ms before completed on average", early / N * 1e3].UTF8String, wrong, all, say);
}

static NSString *const numbered = @"#include <metal_stdlib>\nusing namespace metal;\n"
"constant uint OUT [[function_constant(0)]];\nconstant uint IN [[function_constant(1)]];\nconstant bool TWO [[function_constant(2)]];\n"
"constant bool two = is_function_constant_defined(TWO);\n"
"vertex float4 full(uint i [[vertex_id]]) { return float4(float2(i & 1, i >> 1) * 4 - 1, 0, 1); }\n"
"struct O { float4 c [[color(OUT)]]; };\n"
"struct T { float4 c [[color(OUT)]]; float4 d [[color(3), function_constant(two)]]; };\n"
"fragment O into(constant float4 &c [[buffer(0)]]) { return { c }; }\n"
"fragment O copied(float4 s [[color(IN)]]) { return { s }; }\n"
"fragment T both(constant float4 &c [[buffer(0)]]) { T t; t.c = c; if (two) t.d = 1 - c; return t; }\n";

/* four attachments of two formats, and functions whose attachment is a function constant: the one is written, the others stay as
 * they were (PencilKit draws ink so) */
static void
unwritten(void)
{
	if (only != NULL && strncmp(only, "unwritten", 9) != 0) {
		return;
	}
	static const MTLPixelFormat fmt[4] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatR8Unorm, MTLPixelFormatR8Unorm, MTLPixelFormatRGBA8Unorm };
	static const unsigned sizes[][2] = { { 64, 48 }, { 828, 1792 } };
	/* the pass's draws: the function, OUT, IN, TWO defined */
	static const struct { const char *f; unsigned out, in, two; } draws[][3] = {
		{ { "into", 0 } }, { { "into", 1 } }, { { "into", 2 } }, { { "into", 3 } },
		{ { "into", 2 }, { "copied", 1, 2 } }, { { "into", 1 }, { "copied", 3, 1 }, { "into", 2 } }, { { "copied", 0, 3 }, { "into", 1 } },
		{ { "both", 0, 0, 0 } }, { { "both", 1, 0, 1 } }, { { "both", 2, 0, 0 }, { "both", 0, 0, 1 } },
	};
	static const float c[4] = { 0.8f, 0.6f, 0.4f, 1.0f };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:numbered options:nil error:&err];
	unsigned wrong = 0, of = 0;
	NSString *say = err.localizedDescription ?: @"";
	for (unsigned s = 0; s < 2; s++) {
		id<MTLTexture> t[4];
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new];
		for (unsigned i = 0; i < 4; i++) {
			t[i] = tex(fmt[i], sizes[s][0], sizes[s][1], 5);
			p.colorAttachments[i].texture = t[i];
			p.colorAttachments[i].loadAction = MTLLoadActionClear;
			p.colorAttachments[i].storeAction = MTLStoreActionStore;
			p.colorAttachments[i].clearColor = (MTLClearColor){ (i + 1) / 5.0, 0.2, 0.2, 0.2 };
		}
		for (unsigned k = 0; k < sizeof(draws) / sizeof(draws[0]); k++) {
			float want[4][4];
			for (unsigned i = 0; i < 4; i++) {
				want[i][0] = (i + 1) / 5.0f;
				want[i][1] = want[i][2] = want[i][3] = 0.2f;
			}
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
			[e setFragmentBytes:c length:16 atIndex:0];
			for (unsigned n = 0; n < 3 && draws[k][n].f != NULL; n++) {
				const unsigned out = draws[k][n].out, in = draws[k][n].in;
				const bool yes = true;
				MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
				[v setConstantValue:&out type:(MTLDataType)33 /* uint */ atIndex:0];
				[v setConstantValue:&in type:(MTLDataType)33 atIndex:1];
				if (draws[k][n].two) {
					[v setConstantValue:&yes type:(MTLDataType)53 /* bool */ atIndex:2];
				}
				MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
				d.vertexFunction = [l newFunctionWithName:@"full"];
				d.fragmentFunction = [l newFunctionWithName:@(draws[k][n].f) constantValues:v error:&err];
				for (unsigned i = 0; i < 4; i++) {
					d.colorAttachments[i].pixelFormat = fmt[i];
				}
				id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:d error:&err];
				if (ps != nil) {
					[e setRenderPipelineState:ps];
					[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
				}
				float got[4];
				for (unsigned i = 0; i < 4; i++) {
					/* (one channel: the others read as 0, 0, 1) */
					got[i] = draws[k][n].f[0] != 'c' ? c[i] : fmt[in] == MTLPixelFormatR8Unorm && i != 0 ? i == 3 : want[in][i];
				}
				memcpy(want[out], got, sizeof(got));
				for (unsigned i = 0; i < 4 && draws[k][n].two; i++) {
					want[3][i] = 1 - c[i];
				}
			}
			[e endEncoding];
			[cb commit];
			for (unsigned i = 0; i < 4; i++) {
				const unsigned bpp = fmt[i] == MTLPixelFormatR8Unorm ? 1 : 4;
				const NSUInteger px = sizes[s][0] * sizes[s][1];
				const uint8_t *b = bytes(t[i], bpp).bytes;
				unsigned lost = 0;
				for (NSUInteger x = 0; x < px * bpp; x++) {
					const unsigned ch = bpp == 1 ? 0 : fmt[i] == MTLPixelFormatBGRA8Unorm && x % 4 != 3 ? 2 - x % 4 : x % 4;
					lost += fabsf(b[x] - want[i][ch] * 255) > 1.1f;
				}
				of++;
				if (lost != 0 && wrong++ == 0) {
					say = [NSString stringWithFormat:@"%ux%u, pass %u, attachment %u: %u bytes, the first %02x%02x%02x%02x", sizes[s][0], sizes[s][1], k, i,
					    lost, b[0], b[1], b[2], b[3]];
				}
			}
		}
	}
	result("unwritten: the attachments without an output", wrong, of, say);
}

static NSString *const asked = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct P { uint masking; int wrap; float edge, radius, fade; uint flags; float2 lo, hi; float4 c; };\n"
"struct V { float4 at [[position]]; float2 uv; };\n"
"vertex V corner(uint n [[vertex_id]]) { float2 p = float2(n & 1, n >> 1); return { float4(p * 2 - 1, 0, 1), p }; }\n"
"float inset(constant P &p, float2 uv) { float2 d = max(p.lo - uv, uv - p.hi) + p.radius; float m = max(d.x, d.y);\n"
"    return m > 0 ? length(max(d, 0)) : m; }\n"
"fragment float4 asks(V v [[stage_in]], constant P &p [[buffer(0)]], texture2d<float> t [[texture(0)]]) {\n"
"    constexpr sampler s(filter::linear); float2 uv = v.uv * 1.5 - 0.25; bool out = false;\n"
"    if (p.wrap == 1) uv = clamp(uv, 0.0, 1.0); else if (p.wrap == 3) uv = fract(uv); else if (p.wrap == 2) out = any(uv < 0) || any(uv > 1);\n"
"    float4 c = out ? float4(0) : t.sample(s, uv, level(0)); c *= p.c;\n"
"    if (p.masking != 0) { float d = inset(p, v.uv);\n"
"        if (d > p.radius) return float4(0, 0, 0, 1);\n"
"        if (p.edge > 0) c.rgb = mix(c.rgb, float3(1, 0.5, 0), saturate((d - p.radius + p.edge) / p.edge)); }\n"
"    for (uint i = 0; i < 4; i++) if (p.flags >> i & 1) c[i % 3] = 1 - c[i % 3];\n"
"    if (p.fade < 1) c.rgb *= p.fade; else if (p.fade != 1) c.rgb = c.bgr;\n"
"    if (p.radius >= p.edge && p.masking == 2) c.g = 0.25; return float4(c.rgb, 1); }\n";

/* A function whose parameters say which of its parts run, over and over: the driver makes shaders of only those parts, which have to
 * draw what the first draw did, made before there was one. More kinds of draws than it keeps shaders for, numbers that are none. */
static void
answers(void)
{
	if (only != NULL && strncmp(only, "answers", 7) != 0) {
		return;
	}
	struct P { uint32_t masking; int32_t wrap; float edge, radius, fade; uint32_t flags; float lo[2], hi[2]; float pad[2]; float c[4]; };
	static const struct { uint32_t masking; int32_t wrap; float edge, radius, fade; uint32_t flags; } kinds[] = {
		{ 0, 0, 0, 0, 1, 0 }, { 0, 1, 0, 0, 1, 0 }, { 0, 3, 0, 0, 0.5f, 0 }, { 1, 2, 0, 0.1f, 1, 0 }, { 1, 1, 0.05f, 0.2f, 1, 5 }, { 2, 3, 0.3f, 0.2f, 0.25f, 2 },
		{ 2, 1, 0.1f, 0.2f, 1.5f, 15 }, { 1, 1, NAN, 0.2f, 1, 0 }, { 1, 1, 1e-40f, 0.2f, 1, 0 }, { 1, 1, -1, 0.2f, NAN, 0 }, { 0, -1, 0, 0, 2, 8 },
		{ 1, 2, 0.2f, 0.1f, 0, 1 }, { 2, 2, 0.1f, 0.1f, 1, 9 },
	};
	enum { n = sizeof(kinds) / sizeof(kinds[0]), w = 96, h = 64 };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:asked options:nil error:&err];
	NSString *say = err.localizedDescription ?: @"no pipeline";
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [l newFunctionWithName:@"corner"];
	d.fragmentFunction = [l newFunctionWithName:@"asks"];
	d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	id<MTLTexture> from = tex(MTLPixelFormatRGBA8Unorm, 16, 16, 1), to = tex(MTLPixelFormatRGBA8Unorm, w, h, 5);
	uint32_t px[16 * 16];
	for (unsigned i = 0; i < 16 * 16; i++) {
		px[i] = 0xff000000u | (i % 16 * 16) | (i / 16 * 16) << 8 | (i * 37 % 256) << 16;
	}
	[from replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px bytesPerRow:64];
	NSMutableArray<NSData *> *first = [NSMutableArray array];
	unsigned wrong = ps == nil || d.fragmentFunction == nil, of = wrong;       /* (no function: a pipeline that draws nothing) */
	for (unsigned round = 0; round < 3 && ps != nil; round++) {
		for (unsigned k = 0; k < n; k++) {
			struct P p = { kinds[k].masking, kinds[k].wrap, kinds[k].edge, kinds[k].radius, kinds[k].fade, kinds[k].flags, { 0.1f, 0.1f }, { 0.9f, 0.9f }, { 0 },
				{ 1, 0.9f, 0.8f, 1 } };
			/* (the second round: draws enough for its own shader, with other numbers and the same answers) */
			for (unsigned i = 0; i < (round == 1 ? 24 : 1); i++) {
				struct P now = p;
				now.c[0] = round == 1 && i < 23 ? i / 24.0f : 1;
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(to, (MTLClearColor){ 0, 0, 1, 1 })];
				[e setRenderPipelineState:ps];
				[e setFragmentBytes:&now length:sizeof(now) atIndex:0];
				[e setFragmentTexture:from atIndex:0];
				[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
				[e endEncoding];
				[cb commit];
			}
			NSData *got = [bytes(to, 4) copy];
			if (round == 0) {
				[first addObject:got];
				continue;
			}
			of++;
			if (![got isEqualToData:first[k]] && wrong++ == 0) {
				const uint8_t *a = got.bytes, *b = first[k].bytes;
				unsigned at = 0, many = 0, most = 0;
				for (unsigned x = w * h * 4; x-- > 0;) {
					if (a[x] != b[x]) {
						at = x;
						many++;
						most = MAX(most, (unsigned)abs(a[x] - b[x]));
					}
				}
				say = [NSString stringWithFormat:@"kind %u, round %u: %u bytes, by up to %u, the first at %u,%u channel %u: %u for %u", k, round, many, most,
				    at / 4 % w, at / 4 / w, at % 4, a[at], b[at]];
			}
		}
		usleep(300000);         /* (the driver's shaders are made in a thread) */
	}
	result("answers: shaders of only the parts that run", wrong, of, say);
}

/*
 * A buffer on the program's own memory, which the program takes back as soon as the work is done, with the buffer still there; and
 * another thread that gives the GPU work meanwhile. (The commits of the other looked at that memory, too: WebKit's GPU process died.)
 */
static void
borrowed(void)
{
	if (only != NULL && strncmp(only, "borrowed", 8) != 0) {
		return;
	}
	enum { size = 65536, times = 600 };
	__block atomic_bool stop = false;
	dispatch_group_t other = dispatch_group_create();
	dispatch_group_async(other, dispatch_get_global_queue(0, 0), ^{
		id<MTLCommandQueue> q2 = [dev newCommandQueue];
		id<MTLTexture> t = tex(MTLPixelFormatBGRA8Unorm, 32, 32, 5);
		while (!atomic_load(&stop)) {
			@autoreleasepool {
				id<MTLCommandBuffer> cb = [q2 commandBuffer];
				[[cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 1, 0, 1 })] endEncoding];
				[cb commit];
				[cb waitUntilCompleted];
			}
		}
	});
	id<MTLBuffer> to = [dev newBufferWithLength:size options:0];
	unsigned wrong = 0;
	for (unsigned n = 0; n < times; n++) {
		@autoreleasepool {
			uint8_t *const p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
			id<MTLBuffer> b = [dev newBufferWithBytesNoCopy:p length:size options:0 deallocator:nil];
			memset(p, (int)(n & 0xff), size);
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
			[e copyFromBuffer:b sourceOffset:0 toBuffer:to destinationOffset:0 size:size];
			[e endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			munmap(p, size);
			usleep(200);
			const uint8_t *const got = to.contents;
			for (unsigned i = 0; i < size; i += 4096) {
				if (got[i] != (n & 0xff)) {
					wrong++;
					break;
				}
			}
			b = nil;
		}
	}
	atomic_store(&stop, true);
	dispatch_group_wait(other, DISPATCH_TIME_FOREVER);
	result("borrowed: memory taken back after the work", wrong, times, @"");
}

/* a colour cleared to and the same colour drawn are the same bits */
static void
rounding(void)
{
	if (only != NULL && strncmp(only, "rounding", 8) != 0) {
		return;
	}
	enum { n = 101 };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:evenly options:nil error:&err];
	id<MTLBuffer> v = [dev newBufferWithLength:n * 4 options:0];
	for (unsigned k = 0; k < n; k++) {
		((float *)v.contents)[k] = k / 100.0f;
	}
	static const struct { unsigned format, bytes; const char *name; } f[] = {
		{ 10, 1, "R8Unorm" }, { 12, 1, "R8Snorm" }, { 20, 2, "R16Unorm" }, { 22, 2, "R16Snorm" }, { 25, 2, "R16Float" }, { 30, 2, "RG8Unorm" },
		{ 40, 2, "B5G6R5" }, { 41, 2, "A1BGR5" }, { 42, 2, "ABGR4" }, { 43, 2, "BGR5A1" }, { 60, 4, "RG16Unorm" }, { 65, 4, "RG16Float" },
		{ 70, 4, "RGBA8" }, { 71, 4, "RGBA8 sRGB" }, { 72, 4, "RGBA8Snorm" }, { 80, 4, "BGRA8" }, { 81, 4, "BGRA8 sRGB" }, { 90, 4, "RGB10A2" },
		{ 92, 4, "RG11B10Float" }, { 94, 4, "BGR10A2" }, { 110, 8, "RGBA16Unorm" }, { 112, 8, "RGBA16Snorm" }, { 115, 8, "RGBA16Float" },
	};
	for (unsigned i = 0; i < sizeof(f) / sizeof(f[0]); i++) {
		MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
		d.vertexFunction = [l newFunctionWithName:@"full"];
		d.fragmentFunction = [l newFunctionWithName:@"row"];
		d.colorAttachments[0].pixelFormat = f[i].format;
		id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
		id<MTLTexture> drawn = tex(f[i].format, n, 1, 5), one[n];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		for (unsigned k = 0; k < n; k++) {
			const float a = k / 100.0f;
			one[k] = tex(f[i].format, 4, 4, 5);
			[[cb renderCommandEncoderWithDescriptor:pass(one[k], (MTLClearColor){ a, 1 - a, a * 0.5f, a })] endEncoding];
		}
		id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(drawn, (MTLClearColor){ 0 })];
		[e setRenderPipelineState:p];
		[e setFragmentBuffer:v offset:0 atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		[e endEncoding];
		[cb commit];
		NSData *const row = [NSData dataWithData:bytes(drawn, f[i].bytes)];
		unsigned wrong = 0;
		NSString *say = @"";
		for (unsigned k = 0; k < n; k++) {
			uint64_t a = 0, b = 0;
			memcpy(&a, bytes(one[k], f[i].bytes).bytes, f[i].bytes);
			memcpy(&b, (const uint8_t *)row.bytes + k * f[i].bytes, f[i].bytes);
			if (a != b && wrong++ == 0) {
				say = [NSString stringWithFormat:@"%.2f cleared %llx, drawn %llx", k / 100.0f, a, b];
			}
		}
		result([NSString stringWithFormat:@"rounding: %s", f[i].name].UTF8String, wrong, n, say);
	}
}

/*
 * A surface the GPU clears, then written by the processor inside a lock: the processor's pixels stay (xnu 2039). Alone after some
 * work of the GPU's; and with another thread that keeps the GPU busy with small work of its own, as the two halves of WebKit do.
 */
static void
locks(void)
{
	if (only != NULL && strncmp(only, "locks", 5) != 0) {
		return;
	}
	id<MTLTexture> large = tex(MTLPixelFormatRGBA8Unorm, 2048, 2048, 5);
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:evenly options:nil error:&err];
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [l newFunctionWithName:@"full"];
	pd.fragmentFunction = [l newFunctionWithName:@"row"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
	id<MTLRenderPipelineState> fill = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
	id<MTLBuffer> zeros = [dev newBufferWithLength:8192 options:0];
	static const unsigned sizes[] = { 2, 32, 300, 1200, 2, 32 };
	for (unsigned k = 0; k < 6; k++) {
		const unsigned w = sizes[k], times = k < 4 ? 24 : 400;
		__block atomic_bool stop = false;
		dispatch_group_t other = dispatch_group_create();
		if (k >= 4) {
			dispatch_group_async(other, dispatch_get_global_queue(0, 0), ^{
				id<MTLCommandQueue> q2 = [dev newCommandQueue];
				id<MTLTexture> t = tex(MTLPixelFormatBGRA8Unorm, 32, 32, 5), u = tex(MTLPixelFormatBGRA8Unorm, 32, 32, 5);
				for (unsigned n = 0; !atomic_load(&stop); n++) {
					@autoreleasepool {
						id<MTLCommandBuffer> cb = [q2 commandBuffer];
						/* (written after it was read: the driver sends some of its work on its own, before the rest) */
						for (unsigned i = 0; i < 4; i++) {
							id<MTLTexture> from = i & 1 ? u : t, to = i & 1 ? t : u;
							[[cb renderCommandEncoderWithDescriptor:pass(from, (MTLClearColor){ n % 7 * 0.1, 0, 0, 1 })] endEncoding];
							id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
							[b copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(32, 32, 1)
							    toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
							[b endEncoding];
						}
						[cb commit];
						[cb waitUntilCompleted];
						usleep(n % 5 * 100);
					}
				}
			});
		}
		unsigned wrong = 0;
		double waited = 0;
		NSString *say = @"";
		for (unsigned n = 0; n < times; n++) {
			@autoreleasepool {
				IOSurfaceRef sf = IOSurfaceCreate((__bridge CFDictionaryRef)@{ @"IOSurfaceWidth": @(w), @"IOSurfaceHeight": @(w),
				    @"IOSurfaceBytesPerElement": @4, @"IOSurfacePixelFormat": @((unsigned)'BGRA') });
				MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:w mipmapped:NO];
				d.usage = 5;
				id<MTLTexture> t = [dev newTextureWithDescriptor:d iosurface:sf plane:0];
				id<MTLCommandBuffer> cb = [q commandBuffer];
				for (unsigned i = 0; i < 4 && k < 4; i++) {
					[[cb renderCommandEncoderWithDescriptor:pass(large, (MTLClearColor){ i * 0.25, 0, 0, 1 })] endEncoding];
				}
				MTLRenderPassDescriptor *p = pass(t, (MTLClearColor){ 0, 0, 0, 0 });
				p.colorAttachments[0].loadAction = n & 1 ? MTLLoadActionClear : MTLLoadActionLoad;
				id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
				if ((n & 1) == 0) {             /* (cleared with a draw, as CoreGraphics does it: through the colour cache) */
					[e setRenderPipelineState:fill];
					[e setFragmentBuffer:zeros offset:0 atIndex:0];
					[e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
				}
				[e endEncoding];
				[cb commit];
				[cb waitUntilScheduled];
				const double t0 = CFAbsoluteTimeGetCurrent();
				IOSurfaceLock(sf, 0, NULL);
				waited += (CFAbsoluteTimeGetCurrent() - t0) * 1e3;
				uint8_t *const at = IOSurfaceGetBaseAddress(sf);
				const size_t row = IOSurfaceGetBytesPerRow(sf);
				for (unsigned y = 0; y < w; y++) {
					memset(at + y * row, 0x55, w * 4);
				}
				IOSurfaceUnlock(sf, 0, NULL);
				if (k >= 4) {
					usleep(n % 4 * 300);
				}
				[cb waitUntilCompleted];
				const uint32_t *const px = bytes(t, 4).bytes;
				unsigned lost = 0;
				for (unsigned i = 0; i < w * w; i++) {
					lost += px[i] != 0x55555555;
				}
				if (lost && wrong++ == 0) {
					say = [NSString stringWithFormat:@"%u: %u pixels are the GPU's", n, lost];
				}
				CFRelease(sf);
			}
		}
		atomic_store(&stop, true);
		dispatch_group_wait(other, DISPATCH_TIME_FOREVER);
		result([NSString stringWithFormat:@"locks: %ux%u%s, %.2f ms each", w, w, k < 4 ? "" : " beside others", waited / times].UTF8String, wrong,
		    times, say);
	}
}

static NSString *const seen_as = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void one(texture2d<float> t [[texture(0)]], texture2d<uint> u [[texture(1)]], device float4 *o [[buffer(0)]], uint2 i [[thread_position_in_grid]]) {"
" o[0] = t.read(uint2(9, 5)) * 255; o[1] = float4(u.read(uint2(9, 5)).xxxx >> uint4(0, 8, 16, 24) & 255); }\n";

/* a texture seen in another format of the same size: its bytes are read, and drawn, as that */
static void
views(void)
{
	if (only != NULL && strncmp(only, "views", 5) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:seen_as options:nil error:&err];
	id<MTLComputePipelineState> one = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"one"] error:&err];
	for (unsigned way = 0; way < 4; way++) {                /* small and large (it would be compressed), drawn as itself or as the view */
		const unsigned w = way & 1 ? 256 : 32, first = way & 2 ? 80 : 70;
		id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, w, w, 1 | 4 | 16);
		id<MTLTexture> v = [(id)t newTextureViewWithPixelFormat:80], u = [(id)t newTextureViewWithPixelFormat:53 /* R32Uint */];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		[[cb renderCommandEncoderWithDescriptor:pass(first == 80 ? v : t, (MTLClearColor){ 0.2, 0.4, 0.6, 0.8 })] endEncoding];
		id<MTLBuffer> out[2];
		for (unsigned k = 0; k < 2; k++) {
			out[k] = [dev newBufferWithLength:32 options:0];
			id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
			[c setComputePipelineState:one];
			[c setTexture:k ? v : t atIndex:0];
			[c setTexture:u atIndex:1];
			[c setBuffer:out[k] offset:0 atIndex:0];
			[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
			[c endEncoding];
		}
		[cb commit];
		[cb waitUntilCompleted];
		unsigned wrong = 0;
		NSString *say = @"";
		for (unsigned i = 0; i < 16; i++) {
			const unsigned k = i / 8, c = i % 4, turned = (first == 80) != (i % 8 < 4 && k), at = turned && c < 3 ? 2 - c : c;
			const float want = 51 * (at + 1), got = ((const float *)out[k].contents)[i % 8];
			if (fabsf(got - want) > 0.6f && wrong++ == 0) {
				say = [NSString stringWithFormat:@"%u: %f, not %f", i, got, want];
			}
		}
		char name[64];
		snprintf(name, sizeof(name), "views: %ux%u, drawn as %u", w, w, first);
		result(name, wrong, 16, say);
	}
}

static NSString *const exported = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"vertex float4 whole(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
"struct S { float4 c [[color(0)]]; float d [[depth(any)]]; uint s [[stencil]]; };\n"
"fragment S put(float4 p [[position]], constant float &x [[buffer(0)]]) { return { float4(0.25), p.x / 256, (uint(p.x) * 7 + uint(p.y) * 31) & 255 }; }\n";

/* a fragment function that gives the stencil value itself */
static void
stencil_out(void)
{
	if (only != NULL && strncmp(only, "stencil", 7) != 0) {
		return;
	}
	enum { w = 64, h = 40 };
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:exported options:nil error:&err];
	id<MTLTexture> t = tex(260, w, h, 7), col = tex(MTLPixelFormatRGBA32Float, w, h, 7);
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [l newFunctionWithName:@"whole"];
	d.fragmentFunction = [l newFunctionWithName:@"put"];
	d.colorAttachments[0].pixelFormat = col.pixelFormat;
	d.colorAttachments[0].blendingEnabled = YES;            /* one more each time it is drawn */
	d.colorAttachments[0].sourceRGBBlendFactor = d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
	[(id)d setValue:@260 forKey:@"depthAttachmentPixelFormat"];
	[(id)d setValue:@260 forKey:@"stencilAttachmentPixelFormat"];
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	MTLDepthStencilDescriptor *z = [MTLDepthStencilDescriptor new];
	z.depthCompareFunction = 1;                              /* Less */
	z.depthWriteEnabled = YES;
	MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
	sd.depthStencilPassOperation = 2;                       /* Replace */
	z.frontFaceStencil = z.backFaceStencil = sd;
	id<MTLDepthStencilState> zs = [dev newDepthStencilStateWithDescriptor:z];
	MTLRenderPassDescriptor *rp = pass(col, (MTLClearColor){ 0, 0, 0, 0 });
	rp.depthAttachment.texture = rp.stencilAttachment.texture = t;
	rp.depthAttachment.loadAction = rp.stencilAttachment.loadAction = MTLLoadActionClear;
	rp.depthAttachment.storeAction = rp.stencilAttachment.storeAction = MTLStoreActionStore;
	rp.depthAttachment.clearDepth = 0.125;                  /* passes where p.x < 32 */
	rp.stencilAttachment.clearStencil = 170;
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
	const float x = 0;
	[e setRenderPipelineState:p];
	[e setDepthStencilState:zs];
	[e setFragmentBytes:&x length:4 atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	id<MTLBuffer> s2 = [dev newBufferWithLength:w * h options:0], z2 = [dev newBufferWithLength:w * h * 4 options:0];
	id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
	for (unsigned k = 1; k < 3; k++) {
		const unsigned row = w * (k == 1 ? 4 : 1);
		[b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:k == 1 ? z2 : s2
		    destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * h options:k];
	}
	[b endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	const float (*px)[4] = bytes(col, 16).bytes;
	unsigned wrong[3] = { 0 };
	NSString *say[3] = { @"", @"", @"" };
	for (unsigned i = 0; i < w * h; i++) {
		const bool in = i % w < 32;
		const float want[3] = { in ? (i % w * 7 + i / w * 31) & 255 : 170, in ? (i % w + 0.5f) / 256 : 0.125f, in ? 0.25f : 0 };
		const float got[3] = { ((const uint8_t *)s2.contents)[i], ((const float *)z2.contents)[i], px[i][0] };
		for (unsigned k = 0; k < 3; k++) {
			if (fabsf(got[k] - want[k]) > 1e-4f && wrong[k]++ == 0) {
				say[k] = [NSString stringWithFormat:@"%u, %u: %f, not %f", i % w, i / w, got[k], want[k]];
			}
		}
	}
	result("stencil: from the fragment function", wrong[0], w * h, say[0]);
	result("stencil: the depth with it", wrong[1], w * h, say[1]);
	result("stencil: the colour with it, once", wrong[2], w * h, say[2]);
}

static NSString *const looked = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void look(texture2d<uint> s [[texture(0)]], depth2d<float> d [[texture(1)]], device float2 *o [[buffer(0)]], constant uint &both [[buffer(1)]], uint2 i [[thread_position_in_grid]]) {"
" o[i.y * s.get_width() + i.x] = float2(s.read(i).x, both ? d.read(i) : 0.0f); }\n";

/* depth and stencil of one texture, each copied on its own */
static void
aspects(void)
{
	if (only != NULL && strncmp(only, "aspects", 7) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:looked options:nil error:&err];
	id<MTLComputePipelineState> look = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"look"] error:&err];
	enum { w = 37, h = 21, row = 48 };
	for (unsigned way = 0; way < 2; way++) {
		const MTLPixelFormat f = way ? 253 : 260;       /* Stencil8, Depth32Float_Stencil8 */
		id<MTLTexture> t = tex(f, w, h, 7);
		id<MTLBuffer> s = [dev newBufferWithLength:row * h options:0], z = [dev newBufferWithLength:row * 4 * h options:0];
		id<MTLBuffer> s2 = [dev newBufferWithLength:row * h options:0], z2 = [dev newBufferWithLength:row * 4 * h options:0];
		for (unsigned i = 0; i < row * h; i++) {
			((uint8_t *)s.contents)[i] = (uint8_t)(i * 7 + 1);
			((float *)z.contents)[i] = (float)(i % 251) / 251;
		}
		MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
		if (!way) {
			p.depthAttachment.texture = t;
			p.depthAttachment.loadAction = MTLLoadActionClear;
			p.depthAttachment.storeAction = MTLStoreActionStore;
			p.depthAttachment.clearDepth = 0.25;
		}
		p.stencilAttachment.texture = t;
		p.stencilAttachment.loadAction = MTLLoadActionClear;
		p.stencilAttachment.storeAction = MTLStoreActionStore;
		p.stencilAttachment.clearStencil = 77;
		id<MTLCommandBuffer> cb = [q commandBuffer];
		[[cb renderCommandEncoderWithDescriptor:p] endEncoding];
		id b = [cb blitCommandEncoder];
		const MTLSize half = MTLSizeMake(w, 10, 1), whole = MTLSizeMake(w, h, 1);
		[b copyFromBuffer:s sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * h sourceSize:half toTexture:t destinationSlice:0
		    destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0) options:way ? 0 : 2];
		if (!way) {
			[b copyFromBuffer:z sourceOffset:row * 4 * 5 sourceBytesPerRow:row * 4 sourceBytesPerImage:row * 4 * h sourceSize:half toTexture:t
			    destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 5, 0) options:1];
			[b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:whole toBuffer:z2 destinationOffset:0
			    destinationBytesPerRow:row * 4 destinationBytesPerImage:row * 4 * h options:1];
		}
		[b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:whole toBuffer:s2 destinationOffset:0
		    destinationBytesPerRow:row destinationBytesPerImage:row * h options:way ? 0 : 2];
		[b endEncoding];
		id<MTLBuffer> seen = [dev newBufferWithLength:w * h * 8 options:0];
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		const uint32_t both = !way;
		[c setComputePipelineState:look];
		[c setTexture:way ? t : [(id)t newTextureViewWithPixelFormat:261 /* X32_Stencil8 */] atIndex:0];
		[c setTexture:way ? tex(252, w, h, 5) : t atIndex:1];
		[c setBuffer:seen offset:0 atIndex:0];
		[c setBytes:&both length:4 atIndex:1];
		[c dispatchThreadgroups:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		unsigned wrong[3] = { 0, 0, 0 };
		NSString *say[3] = { @"", @"", @"" };
		for (unsigned y = 0; y < h; y++) {
			for (unsigned x = 0; x < w; x++) {
				const unsigned i = y * row + x;
				const uint8_t want = y < 10 ? ((uint8_t *)s.contents)[i] : 77, got = ((uint8_t *)s2.contents)[i];
				const float zw = y >= 5 && y < 15 ? ((float *)z.contents)[i] : 0.25f, zg = ((float *)z2.contents)[i];
				if (got != want && wrong[0]++ == 0) {
					say[0] = [NSString stringWithFormat:@"%u, %u: %u, not %u", x, y, got, want];
				}
				const float *const s3 = (const float *)seen.contents + (y * w + x) * 2;
				if ((s3[0] != want || (!way && fabsf(s3[1] - zw) > 1e-6f)) && wrong[2]++ == 0) {
					say[2] = [NSString stringWithFormat:@"%u, %u: %f %f, not %u %f", x, y, s3[0], s3[1], want, zw];
				}
				if (!way && fabsf(zg - zw) > 1e-6f && wrong[1]++ == 0) {
					say[1] = [NSString stringWithFormat:@"%u, %u: %f, not %f", x, y, zg, zw];
				}
			}
		}
		result(way ? "aspects: stencil alone" : "aspects: stencil beside depth", wrong[0], w * h, say[0]);
		result(way ? "aspects: stencil alone, read by a kernel" : "aspects: both, read by a kernel", wrong[2], w * h, say[2]);
		if (!way) {
			result("aspects: depth beside stencil", wrong[1], w * h, say[1]);
		}
	}
}

static NSString *const emitted = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct I { float2 a [[attribute(0)]]; uint b [[attribute(1)]]; float4 c [[attribute(2)]]; };\n"
"struct P { float4 p [[position]]; float size [[point_size]]; float4 c [[flat]]; };\n"
"struct K { uint first, count, base; };\n"
"__attribute__((noinline)) float2 part(float2 a) { return a * 2 - a; }\n"
"vertex void emit(I i [[stage_in]], uint v [[vertex_id]], uint n [[instance_id]], device float4 *o [[buffer(3)]], constant K &k [[buffer(4)]]) {"
" o[(n - k.base) * k.count + v - k.first] = float4(i.a.x + part(i.a).y, i.b, i.c.z * 255, v * 1000 + n); }\n"
"vertex P spots(uint i [[vertex_id]], const device float4 *o [[buffer(0)]], constant float &row [[buffer(1)]]) {"
" return { float4((i + 0.5) / 16 - 1, 1 - (row + 0.5) / 16, 0, 1), 1, o[i] }; }\n"
"fragment float4 same(P p [[stage_in]]) { return p.c; }\n";

/* a pipeline that rasterizes nothing and whose vertex function writes to a buffer (transform feedback) */
static void
feedback(void)
{
	if (only != NULL && strncmp(only, "feedback", 8) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:emitted options:nil error:&err];
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 32, 32, 7);
	MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
	vd.attributes[0].format = MTLVertexFormatFloat2;
	vd.attributes[0].offset = 4;
	vd.attributes[1].format = 13;                   /* UShort2, of which the function takes one */
	vd.attributes[1].offset = 12;
	vd.attributes[2].format = 9;                      /* UChar4Normalized */
	vd.attributes[2].bufferIndex = 1;
	vd.layouts[0].stride = 16;
	vd.layouts[1].stride = 4;
	vd.layouts[1].stepFunction = MTLVertexStepFunctionPerInstance;
	d.vertexFunction = [l newFunctionWithName:@"emit"];
	d.vertexDescriptor = vd;
	[(id)d setValue:@NO forKey:@"rasterizationEnabled"];
	d.colorAttachments[0].pixelFormat = t.pixelFormat;
	id<MTLRenderPipelineState> emit = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [l newFunctionWithName:@"spots"];
	d.fragmentFunction = [l newFunctionWithName:@"same"];
	d.colorAttachments[0].pixelFormat = t.pixelFormat;
	id<MTLRenderPipelineState> show = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	enum { first = 5, count = 150, base = 2, instances = 3, all = count * instances };
	struct { float x; float a[2]; uint16_t b[2]; } v[first + count];
	uint8_t c[8][4];
	for (unsigned i = 0; i < first + count; i++) {
		v[i].x = -1;
		v[i].a[0] = i;
		v[i].a[1] = 0.25f;
		v[i].b[0] = (uint16_t)(i * 7);
		v[i].b[1] = 9;
	}
	for (unsigned i = 0; i < 32; i++) {
		c[i / 4][i % 4] = (uint8_t)(i * 3);
	}
	id<MTLBuffer> vb = [dev newBufferWithBytes:v length:sizeof(v) options:0], cb1 = [dev newBufferWithBytes:c length:sizeof(c) options:0];
	id<MTLBuffer> out = [dev newBufferWithLength:(all + 100) * 16 options:0];
	float *o = out.contents;
	for (unsigned i = 0; i < (all + 100) * 4; i++) {
		o[i] = -7;
	}
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 0, 0, 0 })];
	for (unsigned step = 0; step < 3; step++) {             /* what is in the buffer, the vertices that write it, what is in it now */
		if (step == 1) {
			const uint32_t k[3] = { first, count, base };
			[e setRenderPipelineState:emit];
			[e setVertexBuffer:vb offset:0 atIndex:0];
			[e setVertexBuffer:cb1 offset:0 atIndex:1];
			[e setVertexBuffer:out offset:0 atIndex:3];
			[e setVertexBytes:k length:sizeof(k) atIndex:4];
			[(id)e drawPrimitives:MTLPrimitiveTypePoint vertexStart:first vertexCount:count instanceCount:instances baseInstance:base];
			continue;
		}
		const float row = step;
		[e setRenderPipelineState:show];
		[e setVertexBuffer:out offset:0 atIndex:0];
		[e setVertexBytes:&row length:4 atIndex:1];
		[e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:32];
	}
	[e endEncoding];
	[cb commit];
	const float (*px)[4] = bytes(t, 16).bytes;
	unsigned wrong = 0, order = 0;
	NSString *say = @"", *say2 = @"";
	for (unsigned i = 0; i < all + 100; i++) {
		const unsigned n = i / count + base, vi = i % count + first;
		const float want[4] = { vi + 0.25f, vi * 7, (n * 4 + 2) * 3, vi * 1000 + n };
		for (unsigned k = 0; k < 4; k++) {
			const float w = i < all ? want[k] : -7;
			if (fabsf(o[i * 4 + k] - w) > 0.01f && wrong++ == 0) {
				say = [NSString stringWithFormat:@"%u.%u: %f, not %f", i, k, o[i * 4 + k], w];
			}
			for (unsigned r = 0; r < 3 && i < 32; r += 2) {
				const float g = px[r * 32 + i][k], x = r ? w : -7;
				if (fabsf(g - x) > 0.01f && order++ == 0) {
					say2 = [NSString stringWithFormat:@"draw %u, vertex %u: %f, not %f", r, i, g, x];
				}
			}
		}
	}
	result("feedback: what the vertices write", wrong, (all + 100) * 4, say);
	result("feedback: draws before and after it", order, 256, say2);
	static const uint8_t runs[5][7] = { { 0, 1, 2, 3, 4, 5, 6 }, { 0, 0, 2, 2, 4, 4, 6 }, { 0, 0, 2, 3, 4, 5, 6 }, { 0, 0, 0, 3, 3, 3, 6 }, { 0, 0, 0, 3, 4, 5, 6 } };
	wrong = 0;
	say = @"";
	cb = [q commandBuffer];
	e = [cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 0, 0, 0, 0 })];
	[e setRenderPipelineState:emit];
	[e setVertexBuffer:vb offset:0 atIndex:0];
	[e setVertexBuffer:cb1 offset:0 atIndex:1];
	for (unsigned i = 0; i < 35 * 8 * 4; i++) {
		o[i] = -7;
	}
	for (unsigned i = 0; i < 35; i++) {                     /* each primitive type with 0 to 6 vertices */
		const uint32_t k[3] = { 0, i % 7, 0 };
		[e setVertexBuffer:out offset:i * 8 * 16 atIndex:3];
		[e setVertexBytes:k length:sizeof(k) atIndex:4];
		if (i % 7 != 0) {
			[e drawPrimitives:(MTLPrimitiveType)(i / 7) vertexStart:0 vertexCount:i % 7];
		}
	}
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	for (unsigned i = 0; i < 35 * 8; i++) {
		const bool ran = i % 8 < runs[i / 56][i / 8 % 7];
		if ((o[i * 4] != -7) != ran && wrong++ == 0) {
			say = [NSString stringWithFormat:@"type %u, %u vertices, number %u: %f", i / 56, i / 8 % 7, i % 8, o[i * 4]];
		}
	}
	result("feedback: only whole primitives", wrong, 35 * 8, say);
}

static NSString *const layered = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void solid(texture3d<float> t [[texture(0)]], device float *o [[buffer(0)]], uint3 i [[thread_position_in_grid]]) {"
" uint w = t.get_width(), h = t.get_height(); o[(i.z * h + i.y) * w + i.x] = t.read(i).x * 255; }\n"
"kernel void sheets(texture2d_array<float> t [[texture(0)]], device float *o [[buffer(0)]], uint3 i [[thread_position_in_grid]]) {"
" uint w = t.get_width(), h = t.get_height(); o[(i.z * h + i.y) * w + i.x] = t.read(i.xy, i.z).x * 255; }\n"
"kernel void solid_s(texture3d<float> t [[texture(0)]], device float *o [[buffer(0)]], uint3 i [[thread_position_in_grid]]) {"
" constexpr sampler s(filter::nearest); float3 z = float3(t.get_width(), t.get_height(), t.get_depth());"
" o[(i.z * uint(z.y) + i.y) * uint(z.x) + i.x] = t.sample(s, (float3(i) + 0.5) / z, level(0)).x * 255; }\n"
"kernel void sheets_s(texture2d_array<float> t [[texture(0)]], device float *o [[buffer(0)]], uint3 i [[thread_position_in_grid]]) {"
" constexpr sampler s(filter::nearest); float2 z = float2(t.get_width(), t.get_height());"
" o[(i.z * uint(z.y) + i.y) * uint(z.x) + i.x] = t.sample(s, (float2(i.xy) + 0.5) / z, i.z, level(0)).x * 255; }\n"
"kernel void deep(texture3d<float> t [[texture(0)]], device float *o [[buffer(0)]], constant uint &l [[buffer(1)]], uint3 i [[thread_position_in_grid]]) {"
" uint w = t.get_width(l), h = t.get_height(l); o[(i.z * h + i.y) * w + i.x] = t.read(i, l).x * 255; }\n"
"kernel void stack(texture2d_array<float> t [[texture(0)]], device float *o [[buffer(0)]], constant uint &l [[buffer(1)]], uint3 i [[thread_position_in_grid]]) {"
" uint w = t.get_width(l), h = t.get_height(l); o[(i.z * h + i.y) * w + i.x] = t.read(i.xy, i.z, l).x * 255; }\n";

/* every level of textures with layers: written by the CPU, copied by the GPU, read by a kernel */
static void
levels(void)
{
	if (only != NULL && strncmp(only, "levels", 6) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:layered options:nil error:&err];
	static const unsigned sizes[][3] = { { 2, 2, 2 }, { 5, 3, 7 }, { 16, 16, 16 }, { 37, 21, 6 }, { 128, 64, 9 } };
	static const struct { unsigned format, bytes; const char *name; } formats[] = { { 10, 1, "R8" }, { 30, 2, "RG8" }, { 70, 4, "RGBA8" }, { 55, 4, "R32F" }, { 125, 16, "RGBA32F" } };
	for (unsigned c = 0; c < 2 * 5 * 5; c++) {
		const unsigned solid = c / 25, *z = sizes[c / 5 % 5], f = c % 5, bytes = formats[f].bytes;
		char name[96];
		snprintf(name, sizeof(name), "levels: %s %s %ux%ux%u", solid ? "3D" : "array", formats[f].name, z[0], z[1], z[2]);
		if (!wanted(name)) {
			continue;
		}
		id<MTLComputePipelineState> read = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:solid ? @"deep" : @"stack"] error:&err];
		MTLTextureDescriptor *d = [MTLTextureDescriptor new];
		d.pixelFormat = formats[f].format;
		d.textureType = solid ? MTLTextureType3D : MTLTextureType2DArray;
		d.width = z[0];
		d.height = z[1];
		d.usage = 5;
		if (solid) {
			d.depth = z[2];
		} else {
			d.arrayLength = z[2];
		}
		unsigned most = MAX(z[0], z[1]), n = 0;
		for (most = solid ? MAX(most, z[2]) : most; most != 0; most >>= 1) {
			n++;
		}
		d.mipmapLevelCount = n;
		id<MTLTexture> t[2] = { [dev newTextureWithDescriptor:d], [dev newTextureWithDescriptor:d] };
		id<MTLCommandBuffer> cb = [q commandBuffer];
		NSMutableArray *outs = [NSMutableArray array];
		for (unsigned pass = 0; pass < 2; pass++) {
			for (uint32_t v = 0; v < n; v++) {
				const unsigned w = MAX(z[0] >> v, 1u), h = MAX(z[1] >> v, 1u), deep = solid ? MAX(z[2] >> v, 1u) : z[2];
				if (pass == 0) {
					NSMutableData *data = [NSMutableData dataWithLength:w * h * deep * bytes];
					for (unsigned i = 0; i < w * h * deep; i++) {
						const unsigned x = (i * 3 + v * 50 + i / (w * h) * 20) % 251 + 1;
						const float fx = x / 255.0f;
						if (f >= 3) {
							memcpy((uint8_t *)data.mutableBytes + i * bytes, &fx, 4);
						} else {
							((uint8_t *)data.mutableBytes)[i * bytes] = (uint8_t)x;
						}
					}
					for (unsigned i = 0; i < (solid ? 1 : deep); i++) {
						[t[0] replaceRegion:MTLRegionMake3D(0, 0, 0, w, h, solid ? deep : 1) mipmapLevel:v slice:i
						    withBytes:(const uint8_t *)data.bytes + i * w * h * bytes bytesPerRow:w * bytes bytesPerImage:w * h * bytes];
					}
				}
				id<MTLBuffer> out = [dev newBufferWithLength:w * h * deep * 4 options:0];
				[outs addObject:out];
				if (pass == 1 && v == 0) {
					id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
					[(id)e copyFromTexture:t[0] toTexture:t[1]];
					[e endEncoding];
				}
				id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
				[e setComputePipelineState:read];
				[e setTexture:t[pass] atIndex:0];
				[e setBuffer:out offset:0 atIndex:0];
				[e setBytes:&v length:4 atIndex:1];
				[e dispatchThreadgroups:MTLSizeMake(w, h, deep) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
				[e endEncoding];
			}
		}
		[cb commit];
		[cb waitUntilCompleted];
		unsigned wrong = 0, all = 0;
		NSString *say = @"";
		for (unsigned k = 0; k < outs.count; k++) {
			const unsigned v = k % n, w = MAX(z[0] >> v, 1u), h = MAX(z[1] >> v, 1u);
			id<MTLBuffer> out = outs[k];
			const float *got = out.contents;
			for (unsigned i = 0; i < out.length / 4; i++, all++) {
				const unsigned x = (i * 3 + v * 50 + i / (w * h) * 20) % 251 + 1;
				if (fabsf(got[i] - x) > 0.02f && wrong++ == 0) {
					say = [NSString stringWithFormat:@"%s level %u, %u,%u,%u: %.2f, not %u", k < n ? "written" : "copied", v, i % w, i / w % h, i / (w * h), got[i], x];
				}
			}
		}
		result(name, wrong, all, say);
	}
}

/* textures of several layers: filled by the CPU a layer at a time or at once, from a buffer, from another texture; read by a kernel */
static void
layers(void)
{
	if (only != NULL && strncmp(only, "layers", 6) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:layered options:nil error:&err];
	static const unsigned sizes[][3] = { { 2, 2, 2 }, { 3, 3, 3 }, { 4, 4, 1 }, { 8, 8, 4 }, { 37, 21, 3 }, { 64, 64, 5 } };
	static const char *const ways[] = { "a layer at a time", "at once", "from a buffer", "from a buffer, a layer at a time", "from a texture", "from a texture, a layer at a time", "a whole texture" };
	for (unsigned solid = 0; solid < 2; solid++) {
		id<MTLComputePipelineState> read[2];
		for (unsigned k = 0; k < 2; k++) {
			read[k] = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@[ @"sheets", @"sheets_s", @"solid", @"solid_s" ][solid * 2 + k]] error:&err];
		}
		for (unsigned z = 0; z < sizeof(sizes) / sizeof(sizes[0]); z++) {
			for (unsigned way = 0; way < 7; way++) {
				const unsigned w = sizes[z][0], h = sizes[z][1], n = sizes[z][2], row = w * 4 + 12, image = row * (h + 1);
				char name[96];
				snprintf(name, sizeof(name), "layers: %s %ux%ux%u, %s", solid ? "3D" : "array", w, h, n, ways[way]);
				if (!wanted(name) || (way == 1 && !solid)) {
					continue;
				}
				NSMutableData *data = [NSMutableData dataWithLength:image * n];
				uint8_t *px = data.mutableBytes;
				memset(px, 0xee, data.length);
				for (unsigned i = 0; i < w * h * n; i++) {
					memset(px + i / (w * h) * image + i / w % h * row + i % w * 4, i % 199 + 1, 4);
				}
				MTLTextureDescriptor *d = [MTLTextureDescriptor new];
				d.pixelFormat = MTLPixelFormatRGBA8Unorm;
				d.textureType = solid ? MTLTextureType3D : MTLTextureType2DArray;
				d.width = w;
				d.height = h;
				d.usage = getenv("LVU") != NULL ? (MTLTextureUsage)atoi(getenv("LVU")) : 5;
				d.mipmapLevelCount = getenv("LVM") != NULL ? (NSUInteger)atoi(getenv("LVM")) : 1;
				if (solid) {
					d.depth = n;
				} else {
					d.arrayLength = n;
				}
				id<MTLTexture> t = [dev newTextureWithDescriptor:d], first = way >= 4 ? [dev newTextureWithDescriptor:d] : t;
				id<MTLBuffer> b = [dev newBufferWithBytes:px length:data.length options:0], out[2];
				id<MTLCommandBuffer> cb = [q commandBuffer];
				const bool once = way == 1 || (solid && way == 2);
				for (unsigned i = 0; i < (once ? 1 : n); i++) {
					const MTLRegion r = MTLRegionMake3D(0, 0, solid ? i : 0, w, h, once ? n : 1);
					if (way < 2 || way >= 4) {
						[first replaceRegion:r mipmapLevel:0 slice:solid ? 0 : i withBytes:px + i * image bytesPerRow:row bytesPerImage:image];
					} else {
						id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
						[e copyFromBuffer:b sourceOffset:i * image sourceBytesPerRow:row sourceBytesPerImage:image sourceSize:r.size toTexture:first
						    destinationSlice:solid ? 0 : i destinationLevel:0 destinationOrigin:r.origin];
						[e endEncoding];
					}
				}
				for (unsigned i = 0; way >= 4 && way < 6 && i < (way == 4 && solid ? 1 : n); i++) {
					id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
					const MTLOrigin at = MTLOriginMake(0, 0, solid ? i : 0);
					[e copyFromTexture:first sourceSlice:solid ? 0 : i sourceLevel:0 sourceOrigin:at sourceSize:MTLSizeMake(w, h, way == 4 && solid ? n : 1)
					    toTexture:t destinationSlice:solid ? 0 : i destinationLevel:0 destinationOrigin:at];
					[e endEncoding];
				}
				if (way == 6) {
					id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
					[(id)e copyFromTexture:first toTexture:t];
					[e endEncoding];
				}
				unsigned wrong = 0;
				NSString *say = @"";
				for (unsigned k = 0; k < 2; k++) {
					out[k] = [dev newBufferWithLength:w * h * n * 4 options:0];
					id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
					[c setComputePipelineState:read[k]];
					[c setTexture:t atIndex:0];
					[c setBuffer:out[k] offset:0 atIndex:0];
					[c dispatchThreadgroups:MTLSizeMake(w, h, n) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
					[c endEncoding];
				}
				[cb commit];
				[cb waitUntilCompleted];
				for (unsigned i = 0; i < w * h * n * 2; i++) {
					const unsigned j = i % (w * h * n);
					const float got = ((const float *)out[i / (w * h * n)].contents)[j];
					if (fabsf(got - (j % 199 + 1)) > 0.01f && wrong++ == 0) {
						say = [NSString stringWithFormat:@"%s %u,%u,%u: %.2f, not %u", i == j ? "read" : "sampled", j % w, j / w % h, j / (w * h), got, j % 199 + 1];
					}
				}
				result(name, wrong, w * h * n * 2, say);
			}
		}
	}
}

/* argument buffers: [[id(n)]] */
static void
argument_buffers(void)
{
	if (only != NULL && strncmp(only, "set", 3) != 0) {
		return;
	}
	NSError *err = nil;
	id<MTLLibrary> l = [(id)dev newLibraryWithSource:sets options:nil error:&err];
	if (l == nil) {
		result("set: shaders", 1, 1, err.localizedDescription);
		return;
	}
	id<MTLFunction> v = [l newFunctionWithName:@"wide"], f = [l newFunctionWithName:@"all"], many = [l newFunctionWithName:@"four"];
	id<MTLArgumentEncoder> ve = [v newArgumentEncoderWithBufferIndex:5], fe = [f newArgumentEncoderWithBufferIndex:2], ce = [many newArgumentEncoderWithBufferIndex:1];
	result("set: its length", ve.encodedLength != 64 || fe.encodedLength != 64 || ce.encodedLength != 64, 1,
	    [NSString stringWithFormat:@"%lu %lu %lu", (unsigned long)ve.encodedLength, (unsigned long)fe.encodedLength, (unsigned long)ce.encodedLength]);
	MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
	id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	id<MTLTexture> to = tex(MTLPixelFormatRGBA32Float, 32, 32, 7);
	d.vertexFunction = v;
	d.fragmentFunction = f;
	d.colorAttachments[0].pixelFormat = to.pixelFormat;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	d.fragmentFunction = many;
	id<MTLRenderPipelineState> p4 = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	if (p == nil || p4 == nil || ve == nil || fe == nil) {
		result("set: pipelines", 1, 1, err.localizedDescription);
		return;
	}
	/* 64 numbers: float4(i) at i */
	float n[64][4];
	for (unsigned i = 0; i < 64; i++) {
		n[i][0] = n[i][1] = n[i][2] = n[i][3] = i;
	}
	id<MTLBuffer> nb = [dev newBufferWithBytes:n length:sizeof(n) options:0], sb = [dev newBufferWithLength:4096 options:0];
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, 4, 4, 7);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	[[cb renderCommandEncoderWithDescriptor:pass(t, (MTLClearColor){ 1, 1, 1, 1 })] endEncoding];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(to, (MTLClearColor){ 0, 0, 0, 0 })];
	float want[2];
	for (unsigned k = 0; k < 2; k++) {              /* the left half, the right half: other sets in the same buffer */
		[ve setArgumentBuffer:sb offset:256 * k];
		[ve setBuffer:nb offset:16 * (3 + k) atIndex:0];
		[fe setArgumentBuffer:sb offset:1024 + 256 * k];
		const id<MTLBuffer> two[2] = { nb, nb };
		const NSUInteger off[2] = { 16 * (10 + k), 16 * (20 + k) };
		[fe setBuffer:nb offset:16 * (7 + k) atIndex:0];
		[fe setBuffers:two offsets:off withRange:NSMakeRange(1, 2)];
		[fe setTexture:t atIndex:3];
		[fe setSamplerState:smp atIndex:4];
		*(float *)[fe constantDataAtIndex:5] = 100 + k;
		*(float *)[fe constantDataAtIndex:8] = 1000;
		want[k] = (3 + k + 1) + (7 + k) + (10 + k) + (20 + k + 2) + (100 + k) + 0.5f + 1000;
		const float own[4] = { 0.5f, 0.5f, 0.5f, 0.5f };
		[e setRenderPipelineState:p];
		[e setVertexBuffer:sb offset:256 * k atIndex:5];
		[e setFragmentBuffer:sb offset:1024 + 256 * k atIndex:2];
		[e setFragmentBytes:own length:16 atIndex:0];
		[e setScissorRect:(MTLScissorRect){ 16 * k, 0, 16, 32 }];
		[(id)e useResource:nb usage:1];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e endEncoding];
	[cb commit];
	const float (*px)[4] = bytes(to, 16).bytes;
	unsigned wrong = 0;
	NSString *first = @"";
	for (unsigned i = 0; i < 32 * 32; i++) {
		if (px[i][0] != want[i % 32 / 16] && wrong++ == 0) {
			first = [NSString stringWithFormat:@"%u,%u: %f, not %f", i % 32, i / 32, px[i][0], want[i % 32 / 16]];
		}
	}
	result("set: buffers, a texture, a number", wrong, 32 * 32, first);

	/* an array of textures and one of samplers, looped over */
	cb = [q commandBuffer];
	[ve setArgumentBuffer:sb offset:0];
	[ve setBuffer:nb offset:0 atIndex:0];
	[ce setArgumentBuffer:sb offset:2048];
	for (unsigned i = 0; i < 4; i++) {
		id<MTLTexture> one = tex(MTLPixelFormatRGBA8Unorm, 4, 4, 7);
		[[cb renderCommandEncoderWithDescriptor:pass(one, (MTLClearColor){ (1 << i) / 255., 0, 0, 1 })] endEncoding];
		[ce setTexture:one atIndex:i];
		[ce setSamplerState:smp atIndex:4 + i];
		objc_setAssociatedObject(to, (void *)(uintptr_t)(i + 1), one, OBJC_ASSOCIATION_RETAIN);
	}
	e = [cb renderCommandEncoderWithDescriptor:pass(to, (MTLClearColor){ 0, 0, 0, 0 })];
	[e setRenderPipelineState:p4];
	[e setVertexBuffer:sb offset:0 atIndex:5];
	[e setFragmentBuffer:sb offset:2048 atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	px = bytes(to, 16).bytes;
	result("set: four textures in a loop", fabsf(px[100][0] * 255 - 15) > 0.01f, 1, [NSString stringWithFormat:@"%f, not 15", px[100][0] * 255]);

	/* a kernel's, made from a list */
	MTLArgumentDescriptor *a0 = [MTLArgumentDescriptor argumentDescriptor], *a1 = [MTLArgumentDescriptor argumentDescriptor];
	a0.dataType = a1.dataType = MTLDataTypePointer;
	a1.index = 1;
	id<MTLArgumentEncoder> be = [dev newArgumentEncoderWithArguments:@[ a1, a0 ]];
	uint32_t in[16];
	for (unsigned i = 0; i < 16; i++) {
		in[i] = i + 5;
	}
	id<MTLBuffer> from = [dev newBufferWithBytes:in length:64 options:0], out = [dev newBufferWithLength:128 options:0];
	[be setArgumentBuffer:sb startOffset:3072 arrayElement:2];
	[be setBuffer:out offset:64 atIndex:0];
	[be setBuffer:from offset:0 atIndex:1];
	cb = [q commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:[dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"twice"] error:&err]];
	[c setBuffer:sb offset:3072 + 2 * be.encodedLength atIndex:0];
	[c dispatchThreadgroups:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	wrong = 0;
	for (unsigned i = 0; i < 16; i++) {
		if (((const uint32_t *)out.contents)[16 + i] != (i + 5) * 2 && wrong++ == 0) {
			first = [NSString stringWithFormat:@"%u: %u", i, ((const uint32_t *)out.contents)[16 + i]];
		}
	}
	result("set: a kernel's, from a list", wrong, 16, first);
}

static void
reflection(void)
{
	if (!wanted("reflection")) {
		return;
	}
	const MTLPipelineOption o = MTLPipelineOptionArgumentInfo | MTLPipelineOptionBufferTypeInfo;
	MTLAutoreleasedComputePipelineReflection kr = nil;
	MTLAutoreleasedRenderPipelineReflection dr = nil;
	NSError *e = nil;
	id k = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"work"] options:o reflection:&kr error:&e], r = kr;
	NSArray *b = [r valueForKey:@"bindings"];
	if (only != NULL) {
		tell(b, "work");
	}
	id in = nil;
	for (id x in b) {
		in = [[x valueForKey:@"name"] isEqualToString:@"in"] ? x : in;
	}
	id s = [in valueForKey:@"bufferStructType"];
	const bool ok = k != nil && b.count == 6 && [[in valueForKey:@"index"] intValue] == 3 && [[in valueForKey:@"used"] boolValue] &&
	    [[in valueForKey:@"argument"] boolValue] && [[in valueForKey:@"bufferDataSize"] intValue] == 112 && [[s valueForKey:@"members"] count] == 5;
	result("reflection of a kernel", !ok, 1, [NSString stringWithFormat:@"%lu bindings, %@", (unsigned long)b.count, in]);
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [lib newFunctionWithName:@"full"];
	d.fragmentFunction = [lib newFunctionWithName:@"any8"];
	d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
	id p = [dev newRenderPipelineStateWithDescriptor:d options:o reflection:&dr error:&e];
	r = dr;
	b = [r valueForKey:@"fragmentArguments"];
	if (only != NULL) {
		tell(b, "any8");
	}
	result("reflection of a draw's functions", p == nil || b.count != 3 || [r valueForKey:@"vertexArguments"] == nil, 1,
	    [NSString stringWithFormat:@"%lu arguments", (unsigned long)b.count]);
}

int
main(int argc, char **argv)
{
	@autoreleasepool {
		only = argc > 1 ? argv[1] : NULL;
		dev = MTLCreateSystemDefaultDevice();
		q = [dev newCommandQueue];
		NSError *err = nil;
		NSString *other = argc > 3 && strcmp(argv[1], "dump") == 0 ? [[NSString alloc] initWithData:[NSData dataWithContentsOfFile:@(argv[3])] encoding:4 /* UTF-8 */] : nil;
		lib = [(id)dev newLibraryWithSource:other ?: source options:nil error:&err];
		if (dev == nil || lib == nil) {
			fprintf(stderr, "lvgame: %s\n", dev == nil ? "no Metal device" : err.localizedDescription.UTF8String);
			return 2;
		}
		if (argc > 2 && strcmp(argv[1], "dump") == 0) {
			for (NSString *n in [(id)lib functionNames]) {
				id f = [lib newFunctionWithName:n];
				if (f == nil) {         /* (one with constants) */
					MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
					for (NSUInteger i = 0; i < 8; i++) {
						const bool no = false;
						[v setConstantValue:&no type:(MTLDataType)53 /* bool */ atIndex:i];
					}
					f = [lib newFunctionWithName:n constantValues:v error:&err];
				}
				NSData *d = [f valueForKey:@"bitcodeData"];
				[d writeToFile:[NSString stringWithFormat:@"%s/%@.air", argv[2], n] atomically:NO];
			}
			return 0;
		}
		arrays();
		targets();
		small("565", MTLPixelFormatB5G6R5Unorm, 0xfab5);
		small("5551", MTLPixelFormatA1BGR5Unorm, 0xfaab);
		small("4444", MTLPixelFormatABGR4Unorm, 0xf5af);
		small("1555", MTLPixelFormatBGR5A1Unorm, 0xfd55);
		wipes("clears, RGBA8", MTLPixelFormatRGBA8Unorm, 4, 0xff0000ff);
		wipes("clears, R8", MTLPixelFormatR8Unorm, 1, 0xff);
		wipes("clears, RG8", MTLPixelFormatRG8Unorm, 2, 0xff);
		wipes("clears, 565", MTLPixelFormatB5G6R5Unorm, 2, 0xf800);
		wipes("clears, 5551", MTLPixelFormatA1BGR5Unorm, 2, 0xf801);
		wipes("clears, 4444", MTLPixelFormatABGR4Unorm, 2, 0xf00f);
		wipes("clears, RGBA16F", MTLPixelFormatRGBA16Float, 8, 0x3c00);
		wipes("clears, depth 16", MTLPixelFormatDepth16Unorm, 2, 13107);
		wipes("clears, depth 32F", MTLPixelFormatDepth32Float, 4, 0x3e4ccccd);
		points();
		parts("a pass encoded in three parts", 3);
		parts("a pass encoded in one part", 1);
		parts("a pass encoded in no parts", 0);
		if (wanted("no texture")) {
			/* (what there is to see in place of a texture that was not set: zeros, as iOS has them) */
			const uint32_t s = drawn(@"mixed", NULL, 0, @[], nil);
			result("no texture", s != 0x40404040u, 1, [NSString stringWithFormat:@"%08x, not 40404040", s]);
		}
		copies("copies, ASTC 4x4", 204, 204, 4, 4, 16, 64, 64);
		copies("copies, ASTC 4x4 to sRGB", 204, 186, 4, 4, 16, 100, 52);
		copies("copies, ASTC 6x6", 208, 208, 6, 6, 16, 250, 130);
		copies("copies, ASTC 12x12", 218, 218, 12, 12, 16, 512, 512);
		copies("copies, ETC2 RGB8", 180, 180, 4, 4, 8, 256, 128);
		copies("copies, ETC2 RGB8 to sRGB", 180, 181, 4, 4, 8, 60, 60);
		copies("copies, EAC RGBA8", 178, 178, 4, 4, 16, 128, 64);
		copies("copies, RGBA8", 70, 70, 1, 1, 4, 100, 60);
		copies("copies, RGBA8 to sRGB", 70, 71, 1, 1, 4, 64, 64);
		copies("copies, BGRA8 from sRGB", 81, 80, 1, 1, 4, 33, 17);
		copies("copies, RGBA16F", 115, 115, 1, 1, 8, 64, 32);
		copies("copies, RG11B10F", 92, 92, 1, 1, 4, 64, 32);
		copies("copies, RGB9E5", 93, 93, 1, 1, 4, 64, 32);
		copies("copies, RGB10A2", 90, 90, 1, 1, 4, 64, 32);
		copies("copies, RGBA8 SNORM", 72, 72, 1, 1, 4, 64, 32);
		copies("copies, RGBA32F", 125, 125, 1, 1, 16, 32, 32);
		copies("copies, R8", 10, 10, 1, 1, 1, 64, 64);
		copies("copies, RG8", 30, 30, 1, 1, 2, 64, 64);
		copies("copies, R32F", 55, 55, 1, 1, 4, 64, 64);
		onmemory("made on memory, one level", 64, 32, 1, 1);
		onmemory("made on memory, levels", 100, 52, 5, 1);
		onmemory("made on memory, levels and slices", 64, 64, 4, 3);
		packed("ASTC 4x4, 4x4", 204, 4, 4, 4, 4, false);
		packed("ASTC 4x4, 64x64", 204, 4, 4, 64, 64, false);
		packed("ASTC 4x4, 256x256", 204, 4, 4, 256, 256, false);
		packed("ASTC 8x8, 128x128", 212, 8, 8, 128, 128, false);
		packed("ASTC 12x12, 144x144", 218, 12, 12, 144, 144, false);
		packed("ASTC 5x4, 6x6", 205, 5, 4, 6, 6, false);
		manners("ASTC 4x4 sRGB, manners", 186);
		manners("ASTC 4x4, manners", 204);
		manners("ASTC 4x4 HDR, manners", 222);
		packed("ASTC 8x8 HDR, 64x64", 230, 8, 8, 64, 64, false);
		packed("PVRTC 4, 4x4", 162, 4, 4, 4, 4, true);
		packed("PVRTC 4, 64x64", 166, 4, 4, 64, 64, true);
		packed("PVRTC 2, 128x128", 160, 8, 4, 128, 128, true);
		depths("depth 16 filtered", MTLPixelFormatDepth16Unorm);
		depths("depth 32F filtered", MTLPixelFormatDepth32Float);
		depths("depth 32F_S8 filtered", MTLPixelFormatDepth32Float_Stencil8);
		unwritten();
		answers();
		reflection();
		engines();
		argument_buffers();
		layers();
		levels();
		feedback();
		aspects();
		views();
		shadow();
		rounding();
		locks();
		neighbours();
		drawables();
		handlers();
		borrowed();
		stencil_out();
		printf("%d bad\n", bad);
	}
	return bad != 0;
}
