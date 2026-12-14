import Foundation
import os
import Testing
import ShinAIProvider
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// AI 批量翻译/注音、缓存复用与重点词汇提炼的三层跳过协同测试。
// 全部使用原创虚构歌词与注入 Mock，不访问真实网络。

private final class KeyPointsCaptureClient: AIStudyProviding, @unchecked Sendable {
    private let capturedLock = OSAllocatedUnfairLock(initialState: [[UUID]]())
    var keyPointCalls: [[UUID]] { capturedLock.withLock { $0 } }

    func testConnection(configuration: AIConfiguration, apiKey: String?) async throws -> AIConnectionTestResult {
        AIConnectionTestResult(latencyMs: 1, model: configuration.modelName, replyPreview: "ok")
    }

    func explainWord(
        _ word: String, inLine lineText: String, sourceLanguage: String?,
        configuration: AIConfiguration, apiKey: String?
    ) async throws -> AIWordExplanation {
        AIWordExplanation(surface: word, lemma: word, contextualMeaning: "语境", generalMeaning: "通用")
    }

    func explainLine(
        _ lineText: String, context: AILineContext, configuration: AIConfiguration, apiKey: String?
    ) async throws -> AILineExplanation {
        AILineExplanation(grammarSummary: "句法")
    }

    func generatePronunciations(
        for lines: [LyricLine], style: PronunciationStyle, sourceLanguage: String?,
        configuration: AIConfiguration, apiKey: String?
    ) async throws -> [AIPronunciationLineItem] { [] }

    func generateTranslations(
        for lines: [LyricLine], sourceLanguage: String?, configuration: AIConfiguration, apiKey: String?
    ) async throws -> [AITranslationLineItem] { [] }

    func extractKeyStudyPoints(
        from lines: [LyricLine], sourceLanguage: String?, configuration: AIConfiguration, apiKey: String?
    ) async throws -> [AIKeyStudyPoint] {
        capturedLock.withLock { $0.append(lines.map(\.id)) }
        return []
    }
}

@Suite("AI 学习三层跳过协同与缓存")
struct AIStudySkipLinesTests {

    @Test("missingLineIDs 与 localPreview 自动跳过制作信息和结构标记，不送 AI 且保护已有译文")
    func fillMissingExcludesLocalSkippedLines() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let creditWithExisting = LyricLine(
            startMs: 0,
            text: "作词 : 林虚构",
            translations: ["zh-Hans": Translation(text: "人工保留说明", source: .manual)]
        )
        let creditNoExisting = LyricLine(startMs: 500, text: "作曲 : 晨雾")
        let sectionMarker = LyricLine(startMs: 1_000, text: "[Chorus]")
        let vocalLine = LyricLine(startMs: 2_000, text: "Walking under silver stars")
        let doc = LyricDocument(
            sourceLanguage: "en",
            sourceFormat: .lrc,
            lines: [creditWithExisting, creditNoExisting, sectionMarker, vocalLine]
        )
        try await store.save(document: doc, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id))

        let task = AIStudyBatchTaskKind.translation(targetLanguage: "zh-Hans")
        #expect(AIStudyWorkflowService.missingLineIDs(for: doc, task: task) == [vocalLine.id])

        let local = AIStudyWorkflowService.localPreview(for: doc, task: task)
        #expect(local[0].existingText == "人工保留说明")
        #expect(local[0].skipReason == nil)
        #expect(local[1].skipReason == .creditMetadata)
        #expect(local[1].isSelected == false)
        #expect(local[2].skipReason == .sectionOrNonVocalMarker)
        #expect(local[2].isSelected == false)
        #expect(local[3].skipReason == nil)

        let client = MockAIStudyClient()
        let service = StudyTestHelper.makeService(store: store, client: client)
        let preview = try await service.generatePreview(for: doc, task: task)
        #expect(client.translationBatchCalls == [[vocalLine.id]])
        #expect(preview[1].skipReason == .creditMetadata)
        #expect(preview[1].isSelected == false)
        #expect(preview[2].skipReason == .sectionOrNonVocalMarker)
        #expect(preview[2].isSelected == false)
        #expect(preview[3].generatedText == "译-Walking under silver stars")
        #expect(preview[3].skipReason == nil)
        #expect(preview[3].isSelected == true)
    }

    @Test("AI 显式跳过与同文去重写入持久化缓存，二次打开零网络复用")
    func aiSkippedAndIdenticalTranslationsPersistInCache() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let creditLine = LyricLine(startMs: 0, text: "编曲 : 陆虚构")
        let normalLine = LyricLine(startMs: 1_000, text: "Blue harbor waves")
        let aiSkipLine = LyricLine(startMs: 2_000, text: "Oh oh oh")
        let identicalLine = LyricLine(startMs: 3_000, text: "La la la")
        let doc = LyricDocument(
            sourceLanguage: "en",
            sourceFormat: .lrc,
            lines: [creditLine, normalLine, aiSkipLine, identicalLine]
        )
        try await store.save(document: doc, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id))

        let client = MockAIStudyClient()
        client.translationHandler = { lines, _, _, _ in
            lines.map { line in
                if line.id == aiSkipLine.id {
                    return AITranslationLineItem(lineId: line.id, translation: "   ")
                }
                if line.id == identicalLine.id {
                    return AITranslationLineItem(lineId: line.id, translation: "LA, la la!")
                }
                return AITranslationLineItem(lineId: line.id, translation: "蔚蓝海港的波浪")
            }
        }
        let service = StudyTestHelper.makeService(store: store, client: client)
        let task = AIStudyBatchTaskKind.translation(targetLanguage: "zh-Hans")

        let first = try await service.generatePreview(for: doc, task: task)
        #expect(client.translationBatchCalls == [[normalLine.id, aiSkipLine.id, identicalLine.id]])
        #expect(first[0].skipReason == .creditMetadata)
        #expect(first[1].generatedText == "蔚蓝海港的波浪")
        #expect(first[1].skipReason == nil)
        #expect(first[1].isSelected == true)
        #expect(first[2].generatedText.isEmpty)
        #expect(first[2].skipReason == .aiSkipped)
        #expect(first[2].isSelected == false)
        #expect(first[3].generatedText.isEmpty)
        #expect(first[3].skipReason == .identicalToOriginal)
        #expect(first[3].isSelected == false)

        // 重开数据库后，cachedPreview 与 generatePreview 均完整复用缓存且 0 网络请求。
        let reopenedStore = try TestEnv.openStore(in: dir)
        let secondClient = MockAIStudyClient()
        let secondService = StudyTestHelper.makeService(store: reopenedStore, client: secondClient)
        let cached = try await secondService.cachedPreview(for: doc, task: task)
        let regenerated = try await secondService.generatePreview(for: doc, task: task)
        #expect(cached == first)
        #expect(regenerated == first)
        #expect(secondClient.translationBatchCalls.isEmpty)
    }

    @Test("注音任务不做同文去重，但支持 AI 显式空串跳过与缓存复用")
    func pronunciationAllowsSameTextAndCachesAISkip() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let line1 = LyricLine(startMs: 1_000, text: "La la la")
        let line2 = LyricLine(startMs: 2_000, text: "Ah——")
        let doc = LyricDocument(sourceLanguage: "en", sourceFormat: .lrc, lines: [line1, line2])
        try await store.save(document: doc, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id))

        let client = MockAIStudyClient()
        client.pronunciationHandler = { lines, _, _, _, _ in
            lines.map { line in
                if line.id == line1.id {
                    return AIPronunciationLineItem(lineId: line.id, pronunciation: "la la la")
                }
                return AIPronunciationLineItem(lineId: line.id, pronunciation: "")
            }
        }
        let service = StudyTestHelper.makeService(store: store, client: client)
        let task = AIStudyBatchTaskKind.pronunciation(.ipa)

        let first = try await service.generatePreview(for: doc, task: task)
        #expect(first[0].generatedText == "la la la")
        #expect(first[0].skipReason == nil)
        #expect(first[0].isSelected == true)
        #expect(first[1].generatedText.isEmpty)
        #expect(first[1].skipReason == .aiSkipped)
        #expect(first[1].isSelected == false)

        let cached = try await service.cachedPreview(for: doc, task: task)
        #expect(cached == first)
        #expect(client.pronunciationBatchCalls.count == 1)
    }

    @Test("显式 regenerate 可对本地跳过行强制送交 AI 并展示有效生成结果")
    func explicitRegenerateCanTargetLocalSkippedLine() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let creditLine = LyricLine(startMs: 0, text: "作词 : Sample Writer")
        let lyricLine = LyricLine(startMs: 2_000, text: "Starlight on the pier")
        let doc = LyricDocument(sourceLanguage: "en", sourceFormat: .lrc, lines: [creditLine, lyricLine])
        try await store.save(document: doc, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id))

        let client = MockAIStudyClient()
        client.translationHandler = { lines, _, _, _ in
            lines.map { AITranslationLineItem(lineId: $0.id, translation: "作词者：示例作者") }
        }
        let service = StudyTestHelper.makeService(store: store, client: client)
        let task = AIStudyBatchTaskKind.translation(targetLanguage: "zh-Hans")

        let preview = try await service.generatePreview(
            for: doc,
            task: task,
            request: .regenerate(lineIds: [creditLine.id], completedBatches: AIStudyPreviewCache())
        )
        #expect(client.translationBatchCalls == [[creditLine.id]])
        #expect(preview[0].generatedText == "作词者：示例作者")
        #expect(preview[0].skipReason == nil)
        #expect(preview[0].isSelected == true)
        #expect(preview[1].generatedText.isEmpty)
    }

    @Test("显式 regenerate 目标行在缓存未命中或 AI 漏返回时不回退注入 localSkipped")
    func explicitRegenerateMissingResponseDoesNotFallbackToLocalSkip() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let creditLine = LyricLine(startMs: 0, text: "作词 : Sample Writer")
        let sectionLine = LyricLine(startMs: 500, text: "[Chorus]")
        let lyricLine = LyricLine(startMs: 2_000, text: "Starlight on the pier")
        let doc = LyricDocument(
            sourceLanguage: "en",
            sourceFormat: .lrc,
            lines: [creditLine, sectionLine, lyricLine]
        )
        try await store.save(document: doc, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id))

        let client = MockAIStudyClient()
        // 模拟 AI 遗漏返回目标行。
        client.translationHandler = { _, _, _, _ in [] }
        let service = StudyTestHelper.makeService(store: store, client: client)
        let task = AIStudyBatchTaskKind.translation(targetLanguage: "zh-Hans")

        let cachedBefore = try await service.cachedPreview(
            for: doc,
            task: task,
            request: .regenerate(lineIds: [creditLine.id], completedBatches: AIStudyPreviewCache())
        )
        #expect(cachedBefore[0].generatedText.isEmpty)
        #expect(cachedBefore[0].skipReason == nil)
        #expect(cachedBefore[0].isSelected == false)
        // 非目标行的本地跳过标记仍保留。
        #expect(cachedBefore[1].skipReason == .sectionOrNonVocalMarker)

        let regenerated = try await service.generatePreview(
            for: doc,
            task: task,
            request: .regenerate(lineIds: [creditLine.id], completedBatches: AIStudyPreviewCache())
        )
        #expect(client.translationBatchCalls == [[creditLine.id]])
        #expect(regenerated[0].generatedText.isEmpty)
        #expect(regenerated[0].skipReason == nil)
        #expect(regenerated[0].isSelected == false)
        #expect(regenerated[1].skipReason == .sectionOrNonVocalMarker)
    }

    @Test("extractKeyStudyPoints 自动过滤制作信息与结构标记；全标记文档安全回退")
    func extractKeyStudyPointsFiltersNonLyricLines() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let credit = LyricLine(startMs: 0, text: "混音师 Mixing Engineer：Alpha Studio")
        let marker = LyricLine(startMs: 500, text: "[Verse 1]")
        let body1 = LyricLine(startMs: 1_000, text: "朝の光が窓辺に届く")
        let body2 = LyricLine(startMs: 3_000, text: "遠い港へ風が吹く")
        let doc = LyricDocument(
            sourceLanguage: "ja",
            sourceFormat: .lrc,
            lines: [credit, marker, body1, body2]
        )

        let client = KeyPointsCaptureClient()
        let service = AIStudyWorkflowService(
            store: store,
            aiClient: client,
            configurationProvider: { AIConfiguration(preset: .openAI, modelName: "mock-model") },
            apiKeyProvider: { "mock-key-for-tests" }
        )

        _ = try await service.extractKeyStudyPoints(for: doc)
        #expect(client.keyPointCalls == [[body1.id, body2.id]])

        // 极端文档全为标记行时，安全回退为全部非空行，不发空数组。
        let onlyMarkersDoc = LyricDocument(
            sourceLanguage: "zh",
            sourceFormat: .lrc,
            lines: [credit, marker]
        )
        _ = try await service.extractKeyStudyPoints(for: onlyMarkersDoc)
        #expect(client.keyPointCalls.last == [credit.id, marker.id])
    }
}
