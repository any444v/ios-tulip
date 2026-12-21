#!/usr/bin/env python3
"""lavender: a GL context lives until the last thread has let it go.

Mesa keeps the current context per thread, and eagl_enter binds lazily: a thread that used a context keeps it current
until it uses another. iOS's dealloc may come on another thread; the context was destroyed there and the first thread
was left with a freed one: its next bind or dealloc read it (mediaanalysisd, 2026-12-20: _mesa_update_valid_to_render_state
in st_destroy_context's way back to "the context before"). backboardd and Settings never give a context back, so they
never saw it. Now a context counts its owner and the threads that have it current; the last one to go destroys it, a
thread that ends included.

usage: patch_ctxref.py work/gpu/eagl.c (after the patches that touch my_dealloc)
"""
import sys

path = sys.argv[1]
s = open(path).read()


def sub(a, b):
    global s
    assert s.count(a) == 1, (s.count(a), a[:70])
    s = s.replace(a, b)


sub('''static const char *eagl_slot_name(unsigned offset);
''', '''static const char *eagl_slot_name(unsigned offset);

/* lavender (patch_ctxref.py) */
#include <pthread.h>
static _Atomic int ctx_refs_live;       /* contexts whose object has gone but which a thread still has current */
static void ctx_unref(struct eagl *e);
static pthread_key_t ctx_key;
static pthread_once_t ctx_once = PTHREAD_ONCE_INIT;

static void
ctx_thread_ends(void *p)
{
	redwood_gl_make_current(NULL);
	ctx_unref(p);
}

static void
ctx_key_make(void)
{
	pthread_key_create(&ctx_key, ctx_thread_ends);
}

static bool
ctx_bind(struct eagl *e)
{
	struct eagl *old = current;
	bool ok;

	pthread_once(&ctx_once, ctx_key_make);
	if (e != NULL) {
		__atomic_add_fetch(&e->refs, 1, __ATOMIC_ACQ_REL);
	}
	ok = redwood_gl_make_current(e != NULL ? e->gl : NULL);
	current = e;
	pthread_setspecific(ctx_key, e);
	if (old != NULL) {
		ctx_unref(old);
	}
	return ok;
}

''')
sub('''		if (!redwood_gl_make_current(e->gl)) {
			say("redwood-gl: the context cannot be made this thread's\\n");
		}
		current = e;
''', '''		if (!ctx_bind(e)) {             /* lavender (patch_ctxref.py) */
			say("redwood-gl: the context cannot be made this thread's\\n");
		}
''')
sub('''	if ((e->gl = redwood_gl_create((int)api)) == NULL || !redwood_gl_make_current(e->gl)) {
		say("redwood-gl: %s gives no OpenGL ES %lu context\\n", redwood_gl_library(), api);
''', '''	e->refs = 1;                            /* lavender (patch_ctxref.py): the object's */
	if ((e->gl = redwood_gl_create((int)api)) == NULL || !ctx_bind(e)) {
		say("redwood-gl: %s gives no OpenGL ES %lu context\\n", redwood_gl_library(), api);
		if (e->gl != NULL) {
			(void)ctx_bind(NULL);
		}
''')
sub('''		return nil;
	}
	current = e;
	e->object = self;
''', '''		return nil;
	}
	e->object = self;
''')
a = s.index('		if (current == e) {\n			redwood_gl_make_current(NULL);')
b = s.index('	}\n	((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&super, selector);', a)
tail = s[a:b]
assert tail.startswith('''		if (current == e) {
			redwood_gl_make_current(NULL);
			current = NULL;
		}
		redwood_gl_destroy(e->gl);
'''), tail
body = tail[tail.index('		redwood_gl_destroy(e->gl);'):]
s = s[:a] + '''		if (current == e) {
			(void)ctx_bind(NULL);           /* lavender (patch_ctxref.py) */
		}
		ctx_unref(e);
''' + s[b:]
i = s.rindex('static void\nmy_dealloc(id self, SEL selector)')
s = s[:i] + '''/* lavender (patch_ctxref.py) */
static void
ctx_unref(struct eagl *e)
{
	if (__atomic_sub_fetch(&e->refs, 1, __ATOMIC_ACQ_REL) == 0) {
''' + body + '''	}
}

''' + s[i:]
s = s.replace('static _Atomic int ctx_refs_live;       /* contexts whose object has gone but which a thread still has current */\n', '')
# the count, at the end of struct eagl
i = s.index('struct eagl {')
j = s.index('\n};', i)
s = s[:j] + '\n	int refs;                       /* lavender (patch_ctxref.py): the object and the threads that have it current */' + s[j:]
open(path, 'w').write(s)
print('patch_ctxref: ok')
