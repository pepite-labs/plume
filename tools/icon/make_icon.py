#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# © 2026 The Plume authors.
"""Draw Plume's app icon: a white page with a folded corner and a feather, on a rounded square. Run with ``python -I``.

    python -I tools/icon/make_icon.py [--appiconset DIR] [--site DIR]

With no option, writes the PNGs and ``Contents.json`` of ``App/Assets.xcassets/AppIcon.appiconset``. ``--site DIR``
writes ``icon.svg``, ``favicon.png`` (32 px) and ``apple-touch-icon.png`` (180 px, full bleed: iOS rounds it) into
DIR, for the project page; given alone, only the site files are written.

Geometry: Apple's macOS icon grid, a 1024-pt canvas with an 824-pt body (100-pt transparent margins) and a soft shadow
under it. Every outline is made of cubic Bézier curves, sampled here for the PNGs and written as « C » path commands
in the SVG, so both show the same shapes. The PNGs are drawn at 4096 px and scaled down with LANCZOS to each size.

Deterministic: no randomness, no trigonometry, no time stamp in the files; the same Pillow version gives the same
pixels (tools/icon/tests checks a SHA-256 of them). Requires Pillow (tools/corpus/requirements.txt, pinned with
hashes); build-time only, nothing of it ships in Plume.
"""
import argparse
import json
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
DEFAULT_APPICONSET = os.path.join(REPO, "App", "Assets.xcassets", "AppIcon.appiconset")

GRID = 1024          # the design canvas, in points
SUPERSAMPLE = 4      # drawn at 4096 px
CANVAS = GRID * SUPERSAMPLE
SAMPLES = 48         # points per Bézier segment at 4096 px

# The AppIcon sizes of a macOS asset catalog: (point size, scale).
APPICON_SIZES = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
FAVICON_PIXELS = 32
TOUCH_ICON_PIXELS = 180

# --- Geometry, in points of the 1024 grid ----------------------------------------------------------------------------

BODY = (100.0, 100.0, 924.0, 924.0)      # left, top, right, bottom: 824 pt
BODY_RADIUS = 185.0                       # about 22.5 % of the body, as Apple's template
KAPPA = 0.5522847498                      # cubic Bézier approximation of a quarter circle

SHADOW_OFFSET = 12.0                      # pt, downwards
SHADOW_BLUR = 14.0                        # pt, Gaussian radius
SHADOW_ALPHA = 0.30

TOP = (128, 182, 212)                     # body gradient, top: calm sky blue
BOTTOM = (46, 98, 150)                    # bottom: deeper blue
PAGE = (255, 255, 255)
PAGE_SHADOW_ALPHA = 0.22
FOLD = (205, 219, 232)                    # the folded-over corner
LINES = (196, 208, 220)                   # the text lines on the page
VANE_DARK = (84, 66, 140)                 # the feather: plum, two tones
VANE_LIGHT = (122, 104, 182)
SHAFT = (240, 236, 250)

PAGE_BOX = (300.0, 222.0, 724.0, 802.0)   # 424 × 580 pt
PAGE_RADIUS = 20.0
FOLD_SIZE = 118.0

# The feather lies across the page from bottom left (quill end) to top right (tip).
FEATHER_BASE = (318.0, 826.0)
FEATHER_TIP = (712.0, 372.0)


def lerp(a, b, t):
    return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)


class Path:
    """A closed outline: a start point, then lines and cubic Bézier segments (absolute coordinates, points)."""

    def __init__(self, start):
        self.start = start
        self.segments = []          # ("L", p) or ("C", c1, c2, p)
        self.current = start

    def line(self, p):
        self.segments.append(("L", p))
        self.current = p
        return self

    def curve(self, c1, c2, p):
        self.segments.append(("C", c1, c2, p))
        self.current = p
        return self

    def corner(self, corner, end, radius):
        """A rounded corner from the current point (`radius` before `corner`) to `end` (`radius` after it)."""
        start = self.current
        c1 = lerp(start, corner, KAPPA)
        c2 = lerp(end, corner, KAPPA)
        return self.curve(c1, c2, end)

    def transformed(self, f):
        path = Path(f(self.start))
        for segment in self.segments:
            if segment[0] == "L":
                path.line(f(segment[1]))
            else:
                path.curve(f(segment[1]), f(segment[2]), f(segment[3]))
        return path

    def points(self, scale):
        """The outline sampled as a polygon, in pixels (`scale` pixels per point)."""
        out = [(self.start[0] * scale, self.start[1] * scale)]
        previous = self.start
        for segment in self.segments:
            if segment[0] == "L":
                p = segment[1]
                out.append((p[0] * scale, p[1] * scale))
            else:
                _, c1, c2, p = segment
                for i in range(1, SAMPLES + 1):
                    t = i / SAMPLES
                    u = 1.0 - t
                    a, b, c, d = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
                    x = a * previous[0] + b * c1[0] + c * c2[0] + d * p[0]
                    y = a * previous[1] + b * c1[1] + c * c2[1] + d * p[1]
                    out.append((x * scale, y * scale))
            previous = segment[-1]
        return out

    def svg(self):
        def f(p):
            return f"{p[0]:.2f} {p[1]:.2f}"
        parts = [f"M{f(self.start)}"]
        for segment in self.segments:
            if segment[0] == "L":
                parts.append(f"L{f(segment[1])}")
            else:
                parts.append(f"C{f(segment[1])} {f(segment[2])} {f(segment[3])}")
        parts.append("Z")
        return " ".join(parts)


def rounded_rect(box, radius):
    left, top, right, bottom = box
    path = Path((left + radius, top))
    path.line((right - radius, top)).corner((right, top), (right, top + radius), radius)
    path.line((right, bottom - radius)).corner((right, bottom), (right - radius, bottom), radius)
    path.line((left + radius, bottom)).corner((left, bottom), (left, bottom - radius), radius)
    path.line((left, top + radius)).corner((left, top), (left + radius, top), radius)
    return path


def page_outline():
    """The page with its top-right corner cut off along the fold (the other three corners rounded)."""
    left, top, right, bottom = PAGE_BOX
    r = PAGE_RADIUS
    path = Path((left + r, top))
    path.line((right - FOLD_SIZE, top))
    path.line((right, top + FOLD_SIZE))
    path.line((right, bottom - r)).corner((right, bottom), (right - r, bottom), r)
    path.line((left + r, bottom)).corner((left, bottom), (left, bottom - r), r)
    path.line((left, top + r)).corner((left, top), (left + r, top), r)
    return path


def fold_outline():
    """The folded-over corner: a triangle under the cut, its inner corner slightly rounded."""
    left, top, right, bottom = PAGE_BOX
    x, y = right - FOLD_SIZE, top + FOLD_SIZE
    r = 14.0
    path = Path((x, top))
    path.line((x, y - r)).corner((x, y), (x + r, y), r)
    path.line((right, y))
    return path


def text_lines():
    """Four short rounded bars on the upper part of the page, read as lines of text at large sizes."""
    left = PAGE_BOX[0] + 52
    widths = [196.0, 250.0, 226.0, 150.0]
    paths = []
    for i, width in enumerate(widths):
        y = PAGE_BOX[1] + 70 + i * 52
        paths.append(rounded_rect((left, y, left + width, y + 18), 9.0))
    return paths


def feather_frame():
    """Maps feather coordinates (u along the axis from the quill end, v across it) to points of the grid."""
    dx, dy = FEATHER_TIP[0] - FEATHER_BASE[0], FEATHER_TIP[1] - FEATHER_BASE[1]
    length = math.sqrt(dx * dx + dy * dy)
    ux, uy = dx / length, dy / length          # along
    vx, vy = -uy, ux                           # across (to the right of the direction of travel)

    def to_grid(p):
        u, v = p
        return (FEATHER_BASE[0] + u * ux + v * vx, FEATHER_BASE[1] + u * uy + v * vy)
    return length, to_grid


def feather_paths():
    """The two halves of the vane (dark and light, with one notch each) and the shaft, as grid paths."""
    length, to_grid = feather_frame()
    L = length
    start = 0.17 * L        # where the vane begins along the quill

    # One half of the vane, on the side `side` (+1 or -1) of the axis, with its widest point near 40 %.
    def half(width, notch_at, side):
        s = side
        p = Path((start, 0.0))
        p.curve((start + 0.04 * L, s * width * 0.75), (0.26 * L, s * width), (notch_at, s * width * 0.98))
        # The notch: a small cut towards the axis, as feathers split between barbs.
        p.line((notch_at + 0.025 * L, s * width * 0.62))
        p.line((notch_at + 0.045 * L, s * width * 0.93))
        p.curve((0.72 * L, s * width * 0.82), (0.93 * L, s * width * 0.40), (L, 0.0))
        p.line((start, 0.0))
        return p.transformed(to_grid)

    dark = half(66.0, 0.47 * L, -1)
    light = half(52.0, 0.58 * L, +1)

    # The shaft: a thin tapering spine from the quill end to near the tip.
    w0, w1 = 7.0, 2.0
    shaft = Path((0.0, -w0))
    shaft.curve((0.3 * L, -w0), (0.7 * L, -w1 * 1.5), (0.94 * L, -w1))
    shaft.line((0.94 * L, w1))
    shaft.curve((0.7 * L, w1 * 1.5), (0.3 * L, w0), (0.0, w0))
    shaft.corner((-w0, w0), (-w0, 0.0), w0)
    shaft.corner((-w0, -w0), (0.0, -w0), w0)
    return dark, light, shaft.transformed(to_grid)


# --- Raster ----------------------------------------------------------------------------------------------------------

def mask(paths, size, transform):
    image = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(image)
    for path in paths:
        draw.polygon(path.transformed(transform).points(size / GRID), fill=255)
    return image


def solid(colour, alpha_mask):
    layer = Image.new("RGBA", alpha_mask.size, colour + (0,))
    layer.putalpha(alpha_mask)
    return layer


def scaled_alpha(alpha_mask, factor):
    table = [int(i * factor + 0.5) for i in range(256)]
    return alpha_mask.point(table)


def gradient(size, top_y, bottom_y):
    """A vertical gradient from TOP at `top_y` to BOTTOM at `bottom_y` (pixels), clamped outside."""
    column = Image.new("RGB", (1, size))
    pixels = []
    span = max(bottom_y - top_y, 1.0)
    for y in range(size):
        t = min(max((y + 0.5 - top_y) / span, 0.0), 1.0)
        pixels.append(tuple(int(TOP[i] + (BOTTOM[i] - TOP[i]) * t + 0.5) for i in range(3)))
    column.putdata(pixels)
    return column.resize((size, size), Image.Resampling.NEAREST)


def render_master(full_bleed=False):
    """The icon at 4096 px (RGBA). `full_bleed`: the body fills the whole square, without corners or shadow."""
    size = CANVAS
    scale = size / GRID
    if full_bleed:
        left, top, right, _ = BODY
        k = GRID / (right - left)

        def transform(p):
            return ((p[0] - left) * k, (p[1] - top) * k)
    else:
        def transform(p):
            return p

    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    if full_bleed:
        body_mask = Image.new("L", (size, size), 255)
        top_y, bottom_y = 0.0, float(size)
    else:
        body_mask = mask([rounded_rect(BODY, BODY_RADIUS)], size, transform)
        shadow = Image.new("L", (size, size), 0)
        shadow.paste(body_mask.filter(ImageFilter.GaussianBlur(SHADOW_BLUR * scale)),
                     (0, int(SHADOW_OFFSET * scale)))
        image = Image.alpha_composite(image, solid((0, 0, 0), scaled_alpha(shadow, SHADOW_ALPHA)))
        top_y, bottom_y = BODY[1] * scale, BODY[3] * scale

    body = gradient(size, top_y, bottom_y).convert("RGBA")
    body.putalpha(body_mask)
    image = Image.alpha_composite(image, body)

    k = (GRID / (BODY[2] - BODY[0])) if full_bleed else 1.0
    page_mask = mask([page_outline()], size, transform)
    page_shadow = Image.new("L", (size, size), 0)
    page_shadow.paste(page_mask.filter(ImageFilter.GaussianBlur(10.0 * scale * k)), (0, int(8.0 * scale * k)))
    image = Image.alpha_composite(image, solid((16, 40, 70), scaled_alpha(page_shadow, PAGE_SHADOW_ALPHA)))
    image = Image.alpha_composite(image, solid(PAGE, page_mask))
    image = Image.alpha_composite(image, solid(FOLD, mask([fold_outline()], size, transform)))
    image = Image.alpha_composite(image, solid(LINES, mask(text_lines(), size, transform)))

    dark, light, shaft = feather_paths()
    feather_mask = mask([dark, light, shaft], size, transform)
    feather_shadow = Image.new("L", (size, size), 0)
    feather_shadow.paste(feather_mask.filter(ImageFilter.GaussianBlur(6.0 * scale * k)), (0, int(5.0 * scale * k)))
    image = Image.alpha_composite(image, solid((30, 20, 60), scaled_alpha(feather_shadow, 0.25)))
    image = Image.alpha_composite(image, solid(VANE_DARK, mask([dark], size, transform)))
    image = Image.alpha_composite(image, solid(VANE_LIGHT, mask([light], size, transform)))
    image = Image.alpha_composite(image, solid(SHAFT, mask([shaft], size, transform)))
    return image


def downscale(master, pixels):
    return master.resize((pixels, pixels), Image.Resampling.LANCZOS)


def save_png(image, path):
    # No metadata (no time stamp, no gamma chunk): only the pixels decide the file.
    image.save(path, format="PNG", optimize=False, compress_level=9)


# --- SVG -------------------------------------------------------------------------------------------------------------

def hex_colour(rgb):
    return "#{:02x}{:02x}{:02x}".format(*rgb)


def svg_document():
    """The icon as SVG, same geometry as the PNGs (1024 × 1024 user units)."""
    dark, light, shaft = feather_paths()
    lines = " ".join(path.svg() for path in text_lines())
    s = SHADOW_BLUR   # Pillow's GaussianBlur radius is the standard deviation, as stdDeviation here
    return "\n".join([
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<!-- Plume app icon. © 2026 The Plume authors. GPL-3.0-or-later. Generated by tools/icon/make_icon.py. -->',
        '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">',
        '  <title>Plume</title>',
        '  <defs>',
        f'    <linearGradient id="body" x1="0" y1="{BODY[1]:.0f}" x2="0" y2="{BODY[3]:.0f}" '
        'gradientUnits="userSpaceOnUse">',
        f'      <stop offset="0" stop-color="{hex_colour(TOP)}"/>',
        f'      <stop offset="1" stop-color="{hex_colour(BOTTOM)}"/>',
        '    </linearGradient>',
        '    <filter id="shadow" x="-10%" y="-10%" width="120%" height="125%">',
        f'      <feDropShadow dx="0" dy="{SHADOW_OFFSET:.0f}" stdDeviation="{s:.1f}" flood-color="#000000" '
        f'flood-opacity="{SHADOW_ALPHA:.2f}"/>',
        '    </filter>',
        '    <filter id="page-shadow" x="-10%" y="-10%" width="120%" height="125%">',
        f'      <feDropShadow dx="0" dy="8" stdDeviation="10" flood-color="#10283f" '
        f'flood-opacity="{PAGE_SHADOW_ALPHA:.2f}"/>',
        '    </filter>',
        '    <filter id="feather-shadow" x="-10%" y="-10%" width="120%" height="125%">',
        '      <feDropShadow dx="0" dy="5" stdDeviation="6" flood-color="#1e143c" flood-opacity="0.25"/>',
        '    </filter>',
        '  </defs>',
        f'  <path d="{rounded_rect(BODY, BODY_RADIUS).svg()}" fill="url(#body)" filter="url(#shadow)"/>',
        f'  <path d="{page_outline().svg()}" fill="{hex_colour(PAGE)}" filter="url(#page-shadow)"/>',
        f'  <path d="{fold_outline().svg()}" fill="{hex_colour(FOLD)}"/>',
        f'  <path d="{lines}" fill="{hex_colour(LINES)}"/>',
        '  <g filter="url(#feather-shadow)">',
        f'    <path d="{dark.svg()}" fill="{hex_colour(VANE_DARK)}"/>',
        f'    <path d="{light.svg()}" fill="{hex_colour(VANE_LIGHT)}"/>',
        f'    <path d="{shaft.svg()}" fill="{hex_colour(SHAFT)}"/>',
        '  </g>',
        '</svg>',
        '',
    ])


# --- Outputs ---------------------------------------------------------------------------------------------------------

def appicon_filename(points, scale):
    # « -2x », not Apple's usual « @2x »: the asset catalog takes any name, and « …@2x.png » reads as an e-mail
    # address to the publication check (tools/publish/export.py).
    return f"icon_{points}x{points}{'' if scale == 1 else '-2x'}.png"


def contents_json():
    """The asset catalog's Contents.json, in Xcode's formatting."""
    images = [{"filename": appicon_filename(points, scale), "idiom": "mac", "scale": f"{scale}x",
               "size": f"{points}x{points}"} for points, scale in APPICON_SIZES]
    document = {"images": images, "info": {"author": "xcode", "version": 1}}
    return json.dumps(document, indent=2, separators=(",", " : ")) + "\n"


def write_appiconset(folder, master):
    os.makedirs(folder, exist_ok=True)
    written = []
    for points, scale in APPICON_SIZES:
        name = appicon_filename(points, scale)
        save_png(downscale(master, points * scale), os.path.join(folder, name))
        written.append(name)
    with open(os.path.join(folder, "Contents.json"), "w", encoding="utf-8", newline="\n") as handle:
        handle.write(contents_json())
    return written


def write_site(folder, master):
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "icon.svg"), "w", encoding="utf-8", newline="\n") as handle:
        handle.write(svg_document())
    save_png(downscale(master, FAVICON_PIXELS), os.path.join(folder, "favicon.png"))
    # Opaque: iOS draws its own rounded corners and would show transparent pixels as black.
    save_png(downscale(render_master(full_bleed=True).convert("RGB"), TOUCH_ICON_PIXELS),
             os.path.join(folder, "apple-touch-icon.png"))
    return ["icon.svg", "favicon.png", "apple-touch-icon.png"]


def main(argv=None):
    parser = argparse.ArgumentParser(description="Draw Plume's app icon (PNG set, SVG).")
    parser.add_argument("--appiconset", help="folder for the AppIcon PNGs and Contents.json "
                        "(default: App/Assets.xcassets/AppIcon.appiconset, unless only --site is given)")
    parser.add_argument("--site", help="folder for icon.svg, favicon.png and apple-touch-icon.png")
    args = parser.parse_args(argv)
    appiconset = args.appiconset or (None if args.site else DEFAULT_APPICONSET)

    master = render_master()
    if appiconset:
        names = write_appiconset(appiconset, master)
        print(f"{appiconset}: {', '.join(names)}, Contents.json")
    if args.site:
        names = write_site(args.site, master)
        print(f"{args.site}: {', '.join(names)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
