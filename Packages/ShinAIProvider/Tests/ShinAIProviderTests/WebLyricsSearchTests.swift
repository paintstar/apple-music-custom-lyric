import Foundation
import Testing
@testable import ShinAIProvider

// 测试夹具全部为原创虚构歌词与虚构网页正文；HTTP 层经独立 URLProtocol 拦截，绝不访问真实网络。

final class MockWebLyricsURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    // swiftlint:disable:next static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool { true }
    // swiftlint:disable:next static_over_final_class
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = MockWebLyricsURLProtocol.handler else {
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

    static func makeClient(
        credentialStore: (any AICredentialStoring)? = nil
    ) -> OpenAICompatibleClient {
        let session = OpenAICompatibleClient.makeDefaultSession(
            protocolClasses: [MockWebLyricsURLProtocol.self]
        )
        return OpenAICompatibleClient(session: session, credentialStore: credentialStore)
    }

    static func jsonResponse(
        for request: URLRequest,
        object: Any,
        status: Int = 200
    ) throws -> (HTTPURLResponse, Data) {
        let data = try JSONSerialization.data(withJSONObject: object)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, data)
    }

    static func chatEnvelopeResponse(
        for request: URLRequest,
        content: String,
        model: String = "deepseek-chat"
    ) throws -> (HTTPURLResponse, Data) {
        let envelope: [String: Any] = [
            "model": model,
            "choices": [["message": ["role": "assistant", "content": content]]]
        ]
        return try jsonResponse(for: request, object: envelope)
    }
}

@Suite("WebLyricsSearchTests", .serialized)
struct WebLyricsSearchTests {

    func expectProviderError<T: Sendable>(
        _ expression: () async throws -> T,
        verify: (AIProviderError) -> Void
    ) async {
        do {
            _ = try await expression()
            Issue.record("期望抛出 AIProviderError，但成功返回")
        } catch let error as AIProviderError {
            verify(error)
        } catch {
            Issue.record("期望 AIProviderError，实际抛出：\(error)")
        }
    }

    @Test("Search API：按相关性排序、规范化 URL 去重、过滤不安全地址并截断超长 query 至 128 字符")
    func searchSortsDeduplicatesAndTruncatesQuery() async throws {
        var capturedURL: URL?
        var capturedAuth: String?
        var capturedCookiesDisabled = false
        var capturedPayload: [String: Any] = [:]

        MockWebLyricsURLProtocol.handler = { request in
            capturedURL = request.url
            capturedAuth = request.value(forHTTPHeaderField: "Authorization")
            capturedCookiesDisabled = !request.httpShouldHandleCookies
            let bodyData = MockAIURLProtocol.bodyData(from: request) ?? Data()
            capturedPayload = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

            let responseBody: [String: Any] = [
                "results": [
                    [
                        "rerank_score": 0.62,
                        "title": "纸船远航 歌词（低分重复）",
                        "url": "https://lyrics.example.test/song/paper-boat",
                        "snippet": "旧摘要",
                        "summary": "旧总结",
                        "content": ""
                    ],
                    [
                        "rerank_score": 0.91,
                        "title": "  纸船远航 - 完整歌词  ",
                        "url": "HTTPS://LYRICS.EXAMPLE.TEST/song/paper-boat#chorus",
                        "snippet": " 纸船驶向晨雾 ",
                        "summary": "收录双语纯文本歌词",
                        "content": ""
                    ],
                    [
                        "rerank_score": 0.84,
                        "title": "纸船远航 日中对照",
                        "url": "https://notes.example.test/tracks/108",
                        "snippet": "含原文与译文",
                        "summary": "虚构站点的原创歌词页",
                        "content": ""
                    ],
                    [
                        "rerank_score": 0.99,
                        "title": "不安全协议结果",
                        "url": "ftp://unsafe.example.test/lyrics.txt",
                        "snippet": "应被过滤",
                        "summary": "",
                        "content": ""
                    ]
                ]
            ]
            return try MockWebLyricsURLProtocol.jsonResponse(for: request, object: responseBody)
        }

        let longTitle = "星夜纸船\n" + String(repeating: "航", count: 140)
        let provider: any AIWebLyricsProviding = MockWebLyricsURLProtocol.makeClient()
        let results = try await provider.searchWebLyricsPages(
            title: longTitle,
            artist: "海风\t乐队",
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )

        #expect(capturedURL?.absoluteString == "https://api.deepseek.com/v1/tools/search")
        #expect(capturedAuth == "Bearer demo-key")
        #expect(capturedCookiesDisabled)
        #expect(capturedPayload["count"] as? Int == 8)
        #expect(capturedPayload["need_content"] as? Bool == false)

        let query = try #require(capturedPayload["query"] as? String)
        #expect(!query.contains("\n"))
        #expect(!query.contains("\t"))
        #expect(query.count <= 128)
        #expect(query.unicodeScalars.count <= 128)
        #expect(query.hasSuffix("lyrics 歌词"))

        #expect(results.count == 2)
        #expect(results[0].rerankScore == 0.91)
        #expect(results[0].title == "纸船远航 - 完整歌词")
        #expect(results[0].host == "lyrics.example.test")
        #expect(results[0].id == results[0].url)
        #expect(results[1].rerankScore == 0.84)
        #expect(results[1].host == "notes.example.test")
    }

    @Test("非 DeepSeek 预设（OpenAI、Ollama、硅基流动、OpenRouter 与非 DeepSeek 自定义端点）本地拒绝调用")
    func rejectsUnsupportedPresetsBeforeNetwork() async {
        var requestCount = 0
        MockWebLyricsURLProtocol.handler = { request in
            requestCount += 1
            return try MockWebLyricsURLProtocol.jsonResponse(for: request, object: ["results": []])
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let sampleResult = AIWebLyricsSearchResult(
            title: "纸船远航",
            url: "https://lyrics.example.test/song/1",
            host: "lyrics.example.test"
        )
        let unsupportedConfigs = [
            AIConfiguration(preset: .openAI),
            AIConfiguration(preset: .ollamaLocal),
            AIConfiguration(preset: .siliconFlow),
            AIConfiguration(preset: .openRouter),
            AIConfiguration(preset: .custom, baseURLString: "https://other.example.test/v1", modelName: "m")
        ]

        for config in unsupportedConfigs {
            await expectProviderError {
                try await client.searchWebLyricsPages(
                    title: "纸船远航",
                    artist: "海风乐队",
                    configuration: config,
                    apiKey: "demo-key"
                )
            } verify: { error in
                guard case .invalidConfiguration = error else {
                    Issue.record("期望 invalidConfiguration，实际：\(error)")
                    return
                }
                #expect(error.userMessage.contains("DeepSeek"))
            }

            await expectProviderError {
                try await client.fetchAndCleanWebLyrics(
                    from: sampleResult,
                    songTitle: "纸船远航",
                    artist: "海风乐队",
                    configuration: config,
                    apiKey: "demo-key"
                )
            } verify: { error in
                guard case .invalidConfiguration = error else {
                    Issue.record("期望 invalidConfiguration，实际：\(error)")
                    return
                }
                #expect(error.userMessage.contains("DeepSeek"))
            }
        }
        #expect(requestCount == 0)
    }

    @Test("两步流程（双语）：Fetch Markdown → Chat Completions 清洗拆分双语并保留 warnings")
    func fetchAndCleanBilingualFlow() async throws {
        let fetchedMarkdown = """
        # 菜单 | 首页 | 推荐歌单
        ## 纸船远航 - 海风乐队
        青い紙舟が霧を渡る
        蓝色的纸船渡过晨雾
        灯台の光が港を照らす
        灯塔的微光照亮港口
        ---
        分享按钮 | 版权页脚 | 热门评论
        """
        let bilingualReply = """
        {
          "hasLyrics": true,
          "originalText": "青い紙舟が霧を渡る\\n灯台の光が港を照らす",
          "translatedText": "蓝色的纸船渡过晨雾\\n灯塔的微光照亮港口",
          "warnings": ["网页仅包含主歌片段"],
          "reason": null
        }
        """

        var capturedPaths: [String] = []
        var allCookiesDisabled = true
        MockWebLyricsURLProtocol.handler = { request in
            capturedPaths.append(request.url?.path ?? "")
            allCookiesDisabled = allCookiesDisabled && !request.httpShouldHandleCookies
            if request.url?.path == "/v1/tools/fetch" {
                let bodyData = MockAIURLProtocol.bodyData(from: request) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                #expect(json["url"] as? String == "https://lyrics.example.test/song/paper-boat")
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "纸船远航 - 虚构歌词站", "content": fetchedMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: bilingualReply)
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "搜索列表标题",
            url: "https://lyrics.example.test/song/paper-boat",
            host: "lyrics.example.test"
        )
        let bilingual = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: "海风乐队",
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )

        #expect(capturedPaths == ["/v1/tools/fetch", "/v1/chat/completions"])
        #expect(allCookiesDisabled)
        #expect(bilingual.originalText == "青い紙舟が霧を渡る\n灯台の光が港を照らす")
        #expect(bilingual.translatedText == "蓝色的纸船渡过晨雾\n灯塔的微光照亮港口")
        #expect(bilingual.sourceTitle == "纸船远航 - 虚构歌词站")
        #expect(bilingual.sourceURL == "https://lyrics.example.test/song/paper-boat")
        #expect(bilingual.warnings == ["网页仅包含主歌片段"])
    }

    @Test("两步流程（单语）：网页不含译文时 translatedText 返回 nil 且不主动翻译")
    func fetchAndCleanMonolingualFlow() async throws {
        let fetchedMarkdown = "原创单语歌词页正文：\n青い紙舟が霧を渡る\n灯台の光が港を照らす\n静かな港で夜が明ける"
        let monolingualReply = """
        {
          "hasLyrics": true,
          "originalText": "青い紙舟が霧を渡る\\n灯台の光が港を照らす",
          "translatedText": null,
          "warnings": [],
          "reason": null
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "单语歌词页", "content": fetchedMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: monolingualReply)
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "搜索列表标题",
            url: "https://lyrics.example.test/song/mono",
            host: "lyrics.example.test"
        )
        let monolingual = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: nil,
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )

        #expect(monolingual.originalText == "青い紙舟が霧を渡る\n灯台の光が港を照らす")
        #expect(monolingual.translatedText == nil)
        #expect(monolingual.sourceTitle == "单语歌词页")
        #expect(monolingual.warnings.isEmpty)
    }
}
