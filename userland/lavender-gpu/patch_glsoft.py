#!/usr/bin/env python3
"""lavender: OpenGL ES on Mesa's softpipe (CPU) for processes other than the window server.

mediaserverd's capture servers (CMCapture) make a CoreImage context while they prepare the camera filters
(-[BWCoreImageFilterRenderer prepareForRenderingWithParameters:...] -> +[CIContext contextWithOptions:]). Without
a Metal device CoreImage takes OpenGL ES; iOS's own EAGLContext has no driver here, CoreImage does not check
and calls glDisable through an empty function table (pc 0): mediaserverd dies whenever Control Centre or
the lock screen asks for the flashlight.

The loader (topaz_inject.c) now also gives our EAGLContext (libtopaz-gl) to the programs named in the
boot-arg lv_gl_soft (comma list, default Preferences and the photo analysis daemons), with OSMESA_SOFTWARE=1: Mesa draws with softpipe on the CPU.
The kernel inserts the loader into mediaserverd (xnu 1383, topaz_inject default). backboardd is unchanged.

mediaserverd used to be in the default list. It has a Metal device now (LVMetal's default lv_metal_procs), and
CoreImage takes Metal: the photo's noise reduction (NRF) runs on the GPU through it. With OSMESA_SOFTWARE set in
the process, LVMetal's GPU path came up on softpipe and failed (lvmtl_init), NRF's functions were "not in the
cache" and every photo was green. lv_gl_soft=mediaserverd gives the old softpipe context back.

Settings (Preferences) has the same crash: Notifications draws app icons through IconServices' CoreImage
compositor (+[CIContext _MI_sharedIconCompositorContext]) and Settings closed (2026-12-16 tour). Preferences is
the default now (the kernel inserts the loader into it, mk_glprefs.py); lv_gl_soft=x leaves it out.

usage: patch_glsoft.py work/gpu/topaz_inject.c
"""
import sys

path = sys.argv[1]
s = open(path).read()


def sub(old, new):
    global s
    assert s.count(old) == 1, (old[:70], s.count(old))
    s = s.replace(old, new)


sub('''__attribute__((constructor))
static void
topaz_inject(void)
{''', '''/* lavender (userland/gpu/patch_glsoft.py): is this program in lv_gl_soft (default Preferences)? */
static int
lv_gl_soft(const char *name, const char *args)
{
	const char *list = strstr(args, "lv_gl_soft=");
	char want[256] = "Preferences,mediaanalysisd,photoanalysisd";        /* Settings: IconServices' CoreImage icon compositor */

	if (list != NULL) {
		size_t n = strcspn(list + 11, " ");
		if (n >= sizeof(want)) {
			n = sizeof(want) - 1;
		}
		memcpy(want, list + 11, n);
		want[n] = 0;
	}
	for (char *w = strtok(want, ","); w != NULL; w = strtok(NULL, ",")) {
		if (strcmp(w, name) == 0) {
			return 1;
		}
	}
	return 0;
}

__attribute__((constructor))
static void
topaz_inject(void)
{''')

sub('''	if (name == NULL || strcmp(name, "backboardd") != 0 || access(TOPAZ_GL, R_OK) != 0) {
		return;
	}''', '''	if (name != NULL && strcmp(name, "backboardd") != 0 && access(TOPAZ_GL, R_OK) == 0) {
		/* lavender (patch_glsoft.py): EAGLContext on softpipe for lv_gl_soft programs */
		char soft[1024] = " ";
		size_t ssize = sizeof(soft) - 2;
		if (sysctlbyname("kern.bootargs", soft + 1, &ssize, NULL, 0) == 0 && lv_gl_soft(name, soft)) {
			setenv("OSMESA_SOFTWARE", "1", 1);
			lib = dlopen(TOPAZ_GL, RTLD_NOW);
			fprintf(stderr, "topaz: %s: OpenGL ES on softpipe (lv_gl_soft): %s\\n", name, lib ? "loaded" : dlerror());
			syslog(LOG_NOTICE, "topaz: %s: OpenGL ES on softpipe: %s", name, lib ? "loaded" : dlerror());
		}
		return;
	}
	if (name == NULL || strcmp(name, "backboardd") != 0 || access(TOPAZ_GL, R_OK) != 0) {
		return;
	}''')
open(path, 'w').write(s)
print('patch_glsoft: ok')
