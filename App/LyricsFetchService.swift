import Foundation
import ShinAppServices
import ShinLyricsProvider

// 多源在线歌词获取服务协议、实现与结果/错误归并工具。
// - App 层不直接触碰网络原语，全部请求委托给 ShinLyricsProvider 内的客户端；
// - 真实服务统一适配 AMLL 逐字库、网易云与 LRCLIB 三个在线歌词源；
// - Mock 服务完全离线，提供原创虚构候选与歌词用于 --mock 演示。

/// 在线歌词库搜索范围（顺序即界面分段顺序）。
enum LyricsSearchScope: String, CaseIterable, Identifiable, Equatable, Sendable {
    case all
    case amllTtmlDb
    case netease
    case lrclib

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "全部来源"
        case .amllTtmlDb: return "AMLL 逐字库"
        case .netease: return "网易云"
        case .lrclib: return "LRCLIB"
        }
    }

    var sources: [LyricsProviderSource] {
        switch self {
        case .all: return [.amllTtmlDb, .netease, .lrclib]
        case .amllTtmlDb: return [.amllTtmlDb]
        case .netease: return [.netease]
        case .lrclib: return [.lrclib]
        }
    }
}

/// 交付给导入预览的统一歌词载荷（网易云、LRCLIB、AMLL 逐字库、DeepSeek 网页搜索共用）。
struct FetchedLyricsDelivery: Equatable, Sendable {
    let originalLRC: String
    let translatedLRC: String?
    let provenance: FetchProvenance
    /// 预选双语识别模式（如纯文本双语按无冲突分隔符拼接时设为 `.inlineSeparator`）；nil 表示走默认自动判定。
    let preferredBilingualMode: BilingualMode?
    /// 来源处理阶段产生的非阻塞提示（如网页截断、自动剥离时间戳、译文未对齐等），交由导入预览展示。
    let warnings: [String]
    /// 歌词文本格式（默认 `.lrc`；`.ttml` / `.yrc` 绕过 LRC 双语合成器直通解析）。
    let format: OnlineLyricsPayload.Format
    /// 可选罗马音/注音文本（如网易云 `yromalrc` / `romalrc`）。
    let romanizedLRC: String?
    /// 网易云走 `.yrc` 时的普通 LRC 兜底文本。
    let fallbackLRC: String?
    /// 网易云走 `.yrc` 时的普通 LRC 兜底译文。
    let fallbackTranslatedLRC: String?

    init(
        originalLRC: String,
        translatedLRC: String? = nil,
        provenance: FetchProvenance,
        preferredBilingualMode: BilingualMode? = nil,
        warnings: [String] = [],
        format: OnlineLyricsPayload.Format = .lrc,
        romanizedLRC: String? = nil,
        fallbackLRC: String? = nil,
        fallbackTranslatedLRC: String? = nil
    ) {
        self.originalLRC = originalLRC
        self.translatedLRC = translatedLRC
        self.provenance = provenance
        self.preferredBilingualMode = preferredBilingualMode
        self.warnings = warnings
        self.format = format
        self.romanizedLRC = romanizedLRC
        self.fallbackLRC = fallbackLRC
        self.fallbackTranslatedLRC = fallbackTranslatedLRC
    }
}

/// 单源一次搜索的返回结果（含失败原因，供多源归并判断）。
struct OnlineSourceSearchBatch: Sendable {
    let source: LyricsProviderSource
    let candidates: [OnlineLyricsCandidate]
    let error: (any Error)?
}

/// 多源歌词获取服务的最小抽象面（真实与 Mock 共用）。
protocol LyricsFetchServicing: Sendable {
    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate]

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload

    func searchAMLLSongs(
        title: String,
        artist: String?,
        album: String?,
        preferredNeteaseSongId: Int64?,
        forceRefreshIndex: Bool
    ) async throws -> AMLLSearchResponse

    func refreshAMLLIndex() async throws -> AMLLIndexStatus

    func currentAMLLIndexStatus() async -> AMLLIndexStatus?

    /// 纯本地查表：检查已缓存的 AMLL 索引中是否精确收录指定网易云曲目 ID（绝不触发网络请求）。
    func findCachedAMLLMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate?
}

extension LyricsFetchServicing {
    func searchAMLLSongs(
        title: String,
        artist: String?,
        album: String?,
        preferredNeteaseSongId: Int64?,
        forceRefreshIndex: Bool
    ) async throws -> AMLLSearchResponse {
        throw OnlineLyricsError.noResults
    }

    func refreshAMLLIndex() async throws -> AMLLIndexStatus {
        throw OnlineLyricsError.apiChanged("当前服务不支持 AMLL 逐字库索引刷新")
    }

    func currentAMLLIndexStatus() async -> AMLLIndexStatus? {
        nil
    }

    func findCachedAMLLMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate? {
        nil
    }
}

/// 真实多源服务：分别持有网易云、LRCLIB 与共享 AMLL 逐字库客户端（限速由各客户端内部维护）。
struct LiveLyricsFetchService: LyricsFetchServicing {
    private let neteaseClient = NeteaseLyricsClient()
    private let lrclibClient = LRCLibLyricsClient()
    private let amllClient: AMLLTTMLClient

    init(amllClient: AMLLTTMLClient = AMLLTTMLClient(cacheDirectory: nil)) {
        self.amllClient = amllClient
    }

    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        switch source {
        case .netease:
            do {
                let candidates = try await neteaseClient.searchSongs(query: query)
                return candidates.map(OnlineLyricsCandidate.init(netease:))
            } catch let error as NeteaseLyricsError {
                throw OnlineLyricsError(netease: error)
            }
        case .lrclib:
            return try await searchLRCLib(query: query, title: title, artist: artist)
        case .amllTtmlDb:
            let response = try await amllClient.searchCandidates(
                title: title.isEmpty ? query : title,
                artist: artist
            )
            return response.candidates
        }
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        switch candidate.source {
        case .netease:
            do {
                let lyrics = try await neteaseClient.fetchLyrics(songId: candidate.songId)
                return OnlineLyricsPayload(netease: lyrics)
            } catch let error as NeteaseLyricsError {
                throw OnlineLyricsError(netease: error)
            }
        case .lrclib:
            return try await lrclibClient.fetchLyrics(for: candidate)
        case .amllTtmlDb:
            return try await amllClient.fetchTTML(for: candidate)
        }
    }

    func searchAMLLSongs(
        title: String,
        artist: String?,
        album: String?,
        preferredNeteaseSongId: Int64?,
        forceRefreshIndex: Bool
    ) async throws -> AMLLSearchResponse {
        try await amllClient.searchCandidates(
            title: title,
            artist: artist,
            album: album,
            preferredNeteaseSongId: preferredNeteaseSongId,
            forceRefreshIndex: forceRefreshIndex
        )
    }

    func refreshAMLLIndex() async throws -> AMLLIndexStatus {
        try await amllClient.refreshIndex()
    }

    func currentAMLLIndexStatus() async -> AMLLIndexStatus? {
        await amllClient.currentIndexStatus()
    }

    func findCachedAMLLMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate? {
        await amllClient.findCachedMatch(neteaseSongId: neteaseSongId)
    }

    /// LRCLIB 搜索：歌名与歌手均非空时先走结构化查询；仅在无结果且自由词非空时回退一次 `q` 查询。
    private func searchLRCLib(
        query: String,
        title: String,
        artist: String?
    ) async throws -> [OnlineLyricsCandidate] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedTitle.isEmpty && !trimmedArtist.isEmpty {
            do {
                return try await lrclibClient.searchSongs(
                    query: trimmedQuery,
                    trackName: trimmedTitle,
                    artistName: trimmedArtist
                )
            } catch OnlineLyricsError.noResults {
                guard !Task.isCancelled, !trimmedQuery.isEmpty else {
                    throw OnlineLyricsError.noResults
                }
                return try await lrclibClient.searchSongs(
                    query: trimmedQuery,
                    trackName: nil,
                    artistName: nil
                )
            }
        }

        let effectiveQuery = trimmedQuery.isEmpty ? trimmedTitle : trimmedQuery
        return try await lrclibClient.searchSongs(
            query: effectiveQuery,
            trackName: trimmedTitle.isEmpty ? nil : trimmedTitle,
            artistName: nil
        )
    }
}

/// 多源并发查询与错误/轻提示归并工具（纯值逻辑，便于状态机与自动获取复用）。
enum LyricsMultiSourceHelper {
    /// 并发查询指定来源集合（双源走 async let，单源直接查询）。
    static func fetchBatches(
        service: any LyricsFetchServicing,
        sources: [LyricsProviderSource],
        query: String,
        title: String,
        artist: String?
    ) async -> [OnlineSourceSearchBatch] {
        if sources.count == 2, sources[0] == .netease, sources[1] == .lrclib {
            async let neteaseBatch = fetchSingle(
                service: service, query: query, title: title, artist: artist, source: .netease
            )
            async let lrclibBatch = fetchSingle(
                service: service, query: query, title: title, artist: artist, source: .lrclib
            )
            return await [neteaseBatch, lrclibBatch]
        }
        var results: [OnlineSourceSearchBatch] = []
        for source in sources {
            let batch = await fetchSingle(
                service: service, query: query, title: title, artist: artist, source: source
            )
            results.append(batch)
        }
        return results
    }

    private static func fetchSingle(
        service: any LyricsFetchServicing,
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async -> OnlineSourceSearchBatch {
        do {
            let candidates = try await service.searchOnlineSongs(
                query: query, title: title, artist: artist, source: source
            )
            return OnlineSourceSearchBatch(source: source, candidates: candidates, error: nil)
        } catch {
            return OnlineSourceSearchBatch(source: source, candidates: [], error: error)
        }
    }

    /// 当多源搜索中一个源有结果、另一个源无结果或异常时，生成非阻塞的轻量提示。
    static func partialFailureNote(
        batches: [OnlineSourceSearchBatch],
        merged: [OnlineLyricsCandidate]
    ) -> String? {
        guard batches.count > 1, !merged.isEmpty else { return nil }
        let hitSources = Set(merged.map(\.source))
        guard let missing = batches.first(where: { !hitSources.contains($0.source) }),
              let available = batches.first(where: { hitSources.contains($0.source) })?.source else {
            return nil
        }
        let missingName = missing.source.displayName
        let availableName = available.displayName
        if let error = missing.error, !isNoResultsError(error) {
            return "\(missingName)\(shortFailureReason(for: error))，已展示\(availableName)候选"
        }
        return "\(missingName)未搜到结果，已展示\(availableName)候选"
    }

    /// 全部来源均未命中候选时的中文错误摘要。
    static func terminalErrorMessage(from batches: [OnlineSourceSearchBatch]) -> String {
        let nonEmptyErrors = batches.compactMap { batch -> (LyricsProviderSource, any Error)? in
            guard let error = batch.error, !isNoResultsError(error) else { return nil }
            return (batch.source, error)
        }
        if let first = nonEmptyErrors.first {
            if batches.count > 1 && nonEmptyErrors.count == 1 {
                let otherName = batches.first(where: { $0.source != first.0 })?.source.displayName ?? "其他来源"
                return "\(first.0.displayName)\(shortFailureReason(for: first.1))，且\(otherName)未搜到匹配歌曲。"
            }
            return describeError(first.1, action: "搜索失败")
        }
        return OnlineLyricsError.noResults.userMessage
    }

    static func shortFailureReason(for error: any Error) -> String {
        if let onlineError = error as? OnlineLyricsError {
            switch onlineError {
            case .network: return "网络连接失败"
            case .httpStatus(let code): return "请求受限或异常（HTTP \(code)）"
            case .restricted: return "访问受限"
            case .apiChanged: return "接口响应异常"
            case .noLyrics, .noResults: return "未搜到结果"
            case .emptyQuery: return "关键词为空"
            }
        }
        if let neteaseError = error as? NeteaseLyricsError {
            return shortFailureReason(for: OnlineLyricsError(netease: neteaseError))
        }
        return "暂不可用"
    }

    static func isNoResultsError(_ error: any Error) -> Bool {
        if let onlineError = error as? OnlineLyricsError, onlineError == .noResults {
            return true
        }
        if let neteaseError = error as? NeteaseLyricsError, neteaseError == .noResults {
            return true
        }
        return false
    }

    static func describeError(_ error: any Error, action: String) -> String {
        if let onlineError = error as? OnlineLyricsError {
            return onlineError.userMessage
        }
        if let neteaseError = error as? NeteaseLyricsError {
            return neteaseError.userMessage
        }
        return "\(action)：\(error.localizedDescription)"
    }
}
