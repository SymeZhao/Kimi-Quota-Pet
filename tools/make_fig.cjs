// make_fig.cjs -- 用 openfig-core 生成真正的 .fig
// 依赖：在一个临时目录里 pnpm add openfig-core，然后把 node_modules 放到本脚本同级。
// 用法：node make_fig.cjs <fig_geometry.json> <out.fig>
// 几何来自 tools/make_badge_design_files.py（会写出 fig_geometry.json）。

// make_fig.js -- 用 openfig-core 生成真正的 .fig（Figma 原生文件）
// 数据源：tools/make_badge_design_files.py 输出的 JSON 几何（由 Python 侧生成）
// 用法：node make_fig.js geometry.json kimi_quota_template.fig
const fs = require('fs');
const zlib = require('zlib');
const {
  createEmptyFigDoc, appendVectorPayloadToDocument, makeSolidPaint,
  encodeFigParts, assembleCanvasFig, createFigZip, parseFigBinary,
} = require('openfig-core');

const [, , geomPath, outPath] = process.argv;
const G = JSON.parse(fs.readFileSync(geomPath, 'utf8'));

const doc = createEmptyFigDoc();
const changes = doc.message.nodeChanges;
const page = changes.find(n => n.type === 'CANVAS' && !n.internalOnly);
let localID = 3;

function nextGuid() { return { sessionID: 0, localID: localID++ }; }

// 子节点顺序位：a, b, ..., z, aa, ab ...
function pos(i) {
  let s = '', n = i;
  do { s = String.fromCharCode(97 + (n % 26)) + s; n = Math.floor(n / 26) - 1; } while (n >= 0);
  return s;
}

function baseNode(type, name, parentGuid, order, x, y, w, h) {
  return {
    guid: nextGuid(),
    parentIndex: { guid: parentGuid, position: pos(order) },
    phase: 'CREATED',
    type, name,
    visible: true, opacity: 1,
    transform: { m00: 1, m01: 0, m02: x, m10: 0, m11: 1, m12: y },
    size: { x: w, y: h },
    strokeWeight: 0, strokeAlign: 'CENTER', strokeJoin: 'ROUND',
  };
}

function paint(hex, alpha) {
  const p = makeSolidPaint(hex);
  if (alpha !== undefined && p.color) p.color.a = alpha;
  return p;
}

// ---- 画板（FRAME） ---------------------------------------------------------
const frameGuid = nextGuid();
const frame = {
  ...baseNode('FRAME', 'Kimi pet 1024', page.guid, 2, 0, 0, G.canvas, G.canvas),
  guid: frameGuid,
  fillPaints: [paint('#FFFFFF', 1)],
  frameMaskDisabled: false,
  backgroundColor: { r: 1, g: 1, b: 1, a: 1 },
};
changes.push(frame);

let order = 0;

// ---- 向量形状（每块都是「一个区域」，孔洞用第二条子路径 + evenodd） --------
function addVector(name, bbox, svgPath, fillHex, fillAlpha, strokeHex, strokeWeight) {
  const { x, y, w, h } = bbox;
  const payload = appendVectorPayloadToDocument(doc, {
    width: w, height: h,
    fillPaths: [{ svgPath, windingRule: 'ODD' }],
  });
  const node = baseNode('VECTOR', name, frameGuid, order++, x, y, w, h);
  node.fillGeometry = payload.fillGeometry;
  node.strokeGeometry = payload.strokeGeometry;
  node.vectorData = payload.vectorData;
  if (fillHex) node.fillPaints = [paint(fillHex, fillAlpha)];
  if (strokeHex) {
    node.strokePaints = [paint(strokeHex, 1)];
    node.strokeWeight = strokeWeight || 3;
    node.strokeJoin = 'ROUND';
  }
  changes.push(node);
  return node;
}

// 人物轮廓
for (const sh of G.outline) addVector(sh.name, sh.bbox, sh.d, '#8FA0BB', 0.12, '#3F4A5C', 3);
// 平板
addVector(G.tablet.name, G.tablet.bbox, G.tablet.d, null, null, '#6B7488', 3);
// 徽章底板 + 轨道 + 进度弧（弧是实心扇环）
addVector(G.plate.name, G.plate.bbox, G.plate.d, '#1C1C20', 0.85, null, 0);
for (const ring of G.rings) addVector(ring.name, ring.bbox, ring.d, ring.fill, ring.fillAlpha, null, 0);

// ---- 文本 -----------------------------------------------------------------
function addText(str, x, y, size, hex, name) {
  const w = Math.max(24, size * 0.62 * str.length);
  const h = size * 1.3;
  const node = baseNode('TEXT', name, frameGuid, order++, x, y - size * 0.98, w, h);
  node.textData = { characters: str };
  node.fontSize = size;
  node.fontName = { family: 'Inter', style: 'Bold', postscript: 'Inter-Bold' };
  node.textAlignHorizontal = 'LEFT';
  node.textAlignVertical = 'TOP';
  node.textAutoResize = 'WIDTH_AND_HEIGHT';
  node.fillPaints = [paint(hex, 1)];
  node.lineHeight = { value: size * 1.2, units: 'PIXELS' };
  changes.push(node);
}

for (const t of G.texts) addText(t.s, t.x, t.y, t.size, t.color, t.name);

// ---- 编码 + 打包 ----------------------------------------------------------
const parts = encodeFigParts(doc);
const messageCompressed = zlib.zstdCompressSync(Buffer.from(parts.messageRaw), {
  params: { [zlib.constants.ZSTD_c_compressionLevel]: 3 },
});
const canvasFig = assembleCanvasFig({
  prelude: parts.prelude,
  version: parts.version,
  schemaCompressed: parts.schemaCompressed,
  messageCompressed: new Uint8Array(messageCompressed),
  passThrough: parts.passThrough,
});
const figZip = createFigZip({
  canvasFig,
  meta: { file_name: 'Kimi quota template', version: 1 },
  thumbnail: undefined,
  images: new Map(),
});
fs.writeFileSync(outPath, Buffer.from(figZip));
console.log('wrote', outPath, figZip.length, 'bytes');

// ---- 回读验证 -------------------------------------------------------------
const back = parseFigBinary(canvasFig);
console.log('round-trip: nodes =', back.message.nodeChanges.length,
  ' types =', [...new Set(back.message.nodeChanges.map(n => n.type))].join(','));
const vec = back.message.nodeChanges.filter(n => n.type === 'VECTOR');
console.log('vectors:', vec.length, ' blobs:', (back.message.blobs || []).length);
