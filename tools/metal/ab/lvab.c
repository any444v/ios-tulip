/* tulip GPU stage: two makes of the same Metal function run on the phone's GPU with the same input, and compared.
 * usage: lvab libOSMesa.8.dylib CASES [name ...]      (CASES: mkcases.py on the PC)
 *   side A: the reference (Iridium's SPIR-V), side B: the function through lvair.c.
 *   one line a case: SAME / DIFF name: how many values differ, the greatest difference, how much of the output is not
 *   constant (a picture of one colour proves nothing: FLAT)
 * Everything a case binds is in the file; textures are filled here from their numbers. */
#include <dlfcn.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "../../../userland/lavender-metal/lvmtl.h"

#define W 128
#define H 128
#define FMT_OUT 125             /* MTLPixelFormatRGBA32Float */

static struct {
	int (*init)(void);
	void *(*shader_create)(int, const void *, size_t);
	void (*shader_destroy)(void *, int);
	void *(*sampler_create)(const struct lvmtl_sampler_desc *);
	void *(*blend_create)(const struct lvmtl_blend_desc *);
	void *(*depth_create)(const struct lvmtl_depth_desc *);
	void (*state_destroy)(void *, int);
	lvmtl_res *(*buffer_create)(size_t, void **);
	lvmtl_res *(*texture_create)(unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned);
	void (*texture_upload)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned,
	                       const void *, size_t, size_t);
	void (*texture_download)(lvmtl_res *, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, void *, size_t);
	void (*res_destroy)(lvmtl_res *);
	void (*pass_begin)(const struct lvmtl_pass *);
	void (*draw)(const struct lvmtl_draw *);
	void (*pass_end)(void);
	void (*flush)(int);
	void (*dispatch)(const struct lvmtl_dispatch *);
} g;

static const uint8_t *in, *in_end;

static uint32_t
u32(void)
{
	uint32_t v = 0;
	if (in_end - in >= 4) {
		memcpy(&v, in, 4);
	}
	in += 4;
	return v;
}

static const void *
bytes(uint32_t n)
{
	const void *p = in;
	in += (n + 3) & ~3u;
	if (in > in_end) {
		fprintf(stderr, "lvab: the case file is cut short\n");
		exit(2);
	}
	return p;
}

struct prog {
	const struct lvmc_rec *rec;
	const void *nir;
	uint32_t size;
};

static struct prog
prog(void)
{
	struct prog p;
	p.rec = bytes(sizeof(struct lvmc_rec));
	p.size = u32();
	p.nir = bytes(p.size);
	return p;
}

struct buf { uint32_t metal, size, n; const void *data; };       /* n bytes, repeated up to size */
struct tex { uint32_t metal, type, fmt, w, h, d, layers, levels, written; };

static float
half_of(uint16_t h)
{
	const int e = (h >> 10) & 31, m = h & 1023;
	const float v = e == 31 ? (m ? NAN : INFINITY) : e ? ldexpf((float)(m | 1024), e - 25) : ldexpf((float)m, -24);
	return h & 0x8000 ? -v : v;
}

static uint16_t
to_half(float f)                /* (values the patterns have: 0, or 2^-14 .. 65504) */
{
	int e;
	if (f <= 0) {
		return 0;
	}
	const float m = frexpf(f, &e);
	return (uint16_t)(((e + 14) << 10) + (int)((m * 2 - 1) * 1024));
}

static unsigned
bpp(unsigned fmt)
{
	return fmt == 125 || fmt == 123 || fmt == 124 ? 16 : fmt == 55 ? 4 : 8;
}

/* a smooth picture with some noise in it, another one for every texture, slice and level */
static void
fill(uint8_t *p, unsigned fmt, unsigned w, unsigned h, unsigned seed)
{
	for (unsigned y = 0; y < h; y++) {
		for (unsigned x = 0; x < w; x++, p += bpp(fmt)) {
			for (unsigned c = 0; c < bpp(fmt) / (fmt == 125 || fmt == 123 || fmt == 124 || fmt == 55 ? 4 : 2); c++) {
				uint32_t n = (x * 73856093u) ^ (y * 19349663u) ^ ((seed * 4 + c + 1) * 83492791u);
				n = (n ^ (n >> 13)) * 1274126177u;
				n ^= n >> 16;
				float v = 0.5f + 0.3f * sinf(0.21f * (float)x * (float)(c + 1) + (float)seed) *
				    cosf(0.17f * (float)y + (float)c) + 0.15f * (float)(n & 255) / 255.0f;
				const uint32_t i = n % 200 + 1;
				if (fmt == 125 || fmt == 55) {
					memcpy(p + 4 * c, &v, 4);
				} else if (fmt == 123 || fmt == 124) {
					memcpy(p + 4 * c, &i, 4);
				} else {
					const uint16_t s = fmt == 115 ? to_half(v) : (uint16_t)i;
					memcpy(p + 2 * c, &s, 2);
				}
			}
		}
	}
}

static uint8_t *out[2];
static size_t out_n[2], out_cap[2];
static size_t wrote[2];                 /* words of the outputs that are not what was there before */
static unsigned took[2];                /* ms, from the draw to the last byte read back */
static uint8_t kinds[4096];             /* of each output block: 0 raw words, 1 floats, 2 halves, 3 integers */
static size_t kind_end[4096];
static unsigned nkinds;

static void
emit(int side, const void *p, const void *was, size_t n, unsigned kind)
{
	for (size_t i = 0; i + 4 <= n; i += 4) {
		wrote[side] += memcmp((const uint8_t *)p + i, (const uint8_t *)was + i, 4) != 0;
	}
	if (out_n[side] + n > out_cap[side]) {
		out_cap[side] = (out_n[side] + n) * 2;
		out[side] = realloc(out[side], out_cap[side]);
	}
	memcpy(out[side] + out_n[side], p, n);
	out_n[side] += n;
	if (side == 0 && nkinds < 4096) {
		kinds[nkinds] = (uint8_t)kind;
		kind_end[nkinds++] = out_n[0];
	}
}

static int real_err = 2, err_fd = -1;

/* what Mesa said since the last call: passed on (the start of it), and whether the kernel refused the work */
static bool
refused(void)
{
	static char t[65536];
	fflush(stderr);
	const ssize_t n = err_fd >= 0 ? pread(err_fd, t, sizeof(t) - 1, 0) : 0;
	if (n <= 0) {
		return false;
	}
	t[n] = 0;
	ftruncate(err_fd, 0);
	write(real_err, t, (size_t)(n < 400 ? n : 400));
	return strstr(t, "submit failed") != NULL;
}

static void
last_words(void)
{
	refused();
}

static double
now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (double)t.tv_sec * 1e3 + (double)t.tv_nsec / 1e6;
}

/* whether the GPU still works: after a hang that the kernel could not clear it takes everything and does nothing */
static bool
alive(void)
{
	static unsigned n;
	const float want = 1.0f + (float)(++n % 64);
	struct lvmtl_pass p;
	memset(&p, 0, sizeof(p));
	lvmtl_res *rt = g.texture_create(FMT_OUT, 2, 16, 16, 1, 1, 1, 5);
	if (rt == NULL) {
		return false;
	}
	p.color[0] = rt;
	p.load[0] = 2;
	p.clear[0][0] = p.clear[0][1] = p.clear[0][2] = p.clear[0][3] = want;
	p.width = p.height = 16;
	g.pass_begin(&p);
	g.pass_end();
	g.flush(1);
	float px[16 * 16 * 4];
	memset(px, 0, sizeof(px));
	g.texture_download(rt, 0, 0, 0, 0, 16, 16, px, 16 * 16);
	g.res_destroy(rt);
	bool ok = true;
	for (unsigned i = 0; i < 16 * 16 * 4; i++) {
		ok &= px[i] == want;
	}
	return ok;
}

struct bound {
	lvmtl_res *b[32], *t[32], *extra;
	void *map[32];
	void *emb[64];
	unsigned nemb;
};

static int at_side;
static unsigned lacks[2];              /* buffers of the shaders the side had no pointer for */

static void
stage(struct lvmtl_stage *s, const struct prog *p, struct bound *r, lvmtl_res **ssbo, unsigned *nssbo, void *smp, void *shader,
      uint8_t *fbtex)
{
	const struct lvmc_rec *rec = p->rec;
	s->shader = shader;
	s->nbuf = rec->nbuf;
	unsigned nimg = 0;
	for (unsigned i = 0; i < rec->ntex; i++) {
		const unsigned slot = rec->tex[i].slot & 0x7f;
		nimg = (rec->tex[i].slot & 0x80) && slot < 8 && slot + 1 > nimg ? slot + 1 : nimg;
	}
	for (unsigned i = 0; i < rec->nbuf; i++) {
		lvmtl_res *b = r->b[rec->buf[i] & 31];
		unsigned j = 0;
		while (j < *nssbo && ssbo[j] != b) {
			j++;
		}
		if (b != NULL && j == *nssbo) {
			const int at = lvmtl_next_slot(j, nimg);
			if (at >= 0) {
				ssbo[at] = b;
				*nssbo = (unsigned)at + 1;
			}
			j = at >= 0 ? (unsigned)at : LVMTL_ALL_SLOTS;
		}
		if (b == NULL || j == LVMTL_ALL_SLOTS) {
			fprintf(stderr, "lvab: buffer %d of %s: %s\n", rec->buf[i], rec->name, b == NULL ? "not in the case" : "no slot");
			lacks[at_side]++;
			continue;
		}
		s->ptr[i] = (uint64_t)j << 32;
	}
	for (unsigned i = 0; i < rec->ntex; i++) {
		const int m = rec->tex[i].metal;
		const unsigned slot = rec->tex[i].slot & 0x7f;
		if (m <= -4000) {
			if (fbtex != NULL) {
				fbtex[-(m + 4000)] = (uint8_t)(slot + 1);
			}
			continue;
		}
		lvmtl_res *t = m >= 0 && m < 32 ? r->t[m] : NULL;
		if (t == NULL) {
			fprintf(stderr, "lvab: texture %d of %s is not in the case\n", m, rec->name);
			continue;
		}
		if (rec->tex[i].slot & 0x80) {
			if (slot < 8) {
				s->img[slot] = t;
				s->nimg = slot + 1 > s->nimg ? slot + 1 : s->nimg;
			}
		} else if (slot < LVMTL_MAX_TEX) {
			s->tex[slot] = t;
			s->ntex = slot + 1 > s->ntex ? slot + 1 : s->ntex;
		}
	}
	for (unsigned i = 0; i < rec->nsamp; i++) {
		const unsigned slot = rec->samp[i].slot;
		void *c = smp;
		if (rec->samp[i].metal < 0 && r->nemb < 64) {
			const struct lvmc_emb *e = &rec->emb[rec->samp[i].emb & 31];
			const struct lvmtl_sampler_desc d = { .s = e->s, .t = e->t, .r = e->r, .mag = e->mag, .min = e->min, .mip = e->mip,
				.normalized = e->norm, .compare = e->compare, .aniso = e->aniso, .border = e->border,
				.lod_min = e->lod_min, .lod_max = e->lod_max };
			c = r->emb[r->nemb++] = g.sampler_create(&d);
		}
		if (slot < LVMTL_MAX_TEX) {
			s->samp[slot] = c;
			s->nsamp = slot + 1 > s->nsamp ? slot + 1 : s->nsamp;
		}
	}
	for (unsigned i = 0; i < s->nsamp; i++) {
		s->samp[i] = s->samp[i] != NULL ? s->samp[i] : smp;
	}
}

static const char *
run(int side, unsigned st, const struct prog *vs, const struct prog *fs, const struct buf *b, unsigned nb, const struct tex *t,
    unsigned nt, const uint32_t *grid, const uint32_t *block, void *smp, void *blend, void *depth)
{
	struct bound r;
	memset(&r, 0, sizeof(r));
	const char *why = NULL;
	double t0 = 0;
	wrote[side] = 0;
	void *csov = st == 1 ? g.shader_create(0, vs->nir, vs->size) : NULL;
	void *cso = g.shader_create(st == 1 ? 1 : 2, fs->nir, fs->size);
	lvmtl_res *rt[LVMTL_MAX_COLOR] = { NULL };
	if (cso == NULL || (st == 1 && csov == NULL)) {
		why = "no shader";
		goto done;
	}
	for (unsigned i = 0; i < nb; i++) {
		r.b[b[i].metal & 31] = g.buffer_create(b[i].size, &r.map[b[i].metal & 31]);
		for (uint32_t at = 0; b[i].n != 0 && at < b[i].size; at += b[i].n) {
			memcpy((uint8_t *)r.map[b[i].metal & 31] + at, b[i].data, b[i].size - at < b[i].n ? b[i].size - at : b[i].n);
		}
	}
	for (unsigned i = 0; i < nt; i++) {
		const struct tex *x = &t[i];
		lvmtl_res *q = r.t[x->metal & 31] = g.texture_create(x->fmt, x->type, x->w, x->h, x->d, x->layers, x->levels, x->written ? 7 : 5);
		if (q == NULL) {
			why = "no texture";
			goto done;
		}
		const unsigned cube = x->type == 5 || x->type == 6 ? 6 : 1;
		for (unsigned l = 0; l < x->levels; l++) {
			const unsigned w = x->w >> l ? x->w >> l : 1, h = x->h >> l ? x->h >> l : 1, dd = x->d >> l ? x->d >> l : 1;
			uint8_t *px = malloc((size_t)w * h * 16);
			for (unsigned s = 0; s < x->layers * cube; s++) {
				for (unsigned z = 0; z < dd; z++) {
					fill(px, x->fmt, w, h, x->metal * 64 + s * 8 + z * 3 + l);
					g.texture_upload(q, l, s, 0, 0, z, w, h, 1, px, (size_t)w * bpp(x->fmt), (size_t)w * h * bpp(x->fmt));
				}
			}
			free(px);
		}
	}
	if (st == 1) {
		struct lvmtl_pass p;
		struct lvmtl_draw d;
		memset(&p, 0, sizeof(p));
		memset(&d, 0, sizeof(d));
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			p.color[i] = rt[i] = g.texture_create(FMT_OUT, 2, W, H, 1, 1, 1, 5);
			p.load[i] = 2;
			for (unsigned c = 0; c < 4; c++) {
				p.clear[i][c] = 0.2f + 0.1f * (float)i + 0.15f * (float)c;
			}
		}
		p.width = W;
		p.height = H;
		stage(&d.vs, vs, &r, d.ssbo, &d.nssbo, smp, csov, NULL);
		stage(&d.fs, fs, &r, d.ssbo, &d.nssbo, smp, cso, d.fbtex);
		d.blend = blend;
		d.depth = depth;
		d.prim = 3;
		d.viewport[2] = W;
		d.viewport[3] = H;
		d.viewport[5] = 1;
		d.count = 3;
		d.instances = 1;
		t0 = now_ms();
		g.pass_begin(&p);
		g.draw(&d);
		g.pass_end();
		g.flush(1);
		uint8_t *px = malloc(W * H * 16);
		float *was = malloc(W * H * 16);
		for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
			g.texture_download(rt[i], 0, 0, 0, 0, W, H, px, W * 16);
			for (unsigned c = 0; c < W * H * 4; c++) {
				was[c] = p.clear[i][c & 3];
			}
			emit(side, px, was, W * H * 16, 1);
		}
		free(was);
		free(px);
	} else {
		struct lvmtl_dispatch d;
		memset(&d, 0, sizeof(d));
		stage(&d.cs, fs, &r, d.ssbo, &d.nssbo, smp, cso, NULL);
		for (int i = 0; i < 3; i++) {
			d.grid[i] = grid[i];
			d.block[i] = block[i];
		}
		t0 = now_ms();
		g.dispatch(&d);
		g.flush(1);
	}
	for (unsigned i = 0; i < nb; i++) {
		uint8_t *was = calloc(1, b[i].size);
		for (uint32_t at = 0; b[i].n != 0 && at < b[i].size; at += b[i].n) {
			memcpy(was + at, b[i].data, b[i].size - at < b[i].n ? b[i].size - at : b[i].n);
		}
		emit(side, r.map[b[i].metal & 31], was, b[i].size, 0);
		free(was);
	}
	for (unsigned i = 0; i < nt; i++) {
		const struct tex *x = &t[i];
		if (!x->written) {
			continue;
		}
		uint8_t *px = malloc((size_t)x->w * x->h * 16), *was = malloc((size_t)x->w * x->h * 16);
		for (unsigned s = 0; s < x->layers; s++) {
			fill(was, x->fmt, x->w, x->h, x->metal * 64 + s * 8);
			g.texture_download(r.t[x->metal & 31], 0, s, 0, 0, x->w, x->h, px, (size_t)x->w * bpp(x->fmt));
			emit(side, px, was, (size_t)x->w * x->h * bpp(x->fmt), x->fmt == 115 ? 2 : x->fmt == 125 || x->fmt == 55 ? 1 : 3);
		}
		free(was);
		free(px);
	}
	took[side] = (unsigned)(now_ms() - t0);
	if (refused()) {
		why = "the kernel took no work (the GPU hangs)";
	} else if (took[side] > 1900) {
		why = "the GPU hung";           /* (the kernel gives it 2 s) */
	}
done:
	for (unsigned i = 0; i < LVMTL_MAX_COLOR; i++) {
		if (rt[i] != NULL) {
			g.res_destroy(rt[i]);
		}
	}
	for (unsigned i = 0; i < 32; i++) {
		if (r.b[i] != NULL) {
			g.res_destroy(r.b[i]);
		}
		if (r.t[i] != NULL) {
			g.res_destroy(r.t[i]);
		}
	}
	for (unsigned i = 0; i < r.nemb; i++) {
		g.state_destroy(r.emb[i], 0);
	}
	if (cso != NULL) {
		g.shader_destroy(cso, st == 1 ? 1 : 2);
	}
	if (csov != NULL) {
		g.shader_destroy(csov, 0);
	}
	return why;
}

/* a word of a buffer: a float, two halves, or an integer (nobody says which) */
static bool
close_word(uint32_t a, uint32_t b)
{
	float x, y;
	memcpy(&x, &a, 4);
	memcpy(&y, &b, 4);
	const float m = fmaxf(fabsf(x), fabsf(y));
	if (m > 1e-10f && m < 1e10f && fabsf(x - y) <= m / 512) {
		return true;
	}
	if ((x == 0 || (m > 1e-10f && fabsf(x) < 1e-6f)) && fabsf(y) < 1e-6f && m > 1e-10f) {
		return true;                    /* (what is left of a difference of equal numbers) */
	}
	bool ok = true;
	for (int i = 0; i < 2; i++) {
		const uint16_t h = (uint16_t)(a >> 16 * i), g = (uint16_t)(b >> 16 * i);
		const int eh = (h >> 10) & 31, eg = (g >> 10) & 31;
		ok &= h == g || (eh > 0 && eh < 31 && eg > 0 && eg < 31 && fabsf(half_of(h) - half_of(g)) <= 1.0f / 256);
	}
	return ok;
}

static int
compare(const char *name)
{
	size_t total = 0, differ = 0, changed = 0, at = 0;
	double worst = 0;
	float wa = 0, wb = 0;
	size_t start = 0, wat = 0;
	unsigned wblock = 0;
	if (out_n[0] != out_n[1]) {
		printf("DIFF %s: outputs of %zu and %zu bytes\n", name, out_n[0], out_n[1]);
		return 1;
	}
	for (unsigned k = 0; k < nkinds; k++) {
		const size_t step = kinds[k] == 2 || kinds[k] == 3 ? 2 : 4;
		for (at = start; at + step <= kind_end[k]; at += step) {
			float a, b;
			bool same = memcmp(out[0] + at, out[1] + at, step) == 0;
			if (kinds[k] == 2 || kinds[k] == 3) {
				uint16_t x, y;
				memcpy(&x, out[0] + at, 2);
				memcpy(&y, out[1] + at, 2);
				a = kinds[k] == 2 ? half_of(x) : x;
				b = kinds[k] == 2 ? half_of(y) : y;
			} else {
				memcpy(&a, out[0] + at, 4);
				memcpy(&b, out[1] + at, 4);
			}
			total++;
			/* (the same component of the pixel before) */
			const size_t px = kinds[k] == 1 ? 16 : 8;
			if (at >= start + px && memcmp(out[0] + at, out[0] + at - px, step) != 0) {
				changed++;
			}
			if (same || (isnan(a) && isnan(b))) {
				continue;
			}
			if (kinds[k] == 0) {
				uint32_t x, y;
				memcpy(&x, out[0] + at, 4);
				memcpy(&y, out[1] + at, 4);
				if (!close_word(x, y)) {
					differ++;
					if (worst < 1e20) {
						worst = 1e20;
						wa = a;
						wb = b;
						wat = at - start;
						wblock = k;
					}
				}
				continue;
			}
			const double e = isnan(a) || isnan(b) || isinf(a) || isinf(b) ? 1e30 :
			    fabs((double)a - (double)b) / fmax(1.0, fmax(fabs((double)a), fabs((double)b)));
			if (e > 1.0 / 512) {
				differ++;
			}
			if (e > worst) {
				worst = e;
				wa = a;
				wb = b;
				wat = at - start;
				wblock = k;
			}
		}
		start = kind_end[k];
	}
	const bool flat = changed * 50 < total && changed < 64;
	printf("%s %s: %zu of %zu differ, worst %.3g (%g / %g at output %u byte %zu), %zu / %zu written, %.0f%% varies, %u / %u ms%s\n",
	    differ ? "DIFF" : "SAME", name, differ, total, worst, wa, wb, wblock, wat, wrote[0], wrote[1],
	    100.0 * (double)changed / (double)(total ? total : 1), took[0], took[1],
	    wrote[0] + wrote[1] == 0 ? " NOTHING" : flat ? " FLAT" : "");
	return differ != 0;
}

#define WATCHDOG 12
static char **args;
static uint32_t at;
static const char *at_name;

static void
stuck(int sig)
{
	(void)sig;
	char num[12], *p = num + sizeof(num) - 1;
	*p = 0;
	for (uint32_t v = at + 1; v != 0; v /= 10) {
		*--p = (char)('0' + v % 10);
	}
	write(1, at_side ? "HANG (b) " : "HANG (a) ", 9);
	write(1, at_name, strlen(at_name));
	write(1, "\n", 1);
	setenv("LVAB_FROM", p, 1);
	sigset_t none;
	sigemptyset(&none);
	sigprocmask(SIG_SETMASK, &none, NULL);
	dup2(real_err, 2);
	execv(args[0], args);
	_exit(3);
}

int
main(int argc, char **argv)
{
	/* (a case that does not come back within WATCHDOG seconds: said, and the rest goes on in a new process) */
	const char *av = getenv("LVAB_FROM");
	const uint32_t from = av != NULL ? (uint32_t)strtoul(av, NULL, 10) : 0;
	if (argc < 3) {
		fprintf(stderr, "usage: lvab libOSMesa.8.dylib CASES [name ...]\n");
		return 2;
	}
	args = argv;
	char tmp[] = "/tmp/lvab.XXXXXX";
	real_err = dup(2);
	err_fd = mkstemp(tmp);
	if (err_fd >= 0) {
		unlink(tmp);
		fcntl(real_err, F_SETFD, 0);
		fcntl(err_fd, F_SETFL, O_APPEND);
		dup2(err_fd, 2);
		atexit(last_words);
	}
	signal(SIGALRM, stuck);
	void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
	if (h == NULL) {
		dprintf(real_err, "lvab: %s\n", dlerror());
		return 2;
	}
#define SYM(f) if ((g.f = dlsym(h, "lvmtl_" #f)) == NULL) { fprintf(stderr, "lvab: no lvmtl_" #f "\n"); return 2; }
	SYM(init); SYM(shader_create); SYM(shader_destroy); SYM(sampler_create); SYM(blend_create); SYM(depth_create);
	SYM(state_destroy); SYM(buffer_create); SYM(texture_create); SYM(texture_upload); SYM(texture_download); SYM(res_destroy);
	SYM(pass_begin); SYM(draw); SYM(pass_end); SYM(flush); SYM(dispatch);
	if (!g.init()) {
		refused();
		dprintf(real_err, "lvab: no GPU\n");
		return 2;
	}
	FILE *f = fopen(argv[2], "rb");
	if (f == NULL) {
		perror(argv[2]);
		return 2;
	}
	fseek(f, 0, SEEK_END);
	const long n = ftell(f);
	fseek(f, 0, SEEK_SET);
	uint8_t *d = malloc((size_t)n);
	if (fread(d, 1, (size_t)n, f) != (size_t)n) {
		return 2;
	}
	fclose(f);
	in = d;
	in_end = d + n;
	if (memcmp(bytes(8), "LVAB0001", 8) != 0) {
		fprintf(stderr, "lvab: %s is not a case file\n", argv[2]);
		return 2;
	}
	const uint32_t ncases = u32();
	struct lvmtl_sampler_desc sd = { .mag = 1, .min = 1, .normalized = 1, .aniso = 1, .lod_max = 1000 };
	struct lvmtl_blend_desc bd;
	struct lvmtl_depth_desc dd = { .compare = 7 };
	memset(&bd, 0, sizeof(bd));
	for (int i = 0; i < LVMTL_MAX_COLOR; i++) {
		bd.rt[i].write_mask = 15;
	}
	void *smp = g.sampler_create(&sd), *blend = g.blend_create(&bd), *depth = g.depth_create(&dd);
	unsigned same = 0, diff = 0, bad = 0, old = 0;
	/* (LVAB_SIDE=a or b: that side alone, to see which of them hangs) */
	const char *only = getenv("LVAB_SIDE");
	const int first = only != NULL && *only == 'b', last = only != NULL && *only == 'a' ? 1 : 2;
	if (!alive()) {
		printf("DEAD\n");
		return 4;
	}
	for (uint32_t c = 0; c < ncases; c++) {
		const char *name = bytes(64);
		const uint32_t st = u32();
		struct prog p[4];
		memset(p, 0, sizeof(p));
		if (st == 1) {
			p[0] = prog();
			p[1] = prog();
			p[2] = prog();
			p[3] = prog();
		} else {
			p[1] = prog();
			p[3] = prog();
		}
		struct buf b[32];
		struct tex t[32];
		uint32_t grid[3], block[3];
		const uint32_t nb = u32();
		for (uint32_t i = 0; i < nb; i++) {
			struct buf x;
			x.metal = u32();
			x.size = u32();
			x.n = u32();
			x.data = bytes(x.n);
			b[i & 31] = x;
		}
		const uint32_t nt = u32();
		for (uint32_t i = 0; i < nt; i++) {
			memcpy(&t[i & 31], bytes(sizeof(struct tex)), sizeof(struct tex));
		}
		for (int i = 0; i < 3; i++) {
			grid[i] = u32();
		}
		for (int i = 0; i < 3; i++) {
			block[i] = u32();
		}
		bool want = argc == 3;
		for (int i = 3; i < argc; i++) {
			want |= strstr(name, argv[i]) != NULL;
		}
		if (!want || c < from) {
			continue;
		}
		at = c;
		at_name = name;
		alarm(WATCHDOG);
		/* (said before it runs: if the GPU or the phone goes, the last name is the one that did it) */
		dprintf(real_err, "> %s\n", name);
		out_n[0] = out_n[1] = 0;
		lacks[0] = lacks[1] = 0;
		nkinds = 0;
		const char *why = NULL;
		for (int side = first; side < last && why == NULL; side++) {
			at_side = side;
			why = run(side, st, &p[side * 2], &p[side * 2 + 1], b, nb, t, nt, grid, block, smp, blend, depth);
		}
		const bool dead = !alive();
		alarm(0);
		if (dead) {
			printf("FAIL %s: side %c: the GPU does not work any more\nDEAD\n", name, 'a' + at_side);
			return 4;
		}
		/* (LVAB_DUMP=PREFIX: what each side wrote, to PREFIX.a and PREFIX.b; with one case's name) */
		const char *dump = getenv("LVAB_DUMP");
		for (int side = first; dump != NULL && side < last; side++) {
			char path[256];
			snprintf(path, sizeof(path), "%s.%c", dump, 'a' + side);
			FILE *df = fopen(path, "wb");
			if (df != NULL) {
				fwrite(out[side], 1, out_n[side], df);
				fclose(df);
			}
		}
		if (why != NULL) {
			printf("FAIL %s: side %c: %s\n", name, 'a' + at_side, why);
			bad++;
		} else if (last - first < 2) {
			printf("DONE %s: %zu written, %u ms\n", name, wrote[first], took[first]);
		} else if (compare(name)) {
			/* (the old path knows no threadgroup buffers and binds the arguments a shader does not use as well:
			 * past its 8 slots a pointer is 0, the first buffer. Nothing to compare with then.) */
			if (lacks[0] != 0 && lacks[1] == 0) {
				printf("     ... the old side had no pointer for %u of its buffers\n", lacks[0]);
				old++;
			} else {
				diff++;
			}
		} else {
			same++;
		}
		fflush(stdout);
	}
	printf("%u same, %u differ, %u not run, %u the old side cannot do\n", same, diff, bad, old);
	return diff + bad != 0;
}
