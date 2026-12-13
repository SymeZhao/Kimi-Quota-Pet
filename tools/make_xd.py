# -*- coding: utf-8 -*-
"""
make_xd.py -- 把徽章版面打包成 Adobe XD 的 .xd

XD 没公开格式文档，但结构是社区摸清的（见 folioscope / figcraft / xd2svg 的反向工程）：
  mimetype                                  必须是第一个条目且不压缩
  manifest                                  JSON，列出 artwork / pasteboard / artboard-<id>
  artwork/artboard-<id>/graphics/graphicContent.agc   该画板的图层树（JSON）
  artwork/pasteboard/graphics/graphicContent.agc      画板外的内容（留空）
  resources/graphics/graphicContent.agc     渐变与裁剪路径（留空即可）
  interactions/interactions.json            原型交互（留空）
  META-INF/metadata.xml
  preview.png / thumbnail.png

为避免猜错图层字段，这里只写**矢量形状**（人物轮廓 / 平板 / 徽章底板 / 两个轨道环 /
两个进度弧）。文字没有写进去 —— XD 的文本节点结构猜测成分太大，宁可少写也不写错。
文字请在设计工具里补，或直接用同目录的 .fig（那里文字是完整的原生文本层）。
"""

import json
import os
import sys
import zipfile

from PIL import Image

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(HERE, "art", "preview", "quota_rings")
GEOM = os.path.join(OUT_DIR, "fig_geometry.json")
OUT = os.path.join(OUT_DIR, "kimi_quota_template.xd")
PREVIEW = os.path.join(OUT_DIR, "badge_outline_preview.png")

MIMETYPE = "application/vnd.adobe.sparkler.project+dcxucf"
ARTBOARD_ID = "artboard-a1"


def solid(value):
    """XD 的颜色是 0xRRGGBB 整数 + alpha。"""
    return {"type": "solid", "color": {"mode": "RGB", "value": value}}


def layer_path(name, bbox, d, fill_rgb=None, fill_a=1.0):
    shape = {"type": "path", "path": d}
    lay = {
        "type": "shape",
        "name": name,
        "transform": [1, 0, 0, 1, bbox["x"], bbox["y"]],
        "shape": shape,
        "style": {},
    }
    if fill_rgb is not None:
        lay["style"]["fill"] = solid(fill_rgb)
        if fill_a < 1.0:
            lay["style"]["fill"]["color"]["alpha"] = fill_a
    else:
        lay["style"]["fill"] = {"type": "none"}
    return lay


def build_layers(G):
    layers = []
    for sh in G["outline"]:
        layers.append(layer_path(sh["name"], sh["bbox"], sh["d"], 0x8FA0BB, 0.12))
    layers.append(layer_path(G["tablet"]["name"], G["tablet"]["bbox"], G["tablet"]["d"],
                             None))
    layers.append(layer_path(G["plate"]["name"], G["plate"]["bbox"], G["plate"]["d"],
                             0x1C1C20, 0.85))
    for r in G["rings"]:
        rgb = int(r["fill"].lstrip("#"), 16)
        layers.append(layer_path(r["name"], r["bbox"], r["d"], rgb, r.get("fillAlpha", 1.0)))
    return layers


def main():
    if not os.path.isfile(GEOM):
        print("missing %s (run tools/make_badge_design_files.py first)" % GEOM)
        return 1
    G = json.load(open(GEOM, encoding="utf-8"))
    canvas = G["canvas"]

    layers = build_layers(G)

    manifest = {
        "id": "kimi-quota-template",
        "name": "Kimi quota template",
        "version": "1.0.0",
        "children": [{
            "path": "artwork",
            "name": "artwork",
            "children": [
                {"path": "pasteboard", "name": "pasteboard"},
                {"path": ARTBOARD_ID, "name": "Kimi pet 1024",
                 "uxdesign#bounds": {"x": 0, "y": 0, "width": canvas, "height": canvas}},
            ],
        }],
    }

    artboard = {
        "version": "1.6.0",
        "manifestType": "artwork",
        "positionUnits": "pixels",
        "resources": {"href": "resources/"},
        "children": [{
            "type": "artboard",
            "name": "Kimi pet 1024",
            "width": canvas,
            "height": canvas,
            "style": {"fill": solid(0xFFFFFF)},
            "artboard": {"children": layers},
        }],
    }

    pasteboard = {"version": "1.6.0", "manifestType": "artwork",
                  "positionUnits": "pixels", "children": []}
    resources = {"version": "1.6.0", "manifestType": "artwork",
                 "positionUnits": "pixels", "resources": {"href": "resources/"},
                 "children": []}
    interactions = {"version": "1.0.0", "artboards": {}, "interactions": []}
    metadata = ('<?xml version="1.0" encoding="UTF-8"?>'
                '<x:xmpmeta xmlns:x="adobe:ns:meta/">'
                '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
                '<rdf:Description xmlns:xd="http://ns.adobe.com/xd/1.0/">'
                '<xd:artboards>1</xd:artboards></rdf:Description></rdf:RDF></x:xmpmeta>')

    png = None
    if os.path.isfile(PREVIEW):
        im = Image.open(PREVIEW).convert("RGB")
        if im.size != (canvas, canvas):
            im = im.resize((canvas, canvas))
        tmp = os.path.join(os.environ.get("TEMP", "."), "_xd_thumb.png")
        im.thumbnail((256, 256))
        im.save(tmp, "PNG")
        png = open(tmp, "rb").read()
        os.remove(tmp)

    with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as z:
        # mimetype 必须第一个且 STORED
        zi = zipfile.ZipInfo("mimetype")
        zi.compress_type = zipfile.ZIP_STORED
        z.writestr(zi, MIMETYPE)
        z.writestr("manifest", json.dumps(manifest))
        z.writestr("interactions/interactions.json", json.dumps(interactions))
        z.writestr("artwork/pasteboard/graphics/graphicContent.agc", json.dumps(pasteboard))
        z.writestr("artwork/%s/graphics/graphicContent.agc" % ARTBOARD_ID, json.dumps(artboard))
        z.writestr("resources/graphics/graphicContent.agc", json.dumps(resources))
        z.writestr("META-INF/metadata.xml", metadata)
        if png:
            z.writestr("preview.png", png)
            z.writestr("thumbnail.png", png)
    print("xd -> %s (%.1f KB, %d layers)" % (OUT, os.path.getsize(OUT) / 1024.0, len(layers)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
