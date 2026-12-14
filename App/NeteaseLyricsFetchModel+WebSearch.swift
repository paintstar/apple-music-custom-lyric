import Foundation
import ShinAIProvider
import ShinAppleKit
import ShinAppServices
import ShinLyricsProvider

// DeepSeek 网页搜索（先选可信来源再提取正文）与 AI 搜词建议扩展。
// 独立维护 webSearchGeneration / webSearchTask，不与歌词库状态互相污染；
// Mock 模式下完全离线返回原创虚构网页候选与纯文本歌词。

@MainActor
extension NeteaseLyricsFetchModel {

    // MARK: - AI 原曲搜词建议

    /// 用户主动触发：调用 AI 推测可能对应的原曲名/歌手搜索词。
    func requestAISearchSuggestions() {
        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            aiSuggestionError = OnlineLyricsError.emptyQuery.userMessage
            aiSuggestionNeedsSettings = false
            return
        }
        aiSuggestionTask?.cancel()
        aiSuggestionGeneration += 1
        let currentGeneration = aiSuggestionGeneration
        isSuggestingWithAI = true
        aiSuggestionError = nil
        aiSuggestionNeedsSettings = false

        aiSuggestionTask = Task { [weak self] in
            guard let self else { return }
            await self.runAISearchSuggestions(
                title: title,
                artist: artist.isEmpty ? nil : artist,
                generation: currentGeneration
            )
        }
    }

    // MARK: - DeepSeek 网页搜索

    /// 从歌词库一键切换至 DeepSeek 网页搜索并立即搜索。
    func switchToWebSearchAndSearch() {
        activeMode = .webSearch
        guard !queryTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch webSearchPhase {
        case .searching, .fetching:
            return
        case .idle, .results:
            searchWebLyrics()
        }
    }

    /// 第一步：通过 DeepSeek 搜索歌词网页列表（供用户挑选可信来源）。
    func searchWebLyrics() {
        guard phase != .delivered else { return }
        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            webSearchError = OnlineLyricsError.emptyQuery.userMessage
            webSearchNeedsSettings = false
            return
        }

        webSearchTask?.cancel()
        webSearchGeneration += 1
        let currentGeneration = webSearchGeneration
        webSearchPhase = .searching
        webSearchError = nil
        webSearchNeedsSettings = false

        webSearchTask = Task { [weak self] in
            guard let self else { return }
            await self.runWebLyricsSearch(
                title: title,
                artist: artist.isEmpty ? nil : artist,
                generation: currentGeneration
            )
        }
    }

    /// 第二步：提取用户选中网页的歌词正文，送入导入预览。
    func fetchAndCleanWebLyrics(_ result: AIWebLyricsSearchResult) {
        guard phase != .delivered, case let .results(results) = webSearchPhase else { return }
        let trimmedTitle = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmedTitle.isEmpty ? matchQuery.title : trimmedTitle
        let trimmedArtist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveArtist = trimmedArtist.isEmpty ? nil : trimmedArtist

        webSearchTask?.cancel()
        webSearchGeneration += 1
        let currentGeneration = webSearchGeneration
        webSearchPhase = .fetching(result)
        webSearchError = nil
        webSearchNeedsSettings = false

        webSearchTask = Task { [weak self] in
            guard let self else { return }
            await self.runFetchAndCleanWebLyrics(
                result: result,
                fallbackResults: results,
                songTitle: effectiveTitle,
                artist: effectiveArtist,
                generation: currentGeneration
            )
        }
    }

    /// 取消并重置网页搜索状态（关窗或取消时调用）。
    func cancelWebSearch() {
        webSearchGeneration += 1
        webSearchTask?.cancel()
        webSearchTask = nil
        webSearchPhase = .idle
        webSearchError = nil
        webSearchNeedsSettings = false
    }
}

private extension NeteaseLyricsFetchModel {
    func runAISearchSuggestions(title: String, artist: String?, generation currentGeneration: Int) async {
        if isMock && aiClient == nil {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard currentGeneration == aiSuggestionGeneration, !Task.isCancelled else { return }
            aiSuggestions = Self.mockAISuggestions(for: title, artist: artist)
            isSuggestingWithAI = false
            return
        }

        let client = aiClient ?? OpenAICompatibleClient(credentialStore: credentialStore)
        let configuration = settingsStore.load()
        do {
            let suggestions = try await client.suggestLyricsSearchQueries(
                title: title,
                artist: artist,
                configuration: configuration,
                apiKey: nil
            )
            guard currentGeneration == aiSuggestionGeneration, !Task.isCancelled else { return }
            aiSuggestions = suggestions
            isSuggestingWithAI = false
        } catch is CancellationError {
            return
        } catch let error as AIProviderError {
            guard currentGeneration == aiSuggestionGeneration, !Task.isCancelled else { return }
            isSuggestingWithAI = false
            if case .missingAPIKey = error {
                aiSuggestionNeedsSettings = true
            }
            aiSuggestionError = error.userMessage
        } catch {
            guard currentGeneration == aiSuggestionGeneration, !Task.isCancelled else { return }
            isSuggestingWithAI = false
            aiSuggestionError = "AI 推测失败：\(error.localizedDescription)"
        }
    }

    func runWebLyricsSearch(title: String, artist: String?, generation currentGeneration: Int) async {
        if isMock && webLyricsClient == nil {
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            webSearchPhase = .results(Self.mockWebSearchResults(title: title, artist: artist))
            return
        }

        let client = webLyricsClient ?? OpenAICompatibleClient(credentialStore: credentialStore)
        let configuration = settingsStore.load()
        do {
            let results = try await client.searchWebLyricsPages(
                title: title,
                artist: artist,
                configuration: configuration,
                apiKey: nil
            )
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            if results.isEmpty {
                webSearchPhase = .idle
                webSearchError = "未找到匹配的歌词网页，可调整歌名或歌手后重试。"
            } else {
                webSearchPhase = .results(results)
            }
        } catch is CancellationError {
            return
        } catch let error as AIProviderError {
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            webSearchPhase = .idle
            applyWebSearchAIError(error)
        } catch {
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            webSearchPhase = .idle
            webSearchError = "网页搜索失败：\(error.localizedDescription)"
        }
    }

    func runFetchAndCleanWebLyrics(
        result: AIWebLyricsSearchResult,
        fallbackResults: [AIWebLyricsSearchResult],
        songTitle: String,
        artist: String?,
        generation currentGeneration: Int
    ) async {
        do {
            let cleaned: AICleanedWebLyrics
            if isMock && webLyricsClient == nil {
                try await Task.sleep(for: .milliseconds(200))
                guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
                cleaned = Self.mockCleanedWebLyrics(from: result, title: songTitle)
            } else {
                let client = webLyricsClient ?? OpenAICompatibleClient(credentialStore: credentialStore)
                let configuration = settingsStore.load()
                cleaned = try await client.fetchAndCleanWebLyrics(
                    from: result,
                    songTitle: songTitle,
                    artist: artist,
                    configuration: configuration,
                    apiKey: nil
                )
                guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            }

            guard currentGeneration == webSearchGeneration, !Task.isCancelled, phase != .delivered else { return }
            let delivery = Self.makeDelivery(from: cleaned, songTitle: songTitle, artist: artist)
            markDelivered(delivery)
        } catch is CancellationError {
            return
        } catch let error as AIProviderError {
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            webSearchPhase = .results(fallbackResults)
            applyWebSearchAIError(error)
        } catch {
            guard currentGeneration == webSearchGeneration, !Task.isCancelled else { return }
            webSearchPhase = .results(fallbackResults)
            webSearchError = "提取歌词失败：\(error.localizedDescription)"
        }
    }

    func applyWebSearchAIError(_ error: AIProviderError) {
        switch error {
        case .missingAPIKey, .invalidConfiguration, .invalidEndpoint:
            webSearchNeedsSettings = true
        default:
            webSearchNeedsSettings = false
        }
        webSearchError = error.userMessage
    }

    /// 从提取结果构造交付载荷：保留全部 warnings；双语纯文本行数对齐时选用无冲突分隔符保留译文，否则明确告警提示。
    static func makeDelivery(
        from cleaned: AICleanedWebLyrics,
        songTitle: String,
        artist: String?
    ) -> FetchedLyricsDelivery {
        var warnings = cleaned.warnings
        let provenance = FetchProvenance(
            provider: "deepseek-web",
            externalRef: "web:\(cleaned.sourceURL)",
            matchKind: .userConfirmed,
            queryTitle: songTitle,
            queryArtist: artist
        )
        guard let translated = cleaned.translatedText,
              !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return FetchedLyricsDelivery(
                originalLRC: cleaned.originalText,
                translatedLRC: nil,
                provenance: provenance,
                preferredBilingualMode: nil,
                warnings: warnings
            )
        }

        if containsTimestampedLine(cleaned.originalText) && containsTimestampedLine(translated) {
            return FetchedLyricsDelivery(
                originalLRC: cleaned.originalText,
                translatedLRC: translated,
                provenance: provenance,
                preferredBilingualMode: nil,
                warnings: warnings
            )
        }

        let origLines = nonEmptyLines(in: cleaned.originalText)
        let transLines = nonEmptyLines(in: translated)
        let candidateSeparators: [InlineSeparator] = [.doubleSlash, .fullWidthPipe, .pipe, .singleSlash]

        if origLines.count == transLines.count, !origLines.isEmpty {
            if let separator = candidateSeparators.first(where: { sep in
                origLines.allSatisfy { !$0.contains(sep.rawValue) }
            }) {
                let combined = mergePlainBilingualLines(
                    originalText: cleaned.originalText,
                    translatedLines: transLines,
                    separator: separator
                )
                return FetchedLyricsDelivery(
                    originalLRC: combined,
                    translatedLRC: nil,
                    provenance: provenance,
                    preferredBilingualMode: .inlineSeparator(separator),
                    warnings: warnings
                )
            }
            warnings.append(
                "网页包含译文，但原文中已出现全部可用的同行分隔符，未能自动逐行对齐；已先保留原文，导入后可在编辑器补齐或使用 AI 生成译文。"
            )
        } else {
            warnings.append(
                "网页包含译文，但原文（\(origLines.count) 行）与译文（\(transLines.count) 行）未能自动逐行对齐，已先保留原文；导入后可在编辑器补齐或使用 AI 生成译文。"
            )
        }

        return FetchedLyricsDelivery(
            originalLRC: cleaned.originalText,
            translatedLRC: nil,
            provenance: provenance,
            preferredBilingualMode: nil,
            warnings: warnings
        )
    }

    static func nonEmptyLines(in text: String) -> [String] {
        normalizedNewlines(text)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 按原文原有段落空行结构逐行拼入无冲突分隔符与译文，避免丢失段落边界。
    static func mergePlainBilingualLines(
        originalText: String,
        translatedLines: [String],
        separator: InlineSeparator
    ) -> String {
        var translationIndex = 0
        var output: [String] = []
        for rawLine in normalizedNewlines(originalText).split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                output.append("")
                continue
            }
            let translation = translatedLines[translationIndex]
            translationIndex += 1
            output.append("\(trimmed) \(separator.rawValue) \(translation)")
        }
        return output.joined(separator: "\n")
    }

    static func normalizedNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func containsTimestampedLine(_ text: String) -> Bool {
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let tag = String(line[line.index(after: line.startIndex)..<close])
            if LyricsParser.exactTimestampMilliseconds(inTagContent: tag) != nil {
                return true
            }
        }
        return false
    }

    static func mockAISuggestions(for title: String, artist: String?) -> [AISearchQuerySuggestion] {
        let mockArtist = artist?.isEmpty == false ? artist : "演示歌手一"
        let kanaList = JapaneseRomajiTransliterator.suggestedKanaQueries(for: title)
        if kanaList.count >= 2 {
            return [
                AISearchQuerySuggestion(title: kanaList[1], artist: mockArtist, reason: "片假名模拟示例"),
                AISearchQuerySuggestion(title: kanaList[0], artist: mockArtist, reason: "平假名模拟示例")
            ]
        }
        return [
            AISearchQuerySuggestion(title: "模拟原曲名", artist: mockArtist, reason: "原曲名模拟示例"),
            AISearchQuerySuggestion(title: "模拟别名曲", artist: "演示歌手一", reason: "别名模拟示例")
        ]
    }

    static func mockWebSearchResults(title: String, artist: String?) -> [AIWebLyricsSearchResult] {
        let artistLabel = artist ?? "演示歌手一"
        return [
            AIWebLyricsSearchResult(
                title: "\(title) - \(artistLabel) 完整纯文本歌词（模拟页）",
                url: "https://lyrics.example.invalid/tracks/demo-primary",
                host: "lyrics.example.invalid",
                snippet: "晚风轻拂过演示街角 / 路灯点亮虚构的夜色 / 按下空格就能为每一行打轴……",
                summary: "模拟演示用完整纯文本歌词页面（零网络）。",
                rerankScore: 0.93
            ),
            AIWebLyricsSearchResult(
                title: "\(title) 词曲收录与注释（模拟存档）",
                url: "https://archive.example.invalid/lyrics/demo-secondary",
                host: "archive.example.invalid",
                snippet: "收录虚构演示曲目原文段落，不含时间轴，可导入后手动打轴。",
                summary: "模拟演示用备选歌词页面。",
                rerankScore: 0.79
            )
        ]
    }

    static func mockCleanedWebLyrics(from result: AIWebLyricsSearchResult, title: String) -> AICleanedWebLyrics {
        let text = """
        晚风轻拂过演示街角
        路灯点亮虚构的夜色
        星光落在未打轴的词句间
        导入后用空格即可逐行同步
        """
        return AICleanedWebLyrics(
            originalText: text,
            translatedText: nil,
            sourceTitle: "\(title)（\(result.host)）",
            sourceURL: result.url,
            warnings: []
        )
    }
}
