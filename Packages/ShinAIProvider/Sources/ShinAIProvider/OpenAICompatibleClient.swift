import Foundation
import ShinAppleKit

/// OpenAI 兼容 `/chat/completions` 与 DeepSeek `/tools/*` HTTP 客户端。
/// 本文件是 `ShinAIProvider` 内唯一允许持有或调用 `URLSession` 的位置，
/// 默认构造 ephemeral 会话，并在测试时注入经 `URLProtocol` 拦截的会话。
public final class OpenAICompatibleClient: AIStudyProviding, Sendable {
    /// 默认单次请求超时（秒）：适配思考模型（如 `deepseek-reasoner`）与较长歌词批次。
    public static let defaultRequestTimeoutSeconds: TimeInterval = 120
    /// 默认资源总超时（秒）：允许慢响应模型完整返回结果。
    public static let defaultResourceTimeoutSeconds: TimeInterval = 300

    private let session: URLSession
    private let credentialStore: (any AICredentialStoring)?
    private let clock = ContinuousClock()

    public init(
        session: URLSession = OpenAICompatibleClient.makeDefaultSession(),
        credentialStore: (any AICredentialStoring)? = nil
    ) {
        self.session = session
        self.credentialStore = credentialStore
    }

    /// 默认会话禁用 Cookie、凭据存储与 URLCache；测试可通过 `protocolClasses` 注入本地拦截器。
    public static func makeDefaultSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = defaultRequestTimeoutSeconds
        config.timeoutIntervalForResource = defaultResourceTimeoutSeconds
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        return URLSession(configuration: config)
    }

    // MARK: - 连接检测

    public func testConnection(
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> AIConnectionTestResult {
        let startedAt = clock.now
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.testConnectionMessages(),
                useJSONResponseFormat: false,
                maxTokens: 32
            )
        )
        let latencyMs = OpenAICompatibleCodec.milliseconds(from: clock.now - startedAt)
        return AIConnectionTestResult(
            latencyMs: latencyMs,
            model: completion.model ?? configuration.modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            replyPreview: String(completion.content.prefix(120))
        )
    }

    // MARK: - 网络请求调度

    func requestCompletion(_ options: ChatRequestOptions) async throws -> AICompletionContent {
        let baseURL = try options.configuration.validatedBaseURL()
        let endpointURL = AIEndpointURL.chatCompletions(from: baseURL)
        let model = options.configuration.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw AIProviderError.invalidConfiguration("请先填写模型名称。")
        }
        let resolvedKey = try resolveAPIKey(explicitKey: options.apiKey, preset: options.configuration.preset)
        let requestSpec = ResolvedChatRequest(
            endpointURL: endpointURL,
            model: model,
            apiKey: resolvedKey,
            messages: options.messages,
            useJSONResponseFormat: options.useJSONResponseFormat,
            maxTokens: options.maxTokens
        )

        do {
            return try await sendChatRequest(requestSpec)
        } catch let error as AIProviderError {
            // 部分 OpenAI 兼容服务端或代理不支持 response_format 字段，遇 400 明确提示时回退一次纯提示词 JSON 模式。
            if options.useJSONResponseFormat, case let .httpError(statusCode, detail) = error,
               statusCode == 400,
               let detail,
               detail.localizedCaseInsensitiveContains("response_format") {
                var fallbackSpec = requestSpec
                fallbackSpec.useJSONResponseFormat = false
                return try await sendChatRequest(fallbackSpec)
            }
            throw error
        }
    }

    private func sendChatRequest(_ spec: ResolvedChatRequest) async throws -> AICompletionContent {
        let payload = AIChatCompletionsRequestBody(
            model: spec.model,
            messages: spec.messages,
            temperature: 0.2,
            maxTokens: spec.maxTokens,
            responseFormat: spec.useJSONResponseFormat ? AIResponseFormat(type: "json_object") : nil
        )
        let (data, http) = try await sendJSONPost(to: spec.endpointURL, body: payload, apiKey: spec.apiKey)
        guard http.statusCode == 200 else {
            throw AIProviderError.httpError(
                statusCode: http.statusCode,
                message: OpenAICompatibleCodec.extractErrorMessage(from: data)
            )
        }
        return try OpenAICompatibleCodec.extractCompletionContent(from: data)
    }

    private func sendDeepSeekToolRequest<Body: Encodable>(
        to endpointURL: URL,
        body: Body,
        apiKey: String?
    ) async throws -> Data {
        let (data, http) = try await sendJSONPost(to: endpointURL, body: body, apiKey: apiKey)
        guard http.statusCode == 200 else {
            throw AIWebLyricsCodec.mapToolsHTTPError(statusCode: http.statusCode, data: data)
        }
        return data
    }

    private func sendJSONPost<Body: Encodable>(
        to endpointURL: URL,
        body: Body,
        apiKey: String?
    ) async throws -> (Data, HTTPURLResponse) {
        guard session.configuration.identifier == nil else {
            throw AIProviderError.invalidConfiguration("AI 服务不支持自动跟随重定向的后台网络会话。")
        }
        var request = URLRequest(url: endpointURL)
        request.httpShouldHandleCookies = false
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: SameOriginRedirectDelegate())
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if (error as? URLError)?.code == .timedOut {
                throw AIProviderError.networkError(
                    "请求超时（AI 响应耗时较长，可重试或改用响应更快的非思考模型如 deepseek-chat）。"
                )
            }
            throw AIProviderError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIProviderError.invalidResponse("非 HTTP 响应。")
        }
        return (data, http)
    }

    private func resolveAPIKey(explicitKey: String?, preset: AIProviderPreset) throws -> String? {
        if let explicitKey {
            let trimmed = explicitKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let credentialStore, let stored = try credentialStore.apiKey(for: preset) {
            let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if preset.requiresAPIKey {
            throw AIProviderError.missingAPIKey(preset: preset)
        }
        return nil
    }
}

extension OpenAICompatibleClient: AIWebLyricsProviding {
    public func searchWebLyricsPages(
        title: String,
        artist: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AIWebLyricsSearchResult] {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            throw AIProviderError.invalidConfiguration("搜索歌名不能为空。")
        }
        try AIWebLyricsCodec.ensureSupportsDeepSeekWebTools(configuration: configuration)
        let baseURL = try configuration.validatedBaseURL()
        let resolvedKey = try resolveAPIKey(explicitKey: apiKey, preset: configuration.preset)
        let query = AIPromptBuilder.buildWebLyricsSearchQuery(title: cleanTitle, artist: artist)
        let endpointURL = AIEndpointURL.toolsSearch(from: baseURL)
        let requestBody = DeepSeekWebSearchRequestBody(
            query: query,
            count: AIWebLyricsCodec.defaultSearchResultCount,
            needContent: false
        )
        let data = try await sendDeepSeekToolRequest(to: endpointURL, body: requestBody, apiKey: resolvedKey)
        return try AIWebLyricsCodec.decodeSearchResults(from: data)
    }

    public func fetchAndCleanWebLyrics(
        from result: AIWebLyricsSearchResult,
        songTitle: String,
        artist: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> AICleanedWebLyrics {
        let cleanSongTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSongTitle.isEmpty else {
            throw AIProviderError.invalidConfiguration("歌曲名称不能为空。")
        }
        try AIWebLyricsCodec.ensureSupportsDeepSeekWebTools(configuration: configuration)
        let targetURL = try AIEndpointURL.validatedWebTargetURL(result.url)
        let baseURL = try configuration.validatedBaseURL()
        let model = configuration.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw AIProviderError.invalidConfiguration("请先填写模型名称。")
        }
        let resolvedKey = try resolveAPIKey(explicitKey: apiKey, preset: configuration.preset)

        let fetchEndpointURL = AIEndpointURL.toolsFetch(from: baseURL)
        let fetchData = try await sendDeepSeekToolRequest(
            to: fetchEndpointURL,
            body: DeepSeekWebFetchRequestBody(url: targetURL.absoluteString),
            apiKey: resolvedKey
        )
        let fetchedPage = try AIWebLyricsCodec.decodeFetchedPage(
            from: fetchData,
            fallbackTitle: result.title,
            targetURL: targetURL
        )

        let wasTruncated = fetchedPage.content.count > AIPromptBuilder.maxFetchedMarkdownLength
        let messages = AIPromptBuilder.cleanWebLyricsMessages(
            pageTitle: fetchedPage.title,
            pageURL: fetchedPage.url,
            markdownContent: fetchedPage.content,
            songTitle: cleanSongTitle,
            artist: OpenAICompatibleCodec.trimmedNilIfEmpty(artist)
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: resolvedKey,
                messages: messages,
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        return try AIWebLyricsCodec.decodeCleanedLyrics(
            from: completion.content,
            fetchedPage: fetchedPage,
            wasMarkdownTruncated: wasTruncated
        )
    }
}

extension OpenAICompatibleClient {
    struct ChatRequestOptions {
        let configuration: AIConfiguration
        let apiKey: String?
        let messages: [AIChatMessage]
        let useJSONResponseFormat: Bool
        let maxTokens: Int?
    }
}

private extension OpenAICompatibleClient {
    struct ResolvedChatRequest {
        let endpointURL: URL
        let model: String
        let apiKey: String?
        let messages: [AIChatMessage]
        var useJSONResponseFormat: Bool
        let maxTokens: Int?
    }
}

private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard AIEndpointURL.isSameOrigin(from: task.originalRequest?.url, to: request.url) else { return nil }
        var redirectedRequest = request
        redirectedRequest.httpShouldHandleCookies = false
        return redirectedRequest
    }
}
