import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// 导入工作流集成测试：YRC + ytlrc + yromalrc 直通、TTML 直通、无损逐字合并落库、
// 生词本/绑定保留及 expectedRevision 并发冲突拒绝（全部采用原创虚构歌词）。

@Suite("导入工作流：YRC 直通与无损逐字合并")
struct WordTimingMergeWorkflowTests {

    private static let sampleYRC = """
    {"t":0,"c":[{"tx":"作词：虚构词人"}]}
    [1000,3000](1000,1400,0)青い(2400,1600,0)紙船
    [5000,3000](5000,1500,0)白い(6500,1500,0)灯台
    """

    private static let sampleYTLRC = """
    [00:01.000]蓝色纸船
    [00:05.000]白色灯塔
    """

    private static let sampleYROMALRC = """
    [00:01.000]a o i ka mi bu ne
    [00:05.000]shi ro i tou dai
    """

    private static let sampleTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xml:lang="ja">
      <body>
        <div>
          <p begin="0:01.000" end="0:04.000" ttm:agent="v1">
            <span begin="0:01.000" end="0:02.400">青い</span><span begin="0:02.400" end="0:04.000">紙船</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">蓝色纸船</span>
            <span ttm:role="x-roman" xml:lang="ja-Latn">aoi kamibune</span>
          </p>
          <p begin="0:05.000" end="0:08.000" ttm:agent="v1">
            <span begin="0:05.000" end="0:06.500">白い</span><span begin="0:06.500" end="0:08.000">灯台</span>
          </p>
        </div>
      </body>
    </tt>
    """

    @Test("YRC + ytlrc + yromalrc 直通导入预览、内置译注双开关与落库确认")
    func yrcAlignedAnnotationsImportAndToggleRoundTrip() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        let preview = try await service.ingest(
            fileData: Data(Self.sampleYRC.utf8),
            filename: "harbor.yrc",
            alignedTranslatedLRC: Self.sampleYTLRC,
            alignedRomanizedLRC: Self.sampleYROMALRC
        )
        #expect(preview.sourceFormat == .yrc)
        #expect(preview.isImportable)
        #expect(preview.pairedTimestampsAvailable == false)
        #expect(preview.wordTimedLineCount == 2)
        #expect(preview.embeddedTranslationLineCount == 2)
        #expect(preview.embeddedPronunciationLineCount == 2)
        #expect(preview.pronunciationLineCount == 2)
        #expect(preview.wordTimingMerge == nil)
        #expect(preview.commitMode == .replaceBinding)

        // 关闭内置注音、保留内置译文，验证投影开关对 YRC 挂载译注生效。
        let toggled = try #require(await service.setIncludeEmbeddedPronunciations(false))
        #expect(toggled.includeEmbeddedTranslations == true)
        #expect(toggled.includeEmbeddedPronunciations == false)
        #expect(toggled.pronunciationLineCount == 0)

        let confirmation = try await service.confirmImport()
        #expect(confirmation.didMergeWordTimings == false)
        let saved = try #require(await store.document(id: confirmation.document.id))
        let wordLines = saved.lines.filter { $0.wordSpans?.isEmpty == false }
        #expect(wordLines.count == 2)
        #expect(wordLines[0].translations["zh-Hans"]?.text == "蓝色纸船")
        #expect(wordLines[0].translations["zh-Hans"]?.source == .imported)
        #expect(wordLines[0].pronunciation == nil)
        #expect(wordLines[1].translations["zh-Hans"]?.text == "白色灯塔")
    }

    @Test("TTML 导入直通内置译注链路，不触发 LRC 成对双语合成")
    func ttmlDirectPassThroughBypassesLRCBilingual() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        let preview = try await service.ingest(
            fileData: Data(Self.sampleTTML.utf8),
            filename: "harbor.ttml",
            alignedTranslatedLRC: Self.sampleYTLRC,
            alignedRomanizedLRC: Self.sampleYROMALRC
        )
        #expect(preview.sourceFormat == .ttml)
        #expect(preview.pairedTimestampsAvailable == false)
        #expect(preview.bilingual == nil)
        #expect(preview.embeddedTranslationLineCount == 1)
        #expect(preview.embeddedPronunciationLineCount == 1)
        #expect(preview.wordTimedLineCount == 2)
    }

    private struct SeededStudyFixture {
        let document: LyricDocument
        let binding: SongBinding
        let lineIds: [UUID]
        let manualTrans: Translation
        let aiPron: LinePronunciation
        let studyNote: LineStudyNote
    }

    private static func seedRichExistingDocument(
        in store: GRDBLyricsStore
    ) async throws -> SeededStudyFixture {
        let line1Id = UUID()
        let line2Id = UUID()
        let line3Id = UUID()
        let manualTrans = Translation(text: "人工精译蓝色纸船", source: .manual)
        let aiPron = LinePronunciation(style: .romaji, text: "aoi kamibune", source: .ai(model: "mock"))
        let studyNote = LineStudyNote(
            grammarSummary: "形容词连体修饰",
            singingTips: "尾音渐弱",
            source: .manual(),
            updatedAt: "2026-01-02T00:00:00Z"
        )
        let existingDoc = LyricDocument(
            revision: 2,
            sourceLanguage: "ja",
            sourceFormat: .lrc,
            sourceOffsetMs: 100,
            originalFilename: "manual.lrc",
            metadata: ["ti": ["虚构港湾"]],
            lines: [
                LyricLine(
                    id: line1Id,
                    startMs: 1_000,
                    text: "青い紙船",
                    translations: ["zh-Hans": manualTrans],
                    pronunciation: aiPron,
                    studyNote: studyNote
                ),
                LyricLine(id: line2Id, startMs: 5_000, text: "白い灯台"),
                LyricLine(id: line3Id, startMs: 9_000, text: "手工补充的尾声")
            ]
        )
        let existingBinding = SongBinding(
            track: Fixture.trackA,
            lyricDocumentId: existingDoc.id,
            userDelayMs: 420,
            titleHint: "虚构港湾",
            artistHint: "虚构歌手",
            durationHintMs: 195_000
        )
        try await store.save(document: existingDoc, binding: existingBinding)

        let vocabEntry = VocabularyEntry(
            surface: "紙船",
            lemma: "紙船",
            reading: "kamibune",
            language: "ja",
            generalMeaning: "纸船"
        )
        let vocabOccurrence = VocabularyOccurrence(
            entryId: vocabEntry.id,
            lyricDocumentId: existingDoc.id,
            lineId: line1Id,
            utf16Location: 2,
            utf16Length: 2,
            surfaceInLine: "紙船",
            contextualMeaning: "蓝色纸船",
            lineTextSnapshot: "青い紙船"
        )
        _ = try await store.saveVocabulary(entry: vocabEntry, occurrence: vocabOccurrence)
        return SeededStudyFixture(
            document: existingDoc,
            binding: existingBinding,
            lineIds: [line1Id, line2Id, line3Id],
            manualTrans: manualTrans,
            aiPron: aiPron,
            studyNote: studyNote
        )
    }

    @Test("已有绑定文档时默认无损合并：保留稳定 UUID、人工译文、AI 注音、整句笔记、生词本与 userDelayMs")
    func mergeWordTimingsPreservesAllUserStudyDataAndBinding() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let seeded = try await Self.seedRichExistingDocument(in: store)
        let existingDoc = seeded.document
        let existingBinding = seeded.binding
        let (line1Id, line2Id, line3Id) = (seeded.lineIds[0], seeded.lineIds[1], seeded.lineIds[2])

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(
            target: Fixture.targetA(),
            provenance: FetchProvenance(
                provider: "amll-ttml-db",
                externalRef: "amll:1001",
                matchKind: .userConfirmed,
                queryTitle: "虚构港湾"
            )
        )
        let preview = try await service.ingest(
            fileData: Data(Self.sampleYRC.utf8),
            filename: "harbor.yrc",
            alignedTranslatedLRC: Self.sampleYTLRC,
            alignedRomanizedLRC: Self.sampleYROMALRC
        )

        let mergePreview = try #require(preview.wordTimingMerge)
        #expect(mergePreview.existingDocumentId == existingDoc.id)
        #expect(mergePreview.existingRevision == 2)
        #expect(mergePreview.existingUserDelayMs == 420)
        #expect(mergePreview.totalTargetLines == 3)
        #expect(mergePreview.matchedExactCount == 2)
        #expect(mergePreview.unmatchedCount == 1)
        #expect(mergePreview.existingTranslationCount == 1)
        #expect(mergePreview.existingPronunciationCount == 1)
        #expect(mergePreview.existingStudyNoteCount == 1)
        #expect(mergePreview.canApply)
        #expect(preview.commitMode == .mergeWordTimings)
        #expect(await service.activeCommitMode() == .mergeWordTimings)

        // 确认无损合并。
        let confirmation = try await service.confirmImport()
        #expect(confirmation.didMergeWordTimings == true)
        #expect(confirmation.document.id == existingDoc.id)
        #expect(confirmation.document.revision == 3)
        #expect(confirmation.binding == existingBinding)
        #expect(confirmation.replacedBinding == nil)
        #expect(confirmation.documentsLosingLastBinding.isEmpty)

        // 核实库中只有原文档（未产生多余文档）且所有人工/AI 成果与绑定延迟完好保留。
        #expect(try await store.allDocuments().count == 1)
        let storedDoc = try #require(await store.document(id: existingDoc.id))
        #expect(storedDoc.revision == 3)
        #expect(storedDoc.sourceFormat == .lrc)
        #expect(storedDoc.sourceOffsetMs == 100)
        #expect(storedDoc.hasFetchProvenance == false)
        #expect(storedDoc.lines[0].id == line1Id)
        #expect(storedDoc.lines[0].text == "青い紙船")
        #expect(storedDoc.lines[0].translations["zh-Hans"] == seeded.manualTrans)
        #expect(storedDoc.lines[0].pronunciation == seeded.aiPron)
        #expect(storedDoc.lines[0].studyNote == seeded.studyNote)
        #expect(storedDoc.lines[0].wordSpans?.count == 2)
        #expect(storedDoc.lines[1].id == line2Id)
        #expect(storedDoc.lines[1].wordSpans?.count == 2)
        #expect(storedDoc.lines[2].id == line3Id)
        #expect(storedDoc.lines[2].wordSpans == nil)

        let storedBinding = try #require(await store.binding(for: Fixture.trackA))
        #expect(storedBinding.userDelayMs == 420)
        #expect(storedBinding.titleHint == "虚构港湾")

        let storedOccurrences = try await store.vocabularyOccurrences(forDocumentId: existingDoc.id)
        #expect(storedOccurrences.count == 1)
        #expect(storedOccurrences[0].lineId == line1Id)
        #expect(storedOccurrences[0].utf16Location == 2)
        #expect(storedOccurrences[0].utf16Length == 2)
    }

    @Test("expectedRevision 并发冲突拒绝：预览期间原文档被另一窗口编辑，合并确认抛 revisionConflict 且不覆盖")
    func mergeRejectsStaleRevisionWhenDocumentConcurrentlyEdited() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let line1Id = UUID()
        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            lines: [LyricLine(id: line1Id, startMs: 1_000, text: "青い紙船")]
        )
        let binding = SongBinding(
            track: Fixture.trackA,
            lyricDocumentId: existingDoc.id,
            userDelayMs: 100
        )
        try await store.save(document: existingDoc, binding: binding)

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(Self.sampleYRC.utf8),
            filename: "harbor.yrc"
        )
        #expect(preview.commitMode == .mergeWordTimings)

        // 模拟另一窗口并发编辑并保存为 revision 2。
        var concurrentEdit = existingDoc
        concurrentEdit.revision = 2
        concurrentEdit.lines[0].translations["zh-Hans"] = Translation(text: "并发窗口人工译文", source: .manual)
        try await store.updateDocument(concurrentEdit)

        // 此时合并确认应因 expectedRevision(1) != storedRevision(2) 被原子拒绝。
        await expectImportError(
            .revisionConflict(documentId: existingDoc.id, storedRevision: 2, submittedRevision: 2)
        ) {
            _ = try await service.confirmImport()
        }

        // 会话保持打开，且另一窗口的修订未被覆盖。
        #expect(await service.currentPhase == .open)
        let latest = try #require(await store.document(id: existingDoc.id))
        #expect(latest.revision == 2)
        #expect(latest.lines[0].translations["zh-Hans"]?.text == "并发窗口人工译文")
        #expect(latest.lines[0].wordSpans == nil)
    }

    @Test("可显式切换回 .replaceBinding 替换绑定；自动路径 confirmImportIfUnbound 永不改写已有文档")
    func switchToReplaceBindingAndAutoImportNeverMutatesExisting() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            lines: [LyricLine(startMs: 1_000, text: "青い紙船")]
        )
        try await store.save(
            document: existingDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: existingDoc.id, userDelayMs: 300)
        )

        // 1) 自动落位路径：即使预览默认了 .mergeWordTimings，confirmImportIfUnbound 仍返回 nil 且零写入。
        let autoService = ImportWorkflowService(store: store)
        try await autoService.openImportSession(target: Fixture.targetA())
        let autoPreview = try await autoService.ingest(
            fileData: Data(Self.sampleTTML.utf8),
            filename: "harbor.ttml"
        )
        #expect(autoPreview.commitMode == .mergeWordTimings)
        let autoResult = try await autoService.confirmImportIfUnbound(isValid: { true })
        #expect(autoResult == nil)
        #expect(try await store.document(id: existingDoc.id)?.wordSpansCount == 0)

        // 2) 手动导入：用户显式切回 .replaceBinding → 创建新文档替换绑定，旧文档保留。
        let manualService = ImportWorkflowService(store: store)
        try await manualService.openImportSession(target: Fixture.targetA())
        _ = try await manualService.ingest(
            fileData: Data(Self.sampleTTML.utf8),
            filename: "harbor.ttml"
        )
        let switched = try #require(await manualService.setCommitMode(.replaceBinding))
        #expect(switched.commitMode == .replaceBinding)
        let confirmation = try await manualService.confirmImport()
        #expect(confirmation.didMergeWordTimings == false)
        #expect(confirmation.document.id != existingDoc.id)
        #expect(confirmation.replacedBinding?.lyricDocumentId == existingDoc.id)
        #expect(try await store.allDocuments().count == 2)
    }

    @Test("零匹配行时默认 .replaceBinding，请求切入 .mergeWordTimings 保持安全回落")
    func zeroMatchedLinesDisablesMergeCommitMode() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            lines: [LyricLine(startMs: 1_000, text: "完全不重合的原有歌词")]
        )
        try await store.save(
            document: existingDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: existingDoc.id)
        )

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(Self.sampleTTML.utf8),
            filename: "different.ttml"
        )
        let mergePreview = try #require(preview.wordTimingMerge)
        #expect(mergePreview.matchedExactCount == 0)
        #expect(mergePreview.canApply == false)
        #expect(preview.commitMode == .replaceBinding)

        let attempted = try #require(await service.setCommitMode(.mergeWordTimings))
        #expect(attempted.commitMode == .replaceBinding)
        #expect(await service.activeCommitMode() == .replaceBinding)
    }
}

private extension LyricDocument {
    var wordSpansCount: Int {
        lines.filter { $0.wordSpans?.isEmpty == false }.count
    }
}
