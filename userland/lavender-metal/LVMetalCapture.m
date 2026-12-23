/*
 * tulip: one render pass written to a file, to look at on the PC (tools/metal/lvcap.py): targets, states, and for every draw
 * its functions, buffers, vertices, indices and textures as they were when the GPU had done it.
 *
 * Boot-args, or variables of the environment: lv_metal_capp=NAME the process (the start of its name), lv_metal_cap=N passes of N draws or more (default 20).
 * The file is <the app's temporary directory>/lvcap.bin, of the newest such pass (one in three seconds, 20 at most).
 * lv_metal_capn=N: every pass, 20 at most, that has a draw of just N vertices or indices, each to a file of its own (lvcap-1.bin ...), while there is
 * a file /private/var/tmp/lvcapgo.
 * Layout: records of { char tag[4]; uint32_t size; bytes }: "TEXT" is a line of JSON, "BLOB" are bytes the lines after it
 * name by number (0, 1, 2 ... in the order they come).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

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
	const char *const env = getenv("lv_metal_capp");        /* (launchctl setenv: no boot for it) */
	if (env != NULL) {
		return env[0] != 0 && strncmp(getprogname(), env, strlen(env)) == 0;
	}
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
	if (at == 0 || (int)e->_recs.n < at || count >= 20) {
		return;
	}
	static int only = -1;
	if (only < 0) {
		only = MAX(lv_bootarg("lv_metal_capn", 0), 0);
	}
	BOOL has = only == 0;
	for (unsigned i = 0; !has && i < e->_recs.n; i++) {
		has = lv_rec_at(&e->_recs, i)->d.count == (unsigned)only;
	}
	if (!has || (only == 0 && now - last < 3) || (only != 0 && access("/private/var/tmp/lvcapgo", F_OK) != 0)) {
		return;
	}
	@synchronized ([LVRenderEncoder class]) {
		if (only == 0 && now - last < 3) {
			return;
		}
		count++;
		g->flush(1);
		NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:only == 0 ? @"lvcap.bin" :
		    [NSString stringWithFormat:@"lvcap-%d.bin", count]];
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
		while (n < e->_recs.n) {
			@autoreleasepool {
				const struct lvmtl_draw *d = &lv_rec_at(&e->_recs, n)->d;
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

/*
 * tulip: what a process' next command buffers do, asked for while it runs (no boot-arg): the file /private/var/tmp/lvframe
 * holding "NAME N" makes the process NAME write its next N command buffers to /private/var/tmp/lvframe.txt - a line for
 * each encoder and each draw. Looked for once a second. Both files may lie in the process' own temporary directory, too: a
 * WebKit one sees no other.
 */
bool lv_frame_timed;
static FILE *lv_frame_file;

static int lv_frame_want;       /* the third word: 1 times, 2 also the targets' pixels */

/* t: the pass's first target. With 2, a small one: what it holds now, 6 x 8 of its pixels (32 bits each: as they lie in memory) */
void
lv_frame_took(unsigned pass, double seconds, id<MTLTexture> t)
{
	FILE *f = lv_frame_file;
	if (f == NULL) {
		return;
	}
	fprintf(f, "  took %u: %.2f ms\n", pass, seconds * 1e3);
	const struct lvmtl_api *g = lv_gpu();
	if (lv_frame_want < 2 || g == NULL || ![(id)t isKindOfClass:[LVTexture class]] || [(LVTexture *)t lv_gpuRes] == NULL ||
	    lv_bpp(t.pixelFormat) != 4 || t.width * t.height > 128 * 128) {
		return;
	}
	const unsigned w = (unsigned)t.width, h = (unsigned)t.height;
	uint32_t *px = malloc((size_t)w * h * 4);
	if (px == NULL) {
		return;
	}
	g->texture_download([(LVTexture *)t lv_gpuRes], 0, 0, 0, 0, w, h, px, (size_t)w * 4);
	fprintf(f, "  holds %u: %p %ux%u fmt %lu levels %lu\n", pass, (__bridge void *)t, w, h, (unsigned long)t.pixelFormat,
	    (unsigned long)t.mipmapLevelCount);
	for (unsigned y = 0; y < 8; y++) {
		fprintf(f, "   ");
		for (unsigned x = 0; x < 6; x++) {
			fprintf(f, " %08x", px[(size_t)(h * (2 * y + 1) / 16) * w + w * (2 * x + 1) / 12]);
		}
		fprintf(f, "\n");
	}
	free(px);
}

/* a buffer's bytes for one of a draw's pointers or vertex buffers; NULL: not had, or fewer than n */
static const uint8_t *
lv_draw_bytes(NSDictionary *bufs, lvmtl_res *r, size_t off, size_t n)
{
	LVBuffer *b = r != NULL ? bufs[[NSValue valueWithPointer:r]] : nil;
	return b != nil && b->_mem != NULL && off + n <= b.length ? (const uint8_t *)b->_mem + off : NULL;
}

/* where a draw of CoreAnimation's goes on its target (position: attribute 0, four floats; the matrix: the vertex function's
 * first buffer) and the colour of its first vertex (attribute 3) */
static void
lv_draw_where(FILE *f, const struct lvmtl_draw *d, LVPipeline *p, NSDictionary *bufs)
{
	const struct lvmtl_attr *a = &p->_at[0], *c = &p->_at[3];
	const unsigned slot = (unsigned)(d->vs.ptr[0] >> 32);
	const float *m = slot < d->nssbo ? (const float *)lv_draw_bytes(bufs, d->ssbo[slot], (uint32_t)d->vs.ptr[0], 64) : NULL;
	if (m == NULL || a->format == 0 || a->stride == 0 || d->count > 256) {
		return;
	}
	const uint8_t *ix = d->index != NULL ? lv_draw_bytes(bufs, d->index, d->index_offset + (size_t)d->start * d->index_size,
	    (size_t)d->count * d->index_size) : NULL;
	float x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f;
	for (unsigned i = 0; i < d->count; i++) {
		size_t v = d->index == NULL ? d->start + i : ix == NULL ? 0 : d->index_size == 4 ? ((const uint32_t *)ix)[i] : ((const uint16_t *)ix)[i];
		v += (size_t)d->base_vertex;
		const float *q = (const float *)lv_draw_bytes(bufs, d->vb[0], d->vb_offset[0] + a->offset + v * a->stride, 16);
		if (q == NULL) {
			return;
		}
		const float w = m[3] * q[0] + m[7] * q[1] + m[11] * q[2] + m[15] * q[3];
		const float x = d->viewport[0] + d->viewport[2] * ((m[0] * q[0] + m[4] * q[1] + m[8] * q[2] + m[12] * q[3]) / w + 1) / 2;
		const float y = d->viewport[1] + d->viewport[3] * (1 - (m[1] * q[0] + m[5] * q[1] + m[9] * q[2] + m[13] * q[3]) / w) / 2;
		x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y);
	}
	fprintf(f, "; at %.1f,%.1f to %.1f,%.1f", x0, y0, x1, y1);
	const uint8_t *k = c->format != 0 ? lv_draw_bytes(bufs, d->vb[0], d->vb_offset[0] + c->offset, 16) : NULL;
	if (k != NULL) {
		fprintf(f, " colour fmt %u %08x %08x %08x %08x", c->format, ((const uint32_t *)k)[0], ((const uint32_t *)k)[1],
		    ((const uint32_t *)k)[2], ((const uint32_t *)k)[3]);
	}
}

void
lv_frame_log(NSArray *passes, NSArray *drawables)
{
	static CFAbsoluteTime last;
	static int left, no, timed;
	FILE *f = lv_frame_file;
	static NSMutableArray *seen;
	const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (left == 0) {
		if (lv_frame_timed || f != NULL) {      /* (the last one's times are written now) */
			lv_frame_timed = false;
			lv_frame_file = NULL;
			if (f != NULL) {
				fclose(f);
			}
		}
		static unsigned asked;
		if (now - last < 1 && ++asked > 64) {   /* (the first ones each time: a WebKit process is short) */
			return;
		}
		last = now;
		NSString *path = @"/private/var/tmp/lvframe";
		FILE *ask = fopen(path.fileSystemRepresentation, "r");
		if (ask == NULL) {
			path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lvframe"];
			ask = fopen(path.fileSystemRepresentation, "r");
		}
		if (ask == NULL) {
			return;
		}
		static struct timespec done;
		struct stat st = { 0 };
		if (fstat(fileno(ask), &st) != 0 || (st.st_mtimespec.tv_sec == done.tv_sec && st.st_mtimespec.tv_nsec == done.tv_nsec)) {
			fclose(ask);
			return;
		}
		done = st.st_mtimespec;                 /* (another user's file in a sticky directory: it stays) */
		char who[64] = "";
		int n = 0;
		timed = 0;
		const int got = fscanf(ask, "%63s %d %d", who, &n, &timed);
		fclose(ask);
		if (got < 2 || strcmp(who, getprogname()) != 0) {
			return;
		}
		f = lv_frame_file = fopen([path stringByAppendingString:@".txt"].fileSystemRepresentation, "w");
		left = f != NULL ? n : 0;
		no = 0;
		seen = [NSMutableArray array];
		if (left <= 0) {
			return;
		}
	}
	lv_frame_timed = timed != 0;
	lv_frame_want = timed;
	fprintf(f, "== %d at %.4f: %lu encoders, %lu drawables\n", no++, now, (unsigned long)passes.count, (unsigned long)drawables.count);
	for (id enc in passes) {
		if (![enc isKindOfClass:[LVRenderEncoder class]]) {
			fprintf(f, "  %s", object_getClassName(enc));
			if ([enc isKindOfClass:[LVBlitEncoder class]]) {
				LVBlitEncoder *b = enc;
				fprintf(f, ": %lu copies, %u to a buffer;", (unsigned long)b->_ops.count, b->_back);
				for (id<MTLTexture> t in b->_used) {
					fprintf(f, " %p %lux%lu fmt %lu", (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height,
					    (unsigned long)t.pixelFormat);
				}
			}
			fprintf(f, "\n");
			continue;
		}
		LVRenderEncoder *e = enc;
		NSMutableDictionary *pipes = [NSMutableDictionary dictionary], *texs = [NSMutableDictionary dictionary],
		    *bufs = [NSMutableDictionary dictionary];
		for (id o in e->_keep) {
			if ([o isKindOfClass:[LVPipeline class]]) {
				pipes[[NSValue valueWithPointer:((LVPipeline *)o)->_blend]] = o;
			} else if ([o isKindOfClass:[LVTexture class]] && [(LVTexture *)o lv_gpuRes] != NULL) {
				texs[[NSValue valueWithPointer:[(LVTexture *)o lv_gpuRes]]] = o;
			} else if ([o isKindOfClass:[LVBuffer class]] && ((LVBuffer *)o)->_gpu != NULL) {
				bufs[[NSValue valueWithPointer:((LVBuffer *)o)->_gpu]] = o;
			}
		}
		fprintf(f, "  pass %lu draws:", (unsigned long)e->_recs.n);
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			MTLRenderPassColorAttachmentDescriptor *a = e.pass.colorAttachments[i];
			id<MTLTexture> t = a.texture;
			if (t != nil) {
				IOSurfaceRef s = [(id)t isKindOfClass:[LVTexture class]] ? ((LVTexture *)t)->_iosurface : NULL;
				fprintf(f, " color%u %p %lux%lu fmt %lu surface %u load %lu store %lu", i, (__bridge void *)t, (unsigned long)t.width,
				    (unsigned long)t.height, (unsigned long)t.pixelFormat, s != NULL ? IOSurfaceGetID(s) : 0, (unsigned long)a.loadAction,
				    (unsigned long)a.storeAction);
			}
		}
		fprintf(f, "\n");
		for (unsigned k = 0; k < e->_recs.n; k++) {
			const struct lvmtl_draw *d = &lv_rec_at(&e->_recs, k)->d;
			LVPipeline *p = pipes[[NSValue valueWithPointer:d->blend]];
			if (p != nil && ![seen containsObject:p]) {
				[seen addObject:p];
			}
			fprintf(f, "    %p %s n %u x %u, scissor %d,%d %dx%d, vp %.0f,%.0f %.0fx%.0f%s", (__bridge void *)p, p != nil ? p->_names.UTF8String : "?", d->count, d->instances,
			    d->scissor[0], d->scissor[1], d->scissor[2], d->scissor[3], d->viewport[0], d->viewport[1], d->viewport[2], d->viewport[3],
			    lvmtl_reads_target(d) ? ", READS TARGET" : "");
			for (unsigned i = 0; i < d->fs.ntex; i++) {
				LVTexture *t = d->fs.tex[i] != NULL ? texs[[NSValue valueWithPointer:d->fs.tex[i]]] : nil;
				if (t != nil) {
					fprintf(f, "; tex%u %p %lux%lu fmt %lu%s", i, (__bridge void *)t, (unsigned long)t.width, (unsigned long)t.height,
					    (unsigned long)t.pixelFormat, t->_canvas ? " canvas" : t->_iosurface != NULL ? " surface" : t->_inBuffer ? " buffer" : "");
				}
			}
			if (p != nil) {
				lv_draw_where(f, d, p, bufs);
			}
			fprintf(f, "\n");
		}
	}
	fflush(f);
	if (--left == 0) {
		for (LVPipeline *p in seen) {           /* the pipelines met: blending, and the functions' constants */
			fprintf(f, "pipeline %p %s: blend %u (rgb %u: %u %u, a %u: %u %u) mask %u;", (__bridge void *)p, p->_names.UTF8String,
			    p->_bd.rt[0].enable, p->_bd.rt[0].rgb_op, p->_bd.rt[0].src_rgb, p->_bd.rt[0].dst_rgb, p->_bd.rt[0].a_op,
			    p->_bd.rt[0].src_a, p->_bd.rt[0].dst_a, p->_bd.rt[0].write_mask);
			for (int st = 0; st < 2; st++) {
				NSData *sp_of = p->_air[st] != nil ? p->_air[st]->_specs : p->_fspecs[st];
				const struct lvmtl_spec *sp = sp_of.bytes;
				fprintf(f, " %s key %016llx", st ? "fs" : "vs", p->_air[st] != nil ? (unsigned long long)p->_air[st]->_key : 0ull);
				for (NSUInteger k = 0; k < sp_of.length / sizeof(*sp); k++) {
					if (sp[k].id < 3 + 65536 || sp[k].id >= 0x40000) {
						fprintf(f, " %u=%llx", sp[k].id - 3, (unsigned long long)sp[k].bits);
					}
				}
			}
			fprintf(f, "\n");
		}
		seen = nil;
	}
}
