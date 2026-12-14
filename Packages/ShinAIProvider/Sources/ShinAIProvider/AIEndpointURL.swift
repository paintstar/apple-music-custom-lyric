import Foundation

/// AI 服务端点构造、来源校验与 DeepSeek 网页工具支持判定。
public enum AIEndpointURL {
    /// DeepSeek 官方 API 主机名。
    static let deepSeekOfficialHost = "api.deepseek.com"
    /// 允许使用明文 HTTP 及本地回环测试的主机集合。
    static let loopbackHosts: Set<String> = [
        "localhost",
        "127.0.0.1",
        "::1",
        "0:0:0:0:0:0:0:1"
    ]
    /// DeepSeek Fetch API 允许的最大目标 URL 长度。
    static let maxWebTargetURLLength = 8_192

    static func chatCompletions(from baseURL: URL) -> URL {
        if baseURL.path.hasSuffix("/chat/completions") {
            return baseURL
        }
        return baseURL.appendingPathComponent("chat/completions")
    }

    /// 构造 DeepSeek 官方网页搜索端点（`POST <baseURL>/tools/search`）。
    public static func toolsSearch(from baseURL: URL) -> URL {
        toolsEndpoint(from: baseURL, toolPath: "tools/search")
    }

    /// 构造 DeepSeek 官方网页抓取端点（`POST <baseURL>/tools/fetch`）。
    public static func toolsFetch(from baseURL: URL) -> URL {
        toolsEndpoint(from: baseURL, toolPath: "tools/fetch")
    }

    /// 判断当前 AI 配置是否支持 DeepSeek 官方 `/v1/tools/search` 与 `/v1/tools/fetch` 接口。
    public static func supportsDeepSeekWebTools(configuration: AIConfiguration) -> Bool {
        switch configuration.preset {
        case .deepSeek:
            return true
        case .openAI, .siliconFlow, .openRouter, .ollamaLocal:
            return isDeepSeekOfficialHost(baseURLString: configuration.baseURLString)
        case .custom:
            return isDeepSeekOfficialHost(baseURLString: configuration.baseURLString)
                || isLoopbackEndpoint(baseURLString: configuration.baseURLString)
        }
    }

    /// 校验交由 DeepSeek Fetch API 抓取的目标网页地址：
    /// 仅允许 `http`/`https`、非空 host、长度 1...8192、禁止内嵌用户名或密码。
    public static func validatedWebTargetURL(_ rawURL: String) throws -> URL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AIProviderError.invalidEndpoint("目标网页地址不能为空。")
        }
        guard trimmed.count <= maxWebTargetURLLength else {
            throw AIProviderError.invalidEndpoint("目标网页地址长度不能超过 \(maxWebTargetURLLength) 个字符。")
        }
        guard let components = URLComponents(string: trimmed),
              let url = components.url,
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            throw AIProviderError.invalidEndpoint("无法解析为有效的目标网页地址：\(trimmed)")
        }
        guard scheme == "http" || scheme == "https" else {
            throw AIProviderError.invalidEndpoint("目标网页地址仅允许使用 HTTP 或 HTTPS 协议：\(scheme)")
        }
        if components.user != nil || components.password != nil || url.user() != nil || url.password() != nil {
            throw AIProviderError.invalidEndpoint("目标网页地址不得内嵌用户名或密码。")
        }
        guard url.absoluteString.count <= maxWebTargetURLLength else {
            throw AIProviderError.invalidEndpoint("目标网页地址长度不能超过 \(maxWebTargetURLLength) 个字符。")
        }
        return url
    }

    static func isSameOrigin(from originalURL: URL?, to destinationURL: URL?) -> Bool {
        guard let originalOrigin = Origin(originalURL), let destinationOrigin = Origin(destinationURL) else {
            return false
        }
        return originalOrigin == destinationOrigin
    }

    private static func toolsEndpoint(from baseURL: URL, toolPath: String) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return baseURL.appendingPathComponent(toolPath)
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.lowercased().hasSuffix("/chat/completions") {
            path.removeLast("/chat/completions".count)
            while path.hasSuffix("/") {
                path.removeLast()
            }
        }
        let targetSuffix = "/\(toolPath)"
        if path.isEmpty {
            components.path = "/v1\(targetSuffix)"
        } else if path.lowercased().hasSuffix(targetSuffix) {
            components.path = path
        } else {
            components.path = "\(path)\(targetSuffix)"
        }
        components.query = nil
        components.fragment = nil
        return components.url ?? baseURL.appendingPathComponent(toolPath)
    }

    private static func isDeepSeekOfficialHost(baseURLString: String) -> Bool {
        normalizedHost(from: baseURLString) == deepSeekOfficialHost
    }

    private static func isLoopbackEndpoint(baseURLString: String) -> Bool {
        guard let host = normalizedHost(from: baseURLString) else {
            return false
        }
        return loopbackHosts.contains(host)
    }

    private static func normalizedHost(from rawURLString: String) -> String? {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return nil
        }
        return rawHost
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL?) {
            guard let url,
                  url.user() == nil, url.password() == nil,
                  let scheme = url.scheme?.lowercased(),
                  let host = url.host()?.lowercased(), !host.isEmpty
            else { return nil }

            // 未显式指定端口时，按 HTTP(S) 标准端口比较来源。
            let defaultPort: Int
            switch scheme {
            case "https": defaultPort = 443
            case "http": defaultPort = 80
            default: return nil
            }
            let port = url.port ?? defaultPort
            guard (1...65_535).contains(port) else { return nil }

            self.scheme = scheme
            self.host = host
            self.port = port
        }
    }
}
