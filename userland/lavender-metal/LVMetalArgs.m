/*
 * Argument buffers: a buffer with buffers, textures and samplers in it (MTLArgumentEncoder; the shader has a struct of them, [[id(n)]]).
 * ANGLE puts WebGL's uniform buffers there, engines all of a material. The GPU cannot follow such a pointer here: what the encoder writes, eight
 * bytes a resource, is a handle of ours, and when a draw is recorded the handles its functions read are looked up and the
 * resources bound as if they had been set one by one (lvair.c says which function reads which: lvmtl_air_info.arg).
 *
 * A buffer's handle is its address, as -gpuAddress says it; a texture's or sampler's is a number with the highest bit set.
 */
#import "LVMetalObjects.h"
#import <objc/runtime.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;

/* the buffers that have been put in one, by address */
struct known { uint64_t start, end; __weak LVBuffer *b; };
static struct known *known;
static unsigned nknown, room;

/* (locked) the first that ends after `at` */
static unsigned
place(uint64_t at)
{
	unsigned lo = 0, hi = nknown;
	while (lo < hi) {
		const unsigned mid = (lo + hi) / 2;
		if (known[mid].end <= at) {
			lo = mid + 1;
		} else {
			hi = mid;
		}
	}
	return lo;
}

uint64_t
lv_handle_buffer(LVBuffer *b)
{
	const uint64_t start = (uintptr_t)[b lv_back];
	if (start == 0) {
		return 0;
	}
	os_unfair_lock_lock(&lock);
	if (!b->_known) {
		b->_known = YES;
		if (nknown == room) {
			const unsigned more = room != 0 ? room * 2 : 64;
			struct known *k = calloc(more, sizeof(*k));     /* (weak references move only by assignment) */
			for (unsigned i = 0; i < nknown; i++) {
				k[i].start = known[i].start;
				k[i].end = known[i].end;
				k[i].b = known[i].b;
				known[i].b = nil;
			}
			free(known);
			known = k;
			room = more;
		}
		const unsigned i = place(start);
		for (unsigned k = nknown++; k > i; k--) {
			known[k].start = known[k - 1].start;
			known[k].end = known[k - 1].end;
			known[k].b = known[k - 1].b;
		}
		known[i].start = start;
		known[i].end = start + MAX(b.length, 1u);
		known[i].b = b;
	}
	os_unfair_lock_unlock(&lock);
	return start;
}

void
lv_handle_gone(uint64_t start)
{
	os_unfair_lock_lock(&lock);
	const unsigned i = place(start);
	if (i < nknown && known[i].start == start) {
		nknown--;
		for (unsigned k = i; k < nknown; k++) {
			known[k].start = known[k + 1].start;
			known[k].end = known[k + 1].end;
			known[k].b = known[k + 1].b;
		}
		known[nknown].b = nil;
	}
	os_unfair_lock_unlock(&lock);
}

/* textures and samplers: 1 << 63 | how often the place was used | the place */
struct held { __weak id o; uint32_t times; };
static struct held *held;
static unsigned nheld, held_room, next_free;

uint64_t
lv_handle(id o, uint64_t *own)
{
	if (o == nil) {
		return 0;
	}
	os_unfair_lock_lock(&lock);
	if (*own == 0) {
		unsigned i = nheld;
		for (unsigned k = 0; k < 16 && nheld != 0 && i == nheld; k++) {         /* (a place of one that is gone) */
			next_free = (next_free + 1) % nheld;
			if (held[next_free].o == nil) {
				i = next_free;
			}
		}
		if (i == nheld) {
			if (nheld == held_room) {
				const unsigned more = held_room != 0 ? held_room * 2 : 256;
				struct held *h = calloc(more, sizeof(*h));
				for (unsigned k = 0; k < nheld; k++) {
					h[k].o = held[k].o;
					h[k].times = held[k].times;
					held[k].o = nil;
				}
				free(held);
				held = h;
				held_room = more;
			}
			nheld++;
		}
		held[i].o = o;
		held[i].times = (held[i].times + 1) & 0x7fffffff;
		*own = 1ull << 63 | (uint64_t)held[i].times << 32 | i;
	}
	os_unfair_lock_unlock(&lock);
	return *own;
}

static id
lookup(uint64_t h, NSUInteger *offset)
{
	id o = nil;
	os_unfair_lock_lock(&lock);
	if (h >> 63) {
		const uint32_t i = (uint32_t)h;
		o = i < nheld && held[i].times == (h >> 32 & 0x7fffffff) ? held[i].o : nil;
	} else if (h != 0) {
		const unsigned i = place(h);
		if (i < nknown && known[i].start <= h) {
			o = known[i].b;
			*offset = h - known[i].start;
		}
	}
	os_unfair_lock_unlock(&lock);
	return o;
}

id
lv_arg_object(const struct lvmtl_air_info *in, unsigned n, id const __strong *bufs, const NSUInteger *offs, NSUInteger *offset)
{
	*offset = 0;
	if (n >= in->nargs || in->arg[n].set >= 31) {
		return nil;
	}
	LVBuffer *b = bufs[in->arg[n].set];
	const NSUInteger at = offs[in->arg[n].set] + in->arg[n].offset;
	const uint8_t *p = [(id)b respondsToSelector:@selector(contents)] ? b.contents : NULL;
	uint64_t h;
	if (p == NULL || at + 8 > b.length) {
		return nil;
	}
	memcpy(&h, p + at, 8);
	return lookup(h, offset);
}

/* ---- MTLArgumentEncoder ---- */
struct member { NSUInteger id, count, offset, size; char kind; };   /* kind: n number, b buffer, t texture, s sampler, o other */

@interface LVArgumentEncoder : LVObject <MTLArgumentEncoder> {
@public
	struct member *_m;
	unsigned _n;
	NSUInteger _size, _align;
	id<MTLBuffer> _in;
	uint8_t *_at;                   /* where the set is written, NULL: nowhere yet */
	NSUInteger _room;
}
@end

@implementation LVArgumentEncoder
- (void)dealloc { free(_m); }
- (NSUInteger)encodedLength { return _size; }
- (NSUInteger)alignment { return _align; }
- (void)setArgumentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o
{
	_in = b;
	uint8_t *p = b.contents;
	_at = p != NULL && o <= b.length ? p + o : NULL;
	_room = _at != NULL ? b.length - o : 0;
}
- (void)setArgumentBuffer:(id<MTLBuffer>)b startOffset:(NSUInteger)o arrayElement:(NSUInteger)i
{
	[self setArgumentBuffer:b offset:o + i * ((_size + _align - 1) / _align * _align)];
}
- (uint8_t *)lv_place:(NSUInteger)i size:(NSUInteger)size
{
	for (unsigned k = 0; k < _n; k++) {
		const struct member *const m = &_m[k];
		if (i >= m->id && i - m->id < m->count) {
			const NSUInteger at = m->offset + (i - m->id) * m->size;
			return _at != NULL && at + size <= _room ? _at + at : NULL;
		}
	}
	return NULL;
}
- (void)lv_put:(uint64_t)h at:(NSUInteger)i
{
	uint8_t *const p = [self lv_place:i size:8];
	if (p != NULL) {
		memcpy(p, &h, 8);
	}
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{
	const uint64_t h = [(id)b isKindOfClass:[LVBuffer class]] ? lv_handle_buffer((LVBuffer *)b) : 0;
	[self lv_put:h != 0 ? h + o : 0 at:i];
}
- (void)setBuffers:(id<MTLBuffer> const *)b offsets:(const NSUInteger *)o withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setBuffer:b[i] offset:o[i] atIndex:r.location + i];
	}
}
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i
{
	[self lv_put:[(id)t isKindOfClass:[LVTexture class]] ? lv_handle(t, &((LVTexture *)t)->_handle) : 0 at:i];
}
- (void)setTextures:(id<MTLTexture> const *)t withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setTexture:t[i] atIndex:r.location + i];
	}
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i
{
	[self lv_put:[(id)s isKindOfClass:[LVSampler class]] ? lv_handle(s, &((LVSampler *)s)->_handle) : 0 at:i];
}
- (void)setSamplerStates:(id<MTLSamplerState> const *)s withRange:(NSRange)r
{
	for (NSUInteger i = 0; i < r.length; i++) {
		[self setSamplerState:s[i] atIndex:r.location + i];
	}
}
- (void *)constantDataAtIndex:(NSUInteger)i { return [self lv_place:i size:1]; }
/* (a set in a set: the translation does not know them) */
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)i
{
	fprintf(stderr, "LVMetal: an argument buffer in an argument buffer, at %lu: not known\n", (unsigned long)i);
	return nil;
}
@end

/* a function's: from its reflection (see air_to_nir.c): "A index count access used size align ...", then its members "M depth offset size
 * count id kind ..."; the offset of one in a struct of the set is from that struct */
static id
lv_function_encoder(id<MTLFunction> f, NSUInteger index)
{
	const struct lvmtl_api *g = lv_gpu();
	id owner __attribute__((objc_precise_lifetime)) = nil;
	size_t size = 0;
	const uint8_t *code = lv_air_code(f, &size, &owner);
	char *text = code != NULL && g != NULL && g->air_reflect != NULL ? g->air_reflect(code, size) : NULL;
	LVArgumentEncoder *e = nil;
	NSUInteger base[8] = { 0 }, deep = 8;   /* (deeper lines are of what a buffer points at) */
	for (char *line = text, *next; line != NULL; line = next) {
		next = strchr(line, '\n');
		if (next != NULL) {
			*next++ = 0;
		}
		unsigned long v[7] = { 0 };
		if (line[0] == 'A' && sscanf(line + 1, "%lu %lu %lu %lu %lu %lu", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]) == 6) {
			if (e != nil) {
				break;
			}
			if (v[0] == index) {
				e = [[LVArgumentEncoder alloc] initWithDevice:f.device];
				e->_size = v[4];
				e->_align = MAX(v[5], 8ul);
			}
		} else if (line[0] == 'M' && e != nil) {
			long id_ = -1;
			char kind = 0;
			if (sscanf(line + 1, "%lu %lu %lu %lu %ld %c", &v[0], &v[1], &v[2], &v[3], &id_, &kind) != 6 || v[0] > 6 || v[0] > deep) {
				continue;
			}
			deep = kind == 'b' ? v[0] : 8;
			const NSUInteger at = (v[0] != 0 ? base[v[0] - 1] : 0) + v[1];
			base[v[0]] = at;
			if (kind == 'x' || id_ < 0) {
				continue;
			}
			struct member *m = realloc(e->_m, (e->_n + 1) * sizeof(*m));
			if (m != NULL) {
				e->_m = m;
				/* (array<texture2d<float>, 4>: one of 32 bytes) */
				m[e->_n++] = (struct member){ .id = (NSUInteger)id_, .count = MAX(v[3], 1ul) * (kind == 'n' ? 1 : MAX(v[2] / 8, 1ul)), .offset = at,
					.size = kind == 'n' ? v[2] : 8, .kind = kind };
			}
		} else if (e != nil && line[0] != 'M') {
			break;
		}
	}
	free(text);
	if (e == nil) {
		fprintf(stderr, "LVMetal: %s: no argument buffer at %lu\n", f.name.UTF8String ?: "?", (unsigned long)index);
	}
	return e;
}

/* one from a list of what is in it: each at its natural place after the one before */
id
lv_argument_encoder(id<MTLDevice> device, NSArray *list)
{
	LVArgumentEncoder *e = [[LVArgumentEncoder alloc] initWithDevice:device];
	NSArray *all = [list sortedArrayUsingComparator:^NSComparisonResult(MTLArgumentDescriptor *a, MTLArgumentDescriptor *b) {
		return a.index < b.index ? NSOrderedAscending : a.index > b.index ? NSOrderedDescending : NSOrderedSame;
	}];
	NSUInteger at = 0, align = 8;
	e->_m = calloc(MAX(all.count, 1u), sizeof(*e->_m));
	for (MTLArgumentDescriptor *d in all) {
		const NSUInteger t = d.dataType;
		NSUInteger size = 8, al = 8;
		char kind = t == MTLDataTypePointer ? 'b' : t == MTLDataTypeTexture ? 't' : t == MTLDataTypeSampler ? 's' : 'o';
		if (t >= MTLDataTypeFloat && t < MTLDataTypeTexture) {
			/* (the scalars and vectors of four numbers each: float 3, half 16, int 29 ... bool 53; matrices in between) */
			static const struct { uint8_t first, bytes; } k[] = { { 3, 4 }, { 16, 2 }, { 29, 4 }, { 33, 4 }, { 37, 2 }, { 41, 2 },
				{ 45, 1 }, { 49, 1 }, { 53, 1 } };
			kind = 'n';
			size = al = 4;
			for (unsigned i = 0; i < sizeof(k) / sizeof(k[0]); i++) {
				if (t >= k[i].first && t < k[i].first + 4u) {
					const NSUInteger n = t - k[i].first + 1;
					size = al = k[i].bytes * (n == 3 ? 4 : n);
				}
			}
			for (unsigned h = 0; h < 2; h++) {              /* 2x2 2x3 2x4 3x2 ... 4x4 */
				const NSUInteger first = h ? 20 : 7, one = h ? 2 : 4;
				if (t >= first && t < first + 9) {
					const NSUInteger columns = (t - first) / 3 + 2, rows = (t - first) % 3 + 2;
					al = one * (rows == 3 ? 4 : rows);
					size = al * columns;
				}
			}
			al = MAX(al, d.constantBlockAlignment);
		}
		const NSUInteger n = MAX(d.arrayLength, 1u);
		at = (at + al - 1) / al * al;
		e->_m[e->_n++] = (struct member){ .id = d.index, .count = n, .offset = at, .size = size, .kind = kind };
		at += n * size;
		align = MAX(align, al);
	}
	e->_size = (at + align - 1) / align * align;
	e->_align = align;
	return e;
}

static __attribute__((ns_returns_retained)) id
new_encoder(id<MTLFunction> self, SEL sel, NSUInteger index)
{
	(void)sel;
	return lv_function_encoder(self, index);
}
static __attribute__((ns_returns_retained)) id
new_encoder2(id<MTLFunction> self, SEL sel, NSUInteger index, id __autoreleasing *reflection)
{
	(void)sel;
	if (reflection != NULL) {
		*reflection = lv_function_argument(self, index);
	}
	return lv_function_encoder(self, index);
}
static __attribute__((ns_returns_retained)) id
new_encoder3(id<MTLFunction> self, SEL sel, NSUInteger index, id __autoreleasing *reflection, id other)
{
	(void)other;
	return new_encoder2(self, sel, index, reflection);
}

/* Metal's functions ask their own compiler what the buffer is made of */
void
lv_argument_hooks(void)
{
	const char *const classes[] = { "_MTLFunction", "_MTLFunctionInternal" };
	for (unsigned i = 0; i < 2; i++) {
		Class c = objc_getClass(classes[i]);
		if (c == Nil) {
			continue;
		}
		class_replaceMethod(c, sel_registerName("newArgumentEncoderWithBufferIndex:"), (IMP)new_encoder, "@@:Q");
		class_replaceMethod(c, sel_registerName("newArgumentEncoderWithBufferIndex:reflection:"), (IMP)new_encoder2, "@@:Q^@");
		class_replaceMethod(c, sel_registerName("newArgumentEncoderWithBufferIndex:reflection:binaryArchives:"), (IMP)new_encoder3, "@@:Q^@@");
	}
}
