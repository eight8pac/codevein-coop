"""frames.py - contact sheets from the frame recorder (12-31; CoopNative frame_rec=1 writes plugins\\frames\\<tag>\\HHMMSS-mmm.bmp).

Usage:
  python -I tools/frames.py <frames folder> [--every N] [--from HHMMSS] [--to HHMMSS] [--cols 4] [--rows 3] [--scale 0.5] [--out prefix]

Writes <prefix>-1.png, <prefix>-2.png ... (default prefix: the folder itself + "-sheet"): a grid of thumbnails, each with its time
above it, oldest first. Standard library only (zlib for the PNG), read-only on the frames. One sheet of 4 x 3 thumbnails is small
enough to look at in one go; --every 2 takes every second frame of a long recording.
"""
import os
import struct
import sys
import zlib

FONT = {  # 3 x 5 glyphs, rows top to bottom
    '0': '111101101101111', '1': '010110010010111', '2': '111001111100111', '3': '111001111001111', '4': '101101111001001',
    '5': '111100111001111', '6': '111100111101111', '7': '111001001001001', '8': '111101111101111', '9': '111101111001111',
    ':': '000010000010000', '.': '000000000000010', '-': '000000111000000', ' ': '000000000000000',
}


def read_bmp(path):
    d = open(path, 'rb').read()
    if d[:2] != b'BM':
        raise ValueError('not a BMP: ' + path)
    off, w, h, bpp = struct.unpack_from('<I', d, 10)[0], struct.unpack_from('<i', d, 18)[0], struct.unpack_from('<i', d, 22)[0], struct.unpack_from('<H', d, 28)[0]
    if bpp != 24:
        raise ValueError('only 24-bit BMPs: ' + path)
    row = (w * 3 + 3) & ~3
    top_down = h < 0
    h = abs(h)
    rows = []
    for y in range(h):
        sy = y if top_down else h - 1 - y
        r = d[off + sy * row: off + sy * row + w * 3]
        rows.append(r)
    return w, h, rows   # rows of BGR bytes, top first


def scaled(w, h, rows, sw, sh):
    out = []
    for y in range(sh):
        r = rows[y * h // sh]
        line = bytearray(sw * 3)
        for x in range(sw):
            sx = (x * w // sw) * 3
            line[x * 3:x * 3 + 3] = bytes((r[sx + 2], r[sx + 1], r[sx]))   # BGR -> RGB
        out.append(line)
    return out


def draw_text(canvas, cw, x0, y0, text, size=2, color=(255, 255, 255)):
    for ci, ch in enumerate(text):
        g = FONT.get(ch, FONT[' '])
        for gy in range(5):
            for gx in range(3):
                if g[gy * 3 + gx] == '1':
                    for dy in range(size):
                        for dx in range(size):
                            x, y = x0 + ci * 4 * size + gx * size + dx, y0 + gy * size + dy
                            if 0 <= y < len(canvas) and 0 <= x < cw:
                                canvas[y][x * 3:x * 3 + 3] = bytes(color)


def write_png(path, w, h, rows):
    raw = b''.join(b'\x00' + bytes(r) for r in rows)
    def chunk(t, data):
        return struct.pack('>I', len(data)) + t + data + struct.pack('>I', zlib.crc32(t + data) & 0xffffffff)
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b'')
    open(path, 'wb').write(png)


def label(name):
    # HHMMSS-mmm.bmp -> HH:MM:SS.mmm
    b = os.path.splitext(name)[0]
    if len(b) >= 10 and b[6] == '-':
        return '%s:%s:%s.%s' % (b[0:2], b[2:4], b[4:6], b[7:10])
    return b


def main():
    a = sys.argv[1:]
    if not a:
        print(__doc__)
        return
    folder = a[0]
    opt = lambda k, d: a[a.index(k) + 1] if k in a else d
    every, cols, rows_n = int(opt('--every', 1)), int(opt('--cols', 4)), int(opt('--rows', 3))
    scale, lo, hi = float(opt('--scale', 0.5)), opt('--from', ''), opt('--to', '')
    prefix = opt('--out', folder.rstrip('\\/') + '-sheet')
    names = sorted(n for n in os.listdir(folder) if n.lower().endswith('.bmp'))
    names = [n for n in names if (not lo or n[:6] >= lo) and (not hi or n[:6] <= hi)][::every]
    if not names:
        print('no frames in', folder)
        return
    w0, h0, _ = read_bmp(os.path.join(folder, names[0]))
    tw, th, lab = int(w0 * scale), int(h0 * scale), 14
    per = cols * rows_n
    sheets = []
    for si in range(0, len(names), per):
        part = names[si:si + per]
        cw, chh = cols * (tw + 4) + 4, rows_n * (th + lab + 4) + 4
        canvas = [bytearray(b'\x28\x28\x28' * cw) for _ in range(chh)]
        for k, n in enumerate(part):
            w, h, rows = read_bmp(os.path.join(folder, n))
            th_rows = scaled(w, h, rows, tw, th)
            cx, cy = 4 + (k % cols) * (tw + 4), 4 + (k // cols) * (th + lab + 4)
            draw_text(canvas, cw, cx + 2, cy + 2, label(n))
            for y, r in enumerate(th_rows):
                canvas[cy + lab + y][cx * 3:(cx + tw) * 3] = r
        out = '%s-%d.png' % (prefix, len(sheets) + 1)
        write_png(out, cw, chh, canvas)
        sheets.append((out, label(part[0]), label(part[-1]), len(part)))
    for s in sheets:
        print('%s: %s .. %s, %d frame(s)' % s)


if __name__ == '__main__':
    main()
