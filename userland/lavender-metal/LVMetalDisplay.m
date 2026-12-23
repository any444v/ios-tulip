/*
 * tulip: the display's frames when backboardd draws with Metal (the default).
 *
 * CoreAnimation draws only what changed since the last frame, into one of two surfaces that take turns, and starts on a
 * surface the panel may still be showing. So, as for OpenGL ES (../lavender-gpu/patch_canvas.py, patch_scanout.py):
 *  - every texture of the display's surfaces is one texture of our own, the canvas. It always holds the last frame, and it
 *    is tiled and compressed (the frame's layers over each other go through the memory's bandwidth, which is the limit);
 *  - at the end of a command buffer that drew on it, what changed is copied to one of four surfaces of our own that the
 *    display does not hold, and CoreAnimation's surface names it (IOSurface value "lv-show": the kernel shows that one).
 * A surface shown before misses the changes since: each has the rectangle it is behind by.
 * Boot-arg lv_metal_canvas=0: drawn into CoreAnimation's surfaces themselves.
 */
#import "LVMetalObjects.h"
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct lv_box { int x0, y0, x1, y1; };          /* x1 <= x0: nothing */

#define LV_SCANS 4
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static lvmtl_res *canvas, *canvas_srgb;
static unsigned canvas_w, canvas_h;
static struct lv_box drawn;                     /* on the canvas since the last copy out */
static IOSurfaceRef drawn_for;                  /* the surface CoreAnimation meant (+1) */
static struct {
	IOSurfaceRef surface;
	lvmtl_res *res;
	struct lv_box behind;
} scans[LV_SCANS];
static int scan_last = -1;

static void
lv_box_add(struct lv_box *a, struct lv_box b)
{
	if (b.x1 <= b.x0 || b.y1 <= b.y0) {
		return;
	}
	if (a->x1 <= a->x0 || a->y1 <= a->y0) {
		*a = b;
		return;
	}
	a->x0 = MIN(a->x0, b.x0);
	a->y0 = MIN(a->y0, b.y0);
	a->x1 = MAX(a->x1, b.x1);
	a->y1 = MAX(a->y1, b.y1);
}

/* the canvas, for a texture of one of the display's surfaces; NULL: this surface is not one */
lvmtl_res *
lv_canvas_for(const struct lvmtl_api *g, IOSurfaceRef s, MTLPixelFormat format, NSUInteger w, NSUInteger h)
{
	static int on = -1;
	if (on < 0) {
		on = strcmp(getprogname(), "backboardd") == 0 && lv_bootarg("lv_metal_canvas", 1) != 0;
	}
	if (!on || (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatBGRA8Unorm_sRGB) || w * h < 1000000 || h < w ||
	    g->texture_copy_box == NULL) {
		return NULL;
	}
	CFTypeRef pool = IOSurfaceCopyValue(s, CFSTR("lv-pool"));       /* (the kernel says so of the display's: xnu 1209) */
	if (pool == NULL) {
		return NULL;
	}
	CFRelease(pool);
	os_unfair_lock_lock(&lock);
	if (canvas == NULL) {
		canvas = g->texture_create(MTLPixelFormatBGRA8Unorm, MTLTextureType2D, (unsigned)w, (unsigned)h, 1, 1, 1,
		    (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget));
		if (canvas != NULL) {
			canvas_w = (unsigned)w;
			canvas_h = (unsigned)h;
			g->texture_zero(canvas);
		}
		fprintf(stderr, "LVMetal: canvas %ux%u for the display: %s\n", (unsigned)w, (unsigned)h, canvas != NULL ? "ok" : "no");
	}
	lvmtl_res *r = canvas_w == w && canvas_h == h ? canvas : NULL;
	if (r != NULL && format != MTLPixelFormatBGRA8Unorm) {
		if (canvas_srgb == NULL) {
			canvas_srgb = g->texture_view(canvas, 0, 1, 0, 1, (unsigned)format);
		}
		r = canvas_srgb;
	}
	os_unfair_lock_unlock(&lock);
	return r;
}

/* a pass drew on the canvas in place of surface s, inside this rectangle (no width: all of it) */
void
lv_canvas_drawn(IOSurfaceRef s, int x, int y, int w, int h)
{
	const struct lv_box all = { 0, 0, (int)canvas_w, (int)canvas_h };
	struct lv_box b = { x, y, x + w, y + h };
	if (w <= 0) {
		b = all;
	}
	b.x0 = MAX(b.x0, 0);
	b.y0 = MAX(b.y0, 0);
	b.x1 = MIN(b.x1, all.x1);
	b.y1 = MIN(b.y1, all.y1);
	os_unfair_lock_lock(&lock);
	lv_box_add(&drawn, b);
	if (drawn_for != s) {
		if (drawn_for != NULL) {
			CFRelease(drawn_for);
		}
		drawn_for = (IOSurfaceRef)CFRetain(s);
	}
	os_unfair_lock_unlock(&lock);
}

static bool
lv_scan_make(const struct lvmtl_api *g, unsigned i, IOSurfaceRef like)
{
	NSDictionary *d = @{
		@"IOSurfaceWidth": @(IOSurfaceGetWidth(like)),
		@"IOSurfaceHeight": @(IOSurfaceGetHeight(like)),
		@"IOSurfaceBytesPerElement": @(IOSurfaceGetBytesPerElement(like)),
		@"IOSurfaceBytesPerRow": @(IOSurfaceGetBytesPerRow(like)),
		@"IOSurfaceAllocSize": @(IOSurfaceGetAllocSize(like)),
		@"IOSurfacePixelFormat": @(IOSurfaceGetPixelFormat(like)),
	};
	scans[i].surface = IOSurfaceCreate((__bridge CFDictionaryRef)d);
	if (scans[i].surface == NULL) {
		return false;
	}
	scans[i].res = g->texture_iosurface(IOSurfaceGetID(scans[i].surface), MTLPixelFormatBGRA8Unorm, canvas_w, canvas_h);
	if (scans[i].res == NULL) {
		CFRelease(scans[i].surface);
		scans[i].surface = NULL;
		return false;
	}
	scans[i].behind = (struct lv_box){ 0, 0, (int)canvas_w, (int)canvas_h };
	return true;
}

/* before the submission of a command buffer: what it drew on the canvas goes to the surface to be shown */
void
lv_canvas_show(const struct lvmtl_api *g)
{
	os_unfair_lock_lock(&lock);
	IOSurfaceRef s = drawn_for;
	const struct lv_box d = drawn;
	drawn_for = NULL;
	drawn = (struct lv_box){ 0 };
	if (s == NULL) {
		os_unfair_lock_unlock(&lock);
		return;
	}
	int pick = -1;
	for (unsigned i = 0; i < LV_SCANS; i++) {
		if (scans[i].surface == NULL && !lv_scan_make(g, i, s)) {
			static int told;
			if (told++ < 4) {
				fprintf(stderr, "LVMetal: no surface %u to show frames from\n", i);
			}
			continue;
		}
		lv_box_add(&scans[i].behind, d);
	}
	for (int n = 1; n <= LV_SCANS && pick < 0; n++) {
		const int i = (scan_last + n) % LV_SCANS;
		if (scans[i].surface != NULL && !IOSurfaceIsInUse(scans[i].surface)) {
			pick = i;
		}
	}
	if (pick < 0) {                         /* (all held: the one shown longest ago) */
		pick = (scan_last + 1) % LV_SCANS;
	}
	if (scans[pick].surface != NULL) {
		const struct lv_box b = scans[pick].behind;
		if (b.x1 > b.x0 && b.y1 > b.y0) {
			g->texture_copy_box(scans[pick].res, 0, 0, (unsigned)b.x0, (unsigned)b.y0, canvas, 0, 0, (unsigned)b.x0, (unsigned)b.y0,
			    (unsigned)(b.x1 - b.x0), (unsigned)(b.y1 - b.y0));
		}
		scans[pick].behind = (struct lv_box){ 0 };
		scan_last = pick;
		IOSurfaceSetValue(s, CFSTR("lv-show"), (__bridge CFTypeRef)@((int)IOSurfaceGetID(scans[pick].surface)));
	}
	os_unfair_lock_unlock(&lock);
	CFRelease(s);
}

/*
 * Matrices, indices and positions are in the GPU's memory, which the CPU does not cache: a load takes 170 ns whatever its size,
 * and only loads of 8 bytes or more, one after the other, share it. A rectangle was 120 loads, 5 % of a core while scrolling:
 * now each thing is read once and as wide as it goes, and the matrix (the same for a whole pass) once a pass.
 */
static inline void
lv_read(void *to, const void *from, size_t n)
{
	uint8_t *t = to;
	const uint8_t *f = from;
	for (; n >= 16; n -= 16, t += 16, f += 16) {
		__asm__ volatile("ldr q0, [%1]\n str q0, [%0]" : : "r"(t), "r"(f) : "v0", "memory");
	}
	if (n >= 8) {
		*(uint64_t *)(void *)t = *(const volatile uint64_t *)(const void *)f;
		n -= 8, t += 8, f += 8;
	}
	if (n >= 4) {
		*(uint32_t *)(void *)t = *(const volatile uint32_t *)(const void *)f;
	}
}

/* what lv_rect_of read last */
struct lv_seen {
	const float *matrix;
	float m[16];
};

/* the pixels all of whose area a draw covers, when it is a rectangle along the axes; NO: it is something else */
static bool
lv_rect_of(const struct lv_rec *r, struct lv_box *b, struct lv_seen *seen)
{
	float x[6], y[6], x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f, corner[6][4];
	const float *const m = seen->m;
	uint32_t ix[6];
	if (seen->matrix != r->matrix) {
		seen->matrix = r->matrix;
		lv_read(seen->m, r->matrix, sizeof(seen->m));
	}
	if (r->idx == NULL) {
		for (unsigned i = 0; i < 6; i++) {
			ix[i] = r->d.start + i;
		}
	} else if (r->d.index_size == 4) {
		lv_read(ix, r->idx, 24);
	} else {
		uint16_t half[6];
		lv_read(half, r->idx, 12);
		for (unsigned i = 0; i < 6; i++) {
			ix[i] = half[i];
		}
	}
	for (unsigned i = 0; i < 6; i++) {
		unsigned same = 0;
		while (same < i && ix[same] != ix[i]) {
			same++;
		}
		float *const q = corner[i];
		if (same < i) {
			memcpy(q, corner[same], 16);
		} else {
			lv_read(q, r->pos + ((size_t)ix[i] + (size_t)r->d.base_vertex) * r->stride, 16);
		}
		const float w = m[3] * q[0] + m[7] * q[1] + m[11] * q[2] + m[15] * q[3];
		const float z = m[2] * q[0] + m[6] * q[1] + m[10] * q[2] + m[14] * q[3];
		if (!(w > 0.999f && w < 1.001f) || !(z >= 0 && z <= 1)) {
			return false;
		}
		x[i] = r->d.viewport[0] + r->d.viewport[2] * ((m[0] * q[0] + m[4] * q[1] + m[8] * q[2] + m[12] * q[3]) / w + 1) / 2;
		y[i] = r->d.viewport[1] + r->d.viewport[3] * (1 - (m[1] * q[0] + m[5] * q[1] + m[9] * q[2] + m[13] * q[3]) / w) / 2;
		x0 = MIN(x0, x[i]);
		x1 = MAX(x1, x[i]);
		y0 = MIN(y0, y[i]);
		y1 = MAX(y1, y[i]);
	}
	if (!(x1 - x0 >= 1) || !(y1 - y0 >= 1) || !(x0 > -30000 && y0 > -30000 && x1 < 30000 && y1 < 30000)) {
		return false;
	}
	/* each triangle three of the corners, the two leaving out opposite ones */
	unsigned missing[2];
	for (unsigned t = 0; t < 2; t++) {
		unsigned have = 0;
		for (unsigned i = 3 * t; i < 3 * t + 3; i++) {
			const bool right = x1 - x[i] < 0.01f, left = x[i] - x0 < 0.01f, low = y1 - y[i] < 0.01f, high = y[i] - y0 < 0.01f;
			if (!(right || left) || !(low || high)) {
				return false;
			}
			have |= 1u << (right | low << 1);
		}
		missing[t] = 15 & ~have;
		if ((missing[t] & (missing[t] - 1)) != 0 || missing[t] == 0) {
			return false;
		}
	}
	if (!((missing[0] | missing[1]) == 9 || (missing[0] | missing[1]) == 6)) {
		return false;
	}
	*b = (struct lv_box){ (int)ceilf(x0 - 0.01f), (int)ceilf(y0 - 0.01f), (int)floorf(x1 + 0.01f), (int)floorf(y1 + 0.01f) };
	return true;
}

/*
 * CoreAnimation begins a frame by filling the screen up to five times (a clear for each layer that wants one), and then draws
 * an opaque wallpaper over it: in an Apple GPU nothing of that reaches a pixel's shader. Here the draws whose every pixel a
 * later opaque rectangle of the pass writes again are left out. A draw that reads the target needs what is under it: nothing
 * before it is left out for what comes after.
 */
unsigned
lv_covered(const struct lv_recs *records, int w, int h, uint8_t *skip)
{
	struct lv_box over[4];
	struct lv_seen seen = { .matrix = NULL };
	unsigned nover = 0, n = 0;
	for (unsigned i = records->n; i-- > 0;) {
		const struct lv_rec *r = lv_rec_at(records, i);
		const struct lvmtl_draw *d = &r->d;
		/* where it can write at all */
		struct lv_box b = { MAX(0, (int)floorf(d->viewport[0])), MAX(0, (int)floorf(d->viewport[1])),
			MIN(w, (int)ceilf(d->viewport[0] + d->viewport[2])), MIN(h, (int)ceilf(d->viewport[1] + d->viewport[3])) };
		if (d->scissor[2] > 0) {
			b.x0 = MAX(b.x0, d->scissor[0]);
			b.y0 = MAX(b.y0, d->scissor[1]);
			b.x1 = MIN(b.x1, d->scissor[0] + d->scissor[2]);
			b.y1 = MIN(b.y1, d->scissor[1] + d->scissor[3]);
		}
		struct lv_box q;
		/* (nothing over it that could cover it, and it covers nothing itself: where it is does not matter) */
		const bool rect = r->matrix != NULL && (nover > 0 || r->opaque) && lv_rect_of(r, &q, &seen);
		if (rect) {             /* (its edge pixels too: those it covers in part) */
			b.x0 = MAX(b.x0, q.x0 - 1);
			b.y0 = MAX(b.y0, q.y0 - 1);
			b.x1 = MIN(b.x1, q.x1 + 1);
			b.y1 = MIN(b.y1, q.y1 + 1);
		}
		skip[i] = 0;
		for (unsigned k = 0; k < nover && r->matrix != NULL; k++) {
			skip[i] |= b.x0 >= over[k].x0 && b.y0 >= over[k].y0 && b.x1 <= over[k].x1 && b.y1 <= over[k].y1;
		}
		if (skip[i]) {
			n++;
			continue;
		}
		if (d->fbtex[0] | d->fbtex[1] | d->fbtex[2] | d->fbtex[3]) {
			nover = 0;
			continue;
		}
		if (!r->opaque || !rect) {
			continue;
		}
		q.x0 = MAX(q.x0, b.x0);
		q.y0 = MAX(q.y0, b.y0);
		q.x1 = MIN(q.x1, b.x1);
		q.y1 = MIN(q.y1, b.y1);
		const int64_t area = (int64_t)MAX(q.x1 - q.x0, 0) * MAX(q.y1 - q.y0, 0);
		if (area < 4096) {
			continue;
		}
		unsigned to = nover;
		if (nover == 4) {       /* (the smallest one goes) */
			int64_t least = area;
			for (unsigned k = 0; k < 4; k++) {
				const int64_t a = (int64_t)(over[k].x1 - over[k].x0) * (over[k].y1 - over[k].y0);
				if (a < least) {
					least = a;
					to = k;
				}
			}
			if (to == 4) {
				continue;
			}
		} else {
			nover++;
		}
		over[to] = q;
	}
	return n;
}
