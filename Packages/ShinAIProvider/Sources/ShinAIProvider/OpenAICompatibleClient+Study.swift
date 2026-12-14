import Foundation
import ShinAppleKit

/// `OpenAICompatibleClient` 的歌词学习与搜词推测任务实现。
/// 本文件不持有或调用网络传输原语，全部经由 `OpenAICompatibleClient.requestCompletion(_:)` 调度。
public extension OpenAICompatibleClient {
    func explainWord(
        _ word: String,
        inLine lineText: String,
        sourceLanguage: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> AIWordExplanation {
        let cleanWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanWord.isEmpty else {
            throw AIProviderError.invalidConfiguration("查询词语不能为空。")
        }
        let messages = AIPromptBuilder.explainWordMessages(
            word: cleanWord,
            lineText: lineText,
            sourceLanguage: sourceLanguage,
            targetLanguage: configuration.preferredTargetLanguage
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: messages,
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        let explanation: AIWordExplanation = try OpenAICompatibleCodec.decodeStructuredContent(from: completion.content)
        guard !explanation.surface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !explanation.contextualMeaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !explanation.generalMeaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AIProviderError.emptyResult("词义解析结果缺少核心释义字段。")
        }
        return explanation
    }

    func explainLine(
        _ lineText: String,
        context: AILineContext,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> AILineExplanation {
        let cleanLine = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLine.isEmpty else {
            throw AIProviderError.invalidConfiguration("待解析歌词行不能为空。")
        }
        let messages = AIPromptBuilder.explainLineMessages(
            lineText: cleanLine,
            previousLine: context.previousLine,
            nextLine: context.nextLine,
            sourceLanguage: context.sourceLanguage,
            targetLanguage: configuration.preferredTargetLanguage
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: messages,
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        let explanation: AILineExplanation = try OpenAICompatibleCodec.decodeStructuredContent(from: completion.content)
        guard !explanation.grammarSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIProviderError.emptyResult("句法解析结果缺少总结内容。")
        }
        return explanation
    }

    func followUpLine(
        _ request: AILineFollowUpRequest,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> String {
        guard let cleanLine = OpenAICompatibleCodec.trimmedNilIfEmpty(request.lineText),
              let cleanQuestion = OpenAICompatibleCodec.trimmedNilIfEmpty(request.question) else {
            throw AIProviderError.invalidConfiguration("歌词行和追问不能为空。")
        }
        let cleanedRequest = AILineFollowUpRequest(
            lineText: cleanLine,
            context: request.context,
            analysis: request.analysis,
            history: request.history,
            question: cleanQuestion
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.followUpLineMessages(
                    cleanedRequest,
                    targetLanguage: configuration.preferredTargetLanguage
                ),
                useJSONResponseFormat: false,
                maxTokens: nil
            )
        )
        guard let answer = OpenAICompatibleCodec.trimmedNilIfEmpty(completion.content) else {
            throw AIProviderError.emptyResult("整句追问缺少回答。")
        }
        return answer
    }

    func generatePronunciations(
        for lines: [LyricLine],
        style: PronunciationStyle,
        sourceLanguage: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AIPronunciationLineItem] {
        let nonEmptyLines = try OpenAICompatibleCodec.validatedNonEmptyLines(
            from: lines,
            emptyMessage: "没有可注音的非空歌词行。"
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.pronunciationMessages(
                    lines: nonEmptyLines,
                    style: style,
                    sourceLanguage: sourceLanguage
                ),
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        let rawItems: [AIPronunciationLineItem] = try OpenAICompatibleCodec.decodeItemsArray(from: completion.content)
        return try OpenAICompatibleCodec.filterLineItems(
            rawItems.map { ($0.lineId, $0.pronunciation) },
            validIDs: Set(nonEmptyLines.map(\.id)),
            emptyError: "未能匹配到有效的逐行注音结果。",
            allowEmptySkipped: true
        ) { lineID, text in
            AIPronunciationLineItem(lineId: lineID, pronunciation: text)
        }
    }

    func generateTranslations(
        for lines: [LyricLine],
        sourceLanguage: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AITranslationLineItem] {
        let nonEmptyLines = try OpenAICompatibleCodec.validatedNonEmptyLines(
            from: lines,
            emptyMessage: "没有可翻译的非空歌词行。"
        )
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.translationMessages(
                    lines: nonEmptyLines,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: configuration.preferredTargetLanguage
                ),
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        let rawItems: [AITranslationLineItem] = try OpenAICompatibleCodec.decodeItemsArray(from: completion.content)
        return try OpenAICompatibleCodec.filterLineItems(
            rawItems.map { ($0.lineId, $0.translation) },
            validIDs: Set(nonEmptyLines.map(\.id)),
            emptyError: "未能匹配到有效的逐行译文结果。",
            allowEmptySkipped: true
        ) { lineID, text in
            AITranslationLineItem(lineId: lineID, translation: text)
        }
    }

    func extractKeyStudyPoints(
        from lines: [LyricLine],
        sourceLanguage: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AIKeyStudyPoint] {
        let nonEmptyLines = try OpenAICompatibleCodec.validatedNonEmptyLines(
            from: lines,
            emptyMessage: "没有可提取学习点的非空歌词行。"
        )
        let validIDs = Set(nonEmptyLines.map(\.id))
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.keyStudyPointsMessages(
                    lines: nonEmptyLines,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: configuration.preferredTargetLanguage
                ),
                useJSONResponseFormat: true,
                maxTokens: nil
            )
        )
        let rawItems: [AIKeyStudyPointPayload] = try OpenAICompatibleCodec.decodeItemsArray(from: completion.content)
        let points: [AIKeyStudyPoint] = rawItems.compactMap { item in
            let surface = item.surface.trimmingCharacters(in: .whitespacesAndNewlines)
            let lemma = item.lemma.trimmingCharacters(in: .whitespacesAndNewlines)
            let contextual = item.contextualMeaning.trimmingCharacters(in: .whitespacesAndNewlines)
            let general = item.generalMeaning.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !surface.isEmpty, !contextual.isEmpty, !general.isEmpty else { return nil }
            let resolvedLineID = item.lineId.flatMap { validIDs.contains($0) ? $0 : nil }
            return AIKeyStudyPoint(
                id: item.id ?? UUID(),
                lineId: resolvedLineID,
                surface: surface,
                lemma: lemma.isEmpty ? surface : lemma,
                reading: OpenAICompatibleCodec.trimmedNilIfEmpty(item.reading),
                partOfSpeech: OpenAICompatibleCodec.trimmedNilIfEmpty(item.partOfSpeech),
                contextualMeaning: contextual,
                generalMeaning: general
            )
        }
        guard !points.isEmpty else {
            throw AIProviderError.emptyResult("未能从歌词中提取到有效学习点。")
        }
        return points
    }

    func suggestLyricsSearchQueries(
        title: String,
        artist: String?,
        configuration: AIConfiguration,
        apiKey: String?
    ) async throws -> [AISearchQuerySuggestion] {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            throw AIProviderError.invalidConfiguration("搜索歌名不能为空。")
        }
        let cleanArtist = OpenAICompatibleCodec.trimmedNilIfEmpty(artist)
        let completion = try await requestCompletion(
            ChatRequestOptions(
                configuration: configuration,
                apiKey: apiKey,
                messages: AIPromptBuilder.searchQuerySuggestionMessages(
                    title: cleanTitle,
                    artist: cleanArtist
                ),
                useJSONResponseFormat: true,
                maxTokens: 512
            )
        )
        let rawItems: [AISearchQuerySuggestion] = try OpenAICompatibleCodec.decodeItemsArray(
            from: completion.content
        )
        let suggestions = OpenAICompatibleCodec.sanitizeSearchQuerySuggestions(rawItems)
        guard !suggestions.isEmpty else {
            throw AIProviderError.emptyResult("未能推测出可用的搜索关键词。")
        }
        return suggestions
    }
}
