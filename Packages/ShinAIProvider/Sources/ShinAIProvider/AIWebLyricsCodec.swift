import Foundation

/// DeepSeek 网页搜索与抓取请求体、响应解码及防幻觉后处理工具。
enum AIWebLyricsCodec {
    /// 网页抓取正文的最小有效长度阈值；低于该值视为防爬或空白页，直接拦截而不调用模型。
    static let minimumFetchedContentLength = 20
    /// 默认搜索候选数量（DeepSeek Search API 允许 1...50）。
    static let defaultSearchResultCount = 8
    /// 认定源网页自带 LRC 时间轴所需的最少行首时间标签行数，避免被单处歌曲时长或评论时间绕过。
    private static let minimumSourceTimestampLines = 2
    /// 匹配 1–3 位分钟的 LRC 时间标签（对齐 `LyricsParser` 支持 `>= 100` 分钟的标签格式）。
    private static let lrcTimestampPattern = #"\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]"#

    /// 校验当前配置是否支持 DeepSeek 官方 Search / Fetch 工具接口。
    static func ensureSupportsDeepSeekWebTools(configuration: AIConfiguration) throws {
        guard AIEndpointURL.supportsDeepSeekWebTools(configuration: configuration) else {
            throw AIProviderError.invalidConfiguration(
                "当前 AI 服务不是 DeepSeek，无法使用 DeepSeek 网页搜索。请在设置中切换为 DeepSeek 或配置 DeepSeek 端点。"
            )
        }
    }

    /// 将 DeepSeek `/tools/search` 与 `/tools/fetch` 的非 200 HTTP 状态映射为清晰中文错误。
    static func mapToolsHTTPError(statusCode: Int, data: Data) -> AIProviderError {
        let serverMessage = OpenAICompatibleCodec.extractErrorMessage(from: data)
        switch statusCode {
        case 404:
            let hint = "当前服务端点不支持 DeepSeek `/v1/tools/search` 或 `/v1/tools/fetch` 接口"
            let detail = serverMessage.map { "\(hint)：\($0)" } ?? hint
            return .httpError(statusCode: 404, message: detail)
        case 400:
            let hint = "DeepSeek 网页搜索或抓取请求参数无效"
            let detail = serverMessage.map { "\(hint)：\($0)" } ?? hint
            return .httpError(statusCode: 400, message: detail)
        default:
            return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    /// 解码 Search API 响应，过滤不安全 URL、按相关性分数降序排序并按规范化 URL 去重。
    static func decodeSearchResults(from data: Data) throws -> [AIWebLyricsSearchResult] {
        let envelope: DeepSeekWebSearchResponseEnvelope
        do {
            envelope = try JSONDecoder().decode(DeepSeekWebSearchResponseEnvelope.self, from: data)
        } catch {
            throw AIProviderError.invalidResponse("无法解析 DeepSeek 搜索响应结构。")
        }

        let validatedEntries: [RankedSearchEntry] = envelope.results
            .enumerated()
            .compactMap { index, item in
                guard let rawURL = item.url,
                      let validatedURL = try? AIEndpointURL.validatedWebTargetURL(rawURL),
                      let host = validatedURL.host()?.lowercased(),
                      !host.isEmpty
                else {
                    return nil
                }
                let title = OpenAICompatibleCodec.trimmedNilIfEmpty(item.title) ?? host
                let snippet = OpenAICompatibleCodec.trimmedNilIfEmpty(item.snippet) ?? ""
                let summary = OpenAICompatibleCodec.trimmedNilIfEmpty(item.summary) ?? ""
                let score = item.rerankScore ?? 0
                let normalizedScore = score.isFinite ? score : 0
                let model = AIWebLyricsSearchResult(
                    title: title,
                    url: validatedURL.absoluteString,
                    host: host,
                    snippet: snippet,
                    summary: summary,
                    rerankScore: normalizedScore
                )
                return RankedSearchEntry(
                    index: index,
                    dedupKey: canonicalDedupKey(for: validatedURL),
                    result: model
                )
            }

        let sortedEntries = validatedEntries.sorted { lhs, rhs in
            if lhs.result.rerankScore != rhs.result.rerankScore {
                return lhs.result.rerankScore > rhs.result.rerankScore
            }
            return lhs.index < rhs.index
        }

        var seenKeys = Set<String>()
        var deduplicated: [AIWebLyricsSearchResult] = []
        for entry in sortedEntries where seenKeys.insert(entry.dedupKey).inserted {
            deduplicated.append(entry.result)
        }
        return deduplicated
    }

    /// 解码 Fetch API 响应，并在正文为空或过短时直接拦截抛出 `emptyResult`。
    static func decodeFetchedPage(
        from data: Data,
        fallbackTitle: String,
        targetURL: URL
    ) throws -> AIWebFetchedPage {
        let payload: DeepSeekWebFetchResponsePayload
        do {
            payload = try JSONDecoder().decode(DeepSeekWebFetchResponsePayload.self, from: data)
        } catch {
            throw AIProviderError.invalidResponse("无法解析 DeepSeek 网页抓取响应结构。")
        }
        guard payload.hasKnownKey else {
            throw AIProviderError.invalidResponse("DeepSeek 网页抓取响应缺少 title 或 content 字段。")
        }

        let trimmedContent = (payload.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedContent.count >= minimumFetchedContentLength else {
            throw AIProviderError.emptyResult(
                "目标网页未返回有效正文内容（可能受站点防抓取限制），请改选其他搜索结果。"
            )
        }

        let resolvedTitle = OpenAICompatibleCodec.trimmedNilIfEmpty(payload.title)
            ?? OpenAICompatibleCodec.trimmedNilIfEmpty(fallbackTitle)
            ?? targetURL.host()?.lowercased()
            ?? targetURL.absoluteString
        return AIWebFetchedPage(
            title: resolvedTitle,
            url: targetURL.absoluteString,
            content: trimmedContent
        )
    }

    /// 解码模型清洗结果并执行防幻觉检查（检测 `hasLyrics`、空正文与擅自捏造的时间标签）。
    static func decodeCleanedLyrics(
        from rawCompletionContent: String,
        fetchedPage: AIWebFetchedPage,
        wasMarkdownTruncated: Bool
    ) throws -> AICleanedWebLyrics {
        let payload: AIWebLyricsCleanPayload = try OpenAICompatibleCodec.decodeStructuredContent(
            from: rawCompletionContent
        )
        let reason = OpenAICompatibleCodec.trimmedNilIfEmpty(payload.reason)
        guard payload.hasLyrics else {
            throw AIProviderError.emptyResult(
                reason ?? "未能从目标网页中识别出该歌曲的歌词正文，请改选其他搜索结果。"
            )
        }

        var warnings = deduplicatedWarnings(payload.warnings ?? [])
        if wasMarkdownTruncated {
            appendUniqueWarning(
                "网页正文过长，仅截取前 \(AIPromptBuilder.maxFetchedMarkdownLength) 字符整理，请核对歌词是否完整。",
                to: &warnings
            )
        }

        var originalText = normalizeLyricsBlock(payload.originalText)
        var translatedText = normalizeLyricsBlock(payload.translatedText)

        let allowedSourceTags = extractAllowedSourceTimestamps(from: fetchedPage.content)
        let sanitizedOriginal = sanitizeFabricatedTimestamps(
            in: originalText,
            allowedSourceTags: allowedSourceTags
        )
        let sanitizedTranslated = sanitizeFabricatedTimestamps(
            in: translatedText,
            allowedSourceTags: allowedSourceTags
        )
        if sanitizedOriginal.removedFabricated || sanitizedTranslated.removedFabricated {
            originalText = sanitizedOriginal.text
            translatedText = sanitizedTranslated.text
            let warningMessage = allowedSourceTags.isEmpty
                ? "检测到模型擅自生成了疑似时间标签（原网页不含时间戳），已自动清除并仅保留纯文本歌词。"
                : "检测到模型额外生成了原网页中不存在的时间标签，已自动清除捏造项并保留原网页自带时间戳。"
            appendUniqueWarning(warningMessage, to: &warnings)
        }

        guard !originalText.isEmpty else {
            throw AIProviderError.emptyResult(
                reason ?? "未能从该网页提取到有效歌词原文，请改选其他搜索结果。"
            )
        }

        return AICleanedWebLyrics(
            originalText: originalText,
            translatedText: translatedText.isEmpty ? nil : translatedText,
            sourceTitle: fetchedPage.title,
            sourceURL: fetchedPage.url,
            warnings: warnings
        )
    }

    static func containsLRCTimestamp(_ text: String) -> Bool {
        text.range(of: lrcTimestampPattern, options: .regularExpression) != nil
    }

    /// 仅当源网页存在至少 2 行行首合法 LRC 时间标签时，返回这些行首时间标签集合；否则返回空集。
    static func extractAllowedSourceTimestamps(from sourceMarkdown: String) -> Set<String> {
        let normalized = sourceMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var leadingTimestampLines = 0
        var allowedTags = Set<String>()

        for line in normalized.components(separatedBy: "\n") {
            let tags = leadingLRCTimestamps(in: line)
            guard !tags.isEmpty else { continue }
            leadingTimestampLines += 1
            allowedTags.formUnion(tags)
        }

        guard leadingTimestampLines >= minimumSourceTimestampLines else {
            return []
        }
        return allowedTags
    }

    private static func leadingLRCTimestamps(in line: String) -> [String] {
        var cursor = line.startIndex
        var tags: [String] = []
        while cursor < line.endIndex {
            while cursor < line.endIndex && (line[cursor] == " " || line[cursor] == "\t") {
                cursor = line.index(after: cursor)
            }
            guard cursor < line.endIndex, line[cursor] == "[" else {
                break
            }
            guard let range = line.range(
                of: lrcTimestampPattern,
                options: .regularExpression,
                range: cursor..<line.endIndex
            ), range.lowerBound == cursor else {
                break
            }
            let tag = String(line[range])
            guard isValidLRCTimestampTag(tag) else {
                break
            }
            tags.append(tag)
            cursor = range.upperBound
        }
        return tags
    }

    private static func isValidLRCTimestampTag(_ tag: String) -> Bool {
        guard tag.count >= 6,
              let colonIndex = tag.firstIndex(of: ":")
        else {
            return false
        }
        let secStart = tag.index(after: colonIndex)
        guard let secEnd = tag.index(secStart, offsetBy: 2, limitedBy: tag.endIndex),
              let seconds = Int(tag[secStart..<secEnd])
        else {
            return false
        }
        return (0..<60).contains(seconds)
    }

    private static func sanitizeFabricatedTimestamps(
        in text: String,
        allowedSourceTags: Set<String>
    ) -> (text: String, removedFabricated: Bool) {
        guard !text.isEmpty else { return ("", false) }
        var removedAny = false
        var cleanedLines: [String] = []

        for line in text.components(separatedBy: "\n") {
            let (cleanedLine, lineRemovedFabricated) = sanitizeFabricatedTimestampsInLine(
                line,
                allowedSourceTags: allowedSourceTags
            )
            if lineRemovedFabricated {
                removedAny = true
                // 原本仅有捏造时间戳的行清除后直接丢弃；原本是段落空行则保留结构。
                if cleanedLine.isEmpty {
                    continue
                }
            }
            cleanedLines.append(cleanedLine)
        }

        let joined = cleanedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (joined, removedAny)
    }

    private static func sanitizeFabricatedTimestampsInLine(
        _ line: String,
        allowedSourceTags: Set<String>
    ) -> (line: String, removedFabricated: Bool) {
        var result = ""
        var cursor = line.startIndex
        var removedFabricated = false

        while cursor < line.endIndex,
              let matchRange = line.range(
                  of: lrcTimestampPattern,
                  options: .regularExpression,
                  range: cursor..<line.endIndex
              ) {
            result.append(contentsOf: line[cursor..<matchRange.lowerBound])
            let tag = String(line[matchRange])
            if allowedSourceTags.contains(tag) {
                result.append(tag)
                cursor = matchRange.upperBound
            } else {
                removedFabricated = true
                var nextIndex = matchRange.upperBound
                if result.last == " " || result.last == "\t" {
                    while nextIndex < line.endIndex && (line[nextIndex] == " " || line[nextIndex] == "\t") {
                        nextIndex = line.index(after: nextIndex)
                    }
                }
                cursor = nextIndex
            }
        }

        if !removedFabricated {
            return (line, false)
        }
        result.append(contentsOf: line[cursor..<line.endIndex])
        return (result.trimmingCharacters(in: .whitespaces), true)
    }

    private static func normalizeLyricsBlock(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func deduplicatedWarnings(_ rawWarnings: [String]) -> [String] {
        var result: [String] = []
        for warning in rawWarnings {
            if let cleaned = OpenAICompatibleCodec.trimmedNilIfEmpty(warning) {
                appendUniqueWarning(cleaned, to: &result)
            }
        }
        return result
    }

    private static func appendUniqueWarning(_ warning: String, to warnings: inout [String]) {
        if !warnings.contains(warning) {
            warnings.append(warning)
        }
    }

    private static func canonicalDedupKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }
}

struct DeepSeekWebSearchRequestBody: Encodable {
    let query: String
    let count: Int
    let needContent: Bool

    private enum CodingKeys: String, CodingKey {
        case query
        case count
        case needContent = "need_content"
    }
}

struct DeepSeekWebFetchRequestBody: Encodable {
    let url: String
}

private struct RankedSearchEntry {
    let index: Int
    let dedupKey: String
    let result: AIWebLyricsSearchResult
}

private struct DeepSeekWebSearchItemPayload: Decodable {
    let rerankScore: Double?
    let title: String?
    let url: String?
    let snippet: String?
    let summary: String?

    private enum CodingKeys: String, CodingKey {
        case rerankScore = "rerank_score"
        case title
        case url
        case snippet
        case summary
    }
}

private struct DeepSeekWebSearchResponseEnvelope: Decodable {
    let results: [DeepSeekWebSearchItemPayload]
}

private struct DeepSeekWebFetchResponsePayload: Decodable {
    let title: String?
    let content: String?
    let hasKnownKey: Bool

    private enum CodingKeys: String, CodingKey {
        case title
        case content
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hasKnownKey = container.contains(.title) || container.contains(.content)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.content = try container.decodeIfPresent(String.self, forKey: .content)
    }
}

private struct AIWebLyricsCleanPayload: Decodable {
    let hasLyrics: Bool
    let originalText: String?
    let translatedText: String?
    let warnings: [String]?
    let reason: String?
}
