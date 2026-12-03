# -*- coding: utf-8 -*-
"""mk_yxv2_test.py — 生成小分辨率 2 帧 YXV2 测试流（P7-e2 A_LOOP 调试用）

与 _mk_ixmin.py 同格式；默认 W=320 H=180 CB=1024：
  f0 KEY   : 所有块 idx=0x123
  f1 DELTA : 50 个块变化（偶数 0x045 / 奇数 0x2AA）
生成后可直接用 tools/sim/gen_golden.py 出金标。

用法：python -I tools/sim/mk_yxv2_test.py out/vp_320x180_2f.yxv2 [W] [H] [CB]
"""
import struct
import sys


def main():
    out_path = sys.argv[1]
    W = int(sys.argv[2]) if len(sys.argv) > 2 else 320
    H = int(sys.argv[3]) if len(sys.argv) > 3 else 180
    CB = int(sys.argv[4]) if len(sys.argv) > 4 else 1024
    assert W % 4 == 0 and H % 4 == 0, 'W/H must be multiples of 4'
    assert W <= 1280 and H <= 720
    BW, BH = W // 4, H // 4
    NB = BW * BH
    MB = (NB + 7) // 8
    IW_MASK = 0x3FF

    hdr = b'YXV2' + bytes([2, 4, 0])
    hdr += struct.pack('<HHBHH', W, H, 24, 2, CB)
    hdr += b'\0' * 4

    book = b''.join(struct.pack('<H', (i * 16 + q) & 0xFFFF)
                    for i in range(CB) for q in range(16))

    # f0 KEY：所有块 0x123
    key = bytes([0]) + struct.pack('<I', NB)[:3] + b'\0'
    key += struct.pack('<%dH' % NB, *([0x123 & IW_MASK] * NB))

    # f1 DELTA：每 72 块改一个，共 50 个
    pairs = []
    for blk in range(0, NB, 72):
        if len(pairs) >= 50:
            break
        pairs.append((blk, 0x045 if (len(pairs) % 2 == 0) else 0x2AA))
    mapb = bytearray(MB)
    idxs = []
    for blk, idx in pairs:
        mapb[blk >> 3] |= 0x80 >> (blk & 7)
        idxs.append(idx)
    delta = bytes([1]) + struct.pack('<I', len(pairs))[:3] + b'\0'
    delta += bytes(mapb) + struct.pack('<%dH' % len(idxs), *idxs)

    data = hdr + book + key + delta
    open(out_path, 'wb').write(data)
    print('WROTE %s  W=%d H=%d NB=%d CB=%d  bytes=%d (KEY=%d DELTA=%d ch=%d)'
          % (out_path, W, H, NB, CB, len(data), len(key), len(delta), len(pairs)))


if __name__ == '__main__':
    main()