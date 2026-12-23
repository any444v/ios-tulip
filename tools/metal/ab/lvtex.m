/* tulip GPU stage: textures, copies, buffers and triangle sides through the Metal API, each against what it must give.
 * usage: lvtex LIBRARY.metallib [text]     only the tests whose name has the text
 * Every one of them stands for something an application showed: the glyph atlas of Maps that lost its letters when it grew,
 * its buildings with more buffers than we bound, its map culled the wrong way round, depth read as a texture.
 * To get a Metal device the program must have a name of boot-arg lv_metal_procs (any with *): copy it as "nebulad".
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <sys/resource.h>

static id<MTLDevice> dev;
static id<MTLCommandQueue> q;
static id<MTLLibrary> lib;
static const char *only;
static int bad;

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
tex(MTLPixelFormat f, NSUInteger w, NSUInteger h, NSUInteger levels, MTLTextureType type)
{
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	d.pixelFormat = f;
	d.width = w;
	d.height = h;
	d.mipmapLevelCount = levels;
	d.textureType = type;
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	d.storageMode = f >= MTLPixelFormatDepth16Unorm ? MTLStorageModePrivate : MTLStorageModeShared;
	return [dev newTextureWithDescriptor:d];
}

/* what a texture holds, by way of the blit encoder */
static NSData *
bytes(id<MTLTexture> t, NSUInteger level, NSUInteger bpp)
{
	const NSUInteger w = MAX(t.width >> level, 1u), h = MAX(t.height >> level, 1u);
	id<MTLBuffer> b = [dev newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
	memset(b.contents, 0xa5, b.length);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	[e copyFromTexture:t sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
	    toBuffer:b destinationOffset:0 destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
	[e endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	return [NSData dataWithBytes:b.contents length:b.length];
}

/* an atlas of 16x16 cells: some uploaded, then the atlas grows (a new one, the old one copied in), some more, and again.
 * each: a command buffer for every cell instead of one for a round; pass: the atlas is drawn from between the two */
#define CELL 16
static void
atlas(const char *name, MTLPixelFormat f, NSUInteger bpp, bool each)
{
	if (!wanted(name)) {
		return;
	}
	const NSUInteger w = 256, per = w / CELL, heights[4] = { 208, 464, 928, 1696 };
	id<MTLTexture> t = nil;
	NSUInteger cells = 0;
	for (int round = 0; round < 4; round++) {
		id<MTLTexture> n = tex(f, w, heights[round], 1, MTLTextureType2D);
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
		if (t != nil) {
			[e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
			    sourceSize:MTLSizeMake(w, t.height, 1) toTexture:n destinationSlice:0 destinationLevel:0
			    destinationOrigin:MTLOriginMake(0, 0, 0)];
		}
		t = n;
		const NSUInteger to = heights[round] / CELL * per - 5, count = to - cells;
		id<MTLBuffer> src = [dev newBufferWithLength:count * CELL * CELL * bpp options:MTLResourceStorageModeShared];
		uint8_t *s = src.contents;
		for (NSUInteger i = 0; i < count; i++) {
			memset(s + i * CELL * CELL * bpp, (int)(1 + (cells + i) % 251), CELL * CELL * bpp);
		}
		for (NSUInteger i = 0; i < count; i++) {
			const NSUInteger c = cells + i;
			[e copyFromBuffer:src sourceOffset:i * CELL * CELL * bpp sourceBytesPerRow:CELL * bpp
			    sourceBytesPerImage:CELL * CELL * bpp sourceSize:MTLSizeMake(CELL, CELL, 1) toTexture:t destinationSlice:0
			    destinationLevel:0 destinationOrigin:MTLOriginMake(c % per * CELL, c / per * CELL, 0)];
			if (each && i % 8 == 7) {
				[e endEncoding];
				[cb commit];
				cb = [q commandBuffer];
				e = [cb blitCommandEncoder];
			}
		}
		cells = to;
		[e endEncoding];
		[cb commit];
	}
	NSData *got = bytes(t, 0, bpp);
	const uint8_t *g = got.bytes;
	unsigned wrong = 0;
	NSString *first = nil;
	for (NSUInteger c = 0; c < cells; c++) {
		const uint8_t want = (uint8_t)(1 + c % 251);
		bool same = true;
		uint8_t is = 0;
		for (NSUInteger y = 0; y < CELL && same; y++) {
			const uint8_t *r = g + ((c / per * CELL + y) * w + c % per * CELL) * bpp;
			for (NSUInteger x = 0; x < CELL * bpp && same; x++) {
				same = r[x] == want;
				is = r[x];
			}
		}
		if (!same && wrong++ == 0) {
			first = [NSString stringWithFormat:@"cell %lu has %u, not %u", (unsigned long)c, is, want];
		}
	}
	result(name, wrong, (unsigned)cells, first);
}

/* the atlas' steps one by one. how: 0 cells from a buffer, 1 the same from a buffer for each, 2 the whole from a buffer, then a
 * copy of the texture, 3 then cell by cell from texture to texture, 4 a copy into a higher texture */
static void
step(const char *name, int how, NSUInteger h, NSUInteger cell)
{
	if (!wanted(name)) {
		return;
	}
	const NSUInteger w = 256, bpp = 4, per = w / cell, n = per * (h / cell);
	id<MTLTexture> t = tex(MTLPixelFormatRGBA8Unorm, w, h, 1, MTLTextureType2D);
	id<MTLBuffer> src = [dev newBufferWithLength:w * h * bpp options:MTLResourceStorageModeShared];
	uint8_t *s = src.contents;
	for (NSUInteger y = 0; y < h; y++) {
		for (NSUInteger x = 0; x < w * bpp; x++) {
			s[y * w * bpp + x] = (uint8_t)(1 + (y / cell * per + x / bpp / cell) % 251);
		}
	}
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	for (NSUInteger c = 0; c < (how < 2 ? n : 1); c++) {
		const NSUInteger x = c % per * cell, y = c / per * cell, off = (y * w + x) * bpp;
		id<MTLBuffer> from = how == 1 ? [dev newBufferWithBytes:s + off length:w * cell * bpp - x * bpp options:MTLResourceStorageModeShared] : src;
		[e copyFromBuffer:from sourceOffset:how == 1 ? 0 : off sourceBytesPerRow:w * bpp sourceBytesPerImage:w * h * bpp
		    sourceSize:how < 2 ? MTLSizeMake(cell, cell, 1) : MTLSizeMake(w, h, 1) toTexture:t destinationSlice:0 destinationLevel:0
		    destinationOrigin:MTLOriginMake(x, y, 0)];
	}
	if (how >= 2) {
		id<MTLTexture> to = tex(MTLPixelFormatRGBA8Unorm, w, how == 4 ? h * 2 : h, 1, MTLTextureType2D);
		for (NSUInteger c = 0; c < (how == 3 ? n : 1); c++) {
			const MTLOrigin o = MTLOriginMake(c % per * cell, c / per * cell, 0);
			[e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:how == 3 ? MTLSizeMake(cell, cell, 1) :
			    MTLSizeMake(w, h, 1) toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:o];
		}
		t = to;
	}
	[e endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, bpp);
	const uint8_t *g = got.bytes;
	unsigned wrong = 0;
	NSString *first = nil;
	for (NSUInteger c = 0; c < n; c++) {
		bool same = true;
		for (NSUInteger y = 0; y < cell; y++) {
			const NSUInteger at = ((c / per * cell + y) * w + c % per * cell) * bpp;
			same &= memcmp(g + at, s + at, cell * bpp) == 0;
		}
		if (!same && wrong++ == 0) {
			first = [NSString stringWithFormat:@"cell %lu (%lu across) has %u, not %u", (unsigned long)c, (unsigned long)per,
			    g[(c / per * cell * w + c % per * cell) * bpp], (unsigned)(1 + c % 251)];
		}
	}
	result(name, wrong, (unsigned)n, first);
}

static void
mips(const char *name, MTLPixelFormat f, NSUInteger bpp)
{
	if (!wanted(name)) {
		return;
	}
	/* quarters of one value each: every level down to 2x2 has the same four */
	const NSUInteger w = 128;
	id<MTLTexture> t = tex(f, w, w, 7, MTLTextureType2D);
	id<MTLBuffer> src = [dev newBufferWithLength:w * w * bpp options:MTLResourceStorageModeShared];
	uint8_t *s = src.contents;
	for (NSUInteger y = 0; y < w; y++) {
		for (NSUInteger x = 0; x < w; x++) {
			memset(s + (y * w + x) * bpp, (int)(40 + (y >= w / 2) * 100 + (x >= w / 2) * 50), bpp);
		}
	}
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
	[e copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:w * bpp sourceBytesPerImage:w * w * bpp sourceSize:MTLSizeMake(w, w, 1)
	    toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
	[e generateMipmapsForTexture:t];
	[e endEncoding];
	[cb commit];
	unsigned wrong = 0, of = 0;
	NSString *first = nil;
	for (NSUInteger l = 1; l < 7; l++) {
		NSData *got = bytes(t, l, bpp);
		const uint8_t *g = got.bytes;
		const NSUInteger lw = w >> l;
		for (NSUInteger i = 0; i < lw * lw; i++, of++) {
			const int want = (int)(40 + (i / lw >= lw / 2) * 100 + (i % lw >= lw / 2) * 50);
			if (abs(g[i * bpp] - want) > 1 && wrong++ == 0) {
				first = [NSString stringWithFormat:@"level %lu, texel %lu has %u, not %d", (unsigned long)l, (unsigned long)i,
				    g[i * bpp], want];
			}
		}
	}
	result(name, wrong, of, first);
}

static id<MTLRenderPipelineState>
pipeline(NSString *v, NSString *f, MTLPixelFormat color, MTLPixelFormat depth)
{
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [lib newFunctionWithName:v];
	d.fragmentFunction = [lib newFunctionWithName:f];
	d.colorAttachments[0].pixelFormat = color;
	d.depthAttachmentPixelFormat = depth;
	NSError *err = nil;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&err];
	if (p == nil) {
		printf("BAD  no pipeline of %s and %s: %s\n", v.UTF8String, f.UTF8String, err.localizedDescription.UTF8String);
		bad++;
	}
	return p;
}

static MTLRenderPassDescriptor *
pass(id<MTLTexture> color, id<MTLTexture> depth, double clear)
{
	MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor new];
	if (color != nil) {
		d.colorAttachments[0].texture = color;
		d.colorAttachments[0].loadAction = MTLLoadActionClear;
		d.colorAttachments[0].storeAction = MTLStoreActionStore;
	}
	if (depth != nil) {
		d.depthAttachment.texture = depth;
		d.depthAttachment.loadAction = MTLLoadActionClear;
		d.depthAttachment.clearDepth = clear;
		d.depthAttachment.storeAction = MTLStoreActionStore;
	}
	return d;
}

static unsigned
compare(const float *got, NSUInteger n, void (^want)(NSUInteger, float *), float eps, NSString **first)
{
	unsigned wrong = 0;
	for (NSUInteger i = 0; i < n; i++) {
		float w[4];
		want(i, w);
		bool same = true;
		for (int c = 0; c < 4; c++) {
			same &= fabsf(got[i * 4 + c] - w[c]) <= eps;
		}
		if (!same && wrong++ == 0) {
			*first = [NSString stringWithFormat:@"pixel %lu has %g %g %g %g, not %g %g %g %g", (unsigned long)i, got[i * 4],
			    got[i * 4 + 1], got[i * 4 + 2], got[i * 4 + 3], w[0], w[1], w[2], w[3]];
		}
	}
	return wrong;
}

static void
many(void)
{
	const char *name = "16 buffers in one draw";
	id<MTLRenderPipelineState> p;
	if (!wanted(name) || (p = pipeline(@"many_v", @"many_f", MTLPixelFormatRGBA32Float, MTLPixelFormatInvalid)) == nil) {
		return;
	}
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 8, 8, 1, MTLTextureType2D);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
	[e setRenderPipelineState:p];
	for (NSUInteger i = 0; i < 16; i++) {
		const float v = (float)(1u << i);
		id<MTLBuffer> b = [dev newBufferWithBytes:&v length:4 options:MTLResourceStorageModeShared];
		if (i < 8) {
			[e setVertexBuffer:b offset:0 atIndex:i];
		} else {
			[e setFragmentBuffer:b offset:0 atIndex:i - 8];
		}
	}
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, 16);
	NSString *first = nil;
	const unsigned wrong = compare(got.bytes, 64, ^(NSUInteger i, float *w) {
		(void)i;
		for (int c = 0; c < 4; c++) {
			w[c] = (float)(3u << (2 * c)) * 257;
		}
	}, 0, &first);
	result(name, wrong, 64, first);
}

/* parameters of n words, the first and the last of them read (Photos' thumbnails were black: of 256 bytes none was copied) */
static void
words(unsigned n)
{
	char name[64];
	snprintf(name, sizeof(name), "parameters of %u bytes", n * 4);
	if (!wanted(name)) {
		return;
	}
	NSString *base = [NSString stringWithFormat:@"words%u", n];
	id<MTLFunction> f = [lib newFunctionWithName:[base stringByAppendingString:@"_k"]];
	id<MTLComputePipelineState> k = f != nil ? [dev newComputePipelineStateWithFunction:f error:NULL] : nil;
	id<MTLRenderPipelineState> p = pipeline([base stringByAppendingString:@"_v"], [base stringByAppendingString:@"_f"],
	    MTLPixelFormatRGBA32Float, MTLPixelFormatInvalid);
	if (k == nil || p == nil) {
		result(name, 1, 1, @"no such functions");
		return;
	}
	float v[2][80];
	for (unsigned i = 0; i < 80; i++) {
		v[0][i] = (float)(i + 1);
		v[1][i] = (float)(i + 101);
	}
	const float *const v0 = v[0], *const v1 = v[1];
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 8, 8, 1, MTLTextureType2D);
	id<MTLBuffer> to = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
	[e setRenderPipelineState:p];
	[e setVertexBytes:v0 length:n * 4 atIndex:1];
	[e setFragmentBytes:v1 length:n * 4 atIndex:1];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:k];
	[c setBuffer:to offset:0 atIndex:0];
	[c setBytes:v1 length:n * 4 atIndex:1];
	[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, 16);          /* (waits for the one before, too) */
	NSString *first = nil;
	unsigned wrong = compare(got.bytes, 64, ^(NSUInteger i, float *w) {
		(void)i;
		for (int j = 0; j < 4; j++) {
			const unsigned at = j < 2 ? j : n - 4 + j;
			w[j] = v0[at] * 1000 + v1[at];
		}
	}, 0, &first);
	wrong += compare(to.contents, 64, ^(NSUInteger i, float *w) {
		(void)i;
		for (int j = 0; j < 4; j++) {
			w[j] = v1[j < 2 ? j : n - 4 + j];
		}
	}, 0, &first);
	result(name, wrong, 128, first);
}

static void
cube(void)
{
	const char *name = "a cube map in the vertex function";
	id<MTLRenderPipelineState> p;
	if (!wanted(name) || (p = pipeline(@"cube_v", @"sum_f", MTLPixelFormatRGBA32Float, MTLPixelFormatInvalid)) == nil) {
		return;
	}
	id<MTLTexture> c = tex(MTLPixelFormatRGBA8Unorm, 8, 8, 1, MTLTextureTypeCube);
	uint8_t face[8 * 8 * 4];
	for (NSUInteger s = 0; s < 6; s++) {
		memset(face, (int)(20 + s * 40), sizeof(face));
		[c replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:s withBytes:face bytesPerRow:32 bytesPerImage:sizeof(face)];
	}
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 48, 8, 1, MTLTextureType2D);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
	[e setRenderPipelineState:p];
	[e setVertexTexture:c atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:6];
	[e endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, 16);
	const float *g = got.bytes;
	unsigned wrong = 0;
	NSString *first = nil;
	for (int s = 0; s < 6; s++) {
		const float *v = g + (7 * 48 + s * 8 + 1) * 4, want = (float)(20 + s * 40) / 255;
		if (fabsf(v[0] - want) > 0.002f && wrong++ == 0) {
			first = [NSString stringWithFormat:@"face %d gave %g, not %g", s, v[0], want];
		}
	}
	result(name, wrong, 6, first);
}

/* a triangle, clockwise on the screen (y up in clip space) or not: is it drawn, and is it the front one */
static void
sides(void)
{
	const char *name = "triangle sides and culling";
	id<MTLRenderPipelineState> p;
	if (!wanted(name) || (p = pipeline(@"side_v", @"side_f", MTLPixelFormatRGBA32Float, MTLPixelFormatInvalid)) == nil) {
		return;
	}
	unsigned wrong = 0, of = 0;
	NSString *first = nil;
	for (int cw = 0; cw < 2; cw++) {
		for (int wind = 0; wind < 2; wind++) {
			for (int cull = 0; cull < 3; cull++, of++) {
				const float ccwp[12] = { -1, -1, 0, 1, 3, -1, 0, 1, -1, 3, 0, 1 }, cwp[12] = { -1, -1, 0, 1, -1, 3, 0, 1, 3, -1, 0, 1 };
				id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 8, 8, 1, MTLTextureType2D);
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
				[e setRenderPipelineState:p];
				[e setVertexBytes:cw ? cwp : ccwp length:sizeof(cwp) atIndex:0];
				[e setFrontFacingWinding:wind ? MTLWindingCounterClockwise : MTLWindingClockwise];
				[e setCullMode:cull == 0 ? MTLCullModeNone : cull == 1 ? MTLCullModeFront : MTLCullModeBack];
				[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[e endEncoding];
				[cb commit];
				const float *g = bytes(t, 0, 16).bytes;
				const bool front = cw != wind, drawn = cull == 0 || (cull == 1) != front;
				const float r = drawn && front, gr = drawn && !front;
				if ((g[0] != r || g[1] != gr) && wrong++ == 0) {
					first = [NSString stringWithFormat:@"%s triangle, front %s, cull %s: %g %g, not %g %g", cw ? "clockwise" : "other",
					    wind ? "counter" : "clockwise", cull == 0 ? "none" : cull == 1 ? "front" : "back", g[0], g[1], r, gr];
				}
			}
		}
	}
	result(name, wrong, of, first);
}

/* a buffer for each of 12 attributes, as WebGL has them, by functions compiled from their source here (also as WebGL's):
 * rocks and fish of webglsamples.org/aquarium were missing with 4 buffers at most, everything without the source's bitcode */
static void
attributes(void)
{
	const char *name = "12 attributes, a buffer for each";
	if (!wanted(name)) {
		return;
	}
	enum { N = 12 };
	NSMutableString *src = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nstruct I { float4 p [[attribute(0)]];"];
	NSMutableString *sum = [NSMutableString string];
	MTLVertexDescriptor *vd = [MTLVertexDescriptor new];
	for (int i = 0; i < N; i++) {
		if (i > 0) {
			[src appendFormat:@" float a%d [[attribute(%d)]];", i, i];
			[sum appendFormat:@" + i.a%d * %d", i, 1 << i];
		}
		vd.attributes[i].format = i == 0 ? MTLVertexFormatFloat4 : MTLVertexFormatFloat;
		vd.attributes[i].bufferIndex = i;
		vd.layouts[i].stride = i == 0 ? 16 : 4;
	}
	[src appendFormat:@" };\nstruct O { float4 p [[position]]; float s; };\nvertex O attr_v(I i [[stage_in]]) { return { i.p, 0.0%@ }; }\n"
	    "fragment float4 attr_f(O i [[stage_in]]) { return i.s; }\n", sum];
	NSError *err = nil;
	id<MTLLibrary> l = [dev newLibraryWithSource:src options:nil error:&err];
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.vertexFunction = [l newFunctionWithName:@"attr_v"];
	d.fragmentFunction = [l newFunctionWithName:@"attr_f"];
	d.vertexDescriptor = vd;
	d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
	id<MTLRenderPipelineState> p = l != nil ? [dev newRenderPipelineStateWithDescriptor:d error:&err] : nil;
	if (p == nil) {
		result(name, 1, 1, err.localizedDescription ?: @"no pipeline");
		return;
	}
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, 8, 8, 1, MTLTextureType2D);
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
	[e setRenderPipelineState:p];
	const float at[12] = { -1, -1, 0, 1, 3, -1, 0, 1, -1, 3, 0, 1 };
	float want = 0;
	for (int i = 0; i < N; i++) {
		const float v = i % 3 + 1, one[3] = { v, v, v };
		[e setVertexBytes:i == 0 ? at : one length:i == 0 ? sizeof(at) : sizeof(one) atIndex:i];
		want += i == 0 ? 0 : v * (1 << i);
	}
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, 16);
	const float *g = got.bytes;
	unsigned wrong = 0;
	for (int i = 0; i < 64; i++) {
		wrong += g[i * 4] != want;
	}
	result(name, wrong, 64, [NSString stringWithFormat:@"%g, not %g", g[0], want]);
}

/* a slope of depth over the whole picture on a cleared one, then read back both ways: by a shader and by a copy */
static void
depth(const char *name, MTLPixelFormat f, NSUInteger w, NSUInteger h, int how)    /* 0 cleared, 1 by x, 2 by y */
{
	id<MTLRenderPipelineState> p, r;
	if (!wanted(name) || (p = pipeline(@"side_v", @"none_f", MTLPixelFormatInvalid, f)) == nil ||
	    (r = pipeline(@"side_v", @"depth_f", MTLPixelFormatRGBA32Float, MTLPixelFormatInvalid)) == nil) {
		return;
	}
	id<MTLTexture> z = tex(f, w, h, 1, MTLTextureType2D), t = tex(MTLPixelFormatRGBA32Float, w, h, 1, MTLTextureType2D);
	MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
	dd.depthCompareFunction = MTLCompareFunctionAlways;
	dd.depthWriteEnabled = YES;
	const float byx[12] = { -1, -1, 0, 1, 3, -1, 1, 1, -1, 3, 0, 1 }, byy[12] = { -1, -1, 0.5, 1, 3, -1, 0.5, 1, -1, 3, -0.5, 1 }, flat[12] = { -1, -1, 0, 1, 3, -1, 0, 1, -1, 3, 0, 1 };
	id<MTLCommandBuffer> cb = [q commandBuffer];
	id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(nil, z, 0.25)];
	if (how != 0) {
		[e setRenderPipelineState:p];
		[e setDepthStencilState:[dev newDepthStencilStateWithDescriptor:dd]];
		[e setVertexBytes:how == 1 ? byx : byy length:sizeof(byx) atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	}
	[e endEncoding];
	e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
	[e setRenderPipelineState:r];
	[e setVertexBytes:flat length:sizeof(flat) atIndex:0];
	[e setFragmentTexture:z atIndex:0];
	[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[e endEncoding];
	[cb commit];
	NSData *got = bytes(t, 0, 16);
	const float wf = (float)w, hf = (float)h;
	void (^want)(NSUInteger, float *) = ^(NSUInteger i, float *v) {
		v[0] = how == 0 ? 0.25f : how == 1 ? ((float)(i % w) + 0.5f) / wf / 2 : ((float)(i / w) + 0.5f) / hf / 2;
		v[1] = v[2] = 0;
		v[3] = 1;
	};
	NSString *first = nil;
	char line[128];
	unsigned wrong = compare(got.bytes, w * h, want, 0.0005f, &first);
	snprintf(line, sizeof(line), "%s, read by a shader", name);
	result(line, wrong, (unsigned)(w * h), first);
	if (f != MTLPixelFormatDepth32Float) {
		return;
	}
	NSData *copy = bytes(z, 0, 4);
	const float *g = copy.bytes;
	wrong = 0;
	for (NSUInteger i = 0; i < w * h; i++) {
		float v[4];
		want(i, v);
		if (fabsf(g[i] - v[0]) > 0.0005f && wrong++ == 0) {
			first = [NSString stringWithFormat:@"pixel %lu has %g, not %g", (unsigned long)i, g[i], v[0]];
		}
	}
	snprintf(line, sizeof(line), "%s, copied", name);
	result(line, wrong, (unsigned)(w * h), first);
}

static double
cpu_ms(void)
{
	struct rusage u;
	getrusage(RUSAGE_SELF, &u);
	return (double)(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1e3 + (double)(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e3;
}

/* what a clock takes now, in ms (the core and its clock change all the time): additions that wait for each other */
static double
clock_ms(void)
{
	const double from = cpu_ms();
	unsigned long n = 1000000, x = 0;
	__asm__ volatile("1: add %1, %1, #1\n add %1, %1, #1\n add %1, %1, #1\n add %1, %1, #1\n add %1, %1, #1\n add %1, %1, #1\n"
	    "add %1, %1, #1\n add %1, %1, #1\n subs %0, %0, #8\n b.ne 1b" : "+r"(n), "+r"(x) : : "cc");
	return (cpu_ms() - from) / 1e6;
}

static int
by_size(const void *a, const void *b)
{
	const double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}

/* a thousand draws in a pass, a 4x4 cell each, with another state every time: what one of them leaves must not reach the next.
 * plain: the same state for all of them but the cell and its corners (what a draw costs at the least) */
static void
draws(const char *name, bool plain, int rounds)
{
	if (!wanted(name)) {
		return;
	}
	const NSUInteger w = 160, h = 100, n = 1000;
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"side_v"];
	pd.fragmentFunction = [lib newFunctionWithName:@"tex_f"];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
	id<MTLRenderPipelineState> copy = [dev newRenderPipelineStateWithDescriptor:pd error:nil], add, face;
	pd.colorAttachments[0].blendingEnabled = YES;
	pd.colorAttachments[0].sourceRGBBlendFactor = pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
	pd.colorAttachments[0].sourceAlphaBlendFactor = pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
	add = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
	pd.colorAttachments[0].blendingEnabled = NO;
	pd.fragmentFunction = [lib newFunctionWithName:@"side_f"];
	face = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
	NSMutableArray<id<MTLTexture>> *ts = [NSMutableArray new];
	float *px = malloc(w * h * 16);
	for (NSUInteger k = 0; k < 7; k++) {
		for (NSUInteger i = 0; i < w * h * 4; i++) {
			px[i] = (float)(k + 1) / 16 + (float)(i % 4) / 4;
		}
		[ts addObject:tex(MTLPixelFormatRGBA32Float, w, h, 1, MTLTextureType2D)];
		[ts[k] replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 16];
	}
	free(px);
	/* corners: a triangle over everything, clockwise, then the same the other way round, each cell's own two in a buffer */
	static const float all[2][12] = { { -1, -1, 0, 1, -1, 3, 0, 1, 3, -1, 0, 1 }, { -1, -1, 0, 1, 3, -1, 0, 1, -1, 3, 0, 1 } };
	id<MTLBuffer> own = [dev newBufferWithLength:n * 96 options:MTLResourceStorageModeShared];
	for (NSUInteger i = 0; i < n; i++) {
		memcpy((char *)own.contents + i * 96, all, 96);
	}
	const uint16_t ix[6] = { 7, 7, 7, 0, 1, 2 };
	id<MTLBuffer> index = [dev newBufferWithBytes:ix length:sizeof(ix) options:MTLResourceStorageModeShared];
	id<MTLTexture> t = tex(MTLPixelFormatRGBA32Float, w, h, 1, MTLTextureType2D);
	if (getenv("ROUNDS") != NULL) {
		rounds = atoi(getenv("ROUNDS"));
	}
	double *clocks = calloc((size_t)rounds, sizeof(double)), *us = calloc((size_t)rounds, sizeof(double));
	for (int r = 0; r < rounds; r++) {
		@autoreleasepool {
			const double unit = clock_ms(), from = cpu_ms();
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
			if (plain) {
				[e setRenderPipelineState:copy];
				[e setFragmentTexture:ts[0] atIndex:0];
			}
			for (NSUInteger i = 0; i < n; i++) {
				const NSUInteger turn = plain ? 0 : i % 3 == 1;
				[e setScissorRect:(MTLScissorRect){ i % 40 * 4, i / 40 * 4, 4, 4 }];
				if (!plain) {
					[e setRenderPipelineState:i % 13 == 0 ? face : (i / 3) % 2 ? add : copy];
					[e setFragmentTexture:ts[i % 7] atIndex:0];
					[e setCullMode:i % 11 == 0 ? MTLCullModeBack : MTLCullModeNone];
				}
				if (!plain && i % 4 == 0) {
					[e setVertexBytes:all[turn] length:48 atIndex:0];
				} else {
					[e setVertexBuffer:own offset:i * 96 + turn * 48 atIndex:0];
				}
				if (!plain && i % 5 == 0) {
					[e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:index
					    indexBufferOffset:6];
				} else {
					[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				}
			}
			[e endEncoding];
			[cb commit];
			[cb waitUntilCompleted];
			us[r] = cpu_ms() - from;
			clocks[r] = us[r] * 2 / (unit + clock_ms());
		}
	}
	NSData *got = bytes(t, 0, 16);
	NSString *first = nil;
	const unsigned wrong = compare(got.bytes, w * h, ^(NSUInteger at, float *c) {
		const NSUInteger i = at / w / 4 * 40 + at % w / 4;
		const bool front = plain || i % 3 != 1;
		for (int k = 0; k < 4; k++) {
			const float v = (float)((plain ? 0 : i % 7) + 1) / 16 + (float)k / 4, clear = k == 3;
			c[k] = !plain && i % 11 == 0 && !front ? clear : !plain && i % 13 == 0 ? k == 3 || k == (front ? 0 : 1)
			    : !plain && (i / 3) % 2 ? v + clear : v;
		}
	}, 0.0001f, &first);
	result(name, wrong, (unsigned)(w * h), first);
	qsort(us, (size_t)rounds, sizeof(double), by_size);
	qsort(clocks, (size_t)rounds, sizeof(double), by_size);
	printf("     %-44s %.0f clocks, %.2f us of the CPU each\n", name, clocks[rounds / 2] / (double)n, us[rounds / 2] * 1e3 / (double)n);
	free(clocks);
	free(us);
}

/*
 * "fill": no test, how long the GPU takes for layers as large as the screen (ms for a million pixels): of one colour or a
 * texture, written over or blended, with a content that compresses well or not at all.
 */
static void
fill(MTLPixelFormat format)
{
	const NSUInteger w = 828, h = 1792, n = 24;
	static const float all[12] = { -1, -1, 0, 1, -1, 3, 0, 1, 3, -1, 0, 1 };
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"side_v"];
	pd.colorAttachments[0].pixelFormat = format;
	pd.colorAttachments[0].sourceRGBBlendFactor = pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
	pd.colorAttachments[0].destinationRGBBlendFactor = pd.colorAttachments[0].destinationAlphaBlendFactor = (MTLBlendFactor)5; /* 1 - source alpha */
	id<MTLRenderPipelineState> state[2][2];
	for (int k = 0; k < 4; k++) {
		pd.fragmentFunction = [lib newFunctionWithName:k & 1 ? @"tex_f" : @"side_f"];
		pd.colorAttachments[0].blendingEnabled = k >> 1;
		state[k >> 1][k & 1] = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
	}
	id<MTLTexture> t = tex(format, w, h, 1, MTLTextureType2D), from[3];
	uint32_t *px = malloc(w * h * 4);
	for (int k = 0; k < 3; k++) {
		for (NSUInteger i = 0; i < w * h; i++) {
			const uint32_t x = (uint32_t)(i % w), y = (uint32_t)(i / w);
			px[i] = k == 0 ? 0xff804020u : k == 1 ? 0xff000000u | (x / 5) << 16 | (y / 8) << 8 | (x + y) / 11 : (uint32_t)i * 2654435769u;
		}
		from[k] = tex(format, w, h, 1, MTLTextureType2D);
		[from[k] replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
	}
	free(px);
	static const char *const what[] = { "one colour", "a texture of one colour", "a texture, a slope", "a texture, noise" };
	for (int k = 0; k < 8; k++) {
		double ms[7];
		for (int r = 0; r < 7; r++) {
			@autoreleasepool {
				id<MTLCommandBuffer> cb = [q commandBuffer];
				id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, nil, 0)];
				[e setRenderPipelineState:state[k >> 2][(k & 3) != 0]];
				[e setVertexBytes:all length:48 atIndex:0];
				if ((k & 3) != 0) {
					[e setFragmentTexture:from[(k & 3) - 1] atIndex:0];
				}
				for (NSUInteger i = 0; i < n; i++) {
					[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				}
				[e endEncoding];
				const CFAbsoluteTime at = CFAbsoluteTimeGetCurrent();
				[cb commit];
				[cb waitUntilCompleted];
				ms[r] = (CFAbsoluteTimeGetCurrent() - at) * 1e3 / ((double)(w * h * n) / 1e6);
			}
		}
		qsort(ms, 7, sizeof(double), by_size);
		/* (what is there after it: all these are opaque, the last layer is what is seen) */
		uint32_t *got = malloc(w * h * 4);
		[t getBytes:got bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
		NSUInteger wrong = 0;
		for (NSUInteger i = 0; i < w * h; i++) {
			const uint32_t x = (uint32_t)(i % w), y = (uint32_t)(i / w);
			const uint32_t want = (k & 3) == 0 ? got[0] : (k & 3) == 1 ? 0xff804020u : (k & 3) == 2 ? 0xff000000u | (x / 5) << 16 | (y / 8) << 8 |
			    (x + y) / 11 : (uint32_t)i * 2654435769u;
			wrong += got[i] != want && !(k >> 2 && (k & 3) == 3);
		}
		printf("%-26s %-12s %.3f ms a megapixel (%.3f to %.3f), first pixel %08x, %lu wrong\n", what[k & 3], k >> 2 ? "blended" : "written over",
		    ms[3], ms[0], ms[6], got[0], (unsigned long)wrong);
		free(got);
	}
}

/*
 * A target cleared again and again, a triangle drawn on it each time (its left lower half), and copied away at once by a draw that
 * samples it. All in one command buffer, or each pass in its own.
 */
static void
clears(const char *name, MTLPixelFormat format, NSUInteger w, NSUInteger h, bool each)
{
	id<MTLRenderPipelineState> draw, copy;
	if (!wanted(name) || (draw = pipeline(@"side_v", @"side_f", format, MTLPixelFormatInvalid)) == nil ||
	    (copy = pipeline(@"side_v", @"tex_f", format, MTLPixelFormatInvalid)) == nil) {
		return;
	}
	static const float half[12] = { -1, 1, 0, 1, -1, -1, 0, 1, 1, -1, 0, 1 }, all[12] = { -1, -1, 0, 1, -1, 3, 0, 1, 3, -1, 0, 1 };
	enum { N = 24 };
	id<MTLTexture> t = tex(format, w, h, 1, MTLTextureType2D), to[N];
	uint8_t color[N][4];
	id<MTLCommandBuffer> cb = [q commandBuffer];
	for (int k = 0; k < N; k++) {
		for (int c = 0; c < 4; c++) {
			color[k][c] = k % 4 == 0 ? 0 : k % 4 == 1 ? 255 : (uint8_t)(k * 37 + c * 91 + 13);
		}
		to[k] = tex(format, w, h, 1, MTLTextureType2D);
		MTLRenderPassDescriptor *d = pass(t, nil, 0);
		d.colorAttachments[0].clearColor = MTLClearColorMake(color[k][0] / 255.0, color[k][1] / 255.0, color[k][2] / 255.0, color[k][3] / 255.0);
		id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:d];
		if (k % 3 != 2) {
			[e setRenderPipelineState:draw];
			[e setVertexBytes:half length:48 atIndex:0];
			[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		[e endEncoding];
		if (each) {
			[cb commit];
			cb = [q commandBuffer];
		}
		e = [cb renderCommandEncoderWithDescriptor:pass(to[k], nil, 0)];
		[e setRenderPipelineState:copy];
		[e setVertexBytes:all length:48 atIndex:0];
		[e setFragmentTexture:t atIndex:0];
		[e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[e endEncoding];
		if (each) {
			[cb commit];
			cb = [q commandBuffer];
		}
	}
	[cb commit];
	[cb waitUntilCompleted];
	unsigned wrong = 0;
	NSString *first = nil;
	const bool bgra = format == MTLPixelFormatBGRA8Unorm;
	for (int k = 0; k < N; k++) {
		NSData *got = bytes(to[k], 0, 4);
		const uint8_t *g = got.bytes;
		const uint8_t c[4] = { color[k][bgra ? 2 : 0], color[k][1], color[k][bgra ? 0 : 2], color[k][3] };
		for (NSUInteger y = 0; y < h; y++) {
			for (NSUInteger x = 0; x < w; x++) {
				const uint8_t *p = g + (y * w + x) * 4;
				/* (the triangle's edge: from the upper left corner to the lower right one) */
				const double over = ((double)x + 0.5) / (double)w - ((double)y + 0.5) / (double)h;
				const bool drawn = k % 3 != 2 && over < 0, edge = k % 3 != 2 && fabs(over) < 1e-3;
				const bool red = p[bgra ? 2 : 0] == 255 && p[1] == 0 && p[bgra ? 0 : 2] == 0 && p[3] == 255;
				const bool green = p[0] == 0 && p[1] == 255 && p[2] == 0 && p[3] == 255;
				if (!(edge || (drawn ? red || green : memcmp(p, c, 4) == 0)) && wrong++ == 0) {
					first = [NSString stringWithFormat:@"round %d, %lu,%lu has %02x%02x%02x%02x, not %02x%02x%02x%02x", k, (unsigned long)x,
					    (unsigned long)y, p[0], p[1], p[2], p[3], c[0], c[1], c[2], c[3]];
				}
			}
		}
	}
	result(name, wrong, (unsigned)(w * h * N), first);
}

/* what clearing takes: whole, of a big target */
static void
clear_speed(void)
{
	id<MTLTexture> t = tex(MTLPixelFormatBGRA8Unorm, 828, 1792, 1, MTLTextureType2D);
	double ms[7];
	for (int r = 0; r < 7; r++) {
		id<MTLCommandBuffer> cb = [q commandBuffer];
		for (int k = 0; k < 40; k++) {
			MTLRenderPassDescriptor *d = pass(t, nil, 0);
			d.colorAttachments[0].clearColor = MTLClearColorMake(k / 40.0, 0, 0, k & 1);
			[[cb renderCommandEncoderWithDescriptor:d] endEncoding];
		}
		const CFAbsoluteTime at = CFAbsoluteTimeGetCurrent();
		[cb commit];
		[cb waitUntilCompleted];
		ms[r] = (CFAbsoluteTimeGetCurrent() - at) * 1e3 / 40;
	}
	qsort(ms, 7, sizeof(ms[0]), by_size);
	printf("a clear of 828x1792: %.3f ms (%.3f to %.3f)\n", ms[3], ms[0], ms[6]);
}

int
main(int argc, char **argv)
{
	@autoreleasepool {
		if (argc < 2) {
			fprintf(stderr, "usage: lvtex LIBRARY.metallib [text]\n");
			return 2;
		}
		only = argc > 2 ? argv[2] : NULL;
		dev = MTLCreateSystemDefaultDevice();
		q = [dev newCommandQueue];
		NSError *err = nil;
		lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
		if (dev == nil || lib == nil) {
			fprintf(stderr, "lvtex: %s\n", dev == nil ? "no Metal device" : err.localizedDescription.UTF8String);
			return 2;
		}
		if (only != NULL && strcmp(only, "fill") == 0) {
			fill(MTLPixelFormatBGRA8Unorm);
			return 0;
		}
		if (only != NULL && strcmp(only, "clear speed") == 0) {
			clear_speed();
			return 0;
		}
		many();
		words(63);
		words(64);
		words(65);
		cube();
		clears("clears 64x64", MTLPixelFormatBGRA8Unorm, 64, 64, false);
		clears("clears 300x201", MTLPixelFormatRGBA8Unorm, 300, 201, false);
		clears("clears 796x870", MTLPixelFormatBGRA8Unorm, 796, 870, false);
		clears("clears 828x607, a command buffer each", MTLPixelFormatBGRA8Unorm, 828, 607, true);
		sides();
		attributes();
		draws("1000 draws, another state each", false, 40);
		draws("1000 draws, the same state", true, 40);
		step("copies: 16x16 from one buffer", 0, 208, 16);
		step("copies: 64x64 from one buffer", 0, 256, 64);
		step("copies: 16x16, a buffer for each", 1, 208, 16);
		step("copies: a texture whole", 2, 208, 16);
		step("copies: a texture in 16x16 pieces", 3, 208, 16);
		step("copies: a texture into a higher one", 4, 208, 16);
		atlas("atlas RG8, a command buffer a round", MTLPixelFormatRG8Unorm, 2, false);
		atlas("atlas RG8, many command buffers", MTLPixelFormatRG8Unorm, 2, true);
		atlas("atlas R8, a command buffer a round", MTLPixelFormatR8Unorm, 1, false);
		atlas("atlas RGBA8, a command buffer a round", MTLPixelFormatRGBA8Unorm, 4, false);
		atlas("atlas RGBA16F, a command buffer a round", MTLPixelFormatRGBA16Float, 8, false);
		mips("mip levels R8", MTLPixelFormatR8Unorm, 1);
		mips("mip levels RG8", MTLPixelFormatRG8Unorm, 2);
		mips("mip levels RGBA8", MTLPixelFormatRGBA8Unorm, 4);
		depth("depth 32F 828x200 cleared", MTLPixelFormatDepth32Float, 828, 200, 0);
		depth("depth 32F 828x200 slope", MTLPixelFormatDepth32Float, 828, 200, 1);
		depth("depth 32F 828x200 slope down", MTLPixelFormatDepth32Float, 828, 200, 2);
		depth("depth 32F 1024x1024 slope", MTLPixelFormatDepth32Float, 1024, 1024, 1);
		depth("depth 32F_S8 828x200 slope", MTLPixelFormatDepth32Float_Stencil8, 828, 200, 1);
		depth("depth 16 512x300 slope", MTLPixelFormatDepth16Unorm, 512, 300, 1);
		depth("depth 16 512x300 slope down", MTLPixelFormatDepth16Unorm, 512, 300, 2);
		printf("%d bad\n", bad);
	}
	return bad != 0;
}
