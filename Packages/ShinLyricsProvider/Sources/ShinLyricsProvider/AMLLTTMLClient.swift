import Foundation

// AMLL TTML DB（amll-dev/amll-ttml-db）匿名静态只读 HTTP 客户端。
//
// 网络与隐私边界：
// - 仅访问 raw.githubusercontent.com 上公开的静态索引与 `.ttml` 文件，绝不访问 api.github.com 或第三方镜像；
// - 匿名只读：临时 ephemeral 会话、完全禁用 Cookie/凭据/URLCache、同源 HTTPS 443 重定向守护、短超时；
// - 检索全部在本机内存索引完成，绝不将用户搜索词发送给任何服务端；
// - 索引固定携带 `Accept-Encoding: gzip` 并结合 `If-None-Match` 复用 ETag 304 零载荷；
// - actor 串行化网络请求并礼貌限速；URLSession 与 cacheDirectory 均可注入供测试离线拦截。

/// AMLL 逐字库 HTTP 客户端。
public actor AMLLTTMLClient {

    /// 端点集中常量（与 scripts/audit-outbound.sh 1b 白名单核对对齐）。
    public static let rawHost = "raw.githubusercontent.com"
    public static let rawIndexPath = "/amll-dev/amll-ttml-db/main/metadata/raw-lyrics-index.jsonl"
    public static let ncmLyricsPathPrefix = "/amll-dev/amll-ttml-db/main/ncm-lyrics/"
    public static let rawLyricsPathPrefix = "/amll-dev/amll-ttml-db/main/raw-lyrics/"

    /// 单份索引体积上限（10 MiB）与单份 TTML 文件体积上限（2 MiB）。
    public static let maxIndexBytes = AMLLIndexCache.maxIndexBytes
    public static let maxTTMLBytes = 2 * 1024 * 1024
    /// 本地静态索引默认低频自动刷新周期（7 天，配合 ETag 304 与离线降级）。
    public static let defaultIndexRefreshTTL: TimeInterval = 7 * 24 * 60 * 60

    static let userAgent = "ShinApple/1.0 (AMLL TTML lyrics fetch)"
    private static let redirectDelegate = AMLLSameOriginRedirectDelegate()

    private struct LoadedIndex {
        var entries: [AMLLIndexEntry]
        var entriesByNeteaseSongId: [Int64: AMLLIndexEntry]
        var status: AMLLIndexStatus

        init(entries: [AMLLIndexEntry], status: AMLLIndexStatus, index: [Int64: AMLLIndexEntry]? = nil) {
            self.entries = entries
            self.status = status
            self.entriesByNeteaseSongId = index ?? Self.buildNeteaseIndex(entries)
        }

        func withStatus(_ newStatus: AMLLIndexStatus) -> LoadedIndex {
            LoadedIndex(entries: entries, status: newStatus, index: entriesByNeteaseSongId)
        }

        private static func buildNeteaseIndex(_ entries: [AMLLIndexEntry]) -> [Int64: AMLLIndexEntry] {
            var map: [Int64: AMLLIndexEntry] = [:]
            map.reserveCapacity(entries.count)
            for entry in entries {
                for songId in entry.ncmMusicIds where map[songId] == nil { map[songId] = entry }
            }
            return map
        }
    }

    private let session: URLSession
    private let cache: AMLLIndexCache
    private let minimumRequestInterval: TimeInterval
    private let indexRefreshTTL: TimeInterval?
    private let now: @Sendable () -> Date
    private var lastRequestAt: ContinuousClock.Instant?
    private let clock = ContinuousClock()
    private var memoryIndex: LoadedIndex?

    public init(
        session: URLSession = AMLLTTMLClient.makeDefaultSession(),
        cacheDirectory: URL? = nil,
        minimumRequestInterval: TimeInterval = 0.8,
        indexRefreshTTL: TimeInterval? = AMLLTTMLClient.defaultIndexRefreshTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.session = session
        self.cache = AMLLIndexCache(cacheDirectory: cacheDirectory)
        self.minimumRequestInterval = minimumRequestInterval
        self.indexRefreshTTL = indexRefreshTTL
        self.now = now
    }

    /// 默认会话：临时无持久化、禁用 Cookie/凭据/URLCache、同源 HTTPS 443 重定向守护、短超时（10s/20s）。
    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }

    // MARK: - 索引状态与刷新

    /// 查询当前已加载或磁盘缓存的索引状态（不触发网络请求）。
    public func currentIndexStatus() async -> AMLLIndexStatus? {
        if let memoryIndex {
            return memoryIndex.status
        }
        if let meta = await cache.loadMetadataOnly() {
            return AMLLIndexStatus(
                entryCount: meta.entryCount,
                updatedAt: meta.updatedAt,
                isFromCache: true,
                etag: meta.etag
            )
        }
        return nil
    }

    /// 显式带 ETag 刷新本地索引缓存（命中 304 零载荷复用本地缓存，200 原子更新缓存；失败时保留旧缓存不破坏）。
    public func refreshIndex() async throws -> AMLLIndexStatus {
        let existing = try await loadLocalIndexIfNeeded()
        let updated = try await fetchRemoteIndex(existing: existing)
        memoryIndex = updated
        return updated.status
    }

    // MARK: - 本机检索

    /// 按歌名、歌手、专辑及可选网易云 ID 在本机索引中检索 AMLL 候选。
    /// - Note: 当 `forceRefreshIndex == true` 或本地索引超过 `indexRefreshTTL` 时携带 ETag 刷新；联网失败但已有本地缓存时优雅降级并标注 `usedOfflineFallback = true`。
    public func searchCandidates(
        title: String,
        artist: String? = nil,
        album: String? = nil,
        preferredNeteaseSongId: Int64? = nil,
        forceRefreshIndex: Bool = false,
        limit: Int = 30
    ) async throws -> AMLLSearchResponse {
        let hasQuery = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(album?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (preferredNeteaseSongId ?? 0) > 0
        guard hasQuery else {
            throw OnlineLyricsError.emptyQuery
        }

        let (loaded, usedOfflineFallback) = try await ensureIndex(forceRefresh: forceRefreshIndex)
        let matchResult = AMLLIndexMatcher.search(
            entries: loaded.entries,
            query: AMLLLocalSearchQuery(
                title: title,
                artist: artist,
                album: album,
                preferredNeteaseSongId: preferredNeteaseSongId,
                limit: limit
            )
        )
        return AMLLSearchResponse(
            candidates: matchResult.candidates,
            indexStatus: loaded.status,
            exactNeteaseMatchCount: matchResult.exactNeteaseMatchCount,
            usedOfflineFallback: usedOfflineFallback
        )
    }

    // MARK: - 内部索引加载与网络执行

    private func ensureIndex(
        forceRefresh: Bool
    ) async throws -> (index: LoadedIndex, usedOfflineFallback: Bool) {
        let local = try await loadLocalIndexIfNeeded()
        if !forceRefresh, let local, !isIndexStale(local) {
            return (local, false)
        }

        do {
            let updated = try await fetchRemoteIndex(existing: local)
            memoryIndex = updated
            return (updated, false)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as OnlineLyricsError {
            if let local, Self.allowsOfflineFallback(for: error) {
                let fallbackStatus = AMLLIndexStatus(
                    entryCount: local.entries.count,
                    updatedAt: local.status.updatedAt,
                    isFromCache: true,
                    etag: local.status.etag
                )
                let fallback = local.withStatus(fallbackStatus)
                memoryIndex = fallback
                return (fallback, true)
            }
            throw error
        }
    }

    private func isIndexStale(_ loaded: LoadedIndex) -> Bool {
        guard let ttl = indexRefreshTTL, ttl > 0 else { return false }
        guard let updatedAt = loaded.status.updatedAt else { return true }
        return now().timeIntervalSince(updatedAt) >= ttl
    }

    private func loadLocalIndexIfNeeded() async throws -> LoadedIndex? {
        if let memoryIndex {
            return memoryIndex
        }
        let snapshot: AMLLCachedIndexSnapshot?
        do {
            snapshot = try await cache.load()
        } catch let cacheError as AMLLIndexCacheError {
            switch cacheError {
            case let .indexTooLarge(limitBytes, actualBytes):
                throw OnlineLyricsError.apiChanged(
                    "本地 AMLL 索引体积超限（\(actualBytes) > \(limitBytes) 字节）"
                )
            case .ioFailed:
                return nil
            }
        }
        guard let snapshot else { return nil }
        guard let entries = try? AMLLIndexParser.parse(data: snapshot.rawData) else {
            return nil
        }
        let status = AMLLIndexStatus(
            entryCount: entries.count,
            updatedAt: snapshot.metadata.updatedAt,
            isFromCache: true,
            etag: snapshot.metadata.etag
        )
        let loaded = LoadedIndex(entries: entries, status: status)
        memoryIndex = loaded
        return loaded
    }

    private func fetchRemoteIndex(existing: LoadedIndex?) async throws -> LoadedIndex {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.rawHost
        components.path = Self.rawIndexPath
        guard let url = components.url else {
            throw OnlineLyricsError.apiChanged("AMLL 索引 URL 构造失败")
        }

        let (data, http) = try await performGET(
            url: url,
            accept: "application/x-ndjson, text/plain;q=0.9, */*;q=0.5",
            ifNoneMatch: existing?.status.etag
        )

        if http.statusCode == 304 {
            guard let existing else {
                throw OnlineLyricsError.apiChanged("AMLL 索引在无本地缓存时返回意外的 HTTP 304")
            }
            let refreshedETag = Self.normalizedHeader(http.value(forHTTPHeaderField: "ETag"))
                ?? existing.status.etag
            let timestamp = now()
            try? await cache.updateMetadata(
                etag: refreshedETag,
                updatedAt: timestamp,
                entryCount: existing.entries.count
            )
            let status = AMLLIndexStatus(
                entryCount: existing.entries.count,
                updatedAt: timestamp,
                isFromCache: true,
                etag: refreshedETag
            )
            return existing.withStatus(status)
        }

        guard http.statusCode == 200 else {
            throw OnlineLyricsError.httpStatus(http.statusCode)
        }
        guard data.count <= Self.maxIndexBytes else {
            throw OnlineLyricsError.apiChanged(
                "AMLL 索引响应体积超出 10 MiB 上限（\(data.count) 字节）"
            )
        }

        let entries = try AMLLIndexParser.parse(data: data)
        let etag = Self.normalizedHeader(http.value(forHTTPHeaderField: "ETag"))
        let timestamp = now()
        do {
            try await cache.save(rawData: data, etag: etag, updatedAt: timestamp, entryCount: entries.count)
        } catch let cacheError as AMLLIndexCacheError {
            if case let .indexTooLarge(limitBytes, actualBytes) = cacheError {
                throw OnlineLyricsError.apiChanged(
                    "AMLL 索引体积超出上限（\(actualBytes) > \(limitBytes) 字节）"
                )
            }
        }
        let status = AMLLIndexStatus(
            entryCount: entries.count,
            updatedAt: timestamp,
            isFromCache: false,
            etag: etag
        )
        return LoadedIndex(entries: entries, status: status)
    }

    private func fetchTTML(from url: URL, externalRef: String) async throws -> OnlineLyricsPayload {
        let (data, http) = try await performGET(
            url: url,
            accept: "application/ttml+xml, application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5",
            ifNoneMatch: nil
        )
        if http.statusCode == 404 {
            throw OnlineLyricsError.noLyrics
        }
        guard http.statusCode == 200 else {
            throw OnlineLyricsError.httpStatus(http.statusCode)
        }
        guard data.count <= Self.maxTTMLBytes else {
            throw OnlineLyricsError.apiChanged("AMLL TTML 歌词文件体积超出上限")
        }
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw OnlineLyricsError.apiChanged("AMLL TTML 歌词响应不是有效的 UTF-8 文本")
        }
        let xmlText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !xmlText.isEmpty, Self.isValidTTMLDocument(xmlText) else {
            throw OnlineLyricsError.apiChanged("AMLL 响应不是有效的 TTML 歌词文档")
        }

        return OnlineLyricsPayload(
            source: .amllTtmlDb,
            externalRef: externalRef,
            originalLRC: xmlText,
            translatedLRC: nil,
            isSynced: OnlineLyricsPayload.containsTimedLine(in: xmlText, format: .ttml),
            format: .ttml
        )
    }

    private func performGET(
        url: URL,
        accept: String,
        ifNoneMatch: String?
    ) async throws -> (Data, HTTPURLResponse) {
        try await paceRequests()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }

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
        return (data, http)
    }

    /// 串行限速：在挂起前预先占用发车槽位，防止 actor 重入并发放行并正确传播取消。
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
}

public extension AMLLTTMLClient {

    /// 仅检查当前内存或本机已落盘索引缓存中是否精确收录指定网易云 songId（零网络延迟）。
    func findCachedMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate? {
        guard neteaseSongId > 0 else { return nil }
        guard let loaded = try? await loadLocalIndexIfNeeded(),
              let entry = loaded.entriesByNeteaseSongId[neteaseSongId] else {
            return nil
        }
        return AMLLIndexMatcher.makeCandidate(from: entry, preferredNeteaseSongId: neteaseSongId)
    }

    /// 按 AMLL 候选拉取 `.ttml` 歌词载荷。优先走 `raw-lyrics/<rawLyricFile>`，无文件名时回退 `ncm-lyrics/<songId>.ttml`。
    func fetchTTML(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        guard candidate.source == .amllTtmlDb else {
            throw OnlineLyricsError.apiChanged("候选来源不是 AMLL 逐字库（当前为 \(candidate.source.displayName)）")
        }
        if let rawLyricFile = candidate.providerItemKey {
            return try await fetchTTML(rawLyricFile: rawLyricFile, externalRef: candidate.externalRef)
        }
        if let ncmId = candidate.matchedNeteaseSongIds.first ?? (candidate.songId > 0 ? candidate.songId : nil),
           ncmId > 0 {
            return try await fetchTTML(neteaseSongId: ncmId, externalRef: candidate.externalRef)
        }
        throw OnlineLyricsError.apiChanged("AMLL 候选缺少有效的文件名或网易云曲目编号")
    }

    /// 按校验后的 `rawLyricFile` 文件名拉取 `raw-lyrics/<rawLyricFile>`。
    func fetchTTML(rawLyricFile: String, externalRef: String? = nil) async throws -> OnlineLyricsPayload {
        guard let validatedFilename = AMLLIndexParser.validatedRawLyricFilename(rawLyricFile) else {
            throw OnlineLyricsError.apiChanged("AMLL 歌词文件名不合法：\(rawLyricFile)")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.rawHost
        components.path = Self.rawLyricsPathPrefix + validatedFilename
        guard let url = components.url else {
            throw OnlineLyricsError.apiChanged("AMLL 歌词 URL 构造失败")
        }
        let resolvedRef = externalRef ?? LyricsProviderSource.amllTtmlDb.externalRef(itemKey: validatedFilename)
        return try await fetchTTML(from: url, externalRef: resolvedRef)
    }

    /// 按网易云曲目 ID 直接拉取 `ncm-lyrics/<songId>.ttml`。
    func fetchTTML(neteaseSongId songId: Int64, externalRef: String? = nil) async throws -> OnlineLyricsPayload {
        guard songId > 0 else {
            throw OnlineLyricsError.apiChanged("无效的网易云曲目编号（\(songId)）")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.rawHost
        components.path = Self.ncmLyricsPathPrefix + String(songId) + ".ttml"
        guard let url = components.url else {
            throw OnlineLyricsError.apiChanged("AMLL NCM 歌词 URL 构造失败")
        }
        let resolvedRef = externalRef ?? LyricsProviderSource.amllTtmlDb.externalRef(songId: songId)
        return try await fetchTTML(from: url, externalRef: resolvedRef)
    }
}

private extension AMLLTTMLClient {
    static func allowsOfflineFallback(for error: OnlineLyricsError) -> Bool {
        switch error {
        case .network, .httpStatus:
            return true
        case .apiChanged, .noLyrics, .emptyQuery, .noResults, .restricted:
            return false
        }
    }

    static func normalizedHeader(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func isValidTTMLDocument(_ text: String) -> Bool {
        let hasTT = text.range(
            of: #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?tt[\s>/:]"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let hasParagraph = text.range(
            of: #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?p[\s>/]"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        return hasTT && hasParagraph
    }
}

/// 同源重定向守护代理：仅放行 `https://raw.githubusercontent.com`（默认 443 端口）重定向并强制禁用 Cookie。
final class AMLLSameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static func allowedRedirectRequest(from request: URLRequest) -> URLRequest? {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == AMLLTTMLClient.rawHost,
              url.port == nil || url.port == 443 else {
            return nil
        }
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitized.setValue(AMLLTTMLClient.userAgent, forHTTPHeaderField: "User-Agent")
        sanitized.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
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
