#!/usr/bin/env python3
"""timeline.py STACKS THREAD_ID FROM TO [-l NAME=FILE ...] [-q Q] [-d DEPTH] [-u FUNCTION]: what one thread was at, ms by ms
(lvprof with THREAD, so that waiting is seen too). Rounds that look the same down to DEPTH functions below FUNCTION are one line.
THREAD_ID "?": the threads and how many of their samples ran or waited."""
import argparse, bisect, collections, os, subprocess
a = argparse.ArgumentParser(); a.add_argument('file'); a.add_argument('thread'); a.add_argument('a', type=float, nargs='?', default=0)
a.add_argument('b', type=float, nargs='?', default=1e9); a.add_argument('-l', action='append', default=[]); a.add_argument('-q')
a.add_argument('-d', type=int, default=4); a.add_argument('-u', default=''); a.add_argument('-w', type=int, default=200)
o = a.parse_args()
S, I, slide, now = [], [], 0, 0.0
for l in open(o.file, errors='replace'):
    w = l.split()
    if not w: continue
    if w[0] == 'N': now = float(w[1])
    elif w[0] in 'SW' and len(w[0]) == 1: S.append((now, w[0], w[1], w[2:]))
    elif w[0] == 'I': I.append((int(w[1], 16), os.path.basename(' '.join(w[2:]))))
    elif w[0] == 'C': slide = int(w[1], 16)
if o.thread == '?':
    c = collections.Counter((t, k) for _, k, t, _ in S)
    for t in sorted({t for t, _ in c}): print(t, 'running', c[t, 'S'], 'waiting', c[t, 'W'])
    raise SystemExit
I.sort(); base = [x[0] for x in I]; syms = {}
def table(rows): return [y[0] for y in rows], [y[1] for y in rows]
for x in o.l:
    n, f = x.split('=', 1)
    syms[n] = table([(int(w[0], 16), w[2].lstrip('_')) for w in (l.split(None, 2) for l in subprocess.run(['llvm-nm', '-n', '--defined-only', f],
        capture_output=True, text=True).stdout.splitlines()) if len(w) == 3 and w[1] in 'tT'])
cache = table(sorted((int(l.split()[0].rstrip(':'), 16), l.split(None, 1)[1].strip()) for l in open(o.q) if l.startswith('0x') and len(l.split()) > 1)) if o.q else ([], [])
memo = {}
def name(h):
    if h not in memo:
        pc = int(h, 16); i = bisect.bisect_right(base, pc) - 1; r = h
        if i >= 0:
            b, im = I[i]; r = im + '+' + hex(pc - b)
            if im in syms:
                k = bisect.bisect_right(syms[im][0], pc - b) - 1
                if k >= 0: r = syms[im][1][k]
            elif cache[0]:
                k = bisect.bisect_right(cache[0], pc - slide) - 1
                if k >= 0 and pc - slide - cache[0][k] < 0x4000: r = cache[1][k]
        memo[h] = r
    return memo[h]
def path(s):
    n = [name(s[0])] + [name(x) for x in s[2:]]; n.reverse()
    for i, x in enumerate(n):
        if o.u and o.u in x: n = n[i:]; break
    else:
        if o.u: n = n[-2:]
    return ' > '.join(x.replace('__ZN2CA', '').replace('__ZL', '')[:44] for x in n[:o.d])
last = None
for t, k, th, s in S:
    if th != o.thread or t < o.a or t > o.b: continue
    p = path(s); w = 'waits' if k == 'W' else 'runs '
    if last and last[1:] == [w, p]: end = t; count += 1; continue
    if last: print('%9.1f %6.1f ms %4d %s %s' % (last[0], t - last[0], count, last[1], last[2][:o.w]))
    last = [t, w, p]; count = 1
if last: print('%9.1f %13s %s %s' % (last[0], '', last[1], last[2][:o.w]))
