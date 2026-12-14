import Foundation
import Testing
@testable import ShinAIProvider

struct AIEndpointURLTests {
    @Test("默认会话禁用 Cookie 存储、接收与发送")
    func defaultSessionDisablesCookies() {
        let session = OpenAICompatibleClient.makeDefaultSession()
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.httpCookieAcceptPolicy == .never)
        #expect(!session.configuration.httpShouldSetCookies)
    }

    @Test("同源重定向允许更换路径，按标准端口和主机大小写比较", arguments: [
        ("https://api.example.test/v1/chat/completions", "HTTPS://API.EXAMPLE.TEST:443/chat/completions"),
        ("https://api.example.test:443/v1/chat/completions", "https://api.example.test/chat/completions"),
        ("http://LOCALHOST/v1/chat/completions", "http://localhost:80/chat/completions"),
        ("http://[::1]:11434/v1/chat/completions", "http://[::1]:11434/chat/completions")
    ])
    func sameOriginAllowsNewRoute(original: String, destination: String) throws {
        let originalURL = try #require(URL(string: original))
        let destinationURL = try #require(URL(string: destination))
        #expect(AIEndpointURL.isSameOrigin(from: originalURL, to: destinationURL))
    }

    @Test("重定向拒绝更换协议、主机、端口或使用内嵌用户信息", arguments: [
        "http://api.example.test:443/chat/completions",
        "https://other.example.test/chat/completions",
        "https://api.example.test:444/chat/completions",
        "https://user@api.example.test/chat/completions",
        "https://:pass@api.example.test/chat/completions",
        "https://@api.example.test/chat/completions",
        "/v2/chat/completions"
    ])
    func redirectRequiresSameOriginWithoutUserInfo(destination: String) throws {
        let originalURL = try #require(URL(string: "https://api.example.test/v1/chat/completions"))
        let destinationURL = try #require(URL(string: destination))
        #expect(!AIEndpointURL.isSameOrigin(from: originalURL, to: destinationURL))
    }

    @Test("DeepSeek toolsSearch 端点构造兼容 /v1、裸域名、尾斜杠与 /chat/completions", arguments: [
        ("https://api.deepseek.com/v1", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com/v1/", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com/", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com/v1/chat/completions", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com/v1/chat/completions/", "https://api.deepseek.com/v1/tools/search"),
        ("https://api.deepseek.com/chat/completions", "https://api.deepseek.com/v1/tools/search"),
        ("http://127.0.0.1:8787", "http://127.0.0.1:8787/v1/tools/search"),
        ("http://127.0.0.1:8787/v1", "http://127.0.0.1:8787/v1/tools/search"),
        ("https://proxy.example.test/deepseek/v1/chat/completions", "https://proxy.example.test/deepseek/v1/tools/search")
    ])
    func toolsSearchEndpointResolution(rawBase: String, expected: String) throws {
        let baseURL = try #require(URL(string: rawBase))
        #expect(AIEndpointURL.toolsSearch(from: baseURL).absoluteString == expected)
    }

    @Test("DeepSeek toolsFetch 端点构造兼容 /v1、裸域名、尾斜杠与 /chat/completions", arguments: [
        ("https://api.deepseek.com/v1", "https://api.deepseek.com/v1/tools/fetch"),
        ("https://api.deepseek.com/v1/", "https://api.deepseek.com/v1/tools/fetch"),
        ("https://api.deepseek.com", "https://api.deepseek.com/v1/tools/fetch"),
        ("https://api.deepseek.com/", "https://api.deepseek.com/v1/tools/fetch"),
        ("https://api.deepseek.com/v1/chat/completions", "https://api.deepseek.com/v1/tools/fetch"),
        ("https://api.deepseek.com/chat/completions", "https://api.deepseek.com/v1/tools/fetch"),
        ("http://localhost:9000/v1/", "http://localhost:9000/v1/tools/fetch")
    ])
    func toolsFetchEndpointResolution(rawBase: String, expected: String) throws {
        let baseURL = try #require(URL(string: rawBase))
        #expect(AIEndpointURL.toolsFetch(from: baseURL).absoluteString == expected)
    }

    @Test("supportsDeepSeekWebTools 按预设与主机名准确判定")
    func supportsDeepSeekWebToolsDetection() {
        #expect(AIEndpointURL.supportsDeepSeekWebTools(configuration: AIConfiguration(preset: .deepSeek)))
        #expect(
            AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "HTTPS://API.DEEPSEEK.COM/v1")
            )
        )
        #expect(
            AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "http://127.0.0.1:8080/v1")
            )
        )
        #expect(
            AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "http://localhost:8080")
            )
        )
        #expect(
            AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "http://[::1]:8080/v1")
            )
        )

        #expect(!AIEndpointURL.supportsDeepSeekWebTools(configuration: AIConfiguration(preset: .openAI)))
        #expect(!AIEndpointURL.supportsDeepSeekWebTools(configuration: AIConfiguration(preset: .siliconFlow)))
        #expect(!AIEndpointURL.supportsDeepSeekWebTools(configuration: AIConfiguration(preset: .openRouter)))
        #expect(!AIEndpointURL.supportsDeepSeekWebTools(configuration: AIConfiguration(preset: .ollamaLocal)))
        #expect(
            !AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "https://other.example.test/v1")
            )
        )
        #expect(
            !AIEndpointURL.supportsDeepSeekWebTools(
                configuration: AIConfiguration(preset: .custom, baseURLString: "https://api.deepseek.com.evil.test/v1")
            )
        )
    }

    @Test("validatedWebTargetURL 放行合法 HTTP/HTTPS 页面地址（含 8192 字符上限边界）")
    func validatedWebTargetURLAcceptsValidURLs() throws {
        let httpsURL = try AIEndpointURL.validatedWebTargetURL("  https://lyrics.example.test/songs/42?lang=ja  ")
        #expect(httpsURL.absoluteString == "https://lyrics.example.test/songs/42?lang=ja")

        let httpURL = try AIEndpointURL.validatedWebTargetURL("http://lyrics.example.test/track/1")
        #expect(httpURL.scheme == "http")
        #expect(httpURL.host == "lyrics.example.test")

        let prefix = "https://lyrics.example.test/"
        let exactLimit = prefix + String(repeating: "a", count: 8_192 - prefix.count)
        #expect(exactLimit.count == 8_192)
        let boundaryURL = try AIEndpointURL.validatedWebTargetURL(exactLimit)
        #expect(boundaryURL.absoluteString.count == 8_192)
    }

    @Test("validatedWebTargetURL 拦截空串、非法协议、内嵌凭据与超长 URL")
    func validatedWebTargetURLRejectsUnsafeInputs() {
        let prefix = "https://lyrics.example.test/"
        let overLimit = prefix + String(repeating: "a", count: 8_193 - prefix.count)
        let invalidInputs = [
            "",
            "   ",
            "ftp://lyrics.example.test/song",
            "file:///etc/hosts",
            "javascript:alert(1)",
            "https:///missing-host",
            "/relative/path",
            "https://user:pass@lyrics.example.test/song",
            "https://user@lyrics.example.test/song",
            "https://:pass@lyrics.example.test/song",
            "https://@lyrics.example.test/song",
            overLimit
        ]

        for raw in invalidInputs {
            do {
                _ = try AIEndpointURL.validatedWebTargetURL(raw)
                Issue.record("期望拦截非法网页地址，但通过了：\(raw.prefix(80))")
            } catch let error as AIProviderError {
                guard case .invalidEndpoint = error else {
                    Issue.record("期望 invalidEndpoint，实际抛出：\(error)")
                    return
                }
            } catch {
                Issue.record("期望 AIProviderError，实际抛出：\(error)")
            }
        }
    }
}
