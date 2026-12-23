import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppServices

// 词级规范等价对齐与安全投影单测（全部采用原创虚构歌词）。

@Suite("词级规范等价对齐：连字符拉音、数字百分号与缩约")
struct WordTimingMergeTokenCanonicalTests {

    @Test("连字符拉音、跨连字符重叠、颤音、拖腔尾音与三连字母拉伸均精准投影，且拒绝反例误配")
    func hyphenElongationOverlapFillerAndStrictNegatives() {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Harbor tide will gleam tonight"),
                LyricLine(startMs: 5_000, text: "Lower the lamp and hold"),
                LyricLine(startMs: 9_000, text: "Wave to the pier, oh yeah"),
                // 严格反例：绝不误匹配 well-known↔well、check-in↔check、to↔too。
                LyricLine(startMs: 13_000, text: "A well lamp"),
                LyricLine(startMs: 16_000, text: "We check the pier"),
                LyricLine(startMs: 19_000, text: "Drift to the bay")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(1_050, 3_600, "Harbor tide will glea-eam tonigh-ight", words: [
                    [0, 6, 1_050, 1_400], [7, 4, 1_400, 1_700], [12, 4, 1_700, 2_000],
                    [17, 4, 2_000, 2_400], [21, 4, 2_400, 2_800], [26, 6, 2_800, 3_200], [32, 5, 3_200, 3_600]
                ]),
                WordTimingMergeEnhancedTests.timedLine(5_050, 7_500, "Lower-er-er the lamp and hold-hold", words: [
                    [0, 5, 5_050, 5_400], [5, 6, 5_400, 5_900], [12, 3, 5_900, 6_200],
                    [16, 4, 6_200, 6_600], [21, 3, 6_600, 6_900], [25, 4, 6_900, 7_200], [29, 5, 7_200, 7_500]
                ]),
                WordTimingMergeEnhancedTests.timedLine(9_050, 12_000, "Wave-oh-oh-oh to the pier, oh-oh-oh-oh yeahhh", words: [
                    [0, 4, 9_050, 9_400], [4, 9, 9_400, 9_900], [14, 2, 9_900, 10_100],
                    [17, 3, 10_100, 10_400], [21, 4, 10_400, 10_800],
                    [27, 11, 10_800, 11_400], [39, 6, 11_400, 12_000]
                ]),
                WordTimingMergeEnhancedTests.timedLine(13_050, 14_500, "A well-known lamp", words: [[0, 17, 13_050, 14_500]]),
                WordTimingMergeEnhancedTests.timedLine(16_050, 17_500, "We check-in the pier", words: [[0, 20, 16_050, 17_500]]),
                WordTimingMergeEnhancedTests.timedLine(19_050, 20_500, "Drift too the bay", words: [[0, 17, 19_050, 20_500]])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 3)
        // "gleam" 合并 glea-eam 两个源 span [2_000, 2_800]，"tonight" 合并 tonigh-ight [2_800, 3_600]。
        #expect(merged.lines[0].wordSpans?.count == 5)
        #expect(merged.lines[0].wordSpans?[3] == LyricWordSpan(utf16Location: 17, utf16Length: 5, startMs: 2_000, endMs: 2_800))
        #expect(merged.lines[0].wordSpans?[4] == LyricWordSpan(utf16Location: 23, utf16Length: 7, startMs: 2_800, endMs: 3_600))
        // "Lower" 合并 Lower-er-er [5_050, 5_900]，"hold" 合并 hold-hold [6_900, 7_500]。
        #expect(merged.lines[1].wordSpans?.first == LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 5_050, endMs: 5_900))
        #expect(merged.lines[1].wordSpans?.last == LyricWordSpan(utf16Location: 19, utf16Length: 4, startMs: 6_900, endMs: 7_500))
        // "Wave" 合并 Wave-oh-oh-oh [9_050, 9_900]，"yeah" 命中 yeahhh [11_400, 12_000]。
        #expect(merged.lines[2].wordSpans?.first == LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 9_050, endMs: 9_900))
        #expect(merged.lines[2].wordSpans?.last == LyricWordSpan(utf16Location: 21, utf16Length: 4, startMs: 11_400, endMs: 12_000))
        // 严格反例全部受保护未写入 wordSpans。
        #expect(merged.lines[3].wordSpans == nil)
        #expect(merged.lines[4].wordSpans == nil)
        #expect(merged.lines[5].wordSpans == nil)
    }

    @Test("数字与百分号等价：精确词保留音节级子词段、静默百分号吸收、跨词大词段自动合并且不错并独立数字")
    func numbersPercentSyllablePreservationAndSilentPercent() throws {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Lantern glow at 1%"),
                LyricLine(startMs: 4_000, text: "Count 20 bells"),
                LyricLine(startMs: 7_000, text: "(20 30 45%)"),
                LyricLine(startMs: 10_000, text: "(80 90 99%)"),
                LyricLine(startMs: 13_000, text: "Signal 100%"),
                LyricLine(startMs: 16_000, text: "Three two one sail")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                // "Lan-tern" 具 2 个音节级子词段，合并后目标 "Lantern" 必须完整保留 2 个音节词段；"One " 尾随空格不跨词。
                WordTimingMergeEnhancedTests.timedLine(1_050, 3_200, "Lan-tern glow at One percent", words: [
                    [0, 4, 1_050, 1_300], [4, 4, 1_300, 1_600],
                    [9, 4, 1_600, 2_000], [14, 2, 2_000, 2_200],
                    [17, 4, 2_200, 2_600], [21, 7, 2_600, 3_200]
                ]),
                WordTimingMergeEnhancedTests.timedLine(4_050, 5_800, "Count twenty bells", words: [
                    [0, 5, 4_050, 4_600], [6, 6, 4_600, 5_200], [13, 5, 5_200, 5_800]
                ]),
                // 背景和声省略 % 且含常见拼写误写 fourty-five。
                WordTimingMergeEnhancedTests.timedLine(7_050, 9_000, "Twenty thirty fourty-five", words: [
                    [0, 6, 7_050, 7_600], [7, 6, 7_600, 8_200], [14, 11, 8_200, 9_000]
                ], isBackground: true),
                WordTimingMergeEnhancedTests.timedLine(10_050, 12_000, "Eighty ninety ninety-nine", words: [
                    [0, 6, 10_050, 11_000], [7, 6, 11_000, 11_500], [14, 11, 11_500, 12_000]
                ], isBackground: true),
                // 单个源 span 覆盖 "One hundred percent"，验证自动合并为单个 "100%" 词段绝不编造中间时间。
                WordTimingMergeEnhancedTests.timedLine(13_050, 15_000, "Signal One hundred percent", words: [
                    [0, 6, 13_050, 14_000], [7, 19, 14_000, 15_000]
                ]),
                WordTimingMergeEnhancedTests.timedLine(16_050, 18_500, "3 2 1 sail", words: [
                    [0, 1, 16_050, 17_000], [2, 1, 17_000, 17_500], [4, 1, 17_500, 18_000], [6, 4, 18_000, 18_500]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 6)

        // 行 0："Lan" + "tern" 两音节保留，"1" 和 "%" 分别拿到 2_200..2_600 与 2_600..3_200。
        let line0Spans = try #require(merged.lines[0].wordSpans)
        #expect(line0Spans.count == 6)
        #expect(line0Spans[0] == LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 1_050, endMs: 1_300))
        #expect(line0Spans[1] == LyricWordSpan(utf16Location: 3, utf16Length: 4, startMs: 1_300, endMs: 1_600))
        #expect(line0Spans[4] == LyricWordSpan(utf16Location: 16, utf16Length: 1, startMs: 2_200, endMs: 2_600))
        #expect(line0Spans[5] == LyricWordSpan(utf16Location: 17, utf16Length: 1, startMs: 2_600, endMs: 3_200))

        // 行 2 & 行 3：静默 % 并入末数字并吸收括号。
        #expect(merged.lines[2].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 7_050, endMs: 7_600),
            LyricWordSpan(utf16Location: 4, utf16Length: 2, startMs: 7_600, endMs: 8_200),
            LyricWordSpan(utf16Location: 7, utf16Length: 4, startMs: 8_200, endMs: 9_000)
        ])
        #expect(merged.lines[3].wordSpans?.count == 3)
        // 行 4：单源 span 跨词自动合并 "100%" 为 14_000..15_000。
        #expect(merged.lines[4].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 13_050, endMs: 14_000),
            LyricWordSpan(utf16Location: 7, utf16Length: 4, startMs: 14_000, endMs: 15_000)
        ])
        // 行 5：Three / two / one 各自独立映射为 3 个数字词段。
        #expect(merged.lines[5].wordSpans?.count == 4)
    }

    @Test("常见缩约合写、中英混排、方案 A 词级回退与无时间轴重复歧义拦截")
    func colloquialMixedScriptPlanAFallbackAndUntimedAmbiguity() {
        let planAMain = WordTimingMergeEnhancedTests.timedLine(
            10_000, 11_800, "Silver ti-i-ide",
            words: [[0, 6, 10_000, 10_800], [7, 8, 10_800, 11_800]]
        )
        let planABg = WordTimingMergeEnhancedTests.timedLine(
            11_900, 13_200, "glow forty-five",
            words: [[0, 4, 11_900, 12_500], [5, 10, 12_500, 13_200]],
            isBackground: true, parentLineId: planAMain.id
        )
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Everyday I'm gonna keep runnin' alright"),
                LyricLine(startMs: 6_000, text: "港湾的1%星光"),
                LyricLine(startMs: 10_000, text: "Silver tide (glow 45%)")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(1_050, 4_500, "Every day I am going to keep running all right", words: [
                    [0, 5, 1_050, 1_400], [6, 3, 1_400, 1_700], [10, 1, 1_700, 1_900], [12, 2, 1_900, 2_100],
                    [15, 5, 2_100, 2_500], [21, 2, 2_500, 2_700], [24, 4, 2_700, 3_100],
                    [29, 7, 3_100, 3_700], [37, 3, 3_700, 4_100], [41, 5, 4_100, 4_500]
                ]),
                WordTimingMergeEnhancedTests.timedLine(6_050, 8_500, "港湾的one percent星光", words: [
                    [0, 3, 6_050, 7_000], [3, 3, 7_000, 7_400], [7, 7, 7_400, 8_000], [14, 2, 8_000, 8_500]
                ]),
                planAMain,
                planABg
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 3)
        #expect(merged.lines[0].wordSpans?.count == 6)
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 6_050, endMs: 7_000),
            LyricWordSpan(utf16Location: 3, utf16Length: 1, startMs: 7_000, endMs: 7_400),
            LyricWordSpan(utf16Location: 4, utf16Length: 1, startMs: 7_400, endMs: 8_000),
            LyricWordSpan(utf16Location: 5, utf16Length: 2, startMs: 8_000, endMs: 8_500)
        ])
        #expect(merged.lines[2].wordSpans?.count == 4)
        #expect(merged.lines[2].startMs == 10_000)
        #expect(merged.lines[2].endMs == 13_200)

        // 无时间轴目标在 Pass 1.5 遇 2 遍等价副歌时拦截标为 .ambiguous，绝不盲配。
        let untimed = LyricDocument(sourceFormat: .text, lines: [LyricLine(startMs: nil, text: "Signal at 1%")])
        let repeated = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(30_000, 32_000, "Signal at One percent", words: [[0, 21, 30_000, 32_000]]),
                WordTimingMergeEnhancedTests.timedLine(90_000, 92_000, "Signal at One percent", words: [[0, 21, 90_000, 92_000]])
            ]
        )
        let (untimedMerged, untimedPreview) = WordTimingMergeService.merge(
            existingDocument: untimed, existingUserDelayMs: 0, incomingDocument: repeated
        )
        #expect(untimedPreview.matchedExactCount == 0)
        #expect(untimedPreview.ambiguousCount == 1)
        #expect(untimedPreview.lineResults[0].status == .ambiguous)
        #expect(untimedMerged.lines[0].wordSpans == nil)
    }

    @Test("演职员岗位词补齐：音乐制作与弦乐演奏识别为 .creditMetadata 且不计入缺逐字演唱句")
    func newProductionAndStringsCreditRolesExcludedFromMissingVocalCount() {
        let credit1Id = UUID()
        let credit2Id = UUID()
        let vocalId = UUID()
        let existing = LyricDocument(
            lines: [
                LyricLine(id: credit1Id, startMs: 0, text: "音乐制作: 虚构工作室"),
                LyricLine(id: credit2Id, startMs: 500, text: "弦乐演奏: 晨港弦乐团"),
                LyricLine(id: vocalId, startMs: 2_000, text: "蓝色纸船")
            ]
        )
        let classified = LyricMetadataLineClassifier.classifyLines(in: existing)
        #expect(classified[credit1Id] == .creditMetadata)
        #expect(classified[credit2Id] == .creditMetadata)
        #expect(classified[vocalId] == nil)

        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(
                    2_050, 3_500, "蓝色纸船",
                    words: [[0, 2, 2_050, 2_800], [2, 2, 2_800, 3_500]]
                )
            ]
        )
        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 1)
        #expect(preview.mergedMissingWordTimingLineCount == 0)
    }

    @Test("连通分量无时间轴歧义：拦跨词形重复与竞抢已打轴源，且不误伤一主唱配一同文背景回声")
    func bipartiteUntimedAmbiguityAndPrimaryEchoPriority() {
        let uniqueSource = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(
                    30_050, 32_000, "Signal at One percent",
                    words: [[0, 6, 30_050, 30_500], [7, 2, 30_500, 30_800], [10, 3, 30_800, 31_300], [14, 7, 31_300, 32_000]]
                )
            ]
        )

        // 1) 无时间轴跨词形重复（"Signal at 1%" + "Signal at 1 percent"）面对唯一源：双双标 .ambiguous。
        let crossFormUntimed = LyricDocument(
            sourceFormat: .text,
            lines: [
                LyricLine(startMs: nil, text: "Signal at 1%"),
                LyricLine(startMs: nil, text: "Signal at 1 percent")
            ]
        )
        let (crossMerged, crossPreview) = WordTimingMergeService.merge(
            existingDocument: crossFormUntimed, existingUserDelayMs: 0, incomingDocument: uniqueSource
        )
        #expect(crossPreview.matchedExactCount == 0)
        #expect(crossPreview.ambiguousCount == 2)
        #expect(crossMerged.lines[0].wordSpans == nil)
        #expect(crossMerged.lines[1].wordSpans == nil)

        // 2) 同间隙「无时间轴行 + 已打轴行」竞抢唯一源：无时间轴标 .ambiguous，已打轴行稳拿唯一源。
        let mixedCompetition = LyricDocument(
            lines: [
                LyricLine(startMs: nil, text: "Signal at 1%"),
                LyricLine(startMs: 30_000, text: "Signal at 1%")
            ]
        )
        let (mixedMerged, mixedPreview) = WordTimingMergeService.merge(
            existingDocument: mixedCompetition, existingUserDelayMs: 0, incomingDocument: uniqueSource
        )
        #expect(LyricSchemaValidator.issues(in: mixedMerged).isEmpty)
        #expect(mixedPreview.matchedExactCount == 1)
        #expect(mixedPreview.ambiguousCount == 1)
        #expect(mixedPreview.lineResults[0].status == .ambiguous)
        #expect(mixedMerged.lines[0].wordSpans == nil)
        #expect(mixedMerged.lines[1].startMs == 30_050)
        #expect(mixedMerged.lines[1].wordSpans?.count == 4)

        // 3) 无时间轴单行面对「1 主唱 + 1 同文 x-bg 回声」：按主唱源组计为 1 == 1，正常命中主唱。
        let primaryWithEcho = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(
                    10_000, 12_000, "Signal at One percent", words: [[0, 21, 10_000, 12_000]]
                ),
                WordTimingMergeEnhancedTests.timedLine(
                    12_200, 13_500, "Signal at One percent", words: [[0, 21, 12_200, 13_500]], isBackground: true
                )
            ]
        )
        let singleUntimed = LyricDocument(sourceFormat: .text, lines: [LyricLine(startMs: nil, text: "Signal at 1%")])
        let (echoMerged, echoPreview) = WordTimingMergeService.merge(
            existingDocument: singleUntimed, existingUserDelayMs: 0, incomingDocument: primaryWithEcho
        )
        #expect(echoPreview.ambiguousCount == 0)
        #expect(echoPreview.matchedExactCount == 1)
        #expect(echoMerged.lines[0].startMs == 10_000)
    }

    @Test("标点与括号阻断跨词折叠，支持连字符百位词，且 Pass 3 父子和声遵守跨段时间上限")
    func punctuationBarrierBlocksFoldHyphenHundredAndLocalSwapTimeCap() {
        let existing = LyricDocument(
            lines: [
                // 标点与括号阻断：绝不跨逗号或括号误合并。
                LyricLine(startMs: 1_000, text: "Twenty, five, zero"),
                LyricLine(startMs: 4_000, text: "Going (to) sail"),
                LyricLine(startMs: 7_000, text: "All (right) now"),
                // 连字符百位词 one-hundred ↔ 100。
                LyricLine(startMs: 10_000, text: "Signal 100")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(1_050, 2_500, "25 0", words: [[0, 2, 1_050, 1_800], [3, 1, 1_800, 2_500]]),
                WordTimingMergeEnhancedTests.timedLine(4_050, 5_500, "Gonna sail", words: [[0, 5, 4_050, 4_800], [6, 4, 4_800, 5_500]]),
                WordTimingMergeEnhancedTests.timedLine(7_050, 8_500, "Alright now", words: [[0, 7, 7_050, 7_800], [8, 3, 7_800, 8_500]]),
                WordTimingMergeEnhancedTests.timedLine(
                    10_050, 12_000, "Signal one-hundred",
                    words: [[0, 6, 10_050, 11_200], [7, 11, 11_200, 12_000]]
                )
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 1)
        #expect(merged.lines[0].wordSpans == nil)
        #expect(merged.lines[1].wordSpans == nil)
        #expect(merged.lines[2].wordSpans == nil)
        #expect(merged.lines[3].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 10_050, endMs: 11_200),
            LyricWordSpan(utf16Location: 7, utf16Length: 3, startMs: 11_200, endMs: 12_000)
        ])

        // Pass 3 父子时间差上限守卫：长间奏后 40s 的同名和声绝不跨段吸附前句未消费子 x-bg。
        let mainLine = WordTimingMergeEnhancedTests.timedLine(5_000, 7_000, "Harbor bell", words: [[0, 11, 5_000, 7_000]])
        let earlyChild = WordTimingMergeEnhancedTests.timedLine(
            4_900, 5_400, "soft echo", words: [[0, 9, 4_900, 5_400]], isBackground: true, parentLineId: mainLine.id
        )
        let farExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 5_000, text: "Harbor bell"),
                LyricLine(startMs: 45_000, text: "(soft echo)")
            ]
        )
        let (farMerged, farPreview) = WordTimingMergeService.merge(
            existingDocument: farExisting,
            existingUserDelayMs: 0,
            incomingDocument: LyricDocument(sourceFormat: .ttml, lines: [earlyChild, mainLine])
        )
        #expect(farPreview.matchedExactCount == 1)
        #expect(farMerged.lines[1].wordSpans == nil)
    }
}
