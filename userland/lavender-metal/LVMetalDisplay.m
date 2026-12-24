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
 *  - when the screen lies on its side CoreAnimation's textures lie on the upright surfaces turned (MTLTextureDescriptor's rotation):
 *    there is a second canvas that lies so too, and it is turned on its way to the surface.
 * Boot-arg lv_metal_canvas=0: drawn into CoreAnimation's surfaces themselves.
 *  - what a frame begins with, when it is the same as in the frames before (the wallpaper's layers), is kept in a picture
 *    (lv_memo_begin);
 *  - what later draws of the same frame hide is not drawn (lv_hide).
 */
#import "LVMetalObjects.h"
#include <math.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define LV_SCANS 4
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static lvmtl_res *canvas, *canvas_srgb;
static unsigned canvas_w, canvas_h;
static lvmtl_res *aside, *aside_srgb;           /* the canvas of a screen on its side: canvas_h x canvas_w */
static unsigned aside_turn;                     /* (its textures' rotation) */
static bool on_aside;                           /* which of the two has the last frame */
static struct lv_box behind_aside;              /* (while it is that one) where the upright canvas has not got it, upright */
/*
 * On the canvas since the last copy out, by the command buffer a thread is at. (CoreAnimation draws the pictures of applications
 * that open and close in a thread of its own, one or two passes a command buffer: with one place for all, each of those had a frame
 * of the other thread copied out as far as it had come, the whole screen, up to five times a frame.)
 */
static struct lv_drawn {
	IOSurfaceRef surface;                   /* the one CoreAnimation meant (+1); NULL: a free place */
	pthread_t by;
	struct lv_box box;                      /* as it lies on the surface */
} drawns[4];
static struct {
	IOSurfaceRef surface;
	lvmtl_res *res;
	struct lv_box behind;
} scans[LV_SCANS];
static int scan_last = -1, scan_before = -1;     /* the two shown last */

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
lv_canvas_for(const struct lvmtl_api *g, IOSurfaceRef s, MTLPixelFormat format, NSUInteger w, NSUInteger h, unsigned turn, bool target)
{
	static int on = -1;
	if (on < 0) {
		on = strcmp(getprogname(), "backboardd") == 0 && lv_bootarg("lv_metal_canvas", 1) != 0;
	}
	const bool side = (turn & 1) != 0;
	const unsigned up_w = (unsigned)(side ? h : w), up_h = (unsigned)(side ? w : h);       /* the surface's */
	if (!on || (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatBGRA8Unorm_sRGB) || w * h < 1000000 || up_h < up_w ||
	    turn == 2 || g->texture_copy_box == NULL || (side && g->texture_turn == NULL)) {
		return NULL;
	}
	/*
	 * (the kernel says "lv-pool" of the display's, xnu 1209, of the drawables of a full screen app and of CoreAnimation's snapshots
	 * as large as the screen: those went on the canvas too, and the screen had a poster's picture until all of it was drawn anew)
	 */
	for (int i = 0; i < (target ? 2 : 1); i++) {
		CFTypeRef is = IOSurfaceCopyValue(s, !target ? CFSTR("lv-canvas") : i == 0 ? CFSTR("lv-pool") : CFSTR("CAWindowServerSurface"));
		if (is == NULL) {
			return NULL;
		}
		CFRelease(is);
	}
	if (target) {
		IOSurfaceSetValue(s, CFSTR("lv-canvas"), (__bridge CFTypeRef)@1);
	}
	os_unfair_lock_lock(&lock);
	lvmtl_res **const plain = side ? &aside : &canvas, **const srgb = side ? &aside_srgb : &canvas_srgb;
	if (*plain == NULL && (canvas_w == 0 || (canvas_w == up_w && canvas_h == up_h))) {
		*plain = g->texture_create(MTLPixelFormatBGRA8Unorm, MTLTextureType2D, (unsigned)w, (unsigned)h, 1, 1, 1,
		    (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget));
		if (*plain != NULL) {
			canvas_w = up_w;
			canvas_h = up_h;
			g->texture_zero(*plain);
		}
		fprintf(stderr, "LVMetal: canvas %ux%u for the display, turned %u: %s\n", (unsigned)w, (unsigned)h, turn, *plain != NULL ? "ok" : "no");
	}
	lvmtl_res *r = canvas_w == up_w && canvas_h == up_h ? *plain : NULL;
	if (side) {
		aside_turn = turn;
	}
	if (r != NULL && format != MTLPixelFormatBGRA8Unorm) {
		if (*srgb == NULL) {
			*srgb = g->texture_view(*plain, 0, 1, 0, 1, (unsigned)format);
		}
		r = *srgb;
	}
	os_unfair_lock_unlock(&lock);
	return r;
}

/* what a thread's command buffer has drawn there; NULL: nothing (make: a new place) */
static struct lv_drawn *
lv_drawn_by(pthread_t me, bool make)
{
	struct lv_drawn *room = &drawns[0];
	for (unsigned i = 0; i < sizeof(drawns) / sizeof(drawns[0]); i++) {
		if (drawns[i].surface == NULL) {
			room = &drawns[i];
		} else if (pthread_equal(drawns[i].by, me)) {
			return &drawns[i];
		}
	}
	if (!make) {
		return NULL;
	}
	room->by = me;                          /* (more than four at once: the first one's goes with this one's) */
	return room;
}

/* a pass drew on the canvas in place of surface s, inside this rectangle (no width: all of it) of the texture */
void
lv_canvas_drawn(IOSurfaceRef s, unsigned turn, int x, int y, int w, int h)
{
	const struct lv_box all = { 0, 0, (int)canvas_w, (int)canvas_h };
	struct lv_box b = { x, y, x + w, y + h };
	if (w <= 0) {
		b = all;
	} else if (turn == 1) {
		b = (struct lv_box){ all.x1 - (y + h), x, all.x1 - y, x + w };
	} else if (turn == 3) {
		b = (struct lv_box){ y, all.y1 - (x + w), y + h, all.y1 - x };
	}
	b.x0 = MAX(b.x0, 0);
	b.y0 = MAX(b.y0, 0);
	b.x1 = MIN(b.x1, all.x1);
	b.y1 = MIN(b.y1, all.y1);
	os_unfair_lock_lock(&lock);
	if (turn != 0) {
		lv_box_add(&behind_aside, b);
	}
	struct lv_drawn *const mine = lv_drawn_by(pthread_self(), true);
	lv_box_add(&mine->box, b);
	if (mine->surface != s) {
		if (mine->surface != NULL) {
			CFRelease(mine->surface);
		}
		mine->surface = (IOSurfaceRef)CFRetain(s);
	}
	os_unfair_lock_unlock(&lock);
}

/*
 * Before a command buffer's passes: which canvas they draw on. The other one had the frames until now, and CoreAnimation draws what
 * changed: this one gets the last frame first. false: they are not drawn on the upright canvas (or on none).
 */
static bool
lv_canvas_turned(const struct lvmtl_api *g, NSArray *passes)
{
	int side = -1;
	for (id enc in passes) {
		LVTexture *const t = [enc isKindOfClass:[LVRenderEncoder class]] ? (LVTexture *)((LVRenderEncoder *)enc).pass.colorAttachments[0].texture : nil;
		if (t == nil || ![t isKindOfClass:[LVTexture class]] || t->_iosurface == NULL) {
			continue;
		}
		if (!t->_gpuTried) {
			(void)[t lv_gpuRes];
		}
		if (t->_canvas) {
			side = (t->_turn & 1) != 0;
		}
	}
	if (side < 0) {
		return false;
	}
	os_unfair_lock_lock(&lock);
	if ((side != 0) != on_aside) {
		on_aside = side != 0;
		behind_aside = (struct lv_box){ 0 };
		if (canvas != NULL && aside != NULL) {
			if (side) {
				g->texture_turn(aside, canvas, (4 - aside_turn) & 3, 0, 0, canvas_h, canvas_w);
			} else {
				g->texture_turn(canvas, aside, aside_turn, 0, 0, canvas_w, canvas_h);
			}
		}
	}
	os_unfair_lock_unlock(&lock);
	return side == 0;
}

/*
 * Before a pass, while the screen lies on its side: does it read what is on the screen (what is behind a blur, the corners CoreAnimation
 * keeps of what an alert is drawn over)? An Apple GPU turns only what it writes to a texture with a rotation; it reads the memory
 * as it is, upright, and CoreAnimation's coordinates are for that. So those draws read the upright canvas, brought up to date.
 */
void
lv_canvas_upright(const struct lvmtl_api *g, LVRenderEncoder *e)
{
	if (!on_aside) {
		return;
	}
	os_unfair_lock_lock(&lock);
	bool ready = false;
	for (unsigned k = 0; on_aside && canvas != NULL && k < e->_recs.n; k++) {
		struct lvmtl_draw *const d = &lv_rec_at(&e->_recs, k)->d;
		for (unsigned i = 0; i < d->fs.ntex; i++) {
			const bool srgb = aside_srgb != NULL && d->fs.tex[i] == aside_srgb;
			if (d->fs.tex[i] == NULL || (d->fs.tex[i] != aside && !srgb)) {
				continue;
			}
			if (srgb && canvas_srgb == NULL) {
				canvas_srgb = g->texture_view(canvas, 0, 1, 0, 1, (unsigned)MTLPixelFormatBGRA8Unorm_sRGB);
			}
			const struct lv_box b = behind_aside;
			if (!ready && b.x1 > b.x0 && b.y1 > b.y0) {
				g->texture_turn(canvas, aside, aside_turn, (unsigned)b.x0, (unsigned)b.y0, (unsigned)(b.x1 - b.x0), (unsigned)(b.y1 - b.y0));
				behind_aside = (struct lv_box){ 0 };
			}
			ready = true;
			d->fs.tex[i] = srgb && canvas_srgb != NULL ? canvas_srgb : canvas;
		}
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

/*
 * Before the submission of a command buffer: what it drew on the canvas goes to the surface to be shown; its number is returned (0:
 * none). promised (or NULL): the surface of CoreAnimation's that the kernel has been given already, and waits to be told of that.
 */
uint32_t
lv_canvas_show(const struct lvmtl_api *g, IOSurfaceRef promised)
{
	os_unfair_lock_lock(&lock);
	struct lv_drawn *const mine = lv_drawn_by(pthread_self(), false);
	if (mine == NULL) {
		/* (nothing new: the canvas is as it was shown last) */
		const uint32_t same = promised != NULL && scan_last >= 0 ? IOSurfaceGetID(scans[scan_last].surface) : 0;
		if (same != 0) {
			IOSurfaceSetValue(promised, CFSTR("lv-show"), (__bridge CFTypeRef)@((int)same));
		}
		os_unfair_lock_unlock(&lock);
		return same;
	}
	IOSurfaceRef s = mine->surface;
	const struct lv_box d = mine->box;
	*mine = (struct lv_drawn){ 0 };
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
	/*
	 * (A frame that was only promised when it was given to the display is held once the kernel comes to it: the last two are left
	 * alone whatever they say. The two others are the one on the panel and the one before, which is free as soon as that is.)
	 */
	for (int tries = 0; pick < 0 && tries < (promised != NULL ? 40 : 1); tries++) {
		if (tries != 0) {
			os_unfair_lock_unlock(&lock);
			usleep(500);
			os_unfair_lock_lock(&lock);
		}
		for (int n = 1; n <= LV_SCANS && pick < 0; n++) {
			const int i = (scan_last + n) % LV_SCANS;
			if (scans[i].surface != NULL && !IOSurfaceIsInUse(scans[i].surface) && (promised == NULL || (i != scan_last && i != scan_before))) {
				pick = i;
			}
		}
	}
	if (pick < 0) {                         /* (all held: the one shown longest ago) */
		pick = (scan_last + 1) % LV_SCANS;
		pick = pick == scan_before ? (pick + 1) % LV_SCANS : pick;
	}
	uint32_t shown = 0;
	if (scans[pick].surface != NULL) {
		const struct lv_box b = scans[pick].behind;
		if (b.x1 > b.x0 && b.y1 > b.y0) {
			if (on_aside) {
				g->texture_turn(scans[pick].res, aside, aside_turn, (unsigned)b.x0, (unsigned)b.y0, (unsigned)(b.x1 - b.x0),
				    (unsigned)(b.y1 - b.y0));
			} else {
				g->texture_copy_box(scans[pick].res, 0, 0, (unsigned)b.x0, (unsigned)b.y0, canvas, 0, 0, (unsigned)b.x0,
				    (unsigned)b.y0, (unsigned)(b.x1 - b.x0), (unsigned)(b.y1 - b.y0));
			}
		}
		scans[pick].behind = (struct lv_box){ 0 };
		scan_before = scan_last;
		scan_last = pick;
		shown = IOSurfaceGetID(scans[pick].surface);
		IOSurfaceSetValue(s, CFSTR("lv-show"), (__bridge CFTypeRef)@((int)shown));
	}
	os_unfair_lock_unlock(&lock);
	CFRelease(s);
	return shown;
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
	float at[4];                    /* x0, y0, x1, y1 of the rectangle, and its corners' vertices (1: right, 2: low) */
	const uint8_t *corner[4];
};

/*
 * The pixels all of whose area a draw covers, when it is a rectangle along the axes; NO: it is something else.
 * around (not NULL): every pixel it can write (one whose middle is in it), whatever it is; left alone when its corners are
 * not known.
 */
static bool
lv_rect_of(const struct lv_rec *r, struct lv_box *b, struct lv_seen *seen, struct lv_box *around)
{
	float x[6], y[6], x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f, corner[6][4];
	const float *const m = seen->m;
	uint32_t ix[6];
	if (r->d.count != 6) {
		return false;
	}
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
	if (around != NULL) {
		*around = (struct lv_box){ (int)floorf(x0 + 0.01f), (int)floorf(y0 + 0.01f), (int)ceilf(x1 - 0.01f), (int)ceilf(y1 - 0.01f) };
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
			seen->corner[right | low << 1] = r->pos + ((size_t)ix[i] + (size_t)r->d.base_vertex) * r->stride;
		}
		missing[t] = 15 & ~have;
		if ((missing[t] & (missing[t] - 1)) != 0 || missing[t] == 0) {
			return false;
		}
	}
	if (!((missing[0] | missing[1]) == 9 || (missing[0] | missing[1]) == 6)) {
		return false;
	}
	memcpy(seen->at, (float[4]){ x0, y0, x1, y1 }, sizeof(seen->at));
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
		struct lv_box q, around = b;
		/* (nothing over it that could cover it, and it covers nothing itself: where it is does not matter) */
		const bool rect = r->matrix != NULL && (nover > 0 || r->opaque) && lv_rect_of(r, &q, &seen, &around);
		b.x0 = MAX(b.x0, around.x0);
		b.y0 = MAX(b.y0, around.y0);
		b.x1 = MIN(b.x1, around.x1);
		b.y1 = MIN(b.y1, around.y1);
		skip[i] = 0;
		for (unsigned k = 0; k < nover && r->plain; k++) {
			skip[i] |= b.x0 >= over[k].x0 && b.y0 >= over[k].y0 && b.x1 <= over[k].x1 && b.y1 <= over[k].y1;
		}
		if (skip[i]) {
			n++;
			continue;
		}
		if (lvmtl_reads_target(d)) {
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

void
lv_find_covered(LVRenderEncoder *e, int w, int h)
{
	static int cover = -1;
	if (cover < 0) {
		cover = lv_bootarg("lv_metal_cover", 2);        /* (0: every draw is made, also those nothing shows of) */
	}
	if (e->_skipKnown || !cover) {
		return;
	}
	e->_skipKnown = YES;
	e->_skip = malloc(e->_recs.n + 1);
	if (e->_skip != NULL && lv_covered(&e->_recs, w, h, e->_skip) == 0) {
		free(e->_skip);
		e->_skip = NULL;
	}
}

/*
 * The beginning of a frame. The home screen's wallpaper is six layers over each other, 14 of a frame's 23 ms of GPU time while
 * a page moves over it, and the same in every frame. So: a frame's draws on the canvas are summed up, from an opaque
 * rectangle that covers all they touch, to the first one whose pixels cannot be told beforehand (it reads the target, a
 * surface others write, ...). As many of them as the last frame began with too are drawn once more, and the canvas is copied to a picture
 * of its own; frames that begin so copy that picture back in their place.
 * A layer that is made in another texture first is summed as that texture's picture. Its pass is left out when nothing else needs it.
 * Boot-arg lv_metal_memo=0: every frame is drawn whole; 2: each eighth is, and compared with the picture (slow); + 4: what is done,
 * line by line in /private/var/tmp/lvmemo.txt; + 8: when each frame was made, was committed and was done, in lvtimes.txt there;
 * + 16: each eighth frame is drawn with and without lv_hide and compared, in lvhide.txt there (slow). In place of the boot-arg:
 * environment LVMTL_MEMO; "f": the number is read from /private/var/tmp/lvmemo every second.
 */
#define LV_POINTS 64
#define LV_MADE 16
struct lv_point {
	uint64_t sum;           /* of this draw and all before it */
	int64_t px;             /* how many pixels they write */
	unsigned pass, draw;
};
struct lv_walk {
	struct lv_box box;      /* all of it is in here */
	unsigned n;
	struct lv_point p[LV_POINTS];
};
static os_unfair_lock memo_lock = OS_UNFAIR_LOCK_INIT;
static struct {
	lvmtl_res *res;
	bool ok, compare;
	uint64_t sum;           /* the picture's */
	struct lv_box box;
	unsigned used, wait;    /* frames that had use of it; frames to go before another one is made */
} memo;
static FILE *memo_file;
static struct lv_box memo_copy;         /* where the canvas is to get the picture before the frame's passes run */

int
lv_memo_mode(void)
{
	static int mode = -1;
	static bool ask;
	static CFAbsoluteTime last;
	if (mode < 0) {
		const char *e = getenv("LVMTL_MEMO");
		ask = e != NULL && *e == 'f';
		mode = e != NULL && !ask ? atoi(e) : lv_bootarg("lv_metal_memo", 1);
	}
	if (ask && CFAbsoluteTimeGetCurrent() - last > 1) {
		last = CFAbsoluteTimeGetCurrent();
		FILE *f = fopen("/private/var/tmp/lvmemo", "r");
		if (f != NULL) {
			if (fscanf(f, "%d", &mode) != 1 || mode < 0) {
				mode = 1;
			}
			fclose(f);
		}
	}
	return mode;
}

static inline int64_t
lv_box_px(struct lv_box b)
{
	return (int64_t)MAX(b.x1 - b.x0, 0) * MAX(b.y1 - b.y0, 0);
}

static inline struct lv_box
lv_box_cut(struct lv_box a, struct lv_box b)
{
	return (struct lv_box){ MAX(a.x0, b.x0), MAX(a.y0, b.y0), MIN(a.x1, b.x1), MIN(a.y1, b.y1) };
}

/* the texture of a pass on one colour target and nothing else, nil: it is another kind of pass */
static LVTexture *
lv_only_target(LVRenderEncoder *e)
{
	MTLRenderPassDescriptor *p = e.pass;
	MTLRenderPassColorAttachmentDescriptor *a = p.colorAttachments[0];
	id t = a.texture;
	if (![t isKindOfClass:[LVTexture class]] || a.resolveTexture != nil || a.level != 0 || a.slice != 0 || a.depthPlane != 0 ||
	    p.depthAttachment.texture != nil || p.stencilAttachment.texture != nil) {
		return nil;
	}
	for (NSUInteger i = 1; i < LVMTL_MAX_COLOR; i++) {
		if (p.colorAttachments[i].texture != nil) {
			return nil;
		}
	}
	return t;
}

/* the points up to where it ends; what ended it, for the log */
static const char *
lv_memo_walk(const struct lvmtl_api *g, NSArray *passes, struct lv_walk *w)
{
	const struct lv_box all = { 0, 0, (int)canvas_w, (int)canvas_h };
	lvmtl_res *made[LV_MADE] = { canvas };          /* (sum 0: a draw that samples it is not known) */
	uint64_t sums[LV_MADE] = { 0 }, sum = 1;
	int64_t px = 0;
	unsigned nmade = 1, pass = 0;
	struct lv_seen seen = { .matrix = NULL };
	w->n = 0;
	for (id enc in passes) {
		const unsigned at = pass++;
		LVRenderEncoder *const e = enc;
		LVTexture *const t = [enc isKindOfClass:[LVRenderEncoder class]] ? lv_only_target(e) : nil;
		if (t == nil || t->_gpu == NULL) {
			return "not a pass on one texture";
		}
		MTLRenderPassColorAttachmentDescriptor *a = e.pass.colorAttachments[0];
		const unsigned n = e->_recs.n;
		bool known = true;
		for (LVTexture *y in e->_yuvs) {        /* (else its picture is made anew right before the pass) */
			known &= y->_yuvMade && !y->_gpuShared && y->_yuvSeed == IOSurfaceGetSeed(y->_iosurface);
		}
		if (!t->_canvas) {
			unsigned k = 0;
			while (k < nmade && made[k] != t->_gpu) {
				k++;
			}
			if (k == LV_MADE) {
				return "too many textures";
			}
			if (k == nmade) {
				made[nmade++] = t->_gpu;
			}
			const MTLClearColor c = a.clearColor;
			uint64_t s = 0;
			known &= t->_parent == nil && !t->_inBuffer && t->_iosurface == NULL && a.loadAction == MTLLoadActionClear;
			if (known) {
				const double what[] = { t.width, t.height, t.pixelFormat, c.red, c.green, c.blue, c.alpha };
				s = 0x9e3779b97f4a7c15ull;
				for (unsigned i = 0; i < sizeof(what) / sizeof(what[0]); i++) {
					uint64_t bits;
					memcpy(&bits, &what[i], 8);
					s = (s ^ bits) * 0xff51afd7ed558ccdull;
					s ^= s >> 32;
				}
				s |= 1;
			}
			for (unsigned i = 0; i < n && s != 0; i++) {
				s = g->draw_sum(&lv_rec_at(&e->_recs, i)->d, made, sums, nmade, s);
			}
			sums[k] = s;
			continue;
		}
		if (!known || a.loadAction == MTLLoadActionClear) {
			return "a clear, or a surface that changed";
		}
		lv_find_covered(e, all.x1, all.y1);
		for (unsigned i = 0; i < n; i++) {
			if (e->_skip != NULL && e->_skip[i]) {
				continue;
			}
			const struct lv_rec *r = lv_rec_at(&e->_recs, i);
			const int *sc = r->d.scissor;
			struct lv_box in = sc[2] > 0 ? lv_box_cut(all, (struct lv_box){ sc[0], sc[1], sc[0] + sc[2], sc[1] + sc[3] }) : all;
			struct lv_box q = { 0 }, around = { 0 };        /* (around: of an edge's many triangles nothing, they are thin) */
			const bool rect = r->matrix != NULL && lv_rect_of(r, &q, &seen, &around);
			if (px == 0) {
				if (lv_box_px(in) < 500000) {
					return "a small one";
				}
				if (!rect || !r->opaque || q.x0 > in.x0 || q.y0 > in.y0 || q.x1 < in.x1 || q.y1 < in.y1) {
					static char why[128];
					snprintf(why, sizeof(why), "begins with draw %u.%u: %u vertices, %s, %d,%d %d,%d in %d,%d %d,%d", at, i, r->d.count, r->opaque ?
					    "opaque" : "not opaque", q.x0, q.y0, q.x1, q.y1, in.x0, in.y0, in.x1, in.y1);
					return why;
				}
				w->box = in;
			} else if (in.x0 < w->box.x0 || in.y0 < w->box.y0 || in.x1 > w->box.x1 || in.y1 > w->box.y1) {
				return "a draw outside";
			}
			sum = g->draw_sum(&r->d, made, sums, nmade, sum);
			if (sum == 0 || w->n == LV_POINTS) {
				return sum == 0 && g->draw_sum_why != NULL ? g->draw_sum_why() : "enough";
			}
			px += lv_box_px(lv_box_cut(in, around));
			w->p[w->n++] = (struct lv_point){ sum, px, at, i };
		}
	}
	return "the end";
}

/* whether a pass whose picture only the draws up to `to` sample can be left out: another pass starts its texture anew */
static bool
lv_memo_spare(const struct lvmtl_api *g, NSArray *passes, unsigned at, const struct lv_point *to)
{
	LVTexture *const t = lv_only_target(passes[at]);
	if (t == nil || t->_parent != nil || t->_iosurface != NULL || t->_inBuffer) {
		return false;
	}
	for (unsigned i = at + 1; i < passes.count; i++) {
		LVRenderEncoder *const e = passes[i];
		if ([passes[i] isKindOfClass:[LVBlitEncoder class]]) {
			for (LVTexture *used in ((LVBlitEncoder *)passes[i])->_used) {
				if (used == t || ([used isKindOfClass:[LVTexture class]] && used->_parent == t)) {
					return false;
				}
			}
			continue;
		}
		if (![e isKindOfClass:[LVRenderEncoder class]]) {
			return false;           /* (a kernel: not looked into) */
		}
		LVTexture *const other = lv_only_target(e);
		if (other == nil || other->_parent == t) {
			return false;
		}
		const unsigned from = !other->_canvas || i > to->pass ? 0 : i == to->pass ? to->draw + 1 : e->_recs.n;
		for (unsigned k = from; k < e->_recs.n; k++) {
			if (g->draw_reads(&lv_rec_at(&e->_recs, k)->d, t->_gpu)) {
				return false;
			}
		}
		if (other->_gpu == t->_gpu) {
			return e.pass.colorAttachments[0].loadAction != MTLLoadActionLoad;
		}
	}
	return false;
}

/* what the frame begins with, before its passes run; true: lv_memo_end when they have */
static bool
lv_memo_begin(const struct lvmtl_api *g, NSArray *passes)
{
	static struct lv_walk walks[2];
	static unsigned turn;
	if (canvas == NULL || g->draw_sum == NULL || g->draw_reads == NULL || passes.count == 0) {
		return false;
	}
	if (!os_unfair_lock_trylock(&memo_lock)) {
		return false;
	}
	const int mode = lv_memo_mode();
	struct lv_walk *const w = &walks[turn & 1], *const was = &walks[~turn & 1];
	if ((mode & 3) == 0) {
		memo.ok = false;
		os_unfair_lock_unlock(&memo_lock);
		return false;
	}
	const char *const ended = lv_memo_walk(g, passes, w);
	if ((mode & 4) != 0 && memo_file == NULL) {
		memo_file = fopen("/private/var/tmp/lvmemo.txt", "w");
	}
	if (w->n == 0) {
		if ((mode & 4) != 0 && memo_file != NULL) {
			fprintf(memo_file, "%.3f: %s\n", CFAbsoluteTimeGetCurrent(), ended);
			fflush(memo_file);
		}
		os_unfair_lock_unlock(&memo_lock);
		return false;
	}
	turn++;
	const int64_t area = lv_box_px(w->box);
	int hit = -1, cut = -1;
	for (unsigned i = 0; i < w->n && memo.ok; i++) {
		if (w->p[i].sum == memo.sum) {
			hit = (int)i;
		}
	}
	unsigned same = 0;
	while (same < w->n && same < was->n && w->p[same].sum == was->p[same].sum) {
		same++;
	}
	memo.wait -= memo.wait > 0;
	if (same > 0 && memo.wait == 0 && w->p[same - 1].px * 4 >= 9 * area && (hit < 0 || w->p[same - 1].px >= w->p[hit].px + area)) {
		cut = (int)same - 1;
	}
	if ((mode & 4) != 0 && memo_file != NULL) {
		fprintf(memo_file, "%.3f: %u draws of %d,%d %dx%d, %.1f layers, %u as before (%.1f); copied %d, kept %d; then %s\n",
		    CFAbsoluteTimeGetCurrent(), w->n, w->box.x0, w->box.y0, w->box.x1 - w->box.x0, w->box.y1 - w->box.y0,
		    (double)w->p[w->n - 1].px / area, same, same > 0 ? (double)w->p[same - 1].px / area : 0, hit, cut, ended);
		fflush(memo_file);
	}
	if (hit >= 0) {
		const struct lv_point *const to = &w->p[hit];
		memo.used++;
		memo.compare = (mode & 2) != 0 && memo.used % 8 == 1;
		if (memo.compare) {
			((LVRenderEncoder *)passes[to->pass])->_cut = to->draw + 1;
			return true;
		}
		for (unsigned i = 0; i < to->pass; i++) {
			LVRenderEncoder *const e = passes[i];
			e->_out = lv_only_target(e)->_canvas || lv_memo_spare(g, passes, i, to);
		}
		((LVRenderEncoder *)passes[to->pass])->_from = to->draw + 1;
		memo_copy = w->box;
	}
	if (cut >= 0) {
		if (memo.res == NULL) {
			memo.res = g->texture_create(MTLPixelFormatBGRA8Unorm, MTLTextureType2D, canvas_w, canvas_h, 1, 1, 1,
			    (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget));
		}
		if (memo.res != NULL) {
			memo.wait = memo.used < 3 ? 20 : 0;     /* (pictures of no use, one after the other: not in every frame) */
			memo.used = 0;
			memo.ok = memo.compare = false;
			memo.sum = w->p[cut].sum;
			memo.box = w->box;
			((LVRenderEncoder *)passes[w->p[cut].pass])->_cut = w->p[cut].draw + 1;
		}
	}
	return true;
}

/* the canvas has what the picture is to have: kept, or (lv_metal_memo=2) looked at */
void
lv_memo_cut(const struct lvmtl_api *g)
{
	const unsigned x = (unsigned)memo.box.x0, y = (unsigned)memo.box.y0, w = (unsigned)memo.box.x1 - x, h = (unsigned)memo.box.y1 - y;
	if (!memo.compare) {
		g->texture_copy_box(memo.res, 0, 0, x, y, canvas, 0, 0, x, y, w, h);
		memo.ok = true;
		return;
	}
	static unsigned looked, wrong;
	uint32_t *const a = malloc((size_t)w * h * 8), *const b = a + (size_t)w * h;
	if (a == NULL) {
		return;
	}
	g->texture_download(canvas, 0, 0, x, y, w, h, a, w * 4);
	g->texture_download(memo.res, 0, 0, x, y, w, h, b, w * 4);
	size_t differ = 0, at = 0;
	for (size_t i = 0; i < (size_t)w * h; i++) {
		if (a[i] != b[i]) {
			at = differ++ == 0 ? i : at;
		}
	}
	looked++;
	wrong += differ != 0;
	if (memo_file != NULL && (differ != 0 || looked % 8 == 0)) {
		fprintf(memo_file, "compared %u, %u of them not the same; now %zu pixels of %ux%u", looked, wrong, differ, w, h);
		if (differ != 0) {
			fprintf(memo_file, ", first %zu,%zu: %08x, kept %08x", x + at % w, y + at / w, a[at], b[at]);
		}
		fprintf(memo_file, "\n");
		fflush(memo_file);
	}
	free(a);
}

void
lv_memo_end(void)
{
	os_unfair_lock_unlock(&memo_lock);
}

/*
 * What of a frame nobody gets to see. While the notification shade comes down, CoreAnimation draws the whole home screen (the
 * wallpaper's layers, the icons, the blur behind the folders) and then the shade's opaque background over it, and the wallpaper
 * itself is four or five pictures over each other, each a third to a half empty: 10 of a frame's 17 ms of GPU time. An Apple GPU
 * does not notice (tiles, and hidden surfaces go before they are shaded).
 *
 * So the passes are looked through from the last draw to the first, with a bit for each cell of the canvas: it is hidden when the
 * next thing that happens to all of it is an opaque draw over it, not a draw into another texture that samples it. (A draw that
 * reads its target, to blend or in its shader, reads its own pixel, and that matters only where the draw itself is seen.) A picture
 * laid over what is there hides it where the picture is opaque, and need not be drawn where it is empty (-lv_map). What is left of
 * a draw is drawn in up to LV_CLIPS boxes. A pass into another texture goes when a later one starts that texture anew and nothing
 * in between uses it; then what it sampled does not count either.
 */
#define LV_CELL 16
#define LV_CELL_ROWS 128
#define LV_IDLE 16
#define LV_DRAW_PX 15000                /* a draw more is worth so many pixels */
struct lv_cells { uint64_t row[LV_CELL_ROWS]; };        /* of a target of 1024 x 2048 at most */
struct lv_hide {
	struct lv_cells hid;                                    /* of the canvas */
	unsigned nidle;
	__unsafe_unretained LVTexture *idle[LV_IDLE];           /* started anew later on, and not used until then */
	struct lv_seen seen;
};

static inline bool
lv_box_none(struct lv_box b)
{
	return b.x1 <= b.x0 || b.y1 <= b.y0;
}

/* the bits from .. to - 1 */
static inline uint64_t
lv_bits(int from, int to)
{
	return to <= from ? 0 : ~0ull >> (64 - (to - from)) << from;
}

/* the cells something of b is in; b is not empty and within the target */
static inline uint64_t
lv_touched(struct lv_box b)
{
	return lv_bits(b.x0 / LV_CELL, (b.x1 + LV_CELL - 1) / LV_CELL);
}

static void
lv_hide_read(struct lv_cells *hid, struct lv_box b)
{
	for (int y = b.y0 / LV_CELL; !lv_box_none(b) && y * LV_CELL < b.y1; y++) {
		hid->row[y] &= ~lv_touched(b);
	}
}

/* b is written over, whatever was there; full (not NULL): only these cells of it */
static void
lv_hide_over(struct lv_cells *hid, struct lv_box b, int w, int h, const struct lv_cells *full)
{
	const int last = b.y1 >= h ? (h + LV_CELL - 1) / LV_CELL : b.y1 / LV_CELL;
	const uint64_t bits = lv_bits((b.x0 + LV_CELL - 1) / LV_CELL, b.x1 >= w ? (w + LV_CELL - 1) / LV_CELL : b.x1 / LV_CELL);
	for (int y = (b.y0 + LV_CELL - 1) / LV_CELL; !lv_box_none(b) && y < last; y++) {
		hid->row[y] |= bits & (full != NULL ? full->row[y] : ~0ull);
	}
}

/* rows of cells drawn alike: its runs of cells are a box each */
struct lv_band {
	int y0, y1;
	unsigned n;
	uint64_t cells;
	int64_t px;                     /* what it costs */
};

static void
lv_band_set(struct lv_band *b, int y0, int y1, uint64_t cells)
{
	struct { int from, to; } run[32];
	const int64_t tall = (int64_t)(y1 - y0) * LV_CELL * LV_CELL;
	unsigned n = 0;
	int64_t px = 0;
	for (uint64_t c = cells; c != 0;) {
		const int from = __builtin_ctzll(c), to = ~(c >> from) == 0 ? 64 : from + __builtin_ctzll(~(c >> from));
		c = to >= 64 ? 0 : c >> to << to;
		if (n > 0 && (from - run[n - 1].to) * tall < LV_DRAW_PX) {
			run[n - 1].to = to;             /* (the gap costs less than one more draw) */
		} else {
			run[n].from = from;
			run[n++].to = to;
		}
	}
	while (n > 3) {
		unsigned least = 1;
		for (unsigned i = 2; i < n; i++) {
			least = run[i].from - run[i - 1].to < run[least].from - run[least - 1].to ? i : least;
		}
		run[least - 1].to = run[least].to;
		memmove(&run[least], &run[least + 1], (--n - least) * sizeof(run[0]));
	}
	cells = 0;
	for (unsigned i = 0; i < n; i++) {
		cells |= lv_bits(run[i].from, run[i].to);
		px += (run[i].to - run[i].from) * tall + LV_DRAW_PX;
	}
	*b = (struct lv_band){ y0, y1, n, cells, px };
}

/* boxes within b, none over another, that together have these cells of it; how many */
static unsigned
lv_cells_boxes(const struct lv_cells *need, struct lv_box b, struct lv_box out[LV_CLIPS])
{
	struct lv_band band[LV_CELL_ROWS], both;
	int64_t more[LV_CELL_ROWS];             /* what it costs to make one of a band and the next */
	unsigned n = 0, boxes = 0;
	for (int y = b.y0 / LV_CELL; y * LV_CELL < b.y1; y++) {
		if (n > 0 && need->row[y] == band[n - 1].cells) {
			band[n - 1].y1 = y + 1;
		} else {
			band[n++] = (struct lv_band){ .y0 = y, .y1 = y + 1, .cells = need->row[y] };
		}
	}
	for (unsigned i = 0; i < n; i++) {
		lv_band_set(&band[i], band[i].y0, band[i].y1, band[i].cells);
		boxes += band[i].n;
	}
	for (unsigned i = 0; i + 1 < n; i++) {
		lv_band_set(&both, band[i].y0, band[i + 1].y1, band[i].cells | band[i + 1].cells);
		more[i] = both.px - band[i].px - band[i + 1].px;
	}
	while (n > 1) {
		unsigned at = 0;
		for (unsigned i = 1; i + 1 < n; i++) {
			at = more[i] < more[at] ? i : at;
		}
		if (more[at] > 0 && boxes <= LV_CLIPS) {
			break;
		}
		boxes -= band[at].n + band[at + 1].n;
		lv_band_set(&band[at], band[at].y0, band[at + 1].y1, band[at].cells | band[at + 1].cells);
		boxes += band[at].n;
		n--;
		memmove(&band[at + 1], &band[at + 2], (n - at - 1) * sizeof(band[0]));
		memmove(&more[at], &more[at + 1], (n - at - 1) * sizeof(more[0]));
		for (unsigned i = at > 0 ? at - 1 : 0; i <= at && i + 1 < n; i++) {
			lv_band_set(&both, band[i].y0, band[i + 1].y1, band[i].cells | band[i + 1].cells);
			more[i] = both.px - band[i].px - band[i + 1].px;
		}
	}
	unsigned to = 0;
	int64_t px = 0;
	for (unsigned i = 0; i < n; i++) {
		for (uint64_t c = band[i].cells; c != 0;) {
			const int x0 = __builtin_ctzll(c), x1 = ~(c >> x0) == 0 ? 64 : x0 + __builtin_ctzll(~(c >> x0));
			c = x1 >= 64 ? 0 : c >> x1 << x1;
			out[to] = lv_box_cut(b, (struct lv_box){ x0 * LV_CELL, band[i].y0 * LV_CELL, x1 * LV_CELL, band[i].y1 * LV_CELL });
			px += lv_box_px(out[to++]) + LV_DRAW_PX;
		}
	}
	if (px >= lv_box_px(b) + LV_DRAW_PX) {
		out[0] = b;
		return 1;
	}
	return to;
}

/* the cells of b that are not hidden: false when there are none; whole: all of them */
static bool
lv_hide_rest(const struct lv_cells *hid, struct lv_box b, const struct lv_cells *some, struct lv_cells *need, bool *whole)
{
	const uint64_t bits = lv_box_none(b) ? 0 : lv_touched(b);
	uint64_t any = 0;
	*whole = true;
	for (int y = b.y0 / LV_CELL; bits != 0 && y * LV_CELL < b.y1; y++) {
		need->row[y] = bits & ~hid->row[y] & (some != NULL ? some->row[y] : ~0ull);
		any |= need->row[y];
		*whole &= need->row[y] == bits;
	}
	return any != 0;
}

/*
 * A picture laid over what is there: in which cells of b, the part of its rectangle (lv_rect_of's last) that is drawn, there is
 * something, and which it covers opaquely. false: it is not known.
 */
static bool
lv_picture_cells(const struct lv_rec *r, const struct lv_seen *s, struct lv_box b, struct lv_cells *some, struct lv_cells *full)
{
	__unsafe_unretained LVTexture *const t = r->picture;
	NSData *const kept = [t lv_map];
	if (kept == nil) {
		return false;
	}
	const struct lv_map *const m = kept.bytes;
	const float size[2] = { (float)t.width, (float)t.height };
	float at[4][2], scale[4];
	lv_read(scale, r->scale, sizeof(scale));
	for (unsigned i = 0; i < 4; i++) {
		lv_read(at[i], s->corner[i] + 16, 8);
		for (unsigned k = 0; k < 2; k++) {
			at[i][k] = (at[i][k] * scale[k] + scale[2 + k]) * size[k];
		}
	}
	/* (across it only the first coordinate changes, and down it only the second) */
	if (!(fabsf(at[0][0] - at[2][0]) < 0.01f && fabsf(at[1][0] - at[3][0]) < 0.01f && fabsf(at[0][1] - at[1][1]) < 0.01f &&
	    fabsf(at[2][1] - at[3][1]) < 0.01f)) {
		return false;
	}
	const float du = (at[1][0] - at[0][0]) / (s->at[2] - s->at[0]), dv = (at[2][1] - at[0][1]) / (s->at[3] - s->at[1]);
	if (!(fabsf(du) <= 4 && fabsf(dv) <= 4)) {
		return false;
	}
	struct { int from, to; bool out; } col[64], row;        /* the map's cells the pixels of a cell can sample */
	const int x0 = b.x0 / LV_CELL, x1 = (b.x1 + LV_CELL - 1) / LV_CELL;
	for (int k = 0; k < x1 - x0; k++) {
		const int x = x0 + k;
		const float a = at[0][0] + ((float)MAX(x * LV_CELL, b.x0) + 0.5f - s->at[0]) * du;
		const float z = at[0][0] + ((float)MIN((x + 1) * LV_CELL, b.x1) - 0.5f - s->at[0]) * du, by = 1.5f + fabsf(du) / 2;
		const int from = (int)floorf(MIN(a, z) - by), to = (int)floorf(MAX(a, z) + by);
		col[k].out = !r->edge && (from < 0 || to >= (int)size[0]);
		col[k].from = MIN(MAX(from, 0) / LV_MAPPED, (int)m->w - 1);
		col[k].to = MIN(MAX(to, 0) / LV_MAPPED, (int)m->w - 1);
	}
	for (int y = b.y0 / LV_CELL; y * LV_CELL < b.y1; y++) {
		const float a = at[0][1] + ((float)MAX(y * LV_CELL, b.y0) + 0.5f - s->at[1]) * dv;
		const float z = at[0][1] + ((float)MIN((y + 1) * LV_CELL, b.y1) - 0.5f - s->at[1]) * dv, by = 1.5f + fabsf(dv) / 2;
		const int from = (int)floorf(MIN(a, z) - by), to = (int)floorf(MAX(a, z) + by);
		row.out = !r->edge && (from < 0 || to >= (int)size[1]);
		row.from = MIN(MAX(from, 0) / LV_MAPPED, (int)m->h - 1);
		row.to = MIN(MAX(to, 0) / LV_MAPPED, (int)m->h - 1);
		uint64_t any[32] = { 0 }, less[32] = { 0 }, is = 0, all = 0;
		for (int k = row.from; k <= row.to; k++) {
			for (unsigned i = 0; i < m->words; i++) {
				any[i] |= m->row[(unsigned)k * m->words + i];
				less[i] |= m->row[(m->h + (unsigned)k) * m->words + i];
			}
		}
		for (int k = 0; k < x1 - x0; k++) {
			bool something = row.out || col[k].out, not_all = something;
			for (int i = col[k].from; i <= col[k].to; i++) {
				something |= any[i / 64] >> i % 64 & 1;
				not_all |= less[i / 64] >> i % 64 & 1;
			}
			is |= (uint64_t)something << (x0 + k);
			all |= (uint64_t)!not_all << (x0 + k);
		}
		some->row[y] = is;
		full->row[y] = all;
	}
	return true;
}

/*
 * Where a draw's corners are on its target, and (from not NULL) what of the canvas it samples; false: they are not known.
 * The vertices are next to each other, 48 bytes each: position, texture coordinates 0 and 1, colour.
 */
static bool
lv_corners(const struct lv_rec *r, struct lv_seen *seen, struct lv_box *at, struct lv_box *from)
{
	uint32_t first = r->d.start, last = r->d.start + r->d.count - 1;
	if (r->matrix == NULL || r->d.count > LV_CORNERS || (from != NULL && r->scale == NULL)) {
		return false;
	}
	if (r->idx != NULL) {
		uint32_t ix[LV_CORNERS + 4];
		const bool wide = r->d.index_size == 4;
		lv_read(ix, r->idx, r->d.count * (size_t)r->d.index_size);
		first = ~0u;
		last = 0;
		for (unsigned i = 0; i < r->d.count; i++) {
			const uint32_t v = wide ? ix[i] : ((const uint16_t *)(const void *)ix)[i];
			first = MIN(first, v);
			last = MAX(last, v);
		}
	}
	if (last - first >= LV_CORNERS) {
		return false;
	}
	if (seen->matrix != r->matrix) {
		seen->matrix = r->matrix;
		lv_read(seen->m, r->matrix, sizeof(seen->m));
	}
	const float *const m = seen->m;
	float x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f, scale[4];
	if (from != NULL) {
		lv_read(scale, r->scale, sizeof(scale));
	}
	for (uint32_t v = first; v <= last; v++) {
		const uint8_t *const p = r->pos + ((size_t)v + (size_t)r->d.base_vertex) * r->stride;
		float q[4], x, y;
		if (from != NULL) {
			lv_read(q, p + 16, 8);
			x = (q[0] * scale[0] + scale[2]) * (float)canvas_w;
			y = (q[1] * scale[1] + scale[3]) * (float)canvas_h;
			if (!(x > -64 && y > -64 && x < (float)canvas_w + 64 && y < (float)canvas_h + 64)) {
				return false;
			}
		} else {
			lv_read(q, p, 16);
			const float w = m[3] * q[0] + m[7] * q[1] + m[11] * q[2] + m[15] * q[3];
			if (!(w > 0.999f && w < 1.001f)) {
				return false;
			}
			x = r->d.viewport[0] + r->d.viewport[2] * ((m[0] * q[0] + m[4] * q[1] + m[8] * q[2] + m[12] * q[3]) / w + 1) / 2;
			y = r->d.viewport[1] + r->d.viewport[3] * (1 - (m[1] * q[0] + m[5] * q[1] + m[9] * q[2] + m[13] * q[3]) / w) / 2;
			if (!(x > -30000 && y > -30000 && x < 30000 && y < 30000)) {
				return false;
			}
		}
		x0 = MIN(x0, x);
		x1 = MAX(x1, x);
		y0 = MIN(y0, y);
		y1 = MAX(y1, y);
	}
	const int more = from != NULL ? r->taps : 0;
	*(from != NULL ? from : at) = (struct lv_box){ (int)floorf(x0) - more, (int)floorf(y0) - more, (int)ceilf(x1) + more, (int)ceilf(y1) + more };
	return true;
}

/* a draw that is made uses these textures */
static void
lv_hide_uses(struct lv_hide *h, const struct lvmtl_api *g, const struct lv_rec *r)
{
	for (unsigned k = h->nidle; k-- > 0;) {
		if (g->draw_reads(&r->d, h->idle[k]->_gpu)) {
			h->idle[k] = h->idle[--h->nidle];
		}
	}
	if (g->draw_reads(&r->d, canvas)) {
		struct lv_box all = { 0, 0, (int)canvas_w, (int)canvas_h }, from = all;
		lv_hide_read(&h->hid, r->taps != 0 && lv_corners(r, &h->seen, NULL, &from) ? lv_box_cut(all, from) : all);
	}
}

/* a pass on a target of w x h: which of its draws are seen, and where; hid: what of the target is hidden from it; how many are left */
static unsigned
lv_hide_draws(struct lv_hide *h, const struct lvmtl_api *g, LVRenderEncoder *e, int w, int high, struct lv_cells *hid)
{
	const struct lv_box all = { 0, 0, w, high };
	const unsigned n = e->_recs.n;
	unsigned made = 0, room = 0;
	uint64_t some_hidden = 0;
	if (e->_skip == NULL && (e->_skip = calloc(n + 1, 1)) == NULL) {
		memset(&h->hid, 0, sizeof(h->hid));
		h->nidle = 0;
		return n;
	}
	e->_skipKnown = YES;
	for (unsigned y = 0; y < LV_CELL_ROWS; y++) {
		some_hidden |= hid->row[y];
	}
	for (unsigned i = n; i-- > e->_from;) {
		struct lv_rec *const r = lv_rec_at(&e->_recs, i);
		const struct lvmtl_draw *const d = &r->d;
		if (e->_cut == i + 1) {
			lv_hide_read(hid, memo.box);            /* (the picture to be kept, or to be compared) */
		}
		if (e->_skip[i]) {
			continue;
		}
		struct lv_box b = lv_box_cut(all, (struct lv_box){ (int)floorf(d->viewport[0]), (int)floorf(d->viewport[1]),
		    (int)ceilf(d->viewport[0] + d->viewport[2]), (int)ceilf(d->viewport[1] + d->viewport[3]) }), q = { 0 }, around = b;
		if (d->scissor[2] > 0) {
			b = lv_box_cut(b, (struct lv_box){ d->scissor[0], d->scissor[1], d->scissor[0] + d->scissor[2], d->scissor[1] + d->scissor[3] });
		}
		const bool rect = (some_hidden != 0 || r->opaque || r->picture != nil) && r->matrix != NULL && d->count == 6 &&
		    lv_rect_of(r, &q, &h->seen, &around);
		b = rect ? lv_box_cut(b, around) : b;
		struct lv_cells some, full, need;
		const bool known = rect && r->picture != nil && lv_box_px(b) >= 40000 && lv_picture_cells(r, &h->seen, b, &some, &full);
		if (r->plain && (some_hidden != 0 || known)) {
			bool whole;
			bool seen = lv_hide_rest(hid, b, known ? &some : NULL, &need, &whole);
			if (seen && !whole && !rect && lv_corners(r, &h->seen, &around, NULL)) {
				b = lv_box_cut(b, around);
				seen = lv_hide_rest(hid, b, NULL, &need, &whole);
			}
			if (!seen) {
				e->_skip[i] = 1;
				continue;
			}
			if (!whole) {
				struct lv_box rest[LV_CLIPS];
				const unsigned m = lv_cells_boxes(&need, b, rest);
				if (e->_nclip == room) {
					struct lv_clip *const more = realloc(e->_clip, (room + 16) * sizeof(*more));
					if (more != NULL) {
						e->_clip = more;
						room += 16;
					}
				}
				if (e->_nclip < room && (m > 1 || lv_box_px(rest[0]) < lv_box_px(b))) {
					struct lv_clip *const c = &e->_clip[e->_nclip++];
					c->draw = i;
					c->n = m;
					memcpy(c->box, rest, m * sizeof(*rest));
					e->_skip[i] = 2;
				}
			}
		}
		made++;
		lv_hide_uses(h, g, r);
		if (rect && (r->opaque || known)) {
			lv_hide_over(hid, lv_box_cut(b, q), w, high, r->opaque ? NULL : &full);
			some_hidden = 1;
		}
	}
	return made;
}

static void
lv_hide(const struct lvmtl_api *g, NSArray *passes, struct lv_hide *h)
{
	for (NSUInteger p = passes.count; p-- > 0;) {
		id enc = passes[p];
		if ([enc isKindOfClass:[LVBlitEncoder class]]) {
			for (id used in ((LVBlitEncoder *)enc)->_used) {
				LVTexture *t = [used isKindOfClass:[LVTexture class]] ? used : nil;
				while (t != nil && t->_parent != nil) {
					t = (LVTexture *)t->_parent;
				}
				if (t != nil && t->_canvas) {
					memset(&h->hid, 0, sizeof(h->hid));
				}
				for (unsigned k = h->nidle; k-- > 0;) {
					if (h->idle[k] == t) {
						h->idle[k] = h->idle[--h->nidle];
					}
				}
			}
			continue;
		}
		LVRenderEncoder *const e = enc;
		LVTexture *const t = [enc isKindOfClass:[LVRenderEncoder class]] ? lv_only_target(e) : nil;
		if (t == nil || t->_gpu == NULL) {
			memset(&h->hid, 0, sizeof(h->hid));             /* (a kernel, or a kind of pass not looked into) */
			h->nidle = 0;
			continue;
		}
		if (e->_out) {
			continue;
		}
		const NSUInteger load = e.pass.colorAttachments[0].loadAction;
		if (t->_canvas) {
			const unsigned made = lv_hide_draws(h, g, e, (int)canvas_w, (int)canvas_h, &h->hid);
			if (load != MTLLoadActionLoad && e->_from == 0) {
				memset(&h->hid, 0xff, sizeof(h->hid));
			} else if (made == 0 && e->_cut == 0) {
				e->_out = YES;
			}
			continue;
		}
		unsigned k = 0;
		while (k < h->nidle && h->idle[k] != t) {
			k++;
		}
		if (k < h->nidle) {
			e->_out = YES;
			continue;
		}
		if (t.width * t.height >= 100000 && t.width <= 64 * LV_CELL && t.height <= LV_CELL_ROWS * LV_CELL) {
			struct lv_cells hid = { { 0 } };
			lv_hide_draws(h, g, e, (int)t.width, (int)t.height, &hid);
		} else {
			if (e->_recs.n > 1 && t.width * t.height < 3000000) {
				lv_find_covered(e, (int)t.width, (int)t.height);
			}
			for (unsigned i = e->_recs.n; i-- > 0;) {
				if (e->_skip == NULL || !e->_skip[i]) {
					lv_hide_uses(h, g, lv_rec_at(&e->_recs, i));
				}
			}
		}
		if (load != MTLLoadActionLoad && t->_parent == nil && t->_iosurface == NULL && !t->_inBuffer &&
		    t.textureType == MTLTextureType2D && t.mipmapLevelCount == 1 && h->nidle < LV_IDLE) {
			h->idle[h->nidle++] = t;
		}
	}
}

/* (lv_memo_mode 16) a frame is drawn as it is left by lv_hide, and then whole; what differs goes to lvhide.txt */
static struct {
	bool on, again;
	lvmtl_res *before;
	unsigned n, looked, wrong;
	struct {
		__unsafe_unretained LVTexture *t;
		unsigned w, h, bytes;
		uint8_t *px;
		lvmtl_res *before;      /* (a texture the frame draws on as it is) */
	} is[32];
} hides;

static uint8_t *
lv_hide_pixels(const struct lvmtl_api *g, LVTexture *t, unsigned w, unsigned h, unsigned bytes)
{
	uint8_t *const px = malloc((size_t)w * h * bytes);
	if (px != NULL) {
		g->texture_download(t->_canvas ? canvas : t->_gpu, 0, 0, 0, 0, w, h, px, (size_t)w * bytes);
	}
	return px;
}

/* before the first time: the canvas and the other textures as the frame finds them */
static void
lv_hide_check_begin(const struct lvmtl_api *g, NSArray *passes)
{
	const unsigned usage = (unsigned)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
	size_t room = 64 << 20;
	if (hides.before == NULL && (hides.before = g->texture_create(MTLPixelFormatBGRA8Unorm, MTLTextureType2D, canvas_w, canvas_h, 1, 1, 1, usage)) == NULL) {
		return;
	}
	g->texture_copy_box(hides.before, 0, 0, 0, 0, canvas, 0, 0, 0, 0, canvas_w, canvas_h);
	hides.on = true;
	hides.n = 0;
	for (id enc in passes) {
		LVTexture *const t = [enc isKindOfClass:[LVRenderEncoder class]] ? lv_only_target(enc) : nil;
		unsigned k = 0;
		while (k < hides.n && hides.is[k].t != t) {
			k++;
		}
		const unsigned w = (unsigned)t.width, h = (unsigned)t.height, bytes = t != nil ? (unsigned)lv_bpp(t.pixelFormat) : 0;
		if (k < hides.n || k == 32 || bytes == 0 || (size_t)w * h * bytes > room) {
			continue;
		}
		room -= (size_t)w * h * bytes;
		hides.is[k].t = t;
		hides.is[k].w = w;
		hides.is[k].h = h;
		hides.is[k].bytes = bytes;
		hides.is[k].px = NULL;
		hides.is[k].before = NULL;
		hides.n++;
		if (!t->_canvas && t->_gpu != NULL && ((LVRenderEncoder *)enc).pass.colorAttachments[0].loadAction == MTLLoadActionLoad &&
		    (hides.is[k].before = g->texture_create((unsigned)t.pixelFormat, MTLTextureType2D, w, h, 1, 1, 1, usage)) != NULL) {
			g->texture_copy_box(hides.is[k].before, 0, 0, 0, 0, t->_gpu, 0, 0, 0, 0, w, h);
		}
	}
}

bool
lv_hide_check(const struct lvmtl_api *g, NSArray *passes)
{
	if (!hides.on) {
		return false;
	}
	if (!hides.again) {
		unsigned out = 0, skipped = 0, clipped = 0, draws = 0;
		for (id enc in passes) {
			LVRenderEncoder *const e = enc;
			if (![enc isKindOfClass:[LVRenderEncoder class]]) {
				continue;
			}
			for (unsigned i = 0; i < e->_recs.n; i++) {
				draws++;
				skipped += e->_out || (e->_skip != NULL && e->_skip[i] == 1);
			}
			out += e->_out;
			clipped += e->_nclip;
			/* and the second time whole */
			free(e->_skip);
			e->_skip = NULL;
			e->_skipKnown = YES;
			e->_nclip = 0;
			e->_out = NO;
		}
		for (unsigned k = 0; k < hides.n; k++) {
			hides.is[k].px = lv_hide_pixels(g, hides.is[k].t, hides.is[k].w, hides.is[k].h, hides.is[k].bytes);
			if (hides.is[k].before != NULL) {
				g->texture_copy_box(hides.is[k].t->_gpu, 0, 0, 0, 0, hides.is[k].before, 0, 0, 0, 0, hides.is[k].w, hides.is[k].h);
				g->res_destroy(hides.is[k].before);
				hides.is[k].before = NULL;
			}
		}
		if (memo_file == NULL) {
			memo_file = fopen("/private/var/tmp/lvhide.txt", "w");
		}
		if (memo_file != NULL) {
			fprintf(memo_file, "%lu passes, %u left out; %u draws, %u left out, %u in part\n", (unsigned long)passes.count, out, draws, skipped, clipped);
		}
		g->texture_copy_box(canvas, 0, 0, 0, 0, hides.before, 0, 0, 0, 0, canvas_w, canvas_h);
		hides.again = true;
		return true;
	}
	hides.on = hides.again = false;
	hides.looked++;
	for (unsigned k = 0; k < hides.n; k++) {
		const unsigned w = hides.is[k].w, h = hides.is[k].h, bytes = hides.is[k].bytes;
		uint8_t *const now = lv_hide_pixels(g, hides.is[k].t, w, h, bytes), *const was = hides.is[k].px;
		size_t differ = 0;
		unsigned most = 0;
		struct lv_box in = { 0 };
		for (size_t i = 0; now != NULL && was != NULL && i < (size_t)w * h; i++) {
			if (memcmp(now + i * bytes, was + i * bytes, bytes) != 0) {
				const int x = (int)(i % w), y = (int)(i / w);
				differ++;
				lv_box_add(&in, (struct lv_box){ x, y, x + 1, y + 1 });
				for (unsigned c = 0; c < bytes; c++) {
					most = MAX(most, (unsigned)abs(now[i * bytes + c] - was[i * bytes + c]));
				}
			}
		}
		if (differ != 0 && memo_file != NULL) {
			hides.wrong++;
			fprintf(memo_file, "  %s %ux%u: %zu pixels differ, in %d,%d %d,%d, by %u at most\n", hides.is[k].t->_canvas ? "CANVAS" : "texture", w, h,
			    differ, in.x0, in.y0, in.x1, in.y1, most);
		}
		free(now);
		free(was);
	}
	if (memo_file != NULL) {
		fprintf(memo_file, "compared %u frames, %u pictures not the same\n", hides.looked, hides.wrong);
		fflush(memo_file);
	}
	return false;
}

bool
lv_frame_begin(const struct lvmtl_api *g, NSArray *passes)
{
	static int cover = -1;
	if (cover < 0) {
		cover = lv_bootarg("lv_metal_cover", 2);        /* (1: only what the same pass draws over, 0: nothing is left out) */
	}
	/* (the cells below are of an upright target) */
	if (!lv_canvas_turned(g, passes) || canvas == NULL || g->draw_reads == NULL || g->texture_copy_box == NULL || passes.count == 0) {
		return false;
	}
	bool shown = false;
	for (id enc in passes) {
		LVTexture *const t = [enc isKindOfClass:[LVRenderEncoder class]] ? lv_only_target(enc) : nil;
		shown |= t != nil && t->_canvas;
	}
	if (!shown) {
		return false;
	}
	static unsigned frames;
	if ((lv_memo_mode() & 16) != 0 && cover > 1 && ++frames % 8 == 0) {
		lv_hide_check_begin(g, passes);
	}
	const bool memoed = !hides.on && lv_memo_begin(g, passes);
	struct lv_hide h = { .nidle = 0 };
	if (cover > 1) {
		lv_hide(g, passes, &h);
	}
	if (memoed && !lv_box_none(memo_copy)) {
		struct lv_box rest[LV_CLIPS];
		struct lv_cells need;
		bool whole;
		const unsigned n = lv_hide_rest(&h.hid, memo_copy, NULL, &need, &whole) ? lv_cells_boxes(&need, memo_copy, rest) : 0;
		for (unsigned i = 0; i < n; i++) {
			const unsigned x = (unsigned)rest[i].x0, y = (unsigned)rest[i].y0;
			g->texture_copy_box(canvas, 0, 0, x, y, memo.res, 0, 0, x, y, (unsigned)rest[i].x1 - x, (unsigned)rest[i].y1 - y);
		}
		memo_copy = (struct lv_box){ 0 };
	}
	return memoed;
}
