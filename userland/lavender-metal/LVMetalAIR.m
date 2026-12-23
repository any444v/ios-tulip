/*
 * tulip GPU stage, step 1: Metal functions translated on the phone.
 *
 * The shader cache (shaders.lvmc) has the functions somebody translated on a PC. For all others the function's bitcode
 * is taken from its metallib and goes through lvair.c (in libOSMesa: AIR -> NIR, no LLVM). The metallibs are seen when
 * they are handed to the device (lv_library_note); a function is found in them by the hash of its bitcode, which Metal
 * keeps on the MTLFunction. A library compiled from source here (WebGL's shaders) has no metallib of ours to look in:
 * those functions are asked for their bitcode. The NIR is kept in the process's temporary directory, by bitcode, constants and Mesa build.
 *
 * Boot-arg lv_metal_air=0: off (only the cache, as before); 2: also instead of what the cache has (to compare them).
 */
#import "LVMetalGPU.h"
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface NSObject (LVMetalAIRPrivate)
- (const void *)bitCodeHash;    /* _MTLFunctionInternal: 32 bytes */
- (NSData *)bitcodeData;        /* _MTLFunction: a copy of it */
@end

@implementation LVAirShader
@end

/* one function of a metallib */
struct lv_air_fn {
	uint8_t hash[32];
	uint64_t off;                   /* its bitcode */
	uint32_t size, type;
	const char *name;               /* (in the metallib, not 0-terminated) */
	uint32_t name_len;
};

/* a metallib: its function list is read when a function is first looked for */
@interface LVAirLibrary : NSObject {
@public
	id _owner;
	const uint8_t *_d;
	size_t _size;
	struct lv_air_fn *_fn;
	uint32_t _nfn;
	BOOL _read;
}
@end

@implementation LVAirLibrary
- (void)dealloc
{
	free(_fn);
}
@end

static NSMutableDictionary *libs;       /* checksum of the head -> LVAirLibrary */
static NSMutableArray *lib_order;
static NSLock *lib_lock;

static void
lv_air_init(void)
{
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		libs = [NSMutableDictionary dictionary];
		lib_order = [NSMutableArray array];
		lib_lock = [NSLock new];
	});
}

static bool
lv_air_on(void)
{
	static int on = -1;
	if (on < 0) {
		on = lv_bootarg("lv_metal_air", 1) != 0;
	}
	return on;
}

static uint64_t
rd(const uint8_t *p, unsigned n)
{
	uint64_t v = 0;
	memcpy(&v, p, n);
	return v;
}

void
lv_air_note(const void *bytes, size_t size, id owner)
{
	const uint8_t *d = bytes;
	if (d == NULL || owner == nil || size < 0x58 || memcmp(d, "MTLB", 4) != 0 || !lv_air_on()) {
		return;
	}
	lv_air_init();
	/* (the same library comes again and again: the header has the sizes of all its parts, then come the functions) */
	const uint64_t fl = rd(d + 0x18, 8);
	const size_t head = fl < size ? MIN(size - fl, 16384u) : 0;
	NSNumber *key = @(lv_sum64(d, 0x58) ^ (head != 0 ? lv_sum64(d + fl, head) : 0));
	[lib_lock lock];
	if (libs[key] == nil) {
		LVAirLibrary *l = [LVAirLibrary new];
		l->_owner = owner;
		l->_d = d;
		l->_size = size;
		libs[key] = l;
		[lib_order addObject:l];
	}
	[lib_lock unlock];
}

/* the library's functions (held: lib_lock) */
static void
lv_air_read(LVAirLibrary *l)
{
	const uint8_t *d = l->_d;
	const uint64_t size = l->_size, fl = rd(d + 0x18, 8), bc = rd(d + 0x48, 8), bcs = rd(d + 0x50, 8);
	l->_read = YES;
	if (fl > size - 4 || bc > size || bcs > size - bc) {
		return;
	}
	const uint32_t count = (uint32_t)rd(d + fl, 4);
	uint64_t p = fl + 4;
	if (count > (size - p) / 4 || (l->_fn = calloc(count, sizeof(*l->_fn))) == NULL) {
		return;
	}
	for (uint32_t i = 0; i < count && size - p >= 4; i++) {
		const uint64_t esz = rd(d + p, 4), e = p + esz;
		if (esz < 4 || esz > size - p) {
			return;
		}
		struct lv_air_fn f = { .type = ~0u };
		uint64_t off = ~0ull, sz = 0;
		for (uint64_t q = p + 4; e - q >= 6 && memcmp(d + q, "ENDT", 4) != 0;) {
			const uint64_t len = rd(d + q + 4, 2);
			const uint8_t *v = d + q + 6;
			if (len > e - q - 6) {
				return;
			}
			if (memcmp(d + q, "NAME", 4) == 0) {
				f.name = (const char *)v;
				f.name_len = (uint32_t)strnlen((const char *)v, len);
			} else if (memcmp(d + q, "TYPE", 4) == 0 && len >= 1) {
				f.type = v[0];
			} else if (memcmp(d + q, "HASH", 4) == 0 && len == 32) {
				memcpy(f.hash, v, 32);
			} else if (memcmp(d + q, "OFFT", 4) == 0 && len >= 24) {
				off = rd(v + 16, 8);
			} else if (memcmp(d + q, "MDSZ", 4) == 0 && len >= 8) {
				sz = rd(v, 8);
			}
			q += 6 + len;
		}
		p = e;
		if (f.name != NULL && f.type <= 2 && sz != 0 && sz <= UINT32_MAX && off <= bcs && sz <= bcs - off) {
			f.off = bc + off;
			f.size = (uint32_t)sz;
			l->_fn[l->_nfn++] = f;
		}
	}
}

static char kBase;

void
lv_air_base(id made, id base)
{
	if (made != nil && base != nil && made != base) {
		objc_setAssociatedObject(made, &kBase, base, OBJC_ASSOCIATION_RETAIN);
	}
}

/* the function's bitcode; *owner keeps it */
static const uint8_t *
lv_air_find(id f, size_t *size, id __strong *owner)
{
	id base = f;
	for (id b; (b = objc_getAssociatedObject(base, &kBase)) != nil;) {
		base = b;
	}
	const uint8_t *hash = [base respondsToSelector:@selector(bitCodeHash)] ? [base bitCodeHash] : NULL;
	const char *name = [[base name] UTF8String] ?: "";
	const size_t n = strlen(name);
	const NSUInteger type = [(id<MTLFunction>)base functionType] - 1;       /* MTLFunctionTypeVertex is 1 */
	const struct lv_air_fn *named = NULL, *found = NULL;
	LVAirLibrary *lib = nil;
	[lib_lock lock];
	for (LVAirLibrary *l in lib_order.reverseObjectEnumerator) {
		if (!l->_read) {
			lv_air_read(l);
		}
		for (uint32_t i = 0; i < l->_nfn && found == NULL; i++) {
			const struct lv_air_fn *x = &l->_fn[i];
			if (hash != NULL && memcmp(x->hash, hash, 32) == 0) {
				found = x;
				lib = l;
			} else if (named == NULL && x->type == type && x->name_len == n && memcmp(x->name, name, n) == 0) {
				named = x;
				lib = l;
			}
		}
		if (found != NULL) {
			break;
		}
	}
	[lib_lock unlock];
	if (found == NULL && [base respondsToSelector:@selector(bitcodeData)]) {
		NSData *d = [base bitcodeData];
		if (d.length != 0) {
			*owner = d;
			*size = d.length;
			return d.bytes;
		}
	}
	found = found ?: named;
	if (found == NULL) {
		return NULL;
	}
	*owner = lib;
	*size = found->size;
	return lib->_d + found->off;
}

const uint8_t *
lv_air_code(id<MTLFunction> f, size_t *size, id __strong *owner)
{
	return lv_air_on() ? lv_air_find(f, size, owner) : NULL;
}

/*
 * A translated function's file: its info (padded to 16 bytes), its NIR, their checksum (last: a file cut by a hard reset
 * reads as zeros). Mapped, so that a hundred kernels' NIR, 15 MB, is not the process' own memory. No NIR: refused before
 * (a big kernel takes half a second to be refused, and mediaserverd asks for forty).
 */
#define LV_AIR_AT ((sizeof(struct lvmtl_air_info) + 15) & ~(size_t)15)

static bool
lv_air_kept(LVAirShader *s, NSString *file)
{
	NSData *disk = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedAlways error:NULL];
	uint64_t sum;
	if (disk.length < LV_AIR_AT + 8) {
		return false;
	}
	const size_t n = disk.length - 8;
	const uint8_t *b = disk.bytes;
	memcpy(&sum, b + n, 8);
	if (sum != lv_sum64(b, n)) {
		return false;
	}
	memcpy(&s->_info, b, sizeof(s->_info));
	s->_nir = n > LV_AIR_AT ? [[NSData alloc] initWithBytesNoCopy:(void *)(b + LV_AIR_AT) length:n - LV_AIR_AT
	    deallocator:^(void *p, NSUInteger l) { (void)p; (void)l; (void)disk.length; }] : nil;
	return true;
}

LVAirShader *
lv_air_shader(id<MTLFunction> f, NSData *specs)
{
	static NSMutableDictionary *made;       /* key -> LVAirShader, NSNull: cannot be made */
	static NSLock *lock;
	static dispatch_once_t once;
	const struct lvmtl_api *g = lv_gpu();
	if (f == nil || g == NULL || g->air_nir == NULL || g->shader_create_fs == NULL || !lv_air_on()) {
		return nil;
	}
	dispatch_once(&once, ^{
		made = [NSMutableDictionary dictionary];
		lock = [NSLock new];
	});
	id owner __attribute__((objc_precise_lifetime)) = nil;
	size_t size = 0;
	const uint8_t *code = lv_air_find(f, &size, &owner);
	const char *name = f.name.UTF8String ?: "?";
	if (code == NULL) {
		static int said;
		if (said++ < 24) {
			fprintf(stderr, "LVMetal: %s: its bitcode is in none of %lu libraries\n", name, (unsigned long)lib_order.count);
		}
		return nil;
	}
	uint64_t key = lv_sum64(code, size) ^ lv_mesa_id() * 31;
	if (specs.length != 0) {
		key = key * 1099511628211ull ^ lv_sum64(specs.bytes, specs.length);
	}
	[lock lock];
	id have = made[@(key)];
	[lock unlock];
	if (have != nil) {
		return [have isKindOfClass:[LVAirShader class]] ? have : nil;
	}
	LVAirShader *s = [LVAirShader new];
	s->_key = key;
	s->_specs = specs;
	const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
	NSString *file = lv_kept_file(@"lvair", key);
	const bool kept = lv_air_kept(s, file);
	if (!kept) {
		size_t n = 0;
		void *nir = g->air_nir(code, size, specs.bytes, (unsigned)(specs.length / sizeof(struct lvmtl_spec)),
		    &s->_info, &n);
		NSMutableData *out = [NSMutableData dataWithBytes:&s->_info length:sizeof(s->_info)];
		out.length = LV_AIR_AT;
		if (nir != NULL) {
			s->_nir = [NSData dataWithBytesNoCopy:nir length:n freeWhenDone:YES];
			[out appendData:s->_nir];
		}
		const uint64_t sum = lv_sum64(out.bytes, out.length);
		[out appendBytes:&sum length:8];
		if ([out writeToFile:file atomically:YES] && nir != NULL) {
			LVAirShader *back = [LVAirShader new];
			if (lv_air_kept(back, file) && back->_nir != nil) {
				s->_nir = back->_nir;           /* (the file's instead of the heap's) */
			}
		}
	}
	const double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1e3;
	if (s->_nir != nil) {
		fprintf(stderr, "LVMetal: %s: %s (%.1f ms, %lu bytes)\n", name, kept ? "translated before" : "translated here", ms,
		    (unsigned long)s->_nir.length);
	} else {
		s->_info.error[sizeof(s->_info.error) - 1] = 0;
		fprintf(stderr, "LVMetal: %s: not translated: %s (%.1f ms)\n", name, s->_info.error, ms);
	}
	[lock lock];
	have = made[@(key)];
	if (have == nil) {
		have = made[@(key)] = s->_nir != nil ? (id)s : (id)[NSNull null];
	}
	[lock unlock];
	return [have isKindOfClass:[LVAirShader class]] ? have : nil;
}

void *
lv_air_cso(LVAirShader *s, LVAirShader *vs)
{
	static NSMutableDictionary *made;
	static NSLock *lock;
	static dispatch_once_t once;
	const struct lvmtl_api *g = lv_gpu();
	dispatch_once(&once, ^{
		made = [NSMutableDictionary dictionary];
		lock = [NSLock new];
	});
	if (s == nil || g == NULL) {
		return NULL;
	}
	NSString *key = [NSString stringWithFormat:@"%llx %llx", (unsigned long long)s->_key, (unsigned long long)(vs != nil ? vs->_key : 0)];
	[lock lock];
	NSValue *v = made[key];
	if (v == nil) {
		for (unsigned e = 0; e < s->_info.rec.nemb && e < 32; e++) {
			const struct lvmc_emb *m = &s->_info.rec.emb[e];
			const struct lvmtl_sampler_desc sd = { .s = m->s, .t = m->t, .r = m->r, .mag = m->mag, .min = m->min, .mip = m->mip,
				.normalized = m->norm, .compare = m->compare, .aniso = m->aniso, .border = m->border,
				.lod_min = m->lod_min, .lod_max = m->lod_max };
			s->_emb[e] = s->_emb[e] ?: g->sampler_create(&sd);
		}
		void *cso = s->_info.rec.stage == 1 && vs != nil ?
		    g->shader_create_fs(s->_nir.bytes, s->_nir.length, vs->_info.vary, s->_info.vary) :
		    (g->shader_create_kept ?: g->shader_create)((int)s->_info.rec.stage, s->_nir.bytes, s->_nir.length);
		v = made[key] = [NSValue valueWithPointer:cso];
	}
	[lock unlock];
	return v.pointerValue;
}
