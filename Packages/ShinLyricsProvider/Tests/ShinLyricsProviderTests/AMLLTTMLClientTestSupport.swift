import Foundation
import Testing
@testable import ShinLyricsProvider

// AMLL TTML DB 测试拦截器、原创虚构夹具以及质量检测/打分隔离测试。
// 全部离线运行，不含外部 URL 字面量，ETag 为短虚构值。

final class AMLLLockedBox<Value>: @unchecked Sendable {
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

enum AMLLMockResponse: Sendable {
    case data(Data, status: Int = 200, headers: [String: String] = [:])
    case redirect(to: URL, status: Int = 302)
    case error(any Error)

    static func text(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> Self {
        .data(Data(text.utf8), status: status, headers: headers)
    }
}

final class AMLLMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerBox = AMLLLockedBox<(@Sendable (URLRequest) -> AMLLMockResponse)?>(nil)
    private let stoppedBox = AMLLLockedBox(false)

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
        case let .data(body, status, headers):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target, status):
            let redirectResponse = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var nextRequest = URLRequest(url: target)
            nextRequest.setValue("sid=forbidden", forHTTPHeaderField: "Cookie")
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: redirectResponse)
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

    static func setHandler(_ handler: (@Sendable (URLRequest) -> AMLLMockResponse)?) {
        handlerBox.withLock { $0 = handler }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.protocolClasses = [AMLLMockURLProtocol.self]
        return URLSession(configuration: config)
    }
}

enum AMLLTestFixtures {

    /// 构造单行 JSONL 索引项，保持测试夹具行宽整洁可读。
    private static func jsonLine(file: String, metadata: [[Any]]) -> String {
        let object: [String: Any] = [
            "metadata": metadata,
            "rawLyricFile": file
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// 原创虚构索引：含历史修订覆盖、同文件名重复、未知脏键、无 NCM ID 曲目与多语言别名。
    static func sampleIndexJSONL(oversizedAlbumValue: String? = nil) -> String {
        let albumText = oversizedAlbumValue ?? "虚构夜航集"
        let lines: [String] = [
            // 旧修订（会被下方同 ncmMusicId=5001 的新修订倒序覆盖）
            jsonLine(file: "1700000001-10-old1.ttml", metadata: [
                ["musicName", ["星河纸船（旧修订）"]],
                ["artists", ["虚拟歌手甲"]],
                ["ncmMusicId", ["5001"]],
                ["amMusicId", ["am-5001"]],
                ["dirtyCustomKey", ["discard-me"]]
            ]),
            // 同文件名旧记录（会被后一条同 rawLyricFile 覆盖）
            jsonLine(file: "1700000002-11-same.ttml", metadata: [
                ["musicName", ["无ID旧标题"]],
                ["artists", ["虚拟歌手丙"]]
            ]),
            // 同文件名新记录
            jsonLine(file: "1700000002-11-same.ttml", metadata: [
                ["musicName", ["无ID新标题", "Untracked Dawn"]],
                ["artists", ["虚拟歌手丙"]],
                ["album", ["虚构独立盘"]]
            ]),
            // 多 NCM ID 旧记录：5001 被覆盖，但 5002 保留归属
            jsonLine(file: "1700000003-12-part.ttml", metadata: [
                ["musicName", ["星河纸船（合辑版）"]],
                ["artists", ["虚拟歌手甲"]],
                ["ncmMusicId", ["5001", "5002"]]
            ]),
            // 5001 的最新修订（含多语言别名与超长专辑字段测试位）
            jsonLine(file: "1700000004-13-new1.ttml", metadata: [
                ["musicName", ["星河纸船", "Starlight Paper Boat", "ホシガワ"]],
                ["artists", ["虚拟歌手甲", "青木ハル"]],
                ["album", [albumText]],
                ["ncmMusicId", ["5001"]],
                ["qqMusicId", ["qq-5001"]],
                ["spotifyId", ["sp-5001"]],
                ["weirdExtra", ["ignored-value"]]
            ]),
            // 仅含 Apple Music ID 的日文曲目
            jsonLine(file: "1700000005-14-jp01.ttml", metadata: [
                ["musicName", ["夜の港", "Night Harbor"]],
                ["artists", ["白川夏"]],
                ["album", ["港湾素描"]],
                ["amMusicId", ["am-8008"]]
            ]),
            // 非法路径穿越记录（解析阶段直接忽略）
            jsonLine(file: "../escape.ttml", metadata: [
                ["musicName", ["恶意路径条目"]]
            ])
        ]
        return lines.joined(separator: "\n")
    }

    /// 最小无 URL 命名空间 TTML（含逐字 span、内置译文与内置罗马音，验证不误伤罗马音检测）。
    static let minimalJapaneseTTML = #"""
    <tt>
      <head>
        <metadata>
          <amll:meta key="musicName" value="夜の港"/>
        </metadata>
      </head>
      <body>
        <div>
          <p begin="0:01.000" end="0:04.500" ttm:agent="v1" itunes:key="L1">
            <span begin="0:01.000" end="0:02.000">夜の</span>
            <span begin="0:02.000" end="0:03.200">港に</span>
            <span begin="0:03.200" end="0:04.500">風が吹く</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">夜晚的港口微风吹拂</span>
            <span ttm:role="x-roman" xml:lang="ja-Latn">yoru no minato ni kaze ga fuku</span>
          </p>
          <p begin="0:05.000" end="0:08.500" ttm:agent="v1" itunes:key="L2">
            <span begin="0:05.000" end="0:06.800">静かな波に</span>
            <span begin="0:06.800" end="0:08.500">星が揺れる</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">宁静波浪间星光摇曳</span>
            <span ttm:role="x-roman" xml:lang="ja-Latn">shizuka na nami ni hoshi ga yureru</span>
          </p>
        </div>
      </body>
    </tt>
    """#

    /// 正文为纯日语罗马音的最小 TTML，验证清洗后仍能准确检出疑似罗马音。
    static let minimalRomajiTTML = #"""
    <tt>
      <body>
        <div>
          <p begin="0:01.000" end="0:04.000">
            <span begin="0:01.000" end="0:02.500">Kimi no koto</span>
            <span begin="0:02.500" end="0:04.000">zutto omotte iru</span>
          </p>
          <p begin="0:05.000" end="0:08.000">
            <span begin="0:05.000" end="0:06.500">Yoru no sora ni</span>
            <span begin="0:06.500" end="0:08.000">kaze ga fuku</span>
          </p>
          <p begin="0:09.000" end="0:12.000">
            <span begin="0:09.000" end="0:10.500">Namida wa mou</span>
            <span begin="0:10.500" end="0:12.000">misenai yo</span>
          </p>
        </div>
      </body>
    </tt>
    """#
}

@Suite("AMLLQualityAndRanker")
struct AMLLQualityAndRankerTests {

    @Test("质量检查器对 TTML 与 YRC 零误伤，同时仍能识别真正为罗马音的正文")
    func qualityInspectorHandlesTTMLAndYRCWithoutFalsePositives() {
        // 1. 含 XML 标签与内置 x-roman 的真日文 TTML 不得误判为罗马音
        let ttmlLines = LyricsTextQualityInspector.extractCleanedLines(
            from: AMLLTestFixtures.minimalJapaneseTTML,
            format: .ttml
        )
        #expect(ttmlLines == ["夜の港に風が吹く", "静かな波に星が揺れる"])
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(
            AMLLTestFixtures.minimalJapaneseTTML,
            format: .ttml
        ))
        // 不显式传 format 时自动剥离同样零误伤
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(AMLLTestFixtures.minimalJapaneseTTML))

        // 2. 正文真正是罗马音的 TTML 仍可准确检出
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(
            AMLLTestFixtures.minimalRomajiTTML,
            format: .ttml
        ))

        // 3. 含 JSON 制作人行与 (ms,dur,0) 标签的真日文 YRC 不误判为罗马音
        let genuineJapaneseYRC = #"""
        {"t":0,"c":[{"tx":"作词: "},{"tx":"青木春"}]}
        {"t":500,"c":[{"tx":"作曲: "},{"tx":"白川夏"}]}
        [1000,3000](1000,500,0)夜(1500,500,0)の(2000,1000,0)港(3000,1000,0)に
        [5000,3000](5000,800,0)風(5800,600,0)が(6400,1600,0)吹く
        """#
        let yrcLines = LyricsTextQualityInspector.extractCleanedLines(from: genuineJapaneseYRC, format: .yrc)
        #expect(yrcLines == ["夜の港に", "風が吹く"])
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(genuineJapaneseYRC, format: .yrc))
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(genuineJapaneseYRC))

        // 4. 含中文 JSON 制作人行的纯罗马音 YRC 仍能准确检出（制作人汉字不干扰正文判定）
        let romajiYRC = [
            #"{"t":0,"c":[{"tx":"作词：青木春 作曲：白川夏 编曲：森田秋"}]}"#,
            "[1000,3000](1000,400,0)Kimi (1400,400,0)no (1800,400,0)koto (2200,800,0)zutto (3000,1000,0)omotte iru",
            "[5000,3000](5000,400,0)Yoru (5400,400,0)no (5800,400,0)sora (6200,400,0)ni (6600,600,0)kaze ga fuku",
            "[9000,3000](9000,600,0)Namida (9600,400,0)wa (10000,600,0)mou (10600,800,0)misenai (11400,600,0)yo"
        ].joined(separator: "\n")
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiYRC, format: .yrc))
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiYRC))
    }

    @Test("打分器严格隔离 AMLL：无论是否带时长，AMLL 候选绝不进入 isAutoHighEligible")
    func rankerBlocksAMLLFromAutoHighEligibility() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 234_000)

        let amllNoDuration = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 5001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: nil,
            hasSyncedLyrics: true,
            providerItemKey: "1700000004-13-new1.ttml",
            matchedNeteaseSongIds: [5001],
            hasWordSyncedLyrics: true
        )
        let noDurationScore = LyricsMatchRanker.score(candidate: amllNoDuration, query: query)
        #expect(noDurationScore.titleExact)
        #expect(noDurationScore.artistExact)
        #expect(noDurationScore.totalScore == 80)
        #expect(!noDurationScore.isAutoHighEligible)
        #expect(noDurationScore.confidence == .medium)

        // 即便人工填入了精确时长，AMLL 候选依然与自动获取彻底隔离
        let amllWithDuration = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 5001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 234_000,
            hasSyncedLyrics: true,
            providerItemKey: "1700000004-13-new1.ttml",
            matchedNeteaseSongIds: [5001],
            hasWordSyncedLyrics: true
        )
        let withDurationScore = LyricsMatchRanker.score(candidate: amllWithDuration, query: query)
        #expect(withDurationScore.totalScore == 100)
        #expect(!withDurationScore.isAutoHighEligible)
        #expect(withDurationScore.confidence == .medium)

        // 同分排序优先级：AMLL 逐字库 > 网易云 > LRCLIB
        let netease = OnlineLyricsCandidate(
            source: .netease,
            songId: 5001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: nil
        )
        let lrclib = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 9001,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: nil,
            hasSyncedLyrics: true
        )
        let ranked = LyricsMatchRanker.rankOnline(
            candidates: [lrclib, amllNoDuration, netease],
            query: LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: nil)
        )
        #expect(ranked.map(\.candidate.source) == [.amllTtmlDb, .netease, .lrclib])
    }
}
