#!/usr/bin/env python3
# mk_vqdisk.py — YXVQ 卡带目录/段镜像生成器（P7-f f1）
#
# 目录布局（1 扇区，512 B）：
#   +0  "YXVQ" | +4 ver=1 | +5 n_entries | +6 ent=32 | +7..31 保留
#   +32 起 15 × 32 B 条目：
#        +0  name[16] (ASCII, 0 填充)
#        +16 start_sector u32 LE（绝对 LBA）
#        +20 sector_count u16 LE = ceil(byte_len/512)
#        +22 flags        u16 LE（F3：bit0 = 默认循环 loop，bit1 = 播完自动下一段 next；
#                                       其余位保留，默认 0）
#        +24 byte_len     u32 LE（预留区扩展：本流精确字节数，播放器据此停发）
#        +28 保留（0）
#   段数据从 LBA base+1 起，每段按 512 B 对齐（尾部 0x00 填充）。
#
# ★ 输出镜像是**相对 LBA base 的**：文件偏移 0 = LBA base。这样镜像只有
#   几百 KB，而不是 1.5 GB 的稀疏文件。写入 SD 卡：
#     dd if=disk.img of=/dev/sdX bs=512 seek=3000000 conv=notrunc
#   （base 默认 3,000,000；工具会打印对应命令。）
#
# 用法：
#   python -I tools/mk_vqdisk.py -o out/vqdisk.img a.yxv2 b.yxv2
#   python -I tools/mk_vqdisk.py -o img --base-lba 3000000 --max-seg 3 a.yxv2 ...
#   python -I tools/mk_vqdisk.py -o img --flags loop,next,0 a.yxv2 b.yxv2 c.yxv2
#   （--flags 支持单个值应用到所有条目，或逗号分隔逐条目；关键字 none/loop/next/loop+next 或 0..3）
#
# 自检：输入 magic "YXV2"、sector_count == ceil(len/512)、条目名可打印、
#       回读镜像后重新解析并与输入逐项比对；297,989 B -> 583 扇区。
import argparse
import os
import struct
import sys

MAGIC = b'YXVQ'
ENT = 32
MAX_ENT = 15
DIR_OFF = 32


def sanitize_name(path):
    stem = os.path.splitext(os.path.basename(path))[0]
    out = bytearray()
    for ch in stem.encode('ascii', 'replace')[:16]:
        out.append(ch if 0x20 <= ch <= 0x7E else ord('_'))
    if not out:
        out = bytearray(b'SEG')
    return bytes(out)


def parse_flag_token(tok):
    t = tok.strip().lower()
    names = {
        'none': 0, 'once': 0, '0': 0,
        'loop': 1, '1': 1,
        'next': 2, '2': 2,
        'loop+next': 3, 'loop_next': 3, 'loop|next': 3,
        'both': 3, '3': 3,
    }
    if t in names:
        return names[t]
    try:
        v = int(t, 0)
    except ValueError:
        raise ValueError('unknown flags token %r' % tok)
    if not (0 <= v <= 3):
        raise ValueError('flags must fit bits 1:0 (0..3), got %r' % tok)
    return v


def main():
    ap = argparse.ArgumentParser(description='Build a YXVQ cartridge image')
    ap.add_argument('-o', '--out', required=True, help='output image path')
    ap.add_argument('--base-lba', type=int, default=3000000,
                    help='absolute LBA of the directory sector (default 3000000)')
    ap.add_argument('--max-seg', type=int, default=MAX_ENT,
                    help='max segment count (<=15)')
    ap.add_argument('--allow-non-yxv2', action='store_true',
                    help='skip the YXV2 magic check (debug only)')
    ap.add_argument('--flags', default=None,
                    help='entry flags: one value for all entries, or comma list '
                         'per entry (none/loop/next/loop+next or 0..3)')
    ap.add_argument('files', nargs='+', help='.yxv2 segment files')
    args = ap.parse_args()

    if not (0 < args.max_seg <= MAX_ENT):
        sys.exit('max-seg must be 1..15')
    files = args.files[:args.max_seg]
    if len(args.files) > args.max_seg:
        print('WARN: %d files given, only first %d used' % (len(args.files), args.max_seg))

    if args.flags is None:
        flag_vals = [0] * len(files)
    else:
        toks = args.flags.split(',')
        try:
            vals = [parse_flag_token(t) for t in toks]
        except ValueError as e:
            sys.exit(str(e))
        if len(vals) == 1:
            flag_vals = vals * len(files)
        elif len(vals) == len(files):
            flag_vals = vals
        else:
            sys.exit('--flags needs 1 value or %d values (one per file), got %d'
                     % (len(files), len(vals)))

    segs = []
    for fn, flg in zip(files, flag_vals):
        d = open(fn, 'rb').read()
        if not args.allow_non_yxv2 and d[:4] != b'YXV2':
            sys.exit('bad magic in %s (want YXV2)' % fn)
        if len(d) == 0:
            sys.exit('empty file: %s' % fn)
        sc = (len(d) + 511) // 512
        segs.append({'path': fn, 'name': sanitize_name(fn), 'data': d,
                     'len': len(d), 'sectors': sc, 'flags': flg})

    # 段数据起点：目录后一扇区；每段 512 对齐、连续排布
    lba = args.base_lba + 1
    for s in segs:
        s['start'] = lba
        lba += s['sectors']

    # ---- 构建目录扇区 ----
    dirsec = bytearray(512)
    dirsec[0:4] = MAGIC
    dirsec[4] = 1
    dirsec[5] = len(segs)
    dirsec[6] = ENT
    for i, s in enumerate(segs):
        o = DIR_OFF + i * ENT
        dirsec[o:o + 16] = s['name'].ljust(16, b'\0')
        struct.pack_into('<I', dirsec, o + 16, s['start'])
        struct.pack_into('<H', dirsec, o + 20, s['sectors'])
        struct.pack_into('<H', dirsec, o + 22, s['flags'])
        struct.pack_into('<I', dirsec, o + 24, s['len'])

    # ---- 数据区（每段 512 对齐，尾部 0x00；0x00 不会触发 'Y' 重启）----
    body = bytearray()
    for s in segs:
        body += s['data']
        body += b'\x00' * (s['sectors'] * 512 - s['len'])

    img = bytes(dirsec) + bytes(body)
    with open(args.out, 'wb') as f:
        f.write(img)

    # ---- 回读自检 ----
    chk = open(args.out, 'rb').read()
    assert chk[:4] == MAGIC, 'readback magic'
    assert chk[5] == len(segs) and chk[6] == ENT, 'readback header'
    for i, s in enumerate(segs):
        o = DIR_OFF + i * ENT
        st, sc, fl, ln = struct.unpack_from('<IHHI', chk, o + 16)
        assert st == s['start'], 'start mismatch seg%d' % i
        assert sc == (s['len'] + 511) // 512, 'sector_count mismatch seg%d' % i
        assert ln == s['len'], 'byte_len mismatch seg%d' % i
        assert fl == s['flags'], 'flags mismatch seg%d' % i
        assert len(chk) >= 512 + (st - args.base_lba - 1) * 512 + sc * 512

    print('=== VQDISK %s ===' % args.out)
    print('base_lba=%d entries=%d image_bytes=%d (%.1f KiB)'
          % (args.base_lba, len(segs), len(img), len(img) / 1024.0))
    print('%-4s %-16s %10s %8s %8s %6s %5s' %
          ('idx', 'name', 'start_lba', 'sectors', 'bytes', 'pad', 'flags'))
    for i, s in enumerate(segs):
        print('%-4d %-16s %10d %8d %8d %6d %5d' %
              (i, s['name'].decode('ascii', 'replace'), s['start'],
               s['sectors'], s['len'], s['sectors'] * 512 - s['len'], s['flags']))
    print('CHECK-OK magic/sector_count/byte_len/flags readback')
    print('write: dd if=%s of=<sd-dev> bs=512 seek=%d conv=notrunc' %
          (args.out, args.base_lba))


if __name__ == '__main__':
    main()