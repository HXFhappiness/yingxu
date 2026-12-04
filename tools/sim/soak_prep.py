#!/usr/bin/env python3
# soak_prep.py — P7-g2 long-stream test asset builder.
#
# Parses each YXV2 segment (frame count, KEY/DELTA, per-frame byte offset,
# changed blocks, sha256, sectors), generates per-segment goldens with
# gen_golden.py, concatenates them in playback order, and builds the disk
# image with mk_vqdisk.py. Prints one JSON object with everything needed by
# the soak TB (byte offsets, expected cp deliveries, byte sums).
import argparse, hashlib, json, os, struct, subprocess, sys
from math import ceil

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
GEN = os.path.join(ROOT, 'tools', 'sim', 'gen_golden.py')
MKD = os.path.join(ROOT, 'tools', 'mk_vqdisk.py')


def parse(path):
    d = open(path, 'rb').read()
    assert d[:4] == b'YXV2', path
    w, h, fps, _, cbn = struct.unpack('<HHBHH', d[7:16])
    nf = struct.unpack('<H', d[12:14])[0]
    nb = (w // 4) * (h // 4)
    ib = 2 if cbn > 256 else 1
    mb = (nb + 7) // 8
    o = 20 + cbn * 32
    frames = []
    cp = 0
    keys = []
    for f in range(nf):
        st = o
        kind = d[o]
        ch = d[o + 1] | d[o + 2] << 8 | d[o + 3] << 16
        o += 5
        if kind == 0:
            o += nb * ib
            keys.append(f)
        else:
            assert kind == 1, (path, f, kind)
            o += mb + ch * ib
            cp += nb - ch
        frames.append({'f': f, 'kind': 'KEY' if kind == 0 else 'DELTA',
                       'changed': ch, 'off': st, 'len': o - st})
    assert o == len(d), ('stream not exhausted', path, o, len(d))
    return {
        'path': path, 'name': os.path.splitext(os.path.basename(path))[0],
        'w': w, 'h': h, 'fps': fps, 'cb': cbn, 'frames': nf,
        'bytes': len(d), 'sectors': ceil(len(d) / 512),
        'sha256': hashlib.sha256(d).hexdigest(),
        'keys': keys, 'deltas': nf - len(keys), 'cp': cp,
        'frame_off': [fr['off'] for fr in frames],
        'frame_kind': [fr['kind'] for fr in frames],
    }


def gen(stream, outdir):
    os.makedirs(outdir, exist_ok=True)
    subprocess.check_call([sys.executable, '-I', GEN, stream, outdir])


def cat(parts, out):
    with open(out, 'wb') as w:
        for p in parts:
            with open(p, 'rb') as r:
                while True:
                    b = r.read(1 << 20)
                    if not b:
                        break
                    w.write(b)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tag', required=True)
    ap.add_argument('--disk', nargs='+', required=True,
                    help='segment files in directory-entry order')
    ap.add_argument('--play', nargs='+', required=True,
                    help='segment files in expected playback order')
    ap.add_argument('--disk-out', required=True)
    ap.add_argument('--golden-dir', required=True)
    a = ap.parse_args()

    segs = {os.path.abspath(p): parse(p) for p in set(a.disk + a.play)}
    assert len({s['w'] for s in segs.values()}) == 1
    assert len({s['h'] for s in segs.values()}) == 1

    gdir = os.path.abspath(a.golden_dir)
    os.makedirs(gdir, exist_ok=True)
    for p, s in segs.items():
        gd = os.path.join(gdir, 'seg_' + s['name'])
        gen(p, gd)
        s['golden_dir'] = gd

    idx_parts = [os.path.join(segs[os.path.abspath(p)]['golden_dir'], 'idx.mem')
                 for p in a.play]
    fb_parts = [os.path.join(segs[os.path.abspath(p)]['golden_dir'], 'fb.mem')
                for p in a.play]
    idx_out = os.path.join(gdir, 'idx.mem')
    fb_out = os.path.join(gdir, 'fb.mem')
    cat(idx_parts, idx_out)
    cat(fb_parts, fb_out)

    round_frames = sum(segs[os.path.abspath(p)]['frames'] for p in a.play)
    round_bytes = sum(segs[os.path.abspath(p)]['bytes'] for p in a.play)
    round_cp = sum(segs[os.path.abspath(p)]['cp'] for p in a.play)

    # Build the disk image from the directory-entry order.
    os.makedirs(os.path.dirname(os.path.abspath(a.disk_out)), exist_ok=True)
    subprocess.check_call([sys.executable, '-I', MKD, '-o', a.disk_out] + a.disk)

    info = {
        'tag': a.tag,
        'disk_order': [os.path.basename(p) for p in a.disk],
        'play_order': [os.path.basename(p) for p in a.play],
        'segments': [segs[os.path.abspath(p)] for p in a.disk],
        'round_frames': round_frames,
        'round_bytes': round_bytes,
        'round_cp': round_cp,
        'golden_idx': idx_out,
        'golden_fb': fb_out,
        'disk': os.path.abspath(a.disk_out),
    }
    print(json.dumps(info, indent=2))
    with open(os.path.join(gdir, 'manifest.json'), 'w', encoding='utf-8') as f:
        json.dump(info, f, indent=2)


if __name__ == '__main__':
    main()