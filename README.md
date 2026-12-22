<p align="center">
  <img src="assets/shinapple-icon.png" width="116" alt="ShinApple Icon" />
</p>

<h1 align="center">ShinApple</h1>

<p align="center">
  <strong>专为 Apple Music 打造的 macOS 高自定义原生播放器 —— 一键将 B 站 / YouTube 等歌曲导入 Apple Music、桌面穿透悬浮词、多源配词打轴与全项外观可调</strong>
</p>

<p align="center">
  <a href="https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9"><img src="https://img.shields.io/badge/Release-v0.1.9-E95D78?style=flat-square" alt="Release v0.1.9" /></a>
  <a href="https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9"><img src="https://img.shields.io/badge/Platform-macOS%2014.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="Platform macOS 14.0+" /></a>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0" />
  <a href="#隐私与技术架构"><img src="https://img.shields.io/badge/Architecture-Local--First%20%C2%B7%20Zero%20Telemetry-2EA043?style=flat-square" alt="Local-First Zero Telemetry" /></a>
</p>

<p align="center">
  <a href="#功能预览">功能预览</a> ·
  <a href="#为什么选择-shinapple">为什么选择</a> ·
  <a href="#核心场景">核心场景</a> ·
  <a href="#30-秒上手">30 秒上手</a> ·
  <a href="#隐私与技术架构">隐私与技术架构</a>
</p>

---

官方「音乐」App 负责账号、订阅与音频播放；**ShinApple** 以原生 SwiftUI + AppKit 打造更顺手、高度可自定义的桌面听歌体验——支持**一键将任意 B 站、YouTube 等音视频链接封装为带封面标签的 `.m4a`（可选提取人工 CC 字幕）直接导入 Apple Music 资料库**，同时补足双语同步歌词、桌面置顶悬浮词与多源配词打轴等原生体验。

从歌词来源、非当前歌词模糊度、字号字距、回弹延迟、歌单排序、本地数据目录到自备 AI 模型，**几乎所有配置都可按个人习惯自由定制**；听外语歌时也顺带提供离线查词、单句复读、AI 注音译文与单词本等进阶能力（按需开启，不打扰日常听歌）。全部数据**仅保存在本机**，无云端账号与遥测。

## 功能预览

<p align="center">
  <img src="assets/shinapple-preview.gif" width="100%" alt="ShinApple 功能演示动图" />
</p>

<p align="center">
  完整 1080p 演示视频（34 秒，含配乐）：
  <a href="assets/shinapple-promo.mp4">仓库内观看（<code>assets/shinapple-promo.mp4</code>）</a> ·
  <a href="https://github.com/paintstar/apple-music-custom-lyric/raw/main/assets/shinapple-promo.mp4">直接下载 MP4</a>
</p>

## 为什么选择 ShinApple

| 核心维度 | 仅使用官方「音乐」App | 搭配 ShinApple |
|---|---|---|
| **一键将 B 站 / YouTube 等歌曲导入 Apple Music** | 无直连导入；未上架曲目、翻唱或 Live 需手动命令行转码、写标签嵌封面、另找字幕再拖入资料库 | 支持 B 站、YouTube 及其他 `yt-dlp` 常见音视频站点链接（对 B 站 / YouTube 自动清洗追踪参数与格式校验），免命令行一键封装带封面标签的 `.m4a` 写入本地「音乐」资料库；支持音质档位、首尾裁剪、代理、Cookies 透传、保留本地副本及可选人工 CC 字幕转 LRC |
| **高自定义原生听歌与歌词显示** | 仅部分曲库提供单语滚动歌词，显示样式与跟随行为几乎不可调 | 支持双语译文与逐行注音独立开关、含逐字时间轴歌词 60/120Hz Apple Music 风格逐字高亮（整行连续柔边扫词、已唱音节轻微上浮并保持、长音柔和光晕，主歌词面板与悬浮歌词共用开关）、主歌词面板对唱多声部左右对齐与背景和声视觉分层、非当前歌词 5 档模糊度（含关闭）、注音字号、空闲回弹延时（2–60 秒）、歌单排序偏好记忆与双击单句跳转 |
| **桌面置顶悬浮歌词（全项可调）** | 无原生独立桌面悬浮歌词窗 | 主窗最小化或关闭仍实时同步，含逐字时间轴歌词支持 60/120Hz Apple Music 风格逐字高亮（与主歌词面板同步生效、可随时开关）；支持锁定鼠标穿透、悬停解锁等待时长、字号/字距实时调节、边角自由缩放与多屏防漂移 |
| **多源自由配词与空格一键打轴** | 无多源歌词匹配、歌单监听、手动打轴或时间偏移微调 | 支持本地 `.lrc`（含增强型逐字 LRC）/ `.ttml` / 明文 `.qrc` / 明文 `.krc` / `.yrc` 导入与粘贴，在线提供「歌词库（默认「全部来源」融合 AMLL 逐字库、网易云渐进 `yrc` 逐字词与 LRCLIB）」与「DeepSeek 网页搜索」两种模式；歌词菜单支持直接「在线获取歌词…」与「手动导入歌词…」（无需先解除关联，直接衔接无损补充逐字时间轴），支持歌单自动获取与编辑器空格打轴（可拖进度条、提前补偿、时间偏移），人工成果永不被覆盖 |
| **本地数据与扩展服务完全自主可控** | 数据绑定默认目录与官方服务，缺乏跨机便携备份与自定义扩展 | SQLite 库目录自由迁移、含冲突预览的原子 JSON 备份与通用 LRC 导出；支持 BYOK 接入任意 OpenAI 兼容端点或本地 Ollama，API Key 仅存系统钥匙串；侧栏显示版本号并支持「关于与更新」自动检查、自定义下载目录与校验替换升级 |
| **进阶加分项：外语精听与词句笔记（按需启用）** | 无歌词查词、句段复读、AI 辅助解析或跨曲生词回听 | 日常听歌零打扰；需要时随手启用离线划词词典、按需 AI 注音/译文/整句解析、单句/AB 复读、盲听挖空与原声单词本（支持闪卡与 Anki 导出） |

## 核心场景

### 01. 原生资料库播放与高度可自定义的歌词界面

<p align="center">
  <img src="assets/home.png" width="100%" alt="ShinApple 主界面：完整侧栏资料库导航、曲目列表、底栏浮控与高度可自定义的右侧同步歌词面板" />
</p>

- **原生资料库联动与排序记忆**：侧栏直接浏览「音乐」公开脚本可访问的最近添加、艺人、专辑、歌曲、喜爱歌曲及各级播放列表；支持列表内即时查找，歌单可按多字段排序、反转并各自记忆偏好。
- **双语 + 注音 + 逐字高亮、对唱左右对齐与和声分层**：右侧歌词栏与完整/紧凑播放器同步呈现原文、逐行注音与中文译文（译文与注音均可独立开关、注音字号实时调节），伴随柔和焦点过渡与长前奏/间奏三点等待进度；导入含逐字时间轴、多声部或背景和声的歌词后，主歌词面板自动呈现**对唱多声部左右对齐**与**背景和声视觉分层**（更轻字号/字重、微缩进、紧贴主句间距与柔和亮度分层），并通过温和锁相时钟（`KaraokeSmoothClock`）+ `playerPosition` 采样中点打标 + Apple Music 风格逐字动效（整行连续柔边扫词、已唱音节轻微上浮并保持、长音轻微放大与柔和光晕、句末平滑回落，支持 60/120Hz）随播放丝滑高亮当前字词（完整兼容 5 档模糊、原生拖选划词、生词青色下划线、右对齐行笔记书签左侧避让与盲听 Cloze 挖空，与悬浮歌词共用「逐字高亮」开关并可在歌词菜单与设置页随时切换，系统开启「减少动态效果」时自动退化为离散词段高亮）；歌词「···」菜单支持**直接「在线获取歌词…」与「手动导入歌词…」**（已有歌词无需先解除关联，直接衔接无损补充逐字时间轴），**非当前歌词模糊度提供 5 档调节（含完全关闭）**，可在歌词右上角「···」子菜单或设置页随时切换。
- **空闲回弹延时自定义与双击跳转**：双击任意已打轴歌词即可跳回该句重听；手动滚动、拖动或选中歌词时自动挂起跟随，空闲后自动回弹同步（默认 10 秒，设置页可在 **2–60 秒**间自由设定）。
- **底栏浮控与完整播放器快捷入口**：底栏悬浮胶囊与完整播放器顺手集成播控、音量、当前播放列表、译文/注音开关与桌面悬浮歌词入口，日常听歌高效顺手、界面零冗余干扰。

### 02. 一键将任意 B 站 / YouTube 等歌曲导入 Apple Music

未上架 Apple Music 的 B 站翻唱 / Live / 二创、YouTube 单曲 / OST 或其他常见音视频站点曲目，无需手动敲命令行转码与拖拽——通过本机 `yt-dlp` + `ffmpeg` 一键封装为带封面与元数据的 `.m4a`，直接写入本地「音乐」资料库（是否同步至云端资料库遵循官方「音乐」App 自身设置）。

<p align="center">
  <img src="assets/audio-link-import.png" width="100%" alt="侧边栏从链接导入音频全宽界面：一键将 B 站 / YouTube 等音视频封装为带封面标签的 M4A 导入 Apple Music，支持自动清洗链接、片段裁剪、人工 CC 字幕提取与 Cookies 透传" />
</p>

- **独立主页面与多来源依赖探测**：通过侧边栏「导入 → 从链接导入音频」或 `⌘⇧I` 进入全宽单列界面；自动探测 Homebrew、`pipx`/`pip`、MacPorts/Conda 或独立二进制安装的 `yt-dlp` 与 `ffmpeg`，缺失时提供一键复制安装命令与终端引导。
- **分享链接自动清洗与校验**：支持直接粘贴带分享文案的文本，自动提取链接并清理 B 站（保留分 P 参数 `p=`）与 YouTube 的追踪参数、对非具体视频页实时给出格式提示，同时兼容其他 `yt-dlp` 常见音视频站点链接。
- **全项自定义封装与安全写入资料库**：自由自定义歌名、艺人、专辑、流派与嵌入视频封面，支持音质档位、首尾片段裁剪（`mm:ss` / `hh:mm:ss`）、网络代理、Cookies 透传来源点选（主流浏览器或 `cookies.txt`）及在本地保留 `.m4a` 副本；封装后经公开脚本写入本地「音乐」资料库，并妥善暂存以防未开启拷贝媒体文件夹时断链。
- **可选提取视频人工 CC 字幕转 LRC**：默认开启「提取视频 CC 字幕」，仅提取人工 CC 字幕（不抓自动机翻字幕，无字幕或失败绝不阻断音频入库），自动按裁剪区间将 `.vtt` / `.srt` 转为 LRC；入库成功页可直接挑选字幕轨送入导入预览，或顺手衔接多源搜词与本地歌词导入。

### 03. 桌面置顶悬浮歌词窗（全项可调 & 鼠标穿透）

<table>
  <tr>
    <td width="60%" align="center" valign="middle">
      <img src="assets/show1.png" width="100%" alt="主窗口与桌面置顶三层悬浮歌词协同展示" />
      <br />
      <sub><strong>主场景协同：</strong>主窗口与桌面顶部悬浮歌词实时联动，最小化或关闭主窗后仍持续同步</sub>
    </td>
    <td width="40%" align="center" valign="middle">
      <img src="assets/lyric.png" width="100%" alt="独立桌面悬浮歌词窗细节：原文、注音、译文与右上控制栏" />
      <br />
      <sub><strong>独立浮窗细节：</strong>原文、注音与译文按需呈现，右上集成译文开关、深色齿轮菜单、锁定穿透与关闭按钮</sub>
    </td>
  </tr>
</table>

- **跨应用置顶，轻盈不打扰**：独立悬浮窗由应用级控制器持有，不增加额外数据库读取；主窗最小化或关闭后仍逐句同步，且不占用独立全屏空间，适合在日常工作与浏览窗口上方常驻看词。
- **平滑逐字高亮、对唱左右对齐与和声分层展示**：导入含逐字时间轴的 `.ttml`、明文 `.qrc`/`.krc`、`.yrc` 或增强型 LRC（或通过 AMLL 逐字库 / 网易云在线获取逐字歌词）后，主歌词面板与桌面悬浮歌词均以 `KaraokeSmoothClock` 温和锁相时钟 + `playerPosition` 采样中点打标 + Apple Music 风格逐字动效（整行连续柔边扫词、已唱音节轻微上浮并保持、长音轻微放大与柔和光晕，支持 60/120Hz）同步呈现丝滑逐字动效，并对背景和声做分层展示（主歌词面板同时支持对唱多声部左右对齐与背景和声视觉分层）；「逐字高亮」默认开启（与主歌词面板共用同一开关），可在「设置 → 显示」、歌词菜单或浮窗深色齿轮菜单随时切换（关闭后整行常亮），系统开启「减少动态效果」时自动退化为离散词段高亮。
- **锁定鼠标穿透与悬停解锁时长可调**：未锁定时可抓住正文拖动、拖拽边角自由缩放并记忆尺寸位置，或滚轮浏览长句；点击锁定后整窗正文进入系统级鼠标穿透，默认悬停 3 秒（设置页可自由调整等待时长）浮现解锁按钮，底栏与菜单亦可随时解锁。
- **字号/字距实时调节、多屏防漂移与深色齿轮菜单**：右上深色不透明齿轮菜单集成切歌、音量、播放列表、时间偏移、搜词/导入直达，以及与主设置实时联动的字号/字距与逐字高亮开关；窗口坐标按显示器可见区域校验，熄屏唤醒或外接屏重连时防止贴边浮窗漂移。

### 04. 多源自由配词、AMLL 逐字库与 DeepSeek 网页搜索

<p align="center">
  <img src="assets/lyrics-fetch.png" width="100%" alt="多源在线获取歌词双面板：左侧网易云与 LRCLIB 歌词库候选，右侧 DeepSeek 网页搜索两步选源" />
  <br />
  <sub><strong>左：</strong>统一歌词库默认「全部来源」自动检索（AMLL 逐字候选置顶打「逐字」标签，可筛选单一来源），自动核验前列候选打轴完整度并标注「逐字 / 已打轴 / N 行未打轴 / 无时间轴 / 无歌词 / 疑似罗马音」与正文首句预览 · <strong>右：</strong>DeepSeek 网页搜索两步选源提取歌词</sub>
</p>

在线获取弹窗提供「**歌词库**」与「**DeepSeek 网页搜索**」两种模式（默认直接进入「**歌词库**」并以「**全部来源**」自动搜索）：

- **统一歌词库（全部来源分级检索 · AMLL 逐字优先置顶）**：来源筛选提供「**全部来源（默认）** / **AMLL 逐字库** / **网易云** / **LRCLIB**」四项。打开弹窗后自动在「全部来源」下并发检索本机缓存的 **AMLL 逐字库**（按需匿名只读 `raw.githubusercontent.com` 社区开源索引与 `.ttml`，索引独立缓存在 `~/Library/Caches/<bundle-id>/amll-ttml-db/`、支持 ETag 304 与离线复用，搜索全在本机内存完成不外发搜索词）与 **网易云**（匿名 `/eapi/song/lyric/v1` 渐进提取 `yrc` 逐字词及对齐的 `ytlrc` 译文 / `yromalrc` 注音，不可用时平滑回退行级 LRC，零账号凭据）；命中 AMLL 逐字候选（已知网易云 ID 精确命中或标题匹配且无明确歌手冲突）时**优先推送至列表最前**，并以简洁的紫色「**逐字**」胶囊标示（精确匹配同时显示绿色「高度匹配」）；AMLL 未收录或加载失败时静默跳过零打扰，当 AMLL 与网易云均无结果时自动回退检索 **LRCLIB**。切换至单一来源则仅查该源不做跨源回退，切至「AMLL 逐字库」时在来源行右侧提供轻量「刷新索引」按钮。候选列表自动排除伴奏版、对带预取歌词的 LRCLIB 候选零网络本地核验并对前列网易云候选在后台渐进核验打轴完整度与首句预览——直观标注「逐字」「已打轴」「N 行未打轴」「无时间轴」「无歌词」与「疑似罗马音」，在同置信度相近分候选间自动优选逐字/完整打轴版本并将无歌词与疑似罗马音下沉，用户选定已核验候选时直接复用缓存载荷秒进导入预览（零二次请求）；日语曲目支持罗马音转假名与按需 AI 推测原曲名；底部与空态统一引导「没找到？试试 DeepSeek 网页搜索（需要配置 API KEY）」，所有候选均须经导入预览确认后落库，**严禁无时长候选项单独自动落位**。
- **DeepSeek 网页搜索两步选源**：歌词库均未收录时，可显式切换「DeepSeek 网页搜索」——第一步仅凭歌名与歌手检索候选网页供人工挑选可信来源，第二步抓取正文严格提取纯净歌词与可选双语拆分，绝不补全缺句或编造时间戳。
- **歌单监听自动配词（纯文本与罗马音不误落位 · 已缓存 AMLL 自动升级）**：在设置中勾选关注播放列表，曲目成员变化时自动先由网易云（含时长严格匹配与渐进 `yrc` 逐字歌词）筛选高置信同步候选并按需回退 LRCLIB，标注「自动获取，未核对」；**当网易云高置信确认曲目 ID 后，若本机已有 AMLL 索引缓存精确命中同一网易云 ID，会先尝试优先升级为逐字 TTML（无缓存命中或拉取/解析失败静默无缝回退网易云 `yrc` / LRC，仍严禁无时长候选项单独自动落位）**。**仅带同步时间轴、非疑似纯罗马音的高置信候选可自动落位**，无时间轴纯文本、疑似日语罗马音与不确定匹配统一进入待确认列表交由人工复核。
- **菜单直达重配词、无损补充逐字时间轴 & 人工成果永远优先**：已有歌词时**无需先解除关联**，在侧边歌词、完整或紧凑播放器的「···」歌词菜单中直接点击 **「在线获取歌词…」** 或 **「手动导入歌词…」** 即可发起获取或导入；所有在线获取结果与本地导入均须经导入预览确认（明确展示译文配对行数或未配对情况）后才会落库，绝不静默覆盖手动导入或精修过的歌词与翻译；当目标歌曲**已有本地歌词且新导入（本地文件或在线获取）含逐字时间轴**时，预览页默认推荐 **「仅补充逐字时间轴（推荐）」** 并提供逐行差异预览弹窗，严格保留原行文本、稳定 UUID、原有译文与注音、整句学习笔记、生词本出处与用户时间偏移 `userDelayMs`（也可按需切回替换关联）。

### 05. 空格一键打轴、精修与可迁移本地数据

<p align="center">
  <img src="assets/tap-sync.png" width="100%" alt="导入预览与空格打轴双面板：左侧状态胶囊与保存并开始打轴按钮，右侧编辑器空格打轴进度条与快捷键栏" />
  <br />
  <sub><strong>左：</strong>导入预览状态胶囊、快速补全入口与「保存并开始打轴」主按钮 · <strong>右：</strong>编辑器「空格打轴」可拖动进度条与快捷控制栏</sub>
</p>

- **导入预览状态胶囊、无损补充逐字与无缝衔接**：导入预览顶部以状态胶囊直观呈现行数、时间轴、逐字句数、译文与注音就绪情况；导入自带内置译文或注音的 `.ttml` / 明文 `.krc` 或配套 `ytlrc` / `yromalrc` 的 `.yrc` 时，可在预览页分别切换「保留内置译文」「保留内置注音」开关；若目标曲目已有本地歌词且本次导入含逐字时间轴，预览页自动给出「仅补充逐字时间轴（推荐）」决策卡片与逐行差异预览，可在不丢失原行文本、稳定 UUID、既有译注、整句笔记、生词本出处与 `userDelayMs` 的前提下无损补齐逐字效果；包含未打轴行时底栏提供「保存并开始打轴」主按钮，无轴歌词面板顶部同样提供快捷行动条直达编辑器。
- **可拖动进度条与空格一键打轴**：进入显式「空格打轴」模式后，顶部内置原生可拖动进度条（拖动预览时间、松手校验跳转）与「从头（0:00）」按钮；随音乐播放敲击 `Space` 记录当前行时间戳并自动推进，支持提前补偿（默认 `-100 ms`）、跳过空行、`↑`/`↓` 移光标、`⌫` 清除时间或回退、`←`/`→` 退进 3 秒、点行试听与独立撤销，普通编辑模式不抢占空格热键。
- **独立时间偏移与统一换算**：文件原始 `[offset:]` 与用户手动偏移独立保存，播放同步、点击跳转、打轴与导出共用同一换算规则（复用权威播放快照，未知进度绝不伪造 0）；全部打轴完成后可直接保存或顺手补齐译文与注音。
- **自定义库目录迁移与 LRC / JSON 原子备份**：在「设置 → 本地数据」可自由指定并迁移 SQLite 数据目录，随时导出通用 LRC 供其他播放器使用（导出时同步提示逐字时间轴、显式行结束时间、声部/和声、译文与注音等元信息损失），或进行含冲突预览的完整 JSON 原子备份与恢复。
- **一键或自动同步至 Apple Music 自定义歌词**：支持将本地整理好的歌词以纯文本去时间轴形式（可选仅原文 / 原文 + 译文 / 原文 + 注音 + 译文）一键单曲/全库批量写入，或在设置中按需开启自动同步至 Apple Music 自定义歌词，便于开启「同步资料库」后在 iPhone / iPad 上查看；默认仅对纯本地或已上传且尚无自定义歌词的曲目直接写入；已有自定义歌词或可能自带 Apple 官方同步歌词的订阅 / 匹配 / 已购曲目均需人工显式确认才会写入，写后自动回读校验。

### 06. 进阶玩法（按需开启）：离线词典、BYOK AI 辅助与单词本

> 以下功能专为听外语歌时顺手使用而设计，**全部需用户显式触发、日常听歌零打扰**；即使不配置任何 AI 服务，也能完整使用播放控制、高自定义显示、链接一键入库、悬浮歌词、多源配词与空格打轴等核心功能。

<p align="center">
  <img src="assets/ai-study.png" width="100%" alt="AI 词句学习双面板：左侧批量生成注音译文预览含演职员与结构行自动跳过，右侧整句学习解析与继续问这句追问" />
  <br />
  <sub><strong>左：</strong>按需 AI 批量生成注音 / 译文预览（自动识别并跳过制作信息与结构标记） · <strong>右：</strong>整句语法 / 唱法解析与「继续问这句」多轮追问</sub>
</p>

- **BYOK 自备服务与钥匙串隔离**：在「设置 → AI 学习服务」内置 DeepSeek、OpenAI、硅基流动、OpenRouter、本地 Ollama 与自定义 OpenAI 兼容端点预设（远程强制 HTTPS，本机回环支持 HTTP），支持一键测连与默认注音形式自定义；API Key 仅存于 macOS 系统钥匙串，不进入数据库、日志或备份。
- **按需 AI 批量注音与译文（智能跳过 + 7 天复用）**：仅在用户显式触发并经预览确认后写入，默认补齐缺失项，自动跳过作词作曲等演职员行与段落/纯音乐标记（保护正常歌词与伴唱）并去重同文译文；原文修改后自动标为「待复核」，已入库歌词的匹配结果在本机复用 7 天。
- **离线划词词典与整句追问**：歌词区拖选词语可零等待展示 macOS 离线词典与词元/词性分析（弹窗尺寸拖拽自动记忆），再按需触发 AI 语境词义或整句解析，支持「继续问这句」多轮追问并将问答存入笔记草稿。

<p align="center">
  <img src="assets/vocabulary.png" width="100%" alt="侧边栏单词本与学习笔记：跨曲目聚合词条、原声例句高亮回播、闪卡自测与导出" />
  <br />
  <sub><strong>单词本与学习笔记：</strong>按词元跨曲目聚合生词与原声例句快照，支持原句定位回播、闪卡自测与 Anki 导出</sub>
</p>

- **单句 / AB 复读与盲听挖空（Cloze）**：在歌词区右键或菜单随时按需开启单句循环与 AB 区间复读，复用权威播放快照自动回跳；已收录生词以青色下划线标示，开启盲听挖空后遮盖生词，悬停或唱到当前行自动揭示。
- **跨曲原声单词本、闪卡与 Anki 导出**：侧边栏「学习 → 单词本与笔记」按词元跨歌曲聚合生词与每次出现的原句、译文及时间戳快照，支持当前曲目点击定位回播（已有队列时跨曲点播前会先确认）、全曲重点词汇提炼、掌握度筛选、内置闪卡自测以及 Anki 制卡文件（`.tsv`、`.csv`、`.md`）导出。

## 30 秒上手

### 1. 下载安装包

前往 [GitHub Releases (`v0.1.9`)](https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9) 下载 `ShinApple-0.1.9-macOS-arm64.dmg`（打开后将 **ShinApple** 拖入 **Applications**）或同名 `.zip` 压缩包。

- **系统要求**：**macOS 14.0 及以上**，当前发布 **Apple Silicon（arm64）** 版本，暂未提供 Intel 安装包（最低部署目标不代表所有系统版本和硬件均已实测）。
- **签名说明**：当前发布包采用 **ad-hoc 签名，未经 Apple 公证**；若系统提示无法验证开发者，请确认下载来源后参照 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」中允许打开。
- **应用内自动更新与升级提示**：侧栏版本号与「关于与更新」检查支持启动静默检查 GitHub Releases、自定义下载目录与带进度校验下载，校验通过后保留全部本机歌词/生词本/偏好与钥匙串凭据，并自动替换旧版本与清理旧安装包（建议重大升级前仍在设置中导出 JSON 备份）。

### 2. 安装可选依赖（仅使用「从链接导入音频」时需要）

若需通过链接下载并封装 `.m4a` 音频，请在本机安装 `yt-dlp` 与 `ffmpeg`（推荐通过 Homebrew 一行安装）：

```bash
brew install yt-dlp ffmpeg
```

应用不限定安装方式，只要可执行文件位于 `/opt/homebrew/bin`、`/usr/local/bin`、`~/.local/bin` 或系统 `PATH` 中即可自动识别。

<details>
<summary>其他安装方式（pipx / pip、官方独立二进制、MacPorts / Conda）</summary>

- **`pipx` / `pip`**（安装 `yt-dlp` 至 `~/.local/bin`，仍需另行安装 `ffmpeg`）：
  ```bash
  pipx install yt-dlp
  # 或：python3 -m pip install --user -U yt-dlp
  ```
- **官方独立二进制文件**（无需包管理器）：
  从 [yt-dlp Releases](https://github.com/yt-dlp/yt-dlp/releases/latest) 下载 `yt-dlp_macos`（重命名为 `yt-dlp`），从 [FFmpeg 官方 macOS 构建页](https://ffmpeg.org/download.html#build-mac) 下载 `ffmpeg`，放入 `/usr/local/bin` 或 `~/.local/bin` 并授予执行权限（`chmod +x /usr/local/bin/yt-dlp /usr/local/bin/ffmpeg`）。
- **MacPorts / Conda**：
  执行 `sudo port install yt-dlp ffmpeg` 或 `conda install -c conda-forge yt-dlp ffmpeg`（若 GUI 启动未继承对应环境变量，可将二进制软链至 `/usr/local/bin` 或 `~/.local/bin`）。

</details>

### 3. 首次运行与自动化授权

先在官方「音乐」App 完成登录并准备好音乐资料库，随后启动 ShinApple，按系统提示（或在「系统设置 → 隐私与安全性 → 自动化」）允许 ShinApple 控制 **Music.app**，用于读取可访问资料库与发送公开播放控制命令。若暂拒绝授权，本地歌词库管理、备份与编辑器仍可正常使用。

## 隐私与技术架构

ShinApple 坚持 **Local-First · Zero Telemetry** 原则：无自建服务端、无账号系统、无云同步、无遥测或公共歌词库上传；严格隔离界面、领域逻辑、SQLite 持久化、Music Apple Events 适配与网络获取边界。完整模块拆分与时序细节见 [架构文档](docs/architecture.md)。

<details>
<summary>📌 关键行为边界、数据保存与时间换算规则（点击展开）</summary>

### 1. 数据保存与备份格式

真实数据默认保存在 `~/Library/Application Support/ShinApple/`（实际位置可在设置页查看与切换）。当前应用未启用 App Sandbox，删除应用不会自动删除本地数据：

| 文件 / 目录 | 内容说明 |
|---|---|
| `lyrics.sqlite` | 歌词（含逐字时间轴与声部元数据）、译文、注音、整句笔记、歌曲关联、偏移、来源版本、生词本与 AI 缓存（schema v6） |
| `lyrics.sqlite-wal` / `lyrics.sqlite-shm` | SQLite 运行期间伴生文件 |
| `lyrics.preopen.json` | 启动时尽力生成的紧凑 JSON 本地快照（不替代独立位置备份） |
| `ImportedAudio/` | 链接导入音频暂存目录；仅当「音乐」未勾选“拷贝文件到媒体文件夹”时保留 `.m4a` 源文件 |

- **保存位置切换与缓存目录隔离**：切到空目录时复制现有资料；切到已有歌词库时直接使用目标库而不合并，旧目录保留供确认后自行清理。AMLL 逐字库本地索引独立缓存于系统缓存目录 `~/Library/Caches/<bundle-id>/amll-ttml-db/`，不进入歌词库目录，也不随跨目录迁移或 JSON 备份导出。自定义路径、界面与显示偏好（含非当前歌词模糊度、注音与悬浮歌词排版、主歌词面板与悬浮歌词共用的逐字高亮开关 `lyrics.karaokeHighlightEnabled` 默认开启、空闲回弹延时、歌单排序记忆与划词窗口尺寸）、Apple Music 自定义歌词同步开关与排版偏好及非敏感 AI 服务设置均存于本机 `UserDefaults`（不混入数据库与 JSON 备份）；AI API Key 仅保存于 macOS 系统钥匙串（`com.shinapple.ai-credentials`），检查服务状态时仅查询钥匙串条目，真正发起请求时才按需读取密钥。
- **备份与导出差异**：JSON 备份升级至 **v4**（兼容导入 v1–v4，SQLite schema 维持 **v6**），完整保留原文、逐字时间轴、显式行结束时间、声部与背景和声元数据、逐行注音与学习笔记、译文、行时间、来源注记、歌曲关联、偏移、版本信息以及生词本词条和出处快照（不含钥匙串 API Key 与 AI 缓存）；备份导出与恢复统一执行 **32 MiB** 大小上限（以及 **10,000** 行歌词总量、单行 **1,000** 词 / 全库 **500,000** 词逐字时间片、**20,000** 条生词与 **50,000** 条出处限制），并在后台异步解析避免界面卡顿，确认冲突预览后原子写入；启动前快照 `lyrics.preopen.json` 采用紧凑 JSON。单篇歌词文件导入解析默认上限仍为 **2 MiB** 与 **10,000** 逻辑行（单行最多 1,000 词、单文档最多 50,000 词）。LRC 导出仅供其他播放器互操作，不写 `[offset:]` 标签，且不含逐字时间轴、显式行结束时间、声部/和声、译文、注音、学习笔记、行 UUID 与来源信息，导出时明确展示损失说明；生词本另支持 Anki TSV、CSV 与 Markdown 导出。
- **AI 本地缓存**：已入库歌词的匹配 AI 结果（含显式跳过状态）在本机保留 7 天，重启后可用，不写入学习资料备份；导入草稿与未保存歌词编辑稿在当前会话内复用；在「设置 → 本地数据」清空当前歌词库 AI 缓存后，清空前在途请求不会写回缓存。
- **共享歌词与资源清理**：手动解除最后一个歌曲关联时同步删除对应歌词和译文，仍被其他歌曲共享的文档会保留；设置「缓存资源管理」仅管理当前库的歌词、译文和关联，不删除已导出备份、导入源文件或「音乐」中的音频。迁移与恢复详情见 [数据迁移说明](docs/migration.md)。

### 2. 歌词格式与时间换算规则

- **LRC 与增强型 LRC（`.lrc`）**：支持行时间戳 `[mm:ss]`、`[mm:ss.f]`、`[mm:ss.ff]`、`[mm:ss.fff]` 与 `[mm:ss:ff]`（末尾两位按百分之一秒解析）及增强型逐字标签 `<mm:ss.ff>` / `<mm:ss.fff>`，支持分钟超过 59、单行多时间戳、元信息、`[offset:]`、空歌词时间行、未打轴纯文本及 UTF-8 / UTF-8 BOM / 带 BOM UTF-16 编码（乱序时间会稳定排序并提示）。
- **TTML / 明文 QRC / 明文 KRC / YRC**：本地导入同时支持 `.ttml`（含 AMLL 扩展逐字时间轴、内置双语译文与注音、声部与背景和声元数据保留，并禁用 XML DTD/外部实体）、明文 `.qrc`（兼容 XML 外壳与裸文本，XML 内为标准 LRC 时自动回退）、明文 `.krc`（支持 `[language:base64]` 内置译文/音译容错解析）与 `.yrc`（网易云逐字歌词格式，兼容 JSON 制作人元数据行、绝对毫秒逐字时间片及配套 `ytlrc`/`yromalrc` 对齐挂载）。**加密二进制 `.krc`/`.qrc` 暂不支持解码**（导入 `krc1` 二进制文件会直接拦截并提示转为明文格式）。含内置或对齐译注的歌词可在导入预览页分别切换「保留内置译文」「保留内置注音」开关。
- **为已有歌词无损补充逐字时间轴**：当目标歌曲已有本地歌词且新导入（本地文件或在线获取）含逐字时间轴时，导入预览默认推荐「仅补充逐字时间轴（推荐）」并支持逐行差异预览，仅向完全匹配的原文行写入逐字时间轴，严格保留原行文本、稳定 UUID、原有译文与注音、整句学习笔记、生词本出处与用户时间偏移 `userDelayMs`（也可按需切换为「导入为新歌词并替换关联」）。
- **统一时间换算**：文件 `sourceOffsetMs` 与用户 `userDelayMs` 独立保存，正用户偏移表示歌词延后；行起点、显式行终点与逐字时间轴在渲染、点击跳转、打轴、AB 复读区间和导出中共用同一换算：
  ```text
  生效时间 = 原始时间 − 文件 offset + 用户偏移
  ```
- **LRC 导出说明**：导出现有偏移后的 LRC 时，负时间将裁剪为 `0` 并显示提示；导出标准 LRC 仅写入行级起始时间，文档包含逐字时间轴、显式行结束时间、声部/背景和声、译文、注音或学习笔记时会逐项展示信息损失说明并提示使用完整 JSON 备份。

### 3. 播放控制、网络与链接导入安全边界

- **Music 自动化**：仅经 `Packages/ShinMusicScript` 调用 Music.app 公开 Apple Events / AppleScript / Scripting Bridge，不使用私有 MediaRemote API，不读取、录制、下载或分发受保护 Apple Music 音频流，也不读取或采集 Apple 官方歌词。同步本地歌词仅经静态参数化 AppleScript Handler（`NSAppleEventDescriptor` 传参，绝不拼接歌词文本为可执行代码）按用户显式触发或可选开关写入公开 `track.lyrics` 字段，写前检查已有自定义歌词与公开 `cloud status`（仅纯本地/已上传且无自定义歌词曲目免确认直写，订阅/匹配/已购/未知曲目与已有自定义歌词均需显式确认防误覆盖）、写后强制回读校验。播放快照中的位置为权威时间（内部使用整数毫秒，未知为 `nil`，读取 `playerPosition` 前后采用单调时钟中点打标），展示层仅允许有上限（默认 1 秒）的单调时钟短时插值与基于权威插值的平滑速度追赶视觉时钟（`KaraokeSmoothClock`）。
- **随机与临时管理歌单**：点选歌曲及筛选集合播放仅在需要保持范围与续播时创建/复用「ShinApple · 当前播放」歌单（仅含曲目引用，不改动原歌单或音频）。退出应用默认先停播并仅清理能核实归属且未被用户修改的自有管理清单（最多等待 10 秒，关闭窗口不触发）。
- **歌词关联身份**：歌词文档与歌词行使用稳定 UUID（译文、逐行注音、整句笔记及生词出处按行 ID 与文本 revision 绑定，不用数组下标）；Music 外部引用带 `music-script:persistent:` 命名空间，不按歌名自动合并，跨机迁移后缺失可靠标识由用户确认。
- **多源在线歌词获取（AMLL 逐字库 + 网易云 + LRCLIB）**：HTTP 请求仅限 `Packages/ShinLyricsProvider`，目标域名集中限定于 `music.163.com`、`interface3.music.163.com`、`lrclib.net` 与 `raw.githubusercontent.com` 四个精确域名，匿名、串行限速，只查询歌曲信息、歌词与译注文本，不读存登录凭据：AMLL 逐字库仅匿名只读 `raw.githubusercontent.com` 静态索引与 `.ttml` 文件（禁用 Cookie、不随包分发、不将每次搜索词发送到新服务端、严禁无时长候选项单独自动落位），本地索引缓存独立存放于系统缓存目录 `~/Library/Caches/<bundle-id>/amll-ttml-db/`（支持 ETag 304 轻量刷新与离线复用，不进入歌词库目录与备份）；网易云匿名 `/eapi/song/lyric/v1` 可渐进提取 `yrc` 逐字歌词与配套译注（严禁账号凭据或 `MUSIC_U` 登录态，不可用时回退行级 LRC）；LRCLIB 禁用 Cookie。歌单自动获取仍先查网易云（含时长匹配）与 LRCLIB，仅允许带同步时间轴、非疑似纯罗马音的高置信候选自动落位；网易云高置信确认曲目 ID 后，若本机已有 AMLL 缓存索引精确命中同网易云 ID 会优先尝试升级拉取 `.ttml`（无缓存或失败静默回退网易云 YRC / LRC），无时间轴纯文本、疑似日语罗马音与不确定匹配统一进入待确认列表交由人工复核，移出全部已选歌单时仅清理未人工编辑且不含人工翻译的自动文档。网易云端点并非官方公开 API，外部歌词与静态资源服务可能受网络、收录或内容权限影响失败。
- **本机词典、BYOK AI 学习与 DeepSeek 网页搜索**：划词默认调用系统 `CoreServices.DictionaryServices` 与 `NaturalLanguage` 在本机离线查询。AI 学习与 DeepSeek 网页搜索请求（`/v1/tools/search` 与 `/v1/tools/fetch`）均仅由 `Packages/ShinAIProvider/Sources/ShinAIProvider/OpenAICompatibleClient.swift` 发往用户配置的 HTTPS 或本地回环 HTTP 端点；学习任务按需发送歌词、参考译文和曲目信息（整句追问附带当前问题、必要上下文、已有 AI 解析和最近三轮问答），网页搜索须由用户显式触发、仅传输入的歌名与歌手，经两步人工选源、严格提取正文（不编造时间戳）与导入预览确认后写库。AI 功能不读取或发送音乐库清单与 Cookie，API Key 仅存于 macOS 钥匙串（`com.shinapple.ai-credentials`）。文本注音与唱法贴士仅基于歌词文字生成，不读取音频，不代表歌手实际演唱唱法。
- **链接音频导入与 CC 字幕提取**：子进程调用严格限定于 `Packages/ShinAppServices/Sources/ShinAppServices/AudioLinkImportService.swift`，仅以 `Foundation.Process` 参数数组（禁止 shell 拼接）调用本机安装的 `yt-dlp` 与 `ffmpeg` 完成音频下载、可选人工 CC 字幕提取（不抓自动机翻字幕，失败不阻断入库）与元数据封装；用户选择的浏览器或 `cookies.txt` 仅透传来源参数/文件路径，应用本身绝不读取、解析、日志输出或持久化 Cookie 内容。
- **应用更新与安装包校验**：更新检查与安装包下载仅经 `Packages/ShinAppServices/Sources/ShinAppServices/AppUpdateNetworkClient.swift` 匿名访问 GitHub Releases（域名集中限定于 `api.github.com`、`github.com`、`objects.githubusercontent.com`、`release-assets.githubusercontent.com` 与 `github-releases.githubusercontent.com`，仅 HTTPS、禁用 Cookie、校验重定向域名、强制 `sha256:` 摘要校验，零遥测或数据上传）；解包验签与原子替换子进程仅限 `Packages/ShinAppServices/Sources/ShinAppServices/AppUpdateInstaller.swift`（限 `/usr/bin/ditto`、`/usr/bin/hdiutil`、`/usr/bin/codesign` 与脱离主进程的静态参数化 `/bin/zsh` 替换脚本），替换前校验 `.app` 结构、`CFBundleIdentifier`、版本与 `codesign`，完整保留本机歌词库、生词本、偏好与钥匙串凭据并保护开发构建目录。
- **当前明确未提供功能**：加密二进制 `.krc`/`.qrc` 解码、基于音频识别的自动打轴（已提供手动「空格打轴」模式）、变速播放、Apple Music 全曲库搜索与账号管理。

</details>

<details>
<summary>🛠️ 源码构建、Mock 演示与本地 CI 检查（点击展开）</summary>

构建需要 **完整 Xcode 26 及以上**、Swift 6、[XcodeGen](https://github.com/yonaskolb/XcodeGen)、[SwiftLint](https://github.com/realm/SwiftLint) 与安全审计所需的 Python 3（`python3`）。详见 [开发者配置](docs/developer-setup.md)。

### 源码构建与运行
```bash
# 生成工程并构建未签名 Debug App（产物位于 .build/xcode/Build/Products/Debug/ShinApple.app）
bash scripts/build.sh Debug --unsigned
open .build/xcode/Build/Products/Debug/ShinApple.app
```

### Mock 演示模式（不发声、不控制 Music、不联网）
```bash
open -n .build/xcode/Build/Products/Debug/ShinApple.app --args --mock
```
Mock 模式使用原创虚构曲目、歌单与歌词（已内置原创虚构 TTML 逐字歌词演示曲目，便于直接体验主歌词面板与桌面悬浮窗逐字高亮），窗口显示「模拟模式」标识，每次启动创建独立临时数据库，不会改动真实歌词库。

### 本地 CI 门槛与 Release 打包
```bash
# 运行七包单元测试、脚本契约检查、App 类型检查、SwiftLint --strict、密钥/出站审计与 Release 编译
bash scripts/ci-local.sh

# 构建带许可证、DMG / ZIP 与 RELEASE-NOTES.md 的分发包（输出至 .build/release/）
bash scripts/package-release.sh
```

</details>

---

### 文档索引与许可证

[架构文档](docs/architecture.md) · [开发者配置](docs/developer-setup.md) · [数据迁移](docs/migration.md) · [依赖与许可证](docs/dependencies.md) · [贡献指南](CONTRIBUTING.md) · [安全策略](SECURITY.md) · [更新记录](CHANGELOG.md)

本项目代码与文档采用 [MIT License](LICENSE)。许可证不覆盖用户自行导入或获取的歌词、翻译、音频及其他第三方内容；使用和分发相关内容请自行确认授权。ShinApple 与 Apple Inc.、网易公司、LRCLIB、AMLL 社区或第三方 AI 服务提供商无任何从属关系。
