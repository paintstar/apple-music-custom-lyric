import Foundation
import Testing
import ShinAIProvider
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// 动态提交模式推荐、替换模式译文自动继承与句首/句尾纯语气叹词容错单测（100% 原创虚构歌名、歌手与歌词）。

@Suite("动态默认提交模式推荐：区分个人成果与在线获取原稿")
struct WordTimingMergeRecommendationTests {

    private static let incomingHarborTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xml:lang="en">
      <body><div>
        <p begin="0:01.000" end="0:04.000" ttm:agent="v1">
          <span begin="0:01.000" end="0:02.000">Silver </span>
          <span begin="0:02.050" end="0:03.000">harbor </span>
          <span begin="0:03.050" end="0:04.000">wakes</span>
        </p>
        <p begin="0:05.000" end="0:08.000" ttm:agent="v1">
          <span begin="0:05.000" end="0:06.200">Paper </span>
          <span begin="0:06.250" end="0:08.000">lanterns</span>
          <span ttm:role="x-bg"><span begin="0:07.200" end="0:08.200">softly</span></span>
        </p>
      </div></body>
    </tt>
    """

    private static func makeFetchedBaselineDocument(revision: Int = 1, recordedRevision: Int = 1) -> LyricDocument {
        let provenance = FetchProvenance(
            provider: "netease", externalRef: "netease:song:910203",
            matchKind: .userConfirmed, queryTitle: "纸灯夜航", queryArtist: "晨湾乐团"
        )
        var metadata = provenance.metadataFields(fetchedAt: "2026-03-01T00:00:00Z", revisionAtFetch: recordedRevision)
        metadata["ti"] = ["纸灯夜航"]
        return LyricDocument(
            revision: revision, sourceLanguage: "en", sourceFormat: .lrc, metadata: metadata,
            lines: [
                LyricLine(
                    startMs: 1_000, text: "Silver harbor wakes",
                    translations: ["zh-Hans": Translation(text: "银色海港苏醒", source: .imported)],
                    pronunciation: LinePronunciation(style: .ipa, text: "ˈsɪlvər ˈhɑːrbər weɪks", source: .imported())
                ),
                LyricLine(
                    startMs: 5_000, text: "Paper lanterns",
                    translations: ["zh-Hans": Translation(text: "盏盏纸灯", source: .imported)]
                )
            ]
        )
    }

    @Test("未经编辑且仅含 .imported 译注的在线获取文档默认推荐 .replaceBinding，替换后保留旧文档")
    func cleanOnlineFetchedDocumentRecommendsReplaceBinding() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let existingDoc = Self.makeFetchedBaselineDocument()
        let existingBinding = SongBinding(
            track: Fixture.trackA, lyricDocumentId: existingDoc.id,
            userDelayMs: 0, titleHint: "纸灯夜航", artistHint: "晨湾乐团"
        )
        try await store.save(document: existingDoc, binding: existingBinding)

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(Self.incomingHarborTTML.utf8), filename: "harbor-night.ttml"
        )

        let merge = try #require(preview.wordTimingMerge)
        #expect(merge.canApply)
        #expect(merge.existingTranslationCount == 2)
        #expect(merge.existingPronunciationCount == 1)
        #expect(merge.existingUserTranslationCount == 0)
        #expect(merge.existingUserPronunciationCount == 0)
        #expect(merge.existingIsManuallyImportedOrEdited == false)
        #expect(merge.existingHasUserStudyData == false)
        #expect(merge.recommendedCommitMode == .replaceBinding)
        #expect(preview.commitMode == .replaceBinding)
        #expect(await service.activeCommitMode() == .replaceBinding)

        let confirmation = try await service.confirmImport()
        #expect(confirmation.didMergeWordTimings == false)
        #expect(confirmation.document.id != existingDoc.id)
        #expect(confirmation.replacedBinding?.lyricDocumentId == existingDoc.id)
        #expect(try await store.allDocuments().count == 2)
        #expect(try await store.document(id: existingDoc.id) != nil)
    }

    @Test("新增任意个人学习成果、用户延迟、编辑修订或手动导入文档时默认推荐 .mergeWordTimings")
    func anyUserStudyDataOrManualEditSwitchesRecommendationToMerge() async throws {
        var manualTransDoc = Self.makeFetchedBaselineDocument()
        manualTransDoc.lines[0].translations["zh-Hans"] = Translation(text: "人工精修译文", source: .manual)
        try await Self.expectMergeRecommended(document: manualTransDoc, userDelayMs: 0, expectStudyData: true)

        var aiPronDoc = Self.makeFetchedBaselineDocument()
        aiPronDoc.lines[1].pronunciation = LinePronunciation(
            style: .ipa, text: "ˈpeɪpər ˈlæntərnz", source: .ai(model: "mock")
        )
        try await Self.expectMergeRecommended(document: aiPronDoc, userDelayMs: 0, expectStudyData: true)

        var noteDoc = Self.makeFetchedBaselineDocument()
        noteDoc.lines[0].studyNote = LineStudyNote(grammarSummary: "主谓短句", source: .manual())
        try await Self.expectMergeRecommended(document: noteDoc, userDelayMs: 0, expectStudyData: true)

        try await Self.expectMergeRecommended(
            document: Self.makeFetchedBaselineDocument(), userDelayMs: 0, addVocab: true, expectStudyData: true
        )
        try await Self.expectMergeRecommended(
            document: Self.makeFetchedBaselineDocument(), userDelayMs: -320, expectStudyData: true
        )
        try await Self.expectMergeRecommended(
            document: Self.makeFetchedBaselineDocument(revision: 2, recordedRevision: 1),
            userDelayMs: 0, expectStudyData: false
        )

        var manualImportedDoc = Self.makeFetchedBaselineDocument()
        manualImportedDoc.metadata = ["ti": ["手动导入纸灯夜航"]]
        try await Self.expectMergeRecommended(document: manualImportedDoc, userDelayMs: 0, expectStudyData: false)
    }

    @Test("在线获取歌词在导入预览期合入 AI 译文落库后递增 revision，后续导入逐字歌词默认推荐 .mergeWordTimings")
    func onlineFetchWithPreviewAITranslationIncrementsRevisionAndRecommendsMerge() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let provenance = FetchProvenance(
            provider: "netease", externalRef: "netease:song:910299",
            matchKind: .userConfirmed, queryTitle: "纸灯夜航", queryArtist: "晨湾乐团"
        )
        let plainLRC = "[00:01.00]Silver harbor wakes\n[00:05.00]Paper lanterns\n"
        let fetchService = ImportWorkflowService(store: store)
        try await fetchService.openImportSession(target: Fixture.targetA(), provenance: provenance)
        _ = try await fetchService.ingest(fileData: Data(plainLRC.utf8), filename: nil)

        let draft = try #require(await fetchService.currentDraftDocumentForStudy())
        _ = try #require(await fetchService.applyStudyAnnotations(
            pronunciations: [:],
            translations: [
                draft.lines[0].id: Translation(text: "AI 译：银色海港苏醒", source: .imported),
                draft.lines[1].id: Translation(text: "AI 译：盏盏纸灯", source: .imported)
            ],
            language: "zh-Hans", expectedDocument: draft
        ))
        let firstConfirm = try await fetchService.confirmImport()
        #expect(firstConfirm.document.revision == 2)
        #expect(firstConfirm.document.hasFetchProvenance == true)
        #expect(firstConfirm.document.isUneditedSinceFetch == false)

        let mergeService = ImportWorkflowService(store: store)
        try await mergeService.openImportSession(target: Fixture.targetA())
        let ttmlPreview = try await mergeService.ingest(
            fileData: Data(Self.incomingHarborTTML.utf8), filename: "harbor-night.ttml"
        )
        let merge = try #require(ttmlPreview.wordTimingMerge)
        #expect(merge.existingIsManuallyImportedOrEdited == true)
        #expect(merge.recommendedCommitMode == .mergeWordTimings)
        #expect(ttmlPreview.commitMode == .mergeWordTimings)

        let mergedConfirm = try await mergeService.confirmImport()
        #expect(mergedConfirm.didMergeWordTimings == true)
        #expect(mergedConfirm.document.lines[0].translations["zh-Hans"]?.text == "AI 译：银色海港苏醒")
        #expect(mergedConfirm.document.lines[0].wordSpans?.count == 3)
        #expect(WordTimingMergeService.overflowSafeMidpoint(Int64.min, Int64.max) == 0)
        #expect(WordTimingMergeService.overflowSafeMidpoint(Int64.min, -2) == (Int64.min / 2) - 1)
    }

    private static func expectMergeRecommended(
        document: LyricDocument, userDelayMs: Int64, addVocab: Bool = false, expectStudyData: Bool
    ) async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        try await store.save(
            document: document,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: document.id, userDelayMs: userDelayMs)
        )
        if addVocab {
            let entry = VocabularyEntry(
                surface: "harbor", lemma: "harbor", reading: nil, language: "en", generalMeaning: "港湾"
            )
            let occ = VocabularyOccurrence(
                entryId: entry.id, lyricDocumentId: document.id, lineId: document.lines[0].id,
                utf16Location: 7, utf16Length: 6, surfaceInLine: "harbor",
                contextualMeaning: "银色海港", lineTextSnapshot: document.lines[0].text
            )
            _ = try await store.saveVocabulary(entry: entry, occurrence: occ)
        }

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(incomingHarborTTML.utf8), filename: "harbor-night.ttml"
        )
        let merge = try #require(preview.wordTimingMerge)
        #expect(merge.existingHasUserStudyData == expectStudyData)
        #expect(merge.recommendedCommitMode == .mergeWordTimings)
        #expect(preview.commitMode == .mergeWordTimings)
    }
}

@Suite("替换模式译文自动继承与开关协同")
struct WordTimingMergeTranslationCarryOverTests {

    private static let incomingRichTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xml:lang="en">
      <body><div>
        <p begin="0:01.000" end="0:04.000" ttm:agent="v1">
          <span begin="0:01.000" end="0:02.000">Silver </span>
          <span begin="0:02.050" end="0:03.000">harbor </span>
          <span begin="0:03.050" end="0:04.000">wakes</span>
          <span ttm:role="x-translation" xml:lang="zh-Hans">精校新译：黎明唤醒银色海港</span>
        </p>
        <p begin="0:05.000" end="0:08.000" ttm:agent="v1">
          <span begin="0:05.000" end="0:05.400">Oh </span>
          <span begin="0:05.450" end="0:06.400">watching </span>
          <span begin="0:06.450" end="0:07.300">lanterns </span>
          <span begin="0:07.350" end="0:08.000">glow!</span>
        </p>
        <p begin="0:09.000" end="0:13.000" ttm:agent="v1">
          <span begin="0:09.000" end="0:10.000">Paper </span>
          <span begin="0:10.050" end="0:11.000">sails </span>
          <span begin="0:11.050" end="0:12.000">drift </span>
          <span begin="0:12.050" end="0:13.000">across</span>
        </p>
        <p begin="0:15.000" end="0:18.000" ttm:agent="v1">
          <span begin="0:15.000" end="0:16.200">Morning </span>
          <span begin="0:16.250" end="0:17.100">bell </span>
          <span begin="0:17.150" end="0:18.000">rings</span>
          <span ttm:role="x-bg">
            <span begin="0:17.300" end="0:18.400">echo </span>
            <span begin="0:18.450" end="0:19.000">pier</span>
          </span>
        </p>
        <p begin="0:20.000" end="0:22.000" ttm:agent="v1">
          <span begin="0:20.000" end="0:20.600">Oh </span>
          <span begin="0:20.650" end="0:21.300">oh </span>
          <span begin="0:21.350" end="0:22.000">oh~</span>
        </p>
        <p begin="0:24.000" end="0:27.000" ttm:agent="v1">
          <span begin="0:24.000" end="0:25.500">Distant </span>
          <span begin="0:25.550" end="0:27.000">beacon</span>
        </p>
      </div></body>
    </tt>
    """

    private static func seedExistingTranslatedLRC(in store: GRDBLyricsStore) async throws {
        let provenance = FetchProvenance(
            provider: "netease", externalRef: "netease:song:998877",
            matchKind: .userConfirmed, queryTitle: "晨钟纸帆", queryArtist: "虚构海岸"
        )
        let metadata = provenance.metadataFields(fetchedAt: "2026-03-02T00:00:00Z", revisionAtFetch: 1)
        let doc = LyricDocument(
            revision: 1, sourceLanguage: "en", sourceFormat: .lrc, metadata: metadata,
            lines: [
                LyricLine(startMs: 1_000, text: "Silver harbor wakes",
                          translations: ["zh-Hans": Translation(text: "旧译：银色港湾醒来", source: .imported)]),
                LyricLine(startMs: 5_200, text: "Watchin' lanterns glow!",
                          translations: ["zh-Hans": Translation(text: "望着纸灯微光闪烁", source: .imported)]),
                LyricLine(startMs: 9_000, text: "Paper sails",
                          translations: ["zh-Hans": Translation(text: "纸帆轻扬", source: .imported)]),
                LyricLine(startMs: 11_000, text: "drift across",
                          translations: ["zh-Hans": Translation(text: "越过海面", source: .imported)]),
                LyricLine(startMs: 15_000, text: "Morning bell rings (echo pier)",
                          translations: ["zh-Hans": Translation(text: "晨钟清澈回响", source: .imported)]),
                LyricLine(startMs: 20_000, text: "Oh oh oh",
                          translations: ["zh-Hans": Translation(text: "噢噢噢", source: .imported)]),
                LyricLine(startMs: 24_000, text: "Distant beacon",
                          translations: ["zh-Hans": Translation(text: "待复核过期旧译", source: .imported, needsReview: true)])
            ]
        )
        try await store.save(
            document: doc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: doc.id, userDelayMs: 0)
        )
    }

    @Test("替换模式下零覆盖继承匹配译文、防哼唱与 x-bg 污染、支持开关幂等切换与 AI 预览叠加")
    func carryOverMissingTranslationsToggleAndAIStudyIntegration() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        try await Self.seedExistingTranslatedLRC(in: store)

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(Self.incomingRichTTML.utf8), filename: "morning-bell.ttml"
        )
        let merge = try #require(preview.wordTimingMerge)
        #expect(preview.commitMode == .replaceBinding)
        #expect(preview.inheritExistingTranslationsOnReplace == true)
        #expect(merge.replaceableInheritedTranslationCount == 3)
        #expect(preview.inheritedTranslationLineCount == 3)

        let lineByText = Dictionary(uniqueKeysWithValues: preview.previewLines.map { ($0.text, $0) })
        #expect(try #require(lineByText["Silver harbor wakes"]).translationText == "精校新译：黎明唤醒银色海港")
        #expect(try #require(lineByText["Oh watching lanterns glow!"]).translationText == "望着纸灯微光闪烁")
        #expect(try #require(lineByText["Paper sails drift across"]).translationText == "纸帆轻扬 越过海面")
        #expect(try #require(lineByText["Morning bell rings"]).translationText == "晨钟清澈回响")
        #expect(try #require(lineByText["echo pier"]).translationText == nil)
        #expect(try #require(lineByText["Oh oh oh~"]).translationText == nil)
        #expect(try #require(lineByText["Distant beacon"]).translationText == nil)

        let disabled = try #require(await service.setInheritExistingTranslationsOnReplace(false))
        #expect(disabled.inheritExistingTranslationsOnReplace == false)
        #expect(disabled.inheritedTranslationLineCount == 0)
        #expect(disabled.wordTimingMerge?.replaceableInheritedTranslationCount == 3)
        #expect(disabled.previewLines.first { $0.text == "Oh watching lanterns glow!" }?.translationText == nil)

        let restored = try #require(await service.setInheritExistingTranslationsOnReplace(true))
        #expect(restored.inheritedTranslationLineCount == 3)

        let draft = try #require(await service.currentDraftDocumentForStudy())
        let beaconLine = try #require(draft.lines.first { $0.text == "Distant beacon" })
        let chorusLine = try #require(draft.lines.first { $0.text == "Oh watching lanterns glow!" })
        #expect(chorusLine.translations["zh-Hans"]?.text == "望着纸灯微光闪烁")

        let aiApplied = try #require(await service.applyStudyAnnotations(
            pronunciations: [:],
            translations: [
                beaconLine.id: Translation(text: "AI 补齐：远方航标", source: .imported),
                chorusLine.id: Translation(text: "AI 精修：凝望纸灯微光", source: .imported)
            ],
            language: "zh-Hans", expectedDocument: draft
        ))
        #expect(aiApplied.aiTranslationLineCount == 2)
        let confirmation = try await service.confirmImport()
        let saved = try #require(await store.document(id: confirmation.document.id))
        let savedByText = Dictionary(uniqueKeysWithValues: saved.lines.map { ($0.text, $0) })
        #expect(try #require(savedByText["Silver harbor wakes"]).translations["zh-Hans"]?.text == "精校新译：黎明唤醒银色海港")
        #expect(try #require(savedByText["Oh watching lanterns glow!"]).translations["zh-Hans"]?.text == "AI 精修：凝望纸灯微光")
        #expect(try #require(savedByText["Paper sails drift across"]).translations["zh-Hans"]?.text == "纸帆轻扬 越过海面")
        #expect(try #require(savedByText["Morning bell rings"]).translations["zh-Hans"]?.text == "晨钟清澈回响")
        #expect(try #require(savedByText["echo pier"]).translations.isEmpty)
        #expect(try #require(savedByText["Oh oh oh~"]).translations.isEmpty)
        #expect(try #require(savedByText["Distant beacon"]).translations["zh-Hans"]?.text == "AI 补齐：远方航标")
    }

    @Test("关闭译文继承后确认替换落库，保存的新文档不携带旧文档译文")
    func replaceConfirmWithInheritanceDisabledDoesNotPersistOldTranslations() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        try await Self.seedExistingTranslatedLRC(in: store)

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        _ = try await service.ingest(fileData: Data(Self.incomingRichTTML.utf8), filename: "morning-bell.ttml")
        _ = try #require(await service.setInheritExistingTranslationsOnReplace(false))
        let confirmation = try await service.confirmImport()
        let saved = try #require(await store.document(id: confirmation.document.id))
        let nonEmbedded = saved.lines.filter { $0.text != "Silver harbor wakes" && !$0.translations.isEmpty }
        #expect(nonEmbedded.isEmpty)
    }
}

@Suite("词级对齐：句首句尾纯语气叹词跳过与安全门控")
struct WordTimingMergeBoundaryFillerTests {

    @Test("源行句首/句尾多出 Oh / Yeah 时 100% 精准投影，且目标行起止时间精确对齐核心实义词段")
    func sourceBoundaryFillersSkippedWithExactCoreStartAndEndTiming() {
        let existing = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "Watching lanterns glow, drifting higher"),
            LyricLine(startMs: 5_000, text: "Watching lanterns glow!")
        ])
        let incoming = LyricDocument(sourceFormat: .ttml, lines: [
            WordTimingMergeEnhancedTests.timedLine(
                900, 4_500, "Oh watching lanterns glow, drifting higher yeah",
                words: [
                    [0, 2, 900, 1_250], [3, 8, 1_250, 1_800], [12, 8, 1_850, 2_400],
                    [21, 5, 2_450, 2_900], [27, 8, 2_950, 3_450], [36, 6, 3_500, 4_000], [43, 4, 4_050, 4_500]
                ]
            ),
            WordTimingMergeEnhancedTests.timedLine(
                4_850, 7_200, "Oh watching lanterns glow!",
                words: [[0, 2, 4_850, 5_200], [3, 8, 5_200, 5_800], [12, 8, 5_850, 6_500], [21, 5, 6_550, 7_200]]
            )
        ])

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)
        #expect(merged.lines[0].startMs == 1_250)
        #expect(merged.lines[0].endMs == 4_000)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 8, startMs: 1_250, endMs: 1_800),
            LyricWordSpan(utf16Location: 9, utf16Length: 8, startMs: 1_850, endMs: 2_400),
            LyricWordSpan(utf16Location: 18, utf16Length: 5, startMs: 2_450, endMs: 2_900),
            LyricWordSpan(utf16Location: 24, utf16Length: 8, startMs: 2_950, endMs: 3_450),
            LyricWordSpan(utf16Location: 33, utf16Length: 6, startMs: 3_500, endMs: 4_000)
        ])
        #expect(merged.lines[1].startMs == 5_200)
        #expect(merged.lines[1].endMs == 7_200)
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 8, startMs: 5_200, endMs: 5_800),
            LyricWordSpan(utf16Location: 9, utf16Length: 8, startMs: 5_850, endMs: 6_500),
            LyricWordSpan(utf16Location: 18, utf16Length: 5, startMs: 6_550, endMs: 7_200)
        ])
    }

    @Test("目标行句首/句尾多出 Oh,（含无空格紧贴逗号）时，核心词段不越界吞并被跳过的叹词与逗号")
    func targetBoundaryFillersAndPunctuationNeverSwallowedByCoreSpans() {
        let existing = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "Oh, watching lanterns glow, Oh,"),
            LyricLine(startMs: 5_000, text: "Oh,watching lanterns glow!")
        ])
        let incoming = LyricDocument(sourceFormat: .ttml, lines: [
            WordTimingMergeEnhancedTests.timedLine(
                1_050, 3_200, "Watching lanterns glow",
                words: [[0, 8, 1_050, 1_700], [9, 8, 1_750, 2_450], [18, 4, 2_500, 3_200]]
            ),
            WordTimingMergeEnhancedTests.timedLine(
                5_050, 7_200, "Watching lanterns glow",
                words: [[0, 8, 5_050, 5_700], [9, 8, 5_750, 6_450], [18, 4, 6_500, 7_200]]
            )
        ])

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 4, utf16Length: 8, startMs: 1_050, endMs: 1_700),
            LyricWordSpan(utf16Location: 13, utf16Length: 8, startMs: 1_750, endMs: 2_450),
            LyricWordSpan(utf16Location: 22, utf16Length: 5, startMs: 2_500, endMs: 3_200)
        ])
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 3, utf16Length: 8, startMs: 5_050, endMs: 5_700),
            LyricWordSpan(utf16Location: 12, utf16Length: 8, startMs: 5_750, endMs: 6_450),
            LyricWordSpan(utf16Location: 21, utf16Length: 5, startMs: 6_500, endMs: 7_200)
        ])
    }

    @Test("反例安全门控：不同长度纯哼唱、单极短词与西语/法语冠词绝不误触发边缘跳过")
    func strictNegativeSafetyGatesRejectPureHummingShortWordAndRomanceArticles() {
        let existing = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "Oh oh oh~"),
            LyricLine(startMs: 4_000, text: "Glow!"),
            LyricLine(startMs: 7_000, text: "Brisa suave"),
            LyricLine(startMs: 10_000, text: "Vent calme")
        ])
        let incoming = LyricDocument(sourceFormat: .ttml, lines: [
            WordTimingMergeEnhancedTests.timedLine(
                1_050, 3_000, "Oh oh oh oh oh~", words: [[0, 15, 1_050, 3_000]]
            ),
            WordTimingMergeEnhancedTests.timedLine(
                4_050, 5_500, "Oh glow!", words: [[0, 2, 4_050, 4_500], [3, 5, 4_550, 5_500]]
            ),
            WordTimingMergeEnhancedTests.timedLine(
                7_050, 9_000, "La brisa suave",
                words: [[0, 2, 7_050, 7_400], [3, 5, 7_450, 8_200], [9, 5, 8_250, 9_000]]
            ),
            WordTimingMergeEnhancedTests.timedLine(
                10_050, 12_000, "Le vent calme",
                words: [[0, 2, 10_050, 10_400], [3, 4, 10_450, 11_200], [8, 5, 11_250, 12_000]]
            )
        ])

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(preview.matchedExactCount == 0)
        #expect(merged.lines.allSatisfy { $0.wordSpans == nil })
    }
}
