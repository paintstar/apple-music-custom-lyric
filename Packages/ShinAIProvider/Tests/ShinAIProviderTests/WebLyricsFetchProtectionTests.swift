import Foundation
import Testing
@testable import ShinAIProvider

// 网页歌词防幻觉拦截、时间戳保护、正文截断与 HTTP 错误映射测试。

extension WebLyricsSearchTests {

    @Test("Fetch 返回空正文或过短反爬提示时直接拦截，绝不发起第二次 Chat Completions 请求")
    func emptyOrShortFetchContentStopsBeforeChat() async {
        let candidate = AIWebLyricsSearchResult(
            title: "被拦截页面",
            url: "https://lyrics.example.test/blocked",
            host: "lyrics.example.test"
        )
        let client = MockWebLyricsURLProtocol.makeClient()

        for shortContent in ["", "   \n\t  ", "Access Denied"] {
            var paths: [String] = []
            MockWebLyricsURLProtocol.handler = { request in
                paths.append(request.url?.path ?? "")
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "拦截页", "content": shortContent]
                )
            }

            await expectProviderError {
                try await client.fetchAndCleanWebLyrics(
                    from: candidate,
                    songTitle: "纸船远航",
                    artist: "海风乐队",
                    configuration: AIConfiguration(preset: .deepSeek),
                    apiKey: "demo-key"
                )
            } verify: { error in
                guard case let .emptyResult(detail) = error else {
                    Issue.record("期望 emptyResult，实际：\(error)")
                    return
                }
                #expect(detail.contains("目标网页未返回有效正文内容"))
            }
            #expect(paths == ["/v1/tools/fetch"])
        }
    }

    @Test("模型判定 hasLyrics == false 时抛出清晰 emptyResult 并透出 reason")
    func hasLyricsFalseSurfacesReason() async {
        let nonLyricMarkdown = "这是一篇关于虚构乐队专辑封面设计与录音室幕后故事的长篇乐评文章，全文不包含任何歌词段落。"
        let reply = """
        {
          "hasLyrics": false,
          "originalText": "",
          "translatedText": null,
          "warnings": [],
          "reason": "该页面仅为专辑乐评，不含目标歌曲歌词。"
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "专辑乐评", "content": nonLyricMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: reply)
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "专辑乐评",
            url: "https://review.example.test/post/9",
            host: "review.example.test"
        )
        await expectProviderError {
            try await client.fetchAndCleanWebLyrics(
                from: candidate,
                songTitle: "纸船远航",
                artist: "海风乐队",
                configuration: AIConfiguration(preset: .deepSeek),
                apiKey: "demo-key"
            )
        } verify: { error in
            guard case let .emptyResult(detail) = error else {
                Issue.record("期望 emptyResult，实际：\(error)")
                return
            }
            #expect(detail == "该页面仅为专辑乐评，不含目标歌曲歌词。")
        }
    }

    @Test("防幻觉检查：源网页无时间戳时剥离模型捏造的时间标签并记录告警，源网页自带时间戳时保留")
    func fabricatedTimestampProtection() async throws {
        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "歌词页",
            url: "https://lyrics.example.test/song/ts",
            host: "lyrics.example.test"
        )

        let plainMarkdown = "原创歌词正文页面内容如下：\n纸船驶向晨雾\n灯塔照亮港口\n远风吹散云层"
        let fabricatedReply = """
        {
          "hasLyrics": true,
          "originalText": "[00:01.00] 纸船驶向晨雾\\n[00:05.20] 灯塔照亮港口",
          "translatedText": null,
          "warnings": [],
          "reason": null
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "纯文本页", "content": plainMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: fabricatedReply)
        }
        let sanitized = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: nil,
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )
        #expect(sanitized.originalText == "纸船驶向晨雾\n灯塔照亮港口")
        #expect(sanitized.warnings.contains { $0.contains("时间标签") })

        let lrcMarkdown = "原创带时间戳歌词页：\n[00:12.34] 纸船驶向晨雾\n[00:18.00] 灯塔照亮港口"
        let preservedReply = """
        {
          "hasLyrics": true,
          "originalText": "[00:12.34] 纸船驶向晨雾\\n[00:18.00] 灯塔照亮港口",
          "translatedText": null,
          "warnings": [],
          "reason": null
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "带时间轴页", "content": lrcMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: preservedReply)
        }
        let preserved = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: nil,
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )
        #expect(preserved.originalText == "[00:12.34] 纸船驶向晨雾\n[00:18.00] 灯塔照亮港口")
        #expect(preserved.warnings.isEmpty)
    }

    @Test("回归：网页中含普通时长 [03:45] 或发帖时间 [12:30] 不得绕过检测，且剥离 3 位分钟伪造标签")
    func nonLeadingTimestampsDoNotBypassAndStripsThreeDigitMinutes() async throws {
        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "含时长与评论时间的歌词页",
            url: "https://lyrics.example.test/song/meta-time",
            host: "lyrics.example.test"
        )
        let markdownWithInlineTimes = """
        歌曲信息：纸船远航 · 曲目时长 [03:45]
        [04:10] 单行元数据说明（不足两行行首 LRC）
        纸船驶向晨雾
        尾声驶入深海
        热评：海风听众 发表于 [12:30]
        """
        let fabricatedReply = """
        {
          "hasLyrics": true,
          "originalText": "[00:01.00] 纸船驶向晨雾\\n[105:00.00] 尾声驶入深海",
          "translatedText": "[00:01.00] 蓝纸船驶过雾气\\n[105:00.00] 尾声沉入夜海",
          "warnings": [],
          "reason": null
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "纯文本歌词页", "content": markdownWithInlineTimes]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: fabricatedReply)
        }

        let cleaned = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: "海风乐队",
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )
        #expect(cleaned.originalText == "纸船驶向晨雾\n尾声驶入深海")
        #expect(cleaned.translatedText == "蓝纸船驶过雾气\n尾声沉入夜海")
        #expect(cleaned.warnings.contains { $0.contains("时间标签") })
    }

    @Test("回归：源网页确有多行行首 LRC 时保留真实标签，仅剥离模型额外编造的源页不存在标签并告警")
    func sourceTimestampCrossCheckStripsOnlyFabricatedTags() async throws {
        let client = MockWebLyricsURLProtocol.makeClient()
        let candidate = AIWebLyricsSearchResult(
            title: "部分带轴歌词页",
            url: "https://lyrics.example.test/song/mixed-lrc",
            host: "lyrics.example.test"
        )
        let lrcMarkdown = """
        原创 LRC 歌词页（支持三位分钟）：
        [00:12.34] 纸船驶向晨雾
          [00:18.00] 灯塔照亮港口
        [105:00.00] 远方回声渐弱
        评论区：夜航听众 发表于 [12:30]
        """
        let mixedReply = """
        {
          "hasLyrics": true,
          "originalText": "[00:12.34] 纸船驶向晨雾\\n[00:18.00] 灯塔照亮港口\\n[00:25.50] 远风吹散云层\\n[12:30] 误抓评论时间\\n[105:00.00] 远方回声渐弱",
          "translatedText": null,
          "warnings": [],
          "reason": null
        }
        """
        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "带时间轴页", "content": lrcMarkdown]
                )
            }
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: mixedReply)
        }

        let cleaned = try await client.fetchAndCleanWebLyrics(
            from: candidate,
            songTitle: "纸船远航",
            artist: nil,
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )
        #expect(
            cleaned.originalText
                == "[00:12.34] 纸船驶向晨雾\n[00:18.00] 灯塔照亮港口\n远风吹散云层\n误抓评论时间\n[105:00.00] 远方回声渐弱"
        )
        #expect(cleaned.warnings.contains { $0.contains("原网页中不存在的时间标签") })
    }

    @Test("超长网页正文截断至 24000 字符以内并在结果中附带截断告警")
    func overlongMarkdownIsTruncatedBeforeChat() async throws {
        let hugeBody = String(repeating: "风拂过安静港湾的纸船。\n", count: 2_500)
        #expect(hugeBody.count > AIPromptBuilder.maxFetchedMarkdownLength)
        var capturedUserPrompt = ""

        MockWebLyricsURLProtocol.handler = { request in
            if request.url?.path == "/v1/tools/fetch" {
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["title": "超长页面", "content": hugeBody]
                )
            }
            let data = MockAIURLProtocol.bodyData(from: request) ?? Data()
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if let messages = json["messages"] as? [[String: String]], messages.count >= 2 {
                capturedUserPrompt = messages[1]["content"] ?? ""
            }
            let reply = #"{"hasLyrics":true,"originalText":"风拂过安静港湾的纸船。","translatedText":null,"warnings":[]}"#
            return try MockWebLyricsURLProtocol.chatEnvelopeResponse(for: request, content: reply)
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let result = try await client.fetchAndCleanWebLyrics(
            from: AIWebLyricsSearchResult(
                title: "超长页",
                url: "https://lyrics.example.test/long",
                host: "lyrics.example.test"
            ),
            songTitle: "纸船远航",
            artist: nil,
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "demo-key"
        )
        #expect(capturedUserPrompt.contains("正文已截断至前 24000 字符"))
        #expect(capturedUserPrompt.count < hugeBody.count)
        #expect(result.warnings.contains { $0.contains("24000") })
    }

    @Test("非法目标网页地址在 Fetch 前本地拦截且不发起网络请求")
    func invalidTargetURLBlockedBeforeFetch() async {
        var requestCount = 0
        MockWebLyricsURLProtocol.handler = { request in
            requestCount += 1
            return try MockWebLyricsURLProtocol.jsonResponse(for: request, object: [:])
        }

        let client = MockWebLyricsURLProtocol.makeClient()
        let badCandidate = AIWebLyricsSearchResult(
            title: "非法页",
            url: "https://user:pass@lyrics.example.test/song/1",
            host: "lyrics.example.test"
        )
        await expectProviderError {
            try await client.fetchAndCleanWebLyrics(
                from: badCandidate,
                songTitle: "纸船远航",
                artist: nil,
                configuration: AIConfiguration(preset: .deepSeek),
                apiKey: "demo-key"
            )
        } verify: { error in
            guard case .invalidEndpoint = error else {
                Issue.record("期望 invalidEndpoint，实际：\(error)")
                return
            }
        }
        #expect(requestCount == 0)
    }

    @Test("HTTP 401/404/429 错误映射、本机回环自定义端点与禁用 Cookie 验证")
    func httpStatusErrorsAndLoopbackEndpoint() async throws {
        let client = MockWebLyricsURLProtocol.makeClient()
        let deepSeekConfig = AIConfiguration(preset: .deepSeek)

        for status in [401, 404, 429] {
            var cookieDisabled = false
            MockWebLyricsURLProtocol.handler = { request in
                cookieDisabled = !request.httpShouldHandleCookies
                return try MockWebLyricsURLProtocol.jsonResponse(
                    for: request,
                    object: ["error": ["message": "mock status \(status)"]],
                    status: status
                )
            }
            await expectProviderError {
                try await client.searchWebLyricsPages(
                    title: "纸船远航",
                    artist: "海风乐队",
                    configuration: deepSeekConfig,
                    apiKey: "demo-key"
                )
            } verify: { error in
                guard case let .httpError(code, message) = error else {
                    Issue.record("期望 httpError(\(status))，实际：\(error)")
                    return
                }
                #expect(code == status)
                #expect(error.userMessage.contains("\(status)"))
                if status == 404 {
                    #expect(message?.contains("/v1/tools/search") == true)
                }
            }
            #expect(cookieDisabled)
        }

        var loopbackURL: URL?
        var loopbackCookieDisabled = false
        MockWebLyricsURLProtocol.handler = { request in
            loopbackURL = request.url
            loopbackCookieDisabled = !request.httpShouldHandleCookies
            return try MockWebLyricsURLProtocol.jsonResponse(for: request, object: ["results": []])
        }
        let loopbackConfig = AIConfiguration(
            preset: .custom,
            baseURLString: "http://127.0.0.1:8787",
            modelName: "deepseek-chat"
        )
        let emptyResults = try await client.searchWebLyricsPages(
            title: "纸船远航",
            artist: nil,
            configuration: loopbackConfig,
            apiKey: "demo-key"
        )
        #expect(emptyResults.isEmpty)
        #expect(loopbackURL?.absoluteString == "http://127.0.0.1:8787/v1/tools/search")
        #expect(loopbackCookieDisabled)
    }
}
