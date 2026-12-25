"""Build temporary Micro-mode placeholder sprites in sprites_micro/.

Reads sprites/expression_*.png (tablet-holding standard art, never modified),
crops out the tablet and hands above y=612, applies a soft bottom alpha fade,
and centres the bust on a 1024x1024 transparent canvas. Replace the four output
PNGs with aligned non-tablet artwork when the final Micro set is ready.

Run with: py tools/kimi_make_micro_placeholders.py   (requires Pillow)
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SRC_DIR = ROOT / "sprites"
OUT_DIR = ROOT / "sprites_micro"

CROP_BOX = (205, 8, 815, 612)
FADE_PX = 140
TARGET_H = 940
TOP_Y = 18
SIDE = 1024

FILES = [
    "expression_11.png",
    "expression_22.png",
    "expression_12.png",
    "expression_21.png",
]


def build_one(name: str) -> Image.Image:
    im = Image.open(SRC_DIR / name).convert("RGBA").crop(CROP_BOX)
    w, h = im.size
    for y in range(h - FADE_PX, h):
        t = (y - (h - FADE_PX)) / float(FADE_PX)
        keep = 1.0 - (t * t * (3.0 - 2.0 * t))
        for x in range(w):
            r, g, b, a = im.getpixel((x, y))
            im.putpixel((x, y), (r, g, b, int(a * keep)))
    nh = TARGET_H
    nw = round(w * nh / h)
    im = im.resize((nw, nh), Image.LANCZOS)
    canvas = Image.new("RGBA", (SIDE, SIDE), (0, 0, 0, 0))
    canvas.alpha_composite(im, ((SIDE - nw) // 2, TOP_Y))
    return canvas


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for name in FILES:
        out = build_one(name)
        out.save(OUT_DIR / name, "PNG")
        print(f"wrote {OUT_DIR / name} ({out.size[0]}x{out.size[1]})")


if __name__ == "__main__":
    main()
