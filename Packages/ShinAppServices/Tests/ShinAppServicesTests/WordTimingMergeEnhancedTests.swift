import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// 无损逐字时间轴合并增强能力单测（全部采用原创虚构歌词）。

@Suite("无损逐字合并增强：背景和声、复合拆并、符号与简繁")
struct WordTimingMergeEnhancedTests {

    @Test("独立 x-bg 背景和声可匹配普通 LRC 行，主唱与回声同名时主唱优先且不误判无时间目标为歧义")
    func backgroundHarmonyMatchesAndPrimaryTakesPriority() throws {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "Lanterns on the pier"),
                LyricLine(startMs: 4_100, text: "(Echo over bay)"),
                LyricLine(startMs: 7_000, text: "Paper sails")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                // 故意让背景回声时间戳更贴近 1_000，验证 primarySourceScore 优先于时间差。
                Self.timedLine(1_500, 3_600, "Lanterns on the pier", words: [
                    [0, 8, 1_500, 2_200], [9, 2, 2_200, 2_500], [12, 3, 2_500, 2_900], [16, 4, 2_900, 3_600]
                ]),
                Self.timedLine(1_050, 1_400, "Lanterns on the pier", words: [
                    [0, 20, 1_050, 1_400]
                ], isBackground: true),
                Self.timedLine(4_150, 5_600, "Echo over bay", words: [
                    [0, 4, 4_150, 4_600], [5, 4, 4_600, 5_100], [10, 3, 5_100, 5_600]
                ], isBackground: true),
                Self.timedLine(7_100, 8_500, "Paper sails", words: [
                    [0, 5, 7_100, 7_800], [6, 5, 7_800, 8_500]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 3)
        #expect(merged.lines[0].startMs == 1_500)
        #expect(merged.lines[0].wordSpans?.count == 4)
        #expect(merged.lines[1].startMs == 4_150)
        #expect(merged.lines[1].isBackground == nil)
        let bgSpans = try #require(merged.lines[1].wordSpans)
        #expect(bgSpans.first == LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 4_150, endMs: 4_600))
        #expect(bgSpans.last == LyricWordSpan(utf16Location: 11, utf16Length: 4, startMs: 5_100, endMs: 5_600))

        // 无时间轴纯文本：主唱+背景回声同名不误判 .ambiguous；仅背景源的单句也可匹配。
        let untimed = LyricDocument(
            sourceFormat: .text,
            lines: [
                LyricLine(startMs: nil, text: "Lanterns on the pier"),
                LyricLine(startMs: nil, text: "(Echo over bay)")
            ]
        )
        let (untimedMerged, untimedPreview) = WordTimingMergeService.merge(
            existingDocument: untimed, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(untimedPreview.ambiguousCount == 0)
        #expect(untimedPreview.matchedExactCount == 2)
        #expect(untimedMerged.lines[0].startMs == 1_500)
        #expect(untimedMerged.lines[1].startMs == 4_150)
    }

    @Test("方案 A：主句内嵌括号和声与多段穿插联合投影，保留原行数据并拒绝跨括号词段")
    func inlineParenthesizedAndInterleavedBackgroundProjection() throws {
        let line1Id = UUID()
        let line2Id = UUID()
        let line3Id = UUID()
        let manual = Translation(text: "港湾钟声轻响", source: .manual)
        let existing = LyricDocument(
            lines: [
                LyricLine(id: line1Id, startMs: 1_000, text: "蓝色纸船(轻轻漂浮)", translations: ["zh-Hans": manual]),
                LyricLine(id: line2Id, startMs: 5_000, text: "Morning tide (glowing warm) carries home (paper boat)"),
                LyricLine(id: line3Id, startMs: 12_000, text: "Wind (echo) blows")
            ]
        )
        let main1 = Self.timedLine(1_100, 3_000, "蓝色纸船", words: [[0, 2, 1_100, 2_000], [2, 2, 2_000, 3_000]])
        let bg1 = Self.timedLine(
            2_800, 4_200, "轻轻漂浮",
            words: [[0, 2, 2_800, 3_500], [2, 2, 3_500, 4_200]],
            isBackground: true, parentLineId: main1.id
        )
        let main2 = Self.timedLine(5_100, 8_000, "Morning tide carries home", words: [
            [0, 7, 5_100, 5_800], [8, 4, 5_800, 6_400], [13, 7, 6_400, 7_200], [21, 4, 7_200, 8_000]
        ])
        let bg2a = Self.timedLine(
            6_200, 6_900, "glowing warm",
            words: [[0, 7, 6_200, 6_600], [8, 4, 6_600, 6_900]],
            isBackground: true, parentLineId: main2.id
        )
        let bg2b = Self.timedLine(
            8_100, 9_500, "paper boat",
            words: [[0, 5, 8_100, 8_800], [6, 4, 8_800, 9_500]],
            isBackground: true, parentLineId: main2.id
        )
        // 反例：单个主句词段跨越了括号间隔（同时覆盖 Wind 与 blows）。
        let main3 = Self.timedLine(12_000, 14_000, "Wind blows", words: [[0, 10, 12_000, 14_000]])
        let bg3 = Self.timedLine(
            12_500, 13_500, "echo", words: [[0, 4, 12_500, 13_500]], isBackground: true, parentLineId: main3.id
        )

        let incoming = LyricDocument(sourceFormat: .ttml, lines: [main1, bg1, main2, bg2a, bg2b, main3, bg3])
        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 2)

        // 行 0：无空格紧贴括号时，"船" 不抢走 "("，"(" 和 ")" 归入和声首末词。
        #expect(merged.lines[0].id == line1Id)
        #expect(merged.lines[0].text == "蓝色纸船(轻轻漂浮)")
        #expect(merged.lines[0].translations["zh-Hans"] == manual)
        #expect(merged.lines[0].startMs == 1_100)
        #expect(merged.lines[0].endMs == 4_200)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_100, endMs: 2_000),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 2_000, endMs: 3_000),
            LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 2_800, endMs: 3_500),
            LyricWordSpan(utf16Location: 7, utf16Length: 3, startMs: 3_500, endMs: 4_200)
        ])

        // 行 1：多段穿插，8 个词段严格有序覆盖主句两段与括号两段。
        #expect(merged.lines[1].id == line2Id)
        #expect(merged.lines[1].startMs == 5_100)
        #expect(merged.lines[1].endMs == 9_500)
        #expect(merged.lines[1].wordSpans?.count == 8)

        // 行 2：单 span 跨括号间隔被拒绝，原句受保护。
        #expect(merged.lines[2].id == line3Id)
        #expect(merged.lines[2].wordSpans == nil)
    }

    @Test("符号忽略、简繁体等价、NFKC 多字符展开合并与 Emoji 词段保留")
    func symbolsTraditionalSimplifiedNFKCExpansionAndEmojiRetention() throws {
        let existing = LyricDocument(
            lines: [
                LyricLine(startMs: 1_000, text: "O'clock drift 〜 ♪"),
                LyricLine(startMs: 4_000, text: "白晝燈臺映紙船"),
                LyricLine(startMs: 7_000, text: "ﬁrelight"),
                LyricLine(startMs: 10_000, text: "🎵星港🌊灯火"),
                LyricLine(startMs: 13_000, text: "🎵夜潮")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                Self.timedLine(1_050, 3_000, "O`clock drift ～ ☆", words: [
                    [0, 7, 1_050, 2_000], [8, 5, 2_000, 3_000]
                ]),
                Self.timedLine(4_050, 6_000, "白昼灯台映纸船", words: [
                    [0, 4, 4_050, 5_000], [4, 3, 5_000, 6_000]
                ]),
                Self.timedLine(7_050, 9_000, "firelight", words: [
                    [0, 1, 7_050, 7_300], [1, 3, 7_300, 8_000], [4, 5, 8_000, 9_000]
                ]),
                Self.timedLine(10_050, 12_000, "🎵星港🌊灯火", words: [
                    [0, 4, 10_050, 11_000], [4, 4, 11_000, 12_000]
                ]),
                // 不同 Emoji 绝不误匹配。
                Self.timedLine(13_050, 15_000, "🌊夜潮", words: [
                    [0, 4, 13_050, 15_000]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 4)

        #expect(merged.lines[0].wordSpans?.count == 2)
        #expect(merged.lines[1].text == "白晝燈臺映紙船")
        #expect(merged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 4_050, endMs: 5_000),
            LyricWordSpan(utf16Location: 4, utf16Length: 3, startMs: 5_000, endMs: 6_000)
        ])
        // NFKC 展开："f" + "ire" 落入同一字素 "ﬁ" 槽后安全合并为 "ﬁre"(0..<3)，再接 "light"(3..<8)。
        #expect(merged.lines[2].text == "ﬁrelight")
        #expect(merged.lines[2].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 7_050, endMs: 8_000),
            LyricWordSpan(utf16Location: 3, utf16Length: 5, startMs: 8_000, endMs: 9_000)
        ])
        // Emoji 保留代理对词段；不同 Emoji 行保持未匹配保护。
        #expect(merged.lines[3].wordSpans?.count == 2)
        #expect(merged.lines[4].wordSpans == nil)
    }

    @Test("方案 B/C/D1/D2：多源合一、一源拆多（含跨词拒绝）与单侧括号局部安全投影")
    func compositeSplitMergeAndSingleSideParenFallbacks() throws {
        let existing = LyricDocument(
            lines: [
                // 方案 B：2 源合 1 目标
                LyricLine(startMs: 1_000, text: "清晨海风吹过，旧港口醒来"),
                // 方案 C：1 源拆 2 目标
                LyricLine(startMs: 5_000, text: "Paper lantern"),
                LyricLine(startMs: 6_600, text: "glows softly"),
                // 方案 C 反例：源词段横跨两目标边界，必须拒绝
                LyricLine(startMs: 9_000, text: "夜雾"),
                LyricLine(startMs: 10_000, text: "微凉"),
                // 方案 D1：目标多出括号附注，源仅主唱
                LyricLine(startMs: 13_000, text: "Harbor waves, (la la la)"),
                // 方案 D2：源多出括号附注，目标仅主句
                LyricLine(startMs: 17_000, text: "Distant bells")
            ]
        )
        let incoming = LyricDocument(
            sourceFormat: .yrc,
            lines: [
                Self.timedLine(1_100, 2_500, "清晨海风吹过", words: [[0, 6, 1_100, 2_500]]),
                Self.timedLine(2_600, 4_200, "旧港口醒来", words: [[0, 5, 2_600, 4_200]]),
                Self.timedLine(5_050, 8_000, "Paper lantern glows softly", words: [
                    [0, 5, 5_050, 5_800], [6, 7, 5_800, 6_500],
                    [14, 5, 6_600, 7_200], [20, 6, 7_200, 8_000]
                ]),
                // 单 span 横跨 "夜雾" 与 "微凉" 边界 → 拒绝
                Self.timedLine(9_050, 11_000, "夜雾微凉", words: [[0, 1, 9_050, 9_500], [1, 3, 9_500, 11_000]]),
                Self.timedLine(13_100, 15_000, "Harbor waves", words: [
                    [0, 6, 13_100, 14_000], [7, 5, 14_000, 15_000]
                ]),
                Self.timedLine(17_100, 20_000, "Distant bells (oh oh)", words: [
                    [0, 7, 17_100, 18_000], [8, 5, 18_000, 18_900], [14, 7, 19_000, 20_000]
                ])
            ]
        )

        let (merged, preview) = WordTimingMergeService.merge(
            existingDocument: existing, existingUserDelayMs: 0, incomingDocument: incoming
        )
        #expect(LyricSchemaValidator.issues(in: merged).isEmpty)
        #expect(preview.matchedExactCount == 5)

        // 方案 B
        #expect(merged.lines[0].startMs == 1_100)
        #expect(merged.lines[0].endMs == 4_200)
        #expect(merged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 1_100, endMs: 2_500),
            LyricWordSpan(utf16Location: 7, utf16Length: 5, startMs: 2_600, endMs: 4_200)
        ])
        // 方案 C（合法拆句）
        #expect(merged.lines[1].startMs == 5_050)
        #expect(merged.lines[1].endMs == 6_500)
        #expect(merged.lines[1].wordSpans?.count == 2)
        #expect(merged.lines[2].startMs == 6_600)
        #expect(merged.lines[2].endMs == 8_000)
        #expect(merged.lines[2].wordSpans?.count == 2)
        // 方案 C（跨词边界拒绝）
        #expect(merged.lines[3].wordSpans == nil)
        #expect(merged.lines[4].wordSpans == nil)
        // 方案 D1：仅投影 "Harbor" 与 "waves,"，绝不覆盖 "(la la la)"。
        #expect(merged.lines[5].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 13_100, endMs: 14_000),
            LyricWordSpan(utf16Location: 7, utf16Length: 6, startMs: 14_000, endMs: 15_000)
        ])
        // 方案 D2：仅投影 "Distant" 与 "bells"，行终点收敛到投影末词 18_900。
        #expect(merged.lines[6].startMs == 17_100)
        #expect(merged.lines[6].endMs == 18_900)
        #expect(merged.lines[6].wordSpans?.count == 2)
    }

    static func timedLine(
        _ startMs: Int64,
        _ endMs: Int64?,
        _ text: String,
        words: [[Int64]],
        isBackground: Bool? = nil,
        parentLineId: UUID? = nil
    ) -> LyricLine {
        LyricLine(
            startMs: startMs,
            text: text,
            endMs: endMs,
            wordSpans: words.map {
                LyricWordSpan(utf16Location: Int($0[0]), utf16Length: Int($0[1]), startMs: $0[2], endMs: $0[3])
            },
            isBackground: isBackground,
            parentLineId: parentLineId
        )
    }
}

@Suite("无损逐字合并增强：时间对齐基线与预览覆盖率")
struct WordTimingMergeTimingAndPreviewTests {

    @Test("词段起点微重叠不拒收、首词微负钳位到 0、文档级中位数大偏移一致平移")
    func overlappingWordStartsNegativeSpanClampAndGlobalMedianOffset() {
        // 1) 词段起点微重叠 + 首词换算微负钳位到 0。
        let singleExisting = LyricDocument(
            sourceOffsetMs: 0,
            lines: [LyricLine(startMs: 50, text: "港灯微亮")]
        )
        let singleIncoming = LyricDocument(
            sourceFormat: .yrc,
            sourceOffsetMs: 100,
            lines: [
                // 行起点 120 - 100 = 20 >= 0；首词 80 - 100 = -20 → 钳位到 0；次词起点 110 < 前词 120（微重叠）不拒收。
                WordTimingMergeEnhancedTests.timedLine(120, 1_200, "港灯微亮", words: [
                    [0, 2, 80, 600],
                    [2, 2, 50, 1_200]
                ])
            ]
        )
        let (clampedMerged, clampedPreview) = WordTimingMergeService.merge(
            existingDocument: singleExisting, existingUserDelayMs: 0, incomingDocument: singleIncoming
        )
        #expect(LyricSchemaValidator.issues(in: clampedMerged).isEmpty)
        #expect(clampedPreview.matchedExactCount == 1)
        #expect(clampedMerged.lines[0].startMs == 20)
        #expect(clampedMerged.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 0, endMs: 500),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 0, endMs: 1_100)
        ])

        // 2) 全曲大剪辑偏移（中位数 +4_000ms，含 1 条离群行 +10_000ms）：一致行按 +4_000ms 统一平移，离群行贴回原起点。
        let offsetExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 14_100, text: "第一句港风"),
                LyricLine(startMs: 24_000, text: "第二句纸船"),
                LyricLine(startMs: 33_900, text: "第三句灯塔"),
                LyricLine(startMs: 50_000, text: "第四句离群间奏")
            ]
        )
        let offsetIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(10_000, 12_000, "第一句港风", words: [[0, 5, 10_000, 12_000]]),
                WordTimingMergeEnhancedTests.timedLine(20_000, 22_000, "第二句纸船", words: [[0, 5, 20_000, 22_000]]),
                WordTimingMergeEnhancedTests.timedLine(30_000, 32_000, "第三句灯塔", words: [[0, 5, 30_000, 32_000]]),
                WordTimingMergeEnhancedTests.timedLine(40_000, 42_000, "第四句离群间奏", words: [[0, 7, 40_000, 42_000]])
            ]
        )
        let (shiftedMerged, shiftedPreview) = WordTimingMergeService.merge(
            existingDocument: offsetExisting, existingUserDelayMs: 0, incomingDocument: offsetIncoming
        )
        #expect(LyricSchemaValidator.issues(in: shiftedMerged).isEmpty)
        #expect(shiftedPreview.matchedExactCount == 4)
        // diffs = [4100, 4000, 3900, 10000] → sorted = [3900, 4000, 4100, 10000] → median = 4050。
        #expect(shiftedMerged.lines[0].startMs == 14_050)
        #expect(shiftedMerged.lines[1].startMs == 24_050)
        #expect(shiftedMerged.lines[2].startMs == 34_050)
        #expect(shiftedMerged.lines[3].startMs == 50_000)
    }

    @Test("2.5s 阈值边界不再倒序丢行，且已匹配行不越过相邻未匹配打轴行")
    func thresholdBoundaryMonotonicGuardAndUnmatchedNeighborOrder() {
        // 1) 2.5s 阈值边界：行 0 差 2400ms 用源时间 12400，行 1 差 2600ms 若回贴 12000 会倒序，应沿用源时间 14600；
        //    行 2 略早于 14600（差 200ms <= 2500ms）应最小正向平移至 14600 保序。
        let boundaryExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 10_000, text: "边界第一句"),
                LyricLine(startMs: 12_000, text: "边界第二句"),
                LyricLine(startMs: 14_500, text: "边界第三句")
            ]
        )
        let boundaryIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(12_400, 13_400, "边界第一句", words: [[0, 5, 12_400, 13_400]]),
                WordTimingMergeEnhancedTests.timedLine(14_600, 15_600, "边界第二句", words: [[0, 5, 14_600, 15_600]]),
                WordTimingMergeEnhancedTests.timedLine(14_400, 15_400, "边界第三句", words: [[0, 5, 14_400, 15_400]])
            ]
        )
        let (boundaryMerged, boundaryPreview) = WordTimingMergeService.merge(
            existingDocument: boundaryExisting, existingUserDelayMs: 0, incomingDocument: boundaryIncoming
        )
        #expect(LyricSchemaValidator.issues(in: boundaryMerged).isEmpty)
        #expect(boundaryPreview.matchedExactCount == 3)
        #expect(boundaryMerged.lines[0].startMs == 12_400)
        #expect(boundaryMerged.lines[1].startMs == 14_600)
        #expect(boundaryMerged.lines[2].startMs == 14_600)
        #expect(boundaryMerged.lines[2].endMs == 15_600)

        // 2) 未匹配邻行保序守卫：行 1 与行 3 合并后分别越过未匹配行 0(10_000) 与行 4(16_000)，重锚回原起点且保词段时长。
        let neighborExisting = LyricDocument(
            lines: [
                LyricLine(startMs: 10_000, text: "未匹配前导句"),
                LyricLine(startMs: 11_000, text: "居中前段句"),
                LyricLine(startMs: 13_000, text: "未匹配中段句"),
                LyricLine(startMs: 14_000, text: "居中后段句"),
                LyricLine(startMs: 16_000, text: "未匹配尾声句")
            ]
        )
        let neighborIncoming = LyricDocument(
            sourceFormat: .ttml,
            lines: [
                WordTimingMergeEnhancedTests.timedLine(9_400, 10_900, "居中前段句", words: [
                    [0, 2, 9_400, 10_100], [2, 3, 10_100, 10_900]
                ]),
                WordTimingMergeEnhancedTests.timedLine(16_300, 17_800, "居中后段句", words: [
                    [0, 2, 16_300, 17_000], [2, 3, 17_000, 17_800]
                ])
            ]
        )
        let (neighborMerged, neighborPreview) = WordTimingMergeService.merge(
            existingDocument: neighborExisting, existingUserDelayMs: 0, incomingDocument: neighborIncoming
        )
        #expect(LyricSchemaValidator.issues(in: neighborMerged).isEmpty)
        #expect(neighborPreview.matchedExactCount == 2)
        #expect(neighborMerged.lines[1].startMs == 11_000)
        #expect(neighborMerged.lines[1].endMs == 12_500)
        #expect(neighborMerged.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 11_000, endMs: 11_700),
            LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 11_700, endMs: 12_500)
        ])
        #expect(neighborMerged.lines[3].startMs == 14_000)
        #expect(neighborMerged.lines[3].endMs == 15_500)
    }

    @Test("ImportWorkflowService 切换 .mergeWordTimings 与 .replaceBinding 时如实反映覆盖率与生词本计数")
    func importPreviewCoverageSwitchesAccuratelyBetweenMergeAndReplace() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        try await Self.seedExistingWithVocab(in: store)

        let incomingTTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xml:lang="ja">
          <body><div>
            <p begin="0:05.000" end="0:08.000">
              <span begin="0:05.000" end="0:06.500">白い</span><span begin="0:06.500" end="0:08.000">灯台</span>
            </p>
            <p begin="0:10.000" end="0:12.000">
              <span begin="0:10.000" end="0:12.000">新源附加句</span>
            </p>
          </div></body>
        </tt>
        """

        let service = ImportWorkflowService(store: store)
        try await service.openImportSession(target: Fixture.targetA())
        let mergeModePreview = try await service.ingest(
            fileData: Data(incomingTTML.utf8), filename: "harbor.ttml"
        )
        let mergeInfo = try #require(mergeModePreview.wordTimingMerge)
        #expect(mergeModePreview.commitMode == .mergeWordTimings)
        #expect(mergeModePreview.expectsWordTimings == true)
        #expect(mergeInfo.matchedExactCount == 1)
        #expect(mergeInfo.mergedWordTimedLineCount == 2)
        #expect(mergeInfo.mergedMissingWordTimingLineCount == 1)
        #expect(mergeInfo.existingVocabularyCount == 1)
        #expect(mergeInfo.existingHasUserStudyData == true)
        #expect(mergeModePreview.totalLineCount == 3)
        #expect(mergeModePreview.nonBlankLineCount == 3)
        #expect(mergeModePreview.wordTimedLineCount == 2)
        #expect(mergeModePreview.missingWordTimingLineCount == 1)
        #expect(mergeModePreview.previewLines.map(\.text) == ["青い紙船", "白い灯台", "本地独有尾声"])

        let replacePreview = try #require(await service.setCommitMode(.replaceBinding))
        #expect(replacePreview.commitMode == .replaceBinding)
        #expect(replacePreview.totalLineCount == 2)
        #expect(replacePreview.nonBlankLineCount == 2)
        #expect(replacePreview.wordTimedLineCount == 2)
        #expect(replacePreview.missingWordTimingLineCount == 0)
        #expect(replacePreview.previewLines.map(\.text) == ["白い灯台", "新源附加句"])

        let backToMerge = try #require(await service.setCommitMode(.mergeWordTimings))
        #expect(backToMerge.commitMode == .mergeWordTimings)
        #expect(backToMerge.totalLineCount == 3)
        #expect(backToMerge.wordTimedLineCount == 2)
        #expect(backToMerge.missingWordTimingLineCount == 1)
        #expect(backToMerge.previewLines.map(\.text) == ["青い紙船", "白い灯台", "本地独有尾声"])
    }

    private static func seedExistingWithVocab(in store: GRDBLyricsStore) async throws {
        let line1Id = UUID()
        let existingDoc = LyricDocument(
            revision: 1,
            sourceFormat: .lrc,
            lines: [
                LyricLine(
                    id: line1Id, startMs: 1_000, text: "青い紙船", endMs: 3_000,
                    wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 1_000, endMs: 3_000)]
                ),
                LyricLine(startMs: 5_000, text: "白い灯台"),
                LyricLine(startMs: 9_000, text: "本地独有尾声")
            ]
        )
        try await store.save(
            document: existingDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: existingDoc.id, userDelayMs: 0)
        )
        let entry = VocabularyEntry(
            surface: "紙船", lemma: "紙船", reading: "kamibune", language: "ja", generalMeaning: "纸船"
        )
        let occurrence = VocabularyOccurrence(
            entryId: entry.id, lyricDocumentId: existingDoc.id, lineId: line1Id,
            utf16Location: 2, utf16Length: 2, surfaceInLine: "紙船",
            contextualMeaning: "蓝色纸船", lineTextSnapshot: "青い紙船"
        )
        _ = try await store.saveVocabulary(entry: entry, occurrence: occurrence)
    }
}
