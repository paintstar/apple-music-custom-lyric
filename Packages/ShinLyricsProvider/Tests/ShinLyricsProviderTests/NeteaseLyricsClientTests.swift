import CommonCrypto
import Foundation
import os
import Testing
@testable import ShinLyricsProvider

// 客户端解析与错误分类单测（全部走 MockURLProtocol，不打真实网络）。
// 限速间隔注入 0：单测只验证分类正确性，不验证间隔（间隔由调用方节奏保证）。

@Suite("NeteaseLyricsClient", .serialized)
struct NeteaseLyricsClientTests {

    private func makeClient() -> NeteaseLyricsClient {
        NeteaseLyricsClient(session: MockURLProtocol.makeSession(), minimumRequestInterval: 0)
    }

    /// 期望表达式抛出指定 NeteaseLyricsError 并逐项核对。
    private func expectTypedError<T: Sendable>(
        _ expression: @autoclosure () async throws -> T,
        _ check: (NeteaseLyricsError) -> Void
    ) async {
        do {
            _ = try await expression()
            Issue.record("期望抛出 NeteaseLyricsError，但成功返回了")
        } catch let error as NeteaseLyricsError {
            check(error)
        } catch {
            Issue.record("期望 NeteaseLyricsError，实际抛出：\(error)")
        }
    }

    @Test("搜索：解析候选字段与搜索词透传")
    func searchParsesCandidates() async throws {
        var capturedQuery: String?
        MockURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            capturedQuery = components?.queryItems?.first(where: { $0.name == "s" })?.value
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(Fixtures.searchJSON.utf8))
        }
        let client = makeClient()
        let candidates = try await client.searchSongs(query: "测试歌A")
        #expect(capturedQuery == "测试歌A")
        #expect(candidates.count == 2)

        let first = try #require(candidates.first)
        #expect(first.songId == 1001)
        #expect(first.title == "测试歌A")
        #expect(first.artists == ["虚拟歌手X"])
        #expect(first.album == "虚构专辑一")
        #expect(first.durationMs == 234_567)

        let second = try #require(candidates.last)
        #expect(second.artists == ["虚拟歌手X", "客串歌手Y"])
        // 空专辑名不冒充有值。
        #expect(second.album == nil)
        #expect(second.externalRef == "netease:song:1002")
    }

    @Test("搜索：零结果归类 noResults，不与失败混淆")
    func searchEmptyIsNoResults() async {
        MockURLProtocol.respond(json: Fixtures.emptySearchJSON)
        await expectTypedError(
            try await makeClient().searchSongs(query: "不存在的歌")
        ) { #expect($0 == .noResults) }
    }

    @Test("搜索：code 非 200 归类 apiChanged")
    func searchServerCodeIsApiChanged() async {
        MockURLProtocol.respond(json: #"{"code":400,"msg":"拒绝"}"#)
        await expectTypedError(
            try await makeClient().searchSongs(query: "任意词")
        ) { error in
            guard case .apiChanged = error else {
                Issue.record("期望 apiChanged，实际 \(error)")
                return
            }
        }
    }

    @Test("搜索：空白关键词拒绝在本地，不发请求")
    func searchEmptyQueryRejectedLocally() async {
        MockURLProtocol.reset()
        await expectTypedError(
            try await makeClient().searchSongs(query: "   ")
        ) { #expect($0 == .emptyQuery) }
    }

    @Test("歌词请求走 eapi v1 形态：POST + 加密 body 含 YRC 参数 + 匿名 Cookie + interface3 host")
    func lyricsRequestUsesEAPI() async throws {
        var captured: URLRequest?
        MockURLProtocol.handler = { request in
            captured = request
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(Fixtures.lyricsJSON.utf8))
        }
        _ = try await makeClient().fetchLyrics(songId: 1001)
        let request = try #require(captured)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.host == "interface3.music.163.com")
        #expect(request.url?.path == "/eapi/song/lyric/v1")
        #expect(request.value(forHTTPHeaderField: "Cookie") == "os=pc")
        let body = String(
            data: try #require(request.httpBody ?? request.httpBodyStream.map { stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                let bufferSize = 4096
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate() }
                while stream.hasBytesAvailable {
                    let read = stream.read(buffer, maxLength: bufferSize)
                    guard read > 0 else { break }
                    data.append(buffer, count: read)
                }
                return data
            }),
            encoding: .utf8
        ) ?? ""
        #expect(body.hasPrefix("params="))
        let hex = String(body.dropFirst("params=".count))
        #expect(!hex.isEmpty)
        #expect(hex.allSatisfy { $0.isHexDigit && !$0.isLowercase })
        #expect(hex.count % 32 == 0)   // AES 块（16 字节 = 32 hex 字符）的整数倍

        let decrypted = try decryptEAPIParams(hex)
        #expect(decrypted.apiPath == "/api/song/lyric/v1")
        #expect(decrypted.body["id"] as? String == "1001")
        #expect(decrypted.body["lv"] as? Int == -1)
        #expect(decrypted.body["tv"] as? Int == -1)
        #expect(decrypted.body["rv"] as? Int == -1)
        #expect(decrypted.body["yv"] as? Int == -1)
        #expect(decrypted.body["ytv"] as? Int == -1)
        #expect(decrypted.body["yrv"] as? Int == -1)
        #expect(decrypted.body["cp"] as? Bool == false)
    }

    @Test("eapi 参数加密：结构自洽（含路径/分隔符/摘要，可确定性重现）")
    func eapiParamsStructure() throws {
        let body: [String: Any] = [
            "header": ["os": "pc"],
            "id": "1001",
            "cp": false,
            "lv": -1, "kv": -1, "tv": -1, "rv": -1,
            "yv": -1, "ytv": -1, "yrv": -1
        ]
        let params = try NeteaseLyricsClient.eapiParams(
            apiPath: "/api/song/lyric/v1", body: body
        )
        // 同一输入确定性输出（ECB 无 IV；body 经 JSONSerialization 键序在单次
        // 进程内稳定——此处只断言两次生成一致与基本形态）。
        let again = try NeteaseLyricsClient.eapiParams(
            apiPath: "/api/song/lyric/v1", body: body
        )
        #expect(params == again)
        #expect(params.range(of: "^[0-9A-F]+$", options: .regularExpression) != nil)
    }

    @Test("歌词：原文与翻译文本原样取回")
    func lyricsFetchParsesText() async throws {
        MockURLProtocol.respond(json: Fixtures.lyricsJSON)
        let lyrics = try await makeClient().fetchLyrics(songId: 1001)
        #expect(lyrics.songId == 1001)
        #expect(lyrics.originalLRC.contains("虚构原文行一"))
        #expect(lyrics.originalLRC.contains("[00:05.500]虚构原文行二"))
        #expect(lyrics.translatedLRC?.contains("虚构译文行二") == true)
    }

    @Test("歌词：nolyric 明确归类无歌词")
    func lyricsNoLyricFlag() async {
        MockURLProtocol.respond(json: Fixtures.noLyricsJSON)
        await expectTypedError(
            try await makeClient().fetchLyrics(songId: 1)
        ) { #expect($0 == .noLyrics) }
    }

    @Test("歌词：原文字段为空归类无歌词，不返回空文本冒充成功")
    func lyricsEmptyTextIsNoLyrics() async {
        MockURLProtocol.respond(json: Fixtures.missingLrcJSON)
        await expectTypedError(
            try await makeClient().fetchLyrics(songId: 1)
        ) { #expect($0 == .noLyrics) }
    }

    @Test("歌词：HTTP 异常状态原样透传")
    func lyricsHTTPStatusPropagates() async {
        MockURLProtocol.respond(json: "{}", status: 503)
        await expectTypedError(
            try await makeClient().fetchLyrics(songId: 1)
        ) { #expect($0 == .httpStatus(503)) }
    }

    @Test("网络层失败归类 network，附中文说明")
    func networkFailureClassified() async {
        MockURLProtocol.failNetwork()
        await expectTypedError(
            try await makeClient().searchSongs(query: "测试")
        ) { error in
            guard case .network = error else {
                Issue.record("期望 network，实际 \(error)")
                return
            }
            #expect(error.userMessage.contains("网络"))
        }
    }

    @Test("歌词：原文位为空但翻译位有文本——以翻译位作为歌词原文")
    func lyricsOnlyInTranslationFallsBack() async throws {
        // 原文字段为空、翻译字段包含完整歌词时，仍应返回可导入的文本。
        // 修复前被误报 noLyrics；修复后 tlyric 文本即歌词原文，且不再叠加翻译。
        MockURLProtocol.respond(json: Fixtures.lyricsOnlyInTranslationJSON)
        let lyrics = try await makeClient().fetchLyrics(songId: 1)
        #expect(lyrics.originalLRC.contains("虚构原文位空测试行"))
        #expect(lyrics.originalLRC.contains("[00:18.380]"))
        #expect(lyrics.translatedLRC == nil)
    }

    @Test("搜索：解析 alias 与 transNames，去空白、过滤主标题并保序去重")
    func searchParsesAndDeduplicatesAliases() async throws {
        let json = #"""
        {"code":200,"result":{"songCount":2,"songs":[
          {"id":2001,"name":"星河原题","duration":210000,
           "artists":[{"name":"虚拟歌手X"}],
           "alias":["  别名一  ","","星河原题","别名二","别名一"],
           "transNames":[" 译名一 ","别名二","星河原题","  "]},
          {"id":2002,"name":"无别名曲","duration":200000,
           "artists":[{"name":"虚拟歌手Y"}],
           "alias":["","无别名曲"]}
        ]}}
        """#
        MockURLProtocol.respond(json: json)
        let candidates = try await makeClient().searchSongs(query: "星河")
        #expect(candidates.count == 2)

        let first = try #require(candidates.first)
        #expect(first.aliases == ["别名一", "别名二", "译名一"])
        #expect(first.aliasLine == "别名一 / 别名二 / 译名一")

        let second = try #require(candidates.last)
        #expect(second.aliases.isEmpty)
        #expect(second.aliasLine == nil)
    }

    @Test("歌词：翻译缺失时 translatedLRC 为 nil")
    func lyricsWithoutTranslation() async throws {
        MockURLProtocol.respond(
            json: #"{"lrc":{"version":1,"lyric":"[00:01.000]虚构原文行"}}"#
        )
        let lyrics = try await makeClient().fetchLyrics(songId: 7)
        #expect(lyrics.translatedLRC == nil)
        #expect(lyrics.yrcLyrics == nil)
    }

    @Test("歌词 v1：同时返回 YRC + ytlrc + yromalrc 与 LRC + tlyric 时优先产出 .yrc 并保留兜底")
    func lyricsFetchParsesYRCAndBuildsPayloadWithFallback() async throws {
        let yrcText = [
            #"{\"t\":0,\"c\":[{\"tx\":\"作词: 虚构作者\"}]}"#,
            "[1000,3000](1000,600,0)夜(1600,400,0)の(2000,800,0)港(2800,1200,0)に",
            "[5000,3000](5000,800,0)静(5800,600,0)か(6400,600,0)な(7000,1000,0)波"
        ].joined(separator: #"\n"#)
        let json = """
        {
          "code": 200,
          "lrc": {"lyric": "[00:01.000]夜の港に風が吹く\\n[00:05.000]静かな波に星が揺れる"},
          "tlyric": {"lyric": "[00:01.000]LRC旧译文一\\n[00:05.000]LRC旧译文二"},
          "romalrc": {"lyric": "[00:01.000]yoru no minato ni"},
          "yrc": {"lyric": "\(yrcText)"},
          "ytlrc": {"lyric": "[00:01.000]YRC对齐译文一\\n[00:05.000]YRC对齐译文二"},
          "yromalrc": {"lyric": "[00:01.000]yoru no minato ni\\n[00:05.000]shizuka na nami"}
        }
        """
        MockURLProtocol.respond(json: json)

        let lyrics = try await makeClient().fetchLyrics(songId: 3001)
        #expect(lyrics.yrcLyrics?.contains("[1000,3000]") == true)
        #expect(lyrics.yrcTranslatedLRC?.contains("YRC对齐译文一") == true)
        #expect(lyrics.yrcRomanizedLRC?.contains("yoru no minato ni") == true)
        #expect(lyrics.romanizedLRC?.contains("yoru no minato ni") == true)

        let payload = OnlineLyricsPayload(netease: lyrics)
        #expect(payload.format == .yrc)
        #expect(payload.isSynced)
        #expect(payload.originalLRC == lyrics.yrcLyrics)
        #expect(payload.translatedLRC == lyrics.yrcTranslatedLRC)
        #expect(payload.romanizedLRC == lyrics.yrcRomanizedLRC)
        #expect(payload.fallbackLRC == lyrics.originalLRC)
        #expect(payload.fallbackTranslatedLRC == lyrics.translatedLRC)
        #expect(!payload.isSuspectedRomajiLyrics)
    }

    @Test("歌词 v1：YRC 缺少 ytlrc 时绝不拿不对齐的 tlyric 硬配，仅将其保存在 fallbackTranslatedLRC")
    func lyricsYRCDoesNotAttachMismatchedTlyric() async throws {
        let json = #"""
        {
          "code": 200,
          "lrc": {"lyric": "[00:01.000]虚构LRC原文"},
          "tlyric": {"lyric": "[00:01.000]不对齐的LRC译文"},
          "yrc": {"lyric": "[1200,2500](1200,500,0)虚(1700,500,0)构(2200,1500,0)逐字"}
        }
        """#
        MockURLProtocol.respond(json: json)

        let lyrics = try await makeClient().fetchLyrics(songId: 3002)
        let payload = OnlineLyricsPayload(netease: lyrics)
        #expect(payload.format == .yrc)
        #expect(payload.translatedLRC == nil)
        #expect(payload.fallbackLRC == "[00:01.000]虚构LRC原文")
        #expect(payload.fallbackTranslatedLRC == "[00:01.000]不对齐的LRC译文")
    }

    @Test("歌词 v1：无 lrc/tlyric 但返回有效 YRC 时不误抛 noLyrics；无有效 YRC 则回退 LRC + romalrc")
    func lyricsYRCOnlyAndLRCFallback() async throws {
        // 1. 仅返回有效 YRC（无 lrc 与 tlyric）
        let yrcOnlyJSON = #"""
        {
          "code": 200,
          "lrc": {"lyric": ""},
          "tlyric": {"lyric": ""},
          "yrc": {"lyric": "[1000,2000](1000,500,0)星(1500,1500,0)光"},
          "ytlrc": {"lyric": "[00:01.000]Starlight"}
        }
        """#
        MockURLProtocol.respond(json: yrcOnlyJSON)
        let yrcOnly = try await makeClient().fetchLyrics(songId: 3003)
        let yrcOnlyPayload = OnlineLyricsPayload(netease: yrcOnly)
        #expect(yrcOnlyPayload.format == .yrc)
        #expect(yrcOnlyPayload.isSynced)
        #expect(yrcOnlyPayload.originalLRC == "[1000,2000](1000,500,0)星(1500,1500,0)光")
        #expect(yrcOnlyPayload.translatedLRC == "[00:01.000]Starlight")
        #expect(yrcOnlyPayload.fallbackLRC == nil)
        #expect(yrcOnlyPayload.fallbackTranslatedLRC == nil)

        // 2. 无 lrc/tlyric 且 yrc 仅含制作人 JSON 无 [ms,dur] 行 -> 仍归类 noLyrics
        let metadataOnlyYRC = #"{"code":200,"lrc":{"lyric":""},"yrc":{"lyric":"{\"t\":0,\"c\":[{\"tx\":\"作词\"}]}"}}"#
        MockURLProtocol.respond(json: metadataOnlyYRC)
        await expectTypedError(
            try await makeClient().fetchLyrics(songId: 3004)
        ) { #expect($0 == .noLyrics) }

        // 3. yrc 缺失时回退 .lrc 并保留 romalrc
        let lrcOnlyWithRoma = #"""
        {
          "code": 200,
          "lrc": {"lyric": "[00:01.000]夜の港に風が吹く"},
          "tlyric": {"lyric": "[00:01.000]夜晚的港口微风吹拂"},
          "romalrc": {"lyric": "[00:01.000]yoru no minato ni kaze ga fuku"}
        }
        """#
        MockURLProtocol.respond(json: lrcOnlyWithRoma)
        let lrcResult = try await makeClient().fetchLyrics(songId: 3005)
        let lrcPayload = OnlineLyricsPayload(netease: lrcResult)
        #expect(lrcPayload.format == .lrc)
        #expect(lrcPayload.isSynced)
        #expect(lrcPayload.originalLRC == "[00:01.000]夜の港に風が吹く")
        #expect(lrcPayload.translatedLRC == "[00:01.000]夜晚的港口微风吹拂")
        #expect(lrcPayload.romanizedLRC == "[00:01.000]yoru no minato ni kaze ga fuku")
        #expect(lrcPayload.fallbackLRC == nil)
    }
}

extension NeteaseLyricsClientTests {

    @Test("等待限速期间取消任务：抛出 CancellationError 且不会发出第二次 HTTP 请求")
    func cancellingDuringRequestPacingThrowsCancellationWithoutSecondHTTPRequest() async throws {
        let requestCount = OSAllocatedUnfairLock(initialState: 0)
        MockURLProtocol.handler = { request in
            requestCount.withLock { $0 += 1 }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(Fixtures.lyricsJSON.utf8))
        }
        defer { MockURLProtocol.reset() }

        let client = NeteaseLyricsClient(
            session: MockURLProtocol.makeSession(),
            minimumRequestInterval: 2.0
        )

        _ = try await client.fetchLyrics(songId: 1001)
        #expect(requestCount.withLock { $0 } == 1)

        let clock = ContinuousClock()
        let startedAt = clock.now
        let secondTask = Task {
            try await client.fetchLyrics(songId: 1002)
        }
        try await Task.sleep(for: .milliseconds(50))
        secondTask.cancel()

        do {
            _ = try await secondTask.value
            Issue.record("期望抛出 CancellationError，但成功返回了")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("期望 CancellationError，实际抛出：\(error)")
        }

        let elapsed = clock.now - startedAt
        #expect(elapsed < .seconds(1))
        #expect(requestCount.withLock { $0 } == 1)
    }

    @Test("HTTP 层取消错误（URLError.cancelled）直接抛出 CancellationError，不包成 network")
    func cancelledURLErrorPropagatesAsCancellationError() async {
        MockURLProtocol.handler = { _ in throw URLError(.cancelled) }
        defer { MockURLProtocol.reset() }

        do {
            _ = try await makeClient().searchSongs(query: "取消测试")
            Issue.record("期望抛出 CancellationError，但成功返回了")
        } catch is CancellationError {
            // 预期行为
        } catch {
            Issue.record("期望 CancellationError，实际抛出：\(error)")
        }
    }

    @Test("默认会话：临时无持久化且显式禁用 URLCache 与凭据存储")
    func defaultSessionDisablesCacheAndCredentialStorage() {
        let config = NeteaseLyricsClient.makeDefaultSession().configuration
        #expect(config.urlCache == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(config.timeoutIntervalForRequest == 15)
        #expect(config.timeoutIntervalForResource == 30)
    }
}

private extension NeteaseLyricsClientTests {
    /// 解密 eapi `params` 十六进制载荷（仅用于单测核验请求体字段，复用公开协议固定密钥）。
    func decryptEAPIParams(_ hex: String) throws -> (apiPath: String, body: [String: Any]) {
        var ciphertext = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            let byte = try #require(UInt8(hex[index..<next], radix: 16))
            ciphertext.append(byte)
            index = next
        }
        let key = Data("e82ckenh8dichen8".utf8)
        var plaintext = Data(repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        var outLength = 0
        let status = plaintext.withUnsafeMutableBytes { outRaw in
            key.withUnsafeBytes { keyRaw in
                ciphertext.withUnsafeBytes { inRaw in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyRaw.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        inRaw.baseAddress,
                        ciphertext.count,
                        outRaw.baseAddress,
                        outRaw.count,
                        &outLength
                    )
                }
            }
        }
        #expect(status == kCCSuccess)
        let decoded = try #require(String(data: plaintext.prefix(outLength), encoding: .utf8))
        let parts = decoded.components(separatedBy: "-36cd479b6b5-")
        #expect(parts.count == 3)
        let bodyObj = try #require(
            JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any]
        )
        return (parts[0], bodyObj)
    }
}
