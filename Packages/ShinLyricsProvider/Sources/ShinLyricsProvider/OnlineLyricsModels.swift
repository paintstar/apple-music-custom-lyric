import Foundation

// 多源在线歌词统一数据模型。
// 用于承接网易云（Netease）与 LRCLIB 等不同在线歌词源的候选、歌词载荷与错误类型，
// 保持纯值语义，不依赖 UI、播放系统或本地存储。

/// 在线歌词提供方来源。
public enum LyricsProviderSource: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case netease
    case lrclib

    public var id: String { rawValue }

    /// 面向 UI 展示的来源名称。
    public var displayName: String {
        switch self {
        case .netease: return "网易云"
        case .lrclib: return "LRCLIB"
        }
    }

    /// 按来源命名空间生成曲目外部引用。
    public func externalRef(songId: Int64) -> String {
        switch self {
        case .netease: return "netease:song:\(songId)"
        case .lrclib: return "lrclib:track:\(songId)"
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
        prefetchedPlainLyrics: String? = nil
    ) {
        let resolvedRef = externalRef ?? source.externalRef(songId: songId)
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
    public let source: LyricsProviderSource
    public let externalRef: String
    /// 原文歌词文本（LRC 或纯文本）。
    public let originalLRC: String
    /// 可选译文 LRC 文本；无翻译时为 nil。
    public let translatedLRC: String?
    /// 是否包含时间轴（true = 同步 LRC，false = 仅纯文本）。
    public let isSynced: Bool
    /// 原文歌词是否疑似整段为日语罗马音转写（构造时一次性计算并缓存）。
    public let isSuspectedRomajiLyrics: Bool

    public init(
        source: LyricsProviderSource,
        externalRef: String,
        originalLRC: String,
        translatedLRC: String? = nil,
        isSynced: Bool = true
    ) {
        self.source = source
        self.externalRef = externalRef
        self.originalLRC = originalLRC
        self.translatedLRC = translatedLRC
        self.isSynced = isSynced
        self.isSuspectedRomajiLyrics = LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(originalLRC)
    }

    /// 检测歌词文本中是否包含至少一条合法的行首 LRC 时间标签（秒数须在 `00...59`）。
    public static func containsTimedLine(in text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let pattern = #"(?m)^[ \t]*\[[0-9]{1,3}:[0-5][0-9](?:[.:][0-9]{1,3})?\]"#
        return normalized.range(of: pattern, options: .regularExpression) != nil
    }

    /// 从既有网易云歌词结果构造统一多源载荷；按实际内容检测是否含合法 LRC 时间轴。
    public init(netease: NeteaseLyrics) {
        self.init(
            source: .netease,
            externalRef: LyricsProviderSource.netease.externalRef(songId: netease.songId),
            originalLRC: netease.originalLRC,
            translatedLRC: netease.translatedLRC,
            isSynced: Self.containsTimedLine(in: netease.originalLRC)
        )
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
