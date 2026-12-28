import Foundation
import Testing
@testable import ShinLyricsProvider

// LRCLIB 客户端安全与健壮性专项单测：
// 覆盖脏 syncedLyrics 降级、instrumental 强制跳过、时长 24h 上限、
// 并发重入限速槽位预约、CancellationError 传播以及同源重定向防护。

private final class HardeningBox<Value>: @unchecked Sendable {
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

private enum MockOutcome: Sendable {
    case json(String, status: Int = 200)
    case redirect(to: URL, status: Int = 302)
    case error(any Error)
}

private final class LRCLibHardeningMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerBox = HardeningBox<(@Sendable (URLRequest) -> MockOutcome)?>(nil)
    private let stoppedBox = HardeningBox(false)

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
        switch handler(request) {
        case let .json(body, status):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target, status):
            let redirectResponse = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var nextRequest = URLRequest(url: target)
            nextRequest.setValue("session=forbidden", forHTTPHeaderField: "Cookie")
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: redirectResponse)
            // 若重定向被 delegate 放行，CFNetwork 会立即调用 stopLoading()；
            // 若被 delegate 拒绝（返回 nil），等待决策完成后再按最终 3xx 响应交付。
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                guard let self, !self.stoppedBox.withLock({ $0 }) else { return }
                self.client?.urlProtocol(self, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        case let .error(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stoppedBox.withLock { $0 = true }
    }

    static func setHandler(_ handler: (@Sendable (URLRequest) -> MockOutcome)?) {
        handlerBox.withLock { $0 = handler }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.protocolClasses = [LRCLibHardeningMockURLProtocol.self]
        return URLSession(configuration: config)
    }
}

@Suite("LRCLibLyricsClientHardening", .serialized)
struct LRCLibLyricsClientHardeningTests {

    private func makeClient(interval: TimeInterval = 0) -> LRCLibLyricsClient {
        LRCLibLyricsClient(session: LRCLibHardeningMockURLProtocol.makeSession(), minimumRequestInterval: interval)
    }

    private func makeURL(scheme: String, host: String, port: Int? = nil, path: String = "/api/get/1") -> URL {
        let portSegment = port.map { ":\($0)" } ?? ""
        return URL(string: "\(scheme)://\(host)\(portSegment)\(path)")!
    }

    @Test("脏 syncedLyrics 不含合法时间标签时降级为纯文本（hasSyncedLyrics=false, isSynced=false）")
    func dirtySyncedLyricsDowngradesToPlainTextAcrossAllPaths() async throws {
        let dirtySearchJSON = #"""
        [
          {
            "id": 9201,
            "trackName": "脏同步有纯词回退",
            "artistName": "虚拟歌手甲",
            "duration": 200.0,
            "instrumental": false,
            "syncedLyrics": "没有时间轴的脏同步文本",
            "plainLyrics": "规范纯文本内容"
          },
          {
            "id": 9202,
            "trackName": "非法秒数无纯词回退",
            "artistName": "虚拟歌手乙",
            "duration": 200.0,
            "instrumental": false,
            "syncedLyrics": "[00:60.00]秒数越界文本",
            "plainLyrics": null
          }
        ]
        """#
        LRCLibHardeningMockURLProtocol.setHandler { _ in .json(dirtySearchJSON) }

        let client = makeClient()
        let candidates = try await client.searchSongs(query: "脏同步")
        #expect(candidates.count == 2)

        let first = try #require(candidates.first)
        #expect(first.hasSyncedLyrics == false)
        #expect(first.prefetchedSyncedLyrics == nil)
        #expect(first.prefetchedPlainLyrics == "规范纯文本内容")

        let second = try #require(candidates.last)
        #expect(second.hasSyncedLyrics == false)
        #expect(second.prefetchedSyncedLyrics == nil)
        #expect(second.prefetchedPlainLyrics == "[00:60.00]秒数越界文本")

        // 手动构造脏 prefetchedSyncedLyrics 候选走 fetchLyrics(for:) 同样降级且不发网
        let hitCount = HardeningBox(0)
        LRCLibHardeningMockURLProtocol.setHandler { _ in
            hitCount.withLock { $0 += 1 }
            return .error(URLError(.badURL))
        }
        let dirtyPrefetched = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 9203,
            title: "脏预取",
            artists: ["虚拟歌手丙"],
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "无标签脏同步串",
            prefetchedPlainLyrics: nil
        )
        let prefetchedPayload = try await client.fetchLyrics(for: dirtyPrefetched)
        #expect(!prefetchedPayload.isSynced)
        #expect(prefetchedPayload.originalLRC == "无标签脏同步串")
        #expect(hitCount.withLock { $0 } == 0)

        // 按 trackId 拉取时脏 syncedLyrics 也降级为 isSynced == false
        let dirtyDetailJSON = #"""
        {
          "id": 9204,
          "trackName": "详情脏同步",
          "artistName": "虚拟歌手丁",
          "instrumental": false,
          "syncedLyrics": "[ti:虚构标题]\n纯文本无时间戳",
          "plainLyrics": null
        }
        """#
        LRCLibHardeningMockURLProtocol.setHandler { _ in .json(dirtyDetailJSON) }
        let detailPayload = try await client.fetchLyrics(trackId: 9204)
        #expect(!detailPayload.isSynced)
        #expect(detailPayload.originalLRC == "[ti:虚构标题]\n纯文本无时间戳")
    }

    @Test("instrumental=true 直接过滤占位文本，且时长上限为 86400 秒（24 小时）")
    func instrumentalFilteredAndMaxDuration() async throws {
        let searchJSON = #"""
        [
          {
            "id": 9301,
            "trackName": "带占位文本的纯音乐",
            "artistName": "虚拟乐团",
            "duration": 180.0,
            "instrumental": true,
            "syncedLyrics": "[00:01.00]Instrumental placeholder",
            "plainLyrics": "Instrumental placeholder"
          },
          {
            "id": 9302,
            "trackName": "边界24小时曲",
            "artistName": "虚拟歌手",
            "duration": 86400.0,
            "instrumental": false,
            "syncedLyrics": "[00:01.00]合法边界行"
          },
          {
            "id": 9303,
            "trackName": "超过24小时异常时长曲",
            "artistName": "虚拟歌手",
            "duration": 86401.0,
            "instrumental": false,
            "syncedLyrics": "[00:01.00]超限时长应置空"
          }
        ]
        """#
        LRCLibHardeningMockURLProtocol.setHandler { _ in .json(searchJSON) }

        let client = makeClient()
        let candidates = try await client.searchSongs(query: "边界测试")
        #expect(candidates.map(\.songId) == [9302, 9303])
        #expect(candidates[0].durationMs == 86_400_000)
        #expect(candidates[1].durationMs == nil)

        // 详情接口 instrumental=true 即使带占位歌词也抛出 noLyrics
        let detailJSON = #"""
        {
          "id": 9301,
          "trackName": "带占位文本的纯音乐",
          "artistName": "虚拟乐团",
          "instrumental": true,
          "syncedLyrics": "[00:01.00]占位文本"
        }
        """#
        LRCLibHardeningMockURLProtocol.setHandler { _ in .json(detailJSON) }
        do {
            _ = try await client.fetchLyrics(trackId: 9301)
            Issue.record("期望 instrumental=true 抛出 OnlineLyricsError.noLyrics")
        } catch let error as OnlineLyricsError {
            #expect(error == .noLyrics)
        }
    }

    @Test("并发重入限速：提前预约槽位避免多任务同刻放行，并正确传播 CancellationError")
    func concurrentRateLimitReservesSlotsAndPropagatesCancellation() async throws {
        let singleJSON = #"{"id":9401,"trackName":"限速曲","artistName":"歌手","syncedLyrics":"[00:01.00]行"}"#
        let clock = ContinuousClock()
        let timestamps = HardeningBox<[ContinuousClock.Instant]>([])
        LRCLibHardeningMockURLProtocol.setHandler { _ in
            timestamps.withLock { $0.append(clock.now) }
            return .json(singleJSON)
        }

        let client = makeClient(interval: 0.08)
        try await withThrowingTaskGroup(of: OnlineLyricsPayload.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await client.fetchLyrics(trackId: 9401)
                }
            }
            for try await _ in group {}
        }

        let recorded = timestamps.withLock { $0 }
        #expect(recorded.count == 3)
        // 3 个并发调用间隔应约为 0ms / 80ms / 160ms，总跨度应 >= 130ms。
        let totalSpan = recorded[2] - recorded[0]
        #expect(totalSpan >= .milliseconds(130))

        // 在限速等待期间取消任务：必须抛出 CancellationError 而非 OnlineLyricsError.network
        let slowClient = makeClient(interval: 5.0)
        _ = try await slowClient.fetchLyrics(trackId: 9401)
        let pendingTask = Task {
            try await slowClient.fetchLyrics(trackId: 9401)
        }
        try await Task.sleep(for: .milliseconds(30))
        pendingTask.cancel()
        do {
            _ = try await pendingTask.value
            Issue.record("期望在限速休眠期间被取消并抛出 CancellationError")
        } catch is CancellationError {
            // 预期结果
        } catch {
            Issue.record("期望 CancellationError，实际：\(error)")
        }

        // 网络层返回 URLError(.cancelled) 时同样直接抛出 CancellationError
        LRCLibHardeningMockURLProtocol.setHandler { _ in .error(URLError(.cancelled)) }
        do {
            _ = try await makeClient().fetchLyrics(trackId: 9401)
            Issue.record("期望 URLError.cancelled 映射为 CancellationError")
        } catch is CancellationError {
            // 预期结果
        } catch {
            Issue.record("期望 CancellationError，实际：\(error)")
        }
    }

    @Test("同源重定向代理：仅放行 https://lrclib.net 且禁用 Cookie，阻断第三方与降级重定向")
    func redirectDelegateAllowsOnlySameOriginHTTPSAndBlocksThirdParty() async throws {
        // 默认会话已挂载同源重定向代理
        #expect(LRCLibLyricsClient.makeDefaultSession().delegate is LRCLibSameOriginRedirectDelegate)

        // 合法同源 HTTPS（默认端口与显式 443）放行且剥离 Cookie
        let allowedTargets = [
            makeURL(scheme: "https", host: LRCLibLyricsClient.apiHost, port: nil, path: "/api/get/9501"),
            makeURL(scheme: "https", host: LRCLibLyricsClient.apiHost, port: 443, path: "/api/search")
        ]
        for url in allowedTargets {
            var req = URLRequest(url: url)
            req.httpShouldHandleCookies = true
            req.setValue("sid=leak", forHTTPHeaderField: "Cookie")
            let sanitized = try #require(LRCLibSameOriginRedirectDelegate.allowedRedirectRequest(from: req))
            #expect(sanitized.httpShouldHandleCookies == false)
            #expect(sanitized.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(sanitized.value(forHTTPHeaderField: "User-Agent") == LRCLibLyricsClient.userAgent)
        }

        // 拒绝 HTTP 降级、第三方域名、子域名、非 443 端口
        let blockedURLs: [URL] = [
            makeURL(scheme: "http", host: LRCLibLyricsClient.apiHost),
            makeURL(scheme: "https", host: "third-party.invalid"),
            makeURL(scheme: "https", host: "sub.\(LRCLibLyricsClient.apiHost)"),
            makeURL(scheme: "https", host: LRCLibLyricsClient.apiHost, port: 8443)
        ]
        for url in blockedURLs {
            let req = URLRequest(url: url)
            #expect(LRCLibSameOriginRedirectDelegate.allowedRedirectRequest(from: req) == nil)
        }

        // 端到端：第三方 302 重定向被拦截，第三方 host 不会收到请求，客户端按 httpStatus(302) 失败
        let thirdPartyURL = makeURL(scheme: "https", host: "third-party.invalid", path: "/steal")
        let seenHosts = HardeningBox<[String]>([])
        LRCLibHardeningMockURLProtocol.setHandler { request in
            seenHosts.withLock { $0.append(request.url?.host ?? "") }
            return .redirect(to: thirdPartyURL, status: 302)
        }
        do {
            _ = try await makeClient().fetchLyrics(trackId: 9501)
            Issue.record("期望跨站 302 重定向被阻断并抛出 httpStatus(302)")
        } catch let error as OnlineLyricsError {
            #expect(error == .httpStatus(302))
        }
        #expect(seenHosts.withLock { $0 } == [LRCLibLyricsClient.apiHost])

        // 端到端：同源 https://lrclib.net 302 重定向放行且自动剥离 Cookie，最终成功取回歌词
        let sameOriginRedirectURL = makeURL(scheme: "https", host: LRCLibLyricsClient.apiHost, path: "/api/get/9502")
        let redirectedCookieHeader = HardeningBox<String?>(nil)
        let redirectedShouldHandleCookies = HardeningBox<Bool?>(nil)
        let secondHopJSON = #"{"id":9502,"trackName":"同源跳转曲","artistName":"歌手","syncedLyrics":"[00:01.00]跳转成功"}"#
        LRCLibHardeningMockURLProtocol.setHandler { request in
            if request.url?.path == "/api/get/9501" {
                return .redirect(to: sameOriginRedirectURL, status: 302)
            }
            redirectedCookieHeader.withLock { $0 = request.value(forHTTPHeaderField: "Cookie") }
            redirectedShouldHandleCookies.withLock { $0 = request.httpShouldHandleCookies }
            return .json(secondHopJSON)
        }
        let payload = try await makeClient().fetchLyrics(trackId: 9501)
        #expect(payload.externalRef == "lrclib:track:9502")
        #expect(payload.isSynced)
        #expect(redirectedCookieHeader.withLock { $0 } == nil)
        #expect(redirectedShouldHandleCookies.withLock { $0 } == false)
    }

    @Test("默认会话：显式禁用 Cookie、URLCache 与凭据存储")
    func defaultSessionDisablesCookiesCacheAndCredentialStorage() {
        let session = LRCLibLyricsClient.makeDefaultSession()
        let config = session.configuration
        #expect(config.httpCookieStorage == nil)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.urlCache == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.timeoutIntervalForRequest == 15)
        #expect(config.timeoutIntervalForResource == 30)
        #expect(session.delegate is LRCLibSameOriginRedirectDelegate)
    }
}
