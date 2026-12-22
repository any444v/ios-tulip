/*
 * tulip: one render pass written to a file, to look at on the PC (tools/metal/lvcap.py): targets, states, and for every draw
 * its functions, buffers, vertices, indices and textures as they were when the GPU had done it.
 *
 * Boot-args: lv_metal_capp=NAME the process (the start of its name), lv_metal_cap=N passes of N draws or more (default 20).
 * The file is <the app's temporary directory>/lvcap.bin, of the newest such pass (one in three seconds, 20 at most).
 * Layout: records of { char tag[4]; uint32_t size; bytes }: "TEXT" is a line of JSON, "BLOB" are bytes the lines after it
 * name by number (0, 1, 2 ... in the order they come).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

#import "LVMetalObjects.h"

#define CAP_ARG 16384u          /* bytes kept of one buffer argument, from its offset on */
#define CAP_VERTS (4u << 20)

static FILE *out;
static int blobs;

static int
blob(const void *p, size_t n)
{
	const uint32_t size = (uint32_t)n;
	fwrite("BLOB", 1, 4, out);
	fwrite(&size, 4, 1, out);
	fwrite(p, 1, n, out);
	return blobs++;
}

static void
text(NSString *s)
{
	const char *c = s.UTF8String;
	const uint32_t size = (uint32_t)strlen(c);
	fwrite("TEXT", 1, 4, out);
	fwrite(&size, 4, 1, out);
	fwrite(c, 1, size, out);
}

static BOOL
cap_mine(void)
{
	char args[1024] = "";
	size_t len = sizeof(args) - 1;
	if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0) {
		return NO;
	}
	args[len] = 0;
	const char *p = strstr(args, "lv_metal_capp=");
	if (p == NULL) {
		return NO;
	}
	p += strlen("lv_metal_capp=");
	const size_t n = strcspn(p, " ");
	return n != 0 && strncmp(getprogname(), p, n) == 0;
}

int
lv_capture_on(void)
{
	static int at = -1;
	if (at < 0) {
		at = cap_mine() ? MAX(lv_bootarg("lv_metal_cap", 20), 1) : 0;
	}
	return at;
}

/* a sum of what a draw reads, when it is encoded: another one at the capture means that the bytes changed since */
uint64_t
lv_capture_sum(const struct lvmtl_draw *d, NSArray *keep)
{
	uint64_t s = 0xcbf29ce484222325ull;
	for (id o in keep) {
		if (![o isKindOfClass:[LVBuffer class]]) {
			continue;
		}
		LVBuffer *b = o;
		if (b->_gpu == NULL || b->_mem == NULL) {
			continue;
		}
		size_t from = 0, n = 0;
		if (b->_gpu == d->index) {
			from = d->index_offset + (size_t)d->start * d->index_size;
			n = (size_t)d->count * d->index_size;
		} else if (b->_gpu == d->vb[0]) {
			from = d->vb_offset[0];
			n = 256;
		} else {
			continue;
		}
		for (size_t i = from; i < from + n && i < b.length; i++) {
			s = (s ^ ((const uint8_t *)b->_mem)[i]) * 0x100000001b3ull;
		}
	}
	return s;
}

static NSMutableArray<NSString *> *blits;

/* a line of JSON's inside on what filled a texture; the last 20000 are written with the pass */
void
lv_capture_note(const char *what, lvmtl_res *to, lvmtl_res *from, const void *bytes, size_t row, size_t len, unsigned rows, NSString *more)
{
	unsigned long sum = 0, some = 0;
	for (unsigned y = 0; bytes != NULL && y < rows; y++) {
		const uint8_t *p = (const uint8_t *)bytes + y * row;
		for (size_t x = 0; x < len; x++) {
			sum += p[x];
			some += p[x] != 0;
		}
	}
	NSString *s = [NSString stringWithFormat:@"{\"t\":\"blit\",\"at\":%.4f,\"what\":\"%s\",\"to\":\"%p\",\"from\":\"%p\",\"sum\":%lu,\"some\":%lu,%@}",
	    CFAbsoluteTimeGetCurrent(), what, (void *)to, (void *)from, sum, some, more];
	@synchronized ([LVBuffer class]) {
		blits = blits ?: [NSMutableArray array];
		if (blits.count >= 20000) {
			[blits removeObjectsInRange:NSMakeRange(0, 5000)];
		}
		[blits addObject:s];
	}
}

static NSString *
tex_id(lvmtl_res *r)
{
	return [NSString stringWithFormat:@"\"%p\"", (void *)r];
}

static void
cap_texture(LVTexture *t, const struct lvmtl_api *g, const char *kind)
{
	lvmtl_res *r = [t lv_gpuRes];
	const NSUInteger bpp = t.pixelFormat == MTLPixelFormatRGBA8Unorm ? 4 : lv_bpp(t.pixelFormat);
	int b = -1;
	const NSUInteger v = (NSUInteger)t.pixelFormat;
	const BOOL plain = v < 160 || v > 218;      /* (no compressed ones) */
	if (r != NULL && plain && t.width * t.height * bpp <= 16u << 20 && t.sampleCount <= 4) {
		/* (a depth and stencil texel comes as 8 bytes, pixel format 500 as four halves) */
		const NSUInteger each = v == 500 ? 8 : bpp, rb = t.width * each;
		uint8_t *m = calloc(t.height, rb);
		if (m != NULL) {
			g->texture_download(r, 0, 0, 0, 0, (unsigned)t.width, (unsigned)t.height, m, rb);
			b = blob(m, rb * t.height);
			free(m);
		}
	}
	text([NSString stringWithFormat:@"{\"t\":\"tex\",\"kind\":\"%s\",\"id\":%@,\"w\":%lu,\"h\":%lu,\"fmt\":%lu,\"type\":%lu,\"levels\":%lu,"
	    "\"samples\":%lu,\"surface\":%u,\"blob\":%d}", kind, tex_id(r), (unsigned long)t.width, (unsigned long)t.height, (unsigned long)v,
	    (unsigned long)t.textureType, (unsigned long)t.mipmapLevelCount, (unsigned long)t.sampleCount,
	    t->_iosurface != NULL ? IOSurfaceGetID(t->_iosurface) : 0, b]);
}

static NSString *
cap_stage(const struct lvmtl_stage *s, NSDictionary *bufs, const struct lvmtl_draw *d)
{
	NSMutableString *j = [NSMutableString stringWithString:@"{\"ptr\":["];
	for (unsigned i = 0; i < s->nbuf; i++) {
		const unsigned slot = (unsigned)(s->ptr[i] >> 32), off = (unsigned)s->ptr[i];
		LVBuffer *b = slot < d->nssbo ? bufs[[NSValue valueWithPointer:d->ssbo[slot]]] : nil;
		int n = -1;
		if (b != nil && off < b.length) {
			n = blob((const uint8_t *)b->_mem + off, MIN(b.length - off, CAP_ARG));
		}
		[j appendFormat:@"%s{\"slot\":%u,\"off\":%u,\"len\":%lu,\"blob\":%d}", i ? "," : "", slot, off, (unsigned long)b.length, n];
	}
	[j appendString:@"],\"tex\":["];
	for (unsigned i = 0; i < s->ntex; i++) {
		[j appendFormat:@"%s%@", i ? "," : "", tex_id(s->tex[i])];
	}
	[j appendString:@"]}"];
	return j;
}

static NSString *
bytes_json(const void *p, size_t n)
{
	NSMutableString *j = [NSMutableString stringWithString:@"["];
	for (size_t i = 0; i < n; i++) {
		[j appendFormat:@"%s%u", i ? "," : "", ((const uint8_t *)p)[i]];
	}
	[j appendString:@"]"];
	return j;
}

/* after the pass's work is done (the caller has waited for it) */
void
lv_capture(LVRenderEncoder *e, const struct lvmtl_pass *p, const struct lvmtl_api *g)
{
	static int count;
	static CFAbsoluteTime last;
	const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	const int at = lv_capture_on();
	if (at == 0 || (int)e->_records.count < at || count >= 20 || now - last < 3) {
		return;
	}
	@synchronized ([LVRenderEncoder class]) {
		if (now - last < 3) {
			return;
		}
		count++;
		g->flush(1);
		NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lvcap.bin"];
		NSString *made = [path stringByAppendingString:@".new"];
		if ((out = fopen(made.fileSystemRepresentation, "wb")) == NULL) {
			fprintf(stderr, "LVMetal: capture: cannot write %s\n", made.UTF8String);
			return;
		}
		blobs = 0;
		NSMutableDictionary *bufs = [NSMutableDictionary dictionary], *texs = [NSMutableDictionary dictionary];
		NSMutableDictionary *pipes = [NSMutableDictionary dictionary], *depths = [NSMutableDictionary dictionary];
		for (id o in e->_keep) {
			if ([o isKindOfClass:[LVBuffer class]] && ((LVBuffer *)o)->_gpu != NULL) {
				bufs[[NSValue valueWithPointer:((LVBuffer *)o)->_gpu]] = o;
			} else if ([o isKindOfClass:[LVTexture class]] && [(LVTexture *)o lv_gpuRes] != NULL) {
				texs[[NSValue valueWithPointer:[(LVTexture *)o lv_gpuRes]]] = o;
			} else if ([o isKindOfClass:[LVPipeline class]]) {
				pipes[[NSValue valueWithPointer:((LVPipeline *)o)->_blend]] = o;
			} else if ([o isKindOfClass:[LVDepthState class]]) {
				depths[[NSValue valueWithPointer:((LVDepthState *)o)->_cso]] = o;
			}
		}
		NSMutableString *j = [NSMutableString stringWithFormat:@"{\"t\":\"pass\",\"n\":%d,\"w\":%u,\"h\":%u,\"color\":[", count, p->width, p->height];
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			if (p->color[i] == NULL) {
				continue;
			}
			id<MTLTexture> t = e.pass.colorAttachments[i].texture;
			[j appendFormat:@"%s{\"i\":%u,\"id\":%@,\"fmt\":%lu,\"w\":%lu,\"h\":%lu,\"load\":%u,\"store\":%lu,\"samples\":%lu,\"clear\":[%g,%g,%g,%g]}",
			    [j hasSuffix:@"["] ? "" : ",", i, tex_id(p->color[i]), (unsigned long)t.pixelFormat, (unsigned long)t.width,
			    (unsigned long)t.height, p->load[i], (unsigned long)e.pass.colorAttachments[i].storeAction, (unsigned long)t.sampleCount,
			    p->clear[i][0], p->clear[i][1], p->clear[i][2], p->clear[i][3]];
		}
		id<MTLTexture> dt = e.pass.depthAttachment.texture, st = e.pass.stencilAttachment.texture;
		[j appendFormat:@"],\"depth\":{\"id\":%@,\"dfmt\":%lu,\"sfmt\":%lu,\"same\":%d,\"w\":%lu,\"h\":%lu,\"load\":%u,\"sload\":%u,\"clear\":%g,\"sclear\":%u}}",
		    tex_id(p->depth), (unsigned long)dt.pixelFormat, (unsigned long)st.pixelFormat, dt == st, (unsigned long)dt.width,
		    (unsigned long)dt.height, p->depth_load, p->stencil_load, p->clear_depth, p->clear_stencil];
		text(j);
		unsigned n = 0;
		for (NSData *rec in e->_records) {
			@autoreleasepool {
				const struct lvmtl_draw *d = rec.bytes;
				LVPipeline *pi = pipes[[NSValue valueWithPointer:d->blend]];
				LVDepthState *ds = depths[[NSValue valueWithPointer:d->depth]];
				NSString *vs = cap_stage(&d->vs, bufs, d), *fs = cap_stage(&d->fs, bufs, d);
				unsigned lo = d->start, hi = d->start + d->count - 1;
				int ib = -1;
				LVBuffer *ix = d->index != NULL ? bufs[[NSValue valueWithPointer:d->index]] : nil;
				if (ix != nil) {
					const size_t from = d->index_offset + (size_t)d->start * d->index_size;
					const size_t size = (size_t)d->count * d->index_size;
					if (from + size <= ix.length) {
						const uint8_t *q = (const uint8_t *)ix->_mem + from;
						ib = blob(q, size);
						lo = 0xffffffffu;
						hi = 0;
						for (unsigned k = 0; k < d->count; k++) {
							const unsigned v = d->index_size == 4 ? ((const uint32_t *)(const void *)q)[k] : ((const uint16_t *)(const void *)q)[k];
							if (v != (d->index_size == 4 ? 0xffffffffu : 0xffffu)) {
								lo = MIN(lo, v);
								hi = MAX(hi, v);
							}
						}
					}
				}
				NSMutableString *vbs = [NSMutableString string];
				for (unsigned k = 0; pi != nil && k < pi->_nvb; k++) {
					LVBuffer *b = bufs[[NSValue valueWithPointer:d->vb[k]]];
					const size_t len = b.length, from = d->vb_offset[k];
					const int vb = b != nil && from < len ? blob((const uint8_t *)b->_mem + from, MIN(len - from, CAP_VERTS)) : -1;
					[vbs appendFormat:@"%s{\"off\":%zu,\"len\":%zu,\"blob\":%d}", k ? "," : "", from, len, vb];
				}
				NSData *sum = n < e->_sums.count ? e->_sums[n] : nil;
				uint64_t was = 0;
				[sum getBytes:&was length:8];
				text([NSString stringWithFormat:@"{\"t\":\"draw\",\"n\":%u,\"name\":\"%@\",\"prim\":%u,\"start\":%u,\"count\":%u,\"inst\":%u,\"basev\":%d,"
				    "\"basei\":%u,\"isize\":%u,\"ioff\":%u,\"iblob\":%d,\"ilen\":%lu,\"lo\":%u,\"hi\":%u,\"vb\":[%@],\"attr\":%@,\"vs\":%@,\"fs\":%@,"
				    "\"vp\":[%g,%g,%g,%g,%g,%g],\"sc\":[%d,%d,%d,%d],\"cull\":%u,\"ccw\":%u,\"bias\":[%g,%g,%g],\"ref\":[%u,%u],"
				    "\"blend\":%@,\"dss\":%@,\"changed\":%d}", n, pi != nil ? pi->_names : @"?", d->prim, d->start, d->count, d->instances,
				    d->base_vertex, d->base_instance, d->index_size, d->index_offset, ib, (unsigned long)ix.length, lo, hi, vbs,
				    pi != nil ? bytes_json(pi->_at, sizeof(pi->_at)) : @"[]", vs, fs, d->viewport[0], d->viewport[1], d->viewport[2],
				    d->viewport[3], d->viewport[4], d->viewport[5], d->scissor[0], d->scissor[1], d->scissor[2], d->scissor[3], d->cull,
				    d->front_ccw, d->bias, d->bias_slope, d->bias_clamp, d->stencil_ref[0], d->stencil_ref[1],
				    pi != nil ? bytes_json(&pi->_bd, sizeof(pi->_bd)) : @"[]", ds != nil ? bytes_json(&ds->_dd, sizeof(ds->_dd)) : @"[]",
				    sum != nil && was != lv_capture_sum(d, e->_keep)]);
				n++;
			}
		}
		for (LVTexture *t in texs.allValues) {
			@autoreleasepool {
				cap_texture(t, g, "read");
			}
		}
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			id t = e.pass.colorAttachments[i].texture;
			if (t != nil && [t isKindOfClass:[LVTexture class]]) {
				cap_texture(t, g, "color");
			}
		}
		if (dt != nil && [(id)dt isKindOfClass:[LVTexture class]]) {
			cap_texture((LVTexture *)dt, g, "depth");
		}
		@synchronized ([LVBuffer class]) {
			for (NSString *s in blits) {
				text(s);
			}
		}
		const long size = ftell(out);
		const BOOL bad = ferror(out) != 0;
		fclose(out);
		out = NULL;
		if (!bad) {
			rename(made.fileSystemRepresentation, path.fileSystemRepresentation);
		}
		fprintf(stderr, "LVMetal: capture %d: %u draws, %ld bytes%s: %s\n", count, n, size, bad ? " (write error)" : "", path.UTF8String);
		last = CFAbsoluteTimeGetCurrent();
	}
}
