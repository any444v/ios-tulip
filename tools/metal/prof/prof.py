#!/usr/bin/env python3
"""prof.py STACKS [-l NAME=FILE ...] [-n ROWS] [-r FUNCTION]: tables from lvprof's output.
-l: an unstripped image for the functions of the loaded image NAME (libOSMesa.8.dylib=..., LVMetal=...).
-r: only the samples with FUNCTION in their stack, and what is below it.
Percent of ONE processor core (samples over rounds)."""
import argparse, bisect, collections, os, subprocess
a = argparse.ArgumentParser(); a.add_argument('file'); a.add_argument('-l', action='append', default=[])
a.add_argument('-n', type=int, default=30); a.add_argument('-r'); a.add_argument('-q', help='symbols of the shared cache: "ADDRESS NAME" lines')
a.add_argument('-k', action='store_true', help='callers of the kernel (samples in a system call by who made it)')
a.add_argument('-w', action='store_true', help='waiting threads too (lvprof with THREAD)')
o = a.parse_args()
S, I, R, slide = [], [], None, 0
for l in open(o.file, errors='replace'):
    w = l.split()
    if not w: continue
    if w[0] == 'S' or (w[0] == 'W' and o.w): S.append((w[1], [int(x, 16) for x in w[2:]]))
    elif w[0] == 'I': I.append((int(w[1], 16), ' '.join(w[2:])))
    elif w[0] == 'R': R = (int(w[1]), int(w[2]), int(w[3]), float(w[4]))
    elif w[0] == 'C': slide = int(w[1], 16)
I.sort(); base = [x[0] for x in I]
syms = {}
for x in o.l:
    n, f = x.split('=', 1); t = []
    for l in subprocess.run(['llvm-nm', '-n', '--defined-only', f], capture_output=True, text=True).stdout.splitlines():
        w = l.split(None, 2)
        if len(w) == 3 and w[1] in 'tT': t.append((int(w[0], 16), w[2].lstrip('_')))
    syms[n] = ([y[0] for y in t], [y[1] for y in t])
cache = ([], [])
if o.q:
    t = sorted((int(l.split()[0].rstrip(':'), 16), l.split(None, 1)[1].strip()) for l in open(o.q) if l.startswith('0x') and len(l.split()) > 1)
    cache = ([y[0] for y in t], [y[1] for y in t])
memo = {}
def name(pc):
    if pc in memo: return memo[pc]
    i = bisect.bisect_right(base, pc) - 1
    if i < 0: r = ('?', hex(pc))
    else:
        b, p = I[i]; im = os.path.basename(p); r = (im, im + '+' + hex(pc - b))
        if im in syms:
            k = bisect.bisect_right(syms[im][0], pc - b) - 1
            if k >= 0: r = (im, syms[im][1][k])
        elif cache[0] and pc - slide >= cache[0][0]:
            k = bisect.bisect_right(cache[0], pc - slide) - 1
            if pc - slide - cache[0][k] < 0x4000: r = (im, cache[1][k])
    memo[pc] = r
    return r
def stack(s):          # leaf first; the link register only when the frame does not hold it (a leaf function without a frame)
    pc, lr, f = s[0], s[1], s[2:]
    r = [name(pc)]
    if lr and (not f or name(lr - 4) != name(f[0] - 4)) and name(lr - 4) != r[0]: r.append(name(lr - 4))
    return r + [name(x - 4) for x in f]
rounds = R[0]; T = lambda n: 100.0 * n / rounds
print('%d rounds in %.1f s, %d late; %d samples = %.1f %% of one core' % (rounds, R[3], R[1], len(S), T(len(S))))
St = [(t, stack(s)) for t, s in S]
if o.r:
    St = [(t, s[:max(i for i, x in enumerate(s) if o.r in x[1]) + 1]) for t, s in St if any(o.r in x[1] for x in s)]
    print('with %s: %.1f %%' % (o.r, T(len(St))))
def table(title, c, n):
    print('\n' + title)
    for k, v in c.most_common(n): print('%6.2f  %s' % (T(v), k if isinstance(k, str) else '%-26s %s' % k))
table('by image', collections.Counter(s[0][0] for _, s in St), 12)
table('self', collections.Counter(s[0] for _, s in St), o.n)
table('with what they call', collections.Counter(x for _, s in St for x in set(s)), o.n)
if o.k:
    table('system calls by caller', collections.Counter(' < '.join(x[1] for x in s[:5]) for _, s in St if s[0][0] == 'libsystem_kernel.dylib'), o.n)
