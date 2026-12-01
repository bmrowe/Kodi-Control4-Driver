#!/usr/bin/env python3
"""Draw the driver's device icons (Composer's 16x16 and 32x32) without Sketch.

An original media-player glyph: a white play triangle on a rounded square in the
docs' primary colour. Drawn large and downsampled so the small sizes stay crisp.
Run with the project venv: .venv/bin/python -I tools/local/make_icons.py
"""

from pathlib import Path

from PIL import Image, ImageDraw

OUT = Path(__file__).resolve().parents[2] / "drivers/KodiSimpleControl/www/icons"
BLUE = (16, 158, 255, 255)  # primary_color #109EFF
SIZES = {"device_sm.png": 16, "device_lg.png": 32, "device_300.png": 300}
SCALE = 1024


def draw() -> Image.Image:
    img = Image.new("RGBA", (SCALE, SCALE), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    pad = SCALE * 0.04
    d.rounded_rectangle((pad, pad, SCALE - pad, SCALE - pad), radius=SCALE * 0.22, fill=BLUE)
    # Play triangle, nudged right so it looks centred.
    cx, cy, r = SCALE * 0.54, SCALE * 0.5, SCALE * 0.27
    d.polygon([(cx - r * 0.85, cy - r), (cx - r * 0.85, cy + r), (cx + r, cy)], fill="white")
    return img


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    big = draw()
    for name, size in SIZES.items():
        big.resize((size, size), Image.LANCZOS).save(OUT / name, optimize=True)
        print(f"wrote {OUT / name}")


if __name__ == "__main__":
    main()
