import Foundation
import Testing
import ShinAIProvider
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// v0.2.0 导入预览内置双语/注音直通、AI 跳过及解析错误映射测试（全部为原创虚构歌词）。

@Suite("富格式导入预览与内置译注直通")
struct RichImportWorkflowTests {

    private static let sampleTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
        xml:lang="ja">
      <body>
        <div>
          <p begin="0:01.000" end="0:04.000" ttm:agent="v1">
            <span begin="0:01.000" end="0:02.500">青い</span><span begin="0:02.500" end="0:04.000">紙船</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">蓝色纸船</span>
            <span ttm:role="x-roman" xml:lang="ja-Latn">aoi kamibune</span>
          </p>
          <p begin="0:05.000" end="0:08.000" ttm:agent="v1">
            <span begin="0:05.000" end="0:06.500">白い</span><span begin="0:06.500" end="0:08.000">灯台</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">白色灯塔</span>
          </p>
          <p begin="0:09.000" end="0:12.000" ttm:agent="v2">
            夜明けの海港
          </p>
        </div>
      </body>
    </tt>
    """

    private static func samplePlaintextKRC() -> Data {
        let languageJSON = """
        {
          "version": 1,
          "content": [
            {"type": 0, "language": 0, "lyricContent": [["a", "sa"], ["ka", "ze"]]},
            {"type": 1, "language": 0, "lyricContent": [["清晨微光"], ["海风轻拂"]]}
          ]
        }
        """
        let base64 = Data(languageJSON.utf8).base64EncodedString()
        let text = """
        [ti:晨风灯塔]
        [language:\(base64)]
        [1000,1500]<0,700,0>朝<700,800,0>光
        [3000,1500]<0,600,0>風<600,900,0>音
        """
        return Data(text.utf8)
    }

    @Test("TTML 与明文 KRC 预览计数准确：内置译文、内置注音与逐字行统计")
    func embeddedCountsForTTMLAndPlaintextKRC() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        let ttmlPreview = try await service.ingest(fileData: Data(Self.sampleTTML.utf8), filename: "harbor.ttml")
        #expect(ttmlPreview.sourceFormat == .ttml)
        #expect(ttmlPreview.totalLineCount == 3)
        #expect(ttmlPreview.embeddedTranslationLineCount == 2)
        #expect(ttmlPreview.embeddedPronunciationLineCount == 1)
        #expect(ttmlPreview.wordTimedLineCount == 2)
        #expect(ttmlPreview.pronunciationLineCount == 1)
        #expect(ttmlPreview.includeEmbeddedTranslations)
        #expect(ttmlPreview.includeEmbeddedPronunciations)
        #expect(await service.includeEmbeddedTranslations)
        #expect(await service.includeEmbeddedPronunciations)

        let krcPreview = try await service.ingest(fileData: Self.samplePlaintextKRC(), filename: "harbor.krc")
        #expect(krcPreview.sourceFormat == .krc)
        #expect(krcPreview.embeddedTranslationLineCount == 2)
        #expect(krcPreview.embeddedPronunciationLineCount == 2)
        #expect(krcPreview.wordTimedLineCount == 2)
        #expect(krcPreview.pronunciationLineCount == 2)
    }

    @Test("内置双语/注音双开关独立幂等：不破坏原文档、不误删 AI 注解、按生效状态落库")
    func embeddedTogglesAreIdempotentAndPreserveAIAnnotations() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        let client = MockAIStudyClient()
        let aiService = StudyTestHelper.makeService(store: store, client: client)

        try await service.openImportSession(target: Fixture.targetA())
        _ = try await service.ingest(fileData: Data(Self.sampleTTML.utf8), filename: "harbor.ttml")

        // 默认开启时，预览草稿保留源文档自带 .imported 译文与注音；AI 补齐自动跳过已保留行。
        let draftWithEmbedded = try #require(await service.currentDraftDocumentForStudy())
        let line1ID = draftWithEmbedded.lines[0].id
        let line2ID = draftWithEmbedded.lines[1].id
        let line3ID = draftWithEmbedded.lines[2].id
        #expect(draftWithEmbedded.lines[0].translations["zh-Hans"]?.text == "蓝色纸船")
        #expect(draftWithEmbedded.lines[0].pronunciation?.text == "aoi kamibune")

        let missingTrans = AIStudyWorkflowService.missingLineIDs(
            for: draftWithEmbedded, task: .translation(targetLanguage: "zh-Hans")
        )
        #expect(!missingTrans.contains(line1ID))
        #expect(!missingTrans.contains(line2ID))
        #expect(missingTrans == Set([line3ID]))
        let missingPron = AIStudyWorkflowService.missingLineIDs(
            for: draftWithEmbedded, task: .pronunciation(.romaji)
        )
        #expect(!missingPron.contains(line1ID))
        #expect(missingPron == Set([line2ID, line3ID]))

        // 用 AI 补齐缺失的第 3 行译文与第 2/3 行注音。
        let transItems = try await aiService.generatePreview(
            for: draftWithEmbedded, task: .translation(targetLanguage: "zh-Hans")
        )
        let mergedTrans = AIStudyWorkflowService.mergedTranslations(
            in: draftWithEmbedded, items: transItems, language: "zh-Hans"
        )
        let afterAITrans = try #require(await service.applyStudyAnnotations(
            pronunciations: [:], translations: mergedTrans, language: "zh-Hans", expectedDocument: draftWithEmbedded
        ))
        #expect(afterAITrans.aiTranslationLineCount == 1)

        let draftAfterTrans = try #require(await service.currentDraftDocumentForStudy())
        let pronItems = try await aiService.generatePreview(
            for: draftAfterTrans, task: .pronunciation(.romaji)
        )
        let mergedPron = AIStudyWorkflowService.mergedPronunciations(
            in: draftAfterTrans, items: pronItems, style: .romaji, modelName: "mock-model"
        )
        let afterAIPron = try #require(await service.applyStudyAnnotations(
            pronunciations: mergedPron, translations: [:], language: "zh-Hans", expectedDocument: draftAfterTrans
        ))
        #expect(afterAIPron.pronunciationLineCount == 3)

        // 关闭内置译文（幂等调用两次）：仅滤除源文档 .imported 译文，保留 AI 新生成的第 3 行译文与全部注音。
        _ = await service.setIncludeEmbeddedTranslations(false)
        let noEmbeddedTransPreview = try #require(await service.setIncludeEmbeddedTranslations(false))
        #expect(noEmbeddedTransPreview.includeEmbeddedTranslations == false)
        #expect(noEmbeddedTransPreview.includeEmbeddedPronunciations == true)
        #expect(noEmbeddedTransPreview.embeddedTranslationLineCount == 2)
        #expect(noEmbeddedTransPreview.aiTranslationLineCount == 1)
        #expect(noEmbeddedTransPreview.pronunciationLineCount == 3)

        let draftNoEmbeddedTrans = try #require(await service.currentDraftDocumentForStudy())
        #expect(draftNoEmbeddedTrans.lines[0].translations.isEmpty)
        #expect(draftNoEmbeddedTrans.lines[1].translations.isEmpty)
        #expect(draftNoEmbeddedTrans.lines[2].translations["zh-Hans"]?.text == "译-夜明けの海港")
        #expect(draftNoEmbeddedTrans.lines[0].pronunciation?.text == "aoi kamibune")

        // 关闭内置注音：仅滤除源文档 .imported() 注音，保留 AI 生成的第 2/3 行注音。
        let noEmbeddedPronPreview = try #require(await service.setIncludeEmbeddedPronunciations(false))
        #expect(noEmbeddedPronPreview.includeEmbeddedPronunciations == false)
        #expect(noEmbeddedPronPreview.embeddedPronunciationLineCount == 1)
        #expect(noEmbeddedPronPreview.pronunciationLineCount == 2)

        let draftBothOff = try #require(await service.currentDraftDocumentForStudy())
        #expect(draftBothOff.lines[0].pronunciation == nil)
        #expect(draftBothOff.lines[1].pronunciation?.source.kind == .ai)
        #expect(draftBothOff.lines[2].pronunciation?.source.kind == .ai)

        // 重新打开内置译文（保留关闭内置注音）：原始文档未破坏，内置译文完整恢复，AI 注解仍在。
        let restoredTransPreview = try #require(await service.setIncludeEmbeddedTranslations(true))
        #expect(restoredTransPreview.includeEmbeddedTranslations == true)
        #expect(restoredTransPreview.includeEmbeddedPronunciations == false)

        let confirmation = try await service.confirmImport()
        let saved = try #require(await store.document(id: confirmation.document.id))
        #expect(saved.lines[0].translations["zh-Hans"]?.text == "蓝色纸船")
        #expect(saved.lines[1].translations["zh-Hans"]?.text == "白色灯塔")
        #expect(saved.lines[2].translations["zh-Hans"]?.text == "译-夜明けの海港")
        #expect(saved.lines[0].pronunciation == nil)
        #expect(saved.lines[1].pronunciation?.source.kind == .ai)
        #expect(saved.lines[2].pronunciation?.source.kind == .ai)
    }

    @Test("先关内置译文再用 AI 补齐：草稿暴露缺失行，重开开关不覆盖 AI 译文")
    func disableEmbeddedThenAIFillPreservesAITranslations() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        let client = MockAIStudyClient()
        let aiService = StudyTestHelper.makeService(store: store, client: client)

        try await service.openImportSession(target: Fixture.targetA())
        _ = try await service.ingest(fileData: Data(Self.sampleTTML.utf8), filename: "harbor.ttml")

        // 先关闭内置译文 → 全部 3 行对 AI 补齐均为缺失。
        _ = await service.setIncludeEmbeddedTranslations(false)
        let draftOff = try #require(await service.currentDraftDocumentForStudy())
        #expect(AIStudyWorkflowService.missingLineIDs(
            for: draftOff, task: .translation(targetLanguage: "zh-Hans")
        ).count == 3)

        let transItems = try await aiService.generatePreview(
            for: draftOff, task: .translation(targetLanguage: "zh-Hans")
        )
        let mergedTrans = AIStudyWorkflowService.mergedTranslations(
            in: draftOff, items: transItems, language: "zh-Hans"
        )
        let afterAI = try #require(await service.applyStudyAnnotations(
            pronunciations: [:], translations: mergedTrans, language: "zh-Hans", expectedDocument: draftOff
        ))
        #expect(afterAI.aiTranslationLineCount == 3)

        // 反复开关内置译文：预览期 AI 译文始终保留，不被内置译文回退覆盖。
        _ = await service.setIncludeEmbeddedTranslations(true)
        _ = await service.setIncludeEmbeddedTranslations(false)
        let finalDraft = try #require(await service.currentDraftDocumentForStudy())
        #expect(finalDraft.lines[0].translations["zh-Hans"]?.text == "译-青い紙船")
        #expect(finalDraft.lines[1].translations["zh-Hans"]?.text == "译-白い灯台")
        #expect(finalDraft.lines[2].translations["zh-Hans"]?.text == "译-夜明けの海港")
    }

    @Test("ImportWorkflowError 映射：加密 KRC 与逐字超限透出清晰中文 errorDescription 且会话保持可重试")
    func encryptedKRCAndTooManyWordSpansErrorDescriptions() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        // 1) 加密二进制 KRC（krc1 魔数）。
        let encryptedKRC = Data([0x6B, 0x72, 0x63, 0x31, 0x10, 0x20, 0x30, 0x40])
        do {
            _ = try await service.ingest(fileData: encryptedKRC, filename: "locked.krc")
            Issue.record("加密 .krc 应抛出 unsupportedEncryptedFormat")
        } catch let error as ImportWorkflowError {
            #expect(error == .parseFailure(.unsupportedEncryptedFormat(formatName: "KRC")))
            let description = try #require(error.errorDescription)
            #expect(description == error.message)
            #expect(description.contains("加密"))
            #expect(description.contains(".krc"))
            #expect(description.contains("明文 KRC"))
        }
        #expect(await service.currentPhase == .open)

        // 2) 单行超过 1,000 个逐字时间片触发 tooManyWordSpans。
        let overLimitTokens = (0..<1_001).map { idx in "<\(idx * 10),10,0>字" }.joined()
        let overLimitKRC = Data("[1000,15000]\(overLimitTokens)\n".utf8)
        do {
            _ = try await service.ingest(fileData: overLimitKRC, filename: "dense.krc")
            Issue.record("超限逐字时间片应抛出 tooManyWordSpans")
        } catch let error as ImportWorkflowError {
            #expect(error == .parseFailure(.tooManyWordSpans(limit: 1_000, actual: 1_001)))
            let description = try #require(error.errorDescription)
            #expect(description == error.message)
            #expect(description.contains("1001"))
            #expect(description.contains("1000"))
        }
        #expect(await service.currentPhase == .open)

        // 失败后重选合法文件仍可直接成功导入。
        let recovered = try await service.ingest(fileData: Data(Self.sampleTTML.utf8), filename: "harbor.ttml")
        #expect(recovered.isImportable)
    }
}
