# Kimi 桌宠 · 差分立绘生成提示词

给 GPT-image（或同类文生图）用的提示词包。目标：画出 **Kimi 拟人角色在 4 个场景下的差分立绘**，
画完能直接替换进桌宠，让桌宠有"换表情"的能力，并且把现在"人小、平板浮在裙子前"的怪异感一起修掉。

---

## 一、先明确要什么（对照原版大肥鱼桌宠）

原版桌宠的立绘体系（`DSH-Balance-Pet\`，可直接当格式参考）：

| 项目 | 原版做法 | 为什么这样做 |
| --- | --- | --- |
| 画布 | **1024×1024 正方形**，透明底 | 桌宠控件是正方形，按**高度**缩放；正方形才不会被留白缩成小人 |
| 构图 | **半身**（头顶到大腿/腰），人物撑满画面 | 在 340~624px 的小挂件上，脸和表情才看得清 |
| 平板 | 她**双手举在胸前**，一块**纯黑空白**圆角屏，屏幕朝观众、几乎正对镜头 | 余额数字是运行时画上去的，所以屏必须是空白且尽量水平 |
| 差分 | 4 张：`expression_11 / 22 / 12 / 21` | 躯干、双手、平板、头发、光效**像素级一致**，**只有脸不同** → 切换时不跳 |
| 表情 | 11 开心（默认）、22 扣费中（眯眼皱眉 + 汗滴）、12 傲娇（撇嘴斜眼）、21 冷脸（死鱼眼） | 一图一状态，一眼能读懂 |

我们要画的 Kimi 版就是这套格式，角色换成 Kimi（白发紫瞳、藏青×白女仆风、月亮/音符/K 元素）。

**当前问题**（这次一起修）：现在的图是 1:1.79 竖构图全身像，塞进正方形后人物只占约 55% 宽，
且平板是程序化画上去的、浮在她裙前，手里还拿着长笛——所以看起来怪。

---

## 二、要喂给模型的参考图

一次对话里把这些一起上传：

| 用途 | 文件 |
| --- | --- |
| 格式 & 姿态参考（**最重要**） | `Kimi-Quota-Pet\art\preview\dsh_sprite_set.png`（我给原版 5 张拼的对照图，一张顶五张） |
| 原版单张（可选，补充细节） | `DSH-Balance-Pet\sprites\expression_11.png`、`expression_22.png`、`expression_12.png`、`expression_21.png` |
| Kimi 角色参考 ①（全身/服装/配饰） | `Kimi-Quota-Pet\art\kimi-full.jpg` |
| Kimi 角色参考 ②（五官/脸型/瞳色） | `Kimi-Quota-Pet\art\kimi-face.jpg` |
| Kimi 角色参考 ③（配色/图标感） | `Kimi-Quota-Pet\art\kimi-icon.webp` |

给模型的说明就一句：**角色长相看 Kimi 那三张；画法、构图、姿态、平板样式照大肥鱼那几张来。**

---

## 三、硬规格（4 个面板必须完全一致，逐条别改）

```
CANVAS      square 1:1. Recommended 2048×2048 (or 1024×1024). Nothing may be cropped by the edge.
FRAMING     half-body: top of head to about mid-thigh/waist. Character fills ~92% of the canvas
            height and is horizontally centered. Same camera, same zoom in every panel.
POSE        identical in every panel: upper body facing the viewer at a slight 3/4 angle,
            BOTH hands holding one tablet in front of the chest, elbows relaxed.
TABLET      one plain, BLANK dark tablet (near-black #101526, thin lighter bezel, slightly
            rounded corners). Screen faces the viewer, tilted no more than 10° from upright.
            Occupies ~50% of the canvas width, fully inside the frame, NOT covered by hair,
            fingers or clothing. The screen is EMPTY: no text, no icons, no logo, no reflections.
BACKGROUND  fully transparent if your tool supports it. Otherwise pure flat #FFFFFF white,
            absolutely nothing else: no shadow under her, no floor, no glow, no moon, no music
            notes, no sheet music, no gradient, no vignette, no frame.
STYLE       clean anime illustration, crisp line art, soft cel shading, 2-tone hair highlights,
            consistent line weight and lighting direction (soft key light from upper left).
FORBIDDEN   no text/watermark/signature anywhere, no background props, no motion lines,
            no speech bubbles, no extra characters, no colour cast on the background,
            no changes to the body/hands/tablet/hair between panels.
```

> 关于透明底：如果工具支持 `transparent background` 就直接要透明底；
> 不支持也没关系，**纯白背景反而更安全**——只要没有阴影和道具，我这边抠图一秒干净
> （上次那张图难抠，就是因为背景里有月亮、乐谱纸、脚下阴影和一堆音符）。

---

## 四、推荐做法 A：一张 2×2 四格图（姿态天然对齐）

**为什么推荐**：4 张分别生成，模型每次都会微调构图和比例，切表情时会"跳"；
一张图里画 4 格，姿态/比例/光照由同一次生成保证，我切片后再做微对齐就够了。

### 主提示词（直接整段粘贴，英文）

```
Character reference: the attached Kimi illustrations (silver-white long wavy hair, violet eyes,
navy-blue × white frilly maid-style dress with star/moon/music-note motifs, a "K" round emblem
on the chest bow with a small rainbow ribbon, silver crescent-moon + music-note hair ornament,
navy hair bow with a hanging "K" charm).
Format reference: the attached desktop-pet sprite sheet (half-body framing, both hands holding
a blank dark tablet in front of the chest).

TASK: draw a 2×2 grid of FOUR EXPRESSION PANELS of this same character — one character per cell,
four equal square cells, thin clean white gutters between them, nothing crossing the gutters.

ABSOLUTE CONSTRAINTS (identical in all four panels):
- same half-body framing (top of head to mid-thigh), same camera, same zoom, same 3/4 angle
- identical body, identical hands, identical hair, identical tablet in every panel
- both hands hold ONE plain BLANK dark tablet in front of the chest, screen facing the viewer,
  tilted at most 10°, tablet about half the cell width, fully inside the cell, screen empty
- soft key light from the upper left, same cel-shading, same line weight
- pure flat white #FFFFFF background in every cell, nothing else — no shadow, no floor, no glow,
  no moon, no music notes, no sheet music, no gradient, no frame, no text, no watermark
- absolutely nothing may be cropped by the cell edges

THE ONLY DIFFERENCES between the four panels are the FACES (and at most one tiny accent mark):
  top-left      calm confident smile, eyes open, relaxed brows            (idle / default)
  top-right     eyes squeezed shut, wincing, blushing, one small sweat    (being charged)
                drop near the temple, mouth a small frown
  bottom-left   worried: brows raised and tilted, eyes wide with a small  (quota running out)
                tear at the outer corner, mouth slightly trembling
  bottom-right  flat deadpan stare, half-lidded eyes, straight mouth,     (offline / no reading)
                no blush, no other marks
Body pose, hands, tablet, hair and lighting must be pixel-identical across the four panels.
```

### 切片后要做的（我来做）

1. 4 格切成 4 张 1024×1024
2. 抠掉白底（边界洪泛 + 只削浅色白边，保住发丝和蕾丝）
3. **对齐**：以平板外接矩形为锚点，把 4 张平移到同一位置（差分不能跳）
4. 平板取角 → 写进 `kimi_pet.ps1` 的 `qx/qy`；生成 `sprite.png` + `sprites/expression_*.png`
5. 桌宠开 4 表情模式：常态 / 扣费中 / 额度见底 / 离线

---

## 五、备选做法 B：4 张独立图

如果四格图里人物一致性总是崩，就分开画：**同一个提示词跑 4 次，只改最后那段表情描述**。

```
Character reference: the attached Kimi illustrations (silver-white long wavy hair, violet eyes,
navy-blue × white frilly maid-style dress with star/moon/music-note motifs, a "K" round emblem
on the chest bow with a small rainbow ribbon, silver crescent-moon + music-note hair ornament).
Format reference: the attached desktop-pet sprite sheet.

Draw ONE half-body portrait of this character: top of head to mid-thigh, centered, filling ~92%
of the height of a square 1:1 canvas, upper body facing the viewer at a slight 3/4 angle, both
hands holding one plain BLANK dark tablet (near-black, thin lighter bezel, rounded corners) in
front of the chest, screen facing the viewer, tilted at most 10°, screen completely empty.

Expression: <在这里粘下面任意一条>

Background: pure flat #FFFFFF white, nothing else — no shadow, no floor, no glow, no moon,
no music notes, no gradient, no frame, no text, no watermark. Nothing cropped by the edges.
Style: clean anime illustration, crisp line art, soft cel shading, soft key light from upper left.
```

四条表情行（替换 `<...>`）：

| 用途 | 英文 |
| --- | --- |
| 常态 | `calm confident smile, eyes open, relaxed brows, slight blush` |
| 扣费中 | `eyes squeezed shut, wincing, blushing hard, one small sweat drop near the temple, small frown` |
| 额度见底 | `worried, brows raised and tilted inward, eyes wide with a small tear at the outer corner, mouth slightly trembling` |
| 离线 | `flat deadpan stare, half-lidded eyes, straight mouth, no blush, no marks` |
| （备用）回升/充值 | `delighted, eyes closed in a happy arc, wide smile, a few tiny sparkles around the head only` |

---

## 六、想保持角色一致，再补这几条

同一角色多次生成容易"长歪"，可以追加：

```
Keep the character design EXACTLY as in the reference: the same face shape and eye shape,
the same violet iris colour, the same silver-white hair with the same parting and the same
crescent-moon + music-note hair ornament on her left side, the same "K" chest emblem with the
rainbow ribbon, the same navy × white outfit with star/moon/music-note embroidery.
Do not restyle, do not change her age, do not add or remove accessories.
```

---

## 七、生成得不对时，这样追加指令

| 症状 | 追加一句 |
| --- | --- |
| 4 格姿态/大小不一致 | `All four panels must share the exact same body, pose and scale — treat the body as one drawing that is copied four times, and change ONLY the facial features.` |
| 平板上有字/图案 | `The tablet screen must be completely empty dark glass — no text, no letters, no "K", no icons, no reflections.` |
| 背景又跑出月亮/音符/影子 | `Remove every background element. The background must be pure flat white, with no shadow under the character and no decorative props of any kind.` |
| 人物被裁掉 | `Zoom out slightly so the whole head, both hands and the entire tablet are inside the frame with a small margin.` |
| 平板歪太多 | `Hold the tablet almost straight: no more than 10 degrees of tilt, screen squarely facing the viewer.` |
| 画成全身 | `Crop to a half-body portrait: from the top of her head to about her waist. Do not show legs or feet.` |
| 只有一张里有彩虹光束 | `No rainbow beam or any other effect in any panel.` |

---

## 八、拿到图我会做什么（你不用管，列出来是让你知道要什么格式）

1. 切片 + 抠图（纯白底最好抠；透明底直接用）
2. 以平板为锚点做四张对齐，检查差分跳不跳
3. 输出 `sprite.png`（1720² 方形）+ `sprites/expression_11/12/21/22.png`
4. 平板矩形取角 → 抄进 `kimi_pet.ps1` 的 `PanelQuadX/Y`（源图像素，顺序 TL/TR/BR/BL，额度数字正好落在她举的屏上）
5. 把两个新状态接进去：**额度见底**（额外额度低于阈值时）、**离线**（读不到令牌时）
6. 跑一遍 `--shot` 出图给你看，不满意就调（平板位置/大小只是一行常量）

---

## 九、验收清单（我拿到图会逐条查）

- [ ] 四格是 1:1 正方形、等分、四张的**躯干/手/平板/头发**能对齐到 1~2px 内
- [ ] 平板是空白深色屏、朝向观众、倾角 ≤10°、四边都在画面内、没被头发或手指遮住
- [ ] 背景是纯白或透明，**没有**阴影/月亮/音符/乐谱/渐变/边框
- [ ] 没有文字、水印、签名、彩虹光束、多余角色
- [ ] 头到腰的半身构图，人物占满高度，脸够大（缩小到 340px 后表情仍可辨认）
- [ ] 白发/白裙边缘干净（没有和背景糊在一起），缩到 340px 后没有白边
- [ ] 四张的脸型、瞳色、发饰、"K" 胸针完全一致

---

## 十、本轮实测补充（gpt-image-2.5-sunburst 实跑结果）

实际的提示词文件、来源追溯与可复现流程见 `prompts/00-提示词方法论.md`，
可直接套用的骨架见 `prompts/_模板-生成提示词.md`。
**角色设定锁、配色、各类产出物（差分立绘 / 便签卡 / Q 版）规格、质检指标、踩坑表、成本**见
[`Kimi拟人绘画总纲.md`](Kimi拟人绘画总纲.md)——绘画相关的事先查那份总纲，再回到本文看四格规格。两条最值钱的实测结论：

1. **一张图出 2×2 四格是对的**：提示词里加上"把身体当成一张图复制四份"之后，四格两两最优平移为
   **0px**，差异 >25 灰度的像素只有 **0.02%~0.03%** —— 切表情不会跳（比本文 §九 的 1~2px 要求更严）。
   另外：两次**独立生成**之间连蝴蝶结/蕾丝细节都会漂移，所以"分开画四张"更难保持一致。
2. **改某一格不要整张回喂**：实测整张四格图回喂做定向修改时，模型会"原样重绘"（逐格 MAD 6.6~7.2、
   差异像素仅 0.03%），白费一次调用；正确做法是**把那一格裁出来单独喂**，并在提示词首句写明
   `This is ONE expression panel cropped out of a 2x2 sprite sheet`。这样改完，
   平板包围盒与其余各格完全对齐（dx=dy=dw=dh=0），身体不会被带偏。

> 另注：网关对 `size` 参数的遵守并不可靠（请求 1024² 实收 1254²），拿到图后要按目标格子尺寸统一缩放。

---

## 十一、Micro 窗口模式：无平板立绘（多参考图 2×2 原生四表情 + 身体像素锁定）

`Micro` 模式加载 `sprites_micro/expression_{11,22,12,21}.png`（`1024×1024` 正方形透明底 RGBA，四张同姿态像素级对齐）。当前内置四张 = **正比坐姿敲笔记本**（笔记本放在腿上、人物低头看屏幕而非看镜头、画面下沿由裙摆/围裙与发梢形成自然弧形轮廓），顺序与 Standard 一致：`11` 常态微笑、`22` 扣费忍痛、`12` 余量低/担忧、`21` 离线死鱼眼。`LoadMicroArt` 用 `using (Bitmap tmp = new Bitmap(p)) { new Bitmap(tmp); }` 内存克隆读取，同名覆盖不锁文件，但重启桌宠才会重新加载新 PNG。

### 为什么不再用「空白脸素体 + 贴旧五官」
早期试验过单张抱臂空白脸底图叠旧五官（眼间距缩到 `0.84`、椭圆 ROI 只抠眼嘴），实测容易显「五官挤、缺眉毛鼻影、跨底图肤色补丁」。改成 **AI 一次画 2×2 四张原生脸**后，眉毛、眼型、腮红、鼻影、汗滴、泪滴一起生成，气质和脸型比例天然协调。

### 最终有效的生成流程（302 `gpt-image-2.6-sunburst`）
1. **接口与参数**：`POST https://api.302api.com/v1/images/edits`（Base URL 必须是 `api.302api.com`，key 读用户环境变量 `AI302_API_KEY`，绝不打印或写日志）。`size=2048x2048`、`quality=medium`、**不传 `background` 参数**（提示词指定纯白 `#FFFFFF` 底，避免接口透明参数与白底提示词打架）。多参考图在 multipart 里用 **`image[]` 字段重复上传**（302 实测支持）：
   - `image[]` 第 1 张：`sprites/expression_11.png` → 管脸、虹膜、鼻影、画风、头发质感、正比比例和服装配饰；提示词明写**忽略她手里的平板**、**不要学她看镜头的眼神**。
   - `image[]` 第 2 张：干净的坐姿腿放笔记本动作参考（本项目用本地 `sit_base_v2.png`）→ 只管「坐姿 + 笔记本放腿上 + 双手在键盘上」动作；提示词明写**忽略它的 Q 版头身比和空白脸**。单图 edit 若只喂 Q 版参考会继承圆脸大眼，所以必须用 `image[]` 分开喂。
2. **2×2 提示词骨架**（完整实测提示词在本地 `promo/micro_gen/prompt_grid_std_sit_v3.txt`）要点：
   - 四格等大正方形、以整张图**精确水平/垂直中线**分隔，纯白 `#FFFFFF` 底、无彩色格线/边框/数字标签；每格人物高度约占格高 `78%`，距中线和外边各留 `>=7%` 白边、绝不跨线。切格前先验证中线 ±16px 非白像素为 0，再按 `W/2, H/2` 精确四等分切。
   - `Treat the body as ONE drawing copied four times; change ONLY the facial features.`
   - **必须明写视线落点**（`looking down-right AT the laptop screen, NOT at the viewer`），否则模型默认画成看镜头敲电脑，非常别扭。
   - **眼距与外眼角**：写 `narrow natural eye spacing (NOT wide-set)` 和 `SHORT softly curved outer lash tips`；不要只写 `sharp winged upper eyelashes`，否则左眼外角会拉出 40px 级的长针形眼线刺。`21` 要写跟头部倾角一致的斜眼线（`sloping parallel to her tilted eyebrows, NOT horizontal, NOT ruler-straight`）。
   - `22` 直接写死紧凑尖角 `><` 闭合睫毛（`angular chevron-shaped ">" and "<"`、`compact size without long spikes`）+ 双颊腮红 + 左太阳穴小汗滴 + 小波浪皱眉嘴，避免返工。
   - **自然弧形底边**：裙摆/围裙垂盖住大腿，左右发梢、裙摆、笔记本角最低点**高低错开 30–80px** 形成圆弧形 U/V 轮廓，禁止平直水平裁边和桌面/椅子/地面阴影。无电量图标、无乱线涂鸦、无菠萝贴纸（后盖统一小圆 K 标）。
3. **本地后处理（0 接口费）**：
   - 白底抠图复用 `tools/kimi_grid_check2.py` 的边界洪泛法（`GaussianBlur(1.6)` + `floodfill(thresh=42)` + 只削近白边），白发白裙内部不会被漏穿；黑底/绿底压力测试验证无白框无镂空。
   - **不要**用 `to_square` 按各张非透明 bbox 各自重裁缩放（会引入 1px 尺度差）。直接用整格统一缩放，按笔记本/手部区域最小 MAD 求整数平移（v3 四格实测全为 `(dx=0, dy=0)`）。
   - **身体像素锁定（可选但推荐）**：以 `11` 为基准，定义覆盖眉毛/双眼/鼻/腮红/嘴以及汗滴、泪滴小椭圆区域的软遮罩（羽化约 6px），遮罩外用 `11` 的像素覆盖，**alpha 通道四张全部直接用 `11` 的**。这样身体、头发、手、笔记本、裙摆数学意义上零抖动，同时完整保留 AI 原生脸与汗滴泪滴。替换 `sprites_micro/` 前先备份旧图，验收跑 `--micro`（看 `verdict: OK`）与 Standard `--shot`（看 `shot ok`）。

### 本地修脸与下载踩坑记录
- **不要在跨发丝/皮肤交界处长刺上用纵向插值补背景**：实测会在睫毛根部留下竖直肤色色块和台阶，肉眼可见，不如提示词重抽干净。局部「两眼平滑高斯内推眼距」是连续的（嘴在中线推力抵消），若需小幅度调眼距可用连续重映射，别用皮肤补丁覆盖五官。
- **302 大响应下载偶发断流**：Python `urllib` 下载 7MB JSON 曾出现 `IncompleteRead`（图可能已在上游生成计费但没传全）。改用 Windows `curl.exe`（`--http1.1`、`retry = 0`、原始响应先 `output` 落盘再解析、API Key 只从标准输入 config 传入不落盘不进命令行参数）更稳；本机自动化生图脚本务必**零自动重试、零参数回退**，失败立刻停给用户看，防止额度超支。
- 临时回退占位图可用 `tools/kimi_make_micro_placeholders.py` 生成。
