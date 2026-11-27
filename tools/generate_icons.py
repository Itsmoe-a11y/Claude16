#!/usr/bin/env python3
"""
Generates the Claude16 iOS AppIcon asset catalog and LaunchStarburst imageset
from the official Anthropic Claude starburst SVG path, using pure Python stdlib.
"""
import json
import os
import re
import struct
import zlib

# Official Claude starburst SVG path (normalized around 0..31.6)
STARBURST_D = (
    "m6.2 21.02 6.22-3.49.1-.3-.1-.18h-.3L11.06 17l-3.55-.1-3.08-.12-2.99-.16"
    "-.75-.16-.7-.93.07-.46.63-.43.9.08 2 .14 3.01.2 2.17.13 3.23.34h.51l.07-.2"
    "-.17-.14-.14-.12-3.1-2.11-3.37-2.22-1.76-1.28-.94-.65-.48-.6-.2-1.34.85-.95"
    "L4.44 6l.3.08 1.17.9 2.51 1.95 3.28 2.41.48.4.2-.13.02-.1-.22-.36-1.78-3.21"
    "-1.9-3.29-.85-1.36-.22-.8a3.7 3.7 0 0 1-.14-.97L8.27.17 8.82 0l1.31.17.55.48"
    ".82 1.87 1.31 2.93 2.05 4 .6 1.19.33 1.09.12.33h.2v-.19l.17-2.25.3-2.76.32-3.55"
    ".1-1 .5-1.2.98-.65.77.36.64.9-.09.6-.38 2.44-.73 3.81-.48 2.57h.27l.33-.33"
    " 1.3-1.71 2.17-2.73.95-1.08 1.13-1.18.72-.58h1.37l.99 1.5-.45 1.53-1.4 1.78"
    "-1.16 1.5-1.67 2.23-1.03 1.8.1.15.24-.02 3.76-.81 2.03-.37 2.43-.4 1.1.5"
    ".11.52-.42 1.06-2.6.64-3.04.61-4.53 1.07-.05.04.06.09 2.04.18.87.05h2.14"
    "l3.98.3 1.04.68.61.84-.1.65-1.6.81-2.16-.5-5.04-1.2-1.72-.44h-.24v.15l1.43 1.4"
    " 2.65 2.38 3.3 3.08.17.76-.43.6-.44-.06-2.9-2.19-1.13-.98-2.53-2.14h-.17v.22"
    "l.58.86 3.1 4.64.15 1.43-.23.46-.8.28-.87-.16-1.83-2.55-1.86-2.85-1.5-2.57"
    "-.19.12-.9 9.55-.4.49-.96.36-.8-.6-.43-.98.43-1.95.51-2.54.41-2 .38-2.51"
    ".23-.84-.02-.06-.19.04-1.88 2.58-2.87 3.89-2.28 2.42-.54.22-.94-.49.08-.87"
    ".53-.77 3.15-4 1.9-2.49 1.21-1.43v-.2h-.08l-8.35 5.44-1.48.19-.65-.6.08-.99"
    ".31-.32 2.51-1.72Z"
)

def parse_svg_polygon(d_str):
    tokens = re.findall(r'[a-zA-Z]|[-+]?(?:\d*\.\d+|\d+)', d_str)
    idx = 0
    cmd = None
    cx, cy = 0.0, 0.0
    sx, sy = 0.0, 0.0
    pts = []

    def next_num():
        nonlocal idx
        v = float(tokens[idx])
        idx += 1
        return v

    while idx < len(tokens):
        if tokens[idx].isalpha():
            cmd = tokens[idx]
            idx += 1
        if cmd in ('M', 'm'):
            x, y = next_num(), next_num()
            if cmd == 'm':
                x += cx
                y += cy
            cx, cy = x, y
            sx, sy = x, y
            pts.append((cx, cy))
            cmd = 'L' if cmd == 'M' else 'l'
        elif cmd in ('L', 'l'):
            x, y = next_num(), next_num()
            if cmd == 'l':
                x += cx
                y += cy
            cx, cy = x, y
            pts.append((cx, cy))
        elif cmd in ('H', 'h'):
            x = next_num()
            if cmd == 'h':
                x += cx
            cx = x
            pts.append((cx, cy))
        elif cmd in ('V', 'v'):
            y = next_num()
            if cmd == 'v':
                y += cy
            cy = y
            pts.append((cx, cy))
        elif cmd in ('A', 'a'):
            _, _, _, _, _, x, y = [next_num() for _ in range(7)]
            if cmd == 'a':
                x += cx
                y += cy
            cx, cy = x, y
            pts.append((cx, cy))
        elif cmd in ('Z', 'z'):
            cx, cy = sx, sy
            cmd = None
        else:
            raise ValueError(f"Unsupported SVG command {cmd}")

    min_x = min(p[0] for p in pts)
    max_x = max(p[0] for p in pts)
    min_y = min(p[1] for p in pts)
    max_y = max(p[1] for p in pts)
    span = max(max_x - min_x, max_y - min_y)
    # Normalize to [0, 1] centered cleanly
    ox = (span - (max_x - min_x)) * 0.5 - min_x
    oy = (span - (max_y - min_y)) * 0.5 - min_y
    return [((x + ox) / span, (y + oy) / span) for x, y in pts]

def build_edge_table(poly, scale, offset_x, offset_y):
    n = len(poly)
    edges = []
    for i in range(n):
        x0, y0 = poly[i]
        x1, y1 = poly[(i + 1) % n]
        sx0, sy0 = x0 * scale + offset_x, y0 * scale + offset_y
        sx1, sy1 = x1 * scale + offset_x, y1 * scale + offset_y
        if sy0 == sy1:
            continue
        if sy0 > sy1:
            sx0, sy0, sx1, sy1 = sx1, sy1, sx0, sy0
        edges.append((sy0, sy1, sx0, (sx1 - sx0) / (sy1 - sy0)))
    return edges

def rasterize_alpha(w, h, poly, pad_frac, ss=4):
    """Return a float coverage array [0..1] of size w*h using ss x ss supersampling."""
    scale = min(w, h) * (1.0 - 2.0 * pad_frac)
    ox = (w - scale) * 0.5
    oy = (h - scale) * 0.5
    edges = build_edge_table(poly, scale, ox, oy)

    # Precompute sub-row scanline intersections
    sub_h = h * ss
    inv_ss = 1.0 / ss
    cov = [0.0] * (w * h)
    norm = 1.0 / (ss * ss)

    for sy_idx in range(sub_h):
        py = (sy_idx + 0.5) * inv_ss
        xs = []
        for y0, y1, x0, inv_slope in edges:
            if y0 <= py < y1:
                xs.append(x0 + (py - y0) * inv_slope)
        if not xs:
            continue
        xs.sort()
        y_pix = sy_idx // ss
        row_off = y_pix * w
        for k in range(0, len(xs) - 1, 2):
            x_start = xs[k] * ss
            x_end = xs[k + 1] * ss
            sx_start = max(0, int(x_start + 0.5))
            sx_end = min(w * ss, int(x_end + 0.5))
            for sx_idx in range(sx_start, sx_end):
                cov[row_off + (sx_idx // ss)] += norm
    return cov

def write_png(w, h, rgba_bytes, out_path):
    raw = bytearray()
    row_len = w * 4
    for y in range(h):
        raw.append(0)
        raw.extend(rgba_bytes[y * row_len:(y + 1) * row_len])

    def chunk(tag, data):
        return (
            struct.pack('>I', len(data))
            + tag
            + data
            + struct.pack('>I', zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    png = (
        b'\x89PNG\r\n\x1a\n'
        + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0))
        + chunk(b'IDAT', zlib.compress(bytes(raw), 6))
        + chunk(b'IEND', b'')
    )
    with open(out_path, 'wb') as f:
        f.write(png)

def render_app_icon(w, h, poly, out_path):
    cov = rasterize_alpha(w, h, poly, pad_frac=0.145, ss=4 if w <= 256 else 2)
    px = bytearray(w * h * 4)
    for y in range(h):
        ny = y / max(1, h - 1)
        # Exact vertical gradient sampled from official Claude AppIcon76x76@2x~ipad.png (#D97757 -> #DB6843)
        br = int(217 * (1 - ny) + 219 * ny)
        bg = int(119 * (1 - ny) + 104 * ny)
        bb = int(87  * (1 - ny) + 67  * ny)
        for x in range(w):
            idx = y * w + x
            a = cov[idx]
            if a <= 0.0:
                r, g, b = br, bg, bb
            elif a >= 1.0:
                # Official warm parchment starburst (#FAF9F5)
                r, g, b = 250, 249, 245
            else:
                r = int(br * (1.0 - a) + 250 * a)
                g = int(bg * (1.0 - a) + 249 * a)
                b = int(bb * (1.0 - a) + 245 * a)
            off = idx * 4
            px[off] = r
            px[off + 1] = g
            px[off + 2] = b
            px[off + 3] = 255
    write_png(w, h, px, out_path)

def render_starburst_transparent(w, h, poly, out_path):
    cov = rasterize_alpha(w, h, poly, pad_frac=0.06, ss=4)
    px = bytearray(w * h * 4)
    for i, a in enumerate(cov):
        off = i * 4
        # Official #D97757 terracotta
        px[off] = 217
        px[off + 1] = 119
        px[off + 2] = 87
        px[off + 3] = max(0, min(255, int(a * 255 + 0.5)))
    write_png(w, h, px, out_path)

def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    root_dir = os.path.abspath(os.path.join(script_dir, ".."))
    poly = parse_svg_polygon(STARBURST_D)

    # 1. AppIcon.appiconset
    appicon_dir = os.path.join(root_dir, "Resources", "Assets.xcassets", "AppIcon.appiconset")
    os.makedirs(appicon_dir, exist_ok=True)
    sizes = {
        'icon-20.png': (20, 20),
        'icon-20@2x.png': (40, 40),
        'icon-20@3x.png': (60, 60),
        'icon-29.png': (29, 29),
        'icon-29@2x.png': (58, 58),
        'icon-29@3x.png': (87, 87),
        'icon-40.png': (40, 40),
        'icon-40@2x.png': (80, 80),
        'icon-40@3x.png': (120, 120),
        'icon-60@2x.png': (120, 120),
        'icon-60@3x.png': (180, 180),
        'icon-76.png': (76, 76),
        'icon-76@2x.png': (152, 152),
        'icon-83.5@2x.png': (167, 167),
        'icon-1024.png': (1024, 1024),
    }
    for fname, (w, h) in sizes.items():
        render_app_icon(w, h, poly, os.path.join(appicon_dir, fname))

    # 2. LaunchStarburst.imageset
    launch_dir = os.path.join(root_dir, "Resources", "Assets.xcassets", "LaunchStarburst.imageset")
    os.makedirs(launch_dir, exist_ok=True)
    render_starburst_transparent(64, 64, poly, os.path.join(launch_dir, "starburst@1x.png"))
    render_starburst_transparent(128, 128, poly, os.path.join(launch_dir, "starburst@2x.png"))
    render_starburst_transparent(192, 192, poly, os.path.join(launch_dir, "starburst@3x.png"))

    print(f"Generated {len(sizes)} AppIcons and 3 LaunchStarburst PNGs.")

if __name__ == "__main__":
    main()
