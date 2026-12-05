#!/usr/bin/env python3
# check_soak_golden.py — independent YXV2 index-window decoder vs idx.mem.
# Usage: python -I tools/sim/check_soak_golden.py <stream.yxv2> <idx.mem> [f7 f8]
import struct, sys

stream, idx_path = sys.argv[1], sys.argv[2]
d = open(stream, 'rb').read()
assert d[:4] == b'YXV2'
w, h, fps, _, cbn = struct.unpack('<HHBHH', d[7:16])
nf = struct.unpack('<H', d[12:14])[0]
nb = (w // 4) * (h // 4)
mb = (nb + 7) // 8
ib = 2 if cbn > 256 else 1
o = 20 + cbn * 32
print(f'stream={stream} {w}x{h} fps={fps} frames={nf} cb={cbn} NB={nb} MB={mb} IDXB={ib}')

idx = [0] * nb
wins = []
for f in range(nf):
    kind = d[o]
    ch = d[o+1] | d[o+2] << 8 | d[o+3] << 16
    start = o
    o += 5
    if kind == 0:
        for i in range(nb):
            idx[i] = d[o] | d[o+1] << 8
            o += 2
    else:
        assert kind == 1, (f, kind)
        bitmap = d[o:o+mb]; o += mb
        changed = []
        for b in range(nb):
            if (bitmap[b >> 3] >> (7 - (b & 7))) & 1:
                changed.append(b)
        assert len(changed) == ch, (f, len(changed), ch)
        for b in changed:
            idx[b] = d[o] | d[o+1] << 8
            o += 2
    wins.append((kind, ch, o - start, idx.copy()))
    print(f'f{f} {"KEY" if kind == 0 else "DELTA"} ch={ch} off={start} len={o-start}')

assert o == len(d), (o, len(d))
mem = open(idx_path).read().split()
assert len(mem) >= nf * nb, (len(mem), nf * nb)
for f in range(nf):
    bad = sum(1 for i in range(nb) if int(mem[f*nb+i], 16) != wins[f][3][i])
    print(f'golden frame {f}: mismatch={bad}')

if len(sys.argv) > 3:
    a, b = int(sys.argv[3]), int(sys.argv[4])
    diffs = [i for i in range(nb) if wins[a][3][i] != wins[b][3][i]]
    print(f'f{a} vs f{b}: {len(diffs)} changed indices')
    for i in diffs[:20]:
        print(f'  i={i} f{a}=0x{wins[a][3][i]:03x} f{b}=0x{wins[b][3][i]:03x}')
    for i in [1745, 2064, 2066, 2386, 4297, 4616, 4618, 4938]:
        print(f'  log i={i} f{a}=0x{wins[a][3][i]:03x} f{b}=0x{wins[b][3][i]:03x}')
