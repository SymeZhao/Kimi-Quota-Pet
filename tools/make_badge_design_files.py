# -*- coding: utf-8 -*-
"""
make_badge_design_files.py -- 把额度徽章版面导出成设计工具能编辑的源文件

产物：
  art/preview/quota_rings/badge_template.svg      平滑轮廓版（Figma / XD / Sketch 都能直接导入）
  art/preview/quota_rings/kimi_quota_template.sketch   Sketch 原生文件（zip + JSON，
                                                   Figma / Lunacy / XD 也能打开或导入）

人物轮廓这次是**真描线**：sprite.png 的 alpha 二值化 -> Marching Squares 取等值环
-> Douglas-Peucker 抽稀 -> Chaikin 圆滑。之前那版是手绘示意，所以看不清。

注意：这张立绘是半身像且被画布裁切，肩和手臂必然贴着 1024 边界，轮廓在那里沿
边框走 —— 这是真实的裁切形状，不是描错。

几何常量必须和 kimi_pet.ps1 的 RingBadge / BadgeCx / BadgeCy 一致。
"""

import json
import math
import os
import sys
import uuid
import zipfile

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPRITE = os.path.join(HERE, "sprite.png")
OUT_DIR = os.path.join(HERE, "art", "preview", "quota_rings")
OUT_SVG = os.path.join(OUT_DIR, "badge_template.svg")
OUT_SKETCH = os.path.join(OUT_DIR, "kimi_quota_template.sketch")

CANVAS = 1024
GRID = 512                     # 追踪分辨率（坐标最后按 CANVAS/GRID 放大）
ALPHA_THR = 128
RDP_EPS = 1.8                  # 网格像素
SMOOTH_PASSES = 1              # Chaikin 圆滑次数

BADGE_CX, BADGE_CY = 173.0, 173.0
DIA_OUT, W_OUT, W_IN, R_IN = 346.0, 20.0, 18.0, 132.0
R_OUT_CENTRE = (DIA_OUT - W_OUT) / 2.0
PCT_5H, PCT_7D = 87.0, 66.0
FONT_PCT = 81.5
FONT_TAG = FONT_PCT * 0.42
HOLE = 2 * (R_IN - W_IN / 2.0)
LINE_H = min(FONT_PCT * 1.22, HOLE * 0.42)
ROW_GAP = FONT_PCT * 0.06

QUAD = [(382, 663), (707, 643), (719, 841), (394, 860)]


# ----------------------------------------------------------------- 轮廓追踪 --
def trace_outline():
    im = Image.open(SPRITE).convert("RGBA")
    a = np.asarray(im.resize((GRID, GRID), Image.LANCZOS))[:, :, 3].astype(np.int32)
    m = (a > ALPHA_THR)
    # 补一圈「外部」：半身像被画布裁切，轮廓在画布边上是开口的，不补齐就接不成
    # 闭合环（上一版因此断成几十个碎片）。补完之后外轮廓沿画布外沿闭合，正是裁切
    # 之后的真实形状。
    m = np.pad(m, 1, mode="constant", constant_values=False)

    # Marching Squares：把每个 2x2 的角点组合成一个 case
    tl = m[:-1, :-1]
    tr = m[:-1, 1:]
    br = m[1:, 1:]
    bl = m[1:, :-1]
    case = (tl.astype(np.int16) * 8 + tr * 4 + br * 2 + bl)

    # 每条线段的方向固定成「内部在左侧」，这样能可靠地接成环
    # N=(x+.5,y) E=(x+1,y+.5) S=(x+.5,y+1) W=(x,y+.5)
    segs = []
    ys, xs = np.nonzero(case)
    for y, x in zip(ys, xs):
        cx = float(x)
        cy = float(y)
        N = (cx + 0.5, cy)
        E = (cx + 1.0, cy + 0.5)
        S = (cx + 0.5, cy + 1.0)
        W = (cx, cy + 0.5)
        c = int(case[y, x])
        if c == 1:
            segs.append((S, W))
        elif c == 2:
            segs.append((E, S))
        elif c == 3:
            segs.append((E, W))
        elif c == 4:
            segs.append((N, E))
        elif c == 5:
            segs.append((N, W)); segs.append((E, S))
        elif c == 6:
            segs.append((N, S))
        elif c == 7:
            segs.append((N, W))
        elif c == 8:
            segs.append((W, N))
        elif c == 9:
            segs.append((N, S))          # 左半边在内部：竖向剖分（曾误写成 W->S）
        elif c == 10:
            segs.append((W, N)); segs.append((E, S))
        elif c == 11:
            segs.append((E, N))
        elif c == 12:
            segs.append((W, E))
        elif c == 13:
            segs.append((S, E))
        elif c == 14:
            segs.append((S, W))

    # 无向接环：每个端点都可能有两三条线段（鞍点），按「任取一条未用」接下去。
    # 早先用有向表在鞍点处会断成几十个小碎片，环越大越容易断，这里改回无向。
    starts = {}
    for s in segs:
        for e in s:
            starts.setdefault((round(e[0], 3), round(e[1], 3)), []).append(s)

    loops = []
    used = set()
    for s in segs:
        if id(s) in used:
            continue
        used.add(id(s))
        loop = [s[0], s[1]]
        cur = s[1]
        start = s[0]
        for _ in range(len(segs) + 8):
            nxt = None
            for cand in starts.get((round(cur[0], 3), round(cur[1], 3)), []):
                if id(cand) not in used:
                    nxt = cand
                    break
            if nxt is None:
                break
            used.add(id(nxt))
            cur = nxt[1] if (round(nxt[0][0], 3), round(nxt[0][1], 3)) == \
                            (round(cur[0], 3), round(cur[1], 3)) else nxt[0]
            if (round(cur[0], 3), round(cur[1], 3)) == (round(start[0], 3), round(start[1], 3)):
                break
            loop.append(cur)
        if len(loop) >= 12:
            loops.append(loop)
    loops.sort(key=lambda p: -abs(_area(p)))
    return loops


def _area(pts):
    s = 0.0
    for i in range(len(pts)):
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % len(pts)]
        s += x1 * y2 - x2 * y1
    return s / 2.0


def rdp(points, eps):
    if len(points) < 3:
        return points
    ax, ay = points[0]
    bx, by = points[-1]
    dx, dy = bx - ax, by - ay
    norm = math.hypot(dx, dy)
    best_i, best_d = -1, -1.0
    for i in range(1, len(points) - 1):
        px, py = points[i]
        d = abs(dy * px - dx * py + bx * ay - by * ax) / norm if norm > 1e-9 \
            else math.hypot(px - ax, py - ay)
        if d > best_d:
            best_d, best_i = d, i
    if best_d <= eps:
        return [points[0], points[-1]]
    return rdp(points[:best_i + 1], eps)[:-1] + rdp(points[best_i:], eps)


def simplify_closed(pts, eps):
    if len(pts) < 8:
        return pts
    x0, y0 = pts[0]
    far = max(range(len(pts)), key=lambda i: (pts[i][0] - x0) ** 2 + (pts[i][1] - y0) ** 2)
    a = rdp(pts[:far + 1], eps)
    b = rdp(pts[far:] + [pts[0]], eps)
    return a[:-1] + b[:-1]


def chaikin(pts, passes):
    for _ in range(passes):
        out = []
        n = len(pts)
        for i in range(n):
            p, q = pts[i], pts[(i + 1) % n]
            out.append((0.75 * p[0] + 0.25 * q[0], 0.75 * p[1] + 0.25 * q[1]))
            out.append((0.25 * p[0] + 0.75 * q[0], 0.25 * p[1] + 0.75 * q[1]))
        pts = out
    return pts


def outline_paths():
    """返回 sprite 坐标系下的闭合折线列表（已圆滑）。"""
    loops = trace_outline()
    scale = CANVAS / float(GRID)
    out = []
    for lp in loops:
        if abs(_area(lp)) < 400:          # 丢掉面积过小的碎片
            continue
        s = simplify_closed(lp, RDP_EPS)
        s = chaikin(s, SMOOTH_PASSES)
        # 追踪是在补齐过的网格上做的，坐标减 1 回到原图
        out.append([((x - 1) * scale, (y - 1) * scale) for x, y in s])
    return out


# --------------------------------------------------------------------- SVG ---
def svg_path(pts):
    d = "M " + " L ".join("%.1f,%.1f" % p for p in pts)
    return d + " Z"


def write_svg(paths):
    cx, cy = BADGE_CX, BADGE_CY
    total = LINE_H * 2 + ROW_GAP
    top = cy - total / 2.0
    row1 = top + LINE_H / 2.0
    row2 = top + LINE_H + ROW_GAP + LINE_H / 2.0
    gap = FONT_PCT * 0.10
    n5, t5 = "%d%%" % round(PCT_5H), "5h"
    n7, t7 = "%d%%" % round(PCT_7D), "\u5468"
    w = lambda s, f, c=False: sum(
        f * (0.556 if ch.isdigit() else 0.889 if ch == "%" else 1.0 if (c or ord(ch) > 0x2E80) else 0.5)
        for ch in s)
    x_n5 = cx - (w(n5, FONT_PCT) + gap + w(t5, FONT_TAG)) / 2.0
    x_n7 = cx - (w(n7, FONT_PCT) + gap + w(t7, FONT_TAG, True)) / 2.0
    quad_pts = " ".join("%d,%d" % p for p in QUAD)
    ang = math.degrees(math.atan2(QUAD[1][1] - QUAD[0][1], QUAD[1][0] - QUAD[0][0]))
    mx = sum(p[0] for p in QUAD) / 4.0
    my = sum(p[1] for p in QUAD) / 4.0

    char = "\n".join('    <path class="character-outline" d="%s"/>' % svg_path(p) for p in paths)
    doc = """<?xml version="1.0" encoding="UTF-8"?>
<!-- 额度徽章版面模板 1024x1024（= sprite.png 坐标系）
     人物轮廓由 sprite 的 alpha 等值线追踪而来（512 网格 + 抽稀 + Chaikin 圆滑）。
     图层：layer-character / layer-tablet / layer-badge，可整组删改。
     kimi_pet.ps1 的 RingBadge 常量与本文件同步。 -->
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <style>
    .character-outline { fill: #8fa0bb; fill-opacity: .10; stroke: #3f4a5c;
                         stroke-width: 3; stroke-linejoin: round; stroke-linecap: round; }
    .tablet-edge  { fill: none; stroke: #6b7488; stroke-width: 3; }
    .tablet-label { font-family: "Microsoft YaHei UI","Noto Sans CJK SC",sans-serif;
                    font-weight: 700; font-size: 42px; fill: #6b7488; text-anchor: middle; }
    .tablet-number { font-family: Arial,sans-serif; font-weight: 700; font-size: 81.5px;
                     fill: #2a2f3a; text-anchor: middle; }
    .tablet-suffix { font-family: "Microsoft YaHei UI",sans-serif; font-weight: 700;
                     font-size: 46px; fill: #5b6478; }
    .tablet-clock { font-family: Arial,sans-serif; font-weight: 700; font-size: 23px;
                    fill: #7b8496; text-anchor: middle; }
    .badge-plate  { fill: #1c1c20; fill-opacity: .80; }
    .ring-track   { fill: none; stroke: #ffffff; stroke-opacity: .22; }
    .ring-5h      { fill: none; stroke: #7EC8FF; stroke-linecap: round; }
    .ring-7d      { fill: none; stroke: #FFB86B; stroke-linecap: round; }
    .readout-5h   { font-family: Arial,sans-serif; font-weight: 700; font-size: %(fp).2fpx; fill: #F0F6FF; }
    .readout-7d   { font-family: Arial,sans-serif; font-weight: 700; font-size: %(fp).2fpx; fill: #FFE4CD; }
    .tag-5h       { font-family: Arial,sans-serif; font-weight: 700; font-size: %(ft).2fpx; fill: #7EC8FF; }
    .tag-7d       { font-family: "Microsoft YaHei UI","Noto Sans CJK SC",sans-serif;
                    font-weight: 700; font-size: %(ft).2fpx; fill: #FFB86B; }
  </style>

  <g id="layer-character">
%(char)s
  </g>

  <g id="layer-tablet">
    <polygon class="tablet-edge" points="%(quad)s"/>
    <g transform="rotate(%(ang).2f %(mx).1f %(my).1f)">
      <text class="tablet-label"  x="%(mx).1f" y="%(l1).1f">\u5269\u4F59\u989D\u5EA6</text>
      <text class="tablet-number" x="%(mx).1f" y="%(l2).1f">64.57<tspan class="tablet-suffix" dx="6">%%</tspan></text>
      <text class="tablet-clock"  x="%(mx).1f" y="%(l3).1f">05:00</text>
    </g>
  </g>

  <g id="layer-badge">
    <circle class="badge-plate" cx="%(cx).1f" cy="%(cy).1f" r="%(rp).1f"/>
    <circle class="ring-track" cx="%(cx).1f" cy="%(cy).1f" r="%(ro).1f" stroke-width="%(wo).1f"/>
    <circle class="ring-track" cx="%(cx).1f" cy="%(cy).1f" r="%(ri).1f" stroke-width="%(wi).1f"/>
    <circle class="ring-7d" cx="%(cx).1f" cy="%(cy).1f" r="%(ro).1f" stroke-width="%(wo).1f"
            pathLength="100" stroke-dasharray="%(d7)s" transform="rotate(-90 %(cx).1f %(cy).1f)"/>
    <circle class="ring-5h" cx="%(cx).1f" cy="%(cy).1f" r="%(ri).1f" stroke-width="%(wi).1f"
            pathLength="100" stroke-dasharray="%(d5)s" transform="rotate(-90 %(cx).1f %(cy).1f)"/>
    <text class="readout-5h" x="%(xn5).1f" y="%(y5).1f">%(n5)s</text>
    <text class="tag-5h"     x="%(xt5).1f" y="%(y5t).1f">%(t5)s</text>
    <text class="readout-7d" x="%(xn7).1f" y="%(y7).1f">%(n7)s</text>
    <text class="tag-7d"     x="%(xt7).1f" y="%(y7t).1f">%(t7)s</text>
  </g>
</svg>
""" % dict(fp=FONT_PCT, ft=FONT_TAG, char=char, quad=quad_pts, ang=ang, mx=mx, my=my,
           l1=my - 62, l2=my + 22, l3=my + 74,
           cx=cx, cy=cy, rp=DIA_OUT / 2.0, ro=R_OUT_CENTRE, ri=R_IN, wo=W_OUT, wi=W_IN,
           d7="%.2f %.2f" % (PCT_7D, 100 - PCT_7D), d5="%.2f %.2f" % (PCT_5H, 100 - PCT_5H),
           xn5=x_n5, xt5=x_n5 + w(n5, FONT_PCT) + gap, y5=row1 + FONT_PCT * 0.35,
           y5t=row1 + FONT_PCT * 0.20,
           xn7=x_n7, xt7=x_n7 + w(n7, FONT_PCT) + gap, y7=row2 + FONT_PCT * 0.35,
           y7t=row2 + FONT_PCT * 0.30, n5=n5, t5=t5, n7=n7, t7=t7)
    with open(OUT_SVG, "w", encoding="utf-8") as f:
        f.write(doc)


# ------------------------------------------------------------------ Sketch ---
def uid():
    return str(uuid.uuid4()).upper()


def color(r, g, b, a=1.0):
    return {"_class": "color", "alpha": a, "blue": b / 255.0, "green": g / 255.0, "red": r / 255.0}


def style(border=None, fill=None, dash=None):
    s = {
        "_class": "style", "do_objectID": uid(), "endMarkerType": 0, "miterLimit": 10,
        "startMarkerType": 0, "windingRule": 1,
        "blur": {"_class": "blur", "isEnabled": False, "center": "{0.5, 0.5}",
                 "radius": 10, "type": 0},
        "borderOptions": {"_class": "borderOptions", "isEnabled": True,
                          "dashPattern": dash or [], "lineCapStyle": 1, "lineJoinStyle": 1},
        "borders": [], "fills": [], "shadows": [], "innerShadows": [],
        "contextSettings": {"_class": "graphicsContextSettings", "blendMode": 0, "opacity": 1},
        "colorControls": {"_class": "colorControls", "isEnabled": False, "brightness": 0,
                          "contrast": 1, "hue": 0, "saturation": 1},
    }
    if border:
        col, w = border
        s["borders"].append({"_class": "border", "isEnabled": True, "color": col,
                             "fillType": 0, "position": 1, "thickness": w})
    if fill:
        col = fill
        s["fills"].append({"_class": "fill", "isEnabled": True, "color": col,
                           "fillType": 0, "noiseIndex": 0, "noiseIntensity": 0,
                           "patternFillType": 1, "patternTileScale": 1})
    return s


def rect(x, y, w, h):
    return {"_class": "rect", "constrainProportions": False,
            "height": float(h), "width": float(w), "x": float(x), "y": float(y)}


def layer_common(cls, name, frame, st):
    return {
        "_class": cls, "do_objectID": uid(),
        "booleanOperation": -1, "clippingMaskMode": 0,
        "exportOptions": {"_class": "exportOptions", "exportFormats": [],
                          "includedLayerIds": [], "layerOptions": 0, "shouldTrim": False},
        "frame": frame, "hasClickThrough": False,
        "isFixedToViewport": False, "isFlippedHorizontal": False, "isFlippedVertical": False,
        "isLocked": False, "isVisible": True,
        "layerListExpandedType": 0, "name": name,
        "resizingConstraint": 63, "resizingType": 0, "rotation": 0,
        "shouldBreakMaskChain": False, "style": st,
    }


def shape_path_from_points(pts, name, st, closed=True):
    """把 sprite 坐标的折线转成 Sketch shapePath（点坐标归一化到 0..1）。"""
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    x0, y0, x1, y1 = min(xs), min(ys), max(xs), max(ys)
    w = max(1e-6, x1 - x0)
    h = max(1e-6, y1 - y0)

    def norm(p):
        return "{%s, %s}" % (round((p[0] - x0) / w, 5), round((p[1] - y0) / h, 5))

    points = []
    for p in pts:
        pt = norm(p)
        points.append({"_class": "curvePoint", "cornerRadius": 0,
                       "curveFrom": pt, "curveTo": pt, "hasCurveFrom": False,
                       "hasCurveTo": False, "point": pt})
    lay = layer_common("shapePath", name, rect(x0, y0, w, h), st)
    lay.update({"isClosed": closed, "pointRadiusBehaviour": 1,
                "points": points, "edited": False})
    return lay


def oval_layer(cx, cy, r, name, st):
    d = 2 * r
    lay = layer_common("oval", name, rect(cx - r, cy - r, d, d), st)
    lay["isClosed"] = True
    return lay


def text_layer(txt, x, y, size, col, name, font="Arial-BoldMT"):
    """y 是基线；Sketch 用左上角 + 高，所以按字号估一个高度。"""
    h = size * 1.32
    frame = rect(x, y - size * 0.98, max(12.0, size * 0.62 * len(txt) + 8), h)
    attrs = {
        "MSAttributedStringColorAttribute": col,
        "MSAttributedStringFontAttribute": {"_class": "fontDescriptor",
                                            "attributes": {"name": font, "size": size}},
        "textStyleVerticalAlignmentKey": 0,
        "kerning": 0,
        "paragraphStyle": {"_class": "paragraphStyle", "alignment": 0,
                           "maximumLineHeight": size * 1.2,
                           "minimumLineHeight": size * 1.2},
    }
    st = style()
    st["textStyle"] = {"_class": "textStyle", "encodedAttributes": attrs,
                       "verticalAlignment": 0}
    lay = layer_common("text", name, frame, st)
    lay.update({
        "attributedString": {
            "_class": "attributedString", "string": txt,
            "attributes": [{"_class": "stringAttribute", "location": 0,
                            "length": len(txt), "attributes": attrs}],
        },
        "automaticallyDrawOnUnderlyingPath": False,
        "dontSynchroniseWithSymbol": False,
        "glyphBounds": "{{0, 0}, {%d, %d}}" % (frame["width"], h),
        "lineSpacingBehaviour": 2,
        "textBehaviour": 0,
    })
    return lay


def write_sketch(paths):
    page_id = uid()
    children = []

    # 人物轮廓：每个闭合环一层，浅填充 + 描边，编辑时好抓
    for i, pts in enumerate(paths):
        children.append(shape_path_from_points(
            pts, "character-outline %d" % (i + 1),
            style(border=(color(63, 74, 92), 3), fill=color(143, 160, 187, 0.10))))

    # 平板四边形
    children.append(shape_path_from_points(
        [tuple(p) for p in QUAD], "tablet screen",
        style(border=(color(107, 116, 136), 3), fill=color(20, 20, 24, 0.06))))

    # 徽章
    children.append(oval_layer(BADGE_CX, BADGE_CY, DIA_OUT / 2.0, "badge plate",
                               style(fill=color(28, 28, 32, 0.80))))
    children.append(oval_layer(BADGE_CX, BADGE_CY, R_OUT_CENTRE, "ring 7d track",
                               style(border=(color(255, 255, 255, 0.22), W_OUT))))
    children.append(oval_layer(BADGE_CX, BADGE_CY, R_IN, "ring 5h track",
                               style(border=(color(255, 255, 255, 0.22), W_IN))))

    cx, cy = BADGE_CX, BADGE_CY
    total = LINE_H * 2 + ROW_GAP
    top = cy - total / 2.0
    row1 = top + LINE_H / 2.0
    row2 = top + LINE_H + ROW_GAP + LINE_H / 2.0
    children.append(text_layer("%d%%" % round(PCT_5H), 70, row1 + 22, FONT_PCT,
                               color(240, 246, 255), "readout 5h"))
    children.append(text_layer("5h", 240, row1 + 12, FONT_TAG,
                               color(126, 200, 255), "tag 5h"))
    children.append(text_layer("%d%%" % round(PCT_7D), 70, row2 + 22, FONT_PCT,
                               color(255, 228, 205), "readout 7d"))
    children.append(text_layer("\u5468", 240, row2 + 18, FONT_TAG,
                               color(255, 184, 107), "tag 7d",
                               font="MicrosoftYaHei-Bold"))

    mx = sum(p[0] for p in QUAD) / 4.0
    my = sum(p[1] for p in QUAD) / 4.0
    children.append(text_layer("\u5269\u4F59\u989D\u5EA6", mx - 42, my - 40, 42,
                               color(107, 116, 136), "tablet label",
                               font="MicrosoftYaHei-Bold"))
    children.append(text_layer("64.57%%", mx - 60, my + 30, FONT_PCT,
                               color(42, 47, 58), "tablet number"))
    children.append(text_layer("05:00", mx - 26, my + 78, 23,
                               color(123, 132, 150), "tablet clock"))

    artboard = layer_common("artboard", "Kimi pet 1024", rect(0, 0, CANVAS, CANVAS), style())
    artboard.update({
        "hasBackgroundColor": True,
        "backgroundColor": color(255, 255, 255),
        "includeBackgroundColorInExport": True,
        "includeBackgroundColorInInstance": False,
        "isFlowHome": False,
        "layers": children,
        "resizesContent": False,
        "horizontalRulerData": {"_class": "rulerData", "base": 0, "guides": []},
        "verticalRulerData": {"_class": "rulerData", "base": 0, "guides": []},
    })

    page = layer_common("page", "Page 1", rect(0, 0, CANVAS, CANVAS), style())
    page.update({
        "hasClickThrough": True, "includeBackgroundColorInExport": False,
        "hasBackgroundColor": False, "isFlowHome": False,
        "layers": [artboard],
        "horizontalRulerData": {"_class": "rulerData", "base": 0, "guides": []},
        "verticalRulerData": {"_class": "rulerData", "base": 0, "guides": []},
    })
    page.pop("style", None)          # page 没有样式

    document = {
        "_class": "document", "do_objectID": uid(),
        "assets": {"_class": "assetCollection", "colors": [], "gradients": [],
                   "imageCollection": {"_class": "imageCollection", "images": {}},
                   "images": []},
        "colorSpace": 1, "currentPageIndex": 0,
        "foreignLayerStyles": [], "foreignSymbols": [], "foreignTextStyles": [],
        "layerStyles": {"_class": "sharedStyleContainer", "objects": []},
        "layerSymbols": {"_class": "symbolContainer", "objects": []},
        "layerTextStyles": {"_class": "sharedTextStyleContainer", "objects": []},
        "pages": [{"_class": "MSJSONFileReference", "_ref": "pages/" + page_id,
                   "_ref_class": "MSImmutablePage"}],
    }
    meta = {
        "commit": "0000000000000000000000000000000000000000",
        "appVersion": "99.0", "build": 0,
        "app": "com.bohemiancoding.sketch3",
        "compatibilityVersion": 99, "version": 136, "variant": "NONAPPSTORE",
        "created": {"app": "com.bohemiancoding.sketch3", "build": 0,
                    "commit": "0000000000000000000000000000000000000000",
                    "compatibilityVersion": 99, "version": 136, "variant": "NONAPPSTORE"},
        "saveHistory": ["NONAPPSTORE.0"], "autosaved": 0,
    }
    user = {"document": {"pageListHeight": 85, "pageListCollapsed": 0}}

    with zipfile.ZipFile(OUT_SKETCH, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("document.json", json.dumps(document))
        z.writestr("meta.json", json.dumps(meta))
        z.writestr("user.json", json.dumps(user))
        z.writestr("pages/%s.json" % page_id, json.dumps(page))


# --------------------------------------------------------------------- main --
def _circle_pts(cx, cy, r, n=144):
    return [(cx + r * math.cos(2 * math.pi * i / n), cy + r * math.sin(2 * math.pi * i / n))
            for i in range(n)]


def _sector_pts(cx, cy, r_out, r_in, frac, n=144):
    """实心扇环：外弧顺时针 frac 圈，再沿内弧回来。"""
    import math as _m
    a0 = -_m.pi / 2
    a1 = a0 + 2 * _m.pi * frac
    steps = max(8, int(n * frac))
    outer = [(cx + r_out * _m.cos(a0 + (a1 - a0) * i / steps),
              cy + r_out * _m.sin(a0 + (a1 - a0) * i / steps)) for i in range(steps + 1)]
    inner = [(cx + r_in * _m.cos(a1 + (a0 - a1) * i / steps),
              cy + r_in * _m.sin(a1 + (a0 - a1) * i / steps)) for i in range(steps + 1)]
    return outer + inner


def _poly_d(loops):
    parts = []
    for lp in loops:
        parts.append("M " + " L ".join("%.2f %.2f" % (x, y) for x, y in lp) + " Z")
    return " ".join(parts)


def _localize(loops):
    """把绝对坐标的环平移到自己的包围盒左上角，并返回 (bbox, d)。"""
    xs = [p[0] for lp in loops for p in lp]
    ys = [p[1] for lp in loops for p in lp]
    x0, y0 = min(xs), min(ys)
    w = max(1e-3, max(xs) - x0)
    h = max(1e-3, max(ys) - y0)
    shifted = [[(x - x0, y - y0) for x, y in lp] for lp in loops]
    return {"x": round(x0, 2), "y": round(y0, 2), "w": round(w, 2), "h": round(h, 2)}, _poly_d(shifted)


def dump_fig_json(paths, out_path):
    """给 Node 侧生成 .fig 用的几何（局部坐标 + 包围盒）。"""
    data = {"canvas": CANVAS, "outline": [], "texts": []}
    for i, p in enumerate(paths):
        bbox, d = _localize([p])
        data["outline"].append({"name": "character outline %d" % (i + 1), "bbox": bbox, "d": d})

    qbbox, qd = _localize([[tuple(map(float, p)) for p in QUAD]])
    data["tablet"] = {"name": "tablet screen", "bbox": qbbox, "d": qd}

    cx, cy = BADGE_CX, BADGE_CY
    pbbox, pd = _localize([_circle_pts(cx, cy, DIA_OUT / 2.0)])
    data["plate"] = {"name": "badge plate", "bbox": pbbox, "d": pd}

    rings = []
    b, d = _localize([_circle_pts(cx, cy, R_OUT_CENTRE + W_OUT / 2),
                      _circle_pts(cx, cy, R_OUT_CENTRE - W_OUT / 2)])
    rings.append({"name": "ring 7d track", "bbox": b, "d": d, "fill": "#FFFFFF", "fillAlpha": 0.22})
    b, d = _localize([_circle_pts(cx, cy, R_IN + W_IN / 2), _circle_pts(cx, cy, R_IN - W_IN / 2)])
    rings.append({"name": "ring 5h track", "bbox": b, "d": d, "fill": "#FFFFFF", "fillAlpha": 0.22})
    b, d = _localize([_sector_pts(cx, cy, R_OUT_CENTRE + W_OUT / 2, R_OUT_CENTRE - W_OUT / 2,
                                  PCT_7D / 100.0)])
    rings.append({"name": "ring 7d arc", "bbox": b, "d": d, "fill": "#FFB86B", "fillAlpha": 1})
    b, d = _localize([_sector_pts(cx, cy, R_IN + W_IN / 2, R_IN - W_IN / 2, PCT_5H / 100.0)])
    rings.append({"name": "ring 5h arc", "bbox": b, "d": d, "fill": "#7EC8FF", "fillAlpha": 1})
    data["rings"] = rings

    total = LINE_H * 2 + ROW_GAP
    top = cy - total / 2.0
    row1 = top + LINE_H / 2.0
    row2 = top + LINE_H + ROW_GAP + LINE_H / 2.0
    data["texts"] = [
        {"name": "readout 5h", "s": "%d%%" % round(PCT_5H), "x": 70, "y": row1 + 30,
         "size": FONT_PCT, "color": "#F0F6FF"},
        {"name": "tag 5h", "s": "5h", "x": 242, "y": row1 + 20, "size": FONT_TAG, "color": "#7EC8FF"},
        {"name": "readout 7d", "s": "%d%%" % round(PCT_7D), "x": 70, "y": row2 + 30,
         "size": FONT_PCT, "color": "#FFE4CD"},
        {"name": "tag 7d", "s": "\u5468", "x": 242, "y": row2 + 26, "size": FONT_TAG,
         "color": "#FFB86B"},
        {"name": "tablet label", "s": "\u5269\u4F59\u989D\u5EA6", "x": 508, "y": 715,
         "size": 42, "color": "#6B7488"},
        {"name": "tablet number", "s": "64.57%", "x": 492, "y": 785, "size": 81.5,
         "color": "#2A2F3A"},
        {"name": "tablet clock", "s": "05:00", "x": 526, "y": 833, "size": 23,
         "color": "#7B8496"},
    ]
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=1)
    print("fig geometry -> %s" % out_path)


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    paths = outline_paths()
    print("outline loops: %d, points: %d" % (len(paths), sum(len(p) for p in paths)))
    write_svg(paths)
    print("svg    -> %s (%.1f KB)" % (OUT_SVG, os.path.getsize(OUT_SVG) / 1024.0))
    dump_fig_json(paths, os.path.join(OUT_DIR, "fig_geometry.json"))
    write_sketch(paths)
    print("sketch -> %s (%.1f KB)" % (OUT_SKETCH, os.path.getsize(OUT_SKETCH) / 1024.0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
