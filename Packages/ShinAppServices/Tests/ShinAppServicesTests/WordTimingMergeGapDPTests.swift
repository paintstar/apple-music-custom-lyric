import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// 无损逐字合并加固回归测试：跨锚点子 x-bg 方案 A、单调扫描线 Fenwick DP 防前跳饿死、
// applyShiftDelta 行尾扩展守卫，以及预览 sourceOffsetMs 模式切换一致性（全部使用原创虚构歌词）。

@Suite("无损逐字合并加固：跨锚点 x-bg、间隙 DP 与边界守卫")
struct WordTimingMergeGapDPTests {

    @Test("方案 A：尾随 x-bg 起唱晚于下一主句（跨 Step 1 锚点与同间隙交错两种场景）均完整匹配且不吞行")
    func trailingBackgroundAfterNextMainLineMatchesWithoutSwallowing() throws {
        // 场景 1：下一主句已为 Step 1 锚点，主句 1 的尾随 x-bg 被按 startMs 排在主句 2 之后。
        let main1 = WordTimingMergeEnhancedTests.timedLine(
            1_100, 3_000, "Blue harbor wind",
            words: [[0, 4, 1_100, 1_700], [5, 6, 1_700, 2_400], [12, 4, 2_400, 3_000]]
        )
        let main2 = WordTimingMergeEnhancedTests.timedLine(
            3_200, 4_600, "Lantern lights the pier",
            words: [[0, 7, 3_200, 3_600], [8, 6, 3_600, 4_000], [15, 3, 4_000, 4_200], [19, 4, 4_200, 4_600]]
        )
        let bg1Late = WordTimingMergeEnhancedTests.timedLine(
            3_600, 4_400, "echo fades",
            words: [[0, 4, 3_600, 4_000], [5, 5, 4_000, 4_400]],
            isBackground: true,
            parentLineId: main1.id
        )
        let anchoredExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Blue harbor wind (echo fades)"),
                LyricLine(startMs: 3_200, text: "Lantern lights the pier")
            ]
        )
        // 行序模拟 TTMLParser.sortLines 按 startMs 排序：main1(1.1s) -> main2(3.2s) -> bg1Late(3.6s)。
        let anchoredIncoming = LyricDocument(sourceFormat: .ttml, lines: [main1, main2, bg1Late])
        let (anchoredMerged, anchoredPreview) = WordTimingMergeService.merge(
            existingDocument: anchoredExisting, existingUserDelayMs: 0, incomingDocument: anchoredIncoming
        )
        #expect(LyricSchemaValidator.issues(in: anchoredMerged).isEmpty)
        #expect(anchoredPreview.matchedExactCount == 2)
        // 行 0 命中方案 A（5 词段含括号内和声），而非退化为 D1（仅 3 词段）。
        #expect(anchoredMerged.lines[0].wordSpans?.count == 5)
        #expect(anchoredMerged.lines[0].startMs == 1_100)
        #expect(anchoredMerged.lines[0].endMs == 4_400)
        #expect(anchoredMerged.lines[1].wordSpans?.count == 4)

        // 场景 2：主句 1 与主句 2 同在间隙内（均需方案 A），且主句 1 的尾随 x-bg 排在主句 2 之后。
        let gapMain1 = WordTimingMergeEnhancedTests.timedLine(
            1_100, 3_000, "Blue harbor wind",
            words: [[0, 4, 1_100, 1_700], [5, 6, 1_700, 2_400], [12, 4, 2_400, 3_000]]
        )
        let gapMain2 = WordTimingMergeEnhancedTests.timedLine(
            3_200, 4_600, "Lantern lights",
            words: [[0, 7, 3_200, 3_900], [8, 6, 3_900, 4_600]]
        )
        let gapBg1 = WordTimingMergeEnhancedTests.timedLine(
            3_600, 4_400, "echo fades",
            words: [[0, 4, 3_600, 4_000], [5, 5, 4_000, 4_400]],
            isBackground: true,
            parentLineId: gapMain1.id
        )
        let gapBg2 = WordTimingMergeEnhancedTests.timedLine(
            4_700, 5_500, "quiet pier",
            words: [[0, 5, 4_700, 5_100], [6, 4, 5_100, 5_500]],
            isBackground: true,
            parentLineId: gapMain2.id
        )
        let sameGapExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Blue harbor wind (echo fades)"),
                LyricLine(startMs: 3_200, text: "Lantern lights (quiet pier)")
            ]
        )
        let sameGapIncoming = LyricDocument(sourceFormat: .ttml, lines: [gapMain1, gapMain2, gapBg1, gapBg2])
        let (sameGapMerged, sameGapPreview) = WordTimingMergeService.merge(
            existingDocument: sameGapExisting, existingUserDelayMs: 0, incomingDocument: sameGapIncoming
        )
        #expect(LyricSchemaValidator.issues(in: sameGapMerged).isEmpty)
        #expect(sameGapPreview.matchedExactCount == 2)
        #expect(sameGapMerged.lines[0].wordSpans?.count == 5)
        #expect(sameGapMerged.lines[0].startMs == 1_100)
        #expect(sameGapMerged.lines[0].endMs == 4_400)
        #expect(sameGapMerged.lines[1].wordSpans?.count == 4)
        #expect(sameGapMerged.lines[1].startMs == 3_200)
        #expect(sameGapMerged.lines[1].endMs == 5_500)
    }

    @Test("多行间隙扫描线 DP 防贪心前跳饿死：跳过只能配末尾的孤立行，选出 2 行最优单调链")
    func gapDPPreventsGreedyForwardJumpStarvation() {
        let src0Main = WordTimingMergeEnhancedTests.timedLine(
            5_100, 6_500, "Morning fog", words: [[0, 7, 5_100, 5_800], [8, 3, 5_800, 6_500]]
        )
        let src0Bg = WordTimingMergeEnhancedTests.timedLine(
            6_500, 7_400, "soft mist", words: [[0, 4, 6_500, 7_000], [5, 4, 7_000, 7_400]],
            isBackground: true, parentLineId: src0Main.id
        )
        let src1Main = WordTimingMergeEnhancedTests.timedLine(
            10_100, 11_500, "Paper sails", words: [[0, 5, 10_100, 10_800], [6, 5, 10_800, 11_500]]
        )
        let src1Bg = WordTimingMergeEnhancedTests.timedLine(
            11_500, 12_500, "silver bay", words: [[0, 6, 11_500, 12_000], [7, 3, 12_000, 12_500]],
            isBackground: true, parentLineId: src1Main.id
        )
        let srcLateMain = WordTimingMergeEnhancedTests.timedLine(
            30_000, 31_500, "Chorus refrain", words: [[0, 6, 30_000, 30_800], [7, 7, 30_800, 31_500]]
        )
        let srcLateBg = WordTimingMergeEnhancedTests.timedLine(
            31_500, 32_500, "echo three", words: [[0, 4, 31_500, 32_000], [5, 5, 32_000, 32_500]],
            isBackground: true, parentLineId: srcLateMain.id
        )

        // Target 0 只能匹配到末尾源 srcLate；若按贪心推进游标会饿死后面的 Target 1 与 Target 2。
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Chorus refrain (echo three)"),
                LyricLine(startMs: 5_000, text: "Morning fog (soft mist)"),
                LyricLine(startMs: 10_000, text: "Paper sails (silver bay)")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [src0Main, src0Bg, src1Main, src1Bg, srcLateMain, srcLateBg]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)
        #expect(merged.lines[0].wordSpans == nil)
        #expect(merged.lines[1].startMs == 5_100)
        #expect(merged.lines[1].wordSpans?.count == 4)
        #expect(merged.lines[2].startMs == 10_100)
        #expect(merged.lines[2].wordSpans?.count == 4)
    }

    @Test("applyShiftDelta 保障行尾 finalEndMs 不早于任意词段夹紧后的最大 endMs")
    func shiftDeltaExtendsLineEndToCoverClampedWordSpanMaxEnd() {
        let existing = LyricDocument(
            sourceOffsetMs: 0,
            lines: [LyricLine(startMs: 0, text: "晨灯微闪")]
        )
        // sourceOffsetMs = 100：行换算后为 0..0；词 1 换算为 -40..0 → 钳位 0..0；词 2 换算为 -10..60 → 钳位 0..60。
        let incoming = LyricDocument(
            sourceFormat: .yrc,
            sourceOffsetMs: 100,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(
                    100, 100, "晨灯微闪",
                    words: [[0, 2, 60, 100], [2, 2, 90, 160]]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 1)
        #expect(merged.lines[0].startMs == 0)
        #expect(merged.lines[0].endMs == 60)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 0, endMs: 0),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 0, endMs: 60)
        ])
    }

    @Test("ImportWorkflowService 预览在 .mergeWordTimings 上报原文档 sourceOffsetMs，切回 .replaceBinding 恢复源 offset")
    func previewSourceOffsetSwitchesBetweenMergedAndIncomingDocument() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            sourceOffsetMs: 350,
            lines: [
                LyricLine(startMs: 1_000, text: "清晨纸船启航"),
                LyricLine(startMs: 5_000, text: "远岸微风轻扬")
            ]
        )
        try await store.save(
            document: existingDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: existingDoc.id, userDelayMs: 0)
        )

        let incomingEnhancedLRC = """
        [offset:-600]
        [00:01.00]<00:01.00>清晨<00:02.00>纸船<00:03.00>启航
        [00:05.00]<00:05.00>远岸<00:06.00>微风<00:07.00>轻扬
        """

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())

        let mergePreview = try await service.ingest(
            fileData: Data(incomingEnhancedLRC.utf8), filename: "harbor-enhanced.lrc"
        )
        #expect(mergePreview.commitMode == .mergeWordTimings)
        #expect(mergePreview.sourceOffsetMs == 350)

        let replacePreview = try #require(await service.setCommitMode(.replaceBinding))
        #expect(replacePreview.commitMode == .replaceBinding)
        #expect(replacePreview.sourceOffsetMs == -600)

        let backToMerge = try #require(await service.setCommitMode(.mergeWordTimings))
        #expect(backToMerge.commitMode == .mergeWordTimings)
        #expect(backToMerge.sourceOffsetMs == 350)
    }
}
