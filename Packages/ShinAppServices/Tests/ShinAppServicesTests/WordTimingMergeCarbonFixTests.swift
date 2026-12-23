import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// Carbon 审查 P1 / P2 全部加固项回归测试（全部采用原创虚构歌词）。

@Suite("无损逐字合并加固 P1：主唱子序列、跨段守卫、局部逆序与 YRC 行头挂载")
struct WordTimingMergeCarbonP1Tests {

    @Test("P1-1：方案 B 跨过中间未消费 x-bg 合并主唱源，且不吞掉中间背景行")
    func planBMergesPrimarySubsequenceAcrossBackgroundLine() {
        let existing = LyricDocument(
            lines: [LyricLine(startMs: 1_000, text: "Morning fog rises, over harbor bay")]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(
                    1_050, 2_400, "Morning fog rises",
                    words: [[0, 7, 1_050, 1_500], [8, 3, 1_500, 1_900], [12, 5, 1_900, 2_400]]
                ),
                WordTimingMergeEnhancedTests.timedLine(
                    2_500, 3_100, "soft breeze",
                    words: [[0, 4, 2_500, 2_800], [5, 6, 2_800, 3_100]],
                    isBackground: true
                ),
                WordTimingMergeEnhancedTests.timedLine(
                    3_200, 4_700, "over harbor bay",
                    words: [[0, 4, 3_200, 3_700], [5, 6, 3_700, 4_200], [12, 3, 4_200, 4_700]]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 1)
        #expect(merged.lines[0].startMs == 1_050)
        #expect(merged.lines[0].endMs == 4_700)
        #expect(merged.lines[0].wordSpans?.count == 6)
        // 中间未消费的 x-bg 保持未消费并触发提示。
        #expect(preview.incomingHasExtraAnnotationsOrBackgrounds == true)
    }

    @Test("P1-2：Step 1 跨段守卫拦截 84s 错位短句避免封死间隙，同时放行全局 +30s 一致偏移")
    func primaryCrossSectionGuardBlocksFarJumpWhileAllowingGlobalOffset() {
        let main1 = WordTimingMergeEnhancedTests.timedLine(
            5_100, 6_800, "Blue harbor wind",
            words: [[0, 4, 5_100, 5_600], [5, 6, 5_600, 6_200], [12, 4, 6_200, 6_800]]
        )
        let bg1 = WordTimingMergeEnhancedTests.timedLine(
            6_200, 7_100, "echo fades",
            words: [[0, 4, 6_200, 6_600], [5, 5, 6_600, 7_100]],
            isBackground: true, parentLineId: main1.id
        )
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Oh"),
                LyricLine(startMs: 5_000, text: "Blue harbor wind (echo fades)"),
                LyricLine(startMs: 10_000, text: "Silver pier"),
                LyricLine(startMs: 90_000, text: "Last lantern")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                main1,
                bg1,
                WordTimingMergeEnhancedTests.timedLine(10_100, 12_000, "Silver pier", words: [[0, 11, 10_100, 12_000]]),
                WordTimingMergeEnhancedTests.timedLine(85_000, 86_000, "Oh", words: [[0, 2, 85_000, 86_000]]),
                WordTimingMergeEnhancedTests.timedLine(90_100, 92_000, "Last lantern", words: [[0, 12, 90_100, 92_000]])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 3)
        #expect(merged.lines[0].wordSpans == nil)
        #expect(merged.lines[1].wordSpans?.count == 5)
        #expect(merged.lines[2].startMs == 10_100)
        #expect(merged.lines[3].startMs == 90_100)

        // 全局 +30s 一致剪辑偏移：粗粒度基线自动校准，全部 3 行放行。
        let shiftedExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 40_000, text: "第一段海湾微光"),
                LyricLine(startMs: 50_000, text: "第二段纸船远航"),
                LyricLine(startMs: 60_000, text: "第三段灯塔长明")
            ]
        )
        let shiftedIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(10_000, 12_000, "第一段海湾微光", words: [[0, 7, 10_000, 12_000]]),
                WordTimingMergeEnhancedTests.timedLine(20_000, 22_000, "第二段纸船远航", words: [[0, 7, 20_000, 22_000]]),
                WordTimingMergeEnhancedTests.timedLine(30_000, 32_000, "第三段灯塔长明", words: [[0, 7, 30_000, 32_000]])
            ]
        )
        let (shiftedMerged, shiftedPreview) = WordTimingMergeService.merge(
            existingDocument: shiftedExisting, existingUserDelayMs: 0, incomingDocument: shiftedIncoming
        )
        #expect(shiftedPreview.matchedExactCount == 3)
        #expect(shiftedMerged.lines[0].startMs == 40_000)
        #expect(shiftedMerged.lines[2].startMs == 60_000)
    }

    @Test("P1-3(a/b/c)：Pass 3 前导抢拍和声局部逆序保真、方案 A 子序列匹配与全半角混配括号")
    func localSwapPlanASubsequenceAndMixedParens() {
        // 1) P1-3a + P2-1：前导抢拍 x-bg 排在主唱前，Pass 3 逆序恢复并保留真实抢拍起点 4_950。
        let mainLead = WordTimingMergeEnhancedTests.timedLine(
            5_000, 7_000, "Lantern on bay",
            words: [[0, 7, 5_000, 5_800], [8, 2, 5_800, 6_200], [11, 3, 6_200, 7_000]]
        )
        let earlyBg = WordTimingMergeEnhancedTests.timedLine(
            4_950, 5_350, "echo early",
            words: [[0, 4, 4_950, 5_150], [5, 5, 5_150, 5_350]],
            isBackground: true, parentLineId: mainLead.id
        )
        // 2) P1-3b + P1-3c：主句配 3 条子 x-bg，LRC 含 2 段且混配全半角括号，跳过多余即兴和声。
        let mainSub = WordTimingMergeEnhancedTests.timedLine(
            10_000, 13_000, "Morning tide drifts home",
            words: [
                [0, 7, 10_000, 10_700], [8, 4, 10_700, 11_300],
                [13, 6, 11_300, 12_100], [20, 4, 12_100, 13_000]
            ]
        )
        let extraAdLib = WordTimingMergeEnhancedTests.timedLine(
            9_900, 10_100, "ah yeah", words: [[0, 7, 9_900, 10_100]],
            isBackground: true, parentLineId: mainSub.id
        )
        let subBg1 = WordTimingMergeEnhancedTests.timedLine(
            10_800, 11_200, "soft echo", words: [[0, 4, 10_800, 11_000], [5, 4, 11_000, 11_200]],
            isBackground: true, parentLineId: mainSub.id
        )
        let subBg2 = WordTimingMergeEnhancedTests.timedLine(
            12_500, 13_400, "paper boat", words: [[0, 5, 12_500, 12_900], [6, 4, 12_900, 13_400]],
            isBackground: true, parentLineId: mainSub.id
        )

        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 5_000, text: "Lantern on bay"),
                LyricLine(startMs: 5_100, text: "(echo early)"),
                LyricLine(startMs: 10_000, text: "Morning tide （soft echo) drifts home (paper boat）")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [earlyBg, mainLead, extraAdLib, mainSub, subBg1, subBg2]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 3)
        #expect(merged.lines[0].startMs == 5_000)
        // 重叠人声保真：不强推到 5_000，保留真实抢拍起点 4_950。
        #expect(merged.lines[1].startMs == 4_950)
        #expect(merged.lines[1].wordSpans?.count == 2)
        // 子序列匹配 + 混配括号：4 主句词 + 4 子和声词 = 8 词段，多余即兴保持未消费。
        #expect(merged.lines[2].wordSpans?.count == 8)
        #expect(preview.incomingHasExtraAnnotationsOrBackgrounds == true)
    }

    @Test("P1-4：ImportWorkflowService.ingest 透传 yrcHeaderStartMsByLineId，前扩首词行仍挂载译注")
    func yrcExpandedHeaderLineAttachesAlignedAnnotationsEndToEnd() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        // 行头为 1000ms，但首词起唱 920ms 早于行头 80ms，解析后 line.startMs 前扩为 920ms；
        // 配套 ytlrc / yromalrc 仍沿用原始行头 00:01.000。
        let yrc = "[1000,3000](920,880,0)清晨(1800,1200,0)紙船\n"
        let ytlrc = "[00:01.000]清晨纸船起航\n"
        let yromalrc = "[00:01.000]seishin kamibune\n"

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let preview = try await service.ingest(
            fileData: Data(yrc.utf8),
            filename: "early-word.yrc",
            alignedTranslatedLRC: ytlrc,
            alignedRomanizedLRC: yromalrc
        )
        #expect(preview.embeddedTranslationLineCount == 1)
        #expect(preview.embeddedPronunciationLineCount == 1)
        #expect(preview.previewLines.first?.startMs == 920)
        #expect(preview.previewLines.first?.translationText == "清晨纸船起航")
        #expect(preview.previewLines.first?.pronunciationText == "seishin kamibune")
    }
}

@Suite("无损逐字合并加固 P2：邻行成组重锚、TextDiff、歧义拦截与预览去噪")
struct WordTimingMergeCarbonP2Tests {

    @Test("P2-1：非人声制作行不阻塞匹配行，连续多行越过未匹配演唱行时成组原子重锚")
    func neighborGuardIgnoresCreditsAndReanchorsBlockedGroup() {
        // 1) 行 0 为制作人信息（15_000），不阻塞行 1 采用源时间 14_800。
        let creditExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 15_000, text: "作词：虚构词人"),
                LyricLine(startMs: 15_200, text: "清晨海港纸船")
            ]
        )
        let creditIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(14_800, 16_000, "清晨海港纸船", words: [[0, 6, 14_800, 16_000]])
            ]
        )
        let (creditMerged, _) = WordTimingMergeService.merge(
            existingDocument: creditExisting, existingUserDelayMs: 0, incomingDocument: creditIncoming
        )
        #expect(creditMerged.lines[1].startMs == 14_800)

        // 2) 连续两行匹配行连带阻塞：行 1(15_200 -> 14_800) 越过未匹配演唱行 0(15_000)，
        //    行 2(16_000 -> 15_100) 挡住行 1 重锚；成组重锚应一并将行 1 与行 2 恢复到 15_200 与 16_000。
        let groupExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 15_000, text: "未匹配前导演唱句"),
                LyricLine(startMs: 15_200, text: "连带第一句"),
                LyricLine(startMs: 16_000, text: "连带第二句"),
                LyricLine(startMs: 18_000, text: "未匹配尾声演唱句")
            ]
        )
        let groupIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(14_800, 15_100, "连带第一句", words: [[0, 5, 14_800, 15_100]]),
                WordTimingMergeEnhancedTests.timedLine(15_100, 16_300, "连带第二句", words: [[0, 5, 15_100, 16_300]])
            ]
        )
        let (groupMerged, _) = WordTimingMergeService.merge(
            existingDocument: groupExisting, existingUserDelayMs: 0, incomingDocument: groupIncoming
        )
        #expect(LyricSchemaValidator.issues(in: groupMerged).isEmpty)
        #expect(groupMerged.lines[1].startMs == 15_200)
        #expect(groupMerged.lines[1].endMs == 15_500)
        #expect(groupMerged.lines[2].startMs == 16_000)
        #expect(groupMerged.lines[2].endMs == 17_200)
    }

    @Test("P2-2：TextDiff 防纯拉丁零共享词误报、简繁 matchKey 准确判异、跨段不乱连")
    func textDiffWordGateSimplifiedMatchKeyAndCrossSectionGuard() {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "it is too late"),
                LyricLine(startMs: 4_000, text: "白晝帆船"),
                LyricLine(startMs: 7_000, text: "distant harbor bell")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(1_000, 2_500, "so lost at sea", words: [[0, 14, 1_000, 2_500]]),
                WordTimingMergeEnhancedTests.timedLine(4_000, 5_500, "白昼纸船", words: [[0, 4, 4_000, 5_500]]),
                // 文本相似但相距 60s 超出跨段阈值，不得乱连。
                WordTimingMergeEnhancedTests.timedLine(67_000, 69_000, "distant harbor bells", words: [[0, 20, 67_000, 69_000]])
            ]
        )
        let (_, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(preview.lineResults[0].status == .unmatched)
        #expect(preview.lineResults[1].status == .textDiff(sourceLineText: "白昼纸船"))
        #expect(preview.lineResults[2].status == .unmatched)
    }

    @Test("P2-3：♥/❤️/♥️ 对称忽略，且无时间轴目标在间隙存在多组源时拦截标为 .ambiguous")
    func symmetricHeartSymbolIgnoreAndUntimedGapAmbiguityGuard() {
        let symExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Harbor light ❤️"),
                LyricLine(startMs: 4_000, text: "Paper moon ♥️")
            ]
        )
        let symIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(1_050, 2_500, "Harbor light ♥", words: [[0, 12, 1_050, 2_500]]),
                WordTimingMergeEnhancedTests.timedLine(4_050, 5_500, "Paper moon ♡", words: [[0, 10, 4_050, 5_500]])
            ]
        )
        let (symMerged, symPreview) = WordTimingMergeService.merge(
            existingDocument: symExisting, existingUserDelayMs: 0, incomingDocument: symIncoming
        )
        #expect(LyricSchemaValidator.issues(in: symMerged).isEmpty)
        #expect(symPreview.matchedExactCount == 2)

        // 无时间轴纯文本有 1 行复合括号句，源有 2 遍对应主句+子 x-bg → 必须标 .ambiguous，绝不盲配第一遍。
        let chorus1 = WordTimingMergeEnhancedTests.timedLine(30_000, 32_000, "Chorus glow", words: [[0, 11, 30_000, 32_000]])
        let bg1 = WordTimingMergeEnhancedTests.timedLine(
            32_000, 33_000, "soft hum", words: [[0, 8, 32_000, 33_000]], isBackground: true, parentLineId: chorus1.id
        )
        let chorus2 = WordTimingMergeEnhancedTests.timedLine(90_000, 92_000, "Chorus glow", words: [[0, 11, 90_000, 92_000]])
        let bg2 = WordTimingMergeEnhancedTests.timedLine(
            92_000, 93_000, "soft hum", words: [[0, 8, 92_000, 93_000]], isBackground: true, parentLineId: chorus2.id
        )
        let untimed = LyricDocument(sourceFormat: .text, lines: [LyricLine(startMs: nil, text: "Chorus glow (soft hum)")])
        let untimedIncoming = LyricDocument(sourceFormat: .ttml, lines: [chorus1, bg1, chorus2, bg2])
        let (untimedMerged, untimedPreview) = WordTimingMergeService.merge(
            existingDocument: untimed, existingUserDelayMs: 0, incomingDocument: untimedIncoming
        )
        #expect(untimedPreview.matchedExactCount == 0)
        #expect(untimedPreview.ambiguousCount == 1)
        #expect(untimedPreview.lineResults[0].status == .ambiguous)
        #expect(untimedMerged.lines[0].wordSpans == nil)
    }

    @Test("P2-4 & P2-5：覆盖率去噪、metadata 随模式切换、双语成对后 totalLineCount 一致")
    func vocalCoverageDenoisingMetadataSwitchingAndBilingualLineCounts() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            metadata: ["ti": ["原文档曲名"]],
            lines: [
                LyricLine(startMs: 0, text: "作词：虚构词人"),
                LyricLine(startMs: 2_000, text: "青い紙船")
            ]
        )
        try await store.save(
            document: existingDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: existingDoc.id)
        )

        let incomingTTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml"
            xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
            xmlns:amll="http://www.example.com/ns/amll"
            xml:lang="ja">
          <head><metadata><amll:meta key="musicName" value="新导入曲名"/></metadata></head>
          <body><div>
            <p begin="0:02.000" end="0:04.000">
              <span begin="0:02.000" end="0:03.000">青い</span><span begin="0:03.000" end="0:04.000">紙船</span>
              <span ttm:role="x-translation" xml:lang="zh-Hans">蓝色纸船</span>
            </p>
          </div></body>
        </tt>
        """
        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let mergePreview = try await service.ingest(fileData: Data(incomingTTML.utf8), filename: "harbor.ttml")
        let mergeInfo = try #require(mergePreview.wordTimingMerge)
        #expect(mergePreview.commitMode == .mergeWordTimings)
        // 制作信息不计入缺逐字演唱句。
        #expect(mergeInfo.mergedMissingWordTimingLineCount == 0)
        #expect(mergeInfo.incomingHasExtraAnnotationsOrBackgrounds == true)
        #expect(mergePreview.metadata == ["ti": ["原文档曲名"]])
        #expect(mergePreview.previewLines[0].isMetadataOrMarker == true)
        #expect(mergePreview.vocalLineCount == 1)
        #expect(mergePreview.vocalWordTimedLineCount == 1)
        #expect(mergePreview.missingVocalWordTimingLineCount == 0)

        let replacePreview = try #require(await service.setCommitMode(.replaceBinding))
        #expect(replacePreview.metadata["ti"] == ["新导入曲名"])

        // 双语成对 .pairedTimestamps 下，totalLineCount 与 timedLineCount 随 studiedDocument 同步为 2。
        let pairedLRC = """
        [00:01.00]Harbor wind softly sings
        [00:01.00]港湾微风轻轻唱起
        [00:05.00]Paper lantern lights pier
        [00:05.00]纸灯照亮安静码头
        """
        _ = try await service.ingest(fileData: Data(pairedLRC.utf8), filename: "paired.lrc")
        let pairedPreview = try #require(await service.setBilingualMode(.pairedTimestamps))
        #expect(pairedPreview.totalLineCount == 2)
        #expect(pairedPreview.timedLineCount == 2)
        #expect(pairedPreview.untimedLineCount == 0)
        #expect(pairedPreview.previewLines.count == 2)
    }
}
