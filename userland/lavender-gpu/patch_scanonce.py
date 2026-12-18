"""tulip: the IOSurface seed scan of frame_begin() once a display frame, not after every mid-frame glFlush (eagl.c)

frame_begin() walks every IOSurface-backed texture and asks IOSurfaceGetSeed() whether another process
changed it. A frame ends at every glFlush, and CoreAnimation calls glFlush ~10 times while it builds one
display frame (patch_flushwho.py): the walk ran ~10 times a display frame. On tulip (home page swipes,
2026-12-18, sweetprof) that loop alone was 462 of 13636 user samples of backboardd (3.4 %).

The contents CoreAnimation draws in one display frame were committed before the frame began, so one look
at its start is enough: the walk is done at the first frame_begin after a frame end that was not put off
(who_defer, the glskip callers of patch_flushwho.py), and anyway when the last walk is 8 ms old. Without
glskip callers every frame end is a display frame's and nothing changes. Boot-arg glwalk=0: every time, as before.

usage: python patch_scanonce.py EAGL_C   (after patch_flushwho.py; .github/workflows/userland-lavender.yml)
"""
import sys

path = sys.argv[1]
s = open(path, newline='').read()


def sub(old, new):
    global s
    assert s.count(old) == 1, (old[:70], s.count(old))
    s = s.replace(old, new)


sub('''static int scan_on = 1;                 /* lavender: boot-arg glscan=0 - frames shown from CoreAnimation's own surfaces (patch_scanout.py) */''',
    '''static int scan_on = 1;                 /* lavender: boot-arg glscan=0 - frames shown from CoreAnimation's own surfaces (patch_scanout.py) */
static int scan_once = 1;               /* tulip: boot-arg glwalk=0 - the seed walk at every frame_begin (patch_scanonce.py) */
static bool scan_due = true;            /* tulip: a display frame ended since the last seed walk */
static uint64_t scan_last;              /* tulip: when the last seed walk was (now_us) */
static unsigned scan_walks, scan_skips; /* tulip: for the line a second */''')

sub('''	if (eagl_tracing) {
		eagl_trace("---- frame %u (framebuffer %u)\\n", e->frames + 1, e->framebuffer);
	}
	for (unsigned i = 0; i < e->image_count; i++) {''', '''	if (eagl_tracing) {
		eagl_trace("---- frame %u (framebuffer %u)\\n", e->frames + 1, e->framebuffer);
	}
	if (scan_once && !scan_due && e->began - scan_last < 8000) {
		scan_skips++;           /* tulip (patch_scanonce.py): the same display frame, looked at already */
		return;
	}
	scan_due = false;
	scan_last = e->began;
	scan_walks++;
	for (unsigned i = 0; i < e->image_count; i++) {''')

# a frame end that is not one put off by glskip ends a display frame: the next frame_begin walks again
sub('''	after = now_us();
	e->in_frame = false;
	e->frames++;''', '''	after = now_us();
	e->in_frame = false;
	e->frames++;
	if (!who_defer) {
		scan_due = true;        /* tulip: patch_scanonce.py */
	}''')

sub('''		memo_on = strstr(arguments, "glmemo=0") != NULL''', '''		scan_once = strstr(arguments, "glwalk=0") == NULL;      /* tulip: patch_scanonce.py */
		say("redwood-gl: the IOSurface seed walk %s\\n", scan_once ? "once a display frame (glwalk=0: at every frame start)" : "at every frame start");
		memo_on = strstr(arguments, "glmemo=0") != NULL''')

# a line a second with the other glskip counts
sub('''			say("redwood-gl: %u display copies put off (glskip), %u calls copied one out\\n", who_put_off_n, who_made_n);''',
    '''			say("redwood-gl: %u display copies put off (glskip), %u calls copied one out; seed walks %u, skipped %u\\n",
			    who_put_off_n, who_made_n, scan_walks, scan_skips);''')

open(path, 'w', newline='').write(s)
