# 项目维护约定

本仓库是 **Kimi 额度桌宠**（Windows 单平台）。界面外壳移植自 [VKmich16/VK-1](https://github.com/VKmich16/VK-1) 的
Windows 版 v3（MIT），数据层与显示口径为本仓库自行实现。改动前请先读本文件。

## 通用

- **不要提交个人数据**：`kimi_pet.log`、`kimi_quota.log`、`state.ini`、`kimi_quota_sample.json`、
  `_shot*.png`、`art/generated/**` 都已在 `.gitignore` 里。提交前跑一次 `git status --porcelain` 确认为空。
- 代码里**不得出现任何令牌内容**：日志、错误信息、`Console.WriteLine` 一律不许带 `access_token` / `refresh_token`。
- 立绘是本项目自备素材，**不适用代码的 MIT 许可**；`LICENSE` 末尾的「素材说明」要保持同步。
  `sprites_micro/` 是 Micro 窗口模式用的无平板立绘（`1024×1024` 正方形透明底 RGBA、四张同姿态对齐，同样不适用 MIT），
  与标准 `sprites/` 分开存放。当前内置立绘 = **正比坐姿敲笔记本（笔记本放腿上、低头看屏幕）原生四表情差分**：由 302 Sunburst `/images/edits` 一次出 2×2 四格图（`image[]` 双参考图：Standard `11` 锁脸/画风/正比比例 + 坐姿参考图锁动作），本地切格洪泛抠白底（四格最佳平移全为 `(0,0)`）后**以 `11` 为基准锁定脸部软遮罩外的全部像素与 alpha** 合成；换图同名覆盖四个 PNG 后需重启生效。流程与踩坑见 `art/Kimi差分立绘-生成提示词.md` 第十一节。
  `LoadMicroArt` 必须用 `using (Bitmap tmp = new Bitmap(p)) { new Bitmap(tmp); }` 内存克隆读取：`new Bitmap(path)` 会被 GDI+ 永久锁文件，导致换图覆盖报占用。占位回退生成脚本：`tools/kimi_make_micro_placeholders.py`。

## 代码约定

- `kimi_pet.ps1`、`kimi_quota.ps1`、`.vbs`、`.cmd` **必须保持纯 ASCII**：
  Windows PowerShell 5.1 读取无 BOM 的脚本时按 ANSI 解码，脚本里直接写中文会乱码甚至解析失败。
  界面中文一律用 C# 的 `\uXXXX` 转义（例如 `"\u5269\u4F59\u989D\u5EA6"`）。
- `.md` 用 UTF-8（给记事本看的可带 BOM）；`.py`、`.json` 用 UTF-8。
- 改完 `kimi_pet.ps1` 至少做两步验证：
  1. PowerShell 语法：`[System.Management.Automation.Language.Parser]::ParseFile(...)`
  2. 真机编译 + 出图：`powershell -NoProfile -ExecutionPolicy Bypass -File kimi_pet.ps1 --shot`
     （内嵌 C# 是运行时编译的，语法没错不代表能编译；`--shot` 会打印 `shot ok` 并写出截图）

## 素材与坐标

- 四张表情必须**同姿态、像素级对齐**（跨图误差 ≤ 2px），否则切换时人物会跳。
  素材流程：`tools/kimi_grid_check2.py`（切图 + 抠图 + 按平板对齐）→ `tools/kimi_make_sprites.py`（缩放并写出 sprite）。
- 平板文字与月条共用 `kimi_pet.ps1` 的 `PanelQuadX/Y`（顺序 TL, TR, BR, BL，单位是**源图像素**），当前由 `sprite.png` 黑色内屏实测四角向中心收 3% 得到（倾角约 -6.4°）。
  换立绘素材后必须重测更新，并让 `--panelcheck`、`--corners`、`--shot` 验证；不要再给月条单独加旋转补偿。
  只有改动美术平板生成工具本身时，才走 `tools/kimi_make_assets.py` 顶部的 `PX/PY/PW/PH` 流程。

## 已知坑（都踩过，别再踩）

| 坑 | 说明 |
| --- | --- |
| leveldb 只取第一条记录 | 本地存储的 `.log` 是**追加写**的，同一文件里躺着多枚历史 token。必须扫全部文件、全部记录，取未过期里 `exp` 最大的那枚；只取第一条会让桌宠报"读不到 token" |
| 换表情走 `Relayout()` | 会重算缩放图、红色受击层、命中图并重新分配整屏画布（这台桌面约 100ms 级），扣费动画因此发闷。现用**表情缓存**（`EnsureMoodCache`）+ `_moodChanged` 标记修复，改渲染时别把这条路径弄丢 |
| 把窗口缩成挂件大小 | 试过：能省掉每帧 20MB 推送，但 `飘字带 / 擦除掩码 / 命中图` 全是屏幕坐标系写的，会抛"参数无效"。要做必须先审计所有相关矩形 |
| 写死的停靠角 | `SyncWindowModeInternal()` 里曾把停靠位置写死成左下，`corner=right` 时一换表情就被拽回左边。任何重排路径都要走同一套停靠计算 |
| 轮询与扣费节奏 | 轮询 10s（`DSHPET_POLL_MS`），扣费 cue 间隔 0.2s（`CueGapSec`）。两者别混为一谈 |
| 扣费步长不得按模式改成 1 | 单步量子固定 `StepYuan = 0.01`（套餐 `0.01%`、额外额度 `0.01` 元），真实 `take`、`DemoCharge`、菜单次数 `DemoCueCount` 必须共用。曾按套餐模式设 `_step=1.0`，结果菜单标 `-0.05 (5 次)` 实际被 `amount < _step` 钳成 1 次 `-1%`；演示也不得静默截断到 `MaxCuesPerPoll`，否则标签次数/金额失真。自检看 `RunCueStepTest`（`--cuestep` 或 `--topup`） |
| 无饭碗端口别挂 `_creditPending` | 本仓库刻意不带饭碗（无吃白饭梗）。`_creditPending` 只有喂碗才扣减；非 `PollNow` 路径的余额上涨若走老饭碗冻结分支挂进 `_creditPending`，会永久冻住 `_bookedBal` 并被「有未领碗时下降」分支吞掉后续真实扣费动画。无 `KimiHasRiceArt()` 时余额上涨必须直接重锚 `_bookedBal/_bookedAt` |
| 依赖饭碗的自检必须自行跳过且别看退出码 | 所有需要碗素材的自检开头都要 `if (!KimiHasRiceArt()) { ...NoteBowlSkip(); return; }`（否则报 `bowls=0` 假 FAIL）。另外独立自检打印 `verdict: FAIL` 时进程退出码仍是 0，验收必须 grep 输出里的 `FAIL`/`verdict`；`--chargewait` 也不在 `--topup` 里 |
| GDI+ 默认字宽含内边距、窄文本框会裁末位 | 双栏拟合宽度用 `MeasureString(..., StringFormat.GenericTypographic)`；绘制设 `NoWrap | NoClip` 并给足文本框宽，否则 `100.00` 会被框裁成 `100.0`。单列标题（离线/额外额度）走 `LabelSizeFor`（≤`0.84W`、≤`0.19H`，上移避开平板中央红色 K 标志，旧版离线长标题曾压标志丢字），改标题长度后跑 `--panelcheck` 的 `label` 断言。看 `--panelcheck` 的黑底顶行验收 |
| 平板排版与 5h 环互相牵动 | 5h 环字号已与平板解耦（白底内盘上固定基础中心 84 源像素、深海军蓝纯色字、无 `5h` 小标签、长倒计时自动微缩；`MinPctFont/_ringFontPx` 已删），改平板别再把环字号绑回去。5h 环与平板月条统一「已用弧/填充 + 已流逝时间刻度」，健康都是颜色未追上刻度。中心要留白底挡后方文字，别改回无遮挡镂空 |
| 放大的是标签还是数字要分清 | 作者说“已用/剩余放大不明显”指的是标签字，不是百分比数字（曾误改成上下两横排放大数字，已回滚）。现套餐为**左右横排**：标签 `0.195H`（62）在上、整组 `-0.035H` 上移，数字 `0.25H`（79.5）在下、无斜杠；`--panelcheck` 同时校验标签与数字两组宽度 |
| **自检用例依赖真实时钟** | `--topup` 的「animation tail」按**像素**比对基准图，而基准图是在表情被 tick 更新前抓的：夜间换脸一开，最终帧的退避脸变成"担忧"，整个立绘都算成"残留"（23:00 后必 FAIL，2026-10-11 踩到）。离线诊断必须钉死退避脸：`_nightOn = false; SetExpression(EXPR_HAPPY);` |
| Micro 窗口模式的缓存与持久化 | Micro 运行时 `_corner="free"`，`SaveState` 必须把标准 `px`/`corner`/`flip` 写成 `_stdSizePxForMicro`/`_stdCornerForMicro`/`_stdFlipForMicro`，Micro 自己的尺寸、坐标和翻转走 `microPx`/`microX`/`microY`/`microFlip`，否则重启后标准停靠角丢失、Micro 位置飞回角落或翻转串台（注意 `_mirror = (_corner=="right") ^ _flipExtra`：Micro 在 `free` 下 `_mirror` 直接等于 `_flipExtra`，切模式必须切 `_flipExtra` 的值并走 `Relayout`/`UpdateMirrorGeometry`）。切换立绘组走 `ActivateArtSet` + `Relayout`（一次构建），之后换表情必须命中带 `_artGen` 键的 `EnsureMoodCache`，不能每步 `Relayout`。Micro 跳过 `DrawScreen()`/`DrawAlert()` 且 `RingPadPx()` 返回 0。自检 flag（`--shot`/`--topup`/`--corners` 等）由 `HasStandardOnlyFlag` 强制 Standard 模式，`--micro` 是 Micro 专属自检且要查 `verdict: OK`（自检开始即切临时 `DSHPET_STATE_FILE` 并钉死 `_microPx`，不能依赖真实 `state.ini` 的默认尺寸） |
| Monitor 内嵌扩展的两条边界（内嵌原型踩坑记录） | ① Monitor 侧栏网格模块有硬编码白名单 `WIDGET_MODULE_IDS`（`normalizeWidgetConfig` 只遍历它），外部脚本不改 `panel-app.js` 就塞不进原生网格，不要往它的配置 JSON 塞未知模块 id。② KCM 更新面板会整体替换 `desktop-dist/kcm/` 载荷目录，内嵌注入若做独立原型应放独立目录并只注入自身 `<script>`；本项目最终选择桌面版 `Micro` 窗口模式与客户端解耦。 |
| **令牌读取在 leveldb 压缩后失明** | Kimi 桌面版会把 localStorage 记录合并进 `.ldb`（SSTable）文件，那里**没有 WAL 的 `[tag][keyLen][key][valLen][value]` 布局**，`FindLsValues()` 一无所获 → 桌宠显示「登录 Kimi 账号 / --」，重启、刷新都没用，但日志里 `AppData\Roaming\kimi-desktop\Local Storage\leveldb` 明明有 `access_token` 字样（2026-12-01 踩到，靠 `HarvestTokens()` 兜底修复）。排查顺序：先用 `[IO.File]::Open(...,'Read','ReadWrite')` 逐文件扫描 `access_token` / `refresh_token` / `eyJ`，别用 `ReadAllBytes`（日志文件常被占用，会中断整轮扫描）；注意 PowerShell 5.1 没有 `[Text.Encoding]::Latin1`，用 `GetEncoding(28591)` |
| 月面板口径用 `limit_month_total` 不是 `limit_month_code` | `/coding/v1/usages` 的 `usages{}` 里同时有 `limit_month_total.used_ratio`（总套餐口径，= 桌面 `amountUsedRatio`）和 `limit_month_code.used_ratio`（Kimi Code 专属子限额，数值明显不同），主面板只能用 `limit_month_total`。额外额度按客户端源码规则取 `booster_wallet.balance.amountLeft ÷ 1e6`（分，`type=BOOSTER`），缺省记 0 分；两条数据源必须共用 `FormatPlanReading()` |
| Kimi Code OAuth 换票后必须原子写回，且不能瞎碰 `kimi-code.json` | Kimi Code 的 `access_token` 约 15 分钟，换票接口 `POST https://auth.kimi.com/api/oauth/token`（表单 `client_id`+`grant_type=refresh_token`+`refresh_token`）**每次轮换 `refresh_token`**，但旧 `refresh_token` 服务端仍接受复用（2026-12-24 探针实测两次 200）。C# `ReadKimiCodeOAuthToken` 只在文件票剩余 ≤60s（或 401 重试 force）时换票，且**仅当磁盘 `refresh_token` 仍等于本次消费值时**用 `File.Replace` 原子写回；被拒 400/401 时等 400ms 重读磁盘，若 `refresh_token` 已被别人更新则采用磁盘新票。**绝不把该文件标记 revoked、绝不写回桌面 leveldb、绝不把 token 或 `/usages` 原始 body（含 userId/钱包 UUID）打进日志** |
| 自测 OAuth 自续期别拿真实票刷进临时副本就删 | 用临时 `kimi-code.json` 副本测过期换票时，副本产生的新 `refresh_token` 不会自动回到真实文件——虽然实测旧 `refresh_token` 仍复用，但测完应立刻跑一次 `tools/kimi_oauth_refresh_probe.ps1` 把真实文件刷新到已知最新状态，并删干净含 token 的临时副本 |

## 文档同步

功能、行为或口径有任何变化，同步更新：

- `README.md` 的「特性」「展示口径」「常见问题」「版本历史」
- `安装说明.md` 对应小节（接口字段表、日志对照表、排错）
- 涉及素材生成方式时，更新 `art/Kimi差分立绘-生成提示词.md`

## 提交

- 小步提交，中文提交信息，直接提 `main`
- 只改必要文件；`tools/dev/` 是历史记录，**不要**继续往里加新脚本
