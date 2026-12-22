# Coding Agent 工作规则

ShinApple 是 macOS 歌曲语言学习播放器。官方「音乐」App 负责账号与音频播放，本应用负责资料库浏览、播放控制和本地歌词学习。当前功能见 `README.md`，架构见 `docs/architecture.md`，构建与检查见 `docs/developer-setup.md`。

## 工作方式

- 使用简体中文，表达简洁自然。用户明确指令优先，先读当前任务相关文件，不擅自扩大范围。
- 主控代理负责拆分任务、委派实现和独立复跑验收，不直接写实现代码。执行代理只修改分配范围，不回退其他人的工作，完成后等待验收。
- 优先完成主线，再执行适用检查。关键规则、已知故障与数据安全应有有效测试，不为低风险改动堆积重复测试或契约。
- 创建任何分支必须先获得用户允许。使用本机已有环境配置，路径尽量相对，不把个人路径写入共享配置。
- 避免硬编码；固定协议常量、平台要求等确有需要时集中定义并说明理由。
- 长时间任务独立后台运行，避免线程断开中断任务；按任务时长低频检查，只在异常或需要处理时汇报。终止进程前确认是本任务启动的进程。
- 修改重要文档（尤其 `AGENTS.md`、`SKILL.md`）后进行审查。查询接口或工具资料时使用当前适用版本的一手资料，不把旧版本行为当作当前事实。

## 播放与网络

- 播放自动化只使用 Music.app 公开脚本词典与 Apple 官方支持的 AppleScript、NSAppleScript、osascript 或 Scripting Bridge。禁止私有 MediaRemote 等未公开播放 API，禁止读取、录制、下载或分发受保护音频。
- `Packages/ShinMusicScript` 是唯一允许发送 Music Apple Events 的模块。UI 与服务层通过项目协议使用播放能力；固定脚本和受验证参数，不把歌词、歌名等用户文本拼接为可执行代码。除播放控制、曲库读取与音频入库外，亦支持经静态参数化 AppleScript Handler（`NSAppleEventDescriptor`）按用户显式触发或可选开关将本机纯文本歌词写入 Music.app 公开 `track.lyrics` 字段（写前检查已有自定义歌词及曲目公开 `cloud status` 防静默覆盖已有内容或可能自带 Apple 官方歌词的订阅/匹配/已购/未知曲目、写后回读校验，绝不抓取或存储 Apple 官方歌词）。
- `Packages/ShinLyricsProvider` 是唯一允许访问在线歌词 HTTP 端点的歌词获取模块，端点 host 集中定义，限于 `music.163.com`、`interface3.music.163.com`、`lrclib.net` 与 `raw.githubusercontent.com`。只查询歌曲信息、歌词与翻译，匿名访问，不读存登录凭据，不绕过受限内容：网易云匿名 `/eapi/song/lyric/v1` 可渐进提取 `yrc` 逐字歌词与配套译注，严禁引入账号凭据或 `MUSIC_U` 登录态；LRCLIB 禁用 Cookie；AMLL TTML DB 仅访问 `raw.githubusercontent.com` 匿名只读静态文件并维护本地 ETag 索引缓存（禁用 Cookie、不随包分发、不将每次搜索词发送到新服务端、不自动落位无时长候选）。
- `Packages/ShinAIProvider` 是唯一允许向用户配置的 OpenAI 兼容 HTTPS 或本机回环 HTTP 端点发起学习文本请求及 DeepSeek 网页搜索（`/v1/tools/search`、`/v1/tools/fetch`）的模块（仅 `OpenAICompatibleClient.swift` 允许持有与调用 `URLSession`）。API Key 仅存于 macOS 钥匙串（`com.shinapple.ai-credentials`），不进入本地库、日志、UserDefaults 或导出备份；提示词仅传递必要的歌词文本、译文与曲目名称，网页搜索仅传用户输入的歌名与歌手、须由用户显式触发并经两步选源与导入预览确认后落库（不编造时间戳），不读传音乐库清单或 Cookie。
- `Packages/ShinAppServices/Sources/ShinAppServices/AppUpdateNetworkClient.swift` 是唯一允许访问 GitHub Releases 的应用更新网络客户端，集中 host 常量限于 `api.github.com`、`github.com`、`objects.githubusercontent.com`、`release-assets.githubusercontent.com` 和 `github-releases.githubusercontent.com`（仅 HTTPS、禁用 Cookie、校验重定向域名、强制 `sha256:` 摘要校验），Mock 模式完全离线。
- `Foundation.Process` 在 `Packages/ShinAppServices` 中仅允许位于 `AudioLinkImportService.swift` 与 `AppUpdateInstaller.swift`：前者仅通过参数数组（禁止 shell 拼接）调用本机安装的 `yt-dlp` 与 `ffmpeg` 完成链接音频下载、可选人工 CC 字幕提取（转 LRC，不抓自动机翻字幕，失败不阻断音频导入）、元数据写入及本地导入「音乐」资料库的前置准备（入库仍经 `Packages/ShinMusicScript` 的公开 Apple Events 完成）；后者仅限 `/usr/bin/ditto`、`/usr/bin/hdiutil`、`/usr/bin/codesign` 与脱离主进程的静态参数化 `/bin/zsh` 原子替换脚本（绝不拼接路径），替换前验证 `CFBundleIdentifier`、版本、`codesign` 与盘面文件，保留本机歌词库、生词本、偏好与钥匙串并清理旧版本与应用安装包，绝不修改 `.build/`/`DerivedData/` 开发构建目录。
- 仅按用户选择向 `yt-dlp` 透传 `--cookies-from-browser` 或 `--cookies` 文件路径，应用本身不读取、解析、日志输出或持久化 Cookie 内容。
- 网易云歌词端点并非官方公开 API，LRCLIB 等外部歌词响应解析失败亦应明确报告，不能猜测返回结构。获取请求串行限速，自动获取只由用户配置的播放列表成员变化触发；无时间轴的纯文本歌词不得高置信自动落位。
- 学习资料和获取结果只存本机，无云端、账号系统、遥测、上传或公共歌词库。备份为本地文件导出。

## 数据与同步

- 人工成果优先：手动导入、用户确认获取及人工编辑内容不得被自动获取覆盖或删除。自动内容带来源注记和「自动获取，未核对」标记；自动删除须同时检查来源、revision 和人工翻译。为已有歌词无损补充逐字时间轴时，须保留稳定行 ID、原文本、人工/AI 译注、整句笔记、生词本 UTF-16 出处与 `userDelayMs`，并经 `expectedRevision` 原子校验提交。
- `ShinAppleKit` 领域模型和 `ShinLyricsEngine` 不依赖 UI、播放系统、数据库或网络。新学习功能也应保持文本逻辑与播放、UI 分离。
- 存储集中于 `ShinAppleData`，使用事务、revision 和显式增量迁移；GRDB 精确锁定 7.7.0。文档与绑定原子写入，导入默认不覆盖旧资料，任何失败不得清库或重建用户数据库。
- 本地学习资料以 UUID 为主键，Music persistent ID 等仅是带来源命名空间的外部引用，不当作 Apple Music 目录 ID。不按歌名自动合并或永久关联；缺少可靠标识时由用户确认。
- 歌词行使用稳定 UUID，翻译、逐行注音与整句学习笔记绑定行 ID 与文本 revision，不用数组下标；原文修改后相应译文、注音与学习笔记标为待复核。重复词语的不同位置分别处理，生词出处按行 ID 与 UTF-16 词段偏移定位并保留原文快照。
- 播放快照中的位置是权威时间，不能用计时器累加冒充进度。展示层只允许基于最近有效样本做有上限的单调时钟插值，新样本立即校正；未知值使用 nil，不显示为 0。
- 内部时间为整数毫秒，`userDelayMs > 0` 表示延后，文件 offset 独立保存；渲染、跳转、打轴、AB 复读区间和导出共用同一转换逻辑。
- 异步结果必须检查生命周期和请求顺序（epoch、seq 或等价机制）。切歌、取消导入或切换文档后，旧结果不得覆盖新状态；定时器、监听与动画可取消、可清理。
- 离线本机词典（`CoreServices.DictionaryServices` + `NaturalLanguage`）默认零网络响应划词查询；AI 学习功能（逐行注音、整句解析、生词语境解析、全曲重点词汇提炼）均遵守人工成果优先原则，必须由用户主动触发、预览或确认后写入并校验 `expectedRevision` 与稳定 `lineId`，不随切歌调用或静默覆盖人工成果。文本注音仅基于歌词文字生成，不代表歌手实际演唱唱法，不读取音频推断唱法。
- 生词本（`vocabularyEntry` / `vocabularyOccurrence`）、单句/AB 选段复读与盲听生词挖空（Cloze）复用权威播放快照与临时绘制属性；AB 复读按当前曲目键、`trackEpoch` 与文档 ID 评估回跳，不独立计时。
- 同步至 Apple Music 自定义歌词默认关闭自动同步，采用纯文本去时间轴输出，写前基于公开 `cloud status` 与现有 `track.lyrics` 实行双重保护：仅对纯本地/已上传且无自定义歌词的曲目免确认写入，不静默覆盖 Music.app 已有自定义歌词或可能自带官方歌词的 Apple Music 订阅/匹配/已购/未知曲目（同步偏好仅存于本机 `UserDefaults`，不写入本地库与备份）。

## 验证与隐私

- 本地源码按七个 Swift 包组织：`ShinAppleKit`（领域模型与协议）、`ShinLyricsEngine`（纯时间轴索引与分段查询）、`ShinAppleData`（GRDB/SQLite 存储、迁移与备份）、`ShinAppServices`（业务工作流、本机离线词典、链接音频/字幕导入与 GitHub Releases 应用自动更新）、`ShinMusicScript`（唯一 Music Apple Events 适配）、`ShinLyricsProvider`（唯一在线歌词 HTTP 获取：网易云、LRCLIB 与 AMLL TTML DB）与 `ShinAIProvider`（唯一 OpenAI 兼容学习文本与 DeepSeek 网页搜索客户端及钥匙串凭据存储）。
- 测试、截图、示例只使用原创虚构内容；不提交真实用户歌词、音乐库清单、凭据或个人环境文件。HTTP 测试通过注入会话与 URLProtocol 拦截，默认不访问真实网络。
- 系统接口有疑问时先查本机脚本词典和官方文档。终端脚本可用不代表打包 App 已获权限，相关变更分别验证终端与 App。
- 执行适用的 lint、typecheck、单元测试、集成检查、GUI 检查和构建。真实 Music 授权、播放和在线接口联测不进入无人值守 CI；自动化通过不等于真实环境通过，未执行如实标注。
- 私钥、token、API key、真实环境文件和签名材料不得进入版本控制、构建产物、日志、备份或测试附件。客户端可见配置视为公开；提交前审查 diff 并运行 `scripts/check-secrets.sh` 与 `scripts/audit-outbound.sh`。
- 发布文档描述当前功能和必要开发规则，不混入内部任务卡、联测日志、证据编号或个人路径。数据模型、技术栈、安全边界及用户行为变化时同步更新相应文档。
