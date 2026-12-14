import Foundation
import Testing
@testable import ShinLyricsProvider

// LRCLIB 客户端单测：全部经独立 LRCLibMockURLProtocol 拦截，不访问真实网络，
// 不与 NeteaseLyricsClientTests 共享全局 handler；所有夹具为原创虚构内容。

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// 专用于 LRCLIB 测试的 URLProtocol 拦截器，避免与其他测试 Suite 并发冲突。
private final class LRCLibMockURLProtocol: URLProtocol {
    private static let handlerBox = LockedBox<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)

    // swiftlint:disable:next static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool { true }
    // swiftlint:disable:next static_over_final_class
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlerBox.withLock { $0 }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func setHandler(_ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        handlerBox.withLock { $0 = handler }
    }

    static func respond(json: String, status: Int = 200) {
        setHandler { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(json.utf8))
        }
    }

    static func failNetwork() {
        setHandler { _ in throw URLError(.notConnectedToInternet) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.protocolClasses = [LRCLibMockURLProtocol.self]
        return URLSession(configuration: config)
    }
}

private enum LRCLibFixtures {
    static let mixedSearchJSON = #"""
    [
      {
        "id": 9001,
        "trackName": "星河纸船",
        "artistName": "虚拟歌手甲, 客串歌手乙",
        "albumName": "虚构夜航集",
        "duration": 234.567,
        "instrumental": false,
        "syncedLyrics": "[00:01.00]星河纸船启航\n[00:05.50]微风吹过夜空",
        "plainLyrics": "星河纸船启航\n微风吹过夜空"
      },
      {
        "id": 9002,
        "trackName": "星河纸船（纯词测试）",
        "artistName": "虚拟歌手甲",
        "albumName": "  ",
        "duration": 210.4,
        "instrumental": false,
        "syncedLyrics": null,
        "plainLyrics": "仅纯文本第一行\n仅纯文本第二行"
      },
      {
        "id": 9003,
        "trackName": "纯音乐伴奏曲",
        "artistName": "虚拟乐团丙",
        "albumName": "虚构原声带",
        "duration": 180.0,
        "instrumental": true,
        "syncedLyrics": null,
        "plainLyrics": null
      },
      {
        "id": 9004,
        "trackName": "空白歌词条目",
        "artistName": "虚拟歌手甲",
        "albumName": null,
        "duration": 195.0,
        "instrumental": false,
        "syncedLyrics": "   \n  ",
        "plainLyrics": ""
      }
    ]
    """#

    static let singleSyncedRecordJSON = #"""
    {
      "id": 9101,
      "trackName": "晨风回声",
      "artistName": "虚拟歌手丁",
      "albumName": "虚构清晨",
      "duration": 201.25,
      "instrumental": false,
      "syncedLyrics": "[00:02.00]晨风轻抚窗台\n[00:06.20]虚构旋律响起",
      "plainLyrics": "晨风轻抚窗台\n虚构旋律响起"
    }
    """#

    static let singlePlainOnlyRecordJSON = #"""
    {
      "id": 9102,
      "trackName": "晨风回声（无轴）",
      "artistName": "虚拟歌手丁",
      "duration": 201.0,
      "instrumental": false,
      "syncedLyrics": "  ",
      "plainLyrics": "无时间轴第一行\n无时间轴第二行"
    }
    """#

    static let singleInstrumentalRecordJSON = #"""
    {
      "id": 9103,
      "trackName": "晨风器乐版",
      "artistName": "虚拟歌手丁",
      "duration": 201.0,
      "instrumental": true,
      "syncedLyrics": null,
      "plainLyrics": null
    }
    """#
}

@Suite("LRCLibLyricsClient", .serialized)
struct LRCLibLyricsClientTests {

    private func makeClient(interval: TimeInterval = 0) -> LRCLibLyricsClient {
        LRCLibLyricsClient(session: LRCLibMockURLProtocol.makeSession(), minimumRequestInterval: interval)
    }

    private func expectOnlineError<T: Sendable>(
        _ expression: @autoclosure () async throws -> T,
        _ check: (OnlineLyricsError) -> Void
    ) async {
        do {
            _ = try await expression()
            Issue.record("期望抛出 OnlineLyricsError，但成功返回")
        } catch let error as OnlineLyricsError {
            check(error)
        } catch {
            Issue.record("期望 OnlineLyricsError，实际抛出：\(error)")
        }
    }

    @Test("搜索：按 q 查询、过滤纯音乐/空歌词、解析字段与时长毫秒转换")
    func searchByQueryParsesAndFiltersCandidates() async throws {
        let captured = LockedBox<URLRequest?>(nil)
        LRCLibMockURLProtocol.setHandler { request in
            captured.withLock { $0 = request }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, Data(LRCLibFixtures.mixedSearchJSON.utf8))
        }

        let candidates = try await makeClient().searchSongs(query: "星河纸船 虚拟歌手甲")
        let request = try #require(captured.withLock { $0 })
        let components = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.host == "lrclib.net")
        #expect(request.url?.path == "/api/search")
        #expect(components?.queryItems == [URLQueryItem(name: "q", value: "星河纸船 虚拟歌手甲")])

        // 仅保留前两条有效条目（9003 纯音乐无歌词、9004 空白歌词被跳过）。
        #expect(candidates.count == 2)
        let first = try #require(candidates.first)
        #expect(first.source == .lrclib)
        #expect(first.externalRef == "lrclib:track:9001")
        #expect(first.id == "lrclib:track:9001")
        #expect(first.songId == 9001)
        #expect(first.title == "星河纸船")
        #expect(first.artists == ["虚拟歌手甲", "客串歌手乙"])
        #expect(first.artistLine == "虚拟歌手甲 / 客串歌手乙")
        #expect(first.album == "虚构夜航集")
        #expect(first.durationMs == 234_567)
        #expect(first.hasSyncedLyrics == true)
        #expect(first.prefetchedSyncedLyrics?.contains("[00:01.00]星河纸船启航") == true)
        #expect(first.prefetchedPlainLyrics?.contains("星河纸船启航") == true)

        let second = try #require(candidates.last)
        #expect(second.songId == 9002)
        #expect(second.album == nil)
        #expect(second.durationMs == 210_400)
        #expect(second.hasSyncedLyrics == false)
        #expect(second.prefetchedSyncedLyrics == nil)
        #expect(second.prefetchedPlainLyrics?.contains("仅纯文本第一行") == true)
    }

    @Test("搜索：提供 trackName + artistName 时使用 track_name 与 artist_name 参数")
    func searchByTrackAndArtistUsesStructuredParams() async throws {
        let recordedItems = LockedBox<[[URLQueryItem]]>([])
        LRCLibMockURLProtocol.setHandler { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            recordedItems.withLock { $0.append(components?.queryItems ?? []) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, Data(LRCLibFixtures.mixedSearchJSON.utf8))
        }

        let client = makeClient()
        _ = try await client.searchSongs(query: "忽略的拼接词", trackName: "星河纸船", artistName: "虚拟歌手甲")
        _ = try await client.searchSongs(trackName: "星河纸船", artistName: "虚拟歌手甲")
        _ = try await client.searchSongs(trackName: "星河纸船", artistName: "   ")

        let calls = recordedItems.withLock { $0 }
        #expect(calls.count == 3)
        #expect(calls[0] == [
            URLQueryItem(name: "track_name", value: "星河纸船"),
            URLQueryItem(name: "artist_name", value: "虚拟歌手甲")
        ])
        #expect(calls[1] == [
            URLQueryItem(name: "track_name", value: "星河纸船"),
            URLQueryItem(name: "artist_name", value: "虚拟歌手甲")
        ])
        #expect(calls[2] == [
            URLQueryItem(name: "track_name", value: "星河纸船")
        ])
    }

    @Test("搜索：全部被过滤、空数组归类 noResults；空白查询本地拒绝为 emptyQuery")
    func searchEmptyAndAllFilteredOutcomes() async {
        LRCLibMockURLProtocol.respond(json: "[]")
        await expectOnlineError(try await makeClient().searchSongs(query: "不存在的虚构曲")) {
            #expect($0 == .noResults)
        }

        let onlyInstrumental = #"[{"id":1,"trackName":"纯音乐","artistName":"乐团","instrumental":true}]"#
        LRCLibMockURLProtocol.respond(json: onlyInstrumental)
        await expectOnlineError(try await makeClient().searchSongs(query: "纯音乐")) {
            #expect($0 == .noResults)
        }

        LRCLibMockURLProtocol.setHandler(nil)
        await expectOnlineError(try await makeClient().searchSongs(query: "   ")) {
            #expect($0 == .emptyQuery)
        }
        await expectOnlineError(try await makeClient().searchSongs(trackName: "  ", artistName: "虚拟歌手")) {
            #expect($0 == .emptyQuery)
        }
    }

    @Test("拉取候选歌词：优先复用预取 syncedLyrics 与 plainLyrics，避免二次网络请求")
    func fetchLyricsForCandidateUsesPrefetchedLyricsWithoutNetwork() async throws {
        let hitCount = LockedBox(0)
        LRCLibMockURLProtocol.setHandler { _ in
            hitCount.withLock { $0 += 1 }
            throw URLError(.badURL)
        }

        let syncedCandidate = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 9001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.00]预取同步行",
            prefetchedPlainLyrics: "预取纯文本行"
        )
        let syncedPayload = try await makeClient().fetchLyrics(for: syncedCandidate)
        #expect(syncedPayload.source == .lrclib)
        #expect(syncedPayload.externalRef == "lrclib:track:9001")
        #expect(syncedPayload.originalLRC == "[00:01.00]预取同步行")
        #expect(syncedPayload.translatedLRC == nil)
        #expect(syncedPayload.isSynced)

        let plainCandidate = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 9002,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            hasSyncedLyrics: false,
            prefetchedSyncedLyrics: nil,
            prefetchedPlainLyrics: "  预取纯文本行  "
        )
        let plainPayload = try await makeClient().fetchLyrics(for: plainCandidate)
        #expect(plainPayload.originalLRC == "预取纯文本行")
        #expect(!plainPayload.isSynced)
        #expect(hitCount.withLock { $0 } == 0)

        let neteaseCandidate = OnlineLyricsCandidate(
            source: .netease,
            songId: 1001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"]
        )
        await expectOnlineError(try await makeClient().fetchLyrics(for: neteaseCandidate)) { error in
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际：\(error)")
                return
            }
        }
    }

    @Test("按 trackId 获取：路径 /api/get/<id>、优先 syncedLyrics、回退 plainLyrics 与错误映射")
    func fetchLyricsByTrackIdAndErrorMapping() async throws {
        let capturedPath = LockedBox<String?>(nil)
        LRCLibMockURLProtocol.setHandler { request in
            capturedPath.withLock { $0 = request.url?.path }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, Data(LRCLibFixtures.singleSyncedRecordJSON.utf8))
        }

        let synced = try await makeClient().fetchLyrics(trackId: 9101)
        #expect(capturedPath.withLock { $0 } == "/api/get/9101")
        #expect(synced.externalRef == "lrclib:track:9101")
        #expect(synced.isSynced)
        #expect(synced.originalLRC.contains("[00:02.00]晨风轻抚窗台"))

        // 候选无预取歌词时自动回退调用 /api/get/<songId>
        LRCLibMockURLProtocol.respond(json: LRCLibFixtures.singlePlainOnlyRecordJSON)
        let unprefetched = OnlineLyricsCandidate(source: .lrclib, songId: 9102, title: "晨风回声", artists: ["虚拟歌手丁"])
        let plain = try await makeClient().fetchLyrics(for: unprefetched)
        #expect(!plain.isSynced)
        #expect(plain.originalLRC.contains("无时间轴第一行"))

        // instrumental 无歌词归类 noLyrics
        LRCLibMockURLProtocol.respond(json: LRCLibFixtures.singleInstrumentalRecordJSON)
        await expectOnlineError(try await makeClient().fetchLyrics(trackId: 9103)) {
            #expect($0 == .noLyrics)
        }

        // HTTP 404 映射为 noLyrics
        LRCLibMockURLProtocol.respond(json: #"{"statusCode":404,"message":"Not found"}"#, status: 404)
        await expectOnlineError(try await makeClient().fetchLyrics(trackId: 9999)) {
            #expect($0 == .noLyrics)
        }

        // 其他非 200 状态归类 httpStatus
        LRCLibMockURLProtocol.respond(json: "{}", status: 503)
        await expectOnlineError(try await makeClient().fetchLyrics(trackId: 9101)) {
            #expect($0 == .httpStatus(503))
        }

        // 结构异常归类 apiChanged
        LRCLibMockURLProtocol.respond(json: #"{"unexpected":true}"#)
        await expectOnlineError(try await makeClient().fetchLyrics(trackId: 9101)) { error in
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际：\(error)")
                return
            }
        }
        await expectOnlineError(try await makeClient().searchSongs(query: "星河")) { error in
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际：\(error)")
                return
            }
        }

        // 网络失败归类 network
        LRCLibMockURLProtocol.failNetwork()
        await expectOnlineError(try await makeClient().fetchLyrics(trackId: 9101)) { error in
            guard case .network = error else {
                Issue.record("期望 network，实际：\(error)")
                return
            }
            #expect(error.userMessage.contains("网络"))
        }
    }

    @Test("隐私与请求头：默认会话禁用 Cookie，请求携带规范 User-Agent 且不带 Cookie")
    func defaultSessionDisablesCookiesAndSendsExpectedHeaders() async throws {
        let config = LRCLibLyricsClient.makeDefaultSession().configuration
        #expect(config.httpCookieStorage == nil)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.timeoutIntervalForRequest == 15)
        #expect(config.timeoutIntervalForResource == 30)

        let captured = LockedBox<URLRequest?>(nil)
        LRCLibMockURLProtocol.setHandler { request in
            captured.withLock { $0 = request }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (response, Data(LRCLibFixtures.singleSyncedRecordJSON.utf8))
        }

        _ = try await makeClient().fetchLyrics(trackId: 9101)
        let request = try #require(captured.withLock { $0 })
        #expect(
            request.value(forHTTPHeaderField: "User-Agent")
                == "ShinApple/1.0 (https://github.com/paintstar/apple-music-custom-lyric)"
        )
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.httpShouldHandleCookies == false)
    }

    @Test("礼貌限速：连续请求遵守最小间隔约束")
    func serialRateLimitingRespectsMinimumInterval() async throws {
        LRCLibMockURLProtocol.respond(json: LRCLibFixtures.singleSyncedRecordJSON)
        let client = makeClient(interval: 0.08)
        let clock = ContinuousClock()
        let start = clock.now
        _ = try await client.fetchLyrics(trackId: 9101)
        _ = try await client.fetchLyrics(trackId: 9101)
        let elapsed = clock.now - start
        #expect(elapsed >= .milliseconds(65))
    }
}
