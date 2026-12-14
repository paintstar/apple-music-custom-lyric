<p align="center">
  <img src="assets/shinapple-icon.png" width="116" alt="ShinApple Icon" />
</p>

<h1 align="center">ShinApple</h1>

<p align="center">
  <strong>专为 Apple Music 打造的 macOS 双语歌词学习伴侣 —— 多源搜词打轴、AI 词句精学、原声单词本与链接音频入库</strong>
</p>

<p align="center">
  <a href="https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.7"><img src="https://img.shields.io/badge/Release-v0.1.7-E95D78?style=flat-square" alt="Release v0.1.7" /></a>
  <a href="https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.7"><img src="https://img.shields.io/badge/Platform-macOS%2014.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="Platform macOS 14.0+" /></a>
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

官方「音乐」App 负责账号、订阅与音频播放，**ShinApple** 以原生 SwiftUI + AppKit 专注资料库协同、三层双语歌词精听与本地语言学习。

无需离开日常曲库，即可一站完成多源搜词、空格打轴、划词查词、自备 AI 精学与原声单词本复习，也可通过本机 `yt-dlp` 与 `ffmpeg` 将音视频链接封装为 `.m4a` 导入资料库。所有学习资料、生词笔记与歌词缓存均**仅保存在本机**，无云端账号与遥测。

## 功能预览

<p align="center">
  <img src="assets/shinapple-preview.gif" width="100%" alt="ShinApple v0.1.7 功能演示动图" />
</p>

<p align="center">
  完整 1080p 宣传视频（34 秒，含配乐）：
  <a href="assets/shinapple-promo.mp4">仓库内观看（<code>assets/shinapple-promo.mp4</code>）</a> ·
  <a href="https://github.com/paintstar/apple-music-custom-lyric/releases/download/v0.1.7/shinapple-promo.mp4">GitHub Release v0.1.7 下载 MP4</a>
</p>

## 为什么选择 ShinApple

| 核心维度 | 仅使用官方「音乐」App | 搭配 ShinApple |
|---|---|---|
| **双语歌词、注音与复读挖空** | 仅部分曲库提供单语滚动歌词，无注音、句段复读与自测模式 | 原文 + 逐行注音 + 中文译文同步高亮对照；支持单句 / AB 选段循环复读、盲听生词挖空（Cloze）与阅读挂起自动恢复 |
| **多源搜词与空格打轴** | 无多源歌词匹配、歌单监听、手动打轴或行级精修备份 | 支持网易云 + LRCLIB 歌词库与 DeepSeek 网页搜索两步选源；内置编辑器「空格打轴」模式、LRC 导出与原子 JSON 备份 |
| **本机词典与 BYOK AI 精学** | 无歌词查词、句法剖析或学习笔记整理 | 划词零等待展示 macOS 离线词典与词元/词性分析；按需触发自备 AI（BYOK）生成注音、译文、整句解析与重点词汇，预览确认后写入 |
| **原声单词本、闪卡与 Anki** | 无跨歌曲词汇积累与原声例句回顾 | 按词元跨曲目聚合生词与原句快照，点击例句可回跳原声定位播放；支持掌握度分级、闪卡自测与 Anki TSV / CSV / Markdown 导出 |
| **桌面置顶悬浮歌词** | 无原生独立桌面悬浮歌词窗 | 置顶同步展示原文、注音与译文，主窗最小化/关闭仍更新；支持锁定鼠标穿透、悬停解锁与多屏防漂移 |
| **链接转 M4A 与 CC 字幕** | 需手动命令行下载、写标签嵌封面、另找字幕并拖入资料库 | 独立页面自动清洗 B 站 / YouTube 链接，调用本机 `yt-dlp` + `ffmpeg` 转封装 `.m4a` 入库，可选提取视频人工 CC 字幕转 LRC |

## 核心场景

### 01. 原生资料库协同与三层双语精听

<p align="center">
  <img src="assets/home.png" width="100%" alt="ShinApple 主界面：完整侧栏导航、资料库曲目列表、底栏浮控与右侧三层双语歌词面板" />
</p>

- **原生资料库联动**：侧栏直接浏览「音乐」公开脚本可访问的最近添加、艺人、专辑、歌曲、喜爱歌曲及各级播放列表；支持列表内即时查找，歌单可按多字段排序、反转并各自记忆偏好。
- **三层同步对照与单句重听**：右侧歌词栏与完整/紧凑播放器同步呈现**原文 + 逐行注音 + 中文译文**，伴随柔和的焦点渐变与长前奏/间奏三点等待进度；非当前歌词模糊程度可在歌词菜单或设置中调节或关闭，双击任意已打轴歌词即可跳回该句精听。
- **自然阅读保护与底栏浮控**：手动滚动、拖动或划词时自动挂起跟随，空闲默认 10 秒后恢复同步（设置可调 2–60 秒）；底栏悬浮胶囊与完整播放器集成播控、音量、当前播放列表、译文/注音切换及悬浮歌词开关。
- **单句 / AB 复读与盲听挖空（Cloze）**：歌词区右键或菜单即可开启单句循环与 AB 区间复读，复用权威播放快照自动回跳；已收录生词以青色下划线标示，开启盲听挖空后遮盖生词，悬停或唱到当前行时自动揭示。

### 02. 桌面置顶悬浮歌词窗（鼠标穿透 & 悬停解锁）

<table>
  <tr>
    <td width="60%" align="center" valign="middle">
      <img src="assets/show1.png" width="100%" alt="主窗口与桌面置顶三层悬浮歌词协同展示" />
      <br />
      <sub><strong>主场景协同：</strong>主窗口与桌面顶部三层悬浮歌词实时联动，最小化或关闭主窗后仍持续同步</sub>
    </td>
    <td width="40%" align="center" valign="middle">
      <img src="assets/lyric.png" width="100%" alt="独立桌面悬浮歌词窗细节：原文、注音、译文与右上控制栏" />
      <br />
      <sub><strong>独立浮窗细节：</strong>原文、注音与译文三层呈现，右上集成译文开关、齿轮设置、锁定穿透与关闭按钮</sub>
    </td>
  </tr>
</table>

- **跨应用置顶，轻盈不打扰**：独立悬浮窗由应用级控制器持有，不增加额外数据库读取；主窗最小化或关闭后仍逐句同步，且不占用独立全屏空间，适合在日常工作窗口上方常驻对照。
- **锁定鼠标穿透与悬停解锁**：未锁定时可抓住正文拖动、拖拽边角缩放或滚轮阅读长句；点击锁定后整窗正文进入系统级鼠标穿透，默认悬停 3 秒（设置可调）出现解锁按钮，底栏与菜单亦可随时解锁。
- **多屏防漂移与深色齿轮菜单**：窗口坐标按显示器可见区域校验，熄屏唤醒或外接屏重连时防止贴边浮窗被推向中央；右上深色不透明齿轮菜单集成切歌、音量、播放列表、时间偏移、搜词/导入直达及与主设置联动的字号/字间距调节。

### 03. 多源在线配词与 DeepSeek 网页搜索

<p align="center">
  <img src="assets/lyrics-fetch.png" width="100%" alt="多源在线获取歌词双面板：左侧网易云与 LRCLIB 歌词库候选，右侧 DeepSeek 网页搜索两步选源" />
  <br />
  <sub><strong>左：</strong>网易云 + LRCLIB 多源歌词库按匹配度、同步状态与时长差排序 · <strong>右：</strong>DeepSeek 网页搜索两步选源提取歌词</sub>
</p>

- **网易云 + LRCLIB 双源歌词库**：在「歌词库」模式中可切换「全部来源 / 网易云 / LRCLIB」，自动回填去附注歌名与歌手，直观展示来源及「同步 / 纯文本」状态；智能排除伴奏版并优先排序高置信同步候选，日语曲目还支持罗马音转假名与按需 AI 推测原曲名。
- **DeepSeek 网页搜索两步选源**：两家歌词库均未收录时，可显式切换「DeepSeek 网页搜索」——第一步仅凭歌名与歌手检索候选网页供人工挑选可信来源，第二步抓取正文严格提取纯净歌词与可选双语拆分，绝不补全缺句或编造时间戳。
- **歌单监听自动配词与待确认队列**：在设置中勾选关注播放列表，成员变化时自动优先查网易云并回退 LRCLIB，标注「自动获取，未核对」；**仅高置信同步歌词可自动落位**，纯文本与不确定匹配统一进入待确认列表交由人工复核。
- **人工成果永远优先**：所有在线获取结果均须经导入预览确认（明确提示译文配对行数或未配对情况）后才会落库，绝不静默覆盖手动导入或精修过的歌词与翻译。

### 04. 导入预览联动与空格一键打轴（Tap-to-Sync）

<p align="center">
  <img src="assets/tap-sync.png" width="100%" alt="导入预览与空格打轴双面板：左侧状态胶囊与保存并开始打轴按钮，右侧编辑器空格打轴进度条与快捷键栏" />
  <br />
  <sub><strong>左：</strong>导入预览状态胶囊、快速补全入口与「保存并开始打轴」主按钮 · <strong>右：</strong>编辑器「空格打轴」可拖动进度条与快捷控制栏</sub>
</p>

- **导入预览无缝衔接打轴**：导入预览顶部以状态胶囊呈现行数、时间轴、译文与注音就绪情况，并直达「AI 生成译文 / 注音」；包含未打轴行时底栏提供「保存并开始打轴」主按钮，无轴歌词面板顶部同样提供快捷行动条。
- **空格一键打轴，精准顺手**：进入显式「空格打轴」模式后，随音乐播放敲击 `Space` 即为当前行记录时间戳并自动推进；支持提前补偿（默认 `-100 ms`）、跳过空行、`↑`/`↓` 移光标、`⌫` 清除时间或回退、`←`/`→` 进退 3 秒、点行试听与独立撤销。
- **权威进度控制与安全热键隔离**：顶部控制栏内置原生可拖动进度条（拖动预览时间、松手校验跳转）与「从头（0:00）」按钮，复用权威播放快照与统一偏移公式（未知进度绝不伪造 0）；普通编辑模式不抢占空格热键，退出模式或关闭编辑器立即移除监听。
- **打轴完成直连补全与本地备份**：全部行打轴完成后出现完成条，可顺手触发 AI 补齐译文/注音或直接保存；设置页「本地数据」支持自定义库目录、LRC 导出及含冲突预览的完整 JSON 原子备份。

### 05. BYOK AI 词句精学、离线词典与原声单词本

<p align="center">
  <img src="assets/ai-study.png" width="100%" alt="AI 词句学习双面板：左侧批量生成注音译文预览含演职员与结构行自动跳过，右侧整句学习解析与继续问这句追问" />
  <br />
  <sub><strong>左：</strong>AI 批量生成注音 / 译文预览（自动识别并跳过制作信息与结构标记） · <strong>右：</strong>整句语法 / 唱法解析与「继续问这句」多轮追问</sub>
</p>

- **BYOK 自备服务与钥匙串隔离**：在「设置 → AI 学习服务」内置 DeepSeek、OpenAI、硅基流动、OpenRouter、本地 Ollama 与自定义 OpenAI 兼容端点预设（远程强制 HTTPS，本机回环支持 HTTP），支持一键测试连接与默认注音形式；API Key 仅存于 macOS 系统钥匙串，不进入数据库、日志或备份。
- **智能跳过与 7 天结果复用**：AI 批量注音/译文默认补齐缺失项，自动跳过作词作曲等演职员信息与段落/纯音乐标记（保护正常歌词与伴唱）并去重同文译文，预览中仍可逐行勾选重新生成；原文修改后对应条目自动标为「待复核」，已入库歌词的匹配结果在本机复用 7 天。
- **本机离线划词词典与整句追问**：歌词区拖选词语弹出浮动条，点击「划词释义」零等待展示 macOS 离线词典与词元/词性分析（窗口尺寸拖拽记忆），再按需显式触发 AI 语境词义或整句学习解析，支持「继续问这句」多轮追问并将问答存入笔记草稿。

<p align="center">
  <img src="assets/vocabulary.png" width="100%" alt="侧边栏单词本与学习笔记：跨曲目聚合词条、原声例句高亮回播、闪卡自测与导出" />
  <br />
  <sub><strong>单词本与学习笔记：</strong>按词元跨曲目聚合生词与原声例句快照，支持原句定位回播、闪卡自测与 Anki 导出</sub>
</p>

- **跨曲原声单词本与定位回播**：侧边栏「学习 → 单词本与笔记」按词元跨歌曲聚合生词与每次出现的原句、译文及时间戳快照；当前曲目例句点击直接定位播放，已有播放队列时跨曲点播前会展示目标曲名并请求确认，避免误断当前队列。
- **全曲重点词汇、闪卡与 Anki 导出**：可一键提炼全曲重点词汇预习卡并勾选收录；单词本支持按掌握度与语种检索筛选、内置闪卡自测复习，以及一键导出 Anki 制卡文件（`.tsv`、`.csv`、`.md`）。

### 06. 从 B 站 / YouTube 链接一键转 M4A 入库与 CC 字幕提取

<p align="center">
  <img src="assets/audio-link-import.png" width="100%" alt="侧边栏从链接导入音频全宽界面：自动清洗链接、标签与封面嵌入、片段裁剪、人工 CC 字幕提取与 Cookies 透传" />
</p>

- **独立主页面与多来源依赖探测**：通过侧边栏「导入 → 从链接导入音频」或 `⌘⇧I` 进入全宽单列界面；自动探测 Homebrew、`pipx`/`pip`、MacPorts/Conda 或独立二进制安装的 `yt-dlp` 与 `ffmpeg`，缺失时提供一键复制安装命令与终端引导。
- **分享链接自动清洗与校验**：支持直接粘贴含分享文案的文本，自动提取链接并裁剪 B 站（保留分 P 参数 `p=`）与 YouTube 等追踪参数，对非具体视频页实时给出格式提示。
- **封装、裁剪、封面与安全落盘**：可选填写歌名、歌手、专辑、流派与嵌入视频封面，支持音质档位、首尾片段裁剪（`mm:ss` / `hh:mm:ss`）、网络代理、Cookies 透传来源点选（主流浏览器或 `cookies.txt`）及本地保留 `.m4a` 副本；封装后经公开脚本写入「音乐」资料库，并妥善暂存以防未开启拷贝媒体时断链。
- **可选提取视频人工 CC 字幕转 LRC**：默认开启「提取视频 CC 字幕」，仅提取人工 CC 字幕（不抓自动机翻字幕，无字幕或失败绝不阻断音频入库），自动按裁剪区间将 `.vtt` / `.srt` 转为 LRC；入库成功页可直接挑选字幕轨送入导入预览，或衔接多源搜词与本地歌词导入。

## 30 秒上手

### 1. 下载安装包

前往 [GitHub Releases (`v0.1.7`)](https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.7) 下载 `ShinApple-0.1.7-macOS-arm64.dmg`（打开后将 **ShinApple** 拖入 **Applications**）或同名 `.zip` 压缩包。

- **系统要求**：**macOS 14.0 及以上**，当前发布 **Apple Silicon（arm64）** 版本，暂未提供 Intel 安装包（最低部署目标不代表所有系统版本和硬件均已实测）。
- **签名说明**：当前发布包采用 **ad-hoc 签名，未经 Apple 公证**；若系统提示无法验证开发者，请确认下载来源后参照 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」中允许打开。
- **升级提示**：退出旧版后直接替换「应用程序」中的 ShinApple 即可，本机学习资料会完整保留（建议升级前先在设置中导出 JSON 备份）。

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
| `lyrics.sqlite` | 歌词、译文、注音、整句笔记、歌曲关联、偏移、来源版本、生词本与 AI 缓存（schema v6） |
| `lyrics.sqlite-wal` / `lyrics.sqlite-shm` | SQLite 运行期间伴生文件 |
| `lyrics.preopen.json` | 启动时尽力生成的本地快照（不替代独立位置备份） |
| `ImportedAudio/` | 链接导入音频暂存目录；仅当「音乐」未勾选“拷贝文件到媒体文件夹”时保留 `.m4a` 源文件 |

- **保存位置切换**：切到空目录时复制现有资料；切到已有歌词库时直接使用目标库而不合并，旧目录保留供确认后自行清理。自定义路径、界面偏好（含划词窗口尺寸）与非敏感 AI 服务设置存于本机 `UserDefaults`；AI API Key 仅保存于 macOS 系统钥匙串（`com.shinapple.ai-credentials`），检查服务状态时仅查询钥匙串条目，真正发起请求时才按需读取密钥。
- **备份与导出差异**：JSON 备份（v3）完整保留原文、逐行注音与学习笔记、译文、行时间、来源注记、歌曲关联、偏移、版本信息以及生词本词条和出处快照，恢复前展示冲突预览并原子写入（不含钥匙串 API Key 与 AI 缓存）；LRC 导出供其他播放器使用，不写 `[offset:]` 标签且不含译文、注音、行 UUID 与来源信息；生词本另支持 Anki TSV、CSV 与 Markdown 导出。当前导入默认上限为 **2 MiB**、**10,000 行**（及 **20,000** 条生词 / **50,000** 条出处）。
- **AI 本地缓存**：已入库歌词的匹配 AI 结果（含显式跳过状态）在本机保留 7 天，重启后可用，不写入学习资料备份；导入草稿与未保存歌词编辑稿在当前会话内复用；在「设置 → 本地数据」清空当前歌词库 AI 缓存后，清空前在途请求不会写回缓存。
- **共享歌词与资源清理**：手动解除最后一个歌曲关联时同步删除对应歌词和译文，仍被其他歌曲共享的文档会保留；设置「缓存资源管理」仅管理当前库的歌词、译文和关联，不删除已导出备份、导入源文件或「音乐」中的音频。迁移与恢复详情见 [数据迁移说明](docs/migration.md)。

### 2. 歌词格式与时间换算规则

- 支持 LRC 时间戳 `[mm:ss]`、`[mm:ss.f]`、`[mm:ss.ff]`、`[mm:ss.fff]` 与 `[mm:ss:ff]`（末尾两位按百分之一秒解析），支持分钟超过 59、单行多时间戳、元信息、`[offset:]`、空歌词时间行、未打轴纯文本及 UTF-8 / UTF-8 BOM / 带 BOM UTF-16 编码（乱序时间会排序并提示）。
- 文件 `sourceOffsetMs` 与用户 `userDelayMs` 独立保存，正用户偏移表示歌词延后，渲染、点击跳转、打轴、AB 复读区间和导出共用统一换算：
  ```text
  生效时间 = 行时间 − 文件 offset + 用户偏移
  ```
- 导出现有偏移后的 LRC 时，负时间将裁剪为 `0` 并显示提示。

### 3. 播放控制、网络与链接导入安全边界

- **Music 自动化**：仅经 `Packages/ShinMusicScript` 调用 Music.app 公开 Apple Events / AppleScript / Scripting Bridge，不使用私有 MediaRemote API，不读取、录制、下载或分发受保护 Apple Music 音频流，也不读取 Apple 官方歌词。播放快照中的位置为权威时间（内部使用整数毫秒，未知为 `nil`），展示层仅允许有上限（默认 1 秒）的单调时钟短时插值。
- **随机与临时管理歌单**：点选歌曲及筛选集合播放仅在需要保持范围与续播时创建/复用「ShinApple · 当前播放」歌单（仅含曲目引用，不改动原歌单或音频）。退出应用默认先停播并仅清理能核实归属且未被用户修改的自有管理清单（最多等待 10 秒，关闭窗口不触发）。
- **歌词关联身份**：歌词文档与歌词行使用稳定 UUID（译文、逐行注音、整句笔记及生词出处按行 ID 与文本 revision 绑定，不用数组下标）；Music 外部引用带 `music-script:persistent:` 命名空间，不按歌名自动合并，跨机迁移后缺失可靠标识由用户确认。
- **多源在线歌词获取（网易云 + LRCLIB）**：HTTP 请求仅限 `Packages/ShinLyricsProvider`，目标域名集中限定于 `music.163.com`、`interface3.music.163.com` 与 `lrclib.net`，匿名、串行限速（LRCLIB 禁用 Cookie），只查询歌曲信息与歌词文本，不读存登录凭据；歌单自动获取仅允许带同步时间轴的高置信候选自动落位，移出全部已选歌单时仅清理未人工编辑且不含人工翻译的自动文档。网易云端点并非官方公开 API，外部歌词服务可能受网络、收录或内容权限影响失败。
- **本机词典、BYOK AI 学习与 DeepSeek 网页搜索**：划词默认调用系统 `CoreServices.DictionaryServices` 与 `NaturalLanguage` 在本机离线查询。AI 学习与 DeepSeek 网页搜索请求（`/v1/tools/search` 与 `/v1/tools/fetch`）均仅由 `Packages/ShinAIProvider/Sources/ShinAIProvider/OpenAICompatibleClient.swift` 发往用户配置的 HTTPS 或本地回环 HTTP 端点；学习任务按需发送歌词、参考译文和曲目信息（整句追问附带当前问题、必要上下文、已有 AI 解析和最近三轮问答），网页搜索须由用户显式触发、仅传输入的歌名与歌手，经两步人工选源、严格提取正文（不编造时间戳）与导入预览确认后写库。AI 功能不读取或发送音乐库清单与 Cookie，API Key 仅存于 macOS 钥匙串（`com.shinapple.ai-credentials`）。文本注音与唱法贴士仅基于歌词文字生成，不读取音频，不代表歌手实际演唱唱法。
- **链接音频导入与 CC 字幕提取**：子进程调用严格限定于 `Packages/ShinAppServices/Sources/ShinAppServices/AudioLinkImportService.swift`，仅以 `Foundation.Process` 参数数组（禁止 shell 拼接）调用本机安装的 `yt-dlp` 与 `ffmpeg` 完成音频下载、可选人工 CC 字幕提取（不抓自动机翻字幕，失败不阻断入库）与元数据封装；用户选择的浏览器或 `cookies.txt` 仅透传来源参数/文件路径，应用本身绝不读取、解析、日志输出或持久化 Cookie 内容。
- **当前明确未提供功能**：逐字卡拉 OK、TTML、基于音频识别的自动打轴（已提供手动「空格打轴」模式）、变速播放、Apple Music 全曲库搜索与账号管理。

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
Mock 模式使用原创虚构曲目、歌单与歌词，窗口显示「模拟模式」标识，每次启动创建独立临时数据库，不会改动真实歌词库。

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

本项目代码与文档采用 [MIT License](LICENSE)。许可证不覆盖用户自行导入或获取的歌词、翻译、音频及其他第三方内容；使用和分发相关内容请自行确认授权。ShinApple 与 Apple Inc.、网易公司、LRCLIB 或第三方 AI 服务提供商无任何从属关系。
