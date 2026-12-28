import Foundation

// LRCLIB 在线歌词 HTTP 客户端。
//
// 网络与响应边界：
// - 仅访问公开免费歌词服务 lrclib.net 的 GET `/api/search` 与 `/api/get/<id>` 端点。
// - 匿名只读，不使用 Cookie，不读存凭据；用户文本只经 URLQueryItem 百分号编码传递。
// - actor 串行化全部请求，默认 1.0 秒最小间隔礼貌限速；URLSession 可注入供测试拦截。

/// LRCLIB 开源在线歌词客户端。
public actor LRCLibLyricsClient {

    /// 端点与固定请求头。host 与 path 集中定义，便于 scripts/audit-outbound.sh 核对。
    public static let apiHost = "lrclib.net"
    public static let searchPath = "/api/search"
    public static let getPathPrefix = "/api/get/"
    /// 按 LRCLIB 客户端规范声明应用标识（不含个人机器信息）。
    public static let userAgent = "ShinApple/1.0 (https://github.com/paintstar/apple-music-custom-lyric)"

    private static let redirectDelegate = LRCLibSameOriginRedirectDelegate()

    /// 请求之间的最小间隔（礼貌限速）。测试可注入更小值。
    private let minimumRequestInterval: TimeInterval
    /// 已预约或上次请求放行时刻；nil = 尚未发过请求。
    private var lastRequestAt: ContinuousClock.Instant?
    private let clock = ContinuousClock()
    private let session: URLSession

    public init(
        session: URLSession = LRCLibLyricsClient.makeDefaultSession(),
        minimumRequestInterval: TimeInterval = 1.0
    ) {
        self.session = session
        self.minimumRequestInterval = minimumRequestInterval
    }

    /// 默认会话：临时无持久化、完全禁用 Cookie/凭据/URLCache、挂载同源重定向代理、短超时。
    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }

    // MARK: - 搜索

    /// 搜索候选曲目。
    /// 若同时提供非空 `trackName` 与 `artistName`，优先按 `track_name` + `artist_name` 结构化查询；
    /// 否则回退使用自由关键词 `q`（或在 `query` 为空且 `trackName` 非空时按 `track_name` 查询）。
    public func searchSongs(
        query: String,
        trackName: String? = nil,
        artistName: String? = nil
    ) async throws -> [OnlineLyricsCandidate] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTrack = trackName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedArtist = artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedTrack.isEmpty && !trimmedArtist.isEmpty {
            return try await performSearch(queryItems: [
                URLQueryItem(name: "track_name", value: trimmedTrack),
                URLQueryItem(name: "artist_name", value: trimmedArtist)
            ])
        }
        if !trimmedQuery.isEmpty {
            return try await performSearch(queryItems: [
                URLQueryItem(name: "q", value: trimmedQuery)
            ])
        }
        if !trimmedTrack.isEmpty {
            return try await performSearch(queryItems: [
                URLQueryItem(name: "track_name", value: trimmedTrack)
            ])
        }
        throw OnlineLyricsError.emptyQuery
    }

    /// 按曲名与可选歌手名进行结构化搜索（`track_name` + 可选 `artist_name`）。
    public func searchSongs(
        trackName: String,
        artistName: String? = nil
    ) async throws -> [OnlineLyricsCandidate] {
        let trimmedTrack = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTrack.isEmpty else { throw OnlineLyricsError.emptyQuery }

        var items = [URLQueryItem(name: "track_name", value: trimmedTrack)]
        if let artist = artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty {
            items.append(URLQueryItem(name: "artist_name", value: artist))
        }
        return try await performSearch(queryItems: items)
    }

    private func performSearch(queryItems: [URLQueryItem]) async throws -> [OnlineLyricsCandidate] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.apiHost
        components.path = Self.searchPath
        components.queryItems = queryItems
        guard let url = components.url else {
            throw OnlineLyricsError.apiChanged("LRCLIB 搜索 URL 构造失败")
        }

        let data = try await get(url: url, mapNotFoundToNoLyrics: false)
        let records: [LRCLibRecord]
        do {
            records = try JSONDecoder().decode([LRCLibRecord].self, from: data)
        } catch {
            throw OnlineLyricsError.apiChanged("LRCLIB 搜索响应结构不符合预期")
        }

        let candidates = records.compactMap(Self.makeCandidate(from:))
        guard !candidates.isEmpty else { throw OnlineLyricsError.noResults }
        return candidates
    }

    // MARK: - 歌词获取

    /// 为指定 LRCLIB 候选获取歌词。优先复用搜索阶段已返回的歌词文本，避免重复请求。
    public func fetchLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        guard candidate.source == .lrclib else {
            throw OnlineLyricsError.apiChanged("候选来源不是 LRCLIB（当前为 \(candidate.source.displayName)）")
        }
        let rawSynced = Self.normalizedLyricsText(candidate.prefetchedSyncedLyrics)
        let rawPlain = Self.normalizedLyricsText(candidate.prefetchedPlainLyrics)
        if let rawSynced, OnlineLyricsPayload.containsTimedLine(in: rawSynced) {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: candidate.externalRef,
                originalLRC: rawSynced,
                translatedLRC: nil,
                isSynced: true
            )
        }
        if let fallbackPlain = rawPlain ?? rawSynced {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: candidate.externalRef,
                originalLRC: fallbackPlain,
                translatedLRC: nil,
                isSynced: false
            )
        }
        return try await fetchLyrics(trackId: candidate.songId)
    }

    /// 按 LRCLIB 曲目编号直接拉取歌词（`GET /api/get/<trackId>`）；HTTP 404 映射为 `.noLyrics`。
    public func fetchLyrics(trackId: Int64) async throws -> OnlineLyricsPayload {
        guard trackId > 0 else {
            throw OnlineLyricsError.apiChanged("无效的 LRCLIB 曲目编号（\(trackId)）")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.apiHost
        components.path = Self.getPathPrefix + String(trackId)
        guard let url = components.url else {
            throw OnlineLyricsError.apiChanged("LRCLIB 歌词详情 URL 构造失败")
        }

        let data = try await get(url: url, mapNotFoundToNoLyrics: true)
        let record: LRCLibRecord
        do {
            record = try JSONDecoder().decode(LRCLibRecord.self, from: data)
        } catch {
            throw OnlineLyricsError.apiChanged("LRCLIB 歌词详情响应结构不符合预期")
        }

        guard record.instrumental != true else {
            throw OnlineLyricsError.noLyrics
        }

        let ref = LyricsProviderSource.lrclib.externalRef(songId: record.id)
        let rawSynced = Self.normalizedLyricsText(record.syncedLyrics)
        let rawPlain = Self.normalizedLyricsText(record.plainLyrics)
        if let rawSynced, OnlineLyricsPayload.containsTimedLine(in: rawSynced) {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: ref,
                originalLRC: rawSynced,
                translatedLRC: nil,
                isSynced: true
            )
        }
        if let fallbackPlain = rawPlain ?? rawSynced {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: ref,
                originalLRC: fallbackPlain,
                translatedLRC: nil,
                isSynced: false
            )
        }
        throw OnlineLyricsError.noLyrics
    }

    // MARK: - 请求执行与限速

    private func get(url: URL, mapNotFoundToNoLyrics: Bool) async throws -> Data {
        try await paceRequests()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: Self.redirectDelegate)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw OnlineLyricsError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OnlineLyricsError.apiChanged("非 HTTP 响应")
        }
        if mapNotFoundToNoLyrics && http.statusCode == 404 {
            throw OnlineLyricsError.noLyrics
        }
        guard http.statusCode == 200 else {
            throw OnlineLyricsError.httpStatus(http.statusCode)
        }
        return data
    }

    /// 串行限速：在挂起前预先占用发车时刻，防止 actor 重入导致并发放行，并正确传播取消。
    private func paceRequests() async throws {
        try Task.checkCancellation()
        let now = clock.now
        guard minimumRequestInterval > 0 else {
            lastRequestAt = now
            return
        }
        let minimum = Duration.seconds(minimumRequestInterval)
        let scheduledAt: ContinuousClock.Instant
        if let last = lastRequestAt {
            let earliest = last.advanced(by: minimum)
            scheduledAt = earliest > now ? earliest : now
        } else {
            scheduledAt = now
        }
        lastRequestAt = scheduledAt
        if scheduledAt > now {
            try await Task.sleep(for: scheduledAt - now)
        }
    }

    // MARK: - 响应模型与规范化

    private struct LRCLibRecord: Decodable {
        let id: Int64
        let trackName: String
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
        let plainLyrics: String?
    }

    private static func makeCandidate(from record: LRCLibRecord) -> OnlineLyricsCandidate? {
        // 明确标记为纯音乐的条目直接过滤，避免异常占位文本进入候选。
        guard record.instrumental != true else { return nil }

        let rawSynced = normalizedLyricsText(record.syncedLyrics)
        let rawPlain = normalizedLyricsText(record.plainLyrics)
        let validatedSynced: String?
        let resolvedPlain: String?
        if let rawSynced, OnlineLyricsPayload.containsTimedLine(in: rawSynced) {
            validatedSynced = rawSynced
            resolvedPlain = rawPlain
        } else {
            validatedSynced = nil
            resolvedPlain = rawPlain ?? rawSynced
        }
        guard validatedSynced != nil || resolvedPlain != nil else { return nil }

        let title = record.trackName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let album = record.albumName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let durationMs: Int64?
        // 合法曲目时长上限定为 24 小时（86,400 秒）。
        if let duration = record.duration, duration.isFinite, duration >= 0, duration <= 86_400 {
            durationMs = Int64((duration * 1000).rounded())
        } else {
            durationMs = nil
        }

        return OnlineLyricsCandidate(
            source: .lrclib,
            externalRef: LyricsProviderSource.lrclib.externalRef(songId: record.id),
            songId: record.id,
            title: title,
            artists: normalizeArtists(record.artistName),
            album: (album?.isEmpty == true) ? nil : album,
            durationMs: durationMs,
            aliases: [],
            hasSyncedLyrics: validatedSynced != nil,
            prefetchedSyncedLyrics: validatedSynced,
            prefetchedPlainLyrics: resolvedPlain
        )
    }

    private static func normalizedLyricsText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 将 LRCLIB 单字符串 `artistName` 规范化为歌手列表：按常见多歌手分隔符拆分去重，
    /// 若拆分结果为空则至少保留去空白后的原字符串。
    private static func normalizeArtists(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let separators = CharacterSet(charactersIn: ",;/、")
        var seen = Set<String>()
        var result: [String] = []
        for piece in trimmed.components(separatedBy: separators) {
            let segment = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segment.isEmpty, seen.insert(segment).inserted else { continue }
            result.append(segment)
        }
        return result.isEmpty ? [trimmed] : result
    }
}

/// 同源重定向守护代理：仅放行 `https://lrclib.net`（默认 443 端口）重定向并强制禁用 Cookie，阻止跳往第三方域名。
final class LRCLibSameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static func allowedRedirectRequest(from request: URLRequest) -> URLRequest? {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == LRCLibLyricsClient.apiHost,
              url.port == nil || url.port == 443
        else {
            return nil
        }
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.setValue(LRCLibLyricsClient.userAgent, forHTTPHeaderField: "User-Agent")
        sanitized.setValue("application/json", forHTTPHeaderField: "Accept")
        return sanitized
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        Self.allowedRedirectRequest(from: request)
    }
}
