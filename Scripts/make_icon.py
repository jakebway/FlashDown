#!/usr/bin/env python3
"""Regenerates the FlashDown app icon: a blue compass disc with a big lightning bolt, inside a red/yellow/green ring.
Needs Pillow: pip install pillow"""
from PIL import Image, ImageDraw, ImageFilter
import math, os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "FlashDown", "Resources", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png")
DOC = os.path.join(HERE, "..", "docs", "icon.png")
S = 4096
cx = cy = S // 2

def lerp(a, b, t): return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

# background: soft white-to-grey, like Safari / Chrome tiles
img = Image.new("RGB", (S, S))
px = ImageDraw.Draw(img)
for y in range(S):
    px.line([(0, y), (S, y)], fill=lerp((255, 255, 255), (222, 229, 240), y / S))

R_OUT = int(S * 0.43)      # outside of the colour ring
R_RING_IN = int(S * 0.33)  # inside of the colour ring
R_WHITE = int(S * 0.315)   # white separator
R_DISC = int(S * 0.29)     # blue disc

def pie(draw, r, a0, a1, fill):
    pts = [(cx, cy)]
    steps = 200
    for i in range(steps + 1):
        a = math.radians(a0 + (a1 - a0) * i / steps)
        pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    draw.polygon(pts, fill=fill)

# soft shadow under the whole badge
sh = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(sh).ellipse((cx - R_OUT, cy - R_OUT + 60, cx + R_OUT, cy + R_OUT + 60), fill=(20, 40, 90, 90))
sh = sh.filter(ImageFilter.GaussianBlur(70))
img.paste(sh, (0, 0), sh)
d = ImageDraw.Draw(img)

# Chrome-style ring: red on top, green lower-left, yellow lower-right (angles measured clockwise from +x)
RED, GREEN, YELLOW = (234, 67, 53), (52, 168, 83), (251, 188, 5)
pie(d, R_OUT, -150, -30, RED)
pie(d, R_OUT, 90, 210, GREEN)
pie(d, R_OUT, -30, 90, YELLOW)
d.ellipse((cx - R_RING_IN, cy - R_RING_IN, cx + R_RING_IN, cy + R_RING_IN), fill=(255, 255, 255))
d.ellipse((cx - R_WHITE, cy - R_WHITE, cx + R_WHITE, cy + R_WHITE), fill=(255, 255, 255))

# blue disc with a vertical gradient
disc = Image.new("RGB", (S, S))
dd = ImageDraw.Draw(disc)
for y in range(S):
    dd.line([(0, y), (S, y)], fill=lerp((72, 160, 255), (14, 76, 214), y / S))
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).ellipse((cx - R_DISC, cy - R_DISC, cx + R_DISC, cy + R_DISC), fill=255)
img.paste(disc, (0, 0), mask)
d = ImageDraw.Draw(img)

# minimalist compass: thin ring and four ticks
ring_r = int(R_DISC * 0.86)
d.ellipse((cx - ring_r, cy - ring_r, cx + ring_r, cy + ring_r), outline=(255, 255, 255), width=14)
for k in range(4):
    a = math.radians(90 * k)
    r0, r1 = ring_r - 10, ring_r - 150
    d.line([(cx + r0 * math.cos(a), cy + r0 * math.sin(a)), (cx + r1 * math.cos(a), cy + r1 * math.sin(a))],
           fill=(255, 255, 255), width=40)

# the big lightning bolt (unit coordinates, centre 0,0, height 2)
bolt = [(0.30, -1.00), (-0.52, 0.10), (-0.06, 0.10), (-0.32, 1.00), (0.52, -0.16), (0.06, -0.16), (0.30, -1.00)]
scale = R_DISC * 0.78
pts = [(cx + x * scale * 0.82, cy + y * scale) for x, y in bolt]
bs = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(bs).polygon([(x + 0, y + 36) for x, y in pts], fill=(5, 30, 110, 140))
bs = bs.filter(ImageFilter.GaussianBlur(28))
img.paste(bs, (0, 0), bs)
d = ImageDraw.Draw(img)
d.polygon(pts, fill=(255, 255, 255))
inner = [(cx + (x * 0.86) * scale * 0.82 + 6, cy + y * 0.9 * scale + 10) for x, y in bolt]
d.polygon(inner, fill=(255, 214, 10))

out = img.resize((1024, 1024), Image.LANCZOS)
out.save(OUT)
out.resize((512, 512), Image.LANCZOS).save(DOC)
print("wrote", OUT)
