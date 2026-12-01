#!/usr/bin/env python3
"""Who runs between a launch's tap and its first frame (a console tl around the tap: HOUJI TL C, every CPU's runs with thread and
task; HOUJI TL EV 5, the display's swaps): CPU ms by process and the busiest threads, each CPU's busy share, in windows of the tap
to the first swap and the first swap to +600 ms. The tl's own reader (kernel_task) left out. Usage: launchcpu.py LOG [BOOTLOG]"""
import re, sys, collections
f = sys.argv[1]
L = open(f, 'rb').read().decode('latin-1').splitlines()
base = next((int(m[1]) for m in (re.search(r'HOUJI TL BASE (\d+)', l) for l in L) if m), None)
tap = next((float(m[1]) for m in (re.search(r'GESTURE AT t=([0-9.]+)s', l) for l in L) if m), None)
if tap is None and len(sys.argv) > 2:
    B = open(sys.argv[2], 'rb').read().decode('latin-1').splitlines()
    p = sorted(float(m[1]) - float(x.split()[0]) for x, y in zip(B, B[1:])
               if (m := re.search(r'GESTURE AT t=([0-9.]+)s', y)) and 'DEBUG: gesture tap ' in x)
    echo = next((float(l.split()[0]) for l in L if 'DEBUG: gesture tap 740 2000' in l), None)
    if p and echo is not None:
        tap = echo + p[len(p) // 2]; print('tap inferred from its echo (+-25 ms)')
if base is None or tap is None:
    sys.exit('no tl base or no tap')
t0 = tap * 1e6 - base / 1000
task = {m[1]: m[3] for m in (re.search(r'TL TASK (\w+) (\d+) (\S+)', l) for l in L) if m}
runs = [(int(m[1]), int(m[2]), int(m[3]), int(m[4]), task.get(m[5], m[5][-8:])) for m in
        (re.search(r'TL C (\d) (\d+) (\d+) (\d+) (\w+)', l) for l in L) if m]
sw = sorted(int(m[1]) for m in (re.search(r'TL EV (\d+) 5 ', l) for l in L) if m)
sw = [s for s in sw if s >= t0]
if not sw:
    sys.exit('no swap after the tap')
first = sw[0]
print(f'{f.split("/")[-1]}: first swap +{(first - t0) / 1000:.0f} ms after the tap')
for name, a, b in (('tap -> first swap', t0, first), ('first swap -> +600 ms', first, first + 600000)):
    P = collections.Counter(); T = collections.Counter(); C = collections.Counter()
    for cpu, s, e, tid, tk in runs:
        o = max(0, min(e, b) - max(s, a))
        if o and tk != 'kernel_task':
            P[tk] += o; T[(tk, tid)] += o; C[cpu] += o
    span = (b - a) / 1000
    print(f'  == {name} ({span:.0f} ms): {sum(P.values()) / 1000:.0f} CPU ms in all; per CPU busy % ' +
          ' '.join(f'{k}:{100 * C[k] / (b - a):.0f}' for k in range(8)))
    print('     by process: ' + ', '.join(f'{k} {v / 1000:.0f}' for k, v in P.most_common(14)))
    print('     threads: ' + ', '.join(f'{k[0]}/{k[1]} {v / 1000:.0f}' for k, v in T.most_common(8)))
