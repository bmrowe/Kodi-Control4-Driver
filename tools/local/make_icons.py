#!/usr/bin/env python3
"""Draw the driver's device icons: a small black TV box with two antennas.

An original drawing in the shape of the Ugoos AM6B Plus, without its logo. It sits on
a blue tile because a black box disappears on a Navigator's dark screen. Drawn large
and downsampled; the smallest sizes leave out the ports and use thicker lines.
Run with the project venv: .venv/bin/python -I tools/local/make_icons.py
"""

from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

OUT = Path(__file__).resolve().parents[2] / "drivers/KodiSimpleControl/www/icons"
NAVIGATOR = (*range(20, 151, 10), 300, 400, 512)
SIZES = {"device_sm.png": 16, "device_lg.png": 32, "device_300.png": 300}
SIZES.update({f"device/device_{n}.png": n for n in NAVIGATOR})  # what Navigators show
SIMPLE_UP_TO = 50
S = 2048

TILE_TOP, TILE_BOTTOM = (92, 200, 255), (10, 84, 178)

# The box, in thousandths of the icon: its top face, and how tall its sides are.
LEFT, BACK, RIGHT, FRONT = (110, 632), (425, 520), (850, 612), (540, 762)
DEPTH = 100


def px(point):
    return (point[0] * S / 1000, point[1] * S / 1000)


def lerp(a, b, t):
    return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)


def rounded(points, radius):
    """The outline of a polygon with its corners rounded off by `radius`."""
    out = []
    for i, corner in enumerate(points):
        before, after = points[i - 1], points[(i + 1) % len(points)]

        def toward(p):
            length = ((p[0] - corner[0]) ** 2 + (p[1] - corner[1]) ** 2) ** 0.5
            return lerp(corner, p, min(0.5, radius / length))

        a, b = toward(before), toward(after)
        for step in range(17):
            t = step / 16
            out.append(lerp(lerp(a, corner, t), lerp(corner, b, t), t))
    return out


def layer():
    return Image.new("RGBA", (S, S), (0, 0, 0, 0))


def mask(points):
    m = Image.new("L", (S, S), 0)
    ImageDraw.Draw(m).polygon([px(p) for p in points], fill=255)
    return m


def gradient(top, bottom, horizontal=False):
    ramp = Image.linear_gradient("L").resize((S, S))
    if horizontal:
        ramp = ramp.rotate(90)
    return Image.composite(
        Image.new("RGB", (S, S), bottom), Image.new("RGB", (S, S), top), ramp
    ).convert("RGBA")


def tile():
    m = Image.new("L", (S, S), 0)
    edge = S * 0.02
    ImageDraw.Draw(m).rounded_rectangle(
        (edge, edge, S - edge, S - edge), radius=S * 0.21, fill=255
    )
    img = layer()
    img.paste(gradient(TILE_TOP, TILE_BOTTOM), (0, 0), m)
    return img, m


def antenna(img, x, top, base, width):
    """An upright antenna: slim blade, wider grip, and the hinge at the box."""
    d = ImageDraw.Draw(img)
    grip = top + (base - top) * 0.62

    def bar(x0, y0, x1, y1, r, fill):
        d.rounded_rectangle(
            (*px((x0, y0)), *px((x1, y1))), radius=r * S / 1000, fill=fill
        )

    bar(x - width / 2, top, x + width / 2, base, width / 2, (30, 33, 38, 255))
    bar(x - width * 0.62, grip, x + width * 0.62, base, width * 0.4, (38, 42, 48, 255))
    # Light along the left edge.
    bar(
        x - width * 0.34,
        top + width * 0.6,
        x - width * 0.12,
        grip - 8,
        4,
        (112, 121, 133, 255),
    )


def box(img, simple):
    def drop(p, by=DEPTH):
        return (p[0], p[1] + by)

    radius = 58
    face = rounded([LEFT, BACK, RIGHT, FRONT], radius)
    lower = [drop(p) for p in face]
    # The silhouette of the sides: the face swept straight down.
    sides = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(sides)
    for i, p in enumerate(face):
        q = face[(i + 1) % len(face)]
        d.polygon([px(p), px(q), px(drop(q)), px(drop(p))], fill=255)
    d.polygon([px(p) for p in lower], fill=255)

    shadow = Image.new("L", (S, S), 0)
    shadow.paste(sides, (0, int(S * 0.03)))
    shadow = shadow.filter(ImageFilter.GaussianBlur(S * 0.022)).point(
        lambda v: v * 0.55
    )
    img.paste(
        (0, 20, 50, 255), (0, 0), ImageChops.multiply(shadow, img.getchannel("A"))
    )

    img.paste(gradient((47, 51, 58), (19, 21, 25), horizontal=True), (0, 0), sides)
    img.paste((205, 220, 235, 255), (0, 0), mask(face))  # a bright rim
    rim = 7 if not simple else 12
    lid = mask(face)
    inner = ImageChops.multiply(lid, ImageChops.offset(lid, 0, -int(rim * S / 1000)))
    img.paste(gradient((84, 91, 101), (38, 42, 48)), (0, 0), inner)

    d = ImageDraw.Draw(img)

    def on_top(u, v):  # u runs from the left corner to the front, v to the back
        a, b = lerp(LEFT, FRONT, u), lerp(BACK, RIGHT, u)
        return px(lerp(a, b, v))

    # A play mark lying on the lid.
    k = 1 if not simple else 1.35
    points = ((-0.26, 0.08), (0.08, -0.26), (0.2, 0.2))
    d.polygon(
        [on_top(0.5 + k * u, 0.5 + k * v) for u, v in points], fill=(240, 247, 255, 255)
    )
    if simple:
        return

    def port(a, b, t0, t1, y0, y1, fill):
        p, q = lerp(a, b, t0), lerp(a, b, t1)
        d.polygon(
            [px(drop(p, y0)), px(drop(q, y0)), px(drop(q, y1)), px(drop(p, y1))],
            fill=fill,
        )

    dark, metal, blue = (6, 7, 9, 255), (150, 158, 168, 255), (45, 140, 255, 255)
    for t in (0.14, 0.23):  # audio sockets
        cx, cy = px(drop(lerp(LEFT, FRONT, t), 52))
        r = S * 0.011
        d.ellipse(
            (cx - r, cy - r, cx + r, cy + r), fill=dark, outline=metal, width=S // 500
        )
    for t, tongue in ((0.42, blue), (0.63, metal)):  # USB
        port(LEFT, FRONT, t, t + 0.13, 36, 70, metal)
        port(LEFT, FRONT, t + 0.012, t + 0.118, 41, 65, dark)
        port(LEFT, FRONT, t + 0.02, t + 0.11, 43, 53, tongue)
    port(FRONT, RIGHT, 0.15, 0.29, 28, 72, metal)  # network
    port(FRONT, RIGHT, 0.17, 0.27, 33, 67, dark)
    port(FRONT, RIGHT, 0.38, 0.42, 28, 72, metal)  # USB, upright
    port(FRONT, RIGHT, 0.46, 0.50, 28, 72, metal)
    port(FRONT, RIGHT, 0.58, 0.72, 38, 62, metal)  # HDMI
    port(FRONT, RIGHT, 0.595, 0.705, 43, 57, dark)
    port(FRONT, RIGHT, 0.79, 0.86, 36, 64, dark)  # optical


def draw(simple):
    img, clip = tile()
    if simple:
        antenna(img, 690, 130, 620, 66)
        antenna(img, 820, 160, 660, 66)
    else:
        antenna(img, 705, 110, 610, 44)
        antenna(img, 815, 135, 650, 44)
    box(img, simple)
    img.putalpha(ImageChops.multiply(img.getchannel("A"), clip))
    return img


def main() -> None:
    (OUT / "device").mkdir(parents=True, exist_ok=True)
    detailed, simple = draw(False), draw(True)
    for name, size in SIZES.items():
        source = simple if size <= SIMPLE_UP_TO else detailed
        source.resize((size, size), Image.LANCZOS).save(OUT / name, optimize=True)
    print(f"wrote {len(SIZES)} icons to {OUT}")


if __name__ == "__main__":
    main()
