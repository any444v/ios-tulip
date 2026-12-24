/*
 * lavender: METAL-PLAN stage 3 - LVMetal's GPU path.
 *
 * lvmtl (userland/metal/lvmtl.c, built into /usr/lib/libOSMesa.8.dylib) is found with dlopen/dlsym: without it, or
 * with boot-arg lv_metal_gpu=0, LVMetal stays on the CPU path of stage 1 (clears only). Shaders come from the cache
 * /System/Library/Extensions/LVMetal.bundle/shaders.lvmc (tools/metalcache.py on the host, installed by the kernel,
 * xnu 1228): per Metal function where its buffers, textures and samplers go, its NIR built with the constants'
 * defaults, and the library's SPIR-V. A function made with constant values (MTLFunctionConstantValues, recorded by
 * the hooks below) is compiled here from the SPIR-V with those values as specialization constants (Iridium: the
 * constant with Metal index N is SpecId 3 + N, its "defined" flag SpecId 3 + 65536 + N).
 */
#import "LVMetalGPU.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>

/* private: a specialized _MTLFunctionInternal keeps the MTLFunctionConstantValues it was made with */
@interface NSObject (LVMetalPrivate)
- (id)baseFunctionConstantValues;
@end

int
lv_bootarg(const char *name, int def)
{
	static char args[1024];
	static dispatch_once_t once;
	char key[64];
	dispatch_once(&once, ^{
		size_t len = sizeof(args) - 1;
		if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) != 0) {
			args[0] = 0;
		}
	});
	const char *env = getenv(name);         /* (launchctl setenv: to try another value without a reboot) */
	if (env != NULL) {
		return atoi(env);
	}
	snprintf(key, sizeof(key), "%s=", name);
	for (const char *p = args; (p = strstr(p, key)) != NULL; p++) {
		if (p == args || p[-1] == ' ') {
			return atoi(p + strlen(key));
		}
	}
	return def;
}

static struct lvmtl_api api;
static const struct lvmc_rec *recs;
static uint32_t nrecs, nlibs;
static const uint8_t *cache;
static size_t cache_size;
static uint32_t lib_off[16], lib_size[16];

static void
lv_load_cache(void)
{
	const char *path = "/System/Library/Extensions/LVMetal.bundle/shaders.lvmc";
	int fd = open(path, O_RDONLY);
	struct stat st;
	if (fd < 0 || fstat(fd, &st) != 0 || st.st_size < 16 + 128) {
		fprintf(stderr, "LVMetal: no shader cache (%s)\n", path);
		if (fd >= 0) {
			close(fd);
		}
		return;
	}
	void *m = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd);
	if (m == MAP_FAILED || memcmp(m, "LVMC0003", 8) != 0) {
		fprintf(stderr, "LVMetal: shader cache unreadable (want LVMC0003)\n");
		return;
	}
	cache = m;
	cache_size = (size_t)st.st_size;
	memcpy(&nrecs, cache + 8, 4);
	memcpy(&nlibs, cache + 12, 4);
	if (nlibs > 16 || 16 + 128 + (size_t)nrecs * sizeof(struct lvmc_rec) > cache_size) {
		nrecs = nlibs = 0;
		return;
	}
	for (uint32_t i = 0; i < nlibs; i++) {
		memcpy(&lib_off[i], cache + 16 + 8 * i, 4);
		memcpy(&lib_size[i], cache + 20 + 8 * i, 4);
		if ((size_t)lib_off[i] + lib_size[i] > cache_size) {
			lib_size[i] = 0;
		}
	}
	recs = (const struct lvmc_rec *)(cache + 16 + 128);
	fprintf(stderr, "LVMetal: shader cache: %u functions, %u libraries\n", nrecs, nlibs);
}

/*
 * Watchdog (boot-arg lv_metal_watch, default 1): AegirPoster sometimes stays busy without asking the device for
 * anything (runs mtd, mtg, mtk, mtl), so PosterBoard's editor waits for its first frame for ever. When no command
 * buffer has been committed 15 s after the GPU path came up, and twice more 20 s apart, the stacks of all threads
 * of the process are written out (frames by frame pointer; symbols by dladdr after the threads run again).
 */
volatile unsigned lv_commits;

static void
lv_dump_threads(const char *why)
{
	thread_act_array_t th;
	mach_msg_type_number_t n = 0;
	if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) {
		return;
	}
	thread_t me = mach_thread_self();
	enum { NF = 24, NT = 48 };
	static uint64_t fr[NT][NF];
	unsigned nf[NT];
	memset(nf, 0, sizeof(nf));
	for (mach_msg_type_number_t i = 0; i < n && i < NT; i++) {
		if (th[i] == me || thread_suspend(th[i]) != KERN_SUCCESS) {
			continue;
		}
		arm_thread_state64_t st;
		mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
		if (thread_get_state(th[i], ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) == KERN_SUCCESS) {
			fr[i][nf[i]++] = (uint64_t)arm_thread_state64_get_pc(st);
			fr[i][nf[i]++] = (uint64_t)arm_thread_state64_get_lr(st);
			uint64_t fp = (uint64_t)arm_thread_state64_get_fp(st);
			while (nf[i] < NF && fp != 0 && (fp & 7) == 0) {
				uint64_t pair[2];
				vm_size_t got = 0;
				if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof(pair), (vm_address_t)pair, &got) != KERN_SUCCESS ||
				    got != sizeof(pair) || pair[1] == 0) {
					break;
				}
				fr[i][nf[i]++] = pair[1] & 0x0000000fffffffffull;     /* (pointer authentication bits off) */
				if (pair[0] <= fp) {
					break;
				}
				fp = pair[0];
			}
		}
		thread_resume(th[i]);
	}
	fprintf(stderr, "LVMetal: watch (%s): %u threads\n", why, (unsigned)n);
	for (mach_msg_type_number_t i = 0; i < n && i < NT; i++) {
		char line[1600];
		size_t o = (size_t)snprintf(line, sizeof(line), "LVMetal: thread %u:", (unsigned)i);
		for (unsigned k = 0; k < nf[i] && o < sizeof(line) - 80; k++) {
			Dl_info di;
			uint64_t a = fr[i][k] & 0x0000000fffffffffull;
			if (dladdr((const void *)(uintptr_t)a, &di) != 0 && di.dli_sname != NULL) {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " %s+%llu", di.dli_sname,
				    (unsigned long long)(a - (uint64_t)(uintptr_t)di.dli_saddr));
			} else {
				o += (size_t)snprintf(line + o, sizeof(line) - o, " %#llx", (unsigned long long)a);
			}
		}
		fprintf(stderr, "%s\n", line);
	}
	for (mach_msg_type_number_t i = 0; i < n; i++) {
		mach_port_deallocate(mach_task_self(), th[i]);
	}
	mach_port_deallocate(mach_task_self(), me);
	vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof(th[0]));
}

static void
lv_watch(int left)
{
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (left == 3 ? 15 : 20) * NSEC_PER_SEC),
	    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		if (lv_commits == 0) {
			lv_dump_threads("no commit yet");
		}
		if (left > 1 && lv_commits == 0) {
			lv_watch(left - 1);
		}
	});
}

/*
 * An uncaught ObjC exception in a Metal process: the reason and the whole call stack, a line a frame (the log
 * library's own message is cut at 480 bytes). The handler that was there before runs afterwards.
 */
static NSUncaughtExceptionHandler *lv_prev_exc;

static void
lv_exception(NSException *e)
{
	fprintf(stderr, "LVMetal: exception %s: %s\n", e.name.UTF8String ?: "?", e.reason.UTF8String ?: "?");
	unsigned i = 0;
	for (NSNumber *n in e.callStackReturnAddresses) {
		uintptr_t a = (uintptr_t)n.unsignedLongLongValue;
		Dl_info di;
		if (dladdr((const void *)a, &di) != 0 && di.dli_sname != NULL) {
			const char *img = di.dli_fname != NULL ? strrchr(di.dli_fname, '/') : NULL;
			fprintf(stderr, "LVMetal:  %2u %#lx %s+%lu (%s)\n", i, (unsigned long)a, di.dli_sname,
			    (unsigned long)(a - (uintptr_t)di.dli_saddr), img != NULL ? img + 1 : "?");
		} else {
			fprintf(stderr, "LVMetal:  %2u %#lx\n", i, (unsigned long)a);
		}
		i++;
	}
	if (lv_prev_exc != NULL) {
		lv_prev_exc(e);
	}
}

void
lv_exception_handler(void)
{
	lv_prev_exc = NSGetUncaughtExceptionHandler();
	NSSetUncaughtExceptionHandler(lv_exception);
}

const struct lvmtl_api *
lv_gpu(void)
{
	static dispatch_once_t once;
	static int ok;
	dispatch_once(&once, ^{
		if (!lv_bootarg("lv_metal_gpu", 1)) {
			fprintf(stderr, "LVMetal: GPU path off (lv_metal_gpu=0)\n");
			return;
		}
		void *h = dlopen("/usr/lib/libOSMesa.8.dylib", RTLD_NOW | RTLD_LOCAL);
		if (h == NULL) {
			fprintf(stderr, "LVMetal: no libOSMesa: %s\n", dlerror());
			return;
		}
/* (a missing one is told of: without wait or flush_fence every commit waits for the GPU, and nothing else shows it) */
#define SYM(f) do { \
			if ((api.f = dlsym(h, "lvmtl_" #f)) == NULL) { \
				fprintf(stderr, "LVMetal: libOSMesa has no lvmtl_" #f "\n"); \
			} \
		} while (0)
		SYM(init); SYM(shader_create); SYM(shader_spirv); SYM(sampler_create); SYM(blend_create); SYM(depth_create);
		SYM(state_destroy); SYM(buffer_create); SYM(texture_create); SYM(texture_iosurface); SYM(texture_iosurface_plane); SYM(texture_buffer); SYM(texture_upload);
		SYM(res_destroy); SYM(shader_flags); SYM(pass_begin); SYM(draw); SYM(pass_end); SYM(flush); SYM(dispatch); SYM(texture_download); SYM(texture_aspect); SYM(texture_view); SYM(texture_copy); SYM(texture_copy_box); SYM(texture_turn); SYM(air_reflect); SYM(shader_spirv2); SYM(spirv_nir);
		SYM(velems_create); SYM(flush_fence); SYM(submit); SYM(wait); SYM(air_nir); SYM(shader_create_fs);
		SYM(shader_create_kept); SYM(texture_zero); SYM(texture_swizzle); SYM(texture_mips); SYM(texture_from_buffer);
		SYM(shader_empty_fs); SYM(buffer_copy); SYM(buffer_seen); SYM(buffer_news); SYM(visible_begin); SYM(yuv); SYM(draw_sum); SYM(draw_sum_why); SYM(draw_reads); SYM(surface_promise);
#undef SYM
		if (api.init == NULL || api.flush == NULL || api.draw == NULL || api.shader_spirv == NULL) {
			fprintf(stderr, "LVMetal: libOSMesa has no lvmtl entry points\n");
			return;
		}
		unsigned (*abi)(void) = dlsym(h, "lvmtl_abi");
		if (abi == NULL || abi() != LVMTL_ABI) {
			fprintf(stderr, "LVMetal: libOSMesa is of another build (%x, wanted %x): no GPU path\n", abi != NULL ? abi() : 0, LVMTL_ABI);
			return;
		}
		if (!lv_bootarg("glhwastc", 1)) {
			setenv("FD_A5XX_ASTC", "0", 1);         /* as eagl (userland/gpu/patch_hwastc.py): no ASTC from the GPU */
		}
		if (!lv_bootarg("lv_endnop", 1)) {
			setenv("FD_IR3_ENDNOP", "0", 1);        /* freedreno-a5xx-enddelay.patch: no delay before the end of compute programs */
		}
		/*
		 * Halves are computed in 32 bits for the camera's sake (lvlower.c, half32_size). CoreAnimation's shaders have colours for
		 * a screen of 8 bits in them: 16 bits are enough, and the heaviest frames take a tenth less. lv_metal_half=0: 32 bits.
		 */
		if (strcmp(getprogname(), "backboardd") == 0 && lv_bootarg("lv_metal_half", 1)) {
			setenv("LVMTL_HALF32", "0", 0);
		}
		ok = api.init();
		fprintf(stderr, "LVMetal: GPU path %s\n", ok ? "on" : "not available (lvmtl_init failed)");
		if (ok) {
			int ir3dbg = lv_bootarg("lv_metal_ir3dbg", 0);
			void (*setdbg)(unsigned) = dlsym(h, "lvmtl_set_debug");
			if (ir3dbg != 0 && setdbg != NULL) {
				setdbg((unsigned)ir3dbg);
			}
			/* a5xx atomics: source order (userland/mesa/freedreno-a5xx-atomic.patch) */
			void (*setatomic)(int) = dlsym(h, "lvmtl_set_atomic");
			if (setatomic != NULL) {
				setatomic(lv_bootarg("lv_metal_atomic", 0));
			}
			void (*cstest)(void) = dlsym(h, "lvmtl_cstest");
			if (lv_bootarg("lv_metal_cstest", 0) && cstest != NULL) {
				cstest();
			}
			lv_load_cache();
			/* compiled kernels are kept beside the translated ones (lv_metal_store=0: compiled in every process again) */
			void (*setstore)(const char *, uint64_t) = dlsym(h, "lvmtl_set_store");
			if (setstore != NULL && lv_bootarg("lv_metal_store", 1) != 0) {
				setstore(NSTemporaryDirectory().fileSystemRepresentation, lv_mesa_id());
			}
			/*
			 * T9 (lv_metal_cstest=2): the real MPS kernel F11H from the cache, with resources as T6-T8 (which pass) and a
			 * parameter buffer starting as Pride's did (281x91); faults like Pride's dispatches (FAR 0x41a800) or not.
			 */
			/* T12 (lv_metal_cstest=7): Pride's setup kernel from the cache, as Pride runs it (particles 160 KB, params) */
			if (lv_bootarg("lv_metal_cstest", 0) == 7 && setdbg != NULL) {
				setdbg(0x80000000u | (unsigned)lv_bootarg("lv_metal_ir3dbg", 0));
				const struct lvmc_rec *r = NULL;
				for (uint32_t i = 0; i < nrecs; i++) {
					if (recs[i].stage == 2 && strcmp(recs[i].name, "setup") == 0) {
						r = &recs[i];
					}
				}
				struct lvmtl_spec sp[3] = { { .id = 0, .bits = 32 }, { .id = 1, .bits = 1 }, { .id = 2, .bits = 1 } };
				void *cs = r != NULL && r->lib < nlibs ? api.shader_spirv(2, (const uint32_t *)(cache + lib_off[r->lib]),
				    lib_size[r->lib] / 4, "setup", sp, 3) : NULL;
				void *m0 = NULL, *m1 = NULL;
				lvmtl_res *b0 = api.buffer_create(163840, &m0), *b1 = api.buffer_create(16384, &m1);
				fprintf(stderr, "LVMetal: T12 setup: rec %p shader %p nbuf %u\n", (const void *)r, cs, r ? r->nbuf : 0);
				if (cs != NULL && b0 != NULL && b1 != NULL) {
					static const uint32_t params[4] = { 0x43bb8000, 0x444b0000, 4, 64 };
					memset(m0, 0, 163840);
					memset(m1, 0, 16384);
					memcpy(m1, params, sizeof(params));
					struct lvmtl_dispatch d;
					memset(&d, 0, sizeof(d));
					d.cs.shader = cs;
					d.cs.nbuf = 2;
					d.cs.ptr[0] = 0;
					d.cs.ptr[1] = 1ull << 32;
					d.ssbo[0] = b0;
					d.ssbo[1] = b1;
					d.nssbo = 2;
					d.grid[0] = 128; d.grid[1] = 1; d.grid[2] = 1;
					d.block[0] = 32; d.block[1] = 1; d.block[2] = 1;
					api.dispatch(&d);
					const uint32_t *w = m0;
					unsigned nz = 0;
					for (unsigned k = 0; k < 163840 / 4; k++) {
						nz += w[k] != 0;
					}
					fprintf(stderr, "LVMetal: T12 setup done: CPU view %u words not 0 (%08x %08x %08x %08x)\n", nz, w[0], w[1], w[2], w[3]);
				}
			}
			if (lv_bootarg("lv_metal_cstest", 0) >= 2 && lv_bootarg("lv_metal_cstest", 0) <= 6 && setdbg != NULL) {
				setdbg(0x80000000u);            /* (dispatches waited for, SSBOs read back) */
				const struct lvmc_rec *r = NULL;
				for (uint32_t i = 0; i < nrecs; i++) {
					if (recs[i].stage == 2 && strcmp(recs[i].name, "F11H") == 0) {
						r = &recs[i];
					}
				}
				struct lvmtl_spec sp[3] = { { .id = 0, .bits = 32 }, { .id = 1, .bits = 4 }, { .id = 2, .bits = 1 } };
				void *cs = r != NULL && r->lib < nlibs ? api.shader_spirv(2, (const uint32_t *)(cache + lib_off[r->lib]),
				    lib_size[r->lib] / 4, "F11H", sp, 3) : NULL;
				void *map = NULL;
				lvmtl_res *pb = api.buffer_create(16384, &map);
				lvmtl_res *src = api.texture_create(10, 2, 281, 609, 1, 1, 1, 1 | 4);         /* R8, read + render target */
				/* the output: BGRA, or with lv_metal_cstest=4 R16Float as Pride's (pipe format 80) */
				lvmtl_res *dst = api.texture_create(lv_bootarg("lv_metal_cstest", 0) == 4 ? 25 : 80, 2, 281, 91, 1, 1, 1, 1 | 2);
				struct lvmtl_sampler_desc sd = { .mag = 1, .min = 1, .normalized = 1, .lod_max = 1000.0f };
				if (lv_bootarg("lv_metal_cstest", 0) == 6) {
					sd.s = sd.t = sd.r = 4;         /* ClampToZero: a border colour (MPS's edge mode) */
				}
				void *smp = api.sampler_create(&sd);
				fprintf(stderr, "LVMetal: T9 F11H: rec %p shader %p buf %p src %p dst %p\n", (const void *)r, cs, (void *)pb,
				    (void *)src, (void *)dst);
				if (cs != NULL && pb != NULL && map != NULL && src != NULL && dst != NULL) {
					/* Pride's first dispatch's parameters (run cst4); lv_metal_cstest=3: without the two 64-bit values at +0x50 */
					uint32_t head[32] = { 0x005b0119, 0, 0, 0xc0e00000, 0x3f800000, 0, 0, 0, 0, 0x3f800000, 0, 0, 0x3dffc58e, 0x3dd0d956,
						0x3dae5d6e, 0x3d8e12d9, 0x3d640606, 0x3d2393de, 0x3cbc8f89, 0, 0x6d9012c0, 1, 0x04d08028, 1, 0, 0, 0, 0,
						0x3f800000, 0, 0, 0 };
					if (lv_bootarg("lv_metal_cstest", 0) == 3) {
						head[20] = head[21] = head[22] = head[23] = 0;
					}
					memset(map, 0, 16384);
					memcpy(map, head, sizeof(head));
					struct lvmtl_dispatch d;
					memset(&d, 0, sizeof(d));
					d.cs.shader = cs;
					d.cs.nbuf = 1;
					d.cs.ptr[0] = 0;
					d.cs.tex[2] = src;
					d.cs.ntex = 3;
					d.cs.img[1] = dst;
					d.cs.nimg = 2;
					d.cs.samp[3] = smp;
					d.cs.nsamp = 4;
					d.ssbo[0] = pb;
					d.nssbo = 1;
					d.grid[0] = 9; d.grid[1] = 23; d.grid[2] = 1;
					d.block[0] = 32; d.block[1] = 4; d.block[2] = 1;
					if (lv_bootarg("lv_metal_cstest", 0) == 5) {
						/* as Pride: a render pass into the R8 texture the kernel samples, not flushed, then the dispatch */
						struct lvmtl_pass p;
						memset(&p, 0, sizeof(p));
						p.color[0] = src;
						p.load[0] = 2;
						p.clear[0][0] = 0.5f;
						p.width = 281;
						p.height = 609;
						api.pass_begin(&p);
						api.pass_end();
						fprintf(stderr, "LVMetal: T9 after a cleared pass into its source\n");
					}
					api.dispatch(&d);
					fprintf(stderr, "LVMetal: T9 F11H dispatched (a reset above means it faulted)\n");
				}
			}
			if (lv_bootarg("lv_metal_watch", 1)) {
				lv_watch(3);
			}
		}
	});
	return ok ? &api : NULL;
}

const struct lvmc_rec *
lv_shader_rec(NSString *name, unsigned stage)
{
	const char *n = name.UTF8String;
	if (n == NULL || lv_gpu() == NULL) {
		return NULL;
	}
	for (uint32_t i = 0; i < nrecs; i++) {
		if (recs[i].stage == stage && strncmp(recs[i].name, n, sizeof(recs[i].name)) == 0) {
			if ((size_t)recs[i].nir_off + recs[i].nir_size > cache_size) {
				return NULL;
			}
			return &recs[i];
		}
	}
	return NULL;
}

int
lv_tex_index(const struct lvmc_rec *rec, unsigned i, NSData *specs)
{
	int m = rec->tex[i].metal;
	if (m > -2000 || m <= -4000) {   /* (-(4000 + n): colour attachment n, the caller's) */
		return m;
	}
	uint32_t id = 3 + (uint32_t)(-(m + 2000));       /* Iridium: function constant n is SpecId 3 + n */
	const struct lvmtl_spec *sp = specs.bytes;
	for (NSUInteger k = 0; k < specs.length / sizeof(*sp); k++) {
		if (sp[k].id == id) {
			return (int)(int32_t)sp[k].bits;
		}
	}
	return -1;
}

/* FNV-1a over 64-bit words (the rest byte by byte): the kept shader files' checksum */
uint64_t
lv_sum64(const void *p, size_t n)
{
	const uint8_t *b = p;
	uint64_t h = 1469598103934665603ull ^ n;
	for (; n >= 8; n -= 8, b += 8) {
		uint64_t w;
		memcpy(&w, b, 8);
		h = (h ^ w) * 1099511628211ull;
		h ^= h >> 32;
	}
	for (; n != 0; n--, b++) {
		h = (h ^ *b) * 1099511628211ull;
	}
	return h;
}

/*
 * The kept NIR is Mesa's serialization of this very build: a file from an older libOSMesa read by a newer one
 * aborted mediaserverd in nir_deserialize at boot (runs nr1216c-af1216a). Its name carries libOSMesa's LC_UUID.
 */
uint64_t
lv_mesa_id(void)
{
	static uint64_t mesa_id;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		Dl_info di;
		mesa_id = 1;
		if (api.shader_create != NULL && dladdr((const void *)api.shader_create, &di) != 0 && di.dli_fbase != NULL) {
			const struct mach_header_64 *mh = (const struct mach_header_64 *)di.dli_fbase;
			const uint8_t *lc = (const uint8_t *)(mh + 1);
			for (uint32_t c = 0; c < mh->ncmds; c++) {
				const struct load_command *l = (const struct load_command *)lc;
				if (l->cmd == LC_UUID) {
					const uint8_t *u = ((const struct uuid_command *)l)->uuid;
					for (int k = 0; k < 16; k++) {
						mesa_id = (mesa_id ^ u[k]) * 1099511628211ull;
					}
					break;
				}
				lc += l->cmdsize;
			}
		}
		const char *wide = getenv("LVMTL_HALF32");      /* (other shaders of the same functions) */
		if (wide != NULL && atoi(wide) == 0) {
			mesa_id = (mesa_id ^ 16) * 1099511628211ull;
		}
	});
	return mesa_id;
}

/*
 * A file for something this build of libOSMesa made: <tmp>/<kind>-<build>-<key>.nir (its own "lvbin" ones are named alike).
 * What another build left there is of no use to anybody, and is taken away once.
 */
NSString *
lv_kept_file(NSString *kind, uint64_t key)
{
	static NSString *dir, *build;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		dir = NSTemporaryDirectory();
		build = [NSString stringWithFormat:@"-%08x-", (unsigned)lv_mesa_id()];
		NSString *d = dir, *b = build;
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
			NSFileManager *fm = [NSFileManager new];
			unsigned n = 0;
			for (NSString *f in [fm contentsOfDirectoryAtPath:d error:NULL]) {
				if (([f hasPrefix:@"lvair-"] || [f hasPrefix:@"lvmtl-"] || [f hasPrefix:@"lvbin-"]) && ![f containsString:b]) {
					n += [fm removeItemAtPath:[d stringByAppendingPathComponent:f] error:NULL];
				}
			}
			if (n != 0) {
				fprintf(stderr, "LVMetal: %u shader files of other builds removed\n", n);
			}
		});
	});
	return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@%@%016llx.nir", kind, build, (unsigned long long)key]];
}

void *
lv_shader(const struct lvmc_rec *rec, NSData *specs)
{
	return lv_shader_map(rec, specs, NULL);
}

void *
lv_shader_map(const struct lvmc_rec *rec, NSData *specs, NSData **mapOut)
{
	static NSMutableDictionary *made, *maps;
	static NSLock *lock;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		lock = [NSLock new];
		made = [NSMutableDictionary dictionary];
		maps = [NSMutableDictionary dictionary];
	});
	uint32_t i = (uint32_t)(rec - recs);
	NSMutableData *key = [NSMutableData dataWithBytes:&i length:4];
	if (specs != nil) {
		[key appendData:specs];
	}
	[lock lock];
	NSValue *v = made[key];
	void *s = [v isKindOfClass:[NSValue class]] ? v.pointerValue : NULL;
	/*
	 * A big library (VideoToolbox's transfer kernel, 3.5 MB of SPIR-V) takes seconds to specialize: it is made on a
	 * queue of its own while the caller goes on without it (a dispatch is skipped), else the extension is killed for
	 * not checking in (CollectionsPoster, run vta). made[key] is NSNull until then.
	 */
	static dispatch_queue_t slow;
	if (slow == nil) {
		slow = dispatch_queue_create("lvmetal.shaders", DISPATCH_QUEUE_SERIAL);
	}
	unsigned nspecs = (unsigned)(specs.length / sizeof(struct lvmtl_spec));
	/*
	 * ... and kept on disk (the process's temporary directory, by function and constants): VideoToolbox transfers on
	 * the main thread right after CollectionsPoster starts, before the background specialization (45 s) is done, so
	 * only the next start can use it - from the file, at once (runs vtg-vti).
	 */
	NSString *file = nil;
	const uint64_t mesa_id = lv_mesa_id();
	if (v == nil && nspecs != 0 && rec->lib < nlibs && lib_size[rec->lib] > (1u << 20) && api.spirv_nir != NULL) {
		uint64_t h = 1469598103934665603ull ^ 3;     /* (3: since the file ends with its checksum) */
		h = (h ^ mesa_id) * 1099511628211ull;        /* (the Mesa build that wrote it) */
		const uint8_t *kb = key.bytes;
		for (NSUInteger k = 0; k < key.length; k++) {
			h = (h ^ kb[k]) * 1099511628211ull;
		}
		for (unsigned k = 0; k < 64 && rec->name[k]; k++) {
			h = (h ^ (uint8_t)rec->name[k]) * 1099511628211ull;
		}
		file = lv_kept_file(@"lvmtl", h);
		NSData *disk = [NSData dataWithContentsOfFile:file];
		/* a file cut by a hard reset before its data reached the disk reads as zeros: made again */
		uint64_t sum = 0;
		if (disk.length > LVMTL_SLOTMAP_SIZE + 8) {
			memcpy(&sum, (const uint8_t *)disk.bytes + disk.length - 8, 8);
			disk = [disk subdataWithRange:NSMakeRange(0, disk.length - 8)];
		}
		if (disk.length > LVMTL_SLOTMAP_SIZE && sum == lv_sum64(disk.bytes, disk.length)) {
			CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
			s = api.shader_create((int)rec->stage, (const uint8_t *)disk.bytes + LVMTL_SLOTMAP_SIZE, disk.length - LVMTL_SLOTMAP_SIZE);
			if (s != NULL) {
				maps[key] = [disk subdataWithRange:NSMakeRange(0, LVMTL_SLOTMAP_SIZE)];
				made[key] = [NSValue valueWithPointer:s];
				fprintf(stderr, "LVMetal: shader %s from %s (%.1f ms)\n", rec->name, file.lastPathComponent.UTF8String,
				    (CFAbsoluteTimeGetCurrent() - t0) * 1e3);
				if (mapOut != NULL) {
					*mapOut = maps[key];
				}
				[lock unlock];
				return s;
			}
		}
	}
	if (v == nil && nspecs != 0 && rec->lib < nlibs && lib_size[rec->lib] > (1u << 20) && api.spirv_nir != NULL) {
		made[key] = [NSNull null];
		NSData *keyCopy = [key copy], *specCopy = [specs copy];
		dispatch_async(slow, ^{
			char name[65];
			memcpy(name, rec->name, 64);
			name[64] = 0;
			uint8_t map[LVMTL_SLOTMAP_SIZE];
			CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
			size_t sz = 0;
			void *nir = api.spirv_nir((int)rec->stage, (const uint32_t *)(cache + lib_off[rec->lib]),
			    lib_size[rec->lib] / 4, name, specCopy.bytes, nspecs, map, &sz);
			void *made1 = nir != NULL ? api.shader_create((int)rec->stage, nir, sz) : NULL;
			if (nir != NULL && made1 != NULL && file != nil) {
				NSMutableData *disk = [NSMutableData dataWithBytes:map length:sizeof(map)];
				[disk appendBytes:nir length:sz];
				uint64_t sum = lv_sum64(disk.bytes, disk.length);
				[disk appendBytes:&sum length:8];
				BOOL ok = [disk writeToFile:file atomically:YES];
				fprintf(stderr, "LVMetal: shader %s kept in %s (%zu bytes): %s\n", rec->name, file.lastPathComponent.UTF8String,
				    sz, ok ? "ok" : "not written");
			}
			free(nir);
			[lock lock];
			maps[keyCopy] = [NSData dataWithBytes:map length:sizeof(map)];
			made[keyCopy] = [NSValue valueWithPointer:made1];
			[lock unlock];
			fprintf(stderr, "LVMetal: shader %s (%u constants, in the background) -> %p (%.1f ms)\n", rec->name, nspecs / 2,
			    made1, (CFAbsoluteTimeGetCurrent() - t0) * 1e3);
		});
		[lock unlock];
		if ([NSThread isMainThread]) {
			return NULL;
		}
		dispatch_sync(slow, ^{ });      /* (off the main thread the caller waits for it: no dispatch lost) */
		return lv_shader_map(rec, specs, mapOut);
	}
	if ([v isKindOfClass:[NSNull class]]) {
		[lock unlock];
		if ([NSThread isMainThread]) {
			return NULL;        /* (still being made) */
		}
		dispatch_sync(slow, ^{ });
		return lv_shader_map(rec, specs, mapOut);
	}
	if (v == nil) {
		CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
		unsigned n = (unsigned)(specs.length / sizeof(struct lvmtl_spec));
		if (n == 0) {
			/* (the cache stays mapped for good: no copy of the NIR) */
			s = (api.shader_create_kept ?: api.shader_create)((int)rec->stage, cache + rec->nir_off, rec->nir_size);
		} else if (rec->lib == LVMC_VARIANT || (rec->lib < nlibs && lib_size[rec->lib] != 0)) {
			const bool variant = rec->lib == LVMC_VARIANT;
			const uint32_t *words = (const uint32_t *)(cache + (variant ? rec->nir_off : lib_off[rec->lib]));
			const size_t nwords = (variant ? rec->nir_size : lib_size[rec->lib]) / 4;
			char name[65];
			memcpy(name, rec->name, 64);
			name[64] = 0;
			name[strcspn(name, "#")] = 0;
			if (api.shader_spirv2 != NULL) {
				uint8_t map[LVMTL_SLOTMAP_SIZE];
				s = api.shader_spirv2((int)rec->stage, words, nwords,
				    name, specs.bytes, n, map);
				maps[key] = [NSData dataWithBytes:map length:sizeof(map)];
			} else {
				s = api.shader_spirv((int)rec->stage, words, nwords,
				    name, specs.bytes, n);
			}
		}
		made[key] = [NSValue valueWithPointer:s];
		fprintf(stderr, "LVMetal: shader %s (%u constants) -> %p (%.1f ms)\n", rec->name, n / 2, s,
		    (CFAbsoluteTimeGetCurrent() - t0) * 1e3);
	}
	if (mapOut != NULL) {
		*mapOut = maps[key];
	}
	[lock unlock];
	return s;
}

/* ---- function constants: what the app set, kept on the MTLFunctionConstantValues and then on the function ---- */
static char kVals;

static unsigned
lv_type_size(MTLDataType t)
{
	switch (t) {
	case MTLDataTypeBool: case MTLDataTypeChar: case MTLDataTypeUChar:
		return 1;
	case MTLDataTypeHalf: case MTLDataTypeShort: case MTLDataTypeUShort:
		return 2;
	case MTLDataTypeFloat: case MTLDataTypeInt: case MTLDataTypeUInt:
		return 4;
	case MTLDataTypeLong: case MTLDataTypeULong:
		return 8;
	default:
		return 0;
	}
}

static void
lv_record_value(id cv, id key, const void *value, MTLDataType type)
{
	unsigned sz = lv_type_size(type);
	if (cv == nil || key == nil || value == NULL) {
		return;
	}
	if (sz == 0) {
		fprintf(stderr, "LVMetal: function constant %s of type %lu not taken\n", [[key description] UTF8String],
		    (unsigned long)type);
		return;
	}
	uint64_t bits = 0;
	memcpy(&bits, value, sz);
	if (type == MTLDataTypeBool) {
		bits = bits != 0;
	}
	@synchronized (cv) {
		NSMutableDictionary *d = objc_getAssociatedObject(cv, &kVals);
		if (d == nil) {
			d = [NSMutableDictionary dictionary];
			objc_setAssociatedObject(cv, &kVals, d, OBJC_ASSOCIATION_RETAIN);
		}
		d[key] = [NSData dataWithBytes:&bits length:8];
	}
}

/* hooked: the constant-value setters, per class that has them (Metal's image: MTLFunctionConstantValues and its
 * MTLFunctionConstantValuesInternal). A specialized function keeps its values object (-baseFunctionConstantValues). */
#define LV_MAXHOOK 8
#define LV_KINDS 3
static struct { __unsafe_unretained Class c; IMP orig; } hk[LV_KINDS][LV_MAXHOOK];
static unsigned nhk[LV_KINDS];

/*
 * The original of a hooked method. A subclass's original may call super on the same object, which lands in the
 * superclass's hook: the search then starts above the class already used (per thread and object), so the chain runs
 * once (no loop). Any other call starts from the object's class. LV_CALL wraps the call and puts the cursor back.
 */
static __thread __unsafe_unretained Class lv_cur[LV_KINDS];
static __thread void *lv_cur_obj[LV_KINDS];

static IMP
lv_orig(int kind, id self)
{
	BOOL again = lv_cur[kind] != Nil && lv_cur_obj[kind] == (__bridge void *)self;
	Class start = again ? class_getSuperclass(lv_cur[kind]) : object_getClass(self);
	lv_cur_obj[kind] = (__bridge void *)self;
	for (Class c = start; c != Nil; c = class_getSuperclass(c)) {
		for (unsigned i = 0; i < nhk[kind]; i++) {
			if (hk[kind][i].c == c) {
				lv_cur[kind] = c;
				return hk[kind][i].orig;
			}
		}
	}
	return NULL;
}

#define LV_CALL(kind, expr) do { __unsafe_unretained Class lv_saved = lv_cur[kind]; void *lv_saved_obj = lv_cur_obj[kind]; \
	expr; lv_cur[kind] = lv_saved; lv_cur_obj[kind] = lv_saved_obj; } while (0)

static void
h_setIdx(id self, SEL _cmd, const void *value, MTLDataType type, NSUInteger index)
{
	lv_record_value(self, @(index), value, type);
	LV_CALL(0, ((void (*)(id, SEL, const void *, MTLDataType, NSUInteger))lv_orig(0, self))(self, _cmd, value, type, index));
}

static void
h_setRange(id self, SEL _cmd, const void *values, MTLDataType type, NSRange range)
{
	unsigned sz = lv_type_size(type);
	for (NSUInteger i = 0; i < range.length && sz != 0; i++) {
		lv_record_value(self, @(range.location + i), (const uint8_t *)values + i * sz, type);
	}
	LV_CALL(1, ((void (*)(id, SEL, const void *, MTLDataType, NSRange))lv_orig(1, self))(self, _cmd, values, type, range));
}

static void
h_setName(id self, SEL _cmd, const void *value, MTLDataType type, NSString *name)
{
	lv_record_value(self, [name copy], value, type);
	LV_CALL(2, ((void (*)(id, SEL, const void *, MTLDataType, NSString *))lv_orig(2, self))(self, _cmd, value, type, name));
}

void
lv_metal_hooks(void)
{
	Class cvc = objc_getClass("MTLFunctionConstantValues");
	Dl_info info;
	if (cvc == Nil || dladdr((__bridge const void *)cvc, &info) == 0 || info.dli_fname == NULL) {
		fprintf(stderr, "LVMetal: hooks: no MTLFunctionConstantValues\n");
		return;
	}
	/*
	 * No hooks for now: hooking the setters of MTLFunctionConstantValuesInternal looped (AegirPoster spun at 30-40 %
	 * CPU and never drew, runs mtd/mtg). Look at what the values object offers instead (run mth).
	 */
	(void)h_setIdx;
	(void)h_setRange;
	(void)h_setName;
	Class ic = objc_getClass("MTLFunctionConstantValuesInternal");
	for (Class c = ic; c != Nil && c != [NSObject class]; c = class_getSuperclass(c)) {
		unsigned n = 0;
		Method *ms = class_copyMethodList(c, &n);
		for (unsigned i = 0; i < n; i++) {
			fprintf(stderr, "LVMetal: cv %s -%s %s\n", class_getName(c), sel_getName(method_getName(ms[i])),
			    method_getTypeEncoding(ms[i]) ?: "");
		}
		free(ms);
		Ivar *iv = class_copyIvarList(c, &n);
		for (unsigned i = 0; i < n; i++) {
			fprintf(stderr, "LVMetal: cv %s ivar %s %s\n", class_getName(c), ivar_getName(iv[i]), ivar_getTypeEncoding(iv[i]) ?: "");
		}
		free(iv);
	}
}

/* the constants a values object sets, for the constants `base` declares, as struct lvmtl_spec pairs (nil: none set) */
static NSData *
lv_specs_from(id cv, id base)
{
	SEL get = sel_registerName("constantValueWithFunctionConstant:");
	if (cv == nil || base == nil || ![cv respondsToSelector:get]) {
		return nil;
	}
	NSDictionary *fc = [base respondsToSelector:@selector(functionConstantsDictionary)] ? [base functionConstantsDictionary] : nil;
	NSMutableData *out = [NSMutableData data];
	unsigned set = 0;
	for (MTLFunctionConstant *c in fc.allValues) {
		const void *p = ((const void *(*)(id, SEL, id))objc_msgSend)(cv, get, c);
		if (p == NULL) {
			continue;
		}
		struct lvmtl_spec sp[2];
		memset(sp, 0, sizeof(sp));
		sp[0].id = (uint32_t)(3 + c.index);
		unsigned sz = lv_type_size(c.type);
		memcpy(&sp[0].bits, p, sz != 0 && sz <= 8 ? sz : 4);
		sp[1].id = (uint32_t)(3 + 65536 + c.index);
		sp[1].bits = 1;
		/* a vector (Portrait's renderer: ushort4): its other parts have SpecIds of their own */
		static const MTLDataType scalar[] = { MTLDataTypeFloat, MTLDataTypeHalf, MTLDataTypeInt, MTLDataTypeUInt, MTLDataTypeShort,
			                              MTLDataTypeUShort, MTLDataTypeChar, MTLDataTypeUChar };
		for (unsigned k = 0; sz == 0 && k < sizeof(scalar) / sizeof(scalar[0]); k++) {
			if (c.type <= scalar[k] || c.type > scalar[k] + 3) {
				continue;
			}
			const unsigned one = lv_type_size(scalar[k]);
			sp[0].bits = 0;
			memcpy(&sp[0].bits, p, one);
			for (unsigned part = 1; part <= c.type - scalar[k]; part++) {
				struct lvmtl_spec more[2];
				memset(more, 0, sizeof(more));
				more[0].id = (uint32_t)(0x40000 + 4 * c.index + part);
				memcpy(&more[0].bits, (const uint8_t *)p + part * one, one);
				more[1] = sp[1];
				[out appendBytes:more length:sizeof(more)];
			}
		}
		[out appendBytes:sp length:sizeof(sp)];
		set++;
	}
	static int said;
	if (said++ < 8) {
		fprintf(stderr, "LVMetal: %s: %u of %lu constants set\n", [[base name] UTF8String], set, (unsigned long)fc.count);
		/* boot-arg lv_metal_specdump=1: the values, for spv2ir3 -s id=value on the host */
		if (lv_bootarg("lv_metal_specdump", 0) && said == 1) {
			const struct lvmtl_spec *sp = out.bytes;
			char line[400];
			int len = 0;
			for (NSUInteger k = 0; k < out.length / sizeof(*sp); k += 2) {
				len += snprintf(line + len, sizeof(line) - (size_t)len, " -s %u=%llu", sp[k].id, (unsigned long long)sp[k].bits);
				if (len > 120) {
					fprintf(stderr, "LVMetal: specs%s\n", line);
					len = 0;
				}
			}
			if (len) {
				fprintf(stderr, "LVMetal: specs%s\n", line);
			}
		}
	}
	return set != 0 ? out : nil;
}

static char kSpecs;     /* a specialized function's constants (struct lvmtl_spec pairs), from lv_spec_hooks */

/*
 * A function specialized through -[_MTLFunctionInternal newSpecializedFunctionWithDescriptor:...] (VideoToolbox's
 * transfer kernel; the compiler service does it) declares no constants and has no base values: the values are taken
 * from the descriptor there, against the base function, and kept on the result. Boot-arg lv_metal_spechook=0: off.
 */
void
lv_spec_hooks(void)
{
	static int done;
	if (done++ || !lv_bootarg("lv_metal_spechook", 1)) {
		return;
	}
	Class c = objc_getClass("_MTLFunctionInternal");
	SEL s1 = sel_registerName("newSpecializedFunctionWithDescriptor:destinationArchive:functionCache:error:");
	SEL s2 = sel_registerName("newSpecializedFunctionWithDescriptor:destinationArchive:functionCache:sync:completionHandler:");
	Method m1 = c != Nil ? class_getInstanceMethod(c, s1) : NULL;
	Method m2 = c != Nil ? class_getInstanceMethod(c, s2) : NULL;
	if (m1 != NULL) {
		IMP o1 = method_getImplementation(m1);
		method_setImplementation(m1, imp_implementationWithBlock(^id(id me, id desc, id arch, id cache, NSError **err) {
			id r = ((id (*)(id, SEL, id, id, id, NSError **))o1)(me, s1, desc, arch, cache, err);
			NSData *sp = r != nil ? lv_specs_from([desc valueForKey:@"constantValues"], me) : nil;
			if (sp != nil) {
				objc_setAssociatedObject(r, &kSpecs, sp, OBJC_ASSOCIATION_RETAIN);
			}
			lv_air_base(r, me);
			return r;
		}));
	}
	if (m2 != NULL) {
		IMP o2 = method_getImplementation(m2);
		method_setImplementation(m2, imp_implementationWithBlock(^void(id me, id desc, id arch, id cache, BOOL sync, id handler) {
			NSData *sp = lv_specs_from([desc valueForKey:@"constantValues"], me);
			void (^h)(id, NSError *) = handler;
			void (^wrapped)(id, NSError *) = ^(id fn, NSError *e) {
				if (fn != nil && sp != nil) {
					objc_setAssociatedObject(fn, &kSpecs, sp, OBJC_ASSOCIATION_RETAIN);
				}
				lv_air_base(fn, me);
				if (h != nil) {
					h(fn, e);
				}
			};
			((void (*)(id, SEL, id, id, id, BOOL, id))o2)(me, s2, desc, arch, cache, sync, wrapped);
		}));
	}
	fprintf(stderr, "LVMetal: specialization hooks %s %s\n", m1 != NULL ? "sync" : "-", m2 != NULL ? "async" : "-");
}

NSData *
lv_function_specs(id<MTLFunction> f)
{
	NSData *kept = objc_getAssociatedObject(f, &kSpecs);
	if (kept != nil) {
		return kept;
	}
	id cv = [(id)f respondsToSelector:@selector(baseFunctionConstantValues)] ? [(id)f baseFunctionConstantValues] : nil;
	NSDictionary *d;
	if (cv == nil) {
		return nil;
	}
	static int told;
	if (told++ < 6) {
		fprintf(stderr, "LVMetal: %s constants: %s %s\n", [[(id)f name] UTF8String], object_getClassName(cv),
		    [[[cv description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String]);
	}
	@synchronized (cv) {
		d = [objc_getAssociatedObject(cv, &kVals) copy];
	}
	NSDictionary *fc = [(id)f respondsToSelector:@selector(functionConstantsDictionary)] ? [f functionConstantsDictionary] : nil;
	if (d.count == 0) {
		/*
		 * The values straight from the constant values object, one per constant the function declares
		 * (-constantValueWithFunctionConstant: of MTLFunctionConstantValuesInternal: a pointer to the value, NULL if
		 * not set). The setter hooks that filled kVals are off (they looped, runs mtd/mtg), so before this no
		 * function ever got its constants (VideoToolbox's transfer kernel: everything a constant picks was cut).
		 */
		SEL get = sel_registerName("constantValueWithFunctionConstant:");
		if (![cv respondsToSelector:get]) {
			return nil;
		}
		NSMutableData *out = [NSMutableData data];
		unsigned set = 0;
		for (MTLFunctionConstant *c in fc.allValues) {
			const void *p = ((const void *(*)(id, SEL, id))objc_msgSend)(cv, get, c);
			if (p == NULL) {
				continue;
			}
			struct lvmtl_spec sp[2];
			memset(sp, 0, sizeof(sp));
			sp[0].id = (uint32_t)(3 + c.index);
			unsigned sz = lv_type_size(c.type);
			static int shown;
			if (shown++ < 48) {
				const uint8_t *b = p;
				fprintf(stderr, "LVMetal: %s: constant %s index %lu type %lu required %d: %02x %02x %02x %02x\n",
				    [[(id)f name] UTF8String], c.name.UTF8String, (unsigned long)c.index, (unsigned long)c.type,
				    (int)c.required, b[0], b[1], b[2], b[3]);
			}
			memcpy(&sp[0].bits, p, sz != 0 && sz <= 8 ? sz : 4);
			sp[1].id = (uint32_t)(3 + 65536 + c.index);
			sp[1].bits = 1;
			[out appendBytes:sp length:sizeof(sp)];
			set++;
		}
		static int said;
		if (said++ < 8) {
			fprintf(stderr, "LVMetal: %s: %u of %lu constants set\n", [[(id)f name] UTF8String], set, (unsigned long)fc.count);
		}
		return set != 0 ? out : nil;
	}
	NSMutableData *out = [NSMutableData data];
	NSArray *keys = [d.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
		return [[a description] compare:[b description]];
	}];
	for (id k in keys) {
		NSUInteger index;
		if ([k isKindOfClass:[NSNumber class]]) {
			index = [k unsignedIntegerValue];
		} else {
			MTLFunctionConstant *c = fc[k];
			if (c == nil) {
				continue;
			}
			index = c.index;
		}
		struct lvmtl_spec s[2];
		memset(s, 0, sizeof(s));
		s[0].id = (uint32_t)(3 + index);
		memcpy(&s[0].bits, [d[k] bytes], 8);
		s[1].id = (uint32_t)(3 + 65536 + index);
		s[1].bits = 1;
		[out appendBytes:s length:sizeof(s)];
	}
	return out;
}

/*
 * Variants made on the host. MetalPerformanceShaders' network kernels pick their texture arguments, and where they are
 * bound, by function constants: the SPIR-V cannot stay general, so metalcache.py translates such a function once per
 * set of constants (lib:function@index=value,...) and keeps it under "<name>#<FNV-1a of the sorted constants>".
 * A set nobody translated is written out in that syntax.
 */
static int
lv_spec_order(const void *a, const void *b)
{
	const uint32_t x = ((const struct lvmtl_spec *)a)->id, y = ((const struct lvmtl_spec *)b)->id;
	return x < y ? -1 : x > y;
}

const struct lvmc_rec *
lv_variant_rec(NSString *name, unsigned stage, NSData *specs)
{
	const NSUInteger n = specs.length / sizeof(struct lvmtl_spec);
	if (n == 0 || name == nil) {
		return NULL;
	}
	NSMutableData *sorted = [specs mutableCopy];
	struct lvmtl_spec *sp = sorted.mutableBytes;
	qsort(sp, n, sizeof(*sp), lv_spec_order);
	NSMutableString *line = [NSMutableString string];
	uint32_t h = 2166136261u;
	for (NSUInteger k = 0; k < n; k++) {
		if (sp[k].id >= 3 + 65536 && sp[k].id < 0x40000) {
			continue;       /* (the "is defined" flags) */
		}
		NSString *one = sp[k].id < 0x40000 ? [NSString stringWithFormat:@"%u=%llu", sp[k].id - 3, (unsigned long long)sp[k].bits] :
		    [NSString stringWithFormat:@"%u.%u=%llu", (sp[k].id - 0x40000) / 4, (sp[k].id - 0x40000) % 4, (unsigned long long)sp[k].bits];
		[line appendFormat:@"%s%@", line.length ? "," : "", one];
	}
	for (const char *c = line.UTF8String; *c; c++) {
		h = (h ^ (uint8_t)*c) * 16777619u;
	}
	const struct lvmc_rec *r = lv_shader_rec([NSString stringWithFormat:@"%@#%08x", name, h], stage);
	if (r == NULL && lv_shader_rec(name, stage) == NULL) {
		static NSMutableSet *told;
		@synchronized ([NSNull null]) {
			told = told ?: [NSMutableSet set];
			NSString *w = [NSString stringWithFormat:@"%@@%@", name, line];
			if (![told containsObject:w]) {
				[told addObject:w];
				fprintf(stderr, "LVMetal: no variant %s\n", w.UTF8String);
			}
		}
	}
	return r;
}

/*
 * Reflection of visible ([[stitchable]]) functions. CoreImage makes a CIKernel from a Metal library
 * (+[CIKernel kernelWithString:fromMetalLibraryData:], PortraitFilters in mediaserverd's capture graph) and counts
 * the kernel's parameters with -[MTLFunction arguments] and -returnType (CIKernelReflection::reflect). For a visible
 * function Metal fills those in -[_MTLFunctionInternal initializeStitchableFunctionMetadata]: it asks
 * [[device compiler] reflectionWithFunction:...] - the driver's compiler service. _MTLDevice's -compiler is nil and
 * LVMetalDevice has none, so the arguments stayed nil: "argument count mismatch ... expected 0", apply gave a nil
 * image and mediaserverd died on it (run ca1212f).
 *
 * The answer is in the metallib itself: each function's RFLT tag points into the library's reflection list (header
 * extension tag RLST), a FlatBuffer ("RBUF", identifier "AIRR") with the function's signature as a list of nodes. Our
 * reading of that layout (no schema; taken from CoreImage's and PortraitFilters' libraries):
 *   root:   field 1 the nodes (vector of tables); a node: field 0 its kind (u32), field 1 its value (table)
 *   kind (low 16 bits) 0x0004 function: name, signature {return node (absent: void), argument nodes}
 *                      0x0002 argument: type node, name
 *                      0x10xx types: scalars (0x02 bool .. 0x0e float, see lv_air_scalar), 0x11 vector {.., element,
 *                      count}, 0x13 matrix {.., element, columns, rows}, 0x16 pointer, 0x1c struct {.., name, member
 *                      nodes}, 0x1b member {offset, .., type, name}
 *                      0x2004 texture, 0x2012 sampler
 * The libraries handed to the device (-newLibraryWithData:error: etc., LVMetal.m) are scanned with lv_library_note;
 * the FlatBuffers of their visible functions are kept by bitcode hash and by name, and the hook below builds the
 * argument list from them (LVReflArgument / LVReflType: what CoreImage asks - name, type, dataTypeDescription with
 * dataType, typeName and members). Boot-arg lv_metal_stitchrefl=0: off (Metal's own path, arguments nil).
 */
static NSMutableDictionary *air_by_hash, *air_by_name;

static id
lv_air_lock(void)
{
	static id lock;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		lock = [NSObject new];
		air_by_hash = [NSMutableDictionary dictionary];
		air_by_name = [NSMutableDictionary dictionary];
	});
	return lock;
}

static uint16_t
lv_rd16(const uint8_t *p)
{
	uint16_t v;
	memcpy(&v, p, 2);
	return v;
}

static uint32_t
lv_rd32(const uint8_t *p)
{
	uint32_t v;
	memcpy(&v, p, 4);
	return v;
}

/* one reflection list entry (u32 size, "RBUF", u32 n, n bytes): the FlatBuffer from its root offset on */
static NSData *
lv_air_payload(const uint8_t *e, size_t avail)
{
	if (avail < 12 || memcmp(e + 4, "RBUF", 4) != 0) {
		return nil;
	}
	uint32_t n = lv_rd32(e + 8);
	if (n > avail - 12) {
		return nil;
	}
	/* (some bytes of padding may come before the root offset; the identifier follows it) */
	const uint8_t *pay = e + 12;
	for (size_t k = 4; k + 4 <= n && k < 64; k++) {
		if (memcmp(pay + k, "AIRR", 4) == 0) {
			return [NSData dataWithBytes:pay + k - 4 length:n - (k - 4)];
		}
	}
	return nil;
}

void
lv_library_note(const void *bytes, size_t size, id owner)
{
	const uint8_t *d = bytes;
	lv_air_note(bytes, size, owner);
	if (d == NULL || size < 0x58 || memcmp(d, "MTLB", 4) != 0 || !lv_bootarg("lv_metal_stitchrefl", 1)) {
		return;
	}
	uint64_t fl, fls, rl = 0, rls = 0;
	memcpy(&fl, d + 0x18, 8);
	memcpy(&fls, d + 0x20, 8);
	if (fl + 4 > size || fls > size - fl - 4) {
		return;
	}
	/* the header extension follows the function list (u32 count + fls bytes); its RLST tag places the list */
	size_t to = size - 22 < fl + fls + 0x400 ? size - 22 : fl + fls + 0x400;
	for (size_t q = fl + fls; q < to; q++) {
		if (memcmp(d + q, "RLST", 4) == 0 && lv_rd16(d + q + 4) == 16) {
			memcpy(&rl, d + q + 6, 8);
			memcpy(&rls, d + q + 14, 8);
			break;
		}
	}
	if (rl == 0 || rl > size || rls > size - rl) {
		return;
	}
	uint32_t count = lv_rd32(d + fl);
	size_t p = fl + 4, end = fl + 4 + fls;
	unsigned kept = 0;
	id lock = lv_air_lock();
	for (uint32_t i = 0; i < count && p + 4 <= end; i++) {
		uint32_t esz = lv_rd32(d + p);
		if (esz < 8 || esz > end - p) {
			break;
		}
		size_t q = p + 4, e = p + esz;
		const uint8_t *name = NULL, *hash = NULL;
		size_t nlen = 0;
		int type = -1;
		uint64_t rf = UINT64_MAX;
		while (q + 6 <= e && memcmp(d + q, "ENDT", 4) != 0) {
			uint16_t len = lv_rd16(d + q + 4);
			const uint8_t *v = d + q + 6;
			if (len > e - q - 6) {
				break;
			}
			if (memcmp(d + q, "NAME", 4) == 0) {
				name = v;
				nlen = strnlen((const char *)v, len);
			} else if (memcmp(d + q, "TYPE", 4) == 0 && len >= 1) {
				type = v[0];
			} else if (memcmp(d + q, "HASH", 4) == 0 && len == 32) {
				hash = v;
			} else if (memcmp(d + q, "RFLT", 4) == 0 && len == 8) {
				memcpy(&rf, v, 8);
			}
			q += 6 + (size_t)len;
		}
		p = e;
		/* the library's function type 4: visible (MTLFunctionTypeVisible); the others reflect without a compiler */
		if (type != 4 || name == NULL || rf >= rls) {
			continue;
		}
		NSData *fb = lv_air_payload(d + rl + rf, (size_t)(rls - rf));
		NSString *ns = [[NSString alloc] initWithBytes:name length:nlen encoding:NSUTF8StringEncoding];
		if (fb == nil || ns == nil) {
			continue;
		}
		@synchronized (lock) {
			if (hash != NULL) {
				air_by_hash[[NSData dataWithBytes:hash length:32]] = fb;
			}
			air_by_name[ns] = fb;
		}
		kept++;
	}
	static int said;
	if (kept != 0 && said++ < 8) {
		fprintf(stderr, "LVMetal: library of %zu bytes: AIR reflection of %u visible functions kept\n", size, kept);
	}
}

/* what a reflection object is not asked for (yet): written down, answered with nil / 0 */
@interface LVReflObject : NSObject
@end

@implementation LVReflObject
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
	NSMethodSignature *s = [super methodSignatureForSelector:sel];
	if (s != nil) {
		return s;
	}
	static int said;
	if (said++ < 16) {
		fprintf(stderr, "LVMetal: %s -%s (not there: nil)\n", object_getClassName(self), sel_getName(sel));
	}
	return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

- (void)forwardInvocation:(NSInvocation *)inv
{
	lv_forward_zero(self, inv);
}
@end

/* MTLType / MTLStructType as CoreImage reads them */
@interface LVReflType : LVReflObject
@property (nonatomic) MTLDataType dataType;
@property (nonatomic, copy) NSString *typeName;         /* structs */
@property (nonatomic, copy) NSArray *members;           /* structs: LVReflMember */
@end

@implementation LVReflType
@end

/* MTLStructMember */
@interface LVReflMember : LVReflObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) NSUInteger offset;
@property (nonatomic, strong) LVReflType *dataTypeDescription;
@end

@implementation LVReflMember
- (MTLDataType)dataType
{
	return self.dataTypeDescription.dataType;
}

- (id)structType
{
	return self.dataType == MTLDataTypeStruct ? self.dataTypeDescription : nil;
}
@end

/* MTLArgument / MTLBinding of a visible function's parameter */
@interface LVReflArgument : LVReflObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) NSUInteger type;                  /* MTLBindingType: 0 buffer (values), 2 texture, 3 sampler */
@property (nonatomic) NSUInteger index;
@property (nonatomic, strong) LVReflType *dataTypeDescription;
@end

@implementation LVReflArgument
- (MTLDataType)dataType
{
	return self.dataTypeDescription.dataType;
}

- (MTLDataType)bufferDataType
{
	return self.dataType;
}

- (id)bufferStructType
{
	return self.dataType == MTLDataTypeStruct ? self.dataTypeDescription : nil;
}

- (NSUInteger)access { return 0; }      /* MTLBindingAccessReadOnly */
- (BOOL)isActive { return YES; }
- (BOOL)isUsed { return YES; }
- (BOOL)isArgument { return YES; }
- (NSUInteger)arrayLength { return 1; }
@end

/* a FlatBuffer and the offsets of its nodes */
struct lv_fb {
	const uint8_t *p;
	size_t n;
	size_t *node;
	uint32_t nnode;
};

/* the position of field i of the table at t (0: absent or out of the buffer) */
static size_t
lv_fb_field(const struct lv_fb *b, size_t t, unsigned i)
{
	if (t == 0 || t + 4 > b->n) {
		return 0;
	}
	int64_t vt = (int64_t)t - (int32_t)lv_rd32(b->p + t);
	if (vt < 0 || (size_t)vt + 4 > b->n) {
		return 0;
	}
	uint16_t vl = lv_rd16(b->p + vt);
	if (4 + 2 * i + 2 > vl || (size_t)vt + 4 + 2 * i + 2 > b->n) {
		return 0;
	}
	uint16_t fo = lv_rd16(b->p + vt + 4 + 2 * i);
	return fo != 0 && t + fo + 4 <= b->n ? t + fo : 0;
}

static uint32_t
lv_fb_u32(const struct lv_fb *b, size_t t, unsigned i, uint32_t def)
{
	size_t f = lv_fb_field(b, t, i);
	return f != 0 ? lv_rd32(b->p + f) : def;
}

/* the table, vector or string an offset field points to (0: none) */
static size_t
lv_fb_ref(const struct lv_fb *b, size_t t, unsigned i)
{
	size_t f = lv_fb_field(b, t, i);
	if (f == 0) {
		return 0;
	}
	size_t r = f + lv_rd32(b->p + f);
	return r > f && r + 4 <= b->n ? r : 0;
}

/* a vector's length, 0 when it does not fit (elements are 4 bytes: offsets or u32) */
static uint32_t
lv_fb_vlen(const struct lv_fb *b, size_t v)
{
	if (v == 0) {
		return 0;
	}
	uint32_t n = lv_rd32(b->p + v);
	return n <= (b->n - v - 4) / 4 ? n : 0;
}

static NSString *
lv_fb_str(const struct lv_fb *b, size_t s)
{
	if (s == 0) {
		return @"";
	}
	uint32_t n = lv_rd32(b->p + s);
	if (n > b->n - s - 4) {
		return @"";
	}
	return [[NSString alloc] initWithBytes:b->p + s + 4 length:n encoding:NSUTF8StringEncoding] ?: @"";
}

/*
 * The scalar kinds (0x10xx, low byte). Seen: 0x02 bool (a function returning bool), 0x06 ushort and 0x08 uint (thread
 * positions), 0x0d half, 0x0e float; the others follow the same order (char, uchar, short, int, long, ulong) - guessed.
 */
static const MTLDataType lv_air_scalar[16] = {
	[0x02] = MTLDataTypeBool, [0x03] = MTLDataTypeChar, [0x04] = MTLDataTypeUChar, [0x05] = MTLDataTypeShort,
	[0x06] = MTLDataTypeUShort, [0x07] = MTLDataTypeInt, [0x08] = MTLDataTypeUInt, [0x09] = MTLDataTypeLong,
	[0x0a] = MTLDataTypeULong, [0x0d] = MTLDataTypeHalf, [0x0e] = MTLDataTypeFloat,
};

static LVReflType *
lv_air_type(const struct lv_fb *b, uint32_t i, int depth)
{
	LVReflType *t = [LVReflType new];
	if (i >= b->nnode || depth > 8) {
		return t;               /* MTLDataTypeNone: CoreImage says the type is not supported */
	}
	size_t node = b->node[i], v = lv_fb_ref(b, node, 1);
	uint32_t kind = lv_fb_u32(b, node, 0, 0), code = kind & 0xff, cat = (kind >> 8) & 0xff;
	if (cat == 0x10 && code < 16 && lv_air_scalar[code] != MTLDataTypeNone) {
		t.dataType = lv_air_scalar[code];
	} else if (cat == 0x10 && code == 0x11) {
		/* vector: each scalar's 2-, 3- and 4-wide types follow it in MTLDataType */
		MTLDataType e = lv_air_type(b, lv_fb_u32(b, v, 3, ~0u), depth + 1).dataType;
		uint32_t n = lv_fb_u32(b, v, 4, 0);
		if (e != MTLDataTypeNone && n >= 2 && n <= 4) {
			t.dataType = (MTLDataType)(e + n - 1);
		}
	} else if (cat == 0x10 && code == 0x13) {
		/* matrix: columns x rows, 2..4 each (the order of the two fields taken as columns, rows) */
		MTLDataType e = lv_air_type(b, lv_fb_u32(b, v, 3, ~0u), depth + 1).dataType;
		uint32_t c = lv_fb_u32(b, v, 4, 0), r = lv_fb_u32(b, v, 5, 0);
		MTLDataType m0 = e == MTLDataTypeFloat ? MTLDataTypeFloat2x2 : e == MTLDataTypeHalf ? MTLDataTypeHalf2x2 : MTLDataTypeNone;
		if (m0 != MTLDataTypeNone && c >= 2 && c <= 4 && r >= 2 && r <= 4) {
			t.dataType = (MTLDataType)(m0 + (c - 2) * 3 + (r - 2));
		}
	} else if (cat == 0x10 && code == 0x16) {
		t.dataType = MTLDataTypePointer;
	} else if (cat == 0x10 && code == 0x1c) {
		t.dataType = MTLDataTypeStruct;
		t.typeName = lv_fb_str(b, lv_fb_ref(b, v, 3));
		size_t mv = lv_fb_ref(b, v, 4);
		uint32_t nm = lv_fb_vlen(b, mv);
		NSMutableArray *members = [NSMutableArray array];
		for (uint32_t k = 0; k < nm; k++) {
			uint32_t mi = lv_rd32(b->p + mv + 4 + 4 * k);
			size_t mval = mi < b->nnode ? lv_fb_ref(b, b->node[mi], 1) : 0;
			LVReflMember *m = [LVReflMember new];
			m.name = lv_fb_str(b, lv_fb_ref(b, mval, 3));
			m.offset = lv_fb_u32(b, mval, 0, 0);
			m.dataTypeDescription = lv_air_type(b, lv_fb_u32(b, mval, 2, ~0u), depth + 1);
			[members addObject:m];
		}
		t.members = members;
	} else if (cat == 0x20 && code == 0x04) {
		t.dataType = MTLDataTypeTexture;
	} else if (cat == 0x20 && code == 0x12) {
		t.dataType = MTLDataTypeSampler;
	}
	return t;
}

/* the arguments and return type of a visible function from its kept FlatBuffer; NO: not readable */
static BOOL
lv_air_signature(NSData *data, NSArray **args, LVReflType **ret)
{
	struct lv_fb b = { data.bytes, data.length, NULL, 0 };
	if (b.n < 8) {
		return NO;
	}
	size_t nv = lv_fb_ref(&b, lv_rd32(b.p), 1);
	uint32_t nn = lv_fb_vlen(&b, nv);
	if (nn == 0 || nn > 1024) {
		return NO;
	}
	size_t node[nn];
	size_t fn = 0;
	for (uint32_t i = 0; i < nn; i++) {
		size_t e = nv + 4 + 4 * (size_t)i, t = e + lv_rd32(b.p + e);
		node[i] = t > e && t + 4 <= b.n ? t : 0;
		if (fn == 0 && node[i] != 0 && (lv_fb_u32(&b, node[i], 0, 0) & 0xffff) == 0x0004) {
			fn = node[i];
		}
	}
	b.node = node;
	b.nnode = nn;
	size_t sig = lv_fb_ref(&b, lv_fb_ref(&b, fn, 1), 1);
	if (sig == 0) {
		return NO;
	}
	*ret = lv_fb_field(&b, sig, 0) != 0 ? lv_air_type(&b, lv_fb_u32(&b, sig, 0, ~0u), 0) : [LVReflType new];
	size_t av = lv_fb_ref(&b, sig, 1);
	uint32_t na = lv_fb_vlen(&b, av);
	NSMutableArray *out = [NSMutableArray array];
	for (uint32_t k = 0; k < na; k++) {
		uint32_t ai = lv_rd32(b.p + av + 4 + 4 * k);
		size_t aval = ai < nn ? lv_fb_ref(&b, node[ai], 1) : 0;
		LVReflArgument *a = [LVReflArgument new];
		a.name = lv_fb_str(&b, lv_fb_ref(&b, aval, 1));
		a.index = k;
		a.dataTypeDescription = lv_air_type(&b, lv_fb_u32(&b, aval, 0, ~0u), 0);
		a.type = a.dataType == MTLDataTypeTexture ? 2 : a.dataType == MTLDataTypeSampler ? 3 : 0;
		[out addObject:a];
	}
	*args = out;
	return YES;
}

static char kStitchDone;

static void
lv_stitch_reflect(id f)
{
	NSString *name = [f name];
	SEL hs = sel_registerName("bitCodeHash");
	/* -[_MTLFunctionInternal bitCodeHash]: a pointer to the 32-byte hash in the function's data (the HASH tag) */
	const uint8_t *h = [f respondsToSelector:hs] ? ((const uint8_t *(*)(id, SEL))objc_msgSend)(f, hs) : NULL;
	NSData *fb = nil;
	@synchronized (lv_air_lock()) {
		if (h != NULL) {
			fb = air_by_hash[[NSData dataWithBytes:h length:32]];
		}
		if (fb == nil && name != nil) {
			fb = air_by_name[name];
		}
	}
	NSArray *args = nil;
	LVReflType *ret = nil;
	static int said;
	if (fb == nil || !lv_air_signature(fb, &args, &ret)) {
		if (said++ < 16) {
			fprintf(stderr, "LVMetal: visible function %s: no AIR reflection\n", name.UTF8String);
		}
		return;
	}
	SEL sa = sel_registerName("setArguments:"), sr = sel_registerName("setReturnType:");
	if ([f respondsToSelector:sa]) {
		((void (*)(id, SEL, id))objc_msgSend)(f, sa, args);
	}
	if ([f respondsToSelector:sr]) {
		((void (*)(id, SEL, id))objc_msgSend)(f, sr, ret);
	}
	if (said++ < 16) {
		char line[300];
		int len = 0;
		for (LVReflArgument *a in args) {
			if (len < (int)sizeof(line) - 40) {
				len += snprintf(line + len, sizeof(line) - (size_t)len, " %.24s:%lu", a.name.UTF8String, (unsigned long)a.dataType);
			}
		}
		fprintf(stderr, "LVMetal: visible function %s -> %lu,%s\n", name.UTF8String, (unsigned long)ret.dataType, len ? line : " no arguments");
	}
}

void
lv_stitch_hooks(void)
{
	static int done;
	if (done++ || !lv_bootarg("lv_metal_stitchrefl", 1)) {
		return;
	}
	Class c = objc_getClass("_MTLFunctionInternal");
	SEL s = sel_registerName("initializeStitchableFunctionMetadata");
	Method m = c != Nil ? class_getInstanceMethod(c, s) : NULL;
	if (m == NULL) {
		fprintf(stderr, "LVMetal: no -[_MTLFunctionInternal initializeStitchableFunctionMetadata]: visible functions unreflected\n");
		return;
	}
	IMP o = method_getImplementation(m);
	/* the flag -arguments / -returnType test before they call this (set: never again) */
	Ivar flag = class_getInstanceVariable(c, "_stitchableFunctionMetadataInitialized");
	method_setImplementation(m, imp_implementationWithBlock(^void(id me) {
		id dev = [me respondsToSelector:@selector(device)] ? [me device] : nil;
		SEL cs = sel_registerName("compiler");
		/* (asked of the class: LVMetalDevice's -respondsToSelector: writes a line each time) */
		id compiler = dev != nil && class_getInstanceMethod(object_getClass(dev), cs) != NULL ?
		    ((id (*)(id, SEL))objc_msgSend)(dev, cs) : nil;
		if (compiler != nil) {
			((void (*)(id, SEL))o)(me, s);
			return;
		}
		@synchronized (me) {
			/* once: a second -setArguments: would free the array (and arguments) a caller still holds */
			if (objc_getAssociatedObject(me, &kStitchDone) == nil) {
				objc_setAssociatedObject(me, &kStitchDone, @YES, OBJC_ASSOCIATION_RETAIN);
				lv_stitch_reflect(me);
				if (flag != NULL) {
					*((uint8_t *)(__bridge void *)me + ivar_getOffset(flag)) = 1;
				}
			}
		}
	}));
	fprintf(stderr, "LVMetal: visible function reflection hook %s\n", flag != NULL ? "on" : "on (no flag ivar)");
}

void
lv_forward_zero(id obj, NSInvocation *inv)
{
	NSMethodSignature *sig = inv.methodSignature;
	NSUInteger len = sig.methodReturnLength;
	/* once per class and selector (a fixed count of lines was used up by one selector asked 60 times) */
	static NSMutableSet *said;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		said = [NSMutableSet set];
	});
	NSString *key = [NSString stringWithFormat:@"%s %s", object_getClassName(obj), sel_getName(inv.selector)];
	BOOL first;
	@synchronized (said) {
		first = ![said containsObject:key] && said.count < 256;
		if (first) {
			[said addObject:key];
		}
	}
	if (first) {
		fprintf(stderr, "LVMetal: %s -%s forwarded: %s return of %lu bytes zeroed\n", object_getClassName(obj),
		    sel_getName(inv.selector), sig.methodReturnType, (unsigned long)len);
	}
	if (len == 0 || sig.methodReturnType[0] == 'v') {
		return;
	}
	uint8_t zero[256] = { 0 };
	if (len <= sizeof(zero)) {
		[inv setReturnValue:zero];
	}
}
