import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppServices

// 逐字时间轴合并的标点/大小写/全半角容差单测（全部采用原创虚构歌词）。
// 复现场景：本地 LRC 短句以逗号结尾，而逐字源（TTML/YRC）同句不带逗号，
// 紧随其后的长句两边完全一致——修复前短句整句被归为 `.textDiff` 而缺失逐字扫词。

@Suite("无损逐字时间轴合并：标点与大小写容差")
struct WordTimingMergePunctuationTests {

    @Test("LRC 短句尾随逗号、逐字源无逗号：按字符一一投影补齐逐字，逗号并入末词，原行数据不变")
    func trailingCommaShortLineGetsWordTimings() throws {
        let shortId = UUID()
        let longId = UUID()
        let manual = Translation(text: "我在灯火里醒来", source: .manual, needsReview: false)
        let existing = LyricDocument(
            revision: 2,
            sourceFormat: .lrc,
            lines: [
                LyricLine(id: shortId, startMs: 12_300, text: "I wake beside the lantern,", translations: ["zh-Hans": manual]),
                LyricLine(id: longId, startMs: 14_420, text: "a paper sky that hums a tune")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                Self.timedLine(12_150, 14_380, "I wake beside the lantern", words: [
                    [0, 1, 12_150, 12_400], [2, 4, 12_400, 12_800], [7, 6, 12_800, 13_300],
                    [14, 3, 13_300, 13_600], [18, 7, 13_600, 14_380]
                ]),
                Self.timedLine(14_380, 17_000, "a paper sky that hums a tune", words: [
                    [0, 1, 14_380, 14_500], [2, 5, 14_500, 15_000], [8, 3, 15_000, 15_400],
                    [12, 4, 15_400, 15_800], [17, 4, 15_800, 16_300], [22, 1, 16_300, 16_500],
                    [24, 4, 16_500, 17_000]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)
        #expect(preview.textDiffCount == 0)
        #expect(preview.lineResults[0].status == .matched(sourceLineText: "I wake beside the lantern", spanCount: 5))

        let short = merged.lines[0]
        #expect(short.id == shortId)
        #expect(short.text == "I wake beside the lantern,")
        #expect(short.translations["zh-Hans"] == manual)
        #expect(short.startMs == 12_150)
        #expect(short.endMs == 14_380)
        let spans = try #require(short.wordSpans)
        #expect(spans.count == 5)
        // 末词 "lantern" 扩展吸收紧随其后的逗号 "lantern,"，时间仍取源词段原值。
        #expect(spans.last == LyricWordSpan(utf16Location: 18, utf16Length: 8, startMs: 13_600, endMs: 14_380))
        #expect(merged.lines[1].id == longId)
        #expect(merged.lines[1].wordSpans?.count == 7)
    }

    @Test("仅大小写、句内逗号与全半角差异：安全投影；措辞不同仍归 .textDiff 保护原句")
    func caseAndInnerPunctuationDifferencesAreProjected() throws {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "drift along, under paper moons"),
                LyricLine(startMs: 4_000, text: "ＭＯＯＮ  ＲＩＶＥＲ！"),
                LyricLine(startMs: 7_000, text: "the harbor bells are calling"),
                LyricLine(startMs: 10_000, text: "青い紙船、"),
                LyricLine(startMs: 13_000, text: "last light over the pier")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                Self.timedLine(1_000, 3_500, "Drift along under paper moons ", words: [
                    [0, 6, 1_000, 1_500], [6, 6, 1_500, 2_000], [12, 6, 2_000, 2_500],
                    [18, 6, 2_500, 3_000], [24, 6, 3_000, 3_500]
                ]),
                Self.timedLine(4_000, 6_000, "moon river", words: [
                    [0, 4, 4_000, 5_000], [5, 5, 5_000, 6_000]
                ]),
                Self.timedLine(7_000, 9_000, "the harbor lights are calling", words: [
                    [0, 28, 7_000, 9_000]
                ]),
                Self.timedLine(10_000, 12_000, "青い紙船", words: [
                    [0, 2, 10_000, 11_000], [2, 2, 11_000, 12_000]
                ]),
                Self.timedLine(13_000, 15_000, "last light over the pier", words: [
                    [0, 24, 13_000, 15_000]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 4)
        #expect(preview.textDiffCount == 1)
        // 源词段带尾随空格（"Drift "）只映射到有效字符；"along" 吸收句内逗号成 "along,"。
        #expect(merged.lines[0].text == "drift along, under paper moons")
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 1_000, endMs: 1_500),
            LyricWordSpan(utf16Location: 6, utf16Length: 6, startMs: 1_500, endMs: 2_000),
            LyricWordSpan(utf16Location: 13, utf16Length: 5, startMs: 2_000, endMs: 2_500),
            LyricWordSpan(utf16Location: 19, utf16Length: 5, startMs: 2_500, endMs: 3_000),
            LyricWordSpan(utf16Location: 25, utf16Length: 5, startMs: 3_000, endMs: 3_500)
        ])
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 4_000, endMs: 5_000),
            LyricWordSpan(utf16Location: 6, utf16Length: 6, startMs: 5_000, endMs: 6_000)
        ])
        #expect(preview.lineResults[2].status == .textDiff(sourceLineText: "the harbor lights are calling"))
        #expect(merged.lines[2].wordSpans == nil)
        #expect(merged.lines[3].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 10_000, endMs: 11_000),
            LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 11_000, endMs: 12_000)
        ])
    }

    @Test("已带部分逐字的文档再次补充：缺失行补齐，已有逐字行保持不变，用户偏移与译注保留")
    func remergeOntoPartiallyTimedDocumentFillsOnlyGaps() throws {
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                Self.timedLine(20_000, 22_000, "We fold the evening", words: [
                    [0, 2, 20_000, 20_400], [3, 4, 20_400, 20_900], [8, 3, 20_900, 21_300], [12, 7, 21_300, 22_000]
                ]),
                Self.timedLine(22_000, 25_000, "into a boat of starlight", words: [
                    [0, 4, 22_000, 22_600], [5, 1, 22_600, 22_800], [7, 4, 22_800, 23_400],
                    [12, 2, 23_400, 23_700], [15, 9, 23_700, 25_000]
                ])
            ]
        )
        let firstId = UUID()
        let secondId = UUID()
        let note = Translation(text: "我们把黄昏折起", source: .imported, needsReview: false)
        let existingSecondSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 22_000, endMs: 22_600),
            LyricWordSpan(utf16Location: 5, utf16Length: 1, startMs: 22_600, endMs: 22_800),
            LyricWordSpan(utf16Location: 7, utf16Length: 4, startMs: 22_800, endMs: 23_400),
            LyricWordSpan(utf16Location: 12, utf16Length: 2, startMs: 23_400, endMs: 23_700),
            LyricWordSpan(utf16Location: 15, utf16Length: 9, startMs: 23_700, endMs: 25_000)
        ]
        // 模拟修复前的第一次合并结果：长句已有逐字，逗号短句缺失。
        let partial = LyricDocument(
            revision: 2,
            sourceFormat: .lrc,
            lines: [
                LyricLine(id: firstId, startMs: 20_100, text: "We fold the evening,", translations: ["zh-Hans": note]),
                LyricLine(
                    id: secondId, startMs: 22_000, text: "into a boat of starlight",
                    endMs: 25_000, wordSpans: existingSecondSpans
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: partial,
            existingUserDelayMs: -150,
            incomingDocument: incoming
        )

        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)
        #expect(preview.existingUserDelayMs == -150)
        #expect(merged.id == partial.id)
        #expect(merged.lines.map(\.id) == [firstId, secondId])
        #expect(merged.lines[0].text == "We fold the evening,")
        #expect(merged.lines[0].translations["zh-Hans"] == note)
        #expect(merged.lines[0].wordSpans?.last == LyricWordSpan(
            utf16Location: 12, utf16Length: 8, startMs: 21_300, endMs: 22_000
        ))
        #expect(merged.lines[1] == partial.lines[1])
    }

    @Test("仅由标点组成的行不参与容差匹配，仍要求原文一致")
    func punctuationOnlyLinesStillRequireExactText() {
        let existing = LyricDocument(
            lines: [LyricLine(startMs: 1_000, text: "!!")]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [Self.timedLine(1_000, 2_000, "??", words: [[0, 2, 1_000, 2_000]])]
        )
        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing,
            existingUserDelayMs: 0,
            incomingDocument: incoming
        )
        #expect(preview.matchedExactCount == 0)
        #expect(merged.lines[0].wordSpans == nil)
    }
}

private extension WordTimingMergePunctuationTests {
    static func timedLine(
        _ startMs: Int64,
        _ endMs: Int64,
        _ text: String,
        words: [[Int64]]
    ) -> LyricLine {
        LyricLine(
            startMs: startMs,
            text: text,
            endMs: endMs,
            wordSpans: words.map {
                LyricWordSpan(utf16Location: Int($0[0]), utf16Length: Int($0[1]), startMs: $0[2], endMs: $0[3])
            }
        )
    }
}
