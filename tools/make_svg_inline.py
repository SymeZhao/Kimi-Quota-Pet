# -*- coding: utf-8 -*-
"""
make_svg_inline.py -- 输出「纯内联属性」的 SVG

为什么还要这一版：不少导入器（Figma / XD / Sketch / 部分在线转换器）对
<style> 里定义 class 再引用的写法支持不稳，有的直接丢样式甚至拒收。这里把每个
样式都写成元素自身的属性，不带 <style>、不带 class，兼容性最好。

几何取自 art/preview/quota_rings/fig_geometry.json（由 make_badge_design_files.py 产出）。
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(HERE, "art", "preview", "quota_rings")
GEOM = os.path.join(OUT_DIR, "fig_geometry.json")
OUT = os.path.join(OUT_DIR, "badge_template_inline.svg")


def poly_d_to_attrs(d):
    return d


def main():
    G = json.load(open(GEOM, encoding="utf-8"))
    C = G["canvas"]
    out = []
    out.append('<?xml version="1.0" encoding="UTF-8"?>')
    out.append('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" '
               'viewBox="0 0 %d %d">' % (C, C, C, C))
    out.append('  <rect x="0" y="0" width="%d" height="%d" fill="#ffffff"/>' % (C, C))

    # 人物轮廓：浅填充 + 深色描边
    for sh in G["outline"]:
        b = sh["bbox"]
        out.append('  <path d="%s" transform="translate(%s,%s)" fill="#8FA0BB" '
                   'fill-opacity="0.12" stroke="#3F4A5C" stroke-width="3" '
                   'stroke-linejoin="round" stroke-linecap="round" fill-rule="evenodd"/>'
                   % (sh["d"], b["x"], b["y"]))

    # 平板
    b = G["tablet"]["bbox"]
    out.append('  <path d="%s" transform="translate(%s,%s)" fill="none" '
               'stroke="#6B7488" stroke-width="3" stroke-linejoin="round"/>'
               % (G["tablet"]["d"], b["x"], b["y"]))

    # 底板
    b = G["plate"]["bbox"]
    out.append('  <path d="%s" transform="translate(%s,%s)" fill="#1C1C20" '
               'fill-opacity="0.85"/>' % (G["plate"]["d"], b["x"], b["y"]))

    # 轨道（白 22%）+ 进度弧
    for r in G["rings"]:
        b = r["bbox"]
        out.append('  <path d="%s" transform="translate(%s,%s)" fill="%s" '
                   'fill-opacity="%s" fill-rule="evenodd"/>'
                   % (r["d"], b["x"], b["y"], r["fill"], r.get("fillAlpha", 1)))

    # 文本：所有样式内联，不用 class
    for t in G["texts"]:
        fam = ('Microsoft YaHei UI, Noto Sans CJK SC, sans-serif'
               if any(ord(ch) > 0x2E80 for ch in t["s"]) else 'Arial, sans-serif')
        out.append('  <text x="%s" y="%s" font-family="%s" font-size="%s" '
                   'font-weight="bold" fill="%s">%s</text>'
                   % (t["x"], t["y"], fam, t["size"], t["color"], t["s"]))

    out.append('</svg>')
    doc = "\n".join(out) + "\n"
    with open(OUT, "w", encoding="utf-8") as f:
        f.write(doc)
    print("svg -> %s (%.1f KB, no CSS, no classes)" % (OUT, os.path.getsize(OUT) / 1024.0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
