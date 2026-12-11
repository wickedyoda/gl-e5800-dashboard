#!/usr/bin/env python3
"""Generate src/no_pillow.rgb565 -- the notice the panel shows when Python's
drawing runtime is incomplete.

Why a baked blob: the notice has to appear when Pillow *isn't* importable, so
it cannot be drawn on the device. It is rendered here, once, into the exact
format dashboard.py writes to /dev/fb0 (240x320 little-endian RGB565), and
shipped inside the package. run.sh cats it straight to the framebuffer.

Usage:
  make-notice.py [output.rgb565] [--png preview.png]

Re-run only if you want to change the wording or the layout; the blob is
committed so plain builds do not need Pillow on the build machine.
"""

import os
import sys

from PIL import Image, ImageDraw, ImageFont

W, H = 240, 320

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

BG = (11, 18, 32)
PANEL = (18, 27, 45)
FG = (230, 235, 245)
DIM = (120, 130, 150)
ACCENT = (86, 182, 255)
WARN = (255, 190, 90)


def font(size, bold=False, mono=False):
    """DejaVu when the build machine has it (it renders far better at this
    size); Pillow's bitmap default otherwise, so the script never fails for
    lack of a font."""
    if mono:
        candidates = [
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
        ]
    else:
        candidates = [
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf" if bold
            else "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf" if bold
            else "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        ]
    for path in candidates:
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    return ImageFont.load_default()


def wrap(draw, text, fnt, width):
    words = text.split()
    lines, cur = [], ""
    for word in words:
        trial = f"{cur} {word}".strip()
        if draw.textlength(trial, font=fnt) <= width or not cur:
            cur = trial
        else:
            lines.append(cur)
            cur = word
    if cur:
        lines.append(cur)
    return lines


def centered(draw, y, text, fnt, fill, width=W):
    w = draw.textlength(text, font=fnt)
    draw.text(((width - w) / 2, y), text, font=fnt, fill=fill)


def render():
    img = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(img)

    # Header band, mirroring the dashboard's own 34px status bar so the notice
    # reads as the same product rather than a kernel panic.
    d.rectangle([0, 0, W, 33], fill=PANEL)
    d.rectangle([0, 33, W, 34], fill=ACCENT)
    centered(d, 10, "Dashboard paused", font(11, bold=True), DIM)

    # Warning glyph: amber ring with an exclamation mark.
    cx, cy, r = W // 2, 82, 21
    d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=WARN, width=3)
    d.rectangle([cx - 1, cy - 12, cx + 2, cy + 4], fill=WARN)
    d.rectangle([cx - 1, cy + 8, cx + 2, cy + 12], fill=WARN)

    centered(d, 116, "Pillow is missing", font(17, bold=True), FG)

    body = "Every screen is drawn with python3-pillow, and it is missing."
    y = 146
    f = font(11)
    for line in wrap(d, body, f, W - 36):
        centered(d, y, line, f, DIM)
        y += 15

    # Command box. Two commands, monospace, with a left accent bar: the same
    # visual language as the panel's own detail rows.
    box_top, box_h = y + 10, 62
    d.rounded_rectangle([16, box_top, W - 16, box_top + box_h], radius=8, fill=PANEL)
    d.rectangle([16, box_top + 8, 19, box_top + box_h - 8], fill=WARN)

    mono = font(9, mono=True)
    d.text((28, box_top + 10), "opkg install --nodeps", font=mono, fill=FG)
    d.text((28, box_top + 24), "python3-pillow", font=mono, fill=FG)
    d.text((28, box_top + 42), "/root/dashboard/toggle.sh on", font=mono, fill=ACCENT)

    centered(d, box_top + box_h + 8, "then hold power, or run toggle.sh on",
             font(10), DIM)
    centered(d, box_top + box_h + 24, "The stock GL.iNet screen is unaffected.",
             font(10), DIM)

    centered(d, H - 24, "Diagnose: /root/dashboard/doctor.sh", font(10), DIM)

    d.rectangle([0, H - 6, W, H], fill=PANEL)
    return img


def to_rgb565(img):
    """Same packing as dashboard.py's to_rgb565_bytes: little-endian uint16."""
    px = img.convert("RGB").load()
    out = bytearray(W * H * 2)
    i = 0
    for y in range(H):
        for x in range(W):
            r, g, b = px[x, y]
            v = ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
            out[i] = v & 0xFF
            out[i + 1] = v >> 8
            i += 2
    return bytes(out)


def main(argv):
    out = os.path.join(REPO_ROOT, "src", "no_pillow.rgb565")
    png = None
    args = [a for a in argv[1:]]
    i = 0
    while i < len(args):
        if args[i] == "--png" and i + 1 < len(args):
            png = args[i + 1]
            i += 2
        else:
            out = args[i]
            i += 1

    img = render()
    blob = to_rgb565(img)
    assert len(blob) == W * H * 2, len(blob)
    with open(out, "wb") as fh:
        fh.write(blob)
    print(f"wrote {out} ({len(blob)} bytes, {W}x{H} RGB565 LE)")
    if png:
        img.save(png)
        print(f"wrote {png}")


if __name__ == "__main__":
    main(sys.argv)
