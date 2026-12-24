/*
 * lavender: METAL-PLAN stage 1 - the Metal driver bundle (/System/Library/Extensions/LVMetal.bundle).
 *
 * The kernel names it on the IOAcceleratorES service (xnu 1226: boot-args lv_metal_plugin=LVMetal,
 * lv_metal_class=LVMetalDevice). Metal then loads this bundle and makes an LVMetalDevice. A device is given only
 * to the processes in boot-arg lv_metal_procs (comma list). tulip: * is the default, every process (it was
 * AegirPoster,SpringBoard,mediaserverd,nebulad: Maps, the widgets, Photos and WebGL had none; then all but backboardd, until
 * the UI was not slower with Metal than with OpenGL ES). lv_metal_procs=*,-backboardd puts the UI back on OpenGL ES. A
 * process that gets none sees a nil init and stays on its GL path.
 *
 * Stage 1a (this file): find out what Metal and its users ask of a device. Every message the class does not
 * implement is written to stderr ("LVMetal: -selector") and answered with nil/0, so a process walks on
 * instead of dying at the first unknown selector. Boot-arg sweetstderr=PROCESS shows those lines.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import "LVMetalObjects.h"
#import "LVMetalGPU.h"
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <execinfo.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/lock.h>

static char lv_procs[256];

static BOOL
lv_metal_allowed(void)
{
	static int known = -1;
	if (known >= 0) {
		return known;
	}
	char args[1024] = "";
	size_t len = sizeof(args) - 1;
	strlcpy(lv_procs, "*", sizeof(lv_procs));
	if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0) {
		args[len] = 0;
		const char *p = strstr(args, "lv_metal_procs=");
		if (p != NULL) {
			p += strlen("lv_metal_procs=");
			size_t n = strcspn(p, " ");
			if (n >= sizeof(lv_procs)) {
				n = sizeof(lv_procs) - 1;
			}
			memcpy(lv_procs, p, n);
			lv_procs[n] = 0;
		}
	}
	const char *me = getprogname();
	known = 0;
	char list[256];
	strlcpy(list, lv_procs, sizeof(list));
	for (char *save = NULL, *t = strtok_r(list, ",", &save); t != NULL; t = strtok_r(NULL, ",", &save)) {
		/* (-NAME: not this one, whatever else the list says; lv_metal_procs=*,-backboardd draws the UI with OpenGL ES) */
		if (t[0] == '-' && strcmp(t + 1, me) == 0) {
			known = 0;
			break;
		}
		/* (~text: every process whose name has it, e.g. ~Poster: the posters and PosterBoard; boot-args stop at 608) */
		if (strcmp(t, me) == 0 || strcmp(t, "*") == 0 || (t[0] == '~' && t[1] != 0 && strstr(me, t + 1) != NULL)) {
			known = 1;
		}
	}
	fprintf(stderr, "LVMetal: %s %s a device (lv_metal_procs=%s)\n", me, known ? "gets" : "does not get", lv_procs);
	return known;
}

@interface LVMetalDeviceImpl : NSObject <MTLDevice>
@end

/*
 * Boot-arg lv_metal_calog=1: who makes the textures on IOSurfaces and how a frame is handed to CoreAnimation
 * (CAMetalLayer -nextDrawable, CAMetalDrawable -present...: Pride's frame is right in its surface and not shown).
 */
static int
lv_ca_log(void)
{
	static int on = -1;
	if (on < 0) {
		on = lv_bootarg("lv_metal_calog", 0);
	}
	return on;
}

static void
lv_callers(const char *what)
{
	static int said;
	if (!lv_ca_log() || said++ >= 12) {
		return;
	}
	void *bt[12];
	int n = backtrace(bt, 12);
	char line[900];
	int len = 0;
	for (int i = 2; i < n && len < (int)sizeof(line) - 80; i++) {
		Dl_info di;
		if (dladdr(bt[i], &di) != 0 && di.dli_sname != NULL) {
			len += snprintf(line + len, sizeof(line) - (size_t)len, " < %.60s", di.dli_sname);
		} else {
			len += snprintf(line + len, sizeof(line) - (size_t)len, " < %p", bt[i]);
		}
	}
	fprintf(stderr, "LVMetal: %s:%s\n", what, line);
}

static void
lv_ca_log_one(const char *cls, SEL sel, int kind)
{
	Class c = objc_getClass(cls);
	Method m = c != Nil ? class_getInstanceMethod(c, sel) : NULL;
	if (m == NULL) {
		fprintf(stderr, "LVMetal: calog: no -[%s %s]\n", cls, sel_getName(sel));
		return;
	}
	IMP orig = method_getImplementation(m);
	const char *name = sel_getName(sel);
	if (kind == 0) {            /* id f(void) */
		method_setImplementation(m, imp_implementationWithBlock(^id(id me) {
			id r = ((id (*)(id, SEL))orig)(me, sel);
			static int said;
			if (said++ < 12) {
				fprintf(stderr, "LVMetal: calog: -[%s %s] on %p -> %p (%s)\n", cls, name, (__bridge void *)me, (__bridge void *)r,
				    r != nil ? object_getClassName(r) : "nil");
				lv_callers(name);
			}
			return r;
		}));
	} else if (kind == 1) {     /* void f(void) */
		method_setImplementation(m, imp_implementationWithBlock(^void(id me) {
			static int said;
			if (said++ < 12) {
				/* the drawable's surface, and a second later whether the render server holds it */
				id tex = [me respondsToSelector:@selector(texture)] ? [me performSelector:@selector(texture)] : nil;
				IOSurfaceRef sf = [tex respondsToSelector:@selector(iosurface)] ? [(LVTexture *)tex iosurface] : NULL;
				id layer = [me respondsToSelector:@selector(layer)] ? [me performSelector:@selector(layer)] : nil;
				if (layer != nil) {
					CALayer *l = layer;
					fprintf(stderr, "LVMetal: calog: layer %p %s, superlayer %p, hidden %d, opacity %.2f, bounds %.0fx%.0f, "
					    "contents %p, presentsWithTransaction %d, framebufferOnly %d, pixelFormat %lu\n",
					    (__bridge void *)l, object_getClassName(l), (__bridge void *)l.superlayer, l.hidden, l.opacity,
					    l.bounds.size.width, l.bounds.size.height, (__bridge void *)l.contents,
					    (int)[[l valueForKey:@"presentsWithTransaction"] boolValue], (int)[[l valueForKey:@"framebufferOnly"] boolValue],
					    (unsigned long)[[l valueForKey:@"pixelFormat"] unsignedLongValue]);
				}
				fprintf(stderr, "LVMetal: calog: -[%s %s] on %p, IOSurface %u\n", cls, name, (__bridge void *)me,
				    sf != NULL ? IOSurfaceGetID(sf) : 0);
				lv_callers(name);
				if (sf != NULL) {
					dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
						IOSurfaceRef s2 = [(LVTexture *)tex iosurface];
						fprintf(stderr, "LVMetal: calog: IOSurface %u a second after the present: use count %d, in use %d, seed %u\n",
						    IOSurfaceGetID(s2), (int)IOSurfaceGetUseCount(s2), (int)IOSurfaceIsInUse(s2), IOSurfaceGetSeed(s2));
					});
				}
			}
			((void (*)(id, SEL))orig)(me, sel);
		}));
	} else if (kind == 3) {     /* void f(id) */
		method_setImplementation(m, imp_implementationWithBlock(^void(id me, id a) {
			fprintf(stderr, "LVMetal: calog: -[%s %s] %p (%s) on %p\n", cls, name, (__bridge void *)a,
			    a != nil ? object_getClassName(a) : "nil", (__bridge void *)me);
			((void (*)(id, SEL, id))orig)(me, sel, a);
		}));
	} else {                    /* void f(double) */
		method_setImplementation(m, imp_implementationWithBlock(^void(id me, double t) {
			static int said;
			if (said++ < 12) {
				fprintf(stderr, "LVMetal: calog: -[%s %s] %f on %p\n", cls, name, t, (__bridge void *)me);
				lv_callers(name);
			}
			((void (*)(id, SEL, double))orig)(me, sel, t);
		}));
	}
}

static void
lv_ca_log_install(void)
{
	static int done;
	if (!lv_ca_log() || done) {
		return;
	}
	done = 1;
	lv_ca_log_one("CAMetalLayer", sel_registerName("nextDrawable"), 0);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("present"), 1);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("presentAtTime:"), 2);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("presentAfterMinimumDuration:"), 2);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("texture"), 0);
	lv_ca_log_one("CALayer", sel_registerName("setContentsChanged"), 1);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("didPresentAtTime:"), 2);
	lv_ca_log_one("CAMetalDrawable", sel_registerName("sharedEvent"), 0);
	lv_ca_log_one("CAMetalLayer", sel_registerName("setDevice:"), 3);
}

/*
 * Boot-arg lv_pbdiag=1 (diagnostic, PosterBoard): why the gallery's snapshotters end before they start (black poster
 * previews; PosterBoard logs "Snapshotter did not start" but not the error): -[PBFPosterSnapshotter _finishWithError:].
 */
/*
 * Boot-arg lv_camdiag=1 (diagnostic, mediaserverd): CMCapture's graph build fails without a word (FigSignalErrorAt only
 * counts in a release build), so the steps' results are printed: the first nil / nonzero names the failing step. Only
 * methods whose arguments are all integers or pointers (passed on untouched in x2..x7). Tried again at every device
 * init, as CMCapture's classes may come later than LVMetal.
 */
/*
 * (DIAG, lv_camdiag) FigSignalErrorAt in the VideoProcessors bundles: every error they signal is printed with the
 * caller's offset in its image, which names the failing check (the bundle's __got entry is pointed at a logger).
 */
static int32_t (*lv_fse_orig)(int32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t);

static int32_t
lv_fse_log(int32_t err, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f, uintptr_t g)
{
	uintptr_t lr = (uintptr_t)__builtin_return_address(0);
	Dl_info di;
	static int said;
	if (said++ < 200) {
		if (dladdr((void *)lr, &di) && di.dli_fname != NULL) {
			const char *n = strrchr(di.dli_fname, '/');
			fprintf(stderr, "LVMetal: camdiag: FigSignalErrorAt %d from %s+0x%lx\n", (int)err, n != NULL ? n + 1 : di.dli_fname,
			    (unsigned long)(lr - (uintptr_t)di.dli_fbase));
		} else {
			fprintf(stderr, "LVMetal: camdiag: FigSignalErrorAt %d from %p\n", (int)err, (void *)lr);
		}
	}
	return lv_fse_orig != NULL ? lv_fse_orig(err, a, b, c, d, e, f, g) : err;
}

static void
lv_fse_image(const struct mach_header *mh, intptr_t slide)
{
	Dl_info di;
	if (!dladdr(mh, &di) || di.dli_fname == NULL || strstr(di.dli_fname, "/VideoProcessors/") == NULL) {
		return;
	}
	const struct mach_header_64 *h = (const struct mach_header_64 *)mh;
	const struct load_command *lc = (const struct load_command *)(h + 1);
	const struct symtab_command *st = NULL;
	const struct dysymtab_command *dy = NULL;
	const struct segment_command_64 *linkedit = NULL;
	for (uint32_t i = 0; i < h->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
		if (lc->cmd == LC_SYMTAB) {
			st = (const struct symtab_command *)lc;
		} else if (lc->cmd == LC_DYSYMTAB) {
			dy = (const struct dysymtab_command *)lc;
		} else if (lc->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)lc)->segname, "__LINKEDIT") == 0) {
			linkedit = (const struct segment_command_64 *)lc;
		}
	}
	if (st == NULL || dy == NULL || linkedit == NULL) {
		return;
	}
	uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
	const struct nlist_64 *syms = (const struct nlist_64 *)(base + st->symoff);
	const char *strs = (const char *)(base + st->stroff);
	const uint32_t *ind = (const uint32_t *)(base + dy->indirectsymoff);
	int hooked = 0;
	lc = (const struct load_command *)(h + 1);
	for (uint32_t i = 0; i < h->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
		if (lc->cmd != LC_SEGMENT_64) {
			continue;
		}
		const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
		const struct section_64 *sc = (const struct section_64 *)(sg + 1);
		for (uint32_t k = 0; k < sg->nsects; k++, sc++) {
			uint32_t type = sc->flags & SECTION_TYPE;
			if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) {
				continue;
			}
			void **slots = (void **)((uintptr_t)slide + sc->addr);
			for (uint64_t j = 0; j < sc->size / sizeof(void *); j++) {
				uint32_t si = ind[sc->reserved1 + j];
				if (si & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
					continue;
				}
				if (strcmp(strs + syms[si].n_un.n_strx, "_FigSignalErrorAt") != 0) {
					continue;
				}
				if (lv_fse_orig == NULL && slots[j] != (void *)lv_fse_log) {
					lv_fse_orig = (int32_t (*)(int32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))slots[j];
				}
				vm_address_t pg = (vm_address_t)&slots[j] & ~(vm_address_t)(vm_page_size - 1);
				vm_protect(mach_task_self(), pg, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
				slots[j] = (void *)lv_fse_log;
				hooked++;
			}
		}
	}
	fprintf(stderr, "LVMetal: camdiag: FigSignalErrorAt in %s: %d slots\n", di.dli_fname, hooked);
}

/*
 * (DIAG, lv_camdiag) every BW* node's -renderSampleBuffer:forInput: after the shutter (StillImageCaptureNow): node,
 * input, PTS and whether the buffer carries an image, the first 300 per node: where the Live Photo frames go.
 */
static volatile int lv_flow_on;
/*
 * (DIAG, lv_camdiag=2) from the start, once a second: how many sample buffers each BW* node took (in) and sent on
 * (out) - the node where the preview stops is the first with 0.
 */
static int lv_flow_sum;
static struct { const char *n; unsigned in, out; } lv_ft[96];
static os_unfair_lock lv_ft_lock = OS_UNFAIR_LOCK_INIT;
static void
lv_flow_tally(const char *n, int out)
{
	static uint64_t t0;
	static mach_timebase_info_data_t tb;
	char line[3072];
	line[0] = 0;
	os_unfair_lock_lock(&lv_ft_lock);
	unsigned i;
	for (i = 0; i < 96 && lv_ft[i].n != NULL && strcmp(lv_ft[i].n, n) != 0; i++) {
	}
	if (i < 96) {
		lv_ft[i].n = n;
		if (out) {
			lv_ft[i].out++;
		} else {
			lv_ft[i].in++;
		}
	}
	if (tb.denom == 0) {
		mach_timebase_info(&tb);
	}
	uint64_t now = mach_absolute_time();
	if (t0 == 0) {
		t0 = now;
	} else if ((now - t0) * tb.numer / tb.denom >= 1000000000ull) {
		size_t at = (size_t)snprintf(line, sizeof(line), "LVMetal: flow 1s:");
		for (unsigned k = 0; k < 96 && lv_ft[k].n != NULL; k++) {
			if (at < sizeof(line) - 80 && (lv_ft[k].in != 0 || lv_ft[k].out != 0)) {
				at += (size_t)snprintf(line + at, sizeof(line) - at, " %s %u/%u", lv_ft[k].n + 2, lv_ft[k].in, lv_ft[k].out);
			}
			lv_ft[k].in = lv_ft[k].out = 0;
		}
		t0 = now;
	}
	os_unfair_lock_unlock(&lv_ft_lock);
	if (line[0] != 0) {
		fprintf(stderr, "%s\n", line);
	}
}
/* (DIAG) the motion attachments processor's output callback: the status each frame leaves it with */
static void (*lv_ma_orig)(void *, int, void *);
static void
lv_ma_cb(void *refcon, int status, void *sb)
{
	static unsigned n;
	if (n++ < 60) {
		fprintf(stderr, "LVMetal: flow   motion processor -> status %d, buffer %d\n", status, sb != NULL);
	}
	lv_ma_orig(refcon, status, sb);
}
typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } lv_cmtime;

static void
lv_flow_install(void)
{
	static int done;
	if (done || objc_getClass("BWFileCoordinatorNode") == Nil) {
		return;
	}
	done = 1;
	lv_flow_sum = lv_bootarg("lv_camdiag", 0) >= 2;
	lv_cmtime (*pts)(void *) = (lv_cmtime (*)(void *))dlsym(RTLD_DEFAULT, "CMSampleBufferGetPresentationTimeStamp");
	void *(*img)(void *) = (void *(*)(void *))dlsym(RTLD_DEFAULT, "CMSampleBufferGetImageBuffer");
	const void *(*att)(void *, CFStringRef, void *) = (const void *(*)(void *, CFStringRef, void *))dlsym(RTLD_DEFAULT, "CMGetAttachment");
	void *(*storage)(void *) = (void *(*)(void *))dlsym(RTLD_DEFAULT, "CMBaseObjectGetDerivedStorage");
	/* (DIAG) what each node sends on: -[BWNodeOutput emitSampleBuffer:], by the owning node's class */
	Class oc = objc_getClass("BWNodeOutput");
	SEL es = sel_registerName("emitSampleBuffer:");
	Method em = oc != Nil ? class_getInstanceMethod(oc, es) : NULL;
	if (em != NULL) {
		IMP eo = method_getImplementation(em);
		method_setImplementation(em, imp_implementationWithBlock(^(id me, void *sb) {
			static unsigned said;
			if (lv_flow_sum) {
				id nd = [me respondsToSelector:sel_registerName("node")]
				    ? ((id (*)(id, SEL))objc_msgSend)(me, sel_registerName("node")) : nil;
				lv_flow_tally(nd != nil ? object_getClassName(nd) : "??", 1);
			}
			if (lv_flow_on && said < 1500) {
				id node = [me respondsToSelector:sel_registerName("node")]
				    ? ((id (*)(id, SEL))objc_msgSend)(me, sel_registerName("node")) : nil;
				const char *nn = node != nil ? object_getClassName(node) : "?";
				if (strstr(nn, "Motion") != NULL || strstr(nn, "VIS") != NULL || strstr(nn, "Iris") != NULL ||
				    strstr(nn, "Compressor") != NULL || strstr(nn, "Decompressor") != NULL || strstr(nn, "FileCoordinator") != NULL) {
					said++;
					fprintf(stderr, "LVMetal: flow %s out img %d\n", nn, sb != NULL && img != NULL && img(sb) != NULL);
				}
			}
			((void (*)(id, SEL, void *))eo)(me, es, sb);
		}));
	}
	SEL rs = sel_registerName("renderSampleBuffer:forInput:");
	unsigned nc = 0, hooked = 0;
	Class *cl = objc_copyClassList(&nc);
	for (unsigned i = 0; i < nc; i++) {
		const char *cn = class_getName(cl[i]);
		if (strncmp(cn, "BW", 2) != 0) {
			continue;
		}
		unsigned nm = 0;
		Method *ms = class_copyMethodList(cl[i], &nm);
		for (unsigned k = 0; k < nm; k++) {
			if (method_getName(ms[k]) != rs) {
				continue;
			}
			IMP orig = method_getImplementation(ms[k]);
			unsigned *cnt = calloc(1, sizeof(unsigned));
			method_setImplementation(ms[k], imp_implementationWithBlock(^(id me, void *sb, id input) {
				if (lv_flow_sum) {
					lv_flow_tally(cn, 0);
				}
				if (lv_flow_on && *cnt < 300) {
					(*cnt)++;
					lv_cmtime t = sb != NULL && pts != NULL ? pts(sb) : (lv_cmtime){ 0, 1, 0, 0 };
					unsigned long idx = input != nil && [input respondsToSelector:sel_registerName("index")]
					    ? ((unsigned long (*)(id, SEL))objc_msgSend)(input, sel_registerName("index")) : 99;
					fprintf(stderr, "LVMetal: flow %s in %lu pts %.4f img %d\n", cn, idx,
					    t.timescale != 0 ? (double)t.value / t.timescale : -1.0, sb != NULL && img != NULL && img(sb) != NULL);
					if (strcmp(cn, "BWMotionAttachmentsNode") == 0 && lv_ma_orig == NULL && storage != NULL) {
						unsigned ni = 0;
						Ivar *iv = class_copyIvarList(object_getClass(me), &ni);
						for (unsigned q = 0; q < ni; q++) {
							const char *in = ivar_getName(iv[q]);
							if (in == NULL || strstr(in, "rocessor") == NULL) {
								continue;
							}
							void *proc = *(void **)((uint8_t *)(__bridge void *)me + ivar_getOffset(iv[q]));
							void **st = proc != NULL ? (void **)storage(proc) : NULL;
							fprintf(stderr, "LVMetal: flow   motion processor ivar %s %p storage %p callback %p\n", in, proc,
							    (void *)st, st != NULL ? st[1] : NULL);
							if (st != NULL && st[1] != NULL) {
								lv_ma_orig = (void (*)(void *, int, void *))st[1];
								st[1] = (void *)lv_ma_cb;
								break;
							}
						}
						free(iv);
					}
					if (strcmp(cn, "BWMotionAttachmentsNode") == 0 && sb != NULL && att != NULL && *cnt <= 12) {
						/* (DIAG) the ISP motion samples the frame carries: count and their host times */
						NSDictionary *md = (__bridge NSDictionary *)att(sb, CFSTR("MetadataDictionary"), NULL);
						NSData *mo = [md isKindOfClass:[NSDictionary class]] ? md[@"ISPMotionData"] : nil;
						const uint8_t *b = [mo isKindOfClass:[NSData class]] ? mo.bytes : NULL;
						uint32_t n = b != NULL && mo.length >= 8 ? *(const uint32_t *)(b + 4) : 0;
						mach_timebase_info_data_t tb;
						mach_timebase_info(&tb);
						double t0 = n != 0 && mo.length >= 8 + 0x28 * (NSUInteger)n
						    ? (double)*(const uint64_t *)(b + 8) * tb.numer / tb.denom / 1e9 : -1.0;
						double t1 = t0 >= 0 ? (double)*(const uint64_t *)(b + 8 + 0x28 * (n - 1)) * tb.numer / tb.denom / 1e9 : -1.0;
						fprintf(stderr, "LVMetal: flow   metadata %lu keys, ISPMotionData %lu bytes, %u samples %.4f..%.4f, now %.4f\n",
						    (unsigned long)([md isKindOfClass:[NSDictionary class]] ? md.count : 0), (unsigned long)mo.length, n, t0, t1,
						    (double)mach_absolute_time() * tb.numer / tb.denom / 1e9);
						if (*cnt == 2 && [md isKindOfClass:[NSDictionary class]]) {
							fprintf(stderr, "LVMetal: flow   keys %s\n",
							    [[[md allKeys] componentsJoinedByString:@" "] UTF8String]);
						}
					}
				}
				((void (*)(id, SEL, void *, id))orig)(me, rs, sb, input);
			}));
			hooked++;
		}
		free(ms);
	}
	free(cl);
	fprintf(stderr, "LVMetal: camdiag: flow hooks on %u nodes\n", hooked);
}

/*
 * The turn of Portrait's depth map. H10ISP delivers the live map upright (240x320) on the ISP platform we answer (0xa1: a
 * telephoto, no infrared camera), but AppleCVAPhoto takes its settings by the model, and iPhone X's expect it lying
 * (320x240, no turn): the pipeline was refused ("must have the same aspect ratio") and Portrait had no blur. The
 * settings of the platform's own model turn the map by 3 quarters counterclockwise; the same here when the map's sides
 * are the other way round. Boot-arg lv_depth_turn=0: as iOS has it.
 */
static void
lv_depth_turn_install(void)
{
	static int done;
	Class c = objc_getClass("CVAVideoPipelineLibrary");
	if (done || c == Nil) {
		return;
	}
	done = 1;
	SEL s = sel_registerName("portraitVideoPipelineWithProperties:error:");
	Method m = class_getClassMethod(c, s);
	if (m == NULL || !lv_bootarg("lv_depth_turn", 1)) {
		return;
	}
	IMP o = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^id(id me, id p, NSError **err) {
		unsigned long (*get)(id, SEL) = (unsigned long (*)(id, SEL))objc_msgSend;
		const unsigned long iw = get(p, sel_registerName("inputDisparityPixelBufferWidth"));
		const unsigned long ih = get(p, sel_registerName("inputDisparityPixelBufferHeight"));
		const unsigned long ow = get(p, sel_registerName("outputDisparityPixelBufferWidth"));
		const unsigned long oh = get(p, sel_registerName("outputDisparityPixelBufferHeight"));
		if (iw != 0 && iw != ih && iw * ow == ih * oh && get(p, sel_registerName("inputToOutputDisparityPixelBufferRotation")) == 0) {
			((void (*)(id, SEL, unsigned long))objc_msgSend)(p, sel_registerName("setInputToOutputDisparityPixelBufferRotation:"), 3);
			fprintf(stderr, "LVMetal: the depth map %lux%lu is turned to %lux%lu\n", iw, ih, ow, oh);
		}
		return ((id (*)(id, SEL, id, NSError **))o)(me, s, p, err);
	}));
}

/*
 * The sideband time sync of the motion coprocessor. On an iPhone the AOP feeds its gyro samples straight to the ISP
 * and CoreMotion only tells the camera how the AOP clock runs against the host clock
 * (-[CMMotionManager setSidebandTimeSyncHandler:], asked by H10ISP's motion manager when the camera powers on);
 * CoreMotion gets that from locationd, which never answers here, so the camera's power-on thread stayed in that
 * call for ever. Here the kernel's ISP puts the sensor hub's samples into the frame metadata itself, stamped with
 * host time: the two clocks are one. So the handler gets (host ticks, the same instant in microseconds) at once and
 * then every lv_sideband_ms (default 1000); nil stops it. Boot-arg lv_sideband=0: CoreMotion's own method.
 */
static void
lv_sideband_install(void)
{
	static int done;
	Class c = objc_getClass("CMMotionManager");
	if (done || c == Nil) {
		return;
	}
	done = 1;
	SEL s = sel_registerName("setSidebandTimeSyncHandler:");
	Method m = class_getInstanceMethod(c, s);
	if (m == NULL || !lv_bootarg("lv_sideband", 1)) {
		return;
	}
	static dispatch_queue_t q;
	static dispatch_source_t timer;
	static void (^handler)(uint64_t, uint64_t);
	static mach_timebase_info_data_t tb;
	uint64_t ms = (uint64_t)lv_bootarg("lv_sideband_ms", 1000);
	q = dispatch_queue_create("lv.sideband", DISPATCH_QUEUE_SERIAL);
	mach_timebase_info(&tb);
	method_setImplementation(m, imp_implementationWithBlock(^(id me, void (^h)(uint64_t, uint64_t)) {
		void (^copy)(uint64_t, uint64_t) = [h copy];
		fprintf(stderr, "LVMetal: sideband time sync handler %s in %s\n", h != nil ? "set" : "cleared", getprogname());
		dispatch_async(q, ^{
			handler = copy;
			if (timer != NULL) {
				dispatch_source_cancel(timer);
				timer = NULL;
			}
			if (copy == nil) {
				return;
			}
			timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
			dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (ms != 0 ? ms : 1000) * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
			dispatch_source_set_event_handler(timer, ^{
				uint64_t t = mach_absolute_time();
				if (handler != nil) {
					handler(t, (uint64_t)((__uint128_t)t * tb.numer / tb.denom / 1000));
				}
			});
			dispatch_resume(timer);
		});
	}));
	fprintf(stderr, "LVMetal: sideband time sync from the host clock in %s\n", getprogname());
}

static void
lv_camdiag_install(void)
{
	lv_sideband_install();
	lv_depth_turn_install();
	static int on = -1;
	if (on < 0) {
		on = lv_bootarg("lv_camdiag", 0);
	}
	if (!on) {
		return;
	}
	static const struct { const char *cls, *sel; char kind; } t[] = {
		{ "FigCaptureCameraSourcePipeline", "initWithConfiguration:captureDevice:graph:name:renderDelegate:error:", '@' },
		{ "FigCaptureCameraSourcePipeline", "_buildMultiStreamCameraSourcePipeline:graph:renderDelegate:", 'i' },
		{ "BWMultiStreamCameraSourceNode", "initWithCaptureDevice:captureStream:", '@' },
		{ "BWMultiStreamCameraSourceNode", "_updateFormatIndex", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_updateOutputConfigurations", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_outputConfigurationsForAllOutputs", '@' },
		{ "BWMultiStreamCameraSourceNode", "_updateOutputRequirements", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_updateOutputIDMappingsForStreamingOutputs", 'i' },
		{ "BWFigVideoCaptureStream", "setActiveFormatIndex:", 'i' },
		{ "BWFigCaptureStream", "_setProperty:value:requireSupported:", 'p' },
		{ "BWFigCaptureStream", "setProperty:value:", 'p' },
		{ "BWFigCaptureStream", "getProperty:error:", 'g' },
		{ "FigCaptureCameraSourcePipeline", "allocateSharedBufferPools", 'i' },
		{ "BWMultiStreamCameraSourceNode", "allocateOrReuseBufferPoolsFromSourceNode:", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_bringStreamUpToDate", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_updateDepthConfiguration", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_updateMetadataConfigurations", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_verifyColorSpacePropertiesForAllOutputs", 'i' },
		{ "BWMultiStreamCameraSourceNode", "_verifyColorSpacePropertiesForOutputID:matchVideoOutputsColorInfo:", 'i' },
		{ "BWGraph", "commitConfigurationWithID:error:", 'b' },
		{ "BWGraph", "start:", 'b' },
		{ "FigCapturePreviewSinkPipeline", NULL, '@' },
		{ "FigCaptureStillImageUnifiedBracketingSinkPipeline", NULL, '@' },
		{ "FigCaptureVideoDataSinkPipeline", NULL, '@' },
		{ "FigCaptureMovieFileSinkPipeline", NULL, '@' },
		{ "FigCaptureMetadataSinkPipeline", NULL, '@' },
		{ "BWVISProcessorController", "prepareToProcess", 'i' },
		{ "FigCaptureCameraParameters", "videoStabilizationProcessorVersion", 'i' },
		{ "NSBundle", "loadAndReturnError:", 'b' },
		{ "FigCaptureCameraSourcePipeline", "motionAttachmentsSource", 'i' },
		{ "BWMultiStreamCameraSourceNodeConfiguration", "motionAttachmentsSource", 'i' },
		{ "BWFigVideoCaptureStream", "setMotionDataDeliveryEnabled:", 'i' },
		{ "BWFigCaptureStream", "supportedProperties", 'k' },
		{ "FigCoreMotionDelegate", "didUpdateFusedMotionWithDeviceMotion:time:ifsync:", 'i' },
		{ "CMMotionManager", "isDeviceMotionAvailable", 'i' },
		{ "CMMotionManager", "isGyroAvailable", 'i' },
		{ "CMMotionManager", "stopDeviceMotionUpdates", 'i' },
		{ "CMMotionManager", "startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:", 'i' },
		{ "FigCoreMotionDelegate", NULL, '@' },
		{ "BWVISNode", "renderSampleBuffer:forInput:", 'i' },
		{ "VISProcessorV2", "enqueueBufferForProcessing:", 'i' },
		{ "VISProcessorV2", "didCompleteProcessingOfBuffer:withStatus:", 'i' },
		{ "VISProcessorV2", "finishProcessing", 'i' },
		{ "BWVideoCompressorNode", "renderSampleBuffer:forInput:", 'i' },
		{ "BWIrisStagingNode", "renderSampleBuffer:forInput:", 'i' },
	};
	/* (DIAG) +[NSBundle bundleWithPath:] for the processor bundles: the path CMCapture builds and the answer */
	static int nsb;
	if (!nsb++) {
		_dyld_register_func_for_add_image(lv_fse_image);
		Method m = class_getClassMethod(objc_getClass("NSBundle"), sel_registerName("bundleWithPath:"));
		if (m != NULL) {
			IMP o = method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^id(id me, NSString *path) {
				id r = ((id (*)(id, SEL, NSString *))o)(me, sel_registerName("bundleWithPath:"), path);
				if ([path containsString:@"VideoProcessors"]) {
					fprintf(stderr, "LVMetal: camdiag: +[NSBundle bundleWithPath:%s] -> %p\n", path.UTF8String, (__bridge void *)r);
				}
				return r;
			}));
		}
	}
	lv_flow_install();
	/* (DIAG) CoreMotion's fused device motion for the capture graph: asked for? delivered? */
	static int cmm;
	if (!cmm && objc_getClass("CMMotionManager") != Nil && objc_getClass("FigCoreMotionDelegate") != Nil) {
		cmm = 1;
		SEL s1 = sel_registerName("setDeviceMotionCallback:info:interval:fsync:");
		Method m1 = class_getInstanceMethod(objc_getClass("CMMotionManager"), s1);
		if (m1 != NULL) {
			IMP o1 = method_getImplementation(m1);
			method_setImplementation(m1, imp_implementationWithBlock(^(id me, void *cb, void *info, double interval, BOOL fsync) {
				fprintf(stderr, "LVMetal: camdiag: -[CMMotionManager setDeviceMotionCallback:%p info:%p interval:%.4f fsync:%d]\n",
				    cb, info, interval, (int)fsync);
				((void (*)(id, SEL, void *, void *, double, BOOL))o1)(me, s1, cb, info, interval, fsync);
			}));
		}
		SEL s2 = sel_registerName("didUpdateFusedMotionWithDeviceMotion:time:ifsync:");
		Method m2 = class_getInstanceMethod(objc_getClass("FigCoreMotionDelegate"), s2);
		if (m2 != NULL) {
			IMP o2 = method_getImplementation(m2);
			method_setImplementation(m2, imp_implementationWithBlock(^(id me, void *dm, double t, BOOL fsync) {
				static unsigned n;
				if (n++ < 5 || n % 200 == 0) {
					fprintf(stderr, "LVMetal: camdiag: fused motion %u at %.4f fsync %d\n", n, t, (int)fsync);
				}
				((void (*)(id, SEL, void *, double, BOOL))o2)(me, s2, dm, t, fsync);
			}));
		}
		SEL s3 = sel_registerName("initWithAccelerometer:gravityZ:fusedMotion:accelUpdateInterval:fusedMotionUpdateInterval:motionCallbackThreadPriority:");
		Method m3 = class_getInstanceMethod(objc_getClass("FigCoreMotionDelegate"), s3);
		if (m3 != NULL) {
			const char *ty = method_getTypeEncoding(m3);
			fprintf(stderr, "LVMetal: camdiag: FigCoreMotionDelegate init types %s; device motion hooks %d %d\n", ty != NULL ? ty : "?",
			    m1 != NULL, m2 != NULL);
		}
	}
	static unsigned char done[sizeof(t) / sizeof(t[0])];
	for (unsigned i = 0; i < sizeof(t) / sizeof(t[0]); i++) {
		Class c = done[i] ? Nil : objc_getClass(t[i].cls);
		if (c == Nil) {
			continue;
		}
		done[i] = 1;
		if (t[i].sel != NULL && class_getInstanceMethod(c, sel_registerName(t[i].sel)) == NULL) {
			fprintf(stderr, "LVMetal: camdiag: no -[%s %s] (direct method?)\n", t[i].cls, t[i].sel);
		}
		unsigned n = 0;
		Method *ms = class_copyMethodList(c, &n);
		for (unsigned k = 0; k < n; k++) {
			SEL s = method_getName(ms[k]);
			const char *nm = sel_getName(s);
			if (t[i].sel != NULL ? strcmp(nm, t[i].sel) != 0 : strncmp(nm, "initWith", 8) != 0) {
				continue;
			}
			const char *ty = method_getTypeEncoding(ms[k]);
			/* only integer / pointer arguments, at most 6 (the rest would be on the stack) */
			int bad = 0, args = 0;
			for (const char *q = nm; *q; q++) {
				args += *q == ':';
			}
			for (const char *q = ty; q != NULL && *q; q++) {
				if (*q == '^') {             /* a pointer: skip what it points to */
					q++;
					if (*q == '{') {
						while (*q && *q != '}') {
							q++;
						}
					}
					if (*q == 0) {
						break;
					}
					continue;
				}
				bad |= *q == 'f' || *q == 'd' || *q == '{';
			}
			if (ty != NULL && (bad || args > 6)) {
				fprintf(stderr, "LVMetal: camdiag: skip -[%s %s] (%s)\n", t[i].cls, nm, ty);
				continue;
			}
			IMP orig = method_getImplementation(ms[k]);
			const char *cn = t[i].cls;
			char kind = t[i].kind;
			unsigned *said = calloc(1, sizeof(unsigned));      /* per method: the first 40 calls, then every 100th */
			method_setImplementation(ms[k], imp_implementationWithBlock(^uintptr_t(id me, uintptr_t a, uintptr_t b, uintptr_t c2,
			    uintptr_t d, uintptr_t e, uintptr_t f) {
				uintptr_t r = ((uintptr_t (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))orig)(
				    me, s, a, b, c2, d, e, f);
				lv_camdiag_install();   /* (classes that came later) */
				if (kind == 'p' && a != 0 && [[(__bridge id)(void *)a description] isEqualToString:@"StillImageCaptureNow"]) {
					lv_flow_on = 1;
				}
				unsigned nth = (*said)++;
				int motion = (kind == 'p' || kind == 'g') && a != 0 && [[(__bridge id)(void *)a description] containsString:@"Motion"];
				if (nth < 40 || nth % 100 == 0 || motion) {
					if (kind == 'k') {
						NSDictionary *d = (__bridge NSDictionary *)(void *)r;
						NSMutableArray *mk = [NSMutableArray array];
						if ([d isKindOfClass:[NSDictionary class]]) {
							for (id k in d) {
								if ([[k description] containsString:@"Motion"] || [[k description] containsString:@"Hall"]) {
									[mk addObject:[NSString stringWithFormat:@"%@=%@", k, d[k]]];
								}
							}
						}
						fprintf(stderr, "LVMetal: camdiag: -[%s %s] -> %lu keys, motion: %s\n", cn, nm,
						    (unsigned long)([d isKindOfClass:[NSDictionary class]] ? d.count : 0),
						    [[[mk componentsJoinedByString:@", "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String]);
					} else if (kind == '@') {
						fprintf(stderr, "LVMetal: camdiag: -[%s %s] -> %s\n", cn, nm, r != 0 ? "ok" : "NIL");
					} else if (kind == 'b') {
						NSError *err = (strstr(nm, "error:") != NULL && b != 0) ? (__bridge NSError *)*(void **)(void *)b : nil;
						fprintf(stderr, "LVMetal: camdiag: -[%s %s] -> %d %s\n", cn, nm, (int)(r & 0xff),
						    err != nil ? [[err description] UTF8String] : "");
					} else if (kind == 'g') {
						id v = (__bridge id)(void *)r;
						int ge = b != 0 ? *(int *)(void *)b : 0;
						NSString *ds = v != nil ? [[v description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] : @"nil";
						fprintf(stderr, "LVMetal: camdiag: get %s -> err %d %.600s\n",
						    a != 0 ? [[(__bridge id)(void *)a description] UTF8String] : "?", ge, ds.UTF8String);
					} else if (kind == 'p') {
						fprintf(stderr, "LVMetal: camdiag: -[%s %s] %s -> %d\n", cn, nm,
						    a != 0 ? [[(__bridge id)(void *)a description] UTF8String] : "?", (int)r);
					} else {
						fprintf(stderr, "LVMetal: camdiag: -[%s %s] -> %d\n", cn, nm, (int)r);
					}
				}
				return r;
			}));
			fprintf(stderr, "LVMetal: camdiag: hooked -[%s %s]\n", cn, nm);
		}
		free(ms);
	}
}

static void
lv_pbdiag_install(void)
{
	static int done;
	if (done++ || !lv_bootarg("lv_pbdiag", 0)) {
		return;
	}
	Class c = objc_getClass("PBFPosterSnapshotter");
	SEL sel = sel_registerName("_finishWithError:");
	Method m = c != Nil ? class_getInstanceMethod(c, sel) : NULL;
	if (m == NULL) {
		fprintf(stderr, "LVMetal: pbdiag: no -[PBFPosterSnapshotter _finishWithError:]\n");
		return;
	}
	IMP orig = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^void(id me, NSError *err) {
		static int said;
		if (said++ < 40) {
			NSString *d = err != nil ? [NSString stringWithFormat:@"%@ %ld %@ | %@", err.domain, (long)err.code,
			    err.localizedDescription, err.userInfo] : @"no error";
			fprintf(stderr, "LVMetal: pbdiag: snapshotter %p finished: %s\n", (__bridge void *)me,
			    [[d stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String]);
		}
		((void (*)(id, SEL, NSError *))orig)(me, sel, err);
	}));
	/* what PosterBoard's CPU sees of the surface a snapshot is made of */
	SEL cs = sel_registerName("createSnapshotUsingIOSurface:snapshotScale:imageEncoder:error:");
	Method cm = class_getClassMethod(c, cs);
	if (cm != NULL) {
		IMP corig = method_getImplementation(cm);
		method_setImplementation(cm, imp_implementationWithBlock(^id(id cls, id surfaceObj, double scale, id enc, NSError **err) {
			IOSurfaceRef sf = (__bridge IOSurfaceRef)surfaceObj;
			static int said;
			if (sf != NULL && said++ < 40) {
				unsigned colour = 0, opaque = 0;
				uint32_t first = 0;
				size_t w = IOSurfaceGetWidth(sf), h = IOSurfaceGetHeight(sf), rb = IOSurfaceGetBytesPerRow(sf);
				uint32_t seedBefore = IOSurfaceGetSeed(sf);
				if (IOSurfaceLock(sf, kIOSurfaceLockReadOnly, NULL) == 0) {
					const uint8_t *mem = IOSurfaceGetBaseAddress(sf);
					for (int k = 0; k < 64 && mem != NULL && IOSurfaceGetBytesPerElement(sf) == 4; k++) {
						uint32_t px;
						memcpy(&px, mem + (h * (2 * (k / 8) + 1) / 16) * rb + (w * (2 * (k % 8) + 1) / 16) * 4, 4);
						colour += (px & 0xffffff) != 0;
						opaque += (px >> 24) != 0;
						first = first != 0 ? first : px;
					}
					IOSurfaceUnlock(sf, kIOSurfaceLockReadOnly, NULL);
				}
				fprintf(stderr, "LVMetal: pbdiag: snapshot of IOSurface %u (%zux%zu '%.4s', seed %u, class %s): %u of 64 with colour, "
				    "%u opaque (%08x), scale %.2f\n", IOSurfaceGetID(sf), w, h,
				    (const char *)&(uint32_t){ __builtin_bswap32(IOSurfaceGetPixelFormat(sf)) }, seedBefore,
				    object_getClassName(surfaceObj), colour, opaque, first, scale);
			}
			return ((id (*)(id, SEL, id, double, id, NSError **))corig)(cls, cs, surfaceObj, scale, enc, err);
		}));
	}
	fprintf(stderr, "LVMetal: pbdiag on (%s)\n", cm != NULL ? "with the snapshot surfaces" : "-");
}

@implementation LVMetalDeviceImpl

/* stage 1a: what Metal asks the class before it makes a device */
+ (instancetype)alloc
{
	fprintf(stderr, "LVMetal: +alloc in %s\n", getprogname());
	return [super alloc];
}

+ (BOOL)isSubclassOfClass:(Class)c
{
	BOOL r = [super isSubclassOfClass:c];
	fprintf(stderr, "LVMetal: +isSubclassOfClass:%s -> %d\n", class_getName(c), r);
	return r;
}

+ (BOOL)conformsToProtocol:(Protocol *)p
{
	BOOL r = [super conformsToProtocol:p];
	fprintf(stderr, "LVMetal: +conformsToProtocol:%s -> %d\n", protocol_getName(p), r);
	return r;
}

+ (BOOL)instancesRespondToSelector:(SEL)sel
{
	BOOL r = [super instancesRespondToSelector:sel];
	fprintf(stderr, "LVMetal: +instancesRespondToSelector:%s -> %d\n", sel_getName(sel), r);
	return r;
}

+ (BOOL)respondsToSelector:(SEL)sel
{
	BOOL r = [super respondsToSelector:sel];
	fprintf(stderr, "LVMetal: +respondsToSelector:%s -> %d\n", sel_getName(sel), r);
	return r;
}

+ (BOOL)resolveClassMethod:(SEL)sel
{
	fprintf(stderr, "LVMetal: +%s (class method, not there)\n", sel_getName(sel));
	return [super resolveClassMethod:sel];
}

/*
 * What a program says is added to lvstderr.txt in its temporary directory, if LV_STDERR=NAME names it (launchctl setenv), or if that
 * file is there already: launchd's environment does not come to WebKit's processes. Those may open it only some time after they
 * have made the device: asked for again with the first textures.
 */
static void
lv_say_to_file(void)
{
	static atomic_int tries;
	if (atomic_load(&tries) >= 64 || atomic_fetch_add(&tries, 1) >= 64) {
		return;
	}
	const char *const who = getenv("LV_STDERR");
	const bool named = who != NULL && strcmp(who, getprogname()) == 0;
	NSString *const to = [NSTemporaryDirectory() stringByAppendingPathComponent:@"lvstderr.txt"];
	const int fd = open(to.fileSystemRepresentation, O_WRONLY | O_APPEND | (named ? O_CREAT : 0), 0666);
	if (fd >= 0) {
		atomic_store(&tries, 64);
		dup2(fd, 2);
		close(fd);
		fprintf(stderr, "LVMetal: what %s says\n", getprogname());
	}
}

- (instancetype)lv_initCommon:(const char *)how port:(unsigned)port
{
	lv_say_to_file();
	fprintf(stderr, "LVMetal: %s (port %u) in %s\n", how, port, getprogname());
	lv_camdiag_install();
	if (!lv_metal_allowed()) {
		return nil;
	}
	/*
	 * _MTLDevice's own init (its library builder and other state): [super init] here would be NSObject's (the
	 * method is compiled into LVMetalDeviceImpl) and newDefaultLibraryWithBundle: crashed on a NULL builder (mt7).
	 */
	Class base = objc_getClass("_MTLDevice");
	if (base != Nil && [self isKindOfClass:base]) {
		struct objc_super sup = { .receiver = self, .super_class = base };
		id r = ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, @selector(init));
		fprintf(stderr, "LVMetal: _MTLDevice init -> %p\n", (__bridge void *)r);
		return r;
	}
	return [super init];
}

- (instancetype)initWithAcceleratorPort:(unsigned)port
{
	return [self lv_initCommon:"-initWithAcceleratorPort:" port:port];
}

- (instancetype)initWithAcceleratorPort:(unsigned)port options:(unsigned long long)options
{
	return [self lv_initCommon:"-initWithAcceleratorPort:options:" port:port];
}

- (instancetype)initWithAcceleratorPort:(unsigned)port simultaneousInstances:(unsigned long long)n
{
	return [self lv_initCommon:"-initWithAcceleratorPort:simultaneousInstances:" port:port];
}

- (NSString *)name
{
	return @"Adreno 512 (lavender)";
}

/* what an A11 (Apple4) answers: CAMetalLayer threw "unsupported extended range format" without it (run mt6) */
- (BOOL)supportsFamily:(MTLGPUFamily)family
{
	BOOL r = (family >= MTLGPUFamilyApple1 && family <= MTLGPUFamilyApple4) || family == MTLGPUFamilyCommon1 ||
	    family == MTLGPUFamilyCommon2;
	/*
	 * RenderBox (SwiftUI's drawing: the home screen's widgets) draws with tile shaders and into Apple's packed 10-bit
	 * surfaces from Apple3 on: neither is to be had here. As Apple2 it takes plain BGRA ones.
	 */
	Dl_info di;
	if (r && family >= MTLGPUFamilyApple3 && family <= MTLGPUFamilyApple4 && dladdr(__builtin_return_address(0), &di) != 0 &&
	    di.dli_fname != NULL && strstr(di.dli_fname, "/RenderBox") != NULL) {
		r = NO;
	}
	static _Atomic uint64_t said;   /* (WebKit's WebGL asks at every draw: each family is told once) */
	const uint64_t bit = 1ull << ((family / 1000 * 16 + family % 1000) & 63);
	if ((atomic_fetch_or(&said, bit) & bit) == 0) {
		fprintf(stderr, "LVMetal: -supportsFamily:%ld -> %d\n", (long)family, r);
	}
	return r;
}

- (BOOL)supportsFeatureSet:(MTLFeatureSet)set
{
	BOOL r = set <= 15;     /* iOS GPU families 1-4, v1-v5 (MTLFeatureSet_iOS_GPUFamily1_v1 .. GPUFamily4_v2) */
	static _Atomic uint64_t told;   /* (CoreAnimation asks at every pipeline) */
	if (set < 64 && !(atomic_fetch_or(&told, 1ull << set) & (1ull << set))) {
		fprintf(stderr, "LVMetal: -supportsFeatureSet:%lu -> %d\n", (unsigned long)set, r);
	}
	return r;
}

- (BOOL)supportsVertexAmplificationCount:(NSUInteger)n { return n == 1; }
- (NSUInteger)featureProfile { return 0; }
- (NSUInteger)dedicatedMemorySize { return 0; }
- (NSUInteger)sharedMemorySize { return 1024u << 20; }
- (id)newResourceGroupFromResources:(const id *)r count:(NSUInteger)n { (void)r; (void)n; return nil; }
- (id<MTLFence>)newFence { return [[LVFence alloc] initWithDevice:(id<MTLDevice>)self]; }
- (id<MTLEvent>)newEvent { return [[LVSharedEvent alloc] initWithDevice:(id<MTLDevice>)self]; }
- (id<MTLSharedEvent>)newSharedEvent { return [[LVSharedEvent alloc] initWithDevice:(id<MTLDevice>)self]; }
- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)h
{
	return h != nil ? objc_getAssociatedObject(h, @selector(newSharedEventHandle)) : nil;
}

- (BOOL)supportsTextureSampleCount:(NSUInteger)n
{
	return n == 1 || n == 4;
}

- (MTLSize)maxThreadsPerThreadgroup
{
	NSUInteger m = (NSUInteger)lv_bootarg("lv_metal_maxthreads", 128);   /* (512-thread groups hung the GPU, run prdl) */
	return MTLSizeMake(m, m, 64);
}

/*
 * Limits (A11-class values where the Adreno 512 allows them). _MTLDevice's own answer is 0: MetalKit's mesh buffers
 * check length - 1 < maxBufferLength and gave nil, which ModelIO put into an array (PridePoster, run prd6).
 */
- (NSUInteger)maxBufferLength { return 256u << 20; }
- (NSUInteger)maxThreadgroupMemoryLength { return 16384; }
- (uint64_t)recommendedMaxWorkingSetSize { return 1024ull << 20; }
- (NSUInteger)currentAllocatedSize { return 0; }
- (NSUInteger)maxArgumentBufferSamplerCount { return 16; }
- (NSUInteger)maxTransferRate { return 0; }
- (BOOL)areProgrammableSamplePositionsSupported { return NO; }
- (BOOL)areRasterOrderGroupsSupported { return NO; }
/*
 * _MTLDevice works these out from the family. There are no tile shaders: CoreAnimation's render server makes its own at
 * the start when it is told there are, and aborts when it gets none (backboardd, image s1). Memory for a tile's length
 * only is no gain with frames drawn straight into memory (sysmem).
 */
- (BOOL)supportsTileShaders { return NO; }
- (BOOL)supportsRasterOrderGroups { return NO; }
- (BOOL)supportsRasterOrderGroupsColorAttachment { return NO; }
- (BOOL)supportsMemorylessRenderTargets { return NO; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return YES; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (BOOL)supports32BitMSAA { return NO; }
- (BOOL)supportsBCTextureCompression { return NO; }
- (BOOL)supportsQueryTextureLOD { return YES; }
- (BOOL)supportsShaderBarycentricCoordinates { return NO; }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTierNone; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
- (NSUInteger)sparseTileSizeInBytes { return 0; }

- (uint64_t)registryID
{
	return 0x4c56;
}

- (BOOL)isLowPower
{
	return NO;
}

- (BOOL)isHeadless
{
	return NO;
}

- (BOOL)isRemovable
{
	return NO;
}

- (BOOL)hasUnifiedMemory
{
	return YES;
}

- (BOOL)respondsToSelector:(SEL)sel
{
	/*
	 * _MTLDevice has -targetDeviceInfo, but only a real driver fills it: MTLPipelineLibraryBuilder::newLibraryWithFile
	 * asks for it when the device answers and read NULL + 0x10 (SpringBoard's Siri orb, -[SUICOrbView
	 * _loadMetalPipelines], run asc); without it Metal takes its own path.
	 */
	BOOL r = sel != sel_registerName("targetDeviceInfo") && [super respondsToSelector:sel];
	fprintf(stderr, "LVMetal: -respondsToSelector:%s -> %d\n", sel_getName(sel), r);
	return r;
}

/* ---- stage 1b: the objects (LVMetalObjects.m) ---- */
- (id<MTLCommandQueue>)newCommandQueue
{
	return [[LVCommandQueue alloc] initWithDevice:(id<MTLDevice>)self];
}

- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n
{
	(void)n;
	return [self newCommandQueue];
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	return [[LVBuffer alloc] initWithDevice:(id<MTLDevice>)self length:length options:options bytes:NULL];
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options
{
	return [[LVBuffer alloc] initWithDevice:(id<MTLDevice>)self length:length options:options bytes:bytes];
}

- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)p length:(NSUInteger)length options:(MTLResourceOptions)options
                              deallocator:(__unsafe_unretained void (^)(void *, NSUInteger))dealloc
{
	return [[LVBuffer alloc] initWithDevice:(id<MTLDevice>)self user:p length:length options:options freed:(__bridge void *)dealloc];
}

- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)list
{
	return lv_argument_encoder((id<MTLDevice>)self, list);
}

/* (MTLDeviceSPI) a buffer whose contents are an IOSurface's memory */
- (id<MTLBuffer>)newBufferWithIOSurface:(IOSurfaceRef)surface
{
	LVBuffer *b = [[LVBuffer alloc] initWithDevice:(id<MTLDevice>)self iosurface:surface];
	static int told;
	if (told < 4) {
		told++;
		fprintf(stderr, "LVMetal: buffer %p on IOSurface %u (%zu bytes)\n", (__bridge void *)b,
		    surface != NULL ? IOSurfaceGetID(surface) : 0, surface != NULL ? IOSurfaceGetAllocSize(surface) : 0);
	}
	return b;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d
{
	lv_say_to_file();
	LVTexture *t = [[LVTexture alloc] initWithDevice:(id<MTLDevice>)self descriptor:d iosurface:NULL plane:0];
	if (d.width >= 1000 && d.height >= 1000) {
		fprintf(stderr, "LVMetal: big texture %p %lux%lu fmt %lu usage %lu storage %lu\n", (__bridge void *)t,
		    (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.pixelFormat, (unsigned long)d.usage,
		    (unsigned long)d.storageMode);
	}
	return t;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane
{
	LVTexture *t = [[LVTexture alloc] initWithDevice:(id<MTLDevice>)self descriptor:d iosurface:surface plane:plane];
	lv_ca_log_install();
	lv_callers("texture on an IOSurface");
	static _Atomic unsigned made;   /* (an animation takes a new one for each frame: not all are told) */
	const unsigned nr = atomic_fetch_add(&made, 1);
	if (nr >= 100 && nr % 100 != 0) {
		return t;
	}
	fprintf(stderr, "LVMetal: texture %p on IOSurface %u plane %lu of %zu (%lux%lu fmt %lu usage %lu; surface %08x, %zu bytes a row)\n",
	    (__bridge void *)t, IOSurfaceGetID(surface), (unsigned long)plane, IOSurfaceGetPlaneCount(surface),
	    (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.pixelFormat, (unsigned long)d.usage,
	    (unsigned)IOSurfaceGetPixelFormat(surface), IOSurfaceGetBytesPerRowOfPlane(surface, plane));
	return t;
}

/* heaps (the camera capture pipeline, CMImaging) */
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d
{
	fprintf(stderr, "LVMetal: heap of %lu bytes (type %ld)\n", (unsigned long)d.size, (long)d.type);
	return [[LVHeap alloc] initWithDevice:(id<MTLDevice>)self descriptor:d];
}

- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	(void)options;
	return (MTLSizeAndAlign){ (length + 0xffff) & ~(NSUInteger)0xffff, 0x10000 };
}

- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d
{
	return (MTLSizeAndAlign){ lv_texture_bytes(d), 0x10000 };
}

/* Metal SPI, asked by ImageIO for ATX files with pre-twiddled ASTC (LVTextureLayout) */
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)d isHeapOrBufferBacked:(BOOL)backed
{
	(void)backed;
	return [[LVTextureLayout alloc] initWithDescriptor:d];
}

/*
 * Metal SPI, asked by CoreAnimation for every compressed picture (an app's launch image is one, ASTC 4x4): a texture on
 * memory the caller has filled in the order of LVTextureLayout. Ours is a copy, so the memory is given back at once.
 * (Without it the picture was not drawn: an app started cold opened as an empty card.)
 */
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)d
                                deallocator:(void (^)(void *pointer, NSUInteger length))deallocator
{
	LVTextureLayout *const layout = [[LVTextureLayout alloc] initWithDescriptor:d];
	id<MTLTexture> t = nil;
	if (bytes != NULL && length >= [layout size]) {
		t = [self newTextureWithDescriptor:d];
		[layout lv_fill:t from:bytes];
	} else {
		fprintf(stderr, "LVMetal: %lu bytes are not enough for a texture of %lux%lu fmt %lu (%lu)\n", (unsigned long)length,
		    (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.pixelFormat, (unsigned long)[layout size]);
	}
	if (deallocator != nil) {
		deallocator(bytes, length);
	}
	return t;
}

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d
{
	return [[LVSampler alloc] initWithDevice:(id<MTLDevice>)self descriptor:d];
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d
{
	return [[LVDepthState alloc] initWithDevice:(id<MTLDevice>)self descriptor:d];
}

/*
 * Libraries: _MTLDevice builds them (its implementation, called as in lv_initCommon); the metallib is looked at first
 * for the AIR reflection of its visible functions (lv_library_note, LVMetalGPU.m: CoreImage's stitchable kernels).
 */
static id
lv_mtl_new_library(id self, SEL cmd, id arg, NSError **error)
{
	Class base = objc_getClass("_MTLDevice");
	if (base == Nil || ![self isKindOfClass:base]) {
		return nil;
	}
	struct objc_super sup = { .receiver = self, .super_class = base };
	/* (a "new" method: +1 from _MTLDevice, handed on as is) */
	return (__bridge_transfer id)((void *(*)(struct objc_super *, SEL, id, NSError **))objc_msgSendSuper)(&sup, cmd, arg, error);
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error
{
	const void *p = NULL;
	size_t n = 0;
	/* (the map holds p: kept to the end of the scope) */
	__attribute__((objc_precise_lifetime)) dispatch_data_t map = data != nil ? dispatch_data_create_map(data, &p, &n) : nil;
	if (map != nil) {
		lv_library_note(p, n, map);
	}
	return lv_mtl_new_library(self, _cmd, data, error);
}

- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error
{
	NSData *d = url != nil ? [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL] : nil;
	lv_library_note(d.bytes, d.length, d);
	return lv_mtl_new_library(self, _cmd, url, error);
}

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)error
{
	NSData *d = path != nil ? [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL] : nil;
	lv_library_note(d.bytes, d.length, d);
	return lv_mtl_new_library(self, _cmd, path, error);
}

- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error
{
	NSString *path = [bundle pathForResource:@"default" ofType:@"metallib"];
	NSData *d = path != nil ? [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL] : nil;
	lv_library_note(d.bytes, d.length, d);
	return lv_mtl_new_library(self, _cmd, bundle, error);
}

- (id<MTLLibrary>)newDefaultLibrary
{
	return [self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:NULL];
}

/* no pipeline: a reason, always (without one some programs take nil for "still being made", or call a method of the error) */
static id
lv_pipeline_or_error(id made, const char *why, NSError **error)
{
	if (error != NULL) {
		*error = made != nil ? nil : [NSError errorWithDomain:@"MTLLibraryErrorDomain" code:MTLLibraryErrorCompileFailure
		    userInfo:@{ @"NSLocalizedDescription": @(why) }];
	}
	return made;
}

#define LV_WANTS_REFLECTION(o)  (((o) & (MTLPipelineOptionArgumentInfo | MTLPipelineOptionBufferTypeInfo)) != 0)

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error
{
	/* stage 3: shaders from the cache (LVMetalGPU.m); without them the pipeline draws nothing */
	return lv_pipeline_or_error(d == nil ? nil : [[LVPipeline alloc] initWithDevice:(id<MTLDevice>)self descriptor:d],
	    "a render pipeline without a descriptor", error);
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)r error:(NSError **)error
{
	id p = [self newRenderPipelineStateWithDescriptor:d error:error];
	if (r != NULL) {
		*r = p != nil && LV_WANTS_REFLECTION(o) ? lv_render_reflection(d) : nil;
	}
	return p;
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f error:(NSError **)error
{
	/* stage 3: kernels from the cache (LVComputePipeline) */
	return lv_pipeline_or_error(f == nil ? nil : [[LVComputePipeline alloc] initWithDevice:(id<MTLDevice>)self function:f],
	    "a compute pipeline without a function", error);
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)f options:(MTLPipelineOption)o
                                                         reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)error
{
	id p = [self newComputePipelineStateWithFunction:f error:error];
	if (r != NULL) {
		*r = p != nil && LV_WANTS_REFLECTION(o) ? lv_compute_reflection(f) : nil;
	}
	return p;
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)o
                                                           reflection:(MTLAutoreleasedComputePipelineReflection *)r error:(NSError **)error
{
	return [self newComputePipelineStateWithFunction:d.computeFunction options:o reflection:r error:error];
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)f completionHandler:(MTLNewComputePipelineStateCompletionHandler)done
{
	NSError *e = nil;
	id p = [self newComputePipelineStateWithFunction:f error:&e];
	done(p, e);
}

/*
 * The other pipeline-state entry points: _MTLDevice's own go to [self compiler] (a driver compiler we have none of)
 * and give nil without an error (AppleCVAPhoto's depth kernels via -newComputePipelineStateWithDescriptor:error:,
 * the camera graph then fails). The descriptor's pipelineLibrary / binaryArchives are not needed.
 */
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d error:(NSError **)error
{
	return [self newComputePipelineStateWithFunction:d.computeFunction error:error];
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d completionHandler:(MTLNewComputePipelineStateCompletionHandler)done
{
	[self newComputePipelineStateWithFunction:d.computeFunction completionHandler:done];
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)o
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)done
{
	[self newComputePipelineStateWithFunction:d.computeFunction options:o completionHandler:done];
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)f options:(MTLPipelineOption)o
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)done
{
	NSError *e = nil;
	MTLAutoreleasedComputePipelineReflection r = nil;
	id p = [self newComputePipelineStateWithFunction:f options:o reflection:&r error:&e];
	done(p, r, e);
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d completionHandler:(MTLNewRenderPipelineStateCompletionHandler)done
{
	NSError *e = nil;
	id p = [self newRenderPipelineStateWithDescriptor:d error:&e];
	done(p, e);
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)o
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)done
{
	NSError *e = nil;
	MTLAutoreleasedRenderPipelineReflection r = nil;
	id p = [self newRenderPipelineStateWithDescriptor:d options:o reflection:&r error:&e];
	done(p, r, e);
}

- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)f
{
	(void)f;
	return 64;
}

/*
 * (MTLDeviceSPI) CoreAnimation makes linear textures of its images' own memory when their rows and address are multiples of
 * this. Never in the window server: the image goes into a texture of its own, compressed (one copy either way,
 * newBufferWithBytesNoCopy: above makes one).
 */
- (NSUInteger)deviceLinearReadOnlyTextureAlignmentBytes
{
	return strcmp(getprogname(), "backboardd") == 0 ? (NSUInteger)1 << 40 : 64;
}

- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)f
{
	(void)f;
	return 64;
}

- (NSString *)description
{
	return @"<LVMetalDevice: Adreno 512>";
}

/* everything else: written down, answered with nil / 0 */
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel
{
	NSMethodSignature *s = [super methodSignatureForSelector:sel];
	if (s != nil) {
		return s;
	}
	fprintf(stderr, "LVMetal: -%s (not there: nil)\n", sel_getName(sel));
	return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

- (void)forwardInvocation:(NSInvocation *)inv
{
	lv_forward_zero(self, inv);
}

@end

/*
 * Metal takes a driver class only if it is a subclass of its private _MTLDevice. That class is not in the SDK,
 * so the class Metal is named (LVMetalDevice) is made at load time with _MTLDevice as its superclass, carrying
 * the methods of LVMetalDeviceImpl above. (Calls to super in them reach NSObject's, not _MTLDevice's.)
 */
/*
 * DIAG (lv_dlprobe=1): CMCapture's VIS node reports -12786 ("Setup VIS Processor") when NSBundle cannot load
 * /System/Library/VideoProcessors/VideoStabilizationV2.bundle; the NSError is not logged. Load each processor bundle
 * the same way and print the result.
 */
static void
lv_dlprobe(void)
{
	if (!lv_bootarg("lv_dlprobe", 0)) {
		return;
	}
	NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/System/Library/VideoProcessors" error:NULL];
	for (NSString *n in names) {
		NSString *path = [@"/System/Library/VideoProcessors" stringByAppendingPathComponent:n];
		NSBundle *b = [NSBundle bundleWithPath:path];
		NSError *e = nil;
		BOOL ok = b != nil && [b loadAndReturnError:&e];
		fprintf(stderr, "LVMetal: dlprobe %s: bundle %p load %d %s\n", n.UTF8String, (__bridge void *)b, ok,
		    e != nil ? e.description.UTF8String : "");
	}
}

__attribute__((constructor)) static void
lv_metal_make_class(void)
{
	/*
	 * Only in an allowed process. Elsewhere there is no LVMetalDevice: Metal finds the bundle's NSObject class,
	 * passes the plugin over and the process stays on GL. (An init that answers nil is no way out: QuartzCore
	 * asked again and again and backboardd stopped drawing, run mt4.)
	 */
	if (!lv_metal_allowed()) {
		return;
	}
	Class base = objc_getClass("_MTLDevice"), impl = objc_getClass("LVMetalDeviceImpl");
	if (base == Nil || impl == Nil || objc_getClass("LVMetalDevice") != Nil) {
		fprintf(stderr, "LVMetal: no _MTLDevice (%p) or impl (%p) - no class\n", (__bridge void *)base, (__bridge void *)impl);
		return;
	}
	Class c = objc_allocateClassPair(base, "LVMetalDevice", 0);
	if (c == Nil) {
		return;
	}
	unsigned n = 0;
	Method *m = class_copyMethodList(impl, &n);
	for (unsigned i = 0; i < n; i++) {
		class_addMethod(c, method_getName(m[i]), method_getImplementation(m[i]), method_getTypeEncoding(m[i]));
	}
	free(m);
	m = class_copyMethodList(object_getClass(impl), &n);
	for (unsigned i = 0; i < n; i++) {
		class_addMethod(object_getClass(c), method_getName(m[i]), method_getImplementation(m[i]), method_getTypeEncoding(m[i]));
	}
	free(m);
	class_addProtocol(c, @protocol(MTLDevice));
	/* Metal's MTLAddDevice asserts [newDevice conformsToProtocol:@protocol(MTLDeviceSPI)] (run mt5) */
	const char *const spi[] = { "MTLDeviceSPI", "MTLDeviceSPIDebugging" };
	for (unsigned i = 0; i < sizeof(spi) / sizeof(spi[0]); i++) {
		Protocol *p = objc_getProtocol(spi[i]);
		if (p != NULL) {
			class_addProtocol(c, p);
		}
		fprintf(stderr, "LVMetal: protocol %s %s\n", spi[i], p != NULL ? "added" : "not found");
	}
	objc_registerClassPair(c);
	fprintf(stderr, "LVMetal: class LVMetalDevice made under _MTLDevice in %s\n", getprogname());
	lv_dlprobe();
	/* stage 3: remember the function constants' values (specialization of the shaders, LVMetalGPU.m) */
	lv_metal_hooks();
	lv_spec_hooks();
	/* the arguments of visible functions (CoreImage's stitchable kernels): from the metallib, no compiler service */
	lv_stitch_hooks();
	lv_argument_hooks();
	lv_pbdiag_install();
	lv_camdiag_install();
	lv_exception_handler();
}
