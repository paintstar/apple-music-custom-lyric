import Foundation

/// DeepSeek 网页搜索返回的候选页面摘要，供用户在界面中确认可信来源。
public struct AIWebLyricsSearchResult: Codable, Equatable, Sendable, Identifiable {
    public var id: String { url }
    public var title: String
    public var url: String
    public var host: String
    public var snippet: String
    public var summary: String
    public var rerankScore: Double

    public init(
        title: String,
        url: String,
        host: String,
        snippet: String = "",
        summary: String = "",
        rerankScore: Double = 0
    ) {
        self.title = title
        self.url = url
        self.host = host
        self.snippet = snippet
        self.summary = summary
        self.rerankScore = rerankScore
    }
}

/// DeepSeek Fetch API 抓取到的单个网页 Markdown 正文。
public struct AIWebFetchedPage: Equatable, Sendable {
    public var title: String
    public var url: String
    public var content: String

    public init(
        title: String,
        url: String,
        content: String
    ) {
        self.title = title
        self.url = url
        self.content = content
    }
}

/// 经模型从真实网页正文中清洗整理出的纯文本歌词（严禁捏造时间戳或脑补段落）。
public struct AICleanedWebLyrics: Codable, Equatable, Sendable {
    public var originalText: String
    public var translatedText: String?
    public var sourceTitle: String
    public var sourceURL: String
    public var warnings: [String]

    public init(
        originalText: String,
        translatedText: String? = nil,
        sourceTitle: String,
        sourceURL: String,
        warnings: [String] = []
    ) {
        self.originalText = originalText
        self.translatedText = translatedText
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.warnings = warnings
    }
}

/// 基于 DeepSeek 官方 Search / Fetch API 的两步联网纯文本歌词兜底协议。
/// 与 `AIStudyProviding` 分离定义，避免破坏已有的学习服务 Mock 实现。
public protocol AIWebLyricsProviding: Sendable {
    /// 第一步：联网检索歌词网页候选列表，供用户亲自挑选可信页面。
    func searchWebLyricsPages(
        title: String,
        artist: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AIWebLyricsSearchResult]

    /// 第二步：抓取用户选定的网页正文，并仅对抓取内容做防幻觉清洗与可选双语拆分。
    func fetchAndCleanWebLyrics(
        from result: AIWebLyricsSearchResult,
        songTitle: String,
        artist: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> AICleanedWebLyrics
}

public extension AIWebLyricsProviding {
    func searchWebLyricsPages(
        title: String,
        artist: String? = nil,
        configuration: AIConfiguration
    ) async throws -> [AIWebLyricsSearchResult] {
        try await searchWebLyricsPages(
            title: title,
            artist: artist,
            configuration: configuration,
            apiKey: nil
        )
    }

    func fetchAndCleanWebLyrics(
        from result: AIWebLyricsSearchResult,
        songTitle: String,
        artist: String? = nil,
        configuration: AIConfiguration
    ) async throws -> AICleanedWebLyrics {
        try await fetchAndCleanWebLyrics(
            from: result,
            songTitle: songTitle,
            artist: artist,
            configuration: configuration,
            apiKey: nil
        )
    }
}
