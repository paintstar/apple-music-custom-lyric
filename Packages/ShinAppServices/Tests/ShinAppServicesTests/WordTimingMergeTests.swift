import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppServices

// 无损逐字时间轴合并纯函数单测（全部采用原创虚构歌词）。

@Suite("无损逐字时间轴合并算法")
struct WordTimingMergeTests {

    @Test("完全匹配与首尾空白安全重投影：保留原行 UUID/文本/译注/笔记，且校验代理对安全")
    func exactMatchAndWhitespaceReprojectionPreserveExistingData() {
        let fixture = Self.makeRichExactAndWhitespaceFixture()
        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: fixture.existing,
            existingUserDelayMs: 320,
            incomingDocument: fixture.incoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(merged.id == fixture.existing.id)
        #expect(merged.revision == 4)
        #expect(merged.sourceFormat == .lrc)
        #expect(merged.sourceLanguage == "ja")
        #expect(merged.metadata == fixture.existing.metadata)
        #expect(merged.lines.count == 3)

        #expect(merged.lines[0].id == fixture.line1Id)
        #expect(merged.lines[0].text == "青い紙船")
        #expect(merged.lines[0].translations["zh-Hans"] == fixture.manualTrans)
        #expect(merged.lines[0].pronunciation == fixture.aiPron)
        #expect(merged.lines[0].studyNote == fixture.studyNote)
        #expect(merged.lines[0].startMs == 1_100)
        #expect(merged.lines[0].endMs == 3_800)
        #expect(merged.lines[0].wordSpans?.count == 2)

        #expect(merged.lines[1].id == fixture.line2Id)
        #expect(merged.lines[1].text == "  🌊白い灯台  ")
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 5_200, endMs: 6_000),
            LyricWordSpan(utf16Location: 4, utf16Length: 4, startMs: 6_000, endMs: 7_800)
        ])

        #expect(merged.lines[2].id == fixture.line3Id)
        #expect(merged.lines[2].text.isEmpty)

        #expect(preview.totalTargetLines == 2)
        #expect(preview.matchedExactCount == 2)
        #expect(preview.textDiffCount == 0)
        #expect(preview.ambiguousCount == 0)
        #expect(preview.unmatchedCount == 0)
        #expect(preview.existingUserDelayMs == 320)
        #expect(preview.existingTranslationCount == 1)
        #expect(preview.existingPronunciationCount == 1)
        #expect(preview.existingStudyNoteCount == 1)
        #expect(preview.canApply)
    }

    @Test("措辞差异（即便同时带标点/全半角差异）归类 .textDiff，不相关行归类 .unmatched，绝不强行切词")
    func textDifferencesAndUnmatchedLinesAreProtected() {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "夜明けの港へ"),
                // 措辞不同且带标点差异（有效字符不等；锚点窗口内相似度 ≥ 0.45 → textDiff）
                // 仅标点/大小写/全半角差异的可安全投影场景见 WordTimingMergePunctuationTests。
                LyricLine(startMs: 4_000, text: "青い帆船！"),
                // 措辞不同且带全半角与大小写差异 → textDiff
                LyricLine(startMs: 7_000, text: "ＳＴＡＲ  ＮＩＧＨＴ"),
                // 完全不相关行 → unmatched
                LyricLine(startMs: 10_000, text: "独自留存的尾注句子"),
                LyricLine(startMs: 13_000, text: "白い灯台")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .yrc,
            lines: [
                Self.makeWordTimedLine(
                    startMs: 1_000, endMs: 3_000, text: "夜明けの港へ",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 1_000, endMs: 3_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 4_000, endMs: 6_000, text: "青い紙船",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 4_000, endMs: 6_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 7_000, endMs: 9_000, text: "star light",
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 7_000, endMs: 8_000),
                        LyricWordSpan(utf16Location: 5, utf16Length: 5, startMs: 8_000, endMs: 9_000)
                    ]
                ),
                Self.makeWordTimedLine(
                    startMs: 13_000, endMs: 15_000, text: "白い灯台",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 13_000, endMs: 15_000)]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )

        #expect(preview.matchedExactCount == 2)
        #expect(preview.textDiffCount == 2)
        #expect(preview.unmatchedCount == 1)
        #expect(preview.ambiguousCount == 0)

        #expect(preview.lineResults[0].status == .matched(sourceLineText: "夜明けの港へ", spanCount: 1))
        #expect(preview.lineResults[1].status == .textDiff(sourceLineText: "青い紙船"))
        #expect(preview.lineResults[2].status == .textDiff(sourceLineText: "star light"))
        #expect(preview.lineResults[3].status == .unmatched)
        #expect(preview.lineResults[4].status == .matched(sourceLineText: "白い灯台", spanCount: 1))

        // 被保护的行绝不写入 wordSpans，原文丝毫未改。
        #expect(merged.lines[1].wordSpans == nil)
        #expect(merged.lines[1].text == "青い帆船！")
        #expect(merged.lines[2].wordSpans == nil)
        #expect(merged.lines[2].text == "ＳＴＡＲ  ＮＩＧＨＴ")
        #expect(merged.lines[3].wordSpans == nil)
    }

    @Test("副歌重复句：有时间轴时按单调+时间差消歧，无时间轴且重复次数不等归类 .ambiguous")
    func repeatedChorusTimedDisambiguationAndUntimedAmbiguity() {
        let chorus = "星光落满旧港口"
        let incoming = LyricDocument(
            sourceFormat: .yrc,
            lines: [
                Self.makeWordTimedLine(
                    startMs: 10_000, endMs: 13_000, text: "第一段主歌",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 10_000, endMs: 13_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 30_000, endMs: 34_000, text: chorus,
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 30_000, endMs: 34_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 70_000, endMs: 74_000, text: chorus,
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 70_000, endMs: 74_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 120_000, endMs: 124_000, text: chorus,
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 120_000, endMs: 124_000)]
                )
            ]
        )

        // 1) 原文档有时间轴（2 遍副歌位于 30s 与 120s，源文档 3 遍）：优先配 30s 与 120s，跳过 70s。
        let timedExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 10_200, text: "第一段主歌"),
                LyricLine(startMs: 29_800, text: chorus),
                LyricLine(startMs: 119_500, text: chorus)
            ]
        )
        let (timedMerged, timedPreview) = WordTimingMergeService.merge(
            existingDocument: timedExisting,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )
        #expect(timedPreview.matchedExactCount == 3)
        #expect(timedPreview.ambiguousCount == 0)
        #expect(timedMerged.lines[1].startMs == 30_000)
        #expect(timedMerged.lines[2].startMs == 120_000)

        // 2) 原文档为无时间轴纯文本（2 遍副歌 vs 源文档 3 遍）：不能盲猜，2 遍副歌均标 .ambiguous。
        let untimedExisting = LyricDocument(
            sourceFormat: .text,
            lines: [
                LyricLine(startMs: nil, text: "第一段主歌"),
                LyricLine(startMs: nil, text: chorus),
                LyricLine(startMs: nil, text: chorus)
            ]
        )
        let (untimedMerged, untimedPreview) = WordTimingMergeService.merge(
            existingDocument: untimedExisting,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )
        #expect(untimedPreview.matchedExactCount == 1)
        #expect(untimedPreview.ambiguousCount == 2)
        #expect(untimedPreview.lineResults[0].status == .matched(sourceLineText: "第一段主歌", spanCount: 1))
        #expect(untimedPreview.lineResults[1].status == .ambiguous)
        #expect(untimedPreview.lineResults[2].status == .ambiguous)
        #expect(untimedMerged.lines[0].startMs == 10_000)
        #expect(untimedMerged.lines[1].startMs == nil)
        #expect(untimedMerged.lines[1].wordSpans == nil)
        #expect(untimedMerged.lines[2].wordSpans == nil)

        // 3) 原文档为无时间轴纯文本但重复次数相等（3 遍 vs 3 遍）：单调一一对应无歧义。
        let equalUntimedExisting = LyricDocument(
            sourceFormat: .text,
            lines: [
                LyricLine(startMs: nil, text: "第一段主歌"),
                LyricLine(startMs: nil, text: chorus),
                LyricLine(startMs: nil, text: chorus),
                LyricLine(startMs: nil, text: chorus)
            ]
        )
        let (equalMerged, equalPreview) = WordTimingMergeService.merge(
            existingDocument: equalUntimedExisting,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )
        #expect(equalPreview.matchedExactCount == 4)
        #expect(equalPreview.ambiguousCount == 0)
        #expect(equalMerged.lines[1].startMs == 30_000)
        #expect(equalMerged.lines[2].startMs == 70_000)
        #expect(equalMerged.lines[3].startMs == 120_000)
    }

    @Test("跨 sourceOffsetMs 换算、负值保护与异剪辑版大时间差相对平移贴合原行起点")
    func crossSourceOffsetConversionNegativeGuardAndLargeDeltaSnap() {
        // existing.sourceOffsetMs = 500, incoming.sourceOffsetMs = 1_200 → rawDelta = -700ms。
        let existing = LyricDocument(
            sourceOffsetMs: 500,
            lines: [
                // 换算后为 400 - 1200 + 500 = -300 < 0 → 保护跳过。
                LyricLine(startMs: 1_000, text: "越界前导句"),
                // 换算后为 5_700 - 1_200 + 500 = 5_000，与原 5_400 相差 400ms ≤ 2500ms → 采用换算值 5_000。
                LyricLine(startMs: 5_400, text: "同音源基线句"),
                // 换算后为 20_700 - 1_200 + 500 = 20_000，与原 12_000 相差 8_000ms > 2500ms → 平移贴合 12_000。
                LyricLine(startMs: 12_000, text: "异剪辑版平移句")
            ]
        )

        let incoming = LyricDocument(
            sourceFormat: .lrc,
            sourceOffsetMs: 1_200,
            lines: [
                Self.makeWordTimedLine(
                    startMs: 400, endMs: 1_000, text: "越界前导句",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 400, endMs: 1_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 5_700, endMs: 8_200, text: "同音源基线句",
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 5_700, endMs: 6_900),
                        LyricWordSpan(utf16Location: 3, utf16Length: 3, startMs: 6_900, endMs: 8_200)
                    ]
                ),
                Self.makeWordTimedLine(
                    startMs: 20_700, endMs: 24_000, text: "异剪辑版平移句",
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 20_700, endMs: 22_100),
                        LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 22_100, endMs: 24_000)
                    ]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 150,
            incomingDocument: incoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(merged.sourceOffsetMs == 500)
        #expect(preview.matchedExactCount == 2)
        #expect(preview.unmatchedCount == 1)

        // 第一行因换算负值被保护跳过，原 startMs 与 nil wordSpans 保留。
        #expect(merged.lines[0].startMs == 1_000)
        #expect(merged.lines[0].wordSpans == nil)

        // 第二行：≤ 2500ms，写入换算后的时间（5000..7500）。
        #expect(merged.lines[1].startMs == 5_000)
        #expect(merged.lines[1].endMs == 7_500)
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 5_000, endMs: 6_200),
            LyricWordSpan(utf16Location: 3, utf16Length: 3, startMs: 6_200, endMs: 7_500)
        ])

        // 第三行：> 2500ms，相对平移 -8000ms 贴合原行起点 12_000（保持词段相对节奏）。
        #expect(merged.lines[2].startMs == 12_000)
        #expect(merged.lines[2].endMs == 15_300)
        #expect(merged.lines[2].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 12_000, endMs: 13_400),
            LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 13_400, endMs: 15_300)
        ])
    }

    @Test("畸形源词段切破 UTF-16 低代理项时安全跳过，不产出非法文档")
    func brokenSurrogateSpanInSourceIsSafelyRejected() {
        let existing = LyricDocument(
            lines: [LyricLine(startMs: 1_000, text: "🌊灯塔")]
        )
        let malformedIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                Self.makeWordTimedLine(
                    startMs: 1_000,
                    endMs: 3_000,
                    text: "🌊灯塔",
                    // 故意把 2 UTF-16 单元的 🌊 从中间切开。
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: 2_000),
                        LyricWordSpan(utf16Location: 1, utf16Length: 3, startMs: 2_000, endMs: 3_000)
                    ]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 0,
            incomingDocument: malformedIncoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 0)
        #expect(preview.canApply == false)
        #expect(merged.lines[0].wordSpans == nil)
    }

    @Test("existingUserDelayMs 参与重复副歌时间消歧，异基线大差值回贴原 raw startMs")
    func userDelayParticipatesInChorusDisambiguation() {
        let chorus = "星光落满旧港口"
        let existing = LyricDocument(
            lines: [LyricLine(startMs: 10_000, text: chorus)]
        )
        let incoming = LyricDocument(
            sourceFormat: .yrc,
            lines: [
                Self.makeWordTimedLine(
                    startMs: 10_000,
                    endMs: 12_000,
                    text: chorus,
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 10_000, endMs: 12_000)]
                ),
                Self.makeWordTimedLine(
                    startMs: 30_000,
                    endMs: 34_500,
                    text: chorus,
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 30_000, endMs: 32_000),
                        LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 32_000, endMs: 34_500)
                    ]
                )
            ]
        )

        // existingUserDelayMs = +20_000 → effectiveStartMs = 30_000，应命中第 2 遍（2 个词段，总长 4500ms），
        // 再因 |30_000 - 10_000| > 2500 平移贴合原起点 10_000（endMs = 14_500）。
        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 20_000,
            incomingDocument: incoming
        )
        #expect(preview.matchedExactCount == 1)
        #expect(merged.lines[0].startMs == 10_000)
        #expect(merged.lines[0].endMs == 14_500)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 10_000, endMs: 12_000),
            LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 12_000, endMs: 14_500)
        ])
    }
}

private extension WordTimingMergeTests {

    struct RichLineFixture {
        let existing: LyricDocument
        let incoming: LyricDocument
        let line1Id: UUID
        let line2Id: UUID
        let line3Id: UUID
        let manualTrans: Translation
        let aiPron: LinePronunciation
        let studyNote: LineStudyNote
    }

    static func makeWordTimedLine(
        startMs: Int64,
        endMs: Int64?,
        text: String,
        spans: [LyricWordSpan],
        isBackground: Bool? = nil
    ) -> LyricLine {
        LyricLine(
            startMs: startMs,
            text: text,
            endMs: endMs,
            wordSpans: spans,
            isBackground: isBackground
        )
    }

    static func makeRichExactAndWhitespaceFixture() -> RichLineFixture {
        let line1Id = UUID()
        let line2Id = UUID()
        let line3Id = UUID()
        let manualTrans = Translation(text: "人工精译海港晨雾", source: .manual, needsReview: false)
        let aiPron = LinePronunciation(style: .romaji, text: "aoi kamibune", source: .ai(model: "mock"))
        let studyNote = LineStudyNote(
            grammarSummary: "虚构文法笔记",
            singingTips: "轻声起拍",
            source: .manual(),
            updatedAt: "2026-01-01T00:00:00Z"
        )
        let existing = LyricDocument(
            revision: 4,
            sourceLanguage: "ja",
            sourceFormat: .lrc,
            sourceOffsetMs: 0,
            originalText: "old-raw",
            originalFilename: "my-harbor.lrc",
            metadata: ["ti": ["虚构晨港"], FetchedLyricsMetadataKeys.externalRef: ["netease:song:8801"]],
            lines: [
                LyricLine(
                    id: line1Id,
                    startMs: 1_000,
                    text: "青い紙船",
                    translations: ["zh-Hans": manualTrans],
                    pronunciation: aiPron,
                    studyNote: studyNote
                ),
                LyricLine(id: line2Id, startMs: 5_000, text: "  🌊白い灯台  "),
                LyricLine(id: line3Id, startMs: 9_000, text: "")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                makeWordTimedLine(
                    startMs: 1_100,
                    endMs: 3_800,
                    text: "青い紙船",
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_100, endMs: 2_300),
                        LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 2_300, endMs: 3_800)
                    ]
                ),
                makeWordTimedLine(
                    startMs: 3_900,
                    endMs: 4_500,
                    text: "青い紙船",
                    spans: [LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 3_900, endMs: 4_500)],
                    isBackground: true
                ),
                makeWordTimedLine(
                    startMs: 5_200,
                    endMs: 8_000,
                    text: "🌊白い灯台 ",
                    spans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 5_200, endMs: 6_000),
                        LyricWordSpan(utf16Location: 2, utf16Length: 4, startMs: 6_000, endMs: 7_800),
                        LyricWordSpan(utf16Location: 6, utf16Length: 1, startMs: 7_800, endMs: 8_000)
                    ]
                )
            ]
        )
        return RichLineFixture(
            existing: existing,
            incoming: incoming,
            line1Id: line1Id,
            line2Id: line2Id,
            line3Id: line3Id,
            manualTrans: manualTrans,
            aiPron: aiPron,
            studyNote: studyNote
        )
    }
}
