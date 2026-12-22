# 架构

ShinApple 使用 SwiftUI 构建界面，局部使用 AppKit 管理窗口和歌词文本布局。官方「音乐」App 负责实际音频播放，ShinApple 通过公开脚本读取状态和控制播放。本地歌词资料与官方音乐账号独立。

## 模块

| 模块 | 职责 |
|---|---|
| `App/` | 界面、窗口（含主歌词面板与桌面悬浮歌词 60/120Hz Apple Music 风格逐字扫词渲染、无本地歌词分点引导与竖排操作空态、歌词菜单直达在线获取与手动导入、统一多源歌词库候选打轴质量核验与 DeepSeek 网页搜索两模式搜词及导入预览无损补充逐字决策/差异界面）、界面状态及服务接线 |
| `ShinAppleKit` | 领域模型（歌词、逐字时间轴/声部与生词模型）、播放和存储协议、LRC（含增强型）/ TTML / 明文 QRC / 明文 KRC / YRC（`YRCParser`，含 `ytlrc`/`yromalrc` 对齐挂载）本地解析与 Schema 校验、Mock |
| `ShinLyricsEngine` | 纯时间轴查询（含显式行终点、并发多行与零烘焙逐字进度）、歌词分组、偏移换算与单句/AB 播放区间计算 |
| `ShinAppleData` | GRDB/SQLite 存储（含生词本和 AI 结果缓存）、事务、迁移、备份（v4，兼容 v1–v4）校验与恢复 |
| `ShinAppServices` | 导入（含内置译文/注音开关投影与 `WordTimingMergeService` 无损补充逐字时间轴）、关联、编辑与打轴计算（含逐字/声部变更护栏）、AI 学习协同与本机词典查询、AB 循环状态机、播放与歌词协调（含只读插值、`KaraokeSmoothClock` 视觉锁相时钟与逐字查询）、Apple Music 自定义歌词排版与同步、导出（含 LRC 富字段损失提示与生词本导出）与备份工作流、本机链接音频下载/可选 CC 字幕转 LRC 与标签封装服务，以及 GitHub Releases 版本检查、带进度下载校验与安全原子更新替换 |
| `ShinMusicScript` | 唯一 Music Apple Events 适配层，包含资料库、播放选项、`playerPosition` 采样中点打标、封面读取、本地音频文件入库与公开自定义歌词写入 |
| `ShinLyricsProvider` | 唯一在线歌词 HTTP 获取层（AMLL TTML DB、网易云与 LRCLIB），包含多源候选查询、网易云匿名 `/eapi/song/lyric/v1` 渐进 `yrc` 提取与回退、`AMLLTTMLClient` / `AMLLIndexCache` 静态索引缓存、纯本地 `findCachedMatch(neteaseSongId:)` 查表与本机匹配、匹配打分隔离与双语 LRC 合成 |
| `ShinAIProvider` | 唯一 OpenAI 兼容学习与 DeepSeek 网页搜索（`/v1/tools/search`、`/v1/tools/fetch`）HTTP 客户端（HTTPS / 本机回环端点）、提示词构造、正文提取解析与 macOS 钥匙串凭据存储 |

界面和服务通过注入协议调用播放、存储与歌词获取能力。领域模型和歌词引擎不依赖 SwiftUI、AppKit、播放系统、数据库或网络；网络层不直接写数据库，获取结果复用歌词导入与确认流程。

## 播放与歌词同步

Music 脚本快照是播放状态和位置的权威来源，所有内部时间使用整数毫秒，未知位置用 nil。`ScriptingBridgeExecutor` 在读取 `playerPosition` 前后采集单调时钟中点（`positionSampledAtMonotonicMs`）作为样本锚点，降低跨进程调用耗时带来的相位抖动。展示层在播放中从最近一次位置变化或播放开始的有效样本按单调时钟短时插值，默认最多外推 1 秒。重复位置沿用原锚点，到达上限或确认停滞后冻结显示并标记陈旧。暂停、切歌、跳转读回及变动的权威位置会重置插值。

播放请求入队时登记优先权，AppleScript 仍经进程内同一脚本门串行执行。实际等待执行的播放脚本优先于采样，采样可在长列表建立的批次之间及播放确认等待期间继续；资料库和列表封面脚本在每段脚本边界让播放先行。采样与控制统一先进入脚本门，再取播放执行锁；取消、dispose 和命令完成均释放排队优先权，专用退出清理仍可执行。已开始的单个 Apple Event 无法抢占。

当前曲目封面使用专属 Scripting Bridge 实例与独立锁，不持有播放执行锁；单次事件沿用统一超时，读取前后的 persistent ID 必须一致。切歌或取消后不再发起尚未开始的旧封面读取，迟到结果仍经曲目身份核验。封面暂不可用时，每次曲目变更或可见请求最多补试两次；资料库封面按真实来源定位，缺失及无法解码结果只短暂缓存，用户刷新或切换来源也可重新尝试，不随播放进度无限请求。

随机播放先核对请求成员与原用户歌单或资料库的完整成员，数量与成员均一致时，通过公开 `play` 直接启动该来源。搜索、艺人分组等子集使用应用管理歌单；已有同成员管理歌单时，重新验证预期名称、所有权标记和完整成员后复用，避免重复创建与逐曲复制。

点选指定歌曲时，将完整可见列表按所选曲旋转为「所选曲至末尾，再接开头至所选曲之前」，数量与成员不变，使用公开 `play targetPlaylist without once` 整单起播，避免单曲引用使 Music 切到资料库或在一曲后停止。所选曲是原来源首曲且完整顺序一致时使用原来源；其余情况优先复用旋转顺序一致、名称及所有权标记仍有效的自有管理歌单，无可用上下文才新建。管理歌单通过公开 `make user playlist` 和 `duplicate` 创建，只复制已有曲目引用，不修改原歌单或音频。复制时寻找连续区间，在同次脚本中核对该 numeric range 的全部ID及顺序后批量复制；索引不适用时按 persistent ID 逐项复制。每批最多执行24次复制操作，连续区间算一次，读回完整的已追加前缀后保存进度，批次之间检查取消。空歌单先检查曲目数量，不读取空列ID；已登记的非空管理歌单被用户清空时不再复用，也不删除用户改动。整个列表核对完成后才允许起播。

普通和随机启动都在 `play` 前读取目标歌单身份，`play` 后仅返回已保存的身份。普通点播先保存并暂关随机，再验证实际首曲；起播前不适用，或起播与确认失败、取消时恢复已知的原随机偏好，不修改 `fixed indexing`。起播后确认真实歌单身份、完整成员顺序、所选曲及正在播放，再恢复或设置随机状态并再次确认。确认及随机重设阶段短暂的对象缺失（`-1728`）在原有5秒期限内重验，`play` 自身的错误立即报告。随机启动只有在来源、完整成员、随机状态和 `playing` 均符合要求时才报告成功。

随机启动先尝试设置歌曲随机模式再播放；冷启动暂时无法预设随机状态时，先启动并在有界确认中核对来源及完整成员、设置随机，再播放同一歌单一次并再次确认。上一首、下一首和续播由 Music 在已确认的来源中执行。应用记录管理歌单所有权与成员，保留当前及最近一个可复用上下文；新播放确认后在短预算内最多处理两个更旧的自有清单，不遍历全部历史清单。回收重新核对非当前、准确名称、随机所有权标记及完整成员，失败不否定已成功的播放，留给退出清理。退出时只清理仍保持原状的管理歌单，用户修改后的歌单保留。已发出播放请求但尚未确认的歌单保留保护记录，未确认时不报告播放成功。

主页设置默认开启退出清理，偏好保存在本机 UserDefaults。正常退出通过 AppKit 的延迟退出流程，先同步取消本应用的订阅、播放与浏览任务、失效自动获取，并 dispose 播放控制器，使在途及排队中的旧命令失效；再在同一播放命令串行队列中只发送一次停止；Music 返回尚未停止时，在短预算内只读确认并响应取消。除 `stopped` 外，仅兼容 Music 停播后报告 `paused` 且当前歌曲、当前歌单均不存在的状态；普通暂停和活动播放仍拒绝清理。确认后才清理本机记录且所有权、名称、完整成员仍可验证的全部应用临时清单，包括刚停止播放的清单。用户修改过的清单保留，不凭名称删除无法核实归属的历史清单。完成或失败后放行退出；最多等待 10 秒，超时取消清理并立即放行，不等待尚未返回的 Apple Event。重复退出共用一轮清理；关闭设置及 Mock 仅停止本 App 任务，关闭窗口不触发退出流程。

侧栏的「喜爱歌曲」直接使用 Music 返回的用户播放列表 persistent ID，不从全库的 `favorited` 标记合成，也不按名称猜测或合并同名歌单。公开 `special kind` 中的 Library / Music 容器不作为用户歌单展示，其他及未知类型保留。点星在点击时的真实来源中定位曲目，以 Music 读回值更新标记；随后失效歌单成员缓存，并重读当前歌单，保留搜索、选择及滚动位置，避免喜爱或智能歌单继续显示旧成员。Music 未向公开脚本暴露的歌单无法额外推造。

当前播放列表通过公开 `current playlist` 识别资料库或用户歌单，再独立分页读取；不从浏览页面推测系统待播队列。切歌、关闭弹窗及重试会取消旧读取并检查请求顺序；来源未知时清空旧列表。

歌单浏览默认保持公开脚本批量返回的曲目顺序，不按歌单名称推测排序。Music 的 `fixed indexing` 可影响曲目索引与播放顺序的关系，但当前批量读序不保证等同官方界面显示顺序；`item.index` 也不能直接当作界面排序字段。用户可选择字段和方向，偏好仅按歌单 persistent ID 保存在本机 UserDefaults；同值稳定保留返回顺序，未知字段始终放末尾，过滤后沿用排序，并将完整显示顺序交给播放上下文。公开词典没有界面当前排序字段、升降序或收藏时间；添加时间采用 Music 返回的 `date added`，不保证与官方最近添加显示或收藏时间一致。

播放上下文错误以固定阶段和可选数字错误码跨层传递，不携带系统原始错误、曲目字段或脚本文本。建立、启动及随机确认失败与原来源不可用分别说明；建立失败后继续读取 Music 的实际当前列表，不把浏览页的筛选结果当成已经生效的待播列表。

文件 `sourceOffsetMs` 与用户 `userDelayMs` 独立保存，统一由 `LyricsTimelineIndex.effectiveTimeMs(rawMs:sourceOffsetMs:userDelayMs:) = rawMs − sourceOffsetMs + userDelayMs` 换算行起点 `startMs`、显式行终点 `endMs` 与逐字时间片 `wordSpans`。正用户偏移表示延后；显示、点击跳转、打轴、AB 复读区间和导出共用同一公式，调节延迟时复用原始快照（零烘焙、无累计漂移），逐字进度查询 `wordProgresses(forLineId:playbackMs:)` 为纯函数按需计算。未打轴的行保留为静态文本，不冒充同步行。当文档包含显式 `endMs` 时，索引支持重叠多行并发活跃查询（保持文档顺序）；句间短换气（`< 3,000 ms`）保持上一活跃行避免闪烁，而 `>= 3,000 ms` 的段间空白及末句显式终点后的尾奏清屏为 `.cleared`（播放位置达到或超过曲目总时长仍返回 `.noCurrentLine`）。

用户偏移命令捕获当前绑定与文档 revision，并按调用顺序保存。存储事务重验目标，仅修改仍匹配的现有绑定偏移；换绑、解绑或人工编辑后拒绝旧命令，不创建绑定或回写关联字段。切歌后已提交的合法命令仍保存原歌词，错误提示按界面生命周期失效，不影响新歌曲。

关联刷新先等待已提交的偏移保存链，再重验请求是否仍有效并读取关联；快速切走后返回原歌曲也会读到已保存的偏移。刷新同时捕获偏移状态序号，同绑定、同文档版本的迟到查询不能覆盖更新的本地偏移。新绑定或文档版本使用其自身偏移。

等待展示只使用实际前奏、LRC 空白行以及显式 `endMs` 产生的明确空白区间，不凭无终点相邻歌词的间隔猜测句尾。较长等待（`>= 3,000 ms`）显示三点，由权威播放位置依次填满；暂停冻结，未知位置不猜测进度，减少动态效果时使用静态样式。`LyricsWaitingInterval.kind`（`.prelude` / `.interlude`）与可选 `anchorLineId` 解耦：界面按 `kind` 区分前奏与间奏文案，并按 `anchorLineId == nil` 在对应 `nextLineId` 前动态排布多段合成等待槽，兼容曲首前奏与多段显式 `endMs` 间奏；连续空白合并为紧凑槽，短等待（`< 3,000 ms`）收起且不中断主面板焦点柔化；播放推进、暂停和 seek 只更新显示状态，不改变歌词行位置。

同步歌词的普通前进从当前视口轻缓起步，连续目标沿用当前滚动速度。亮度和清晰度按视口位移交接，新句靠近阅读位置才完整高亮；当并发存在多条活跃行时，主歌词面板的滚动锚点优先选择首个非背景和声行（`isBackground != true`，无主唱行时回退首行）。权威采样跨过近处短句时直接过渡到已确认的新句。远距跳转用淡出、定位、淡入避免扫过中间段落，减少动态效果时直接定位。主歌词面板（独立侧栏、完整与紧凑播放器共用的 `NativeLyricsScrollView`）现已支持与桌面悬浮歌词一致的 Apple Music 风格逐字高亮（共用 `lyrics.karaokeHighlightEnabled` 偏好开关，默认开启）：基于 `KaraokeSmoothClock` 温和锁相视觉时钟与 `KaraokeWaveEnvelope` 纯时间动效包络（整行连续扫词前沿、已唱音节约 `0.06em` 上浮并保持、仅 `>= 1s` 长音逐字符轻微放大与柔和光晕、整句离开活跃集合后约 `450ms` 平滑回落，支持 60/120Hz），通过 `KaraokeSweepGeometry` 把整句各物理折行按字形宽度拼成一维扫词轴求出连续单调前沿，并以每物理行至多一个透明层的行级 smoothstep `.destinationIn` 渐变遮罩绘制已唱色，经 `LyricsFocusLayoutManager` 统一渲染于无模糊（`blurRadius == 0`）、模糊锐利行（`sharpness >= 1`）及过渡柔化离屏位图（`sharpness < 1`），仅对受影响活跃行原文区域执行局部 `setNeedsDisplay(dirtyRect)` 避免高频渲染误触其他模糊行的 vImage 卷积；同时复用宿主 `CADisplayLink` 与 `InterpolatedPlaybackClock`，严格保留 `NSTextStorage` 原文零改动，完整兼容 5 档模糊、原生拖选划词（有选区时即时恢复均匀高亮）、生词青色下划线（Pass 2 跳过重复绘制）与盲听 Cloze 挖空（Pass 2 跳过隐藏词段零剧透），并在暂停（保留定格进度）、时钟陈旧（冻结最后有效视觉位置）、待处理 seek、窗口不可见、关闭开关、无逐字时间轴、存在文字选区、扫词与上浮全部到位且无退场回落或系统开启「减少动态效果」（自动退化为离散词段高亮）时停止高频动画帧。主歌词面板亦支持对唱多声部左右对齐与背景和声视觉分层：纯函数解析文档内非空、非背景、非合唱（排除 `metadata["agent:<id>"]` 含 `group` 或 `v1000`/`v2000`）的个人声部，去重数 `>= 2` 时启用对唱对齐（首个个人声部左对齐、其余个人声部右对齐，无声部与合唱保持左对齐，背景和声优先按自身个人声部对齐，否则继承 `parentLineId` 所属主句方向）；背景和声采用更轻字号/字重（原文约 `0.74x` `.semibold`、注音与译文约 `0.88x` `.regular`）、`10pt` 层级微缩进（左对齐走 `headIndent`、右对齐走负 `tailIndent`）、紧贴所属主句的 `12pt` 段后间距（严格大于 `6pt` 最大模糊半径 + `2pt` 局部脏矩形外扩，避免高频渲染误触相邻模糊行 vImage 卷积）及柔和亮度分层（非逐字活跃原文 `0.82` / 注音 `0.82` / 译文 `0.78`，逐字模式未唱 `0.32` → 已唱 `0.86`），右对齐行的整句学习笔记书签自动避让至左侧 `x = 6`，且主唱/和声重叠进出切换保持焦点清晰度平滑过渡不硬闪，全程零改动 `NSTextStorage` 字符内容以保证 `LyricWordSpan` 与 `VocabularyOccurrence` 的 UTF-16 偏移零漂移。

异步操作检查曲目或文档生命周期与请求顺序，防止旧结果覆盖新状态。采样、监听和动画可取消。手动歌词滚动、拖动和选词暂时挂起自动跟随，停止阅读后按本地设置的空闲时间恢复；设置变化按最后实际阅读活动重算，不当作新的阅读动作。导入、编辑与进度拖动各自保留明确的预览和提交边界。导入保存成功后自动关闭导入页，重查关联后核对曲目、文档、服务实例和导入代次，再立即恢复歌词跟随；暂停仍按已知权威位置定位，未知位置不猜测当前行。

完整与紧凑播放器的歌词动作合并到顶栏菜单，独立歌词侧栏保留自己的入口，两者共用 `LyricsMenuActions`。菜单按面板状态启用偏移、译文、编辑与解除关联，并在编辑分组上方直接提供「在线获取歌词…」与「手动导入歌词…」入口（已有歌词时无需先解除关联，直接进入导入预览并衔接「仅补充逐字时间轴（推荐）」或替换关联）。解除确认固定曲目、生命周期、面板实例、文档和 revision；确认前与写事务中分别重验，切歌、换库、换绑或编辑后拒绝旧请求。解除最后一个歌曲关联时同时删除歌词和译文；共享歌词仅解除当前歌曲关联。

独立悬浮歌词窗由应用级控制器持有，复用同一播放快照、歌词面板和同步协调器；只投影当前曲目、生命周期与稳定行 ID 均匹配的已载入文档，不增建采样、索引或数据库读取。浮窗浏览与主歌词区的手动滚动、编辑挂起独立，主窗隐藏或关闭不停止同步；窗口位置按当前显示器可见区域校正，偏好只保存在本机。锁定使用系统整窗鼠标穿透并隐藏工具区，在鼠标悬停达到设置的等待时间后显示独立解锁按钮，避免正文拦截下方窗口操作；离开、解锁或关闭时清理悬停等待与按钮。底栏和应用菜单保留解锁入口；原生边角缩放区固定对侧锚点并约束最小尺寸和屏幕边界，中心区域保留歌词交互。悬浮窗不参与原生全屏。

未锁定时，悬浮窗正文与空白区域支持原生拖窗并显示抓取手形；工具按钮与边角缩放区优先命中，滚轮仍用于阅读长句。缩放方向使用适用系统版本的边角光标，不显示固定的右下角箭头。

悬浮歌词齿轮菜单复用现有在线获取与导入入口，恢复已知主窗口或通过主窗口组重开，再进入同一预览确认流程。悬浮歌词字体大小与字间距通过各自的本机 `UserDefaults` 偏好在浮窗与主设置间立即同步，字体与字距只用于浮窗原文和译文的测量与换行，保留默认比例及系统辅助功能缩放，不更改主窗口的歌词排版；逐字高亮开关（`lyrics.karaokeHighlightEnabled`，默认开启）则在主设置、歌词选项菜单与悬浮歌词齿轮菜单间全局同步，同时作用于主歌词面板与桌面悬浮歌词。

主歌词面板与悬浮歌词窗的逐字高亮以 `playerPosition` 采样中点打标锚定的 `InterpolatedPlaybackClock`（不改变 `MusicScriptPlaybackController` 默认 400ms 采样周期）与 `PlaybackLyricsCoordinator` 的线程安全只读查询（`display(atPlaybackMs:durationMs:)` 与 `wordProgresses(forLineId:atPlaybackMs:)`，零新建索引、零额外读库）为权威基础，再经展示层锁相时钟 `KaraokeSmoothClock` 输出单调连续的双精度视觉进度（400ms 采样相位微差只以 ±6% 以内速率吸收、中等偏差连续加大至 ±25%，视觉位置绝不倒退，不篡改权威播放位置；切歌、换文档、偏移变更、暂停或大步跳变时立即硬对齐，短暂陈旧时冻结最后有效视觉位置避免闪白/闪暗）。两者共用 `KaraokeWaveEnvelope` 纯时间动效包络（未唱约白 `0.40`、已唱白 `1.0`；整句一条连续 smoothstep 柔边扫词前沿，首词自 `a₀ - f/2` 起扫、末词扫至 `bₙ + f/2`；已唱音节随扫词 ease-out 上浮约 `0.06em` 并保持到整句结束，普通音节不缩放、不发光；仅词时长 `>= 1s` 的长音在演唱期逐字符错峰放大至多 `1.07x` 并带柔和白光，唱完后回落；支持 60/120Hz，主歌词面板与桌面悬浮窗同步生效）以及 AppKit/CoreGraphics 扫词内核 `KaraokeSweepGeometry`（悬浮窗经 `KaraokeLineRenderer` 与零交互拦截的 `KaraokeLineView` 桥接，并以忽略 `wordProgresses` 的 `ContentKey` 避免高频刷新反复触发滚动回顶；主歌词面板经 `LyricsFocusLayoutManager` 叠加于原生 `NSTextView`），把整句物理折行拼成一维扫词轴，跨词、跨折行前沿连续无断裂；每个物理行至多一个透明层（未唱底色逐词按各自上浮绘制，前沿带已唱色在同一透明层内绘制后施加一次行级渐变遮罩，完全已唱片直接绘制，只有强调长音使用阴影），并对背景和声分层呈现（上浮与强调幅度更小）；主歌词面板的逐字行离开活跃集合时冻结叠加层，上浮、已唱色与光晕按单调时钟约 `450ms` ease-out 平滑回落；在暂停、时钟陈旧、待处理 seek、熄屏/窗口不可见、当前歌词无逐字时间轴、存在文字选区、关闭偏好开关、扫词、上浮、强调起落与整句回落全部静止或系统启用「减少动态效果」（自动退化为无上浮、无放大、无光晕的离散词段高亮）时停止高频动画帧。

## 身份与人工成果

歌词文档和行使用稳定 UUID，翻译、逐行注音与学习笔记绑定具体行及文本 revision，不能依赖数组位置。`LyricLine` 向下兼容扩展可选逐字与声部字段：`wordSpans: [LyricWordSpan]?` 以 UTF-16 偏移（`utf16Location` / `utf16Length`）锚定唯一权威 `line.text`，与生词本出处共用同一坐标系实现零漂移；另支持显式行终点 `endMs`、原始声部标识 `agentId`、背景和声标记 `isBackground`（仅 `true` 编码）及背景和声归属主句的可选弱引用 `parentLineId`（非强外键）。`LyricsParser` 本地统一解析标准/增强型 LRC（`<mm:ss.ff>` / `<mm:ss.fff>`）、TTML（含 AMLL 扩展、内置译文与注音、声部与背景和声元数据）、明文 QRC（兼容 XML 外壳与裸文本，XML 内为 LRC 时自动回退）、明文 KRC（含 `[language:base64]` 容错解析）、YRC（`YRCParser`，解析 JSON 制作人元数据行、绝对毫秒前缀三元组逐字时间片，并提供 `attachAlignedAnnotations` 对 `ytlrc`/`yromalrc` 执行时间戳精确及 `<= 15 ms` 唯一无冲突容差挂载）与纯文本，并在解码前拦截加密二进制 `.krc`（`krc1` 魔数）。导入预览由 `ImportWorkflowService` 提供「保留内置译文」「保留内置注音」双独立开关（仅投影有效文档，不改写原始解析结果或预览期 AI 注解）。当目标歌曲已绑定本地歌词且新导入（本地文件或在线获取）含逐字时间轴时，由无状态纯函数引擎 `WordTimingMergeService` 自动预检并默认推荐「仅补充逐字时间轴」（`.mergeWordTimings`，可随时切回 `.replaceBinding`）：以「有效字符」键（逐字素 NFKC、忽略大小写、空白与 Unicode 标点）执行稀疏单调加权 LCS 对齐并结合原/新行生效时间与 `userDelayMs` 消除重复副歌等时间歧义（无时间轴重复行次数不等时判为 `.ambiguous` 跳过，并在锚点窗口内按字符重叠率标注邻近 `.textDiff` 供逐行差异预览），再经安全 UTF-16 重投影（原文一致时直接平移；仅差标点、大小写、全半角或空白时按有效字符逐一映射源词段并把目标行多出的标点并入相邻词段，时间戳原样沿用不插值；校验区间越界、乱序重叠与代理对边界）、跨 `sourceOffsetMs` 换算及 `> 2,500 ms` 异剪辑版按原行起点相对平移与单调校验，最终通过 `LyricSchemaValidator` 守门（异常行回退原状）；确认写入时经 `GRDBLyricsStore.updateDocument(_:)` 校验 `expectedRevision` 原子更新原文档（递增 `revision`）并保持既有 `SongBinding`、`userDelayMs`、稳定行 ID、原行文本、原有人工/AI 译注、整句笔记与生词本 UTF-16 出处不变（`confirmImportIfUnbound` 绝不改写既有绑定文档）。`LyricsEditingService` 维护富字段一致性：修改歌词原文时清空该行 `wordSpans`（撤销恢复）；修改行起始时间时校验边界并对 `endMs` 与全部 `wordSpans` 刚性平移，任一越界或清除/从无到有设时间时安全降级为行级（可撤销）；删除主句时同步清理其他行指向它的 `parentLineId`（可撤销）；内联双语拆分行同步清空 `wordSpans`。`LRCExporter` 继续仅导出行级起始时间与不写 `[offset:]`，并按需汇总逐字时间轴、显式行结束时间、声部/背景和声、注音与学习笔记的损失说明。Music persistent ID 使用 `music-script:persistent:` 命名空间；旧备份的目录身份仍可读，不将两类标识混用，也不按歌名自动合并。

歌词库获取、AMLL 逐字库、DeepSeek 网页搜索与视频字幕导入的歌词均通过 `FetchProvenance` 记录来源（`amll-ttml-db`〔展示名「AMLL 逐字库」〕、`netease`、`lrclib`、`deepseek-web`、`video-subtitle`）、带命名空间的外部引用（如 `amll-ttml-db:raw:<key>`、`amll-ttml-db:ncm:<id>`、`netease:song:<id>`、`lrclib:track:<id>`）、匹配方式与获取时 revision 等注记，界面据此展示统一来源名称；`LyricDocument.neteaseFetchSongId` 严格解析 `netease:song:<正整数>`，供打开在线获取弹窗时为 AMLL 检索提供精确置顶依据。在线获取弹窗简化为「歌词库」与「DeepSeek 网页搜索」两种模式，默认进入「歌词库」：

- **统一歌词库（「全部来源 / AMLL 逐字库 / 网易云 / LRCLIB」四项来源筛选）**：弹窗首次显示默认位于「歌词库 · 全部来源」并通过幂等的 `startInitialSearchIfNeeded()` 自动发起一次检索。在「全部来源」下采用分级策略：第一阶段并发检索本机缓存的 AMLL 逐字库（由 `AMLLTTMLClient` 与 `AMLLIndexCache` 按需匿名只读 `raw.githubusercontent.com` 上的社区开源静态索引〔JSONL 倒序去重、单值长度截断与 `rawLyricFile` 白名单校验〕与 `.ttml` 文件；索引独立缓存在 `~/Library/Caches/<bundle-id>/amll-ttml-db/`，不随包分发、不进歌词库目录与备份，Mock 模式 `cacheDirectory == nil` 零触网零落盘，支持 `Accept-Encoding: gzip`、ETag 304 轻量刷新与断网离线复用，检索全在本机内存完成不外发搜索词）与网易云（含既有假名回退与仅搜歌名回退）；合并排序在 `LyricsMatchRanker.rankOnline` 基础上将满足「精确命中已知网易云 ID」或「标题匹配（精确/音译/别名/包含）且无明确歌手冲突」的 AMLL 逐字候选优先置顶（存在明确歌手冲突且非已知 ID 精确命中时不得越过精确网易云候选）；AMLL 未收录或加载失败时在「全部来源」下静默跳过不输出噪音横幅；仅当第一阶段 AMLL 与网易云均无可用候选时，第二阶段自动静默回退检索 LRCLIB（含假名/仅搜歌名回退）。用户显式切换为单一来源（`AMLL 逐字库` / `网易云` / `LRCLIB`）时仅检索该源不做跨源回退，切至「AMLL 逐字库」时在来源行右侧提供轻量 ETag 304「刷新索引」按钮（含缓存条目与更新时间 tooltip）。
- **候选展示、网易云逐字提取与隔离边界**：候选卡片对 `.amllTtmlDb` 候选不再重复展示来源胶囊，仅以单个紫色「逐字」胶囊标示（hover 说明来自 AMLL 逐字库）；`LyricsMatchRanker` 仍彻底隔离 `.amllTtmlDb`，无论是否附带时长均保持 `isAutoHighEligible == false`（守护自动获取安全边界、严禁无时长候选项单独自动落位），仅在手动候选行 UI 中对精确网易云 ID 命中或「标题精确/音译匹配且歌手精确/音译匹配」的 AMLL 候选展示绿色「高度匹配」；其他来源按需展示来源胶囊、预取或核验得到的正文首句预览（含悬停多行预览）以及「逐字」「已打轴」「N 行未打轴」「无时间轴」「无歌词」「疑似罗马音」提醒标签；`NeteaseLyricsFetchModel+QualityProbe.swift` 对 LRCLIB 等含预取正文候选同步零网络本地调用 `LyricsParser.parse` 统计打轴/未打轴行数，并在后台串行渐进探测前列网易云候选（默认最多 3 条，遵循 `NeteaseLyricsClient` 限速与 `probeGeneration`/`generation` 取消边界）：探测完成即缓存 `OnlineLyricsPayload` 并按同置信分级相近分簇（分差 `<= 10`）优先按打轴质量（逐字完整 > 逐字部分 > 完整行级 > 待检测 > 部分未打轴 > 无时间轴 > 无歌词）重排且绝不让低置信跨歌手候选越权，未手动点选时高亮自动跟随新首位、手动点选后不抢焦点，交付命中缓存时零二次请求秒进导入预览，同弹窗切源复用缓存、关窗取消清空。底部与空态统一展示「没找到？试试 DeepSeek 网页搜索（需要配置 API KEY）」。网易云匿名请求 `/eapi/song/lyric/v1`（严禁引入账号凭据或 `MUSIC_U` 登录态）可渐进提取 `yrc` 逐字歌词与配套 `ytlrc` / `yromalrc`（不将行级 `tlyric` 硬配给 `yrc`），并附带 `fallbackLRC` / `fallbackTranslatedLRC`；手动与自动获取收到 `.yrc`（或 `.ttml`）载荷时绕过 `BilingualLRCSynthesizer`，直通 `ImportWorkflowService.ingest(fileData:filename:alignedTranslatedLRC:alignedRomanizedLRC:)` 经 `YRCParser.attachAlignedAnnotations` 精确挂载译注，当 `.yrc` 解析不可导入或异常时平滑回退 `fallbackLRC` 链路（同步执行时间轴与疑似罗马音核查）。手动获取结果均须经导入预览确认后落库。

手动与自动获取统一排除标题明确标注伴奏、伴奏版或独立英文单词 Instrument / Instrumental（可接「版」）的候选，不根据歌手或专辑推断，其余候选保留歌名中的版本文本。`LyricsTextQualityInspector` 按载荷格式（`.lrc` / `.ttml` / `.yrc`）清洗正文并检测疑似日语罗马音。打分对明确歌手冲突扣分（任一侧缺歌手不扣），标题未命中但分属不同文字体系、歌手精确或日语读音音译匹配且时长差 ≤ 1s 时给予跨语种同曲 +10 加分（仍不放行自动落位）；明确无时间轴的纯文本歌词强制不进入自动落位（置信度最高降至中置信），疑似日语罗马音歌词扣分降权、置信度上限为低置信且禁止自动落位。多源总分相同时依次按非疑似罗马音优先、有时间轴（非明确纯文本）优先、来源优先级（`AMLL 逐字库 > 网易云 > LRCLIB`）、未舍入毫秒时长差从小到大（已知优先）、最后保留输入顺序排列。自动获取只处理用户已配置播放列表的成员变化，有绑定的歌曲跳过；检索仍先查网易云（含时长严格匹配与日语罗马音转假名回退），未命中高置信同步词时再回退查 LRCLIB 合并打分。当网易云高置信候选确认曲目 ID 后，先调用纯本地零网络开销的 `AMLLTTMLClient.findCachedMatch(neteaseSongId:)` 检查本机已缓存的 AMLL 索引：若精确命中同网易云 ID，优先尝试拉取 `.ttml` 并经同一 `ImportWorkflowService` 解析、质量检查与未绑定原子事务落位（来源注记 `amll-ttml-db`、`matchKind = .autoHigh`，审计日志明确记录「由已确认网易云 ID 匹配并优先升级 AMLL 逐字库」）；若无本地缓存命中，或拉取、超时、解析校验发生取消外任何异常，立即静默无缝回退该网易云候选的 YRC / LRC（绝不阻塞、绝不产生 404 轰炸、绝不降低原有自动获取成功率，且仍严禁无时长候选项单独自动落位）。仅带同步时间轴且非疑似日语罗马音的高置信候选允许自动落位，自动获取在检索打分与取词载荷两阶段均拦截无时间轴纯文本和疑似日语罗马音歌词；当首选高置信候选取词遇无时间轴、疑似罗马音或无可用歌词/解析失败时，按每轮上限顺次尝试其余高置信候选并尽力回退查询一次 LRCLIB 合并重排再试，全部未落位时（排除全为瞬时网络/HTTP 失败待重试的情形）转入待确认列表并记录审计原因，同时过滤疑似罗马音与明确不可用候选作为推荐并在卡片上说明原因。移出全部已选播放列表时，只有自动落位、获取后未编辑且没有人工翻译的文档可被自动清理。手动导入、用户确认和人工编辑内容均受保护。

当前歌词面板同时订阅数据层提供的数据库文件变更流。数据库与 WAL 的文件事件合并为有限通知，并监视目录以重新绑定被重建的文件；同连接、其他连接及同机其他实例的提交都能触发当前曲目关联重读，不依赖切歌或整轮自动获取完成。订阅随换库、退出和模型释放取消；刷新任务核对当前面板、曲目键和 epoch，旧库通知不进入新面板。普通播放位置采样仍只更新同步协调器，不读取数据库，也没有定时轮询。无本地歌词时提供只重读本地关联的手动入口，不联网获取或按歌名匹配。

设置中的「缓存资源管理」复用当前歌词库模型，按文档统计已关联与未关联资源，支持搜索、选择删除、清理未关联和删除全部。删除预览捕获文档 revision 和完整关联歌曲集合，确认后单事务重验全部目标，任何目标变化整批拒绝；原学习歌曲页的单项删除使用同一流程。每次删除确认有独立标识，多窗口交错不能将 A 的确认应用到 B。提交前暂停并等待在途自动获取，清除目标歌曲的获取待办；删除完成或失败后恢复此前的运行状态，避免旧结果写回或排队刷新再次抓取；换库使旧预览与迟到概览失效，删除期间禁止重复提交和切换保存位置。管理范围是当前库中的歌词、译文和歌曲关联，不清理导出备份、导入源文件、Music 音频或仅驻内存的封面。

## 语言学习、词典与复读

本机离线词典与 AI 学习链路分层协同：划词默认由 `ShinAppServices` 的 `LocalDictionaryService` 调用系统 `CoreServices`（`DCSCopyTextDefinition`）与 `NaturalLanguage`（`NLLanguageRecognizer` / `NLTagger`）在本地完成语种识别、词元还原、词性标注与系统词典释义查询，零网络等待；仅当用户主动点击 AI 解析、批量生成注音/译文或提炼重点词汇时，才通过 `ShinAIProvider` 向用户配置的 OpenAI 兼容端点发起请求。

划词释义使用依附歌词宿主窗口的可缩放原生窗口。拖动结束后将内容区宽高成对写入本机显示偏好，设置页使用同一偏好编辑或恢复默认尺寸。窗口按当前屏幕的可见区域调整，临时限幅不覆盖偏好。

`ShinAIProvider` 将网络出站严格限定在 `OpenAICompatibleClient.swift`（采用 ephemeral `URLSession`，测试经 `URLProtocol` 拦截），并由 `validatedEndpointURL` 校验仅接受 `https` 协议或本地回环地址（`localhost` / `127.0.0.1` / `::1`）的 `http` 协议，禁止内嵌凭据。API Key 由 `SystemKeychainCredentialStore` 保存在 macOS 钥匙串（Service 常量 `com.shinapple.ai-credentials`），不写入 `UserDefaults`、`lyrics.sqlite`、JSON 备份或日志；非敏感预设、Base URL、模型名与注音偏好独立保存在 `UserDefaults`（`AIServiceSettingsStore`）。发送给 AI 服务的内容限于当前任务所需的歌词、学习上下文和用户问题，搜词任务仅使用曲目名称和作者。请求不读取或发送音乐库清单或 Cookie。Mock 模式使用 `InMemoryAICredentialStore` 与内置虚构学习客户端，不触碰真实钥匙串或网络。

当歌词库未命中且当前 AI 配置为 DeepSeek 预设、官方主机 `api.deepseek.com` 或自定义本地回环端点时，用户可在在线获取弹窗主动切换至「DeepSeek 网页搜索」模式。该能力仍严格经 `OpenAICompatibleClient.swift` 调用 `/v1/tools/search` 与 `/v1/tools/fetch` 并分两步执行：第一步仅以用户输入的歌名和歌手检索候选网页（校验 `http`/`https` 地址并拒绝内嵌凭据），展示页面标题、域名与摘要供用户人工选源；第二步抓取选定页面 Markdown 正文（空内容或短于 20 字符直接拦截，超过 24,000 字符截断并告警）后交由模型仅提取歌词正文与可选双语拆分，严禁补全缺失段落或捏造时间戳，若源网页无时间标签而模型擅自生成 `[mm:ss]` 时间戳则由 `AIWebLyricsCodec` 自动剥离并告警。结果附 `deepseek-web`（展示名「DeepSeek 网页搜索」）来源注记进入导入预览，经用户确认后落库；Mock 模式纯离线返回虚构网页候选与纯文本歌词。

导入预览、歌词编辑器与歌词面板菜单均可主动生成注音与译文。导入预览页顶部以状态胶囊直观展示行数、时间轴、译文与注音就绪状态，并通过快速补全入口直达「AI 生成译文」「AI 生成注音」；当歌词包含未打轴行时，底栏提供「保存并开始打轴」主按钮，保存后由导入弹窗收起回调（`handleImportSheetDismissed`）无缝打开歌词编辑器并直接进入「空格打轴」模式。批量任务默认补齐缺失项，已有内容会直接展示，逐行选中后可请求重新生成。批量注音、译文与全曲重点词汇提炼通过本地 `LyricMetadataLineClassifier` 自动跳过演职员制作信息（中/日/英/韩复合键、首尾区块与续行、首行标题署名）及段落/纯音乐标记（保护伴唱圆括号与正文对话），同时支持模型对非歌词行返回 `null` / 空串显式跳过，并对经 NFKC 与繁简归一化后与原文相同的译文自动去重；预览中温和标注跳过行，仍允许手动勾选「重新生成」覆盖。`AIStudyWorkflowService` 与 `LyricsStudyService` 按稳定 `lineId` 对齐结果，确认写入时核对文档 `expectedRevision`。修改原文后，对应译文、逐行注音与整句笔记标记为待复核。

`lyrics.sqlite` v5 添加 `aiStudyCache`，按文档 ID 与任务输入摘要保存校验通过的生成结果。摘要覆盖实际发送的行 ID、文本与上下文、任务参数、服务端点、模型和提示词版本（批处理缓存使用 `promptVersion = "2"` 并记录显式跳过状态，避免反复请求）。缓存按 7 天有效期和每库 20 MiB 结果载荷上限淘汰，随文档删除清理。学习资料备份和搬运学习资料到空目录均排除缓存。v6 新增缓存代次，清空缓存的事务同时更新代次。清空前已发出的请求返回后，其结果仅供当前预览使用。

导入草稿和未保存的歌词编辑稿使用当前会话的内存缓存。导入确认后可将匹配结果写入已入库歌词的缓存。关闭歌词编辑器、放弃修改或开始新编辑会话时重置编辑稿缓存。

整句卡片优先展示已保存的本句笔记，其次匹配解析缓存。发送追问时传入当前句、所需上下文、AI 解析与最近三轮问答。问答随卡片关闭清理，用户可主动加入笔记草稿，并在通过文档 revision 和行 ID 校验后确认写入。

`lyrics.sqlite` v4 引入 `vocabularyEntry` 与 `vocabularyOccurrence` 两张表，跨歌曲按 `(language, lemma)` 归并同一词条并记录每次出现的 `lyricDocumentId`、`lineId`、UTF-16 词段偏移（`utf16Location` / `utf16Length`）与原句/译文/时间戳快照；`lyricDocumentId` 外键使用 `ON DELETE SET NULL`，删除歌词文档后仍保留历史生词快照。主歌词区通过 `NSLayoutManager` 临时绘制属性渲染已收录生词下划线、行末笔记书签和盲听挖空（Cloze）遮罩，不改动 `NSTextStorage` 字符内容或破坏排版行高；开启 Cloze 模式时隐藏已收录词条，鼠标悬停所在行或播放高亮到当前行时自动揭晓。侧边栏「单词本与笔记」支持检索筛选、释义笔记编辑、原声例句跳转「音乐」播放定位、闪卡自测以及 Anki TSV / CSV / Markdown 导出。

单词本与闪卡共用原声例句播放入口。同曲通过已装载的歌词时间轴定位，其他曲优先按已关联文档和绑定的偏移换算，缺少关联时用出处快照。「音乐」已停止且没有当前曲目或播放列表时，可按持久曲目 ID 直接播放目标曲，确认曲目后定位。已有播放上下文时，跨曲点播会显示目标曲名并提示将中断当前队列。用户确认后复核当前曲目和播放会话，通过公开脚本播放目标曲，再根据实际读回的曲目定位。取消时保留当前的播放状态和队列。

单句循环与 AB 选段复读共用时间轴引擎与权威播放快照：`LyricsTimelineIndex.playbackSegment` 按统一公式 `effectiveTimeMs = rawMs − sourceOffsetMs + userDelayMs` 计算生效 `[startMs, endMs)` 区间，当结束组含显式 `effectiveEndMs` 时优先取范围内最大有效终点（受 `durationMs` 上限裁剪，退化时回退至下一句起点或曲目总时长）；主歌词面板单句循环优先锚定首个非背景和声行。`LyricsABLoopEvaluator` 仅在 `.playing` 且匹配当前曲目键、`trackEpoch` 与 `documentId` 时，于越过区间终点后按冷却时间防抖发出 `seekTo`，切歌、换绑或编辑挂起时自动清除循环状态。

歌词编辑器提供显式「空格打轴」模式，无时间轴歌词面板顶部亦展示快捷行动条，可一键进入「空格打轴」或直达 AI 补齐译文/注音。打轴模式通过 `LyricsTapSyncPlaybackBridge` 复用宿主权威播放快照与有上限单调时钟插值（未知播放位置返回 `nil`，绝不伪造 0），并由 `LyricsTapSyncCalculator` 直接复用 `LyricsTimelineIndex` 的统一偏移换算逻辑反算行存储时间（`max(0, playbackPositionMs − reactionCompensationMs + sourceOffsetMs − userDelayMs)`）与正向换算试听跳转目标。普通编辑模式不注册窗口级空格热键；仅显式进入打轴模式后安装 `LyricsTapSyncKeyMonitor`（AppKit 本地键盘监听），限定编辑器为关键窗口、无模态弹窗/子 sheet 且无文本输入焦点时响应空格打轴推进、提前补偿、跳过空行、上下切行、退格清除/回退、快退/快进 3 秒（`←`/`→`）与草稿撤销/重做，退出模式、窗口消失或对象释放时立即 `NSEvent.removeMonitor` 清理；顶部控制栏内置原生可拖动播放进度条（拖动预览时间、松手按当前曲目快照校验跳转并释放焦点）与「从头（0:00）」按钮。每次打轴经 `LyricsEditingService.setLineStartMs`（默认 `coalesce = false`）按稳定 `lineId` 生成独立草稿撤销点，支持串行撤销与显式保存提交；全部目标行打轴完成后展示完成条，可顺手一键触发 AI 生成译文/注音或直接保存。

## 边界

Music 脚本使用固定代码和受验证参数，不拼接用户文本为可执行代码；本地音频导入经 `ShinMusicScript` 校验安全 ASCII `.m4a` 路径并由公开 Apple Events 入库。在线歌词获取仅经 `ShinLyricsProvider` 访问集中定义的四个精确域名（`music.163.com`、`interface3.music.163.com`、`lrclib.net` 与 `raw.githubusercontent.com`），匿名、串行限速，只查询歌曲信息、歌词与译注文本，不读存登录凭据或 `MUSIC_U` 登录态：网易云匿名请求 `/eapi/song/lyric/v1` 渐进提取 `yrc` 逐字歌词与配套译注（不可用时回退行级 LRC）；LRCLIB 禁用 Cookie；`AMLLTTMLClient` 仅匿名只读 `raw.githubusercontent.com` 上的静态索引与 `.ttml` 文件（采用 ephemeral `URLSession` 禁用 Cookie/凭据/URLCache、HTTPS 443 同源重定向守护、短超时、gzip + ETag 304 轻量刷新、单索引 10 MiB / 单 TTML 2 MiB 体积上限与离线缓存降级），索引独立缓存于 `~/Library/Caches/<bundle-id>/amll-ttml-db/`，不随包分发、不将每次搜索词发送到新服务端且禁止无时长候选项单独自动落位（歌单自动获取仅在网易云高置信确认曲目 ID 后，按纯本地已缓存索引精确命中同 ID 时优先升级拉取 `.ttml`，失败静默回退网易云）；外部端点响应异常或结构变化需明确呈现。AI 学习文本请求与 DeepSeek 网页搜索（`/v1/tools/search`、`/v1/tools/fetch`）仅经 `ShinAIProvider/OpenAICompatibleClient.swift` 访问用户配置的 HTTPS 或本地回环 OpenAI 兼容端点，禁用 Cookie 且仅允许同源重定向。

Apple Music 自定义歌词同步由 `ShinAppServices` 与 `ShinMusicScript` 分层实现：`ShinAppServices` 新增无状态纯函数 `AppleMusicLyricsFormatter`，仅从权威 `document.lines` 剥离残留 LRC 时间轴、非法控制字符与内部 UI 标记，输出三档纯文本排版（「仅原文」「原文 + 译文」「原文 + 注音 + 译文」）；`AppleMusicLyricsSyncService` 经 `MusicLibraryBrowsing` 协议编排单文档（支持指定曲目、目标曲目子集与 `expectedRevision` 校验）及全库批量同步（按 persistent ID 去重、逐曲上报进度与全程支持 `Task` 取消），自动同步开关（默认关闭）与排版格式仅保存于本机 `UserDefaults`，不写入数据库或备份。底层写入由 `ShinMusicScript` 新增的 `MusicLyricsWriteScript` 在进程内 OSA 串行门中调用完全静态的 AppleScript subroutine（`write_track_lyrics`），通过 `NSAppleEventDescriptor` 传入 persistent ID、歌词文本与覆盖标志，严禁拼接任何用户文本；执行前校验 persistent ID、非纯空白、无 NUL 字符与 UTF-8 字节上限（256 KiB），写入前读取现有 `track.lyrics` 与公开 `cloud status` 实行双重防误覆盖保护（仅 `uploaded` / `not_uploaded` / `ineligible` 纯本地或自传曲目在无实质自定义歌词时免确认直写，空白/换行旧歌词仅对该类安全曲目自动重试覆盖；`subscription` / `matched` / `purchased` / `unknown` 曲目因公开脚本无法检测是否存在 Apple 官方同步歌词，在未显式确认覆盖时提前返回 `potential_apple_lyrics`，零播放打断且不触发静默覆盖，手动同步弹出二次确认、自动同步与默认批量同步安全跳过），写入后强制回读校验一致性，异常仅回传数字错误码并映射为固定脱敏文案，绝不抓取或存储 Apple 官方歌词。针对 macOS「音乐」在写入当前曲目歌词时可能同步或异步清空 `current track` 的行为，`write_track_lyrics` 写前采集播放上下文（仅对当前播放中的目标曲目暂缓并写后尝试续播），`MusicScriptPlaybackController` 在写中与写后短窗口内抑制瞬态闪烁，并在同步或延迟掉播时按原歌单首曲直启、歌单上下文重建与单曲回退三层无缝恢复曲目、进度、随机状态与暂停态，同时任何用户主动播放操作立即抢占并取消恢复。

链接音频导入的子进程调用仅限 `ShinAppServices` 中的 `AudioLinkImportService.swift`，通过 `Foundation.Process` 参数数组（禁止 shell 拼接）调用本机安装的 `yt-dlp` 与 `ffmpeg` 完成音频下载、可选人工 CC 字幕提取与元数据封装；字幕提取使用 `--skip-download --write-subs --sub-format vtt/srt/best --sub-langs all,-live_chat`（不抓自动机翻字幕），任何缺失或解析失败仅提示且绝不阻断音频入库，提取到的 `.vtt` / `.srt` 由纯本地 `SubtitleToLRCConverter` 结合首尾裁剪区间滤除越界句并将起点平移对齐后转为标准 LRC，经导入预览（带 `video-subtitle` 来源注记）确认写入。若用户提供浏览器或 `cookies.txt` 来源，仅透传对应 CLI 参数或文件路径，应用不读取、日志输出或持久化 Cookie 内容。音频文件先落位到 `~/Library/Application Support/ShinApple/ImportedAudio/`，入库后若确认「音乐」App 已复制到媒体目录则清理暂存，否则保留源文件以防断链。

应用版本检查与自动更新的网络出站仅限 `ShinAppServices` 中的 `AppUpdateNetworkClient.swift`（采用 ephemeral `URLSession` 禁用 Cookie、严格 HTTPS 与集中 host 白名单并拦截重定向域名）；子进程仅限 `AppUpdateInstaller.swift`（限受控系统工具与脱离主进程的静态参数化 `/bin/zsh` 替换脚本），经 SHA-256 流式校验、`.app` 包结构/`CFBundleIdentifier`/版本/`codesign` 校验后，等待主进程退出完成同目录原子替换，并在启动后按收据清理旧版安装包；Mock 模式与 `.build/`/`DerivedData/` 开发构建目录受隔离保护。

学习资料与获取结果存于本机，无遥测或上传；本地 TTML XML 解析禁用 DTD 与外部实体（`DOCTYPE`/`ENTITY`），解析阶段不发起任何网络请求或外部工具调用。数据操作使用事务、revision 与增量迁移，备份 v4 解析（`BackupParser`）在后台任务异步执行，启动前快照采用紧凑 JSON，细节见 [数据迁移](migration.md)。测试通过 Mock 和注入会话隔离 Music、网络、外部工具与真实用户数据。
