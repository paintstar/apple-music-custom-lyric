import Foundation

// 多源在线歌词统一数据模型。
// 用于承接网易云（Netease）、LRCLIB 与 AMLL 逐字库等不同在线歌词源的候选、歌词载荷与错误类型，
// 保持纯值语义，不依赖 UI、播放系统或本地存储。

/// 在线歌词提供方来源。
public enum LyricsProviderSource: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case netease
    case lrclib
    case amllTtmlDb = "amll-ttml-db"

    public var id: String { rawValue }

    /// 面向 UI 展示的来源名称。
    public var displayName: String {
        switch self {
        case .netease: return "网易云"
        case .lrclib: return "LRCLIB"
        case .amllTtmlDb: return "AMLL 逐字库"
        }
    }

    /// 按来源命名空间生成曲目外部引用。
    public func externalRef(songId: Int64) -> String {
        switch self {
        case .netease: return "netease:song:\(songId)"
        case .lrclib: return "lrclib:track:\(songId)"
        case .amllTtmlDb: return "amll-ttml-db:ncm:\(songId)"
        }
    }

    /// 按来源命名空间与字符串条目键生成外部引用（如 AMLL 的 `rawLyricFile`）。
    public func externalRef(itemKey: String) -> String {
        switch self {
        case .netease: return "netease:song:\(itemKey)"
        case .lrclib: return "lrclib:track:\(itemKey)"
        case .amllTtmlDb: return "amll-ttml-db:raw:\(itemKey)"
        }
    }
}

/// 统一的多源在线歌词候选曲目。
public struct OnlineLyricsCandidate: Identifiable, Equatable, Sendable {
    public let source: LyricsProviderSource
    /// 带来源命名空间的外部引用（网易云：`netease:song:<id>`，LRCLIB：`lrclib:track:<id>`）。
    public let externalRef: String
    /// 稳定候选标识（与 `externalRef` 一致）。
    public let id: String
    public let songId: Int64
    public let title: String
    /// 按来源返回顺序的歌手名列表。
    public let artists: [String]
    public let album: String?
    /// 整数毫秒；来源未知时为 nil。
    public let durationMs: Int64?
    /// 候选曲目的别名与译名列表。
    public let aliases: [String]
    /// 是否包含带时间轴的同步歌词；搜索阶段未知时为 nil（如网易云）。
    public let hasSyncedLyrics: Bool?
    /// 搜索响应已附带的同步 LRC 原文（如 LRCLIB），非空时保留以避免重复请求。
    public let prefetchedSyncedLyrics: String?
    /// 搜索响应已附带的纯文本歌词原文（无时间轴）。
    public let prefetchedPlainLyrics: String?
    /// 基于搜索响应附带歌词检测到的疑似日语罗马音歌词标记；无预取歌词时为 false。
    public let isSuspectedRomajiLyrics: Bool
    /// 候选卡片单行歌词摘要预览；无预取歌词或清洗后为空时为 nil。
    public let lyricsPreview: String?
    /// 候选卡片悬停多行歌词预览；无预取歌词或清洗后为空时为 nil。
    public let lyricsPreviewTooltip: String?
    /// 来源侧字符串条目键（如 AMLL 的 `rawLyricFile` 文件名）；无则 nil。
    public let providerItemKey: String?
    /// 该候选在索引中关联的网易云曲目 ID 列表（便于 UI 标注精确 NCM ID 命中）；默认空数组。
    public let matchedNeteaseSongIds: [Int64]
    /// 是否包含逐字时间轴歌词（AMLL 候选为 true，搜索阶段未知为 nil）。
    public let hasWordSyncedLyrics: Bool?

    /// UI 展示用歌手行（空列表返回空串，不冒充「未知」）。
    public var artistLine: String { artists.joined(separator: " / ") }

    /// UI 展示用别名行；无别名时为 nil。
    public var aliasLine: String? {
        aliases.isEmpty ? nil : aliases.joined(separator: " / ")
    }

    public init(
        source: LyricsProviderSource,
        externalRef: String? = nil,
        songId: Int64,
        title: String,
        artists: [String],
        album: String? = nil,
        durationMs: Int64? = nil,
        aliases: [String] = [],
        hasSyncedLyrics: Bool? = nil,
        prefetchedSyncedLyrics: String? = nil,
        prefetchedPlainLyrics: String? = nil,
        providerItemKey: String? = nil,
        matchedNeteaseSongIds: [Int64] = [],
        hasWordSyncedLyrics: Bool? = nil
    ) {
        let resolvedRef: String
        if let externalRef {
            resolvedRef = externalRef
        } else if source == .amllTtmlDb, let providerItemKey, !providerItemKey.isEmpty {
            resolvedRef = source.externalRef(itemKey: providerItemKey)
        } else {
            resolvedRef = source.externalRef(songId: songId)
        }
        self.source = source
        self.externalRef = resolvedRef
        self.id = resolvedRef
        self.songId = songId
        self.title = title
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
        self.aliases = aliases
        self.hasSyncedLyrics = hasSyncedLyrics
        self.prefetchedSyncedLyrics = prefetchedSyncedLyrics
        self.prefetchedPlainLyrics = prefetchedPlainLyrics
        self.providerItemKey = providerItemKey
        self.matchedNeteaseSongIds = matchedNeteaseSongIds
        self.hasWordSyncedLyrics = hasWordSyncedLyrics

        let inspection = LyricsTextQualityInspector.inspect(
            syncedLyrics: prefetchedSyncedLyrics,
            plainLyrics: prefetchedPlainLyrics
        )
        self.isSuspectedRomajiLyrics = inspection.isSuspectedRomajiLyrics
        self.lyricsPreview = inspection.preview
        self.lyricsPreviewTooltip = inspection.tooltipPreview
    }

    /// 从既有网易云候选构造统一多源候选（搜索阶段是否含时间轴未知，保持为 nil）。
    public init(netease: NeteaseSongCandidate) {
        self.init(
            source: .netease,
            externalRef: netease.externalRef,
            songId: netease.songId,
            title: netease.title,
            artists: netease.artists,
            album: netease.album,
            durationMs: netease.durationMs,
            aliases: netease.aliases,
            hasSyncedLyrics: nil,
            prefetchedSyncedLyrics: nil,
            prefetchedPlainLyrics: nil
        )
    }
}

/// 统一的多源在线歌词载荷（纯文本，交由既有导入管线解析）。
public struct OnlineLyricsPayload: Equatable, Sendable {
    public enum Format: String, Codable, Equatable, Sendable {
        case lrc
        case ttml
        case yrc
    }

    public let source: LyricsProviderSource
    public let externalRef: String
    /// 原文歌词文本（LRC / TTML / YRC 或纯文本）。
    public let originalLRC: String
    /// 可选译文文本（LRC 对应 `tlyric`，YRC 对应 `ytlrc`）；无翻译或由 TTML 内置时为 nil。
    public let translatedLRC: String?
    /// 是否包含时间轴（true = 同步歌词，false = 仅纯文本）。
    public let isSynced: Bool
    /// 歌词载荷格式（默认 `.lrc`，向后兼容）。
    public let format: Format
    /// 可选罗马音/注音文本（如网易云 `yromalrc` / `romalrc`）；无则 nil。
    public let romanizedLRC: String?
    /// 网易云走 `.yrc` 时保留的原 `lrc` 兜底文本；无则 nil。
    public let fallbackLRC: String?
    /// 网易云走 `.yrc` 时保留的原 `tlyric` 兜底译文；无则 nil。
    public let fallbackTranslatedLRC: String?
    /// 原文歌词是否疑似整段为日语罗马音转写（构造时按格式剥离标签后一次性计算并缓存）。
    public let isSuspectedRomajiLyrics: Bool

    public init(
        source: LyricsProviderSource,
        externalRef: String,
        originalLRC: String,
        translatedLRC: String? = nil,
        isSynced: Bool = true,
        format: Format = .lrc,
        romanizedLRC: String? = nil,
        fallbackLRC: String? = nil,
        fallbackTranslatedLRC: String? = nil
    ) {
        self.source = source
        self.externalRef = externalRef
        self.originalLRC = originalLRC
        self.translatedLRC = translatedLRC
        self.isSynced = isSynced
        self.format = format
        self.romanizedLRC = romanizedLRC
        self.fallbackLRC = fallbackLRC
        self.fallbackTranslatedLRC = fallbackTranslatedLRC
        self.isSuspectedRomajiLyrics = LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(
            originalLRC,
            format: format
        )
    }

    /// 检测歌词文本中是否包含至少一条合法的行首 LRC 时间标签（秒数须在 `00...59`）。
    public static func containsTimedLine(in text: String) -> Bool {
        containsTimedLine(in: text, format: .lrc)
    }

    /// 按格式检测歌词文本中是否包含至少一条合法的时间轴标记。
    public static func containsTimedLine(in text: String, format: Format) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        switch format {
        case .lrc:
            let pattern = #"(?m)^[ \t]*\[[0-9]{1,3}:[0-5][0-9](?:[.:][0-9]{1,3})?\]"#
            return normalized.range(of: pattern, options: .regularExpression) != nil
        case .yrc:
            let pattern = #"(?m)^[ \t]*\[[0-9]+,[0-9]+\]"#
            return normalized.range(of: pattern, options: .regularExpression) != nil
        case .ttml:
            let pattern = #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?p\b[^>]*\bbegin\s*=\s*["'][^"']*[^\s"'][^"']*["']"#
            return normalized.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// 从既有网易云歌词结果构造统一多源载荷：
    /// 若 `yrcLyrics` 非空且含有效 `[ms,dur]` 行，优先产出 `.yrc` 并仅携带对齐的 `yrcTranslatedLRC` / `yrcRomanizedLRC`
    /// （绝不拿不对齐的 `tlyric` 硬配 `yrc`，原 `lrc`/`tlyric` 保留于兜底字段）；否则保持 `.lrc` 逻辑。
    public init(netease: NeteaseLyrics) {
        let externalRef = LyricsProviderSource.netease.externalRef(songId: netease.songId)
        let fallbackLRC = netease.originalLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : netease.originalLRC
        if let rawYRC = netease.yrcLyrics?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawYRC.isEmpty,
           Self.containsTimedLine(in: rawYRC, format: .yrc) {
            self.init(
                source: .netease,
                externalRef: externalRef,
                originalLRC: rawYRC,
                translatedLRC: netease.yrcTranslatedLRC,
                isSynced: true,
                format: .yrc,
                romanizedLRC: netease.yrcRomanizedLRC,
                fallbackLRC: fallbackLRC,
                fallbackTranslatedLRC: fallbackLRC != nil ? netease.translatedLRC : nil
            )
        } else {
            self.init(
                source: .netease,
                externalRef: externalRef,
                originalLRC: netease.originalLRC,
                translatedLRC: netease.translatedLRC,
                isSynced: Self.containsTimedLine(in: netease.originalLRC, format: .lrc),
                format: .lrc,
                romanizedLRC: netease.romanizedLRC,
                fallbackLRC: nil,
                fallbackTranslatedLRC: nil
            )
        }
    }
}

/// 多源在线歌词获取失败的类型化原因。
public enum OnlineLyricsError: Error, Equatable, Sendable {
    /// 网络层失败（离线 / 超时 / DNS / 连接重置）。
    case network(String)
    /// HTTP 状态非 200（含服务端异常或限流）。
    case httpStatus(Int)
    /// 响应结构不符合预期或请求参数不合法。
    case apiChanged(String)
    /// 服务端明确返回无歌词或为纯音乐。
    case noLyrics
    /// 搜索关键词为空（或仅空白）。
    case emptyQuery
    /// 搜索成功但零结果。
    case noResults
    /// 需要登录或受限（如平台 VIP 曲目）。
    case restricted

    /// 从既有网易云错误映射为多源统一错误。
    public init(netease: NeteaseLyricsError) {
        switch netease {
        case .network(let detail): self = .network(detail)
        case .httpStatus(let code): self = .httpStatus(code)
        case .apiChanged(let detail): self = .apiChanged(detail)
        case .noLyrics: self = .noLyrics
        case .emptyQuery: self = .emptyQuery
        case .noResults: self = .noResults
        case .restricted: self = .restricted
        }
    }

    /// 面向用户的简体中文说明。
    public var userMessage: String {
        switch self {
        case .network:
            return "网络不可用或连接超时，请检查网络后重试（手动导入不受影响）。"
        case .httpStatus(let code):
            return "在线歌词源返回异常状态（HTTP \(code)），请稍后重试。"
        case .apiChanged(let detail):
            return "在线歌词接口响应异常，获取暂不可用：\(detail)"
        case .noLyrics:
            return "当前歌词源没有这首歌的歌词（可能是纯音乐或未收录）。手动导入仍然可用。"
        case .emptyQuery:
            return "请输入歌名（可加歌手）后再搜索。"
        case .noResults:
            return "没有搜到匹配的歌曲，可调整关键词后重试。"
        case .restricted:
            return "该歌词需要登录或受限，暂不自动获取；手动导入仍然可用。"
        }
    }
}
