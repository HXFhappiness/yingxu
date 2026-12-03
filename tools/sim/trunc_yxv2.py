# -*- coding: utf-8 -*-
"""trunc_yxv2.py — 截取 .yxv2 前 N 帧并回填 nframe

用途：P7-e2 A_LOOP 需要一个"f0 KEY + f1 DELTA"的短流（A 板反复播这段）。
不改 gen_golden.py（7 入口回归还在用），单独做纯字节截取：
  header 20B + codebook cbn*32B + 前 N 帧原始字节；
  offset 12 的 nframe 改成 N（B 侧 hdr_parse 按 nframe 收帧）。

用法：python -I tools/sim/trunc_yxv2.py in.yxv2 out.yxv2 2
"""
import struct
import sys


def main():
    src, dst, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
    d = open(src, 'rb').read()
    assert d[0:4] == b'YXV2', 'magic'
    W = d[7] | d[8] << 8
    H = d[9] | d[10] << 8
    nf = d[12] | d[13] << 8
    cbn = d[14] | d[15] << 8
    NB = (W // 4) * (H // 4)
    MB = (NB + 7) // 8
    assert 0 < n <= nf, 'n=%d nf=%d' % (n, nf)

    o = 20 + cbn * 32
    for f in range(n):
        kind = d[o]
        ch = d[o + 1] | d[o + 2] << 8 | d[o + 3] << 16
        o += 5
        if kind == 0:
            o += 2 * NB
        else:
            o += MB + 2 * ch
    assert o <= len(d)

    out = bytearray(d[:o])
    struct.pack_into('<H', out, 12, n)
    open(dst, 'wb').write(out)
    print('TRUNC %s -> %s: %d -> %d frames, %d bytes (hdr+cb=%d)'
          % (src, dst, nf, n, len(out), 20 + cbn * 32))


if __name__ == '__main__':
    main()