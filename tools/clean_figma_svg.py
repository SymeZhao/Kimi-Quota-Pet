# -*- coding: utf-8 -*-
"""
clean_figma_svg.py -- 把 Figma 导出的 SVG 收拾成合法、可再导入的版本

Figma 导出的 SVG 有两个常年坑：
  1) 重复属性：同一个元素上出现两次 style="..."，这是**非法 XML**，严格的解析器
     直接报 "duplicate attribute" 并拒绝加载（浏览器宽松，设计工具不一定）。
  2) 画板偏移：导出时把画板在页面里的位置写进了坐标（这里是 +170.33/+35），
     viewBox 也跟着变大，导进来的东西就带着一圈空白或错位。

处理方式：
  * 把同一元素上重复的 style 合并成一条（逐条声明去重，后者覆盖前者）；
  * 用 clipPath 里那颗矩形算出真实内容框，直接把 viewBox 设成它，
    这样不用改任何一个 path 的坐标，偏移就消失了；
  * 顺手删掉 x/y/width/height 全是 0 的空矩形。
"""

import os
import re
import sys
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(HERE, "art", "preview", "quota_rings")


def merge_style_decls(a, b):
    """把两条 style 的声明合并，后者覆盖前者。"""
    def parse(t):
        out = {}
        for part in t.split(";"):
            if ":" in part:
                k, v = part.split(":", 1)
                out[k.strip()] = v.strip()
        return out
    d = parse(a)
    d.update(parse(b))
    return ";".join("%s:%s" % kv for kv in d.items())


def fix_duplicate_style(s):
    n = 0
    # 同一个标签里可能出现多次 style="..."，逐个合并
    def repl(m):
        nonlocal n
        vals = re.findall(r'style="([^"]*)"', m.group(0))
        merged = vals[0]
        for v in vals[1:]:
            merged = merge_style_decls(merged, v)
        n += 1
        head = re.sub(r'\s*style="[^"]*"', "", m.group(0))
        return head + ' style="%s"' % merged
    # 匹配「含至少两个 style 属性」的开标签
    s = re.sub(r'<[a-zA-Z][^>]*?(?:style="[^"]*"\s*){2,}[^>]*?>', repl, s)
    return s, n


def content_box(s):
    m = re.search(r'<clipPath[^>]*>\s*<path\s+d="([^"]+)"', s)
    if not m:
        return None
    nums = [float(x) for x in re.findall(r'-?\d+\.?\d*', m.group(1))]
    xs, ys = nums[0::2], nums[1::2]
    return min(xs), min(ys), max(xs) - min(xs), max(ys) - min(ys)


def find_clip_group_end(s):
    """返回画板裁剪组的结束位置（</g> 之后的下标）。"""
    m = re.search(r'<g[^>]*clip-path="[^"]*"[^>]*>', s)
    if not m:
        return None, None
    start = m.start()
    i = m.end()
    depth = 1
    while i < len(s):
        nxt_open = s.find("<g", i)
        nxt_close = s.find("</g>", i)
        if nxt_close < 0:
            return None, None
        if 0 <= nxt_open < nxt_close:
            depth += 1
            i = nxt_open + 2
        else:
            depth -= 1
            i = nxt_close + 4
            if depth == 0:
                return start, i
    return None, None


def path_bbox_ml(d):
    """只按 M/L 数字对取包围盒（徽章这些路径都是折线，不含曲线）。"""
    nums = [float(x) for x in re.findall(r'-?\d+\.?\d*', d)]
    xs, ys = nums[0::2], nums[1::2]
    if not xs or not ys:
        return None
    return min(xs), min(ys), max(xs), max(ys)


def wrap_orphans(s):
    """把落在裁剪组之外（画板之外）的图形收进一个 translate 组里，对齐回画板。"""
    _, end = find_clip_group_end(s)
    if end is None:
        return s, None
    tail_start = end
    # <defs> 绝不能包进 translate 组：clipPath 是给画板裁剪用的，跟着平移会把
    # 裁剪区一起挪走（实测挪了 160px，人物右半边直接被切掉）。
    defs_at = s.find("<defs", tail_start)
    tail_end = defs_at if defs_at >= 0 else s.rfind("</svg>")
    if tail_end <= tail_start:
        return s, None
    tail = s[tail_start:tail_end]
    rest = s[tail_end:]
    if not tail.strip():
        return s, None

    # 用第一条折线路径（徽章底板）算它当前在哪
    m = re.search(r'<path[^>]*\sd="([^"]+)"', tail)
    if not m:
        return s, None
    bb = path_bbox_ml(m.group(1))
    if not bb:
        return s, None

    box = content_box(s)
    if not box:
        return s, None
    fx, fy = box[0], box[1]
    dx, dy = fx - bb[0], fy - bb[1]
    if abs(dx) < 0.5 and abs(dy) < 0.5:
        return s, None

    wrapped = ('\n<g transform="translate(%.6f,%.6f)">' % (dx, dy)
               + tail.rstrip() + '\n</g>\n')
    s = s[:tail_start] + wrapped + rest
    return s, (dx, dy)


def retarget_badge_texts(s, geom_path):
    """Figma 导入 .fig 时会把 TEXT 节点按它自己的字体度量重新排版，我这版文字框
    尺寸是估算的，结果四段徽章文字被甩得满画板都是（周字甚至出了左边界）。
    这里把它们整组删掉，按运行时真实坐标重新写成 <text>。"""
    import json
    G = json.load(open(geom_path, encoding="utf-8"))
    targets = [t for t in G["texts"] if t["name"].startswith(("readout", "tag"))]
    if not targets:
        return s, 0

    box = content_box(s)
    if not box:
        return s, 0
    ax, ay = box[0], box[1]

    # 找到包住徽章的那层 translate 组，清掉里面的 <g>（都是被重排坏的文字）
    m = re.search(r'<g transform="translate\(([-\d.]+),([-\d.]+)\)">', s)
    if not m:
        return s, 0
    start = m.start()
    depth, i = 1, m.end()
    while i < len(s):
        nxt_open = s.find("<g", i)
        nxt_close = s.find("</g>", i)
        if nxt_close < 0:
            return s, 0
        if 0 <= nxt_open < nxt_close:
            depth += 1; i = nxt_open + 2
        else:
            depth -= 1; i = nxt_close + 4
            if depth == 0:
                break
    end = i
    inner = s[m.end():end - 4]
    inner = re.sub(r"<g\b[^>]*>.*?</g>", "", inner, flags=re.S)

    CJK = ('Microsoft YaHei UI, Noto Sans CJK SC, sans-serif')
    for t in targets:
        fam = CJK if any(ord(c) > 0x2E80 for c in t["s"]) else "Arial, sans-serif"
        inner += ('\n<text x="%.2f" y="%.2f" font-family="%s" font-size="%.2f" '
                  'font-weight="bold" fill="%s">%s</text>'
                  % (t["x"], t["y"], fam, t["size"], t["color"], t["s"]))
    s = s[:m.end()] + inner + s[end - 4:]
    return s, len(targets)


def main(src, dst):
    s = open(src, encoding="utf-8").read()
    s, merged = fix_duplicate_style(s)
    # 删掉全 0 的空矩形
    s = re.sub(r'<rect\s+x="0"\s+y="0"\s+width="0"\s+height="0"[^>]*/>\s*', "", s)

    box = content_box(s)
    if box:
        x, y, w, h = box
        s = re.sub(r'<svg ([^>]*?)width="[^"]*"\s+height="[^"]*"\s+viewBox="[^"]*"',
                   '<svg \\1width="%.0f" height="%.0f" viewBox="%.4f %.4f %.4f %.4f"'
                   % (w, h, x, y, w, h), s, count=1)
        print("viewBox -> %.4f %.4f %.4f %.4f (offset removed)" % (x, y, w, h))
        s = s  # 保持原样，wrap_orphans 会用到 content_box

    s, moved = wrap_orphans(s)
    if moved:
        print("badge re-aligned into artboard by (%.2f, %.2f)" % moved)
    s, nfix = retarget_badge_texts(s, os.path.join(OUT_DIR, "fig_geometry.json"))
    if nfix:
        print("badge texts re-authored at runtime coordinates: %d" % nfix)
    open(dst, "w", encoding="utf-8").write(s)
    print("merged duplicate style attrs: %d" % merged)
    try:
        ET.fromstring(open(dst, encoding="utf-8").read())
        print("XML: OK")
    except Exception as e:
        print("XML: STILL INVALID ->", e)
        return 1
    print("wrote %s (%.1f KB)" % (dst, os.path.getsize(dst) / 1024.0))
    return 0


def main_asis(src, dst):
    """只修合法性，一个坐标都不动 —— 完全保留导出时的位置关系。"""
    s = open(src, encoding="utf-8").read()
    s, merged = fix_duplicate_style(s)
    s = re.sub(r'<rect\s+x="0"\s+y="0"\s+width="0"\s+height="0"[^>]*/>\s*', "", s)
    open(dst, "w", encoding="utf-8").write(s)
    print("merged duplicate style attrs: %d (coordinates untouched)" % merged)
    try:
        ET.fromstring(open(dst, encoding="utf-8").read())
        print("XML: OK")
    except Exception as e:
        print("XML: STILL INVALID ->", e)
        return 1
    print("wrote %s (%.1f KB)" % (dst, os.path.getsize(dst) / 1024.0))
    return 0


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    asis = "--asis" in sys.argv
    src = args[0] if args else r"C:\Users\Yunyi\Downloads\Page 1.svg"
    default_name = "kimi_quota_template_asis.svg" if asis else "kimi_quota_template_figma.svg"
    dst = args[1] if len(args) > 1 else os.path.join(OUT_DIR, default_name)
    sys.exit(main_asis(src, dst) if asis else main(src, dst))
