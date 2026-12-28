import Foundation
import Testing
@testable import ShinLyricsProvider

// AMLL TTML DB 客户端与磁盘缓存单测（全部经 AMLLMockURLProtocol 离线拦截）。

@Suite("AMLLTTMLClient", .serialized)
struct AMLLTTMLClientTests {

    private func makeClient(
        cacheDirectory: URL? = nil, interval: TimeInterval = 0,
        indexRefreshTTL: TimeInterval? = AMLLTTMLClient.defaultIndexRefreshTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> AMLLTTMLClient {
        AMLLTTMLClient(
            session: AMLLMockURLProtocol.makeSession(), cacheDirectory: cacheDirectory,
            minimumRequestInterval: interval, indexRefreshTTL: indexRefreshTTL, now: now
        )
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shin-amll-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeURL(scheme: String, host: String, port: Int? = nil, path: String) -> URL {
        let portSegment = port.map { ":\($0)" } ?? ""
        return URL(string: "\(scheme)://\(host)\(portSegment)\(path)")!
    }

    @Test("索引解析：倒序去重取最新修订、丢弃未知脏键、单值截断 ≤1 KiB 并过滤非法路径")
    func indexParserDeduplicatesReverseAndSanitizesDirtyFields() throws {
        let oversized = String(repeating: "A", count: 2_500)
        let jsonl = AMLLTestFixtures.sampleIndexJSONL(oversizedAlbumValue: oversized)
        let entries = try AMLLIndexParser.parse(text: jsonl)

        // 应保留 4 条：jp01、new1(5001)、part(仅剩5002)、same(新标题)；
        // old1(5001 被覆盖)、same(旧标题)、../escape.ttml 均已剔除。
        #expect(entries.count == 4)
        #expect(entries.map(\.rawLyricFile) == [
            "1700000005-14-jp01.ttml",
            "1700000004-13-new1.ttml",
            "1700000003-12-part.ttml",
            "1700000002-11-same.ttml"
        ])

        let latest5001 = try #require(entries.first(where: { $0.rawLyricFile == "1700000004-13-new1.ttml" }))
        #expect(latest5001.musicNames == ["星河纸船", "Starlight Paper Boat", "ホシガワ"])
        #expect(latest5001.ncmMusicIds == [5001])
        #expect(latest5001.qqMusicIds == ["qq-5001"])
        #expect(latest5001.spotifyMusicIds == ["sp-5001"])
        #expect(latest5001.albums.count == 1)
        #expect((latest5001.albums.first?.utf8.count ?? 0) <= AMLLIndexParser.maxMetadataValueBytes)

        let partial = try #require(entries.first(where: { $0.rawLyricFile == "1700000003-12-part.ttml" }))
        #expect(partial.ncmMusicIds == [5002])

        let sameUpdated = try #require(entries.first(where: { $0.rawLyricFile == "1700000002-11-same.ttml" }))
        #expect(sameUpdated.musicNames.first == "无ID新标题")
    }

    @Test("ETag 304 复用与磁盘缓存：携带 Accept-Encoding: gzip 与 If-None-Match 零载荷刷新")
    func etagNotModifiedReusesDiskCache() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let seenRequests = AMLLLockedBox<[URLRequest]>([])
        AMLLMockURLProtocol.setHandler { request in
            seenRequests.withLock { $0.append(request) }
            if request.value(forHTTPHeaderField: "If-None-Match") == #"W/"v1-gzip""# {
                return .data(Data(), status: 304, headers: ["ETag": #"W/"v1-gzip""#])
            }
            return .text(
                AMLLTestFixtures.sampleIndexJSONL(),
                status: 200,
                headers: ["ETag": #"W/"v1-gzip""#]
            )
        }

        // 1. 首次检索从网络拉取并原子落盘
        let firstClient = makeClient(cacheDirectory: tempDir)
        let firstResponse = try await firstClient.searchCandidates(title: "星河纸船")
        #expect(!firstResponse.indexStatus.isFromCache)
        #expect(firstResponse.indexStatus.entryCount == 4)
        #expect(firstResponse.indexStatus.etag == #"W/"v1-gzip""#)
        #expect(!firstResponse.usedOfflineFallback)
        #expect(seenRequests.withLock { $0.count } == 1)

        let initialRequest = try #require(seenRequests.withLock { $0.first })
        #expect(initialRequest.url?.host == AMLLTTMLClient.rawHost)
        #expect(initialRequest.url?.path == AMLLTTMLClient.rawIndexPath)
        #expect(initialRequest.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")
        #expect(initialRequest.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(initialRequest.httpShouldHandleCookies == false)

        // 2. 新客户端复用同一磁盘缓存：不发网络请求
        let secondClient = makeClient(cacheDirectory: tempDir)
        let cachedResponse = try await secondClient.searchCandidates(title: "夜の港")
        #expect(cachedResponse.indexStatus.isFromCache)
        #expect(!cachedResponse.usedOfflineFallback)
        #expect(cachedResponse.candidates.first?.providerItemKey == "1700000005-14-jp01.ttml")
        #expect(seenRequests.withLock { $0.count } == 1)

        // 3. 显式刷新命中 304 Not Modified：发送 If-None-Match + Accept-Encoding: gzip
        let refreshedStatus = try await secondClient.refreshIndex()
        #expect(refreshedStatus.isFromCache)
        #expect(refreshedStatus.entryCount == 4)
        #expect(refreshedStatus.etag == #"W/"v1-gzip""#)
        #expect(seenRequests.withLock { $0.count } == 2)

        let secondRequest = try #require(seenRequests.withLock { $0.last })
        #expect(secondRequest.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")
        #expect(secondRequest.value(forHTTPHeaderField: "If-None-Match") == #"W/"v1-gzip""#)
    }

    @Test("离线缓存降级：强刷遇断网或 503 时优雅回退本地缓存并标记 usedOfflineFallback = true")
    func offlineFallbackUsesLocalCacheWhenRefreshFails() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        AMLLMockURLProtocol.setHandler { _ in
            .text(AMLLTestFixtures.sampleIndexJSONL(), status: 200, headers: ["ETag": "\"v1-etag\""])
        }
        let client = makeClient(cacheDirectory: tempDir)
        _ = try await client.searchCandidates(title: "星河纸船")

        // 断网强刷：优雅降级至本地缓存
        AMLLMockURLProtocol.setHandler { _ in .error(URLError(.notConnectedToInternet)) }
        let fallbackResponse = try await client.searchCandidates(
            title: "星河纸船",
            forceRefreshIndex: true
        )
        #expect(fallbackResponse.usedOfflineFallback)
        #expect(fallbackResponse.indexStatus.isFromCache)
        #expect(fallbackResponse.candidates.first?.providerItemKey == "1700000004-13-new1.ttml")

        // 无本地缓存且断网：明确抛出 OnlineLyricsError.network
        let coldClient = makeClient(cacheDirectory: nil)
        do {
            _ = try await coldClient.searchCandidates(title: "星河纸船")
            Issue.record("期望无缓存断网时抛出 OnlineLyricsError.network")
        } catch let error as OnlineLyricsError {
            guard case .network = error else {
                Issue.record("期望 .network，实际 \(error)")
                return
            }
        }
    }

    @Test("本机检索：已知网易云 ID 精确置顶，且支持多语言别名、罗马音、歌手与专辑匹配")
    func localSearchPinsNeteaseIdAndMatchesAliasesArtistAlbum() async throws {
        AMLLMockURLProtocol.setHandler { _ in
            .text(AMLLTestFixtures.sampleIndexJSONL(), status: 200, headers: ["ETag": "\"v2-etag\""])
        }
        let client = makeClient(cacheDirectory: nil)

        // 1. 精确网易云 ID 5002 置顶（即使搜索词是另一首歌）
        let pinned = try await client.searchCandidates(
            title: "夜の港",
            preferredNeteaseSongId: 5002
        )
        #expect(pinned.exactNeteaseMatchCount == 1)
        let top = try #require(pinned.candidates.first)
        #expect(top.providerItemKey == "1700000003-12-part.ttml")
        #expect(top.matchedNeteaseSongIds == [5002])
        #expect(top.hasWordSyncedLyrics == true)
        #expect(top.hasSyncedLyrics == true)
        #expect(top.durationMs == nil)

        // 2. 英文别名 + 全半角/大小写不敏感匹配
        let aliasMatch = try await client.searchCandidates(title: "  ｓｔａｒｌｉｇｈｔ ｐａｐｅｒ ｂｏａｔ ")
        #expect(aliasMatch.candidates.first?.providerItemKey == "1700000004-13-new1.ttml")
        #expect(aliasMatch.candidates.first?.aliases == ["Starlight Paper Boat", "ホシガワ"])

        // 3. 罗马音转平假名命中片假名别名「ホシガワ」
        let romajiMatch = try await client.searchCandidates(title: "hoshigawa")
        #expect(romajiMatch.candidates.first?.providerItemKey == "1700000004-13-new1.ttml")

        // 4. 仅按歌手与专辑搜索
        let artistAlbumMatch = try await client.searchCandidates(title: "", artist: "白川夏", album: "港湾素描")
        #expect(artistAlbumMatch.candidates.map(\.providerItemKey) == ["1700000005-14-jp01.ttml"])

        // 5. 全空查询在本地直接拒绝为 emptyQuery
        do {
            _ = try await client.searchCandidates(title: "   ", artist: " ", album: nil)
            Issue.record("期望空查询抛出 emptyQuery")
        } catch let error as OnlineLyricsError {
            #expect(error == .emptyQuery)
        }
    }

    @Test("拉取 TTML：支持 raw-lyrics 主路径与 ncm-lyrics 回退，返回 .ttml 同步载荷")
    func fetchTTMLByRawFileAndNcmFallback() async throws {
        let requestPaths = AMLLLockedBox<[String]>([])
        AMLLMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            requestPaths.withLock { $0.append(path) }
            return .text(AMLLTestFixtures.minimalJapaneseTTML, status: 200)
        }
        let client = makeClient(cacheDirectory: nil)

        let candidate = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 0,
            title: "夜の港",
            artists: ["白川夏"],
            hasSyncedLyrics: true,
            providerItemKey: "1700000005-14-jp01.ttml",
            hasWordSyncedLyrics: true
        )
        let payload = try await client.fetchTTML(for: candidate)
        #expect(payload.source == .amllTtmlDb)
        #expect(payload.format == .ttml)
        #expect(payload.isSynced)
        #expect(payload.translatedLRC == nil)
        #expect(!payload.isSuspectedRomajiLyrics)
        #expect(payload.externalRef == "amll-ttml-db:raw:1700000005-14-jp01.ttml")
        #expect(
            requestPaths.withLock { $0.last }
                == "/amll-dev/amll-ttml-db/main/raw-lyrics/1700000005-14-jp01.ttml"
        )

        let ncmCandidate = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 5001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            matchedNeteaseSongIds: [5001]
        )
        let ncmPayload = try await client.fetchTTML(for: ncmCandidate)
        #expect(ncmPayload.format == .ttml)
        #expect(
            requestPaths.withLock { $0.last }
                == "/amll-dev/amll-ttml-db/main/ncm-lyrics/5001.ttml"
        )
    }

    @Test("拉取 TTML 安全拦截：404 映射 noLyrics、非 TTML 报 apiChanged、路径穿越发网前零请求拒绝")
    func fetchTTMLRejectsInvalidAndPathTraversal() async throws {
        let requestPaths = AMLLLockedBox<[String]>([])
        AMLLMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            requestPaths.withLock { $0.append(path) }
            if path.hasSuffix("invalid.ttml") {
                return .text("plain text not xml", status: 200)
            }
            return .text("Not Found", status: 404)
        }
        let client = makeClient(cacheDirectory: nil)

        do {
            _ = try await client.fetchTTML(rawLyricFile: "1700000099-missing.ttml")
            Issue.record("期望 404 映射为 noLyrics")
        } catch let error as OnlineLyricsError {
            #expect(error == .noLyrics)
        }

        do {
            _ = try await client.fetchTTML(rawLyricFile: "invalid.ttml")
            Issue.record("期望非 TTML 文本抛出 apiChanged")
        } catch let error as OnlineLyricsError {
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际 \(error)")
                return
            }
        }

        let beforeTraversalHits = requestPaths.withLock { $0.count }
        let maliciousNames = [
            "../secret.ttml",
            "sub/dir.ttml",
            "..ttml",
            "foo..bar.ttml",
            ".hidden.ttml",
            "wrong-ext.lrc",
            "space name.ttml",
            ""
        ]
        for badName in maliciousNames {
            do {
                _ = try await client.fetchTTML(rawLyricFile: badName)
                Issue.record("期望非法文件名 \(badName) 被拒绝")
            } catch let error as OnlineLyricsError {
                guard case .apiChanged = error else {
                    Issue.record("期望 apiChanged，实际 \(error)")
                    return
                }
            }
        }
        #expect(requestPaths.withLock { $0.count } == beforeTraversalHits)
    }

    @Test("10 MiB 体积硬上限：网络超限响应与磁盘超限文件均拒绝加载与写入")
    func rejectsOversizedIndexOverTenMiB() async throws {
        let oversizedData = Data(repeating: 0x20, count: AMLLIndexCache.maxIndexBytes + 1)

        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = AMLLIndexCache(cacheDirectory: tempDir)
        do {
            try await cache.save(rawData: oversizedData, etag: "\"big\"", updatedAt: Date(), entryCount: 1)
            Issue.record("期望超 10 MiB 写入被拒绝")
        } catch let error as AMLLIndexCacheError {
            guard case .indexTooLarge = error else {
                Issue.record("期望 indexTooLarge，实际 \(error)")
                return
            }
        }

        AMLLMockURLProtocol.setHandler { _ in
            .data(oversizedData, status: 200, headers: ["ETag": "\"big-net\""])
        }
        let client = makeClient(cacheDirectory: tempDir)
        do {
            _ = try await client.searchCandidates(title: "星河纸船")
            Issue.record("期望超 10 MiB 网络索引被拒绝")
        } catch let error as OnlineLyricsError {
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际 \(error)")
                return
            }
        }

        let indexURL = tempDir.appendingPathComponent(AMLLIndexCache.indexFilename, isDirectory: false)
        try oversizedData.write(to: indexURL, options: .atomic)
        let diskClient = makeClient(cacheDirectory: tempDir)
        do {
            _ = try await diskClient.searchCandidates(title: "星河纸船")
            Issue.record("期望超 10 MiB 本地缓存索引被拒绝")
        } catch let error as OnlineLyricsError {
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际 \(error)")
                return
            }
        }
    }

    @Test("隐私与同源重定向守护：默认会话禁用 Cookie/缓存且仅放行 raw.githubusercontent.com HTTPS 443")
    func defaultSessionPrivacyAndRedirectGuard() async throws {
        let defaultSession = AMLLTTMLClient.makeDefaultSession()
        let config = defaultSession.configuration
        #expect(config.httpCookieStorage == nil)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.timeoutIntervalForRequest == 10)
        #expect(config.timeoutIntervalForResource == 20)
        #expect(defaultSession.delegate is AMLLSameOriginRedirectDelegate)

        let allowedURL = makeURL(
            scheme: "https",
            host: AMLLTTMLClient.rawHost,
            port: 443,
            path: AMLLTTMLClient.rawIndexPath
        )
        var allowedReq = URLRequest(url: allowedURL)
        allowedReq.httpShouldHandleCookies = true
        allowedReq.setValue("sid=leak", forHTTPHeaderField: "Cookie")
        let sanitized = try #require(AMLLSameOriginRedirectDelegate.allowedRedirectRequest(from: allowedReq))
        #expect(sanitized.httpShouldHandleCookies == false)
        #expect(sanitized.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(sanitized.value(forHTTPHeaderField: "Accept-Encoding") == "gzip")

        let blockedTargets = [
            makeURL(scheme: "http", host: AMLLTTMLClient.rawHost, path: AMLLTTMLClient.rawIndexPath),
            makeURL(scheme: "https", host: "third-party.invalid", path: "/steal.ttml"),
            makeURL(scheme: "https", host: AMLLTTMLClient.rawHost, port: 8443, path: AMLLTTMLClient.rawIndexPath)
        ]
        for url in blockedTargets {
            #expect(AMLLSameOriginRedirectDelegate.allowedRedirectRequest(from: URLRequest(url: url)) == nil)
        }
    }
}

extension AMLLTTMLClientTests {
    @Test("纯本地缓存查表 findCachedMatch：零网络请求、命中最新修订、无缓存或未命中返回 nil")
    func findCachedMatchIsZeroNetworkAndReturnsLatestRevision() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let networkHits = AMLLLockedBox(0)
        AMLLMockURLProtocol.setHandler { _ in
            networkHits.withLock { $0 += 1 }
            return .error(URLError(.notConnectedToInternet))
        }

        // 1. 无缓存目录与空缓存目录：零网络请求返回 nil
        let memoryOnlyClient = makeClient(cacheDirectory: nil)
        #expect(await memoryOnlyClient.findCachedMatch(neteaseSongId: 5001) == nil)
        let emptyDiskClient = makeClient(cacheDirectory: tempDir)
        #expect(await emptyDiskClient.findCachedMatch(neteaseSongId: 5001) == nil)
        #expect(networkHits.withLock { $0 } == 0)

        // 2. 写入本机磁盘缓存后，新客户端从磁盘加载一次并精确命中最新修订（零网络请求）
        let cache = AMLLIndexCache(cacheDirectory: tempDir)
        try await cache.save(
            rawData: Data(AMLLTestFixtures.sampleIndexJSONL().utf8),
            etag: "\"v-local\"",
            updatedAt: Date(),
            entryCount: 4
        )
        let cachedClient = makeClient(cacheDirectory: tempDir)
        let latest5001 = try #require(await cachedClient.findCachedMatch(neteaseSongId: 5001))
        #expect(latest5001.source == .amllTtmlDb)
        #expect(latest5001.songId == 5001)
        #expect(latest5001.providerItemKey == "1700000004-13-new1.ttml")
        #expect(latest5001.title == "星河纸船")
        #expect(latest5001.hasWordSyncedLyrics == true)
        #expect(latest5001.hasSyncedLyrics == true)
        #expect(latest5001.durationMs == nil)

        let partial5002 = try #require(await cachedClient.findCachedMatch(neteaseSongId: 5002))
        #expect(partial5002.providerItemKey == "1700000003-12-part.ttml")
        #expect(partial5002.songId == 5002)

        #expect(await cachedClient.findCachedMatch(neteaseSongId: 9999) == nil)
        #expect(await cachedClient.findCachedMatch(neteaseSongId: 0) == nil)
        #expect(await cachedClient.findCachedMatch(neteaseSongId: -42) == nil)
        #expect(networkHits.withLock { $0 } == 0)

        // 3. 索引已驻留内存：清理磁盘缓存后仍可零延迟命中
        try await cache.clear()
        let stillInMemory = try #require(await cachedClient.findCachedMatch(neteaseSongId: 5001))
        #expect(stillInMemory.providerItemKey == "1700000004-13-new1.ttml")
        #expect(networkHits.withLock { $0 } == 0)

        // 4. 磁盘缓存损坏或超限时静默返回 nil（不抛错、不发网）
        let indexURL = tempDir.appendingPathComponent(AMLLIndexCache.indexFilename, isDirectory: false)
        try Data("not-jsonl".utf8).write(to: indexURL, options: .atomic)
        let corruptClient = makeClient(cacheDirectory: tempDir)
        #expect(await corruptClient.findCachedMatch(neteaseSongId: 5001) == nil)
        #expect(networkHits.withLock { $0 } == 0)
    }

    @Test("索引 TTL：6 天内零网络、满 7 天 ETag 304 续期、再次到期 200 原子更新并搜到新曲目")
    func indexTTLRefreshHandles304And200() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        #expect(AMLLTTMLClient.defaultIndexRefreshTTL == 7 * 24 * 60 * 60)
        let (day, baseDate) = (TimeInterval(24 * 60 * 60), Date(timeIntervalSince1970: 1_700_000_000))
        let (clock, seenINM) = (AMLLLockedBox(baseDate), AMLLLockedBox<[String?]>([]))
        let nextResp = AMLLLockedBox<AMLLMockResponse>(.text(AMLLTestFixtures.sampleIndexJSONL(), headers: ["ETag": "\"v1\""]))
        AMLLMockURLProtocol.setHandler { req in
            seenINM.withLock { $0.append(req.value(forHTTPHeaderField: "If-None-Match")) }
            return nextResp.withLock { $0 }
        }
        let client = makeClient(cacheDirectory: tempDir, now: { clock.withLock { $0 } })
        _ = try await client.searchCandidates(title: "星河纸船")
        // 1. 6 天内及回拨零网络
        clock.withLock { $0 = baseDate.addingTimeInterval(6 * day) }
        #expect(!(try await client.searchCandidates(title: "星河纸船")).usedOfflineFallback)
        clock.withLock { $0 = baseDate.addingTimeInterval(-3_600) }
        _ = try await client.searchCandidates(title: "星河纸船")
        #expect(seenINM.withLock { $0.count } == 1)
        // 2. 满 7 天带 If-None-Match 命中 304 刷新 updatedAt，随后及重载均零网络
        let day7 = baseDate.addingTimeInterval(7 * day)
        nextResp.withLock { $0 = .data(Data(), status: 304, headers: ["ETag": "\"v1\""]) }
        clock.withLock { $0 = day7 }
        let r304 = try await client.searchCandidates(title: "星河纸船")
        #expect(r304.indexStatus.updatedAt == day7 && r304.indexStatus.isFromCache && !r304.usedOfflineFallback)
        #expect(seenINM.withLock { $0 } == [nil, "\"v1\""])
        clock.withLock { $0 = day7.addingTimeInterval(3_600) }
        _ = try await client.searchCandidates(title: "星河纸船")
        let reloaded = makeClient(cacheDirectory: tempDir, now: { clock.withLock { $0 } })
        #expect((try await reloaded.searchCandidates(title: "星河纸船")).indexStatus.updatedAt == day7)
        #expect(seenINM.withLock { $0.count } == 2)
        // 3. 再次满 7 天命中 200 原子更新索引并立即搜到新曲目
        let v2Line = #"{"metadata":[["musicName",["潮汐信标"]],["artists",["森田秋"]]],"rawLyricFile":"1700000006-15-v2.ttml"}"#
        nextResp.withLock { $0 = .text(AMLLTestFixtures.sampleIndexJSONL() + "\n" + v2Line, headers: ["ETag": "\"v2\""]) }
        clock.withLock { $0 = day7.addingTimeInterval(7 * day) }
        let r200 = try await reloaded.searchCandidates(title: "潮汐信标")
        #expect(!r200.indexStatus.isFromCache && r200.indexStatus.etag == "\"v2\"" && !r200.usedOfflineFallback)
        #expect(r200.candidates.first?.providerItemKey == "1700000006-15-v2.ttml" && seenINM.withLock { $0.count } == 3)
    }

    @Test("索引 TTL：过期遇断网/503 静默降级旧缓存，且 findCachedMatch 始终零网络")
    func indexTTLOfflineFallbackAndCachedMatch() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        try await AMLLIndexCache(cacheDirectory: tempDir).save(
            rawData: Data(AMLLTestFixtures.sampleIndexJSONL().utf8), etag: "\"v1\"", updatedAt: baseDate, entryCount: 4
        )
        let (hits, nextResp) = (AMLLLockedBox(0), AMLLLockedBox<AMLLMockResponse>(.error(URLError(.notConnectedToInternet))))
        AMLLMockURLProtocol.setHandler { _ in hits.withLock { $0 += 1 }; return nextResp.withLock { $0 } }
        // 5. 超过 TTL 后调用 findCachedMatch 仍零网络命中；4. 断网与 503 非强刷均静默离线降级
        let client = makeClient(cacheDirectory: tempDir, now: { baseDate.addingTimeInterval(8 * 24 * 60 * 60) })
        let cached = try #require(await client.findCachedMatch(neteaseSongId: 5001))
        #expect(cached.providerItemKey == "1700000004-13-new1.ttml" && hits.withLock { $0 } == 0)
        let offline = try await client.searchCandidates(title: "星河纸船")
        #expect(offline.usedOfflineFallback && offline.indexStatus.isFromCache && hits.withLock { $0 } == 1)
        #expect(offline.candidates.first?.providerItemKey == "1700000004-13-new1.ttml")
        nextResp.withLock { $0 = .text("Service Unavailable", status: 503) }
        let status503 = try await client.searchCandidates(title: "星河纸船")
        #expect(status503.usedOfflineFallback && status503.indexStatus.isFromCache && hits.withLock { $0 } == 2)
    }
}
