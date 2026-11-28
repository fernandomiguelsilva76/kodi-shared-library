#!/usr/bin/env python3
"""Draws the add-on icon (512x512 PNG) with no dependencies: two screens sharing one library,
plus a green shield for the safeguards. Run: python tools/make_icon.py"""
import math
import os
import struct
import zlib

SIZE = 512
SS = 3  # supersampling for smooth edges
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUTPUTS = [os.path.join(ROOT, 'addon', 'service.sharedlibrary', 'resources', 'icon.png'),
           os.path.join(ROOT, 'addon', 'repository.kodisharedlibrary', 'icon.png')]

TOP, BOTTOM = (18, 53, 91), (14, 124, 134)
WHITE = (255, 255, 255)
SCREEN = (24, 70, 110)
GREEN = (39, 174, 96)


def in_round_rect(x, y, x0, y0, x1, y1, r):
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def in_triangle(x, y, a, b, c):
    def side(p, q):
        return (x - q[0]) * (p[1] - q[1]) - (p[0] - q[0]) * (y - q[1])
    d1, d2, d3 = side(a, b), side(b, c), side(c, a)
    neg = d1 < 0 or d2 < 0 or d3 < 0
    pos = d1 > 0 or d2 > 0 or d3 > 0
    return not (neg and pos)


def near_segment(x, y, a, b, w):
    ax, ay = a
    bx, by = b
    dx, dy = bx - ax, by - ay
    t = max(0.0, min(1.0, ((x - ax) * dx + (y - ay) * dy) / float(dx * dx + dy * dy)))
    px, py = ax + t * dx, ay + t * dy
    return (x - px) ** 2 + (y - py) ** 2 <= (w / 2.0) ** 2


def blend(base, color, alpha):
    return tuple(base[i] + (color[i] - base[i]) * alpha for i in range(3))


def sample(x, y):
    t = y / SIZE
    c = tuple(TOP[i] + (BOTTOM[i] - TOP[i]) * t for i in range(3))
    # back screen (the other TV)
    if in_round_rect(x, y, 86, 104, 356, 272, 20):
        c = blend(c, WHITE, 0.30)
        if in_round_rect(x, y, 100, 118, 342, 258, 10):
            c = blend(c, SCREEN, 0.35)
    # front screen
    if in_round_rect(x, y, 140, 160, 420, 336, 22):
        c = WHITE
        if in_round_rect(x, y, 156, 176, 404, 320, 12):
            c = blend(SCREEN, (30, 110, 150), (y - 176) / 144.0)
            if in_triangle(x, y, (255, 206), (255, 290), (322, 248)):
                c = WHITE
    # stand
    if in_round_rect(x, y, 262, 336, 298, 362, 4) or in_round_rect(x, y, 222, 358, 338, 374, 8):
        c = WHITE
    # shield badge (safeguards)
    cx, cy, r = 396, 400, 78
    d2 = (x - cx) ** 2 + (y - cy) ** 2
    if d2 <= r * r:
        c = WHITE
        if d2 <= (r - 10) ** 2:
            c = GREEN
            if near_segment(x, y, (360, 402), (386, 428), 18) or near_segment(x, y, (386, 428), (434, 374), 18):
                c = WHITE
    return c


def render():
    rows = []
    step = 1.0 / SS
    offsets = [(i + 0.5) * step for i in range(SS)]
    n = float(SS * SS)
    for py in range(SIZE):
        row = bytearray([0])  # filter type 0
        for px in range(SIZE):
            r = g = b = 0.0
            for oy in offsets:
                for ox in offsets:
                    cr, cg, cb = sample(px + ox, py + oy)
                    r += cr
                    g += cg
                    b += cb
            row += bytes((int(round(r / n)), int(round(g / n)), int(round(b / n))))
        rows.append(bytes(row))
    return b''.join(rows)


def write_png(path, raw):
    def chunk(tag, data):
        return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff)
    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', SIZE, SIZE, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 9))
    png += chunk(b'IEND', b'')
    with open(path, 'wb') as f:
        f.write(png)


if __name__ == '__main__':
    raw = render()
    for out in OUTPUTS:
        write_png(out, raw)
        print('wrote', out)
