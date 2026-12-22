import Foundation
import Testing
import ShinAIProvider
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// 导入预览逐字覆盖率统计与干净歌词正文投影单测（全部使用原创虚构歌词）。

@Suite("导入预览逐字覆盖率与正文投影")
struct ImportPreviewCoverageTests {

    private static let fullWordTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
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
        </div>
      </body>
    </tt>
    """

    private static let partialWordTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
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
            <span ttm:role="x-bg"><span begin="0:07.000" end="0:08.000">遠くの風</span></span>
          </p>
          <p begin="0:09.000" end="0:12.000" ttm:agent="v2">
            夜明けの海港
          </p>
        </div>
      </body>
    </tt>
    """

    private static let lineOnlyTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml" xml:lang="zh-Hans">
      <body>
        <div>
          <p begin="0:01.000" end="0:04.000">纸船驶出清晨港湾</p>
          <p begin="0:05.000" end="0:08.000">灯塔照亮远方水面</p>
        </div>
      </body>
    </tt>
    """

    @Test("完整逐字与部分逐字 TTML 覆盖率准确，且背景和声与缺失逐字行清晰投影")
    func fullAndPartialWordTimedTTMLCoverage() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        // 1) 完整逐字 TTML。
        let fullPreview = try await service.ingest(
            fileData: Data(Self.fullWordTTML.utf8),
            filename: "full.ttml"
        )
        #expect(fullPreview.expectsWordTimings)
        #expect(fullPreview.nonBlankLineCount == 2)
        #expect(fullPreview.wordTimedLineCount == 2)
        #expect(fullPreview.missingWordTimingLineCount == 0)
        #expect(fullPreview.previewLines.count == 2)
        #expect(fullPreview.previewLines.allSatisfy { $0.hasWordSpans })
        #expect(fullPreview.previewLines[0].text == "青い紙船")
        #expect(fullPreview.previewLines[0].translationText == "蓝色纸船")
        #expect(fullPreview.previewLines[0].pronunciationText == "aoi kamibune")
        #expect(!fullPreview.previewLines[0].isBackground)

        // 2) 部分逐字 TTML（含背景和声行 + 1 句无逐字时间轴行）。
        let partialPreview = try await service.ingest(
            fileData: Data(Self.partialWordTTML.utf8),
            filename: "partial.ttml"
        )
        #expect(partialPreview.expectsWordTimings)
        #expect(partialPreview.nonBlankLineCount == 4)
        #expect(partialPreview.wordTimedLineCount == 3)
        #expect(partialPreview.missingWordTimingLineCount == 1)
        #expect(partialPreview.previewLines.count == 4)

        let backgroundLines = partialPreview.previewLines.filter(\.isBackground)
        #expect(backgroundLines.count == 1)
        #expect(backgroundLines.first?.text == "遠くの風")
        #expect(backgroundLines.first?.hasWordSpans == true)

        let missingLines = partialPreview.previewLines.filter { !$0.hasWordSpans }
        #expect(missingLines.count == 1)
        #expect(missingLines.first?.text == "夜明けの海港")
        #expect(missingLines.first?.startMs == 9_000)
    }

    @Test("AMLL 来源或 TTML 实际 0 句逐字时标记 expectsWordTimings 且 missingWordTimingLineCount 等于有效句数")
    func amllAndLineOnlyTTMLReportZeroWordTimingCoverage() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)

        // 1) 无逐字 TTML（即使无 provenance 也因 .ttml 格式期望逐字）。
        try await service.openImportSession(target: Fixture.targetA())
        let ttmlPreview = try await service.ingest(
            fileData: Data(Self.lineOnlyTTML.utf8),
            filename: "line-only.ttml"
        )
        #expect(ttmlPreview.expectsWordTimings)
        #expect(ttmlPreview.nonBlankLineCount == 2)
        #expect(ttmlPreview.wordTimedLineCount == 0)
        #expect(ttmlPreview.missingWordTimingLineCount == 2)
        #expect(ttmlPreview.previewLines.allSatisfy { !$0.hasWordSpans && $0.startMs != nil })
        await service.cancel()

        // 2) AMLL 来源注记但文件解析为普通行级 LRC：仍由 provenance.provider 判定 expectsWordTimings == true。
        let amllProvenance = FetchProvenance(
            provider: FetchProvenance.amllTtmlDbProvider,
            externalRef: "amll-ttml-db:raw:demo-line-only.ttml",
            matchKind: .userConfirmed,
            queryTitle: "原创港湾晨曲",
            queryArtist: "纸灯乐团"
        )
        try await service.openImportSession(target: Fixture.targetA(), provenance: amllProvenance)
        let plainLRC = """
        [00:01.00]纸船驶出清晨港湾
        [00:05.00]灯塔照亮远方水面
        """
        let amllLRCPreview = try await service.ingest(
            fileData: Data(plainLRC.utf8),
            filename: "amll-fallback.lrc"
        )
        #expect(amllLRCPreview.sourceFormat == .lrc)
        #expect(amllLRCPreview.expectsWordTimings)
        #expect(amllLRCPreview.nonBlankLineCount == 2)
        #expect(amllLRCPreview.wordTimedLineCount == 0)
        #expect(amllLRCPreview.missingWordTimingLineCount == 2)
    }

    @Test("空白间奏行不误报缺逐字，且普通 LRC 与内嵌 JSON 制作人行均输出干净人类可读预览")
    func blankInterludeLinesDoNotCauseFalseMissingAndNeteaseJSONProjectsCleanly() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        // 1) 增强型逐字 LRC 含空白间奏行：空白行不计入 nonBlankLineCount，不误报缺少逐字。
        let enhancedWithBlank = [
            "[00:01.00]<00:01.00>清晨<00:02.00>纸船<00:03.00>启航",
            "[00:04.00]",
            "[00:05.00]" + "   ",
            "[00:06.00]<00:06.00>远岸<00:07.00>微风<00:08.00>轻扬"
        ].joined(separator: "\n")
        let enhancedPreview = try await service.ingest(
            fileData: Data(enhancedWithBlank.utf8),
            filename: "enhanced.lrc"
        )
        #expect(enhancedPreview.sourceFormat == .lrc)
        #expect(!enhancedPreview.expectsWordTimings)
        #expect(enhancedPreview.totalLineCount == 4)
        #expect(enhancedPreview.nonBlankLineCount == 2)
        #expect(enhancedPreview.wordTimedLineCount == 2)
        #expect(enhancedPreview.missingWordTimingLineCount == 0)
        #expect(enhancedPreview.previewLines.map(\.text) == ["清晨纸船启航", "远岸微风轻扬"])

        // 2) 普通行级 LRC 含网易云 JSON 制作人行与未打轴行：解析后预览为干净文本，绝无原始 JSON。
        let neteaseLRC = """
        {"t":0,"c":[{"tx":"作曲: "},{"tx":"白川夏"}]}
        [00:02.00]纸舟穿过晨雾河湾
        [00:06.00]
        未打轴的原创尾声
        """
        let neteasePreview = try await service.ingest(
            fileData: Data(neteaseLRC.utf8),
            filename: "netease.lrc"
        )
        #expect(!neteasePreview.expectsWordTimings)
        #expect(neteasePreview.nonBlankLineCount == 3)
        #expect(neteasePreview.wordTimedLineCount == 0)
        #expect(neteasePreview.previewLines.map(\.text) == ["作曲: 白川夏", "纸舟穿过晨雾河湾", "未打轴的原创尾声"])
        #expect(neteasePreview.previewLines.allSatisfy { !$0.text.contains("{") && !$0.text.contains("\"tx\"") })
        #expect(neteasePreview.previewLines[2].startMs == nil)
    }

    @Test("previewLines 实时反映内置译注开关、双语映射与 AI 补全状态")
    func previewLinesReflectEmbeddedTogglesBilingualAndAIAnnotations() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        let aiService = StudyTestHelper.makeService(store: store, client: MockAIStudyClient())
        try await service.openImportSession(target: Fixture.targetA())

        // 1) TTML 内置译注开关 + AI 补全反映到 previewLines。
        let initial = try await service.ingest(
            fileData: Data(Self.fullWordTTML.utf8),
            filename: "full.ttml"
        )
        #expect(initial.previewLines[0].translationText == "蓝色纸船")
        #expect(initial.previewLines[0].pronunciationText == "aoi kamibune")

        let noEmbeddedTrans = try #require(await service.setIncludeEmbeddedTranslations(false))
        #expect(noEmbeddedTrans.previewLines[0].translationText == nil)
        #expect(noEmbeddedTrans.previewLines[0].pronunciationText == "aoi kamibune")

        let noEmbeddedBoth = try #require(await service.setIncludeEmbeddedPronunciations(false))
        #expect(noEmbeddedBoth.previewLines[0].pronunciationText == nil)

        let draft = try #require(await service.currentDraftDocumentForStudy())
        let aiItems = try await aiService.generatePreview(
            for: draft, task: .translation(targetLanguage: "zh-Hans")
        )
        let mergedTrans = AIStudyWorkflowService.mergedTranslations(
            in: draft, items: aiItems, language: "zh-Hans"
        )
        let afterAI = try #require(await service.applyStudyAnnotations(
            pronunciations: [:], translations: mergedTrans, language: "zh-Hans", expectedDocument: draft
        ))
        #expect(afterAI.previewLines[0].translationText == "译-青い紙船")
        #expect(afterAI.previewLines[1].translationText == "译-白い灯台")

        // 2) 双语成对 LRC 开启后，previewLines 投影合并后的原文与译文。
        let pairedLRC = """
        [00:01.00]Harbor wind begins to sing
        [00:01.00]港湾微风轻轻唱起
        [00:05.00]Paper lantern lights the pier
        [00:05.00]纸灯照亮安静码头
        """
        let beforeBilingual = try await service.ingest(
            fileData: Data(pairedLRC.utf8),
            filename: "paired.lrc"
        )
        #expect(beforeBilingual.previewLines.count == 4)

        let afterBilingual = try #require(await service.setBilingualMode(.pairedTimestamps))
        #expect(afterBilingual.nonBlankLineCount == 2)
        #expect(afterBilingual.previewLines.count == 2)
        #expect(afterBilingual.previewLines[0].text == "Harbor wind begins to sing")
        #expect(afterBilingual.previewLines[0].translationText == "港湾微风轻轻唱起")
        #expect(afterBilingual.previewLines[1].text == "Paper lantern lights the pier")
        #expect(afterBilingual.previewLines[1].translationText == "纸灯照亮安静码头")
    }
}
