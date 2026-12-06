#!/usr/bin/env python3
"""Generate the 1024x1024 app icon (opaque, App Store safe).

Usage:  python scripts/make_icon.py ios/OpenP2P/Resources/Assets.xcassets/AppIcon.appiconset

The mark is a private P2P network: one filled node (this device) linked to
perimeter nodes, inside a faint boundary ring. Colours match the in-app theme.
"""
from __future__ import annotations

import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

SIZE = 1024
BG_TOP = (8, 11, 22)
BG_BOTTOM = (34, 46, 108)
ACCENT = (107, 153, 255)
TEAL = (92, 217, 191)
WHITE = (245, 248, 255)
INK = (11, 16, 32)

CENTER = (512, 512)
SATELLITES = [(248, 252), (776, 288), (522, 812)]
RING_RADIUS = 386


def vertical_gradient(size: int, top, bottom) -> Image.Image:
    img = Image.new("RGB", (size, size), top)
    px = img.load()
    for y in range(size):
        t = y / (size - 1)
        row = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        for x in range(size):
            px[x, y] = row
    return img


def radial_glow(size: int, center, radius: float, color, strength: float) -> Image.Image:
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    steps = 64
    for i in range(steps, 0, -1):
        r = radius * i / steps
        alpha = int(255 * strength * (1 - i / steps) ** 2)
        draw.ellipse([center[0] - r, center[1] - r, center[0] + r, center[1] + r], fill=alpha)
    mask = mask.filter(ImageFilter.GaussianBlur(radius * 0.05))
    tint = Image.new("RGB", (size, size), color)
    return Image.composite(tint, Image.new("RGB", (size, size), (0, 0, 0)), mask)


def blend_screen(base: Image.Image, layer: Image.Image, strength: float) -> Image.Image:
    return Image.blend(base, Image.blend(base, layer, 0.6), strength)


def glyph_layer() -> Image.Image:
    layer = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer, "RGBA")

    # boundary ring
    draw.ellipse([CENTER[0] - RING_RADIUS, CENTER[1] - RING_RADIUS,
                  CENTER[0] + RING_RADIUS, CENTER[1] + RING_RADIUS],
                 outline=WHITE + (30,), width=5)

    # links
    for sat in SATELLITES:
        draw.line([CENTER, sat], fill=WHITE + (168,), width=26)
        mx, my = (CENTER[0] + sat[0]) / 2, (CENTER[1] + sat[1]) / 2
        draw.ellipse([mx - 13, my - 13, mx + 13, my + 13], fill=ACCENT + (225,))

    # perimeter nodes
    for sat in SATELLITES:
        draw.ellipse([sat[0] - 66, sat[1] - 66, sat[0] + 66, sat[1] + 66], fill=TEAL + (255,))
        draw.ellipse([sat[0] - 32, sat[1] - 32, sat[0] + 32, sat[1] + 32], fill=INK + (255,))

    # local node: halo, body, core
    for r, a in ((150, 26), (128, 40), (108, 58)):
        draw.ellipse([CENTER[0] - r, CENTER[1] - r, CENTER[0] + r, CENTER[1] + r], fill=ACCENT + (a,))
    draw.ellipse([CENTER[0] - 88, CENTER[1] - 88, CENTER[0] + 88, CENTER[1] + 88], fill=WHITE + (255,))
    draw.ellipse([CENTER[0] - 36, CENTER[1] - 36, CENTER[0] + 36, CENTER[1] + 36], fill=ACCENT + (255,))

    return layer


def main() -> None:
    out_dir = Path(sys.argv[1] if len(sys.argv) > 1
                   else "ios/OpenP2P/Resources/Assets.xcassets/AppIcon.appiconset")
    out_dir.mkdir(parents=True, exist_ok=True)

    base = vertical_gradient(SIZE, BG_TOP, BG_BOTTOM)
    base = blend_screen(base, radial_glow(SIZE, (190, 80), 780, ACCENT, 1.0), 0.75)
    base = blend_screen(base, radial_glow(SIZE, (890, 910), 720, TEAL, 0.6), 0.55)

    glyph = glyph_layer()
    bloom = glyph.filter(ImageFilter.GaussianBlur(34))
    bloom.putalpha(bloom.getchannel("A").point(lambda a: int(a * 0.5)))

    canvas = base.convert("RGBA")
    canvas = Image.alpha_composite(canvas, bloom)
    canvas = Image.alpha_composite(canvas, glyph)

    icon = canvas.convert("RGB")
    path = out_dir / "AppIcon-1024.png"
    icon.save(path, format="PNG", optimize=True)
    print(f"wrote {path} ({path.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
