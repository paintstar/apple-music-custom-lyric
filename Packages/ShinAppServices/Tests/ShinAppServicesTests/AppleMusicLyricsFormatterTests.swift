import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppServices

// MARK: - 格式器单元测试（原创虚构歌词，零外部 I/O）

@Suite("Apple Music 歌词纯文本格式器")
struct AppleMusicLyricsFormatterTests {
    private static func sampleMultilingualDocument() -> LyricDocument {
        LyricDocument(
            sourceLanguage: "ja",
            sourceFormat: .lrc,
            originalText: "[00:00.50]不应出现的原始缓存旧文本\n",
            lines: [
                LyricLine(startMs: nil, text: "   "),
                LyricLine(startMs: 500, text: "作词：测试甲"),
                LyricLine(startMs: 1_000, text: "作曲：测试乙"),
                LyricLine(
                    startMs: 2_000,
                    text: "青い窓の約束",
                    translations: [
                        "zh-Hans": Translation(text: "蓝窗边的约定", source: .manual, needsReview: true),
                        "en": Translation(text: "Promise by the blue window", source: .imported)
                    ],
                    pronunciation: LinePronunciation(
                        style: .romaji, text: "aoi mado no yakusoku", source: .ai(model: "test-model"), needsReview: true
                    )
                ),
                LyricLine(
                    startMs: 5_000,
                    text: "風が通り抜ける",
                    translations: ["zh-Hans": Translation(text: "微风穿廊而过", source: .manual)],
                    pronunciation: LinePronunciation(style: .romaji, text: "kaze ga toorinukeru", source: .manual())
                ),
                LyricLine(startMs: 7_500, text: "（间奏微风）"),
                LyricLine(
                    startMs: 10_000,
                    text: "朝の光が揺れる",
                    translations: ["zh-Hans": Translation(text: "晨光轻轻摇曳", source: .imported)]
                ),
                LyricLine(startMs: nil, text: ""),
                LyricLine(startMs: nil, text: "\t\n")
            ]
        )
    }

    @Test("仅原文模式：单行紧凑衔接，不输出译文、注音与首尾空行")
    func originalOnlyMode() {
        let result = AppleMusicLyricsFormatter.format(
            document: Self.sampleMultilingualDocument(),
            format: .originalOnly
        )
        let expected = [
            "作词：测试甲", "作曲：测试乙", "青い窓の約束", "風が通り抜ける", "（间奏微风）", "朝の光が揺れる"
        ].joined(separator: "\n")

        #expect(result.text == expected)
        #expect(result.renderedLineCount == 6)
        #expect(result.includedPronunciationCount == 0)
        #expect(result.includedTranslationCount == 0)
        #expect(!result.text.contains("原始缓存旧文本"))
        #expect(!result.text.contains("待复核"))
    }

    @Test("原文 + 译文模式：开头连续无译文制作行紧凑，有译文条目自动空行成组")
    func originalAndTranslationMode() {
        let result = AppleMusicLyricsFormatter.format(
            document: Self.sampleMultilingualDocument(),
            format: .originalAndTranslation
        )
        let expected = """
        作词：测试甲
        作曲：测试乙

        青い窓の約束
        蓝窗边的约定

        風が通り抜ける
        微风穿廊而过

        （间奏微风）

        朝の光が揺れる
        晨光轻轻摇曳
        """

        #expect(result.text == expected)
        #expect(result.renderedLineCount == 6)
        #expect(result.includedPronunciationCount == 0)
        #expect(result.includedTranslationCount == 3)
        #expect(!result.text.contains("待复核"))
        #expect(!result.text.contains("aoi mado"))
    }

    @Test("原文 + 注音 + 译文模式：三行成组，缺失注音或译文时自然降级")
    func originalPronunciationAndTranslationMode() {
        let result = AppleMusicLyricsFormatter.format(
            document: Self.sampleMultilingualDocument(),
            format: .originalPronunciationAndTranslation
        )
        let expected = """
        作词：测试甲
        作曲：测试乙

        青い窓の約束
        aoi mado no yakusoku
        蓝窗边的约定

        風が通り抜ける
        kaze ga toorinukeru
        微风穿廊而过

        （间奏微风）

        朝の光が揺れる
        晨光轻轻摇曳
        """

        #expect(result.text == expected)
        #expect(result.renderedLineCount == 6)
        #expect(result.includedPronunciationCount == 2)
        #expect(result.includedTranslationCount == 3)
        #expect(!result.text.contains("待复核"))
    }

    @Test("自定义译文语言、剥离残留 LRC 时间轴、折叠多余空行且保留非时间戳括号")
    func stripsTimestampsFoldsBlankLinesAndSupportsCustomLanguage() {
        let doc = LyricDocument(
            originalText: "[00:01.00]旧文本绝对不该被读取",
            lines: [
                LyricLine(startMs: 0, text: "[00:00.00]"),
                LyricLine(
                    startMs: 1_000,
                    text: "[00:01.00][00:02.50]窗边的<00:01.40>纸船 [副歌]",
                    translations: ["en": Translation(text: "[00:01.00]Paper boat by the window", needsReview: true)]
                ),
                LyricLine(startMs: 2_000, text: "   "),
                LyricLine(startMs: 3_000, text: "[00:03.00]  "),
                LyricLine(startMs: 4_000, text: "[01:04:20]风穿过长街"),
                LyricLine(startMs: 5_000, text: "灯光落在檐角")
            ]
        )

        let english = AppleMusicLyricsFormatter.format(
            document: doc, format: .originalAndTranslation, translationLanguage: "en"
        )
        #expect(english.text == "窗边的纸船 [副歌]\nPaper boat by the window\n\n风穿过长街\n灯光落在檐角")
        #expect(english.renderedLineCount == 3)
        #expect(english.includedTranslationCount == 1)

        let plain = AppleMusicLyricsFormatter.format(document: doc, format: .originalOnly)
        #expect(plain.text == "窗边的纸船 [副歌]\n\n风穿过长街\n灯光落在檐角")
        #expect(!plain.text.contains("[00:"))
        #expect(!plain.text.contains("<00:"))
        #expect(!plain.text.contains("[01:04:20]"))
        #expect(!plain.text.contains("待复核"))
    }

    @Test("剥离 NUL 与非法控制字符，保留制表符与正常换行")
    func stripsNulAndDisallowedControlCharacters() {
        let dirtyOriginal = "晴\u{0000}空\u{0001}微\u{0008}风\u{000B}拂\u{000C}过\u{000E}\u{001F}\u{007F}\t窗台"
        let dirtyTranslation = "Clear\0 sky\u{0007} breeze\u{001B}\tby the sill\u{007F}"
        let doc = LyricDocument(lines: [
            LyricLine(
                startMs: 1_000,
                text: dirtyOriginal,
                translations: ["zh-Hans": Translation(text: dirtyTranslation, source: .manual)]
            ),
            LyricLine(startMs: 2_000, text: "\u{0000}\u{000B}\u{007F}")
        ])

        let result = AppleMusicLyricsFormatter.format(document: doc, format: .originalAndTranslation)
        #expect(result.text == "晴空微风拂过\t窗台\nClear sky breeze\tby the sill")
        #expect(result.renderedLineCount == 1)
        #expect(result.includedTranslationCount == 1)
        #expect(!result.text.unicodeScalars.contains { $0.value == 0x00 || $0.value == 0x7F })
    }

    @Test("精准时间标签识别：保留正文 [12:30] 与 [2024:05]，剥离行首 [01:23] 与行内含小数/尖括号标签")
    func distinguishesInLineTimesFromLRCTimestamps() {
        let doc = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "  [01:23][01:24.50]约定在 [12:30] 见面"),
            LyricLine(startMs: 2_000, text: "[2024:05] 纪念日记录 [2024:05.00] 与 <2024:05>"),
            LyricLine(startMs: 3_000, text: "微风[01:23.45]吹过[01:23:45]长街<01:25>和<01:25.60>屋檐"),
            LyricLine(startMs: 4_000, text: "  [120:59]三位数分钟行首仍剥离")
        ])

        let result = AppleMusicLyricsFormatter.format(document: doc, format: .originalOnly)
        let expected = [
            "约定在 [12:30] 见面",
            "[2024:05] 纪念日记录 [2024:05.00] 与 <2024:05>",
            "微风吹过长街和屋檐",
            "三位数分钟行首仍剥离"
        ].joined(separator: "\n")
        #expect(result.text == expected)
        #expect(result.renderedLineCount == 4)
    }

    @Test("单行内显式换行折叠内部空白子行，保持多行条目成组视觉")
    func foldsBlankSublinesInsideSingleLyricLine() {
        let doc = LyricDocument(lines: [
            LyricLine(
                startMs: 1_000,
                text: "[00:01]第一子行\r\n\r\n  [00:02]  \n\t\n第二子行",
                translations: ["zh-Hans": Translation(text: "译文一\n\n  \n译文二", source: .manual)]
            ),
            LyricLine(startMs: 4_000, text: "下一条正文")
        ])

        let result = AppleMusicLyricsFormatter.format(document: doc, format: .originalAndTranslation)
        let expected = """
        第一子行
        第二子行
        译文一
        译文二

        下一条正文
        """
        #expect(result.text == expected)
        #expect(result.renderedLineCount == 2)
        #expect(result.includedTranslationCount == 1)
    }

    @Test("译文语言智能回退：无简体译文时按字典序稳定回退，显式传入已有语言优先")
    func translationLanguageSmartFallback() {
        let traditionalOnlyDoc = LyricDocument(lines: [
            LyricLine(
                startMs: 1_000,
                text: "青い窓の約束",
                translations: ["zh-Hant": Translation(text: "藍窗邊的約定", source: .imported)]
            )
        ])
        let traditionalFallback = AppleMusicLyricsFormatter.format(
            document: traditionalOnlyDoc,
            format: .originalAndTranslation
        )
        #expect(traditionalFallback.text == "青い窓の約束\n藍窗邊的約定")
        #expect(traditionalFallback.includedTranslationCount == 1)

        let multiNonSimplifiedDoc = LyricDocument(lines: [
            LyricLine(
                startMs: 1_000,
                text: "風が通り抜ける",
                translations: [
                    "zh-Hans": Translation(text: "   ", source: .manual),
                    "zh-Hant": Translation(text: "微風穿廊而過", source: .imported),
                    "en": Translation(text: "Breeze passes through the hall", source: .imported)
                ]
            )
        ])
        let defaultFallback = AppleMusicLyricsFormatter.format(
            document: multiNonSimplifiedDoc,
            format: .originalAndTranslation
        )
        #expect(defaultFallback.text == "風が通り抜ける\nBreeze passes through the hall")
        #expect(defaultFallback.includedTranslationCount == 1)

        let explicitTraditional = AppleMusicLyricsFormatter.format(
            document: multiNonSimplifiedDoc,
            format: .originalAndTranslation,
            translationLanguage: "zh-Hant"
        )
        #expect(explicitTraditional.text == "風が通り抜ける\n微風穿廊而過")
        #expect(explicitTraditional.includedTranslationCount == 1)
    }

    @Test("空文档与全空行文档返回空文本和全 0 计数")
    func emptyAndBlankOnlyDocuments() {
        let emptyResult = AppleMusicLyricsFormatter.format(
            document: LyricDocument(lines: []), format: .originalPronunciationAndTranslation
        )
        #expect(emptyResult == AppleMusicLyricsFormatResult(
            text: "", renderedLineCount: 0, includedPronunciationCount: 0, includedTranslationCount: 0
        ))

        let blankOnly = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "   ", translations: ["zh-Hans": Translation(text: "忽略孤立译文")]),
            LyricLine(startMs: 2_000, text: "[00:02.00] \n")
        ])
        let blankResult = AppleMusicLyricsFormatter.format(
            document: blankOnly, format: .originalPronunciationAndTranslation
        )
        #expect(blankResult.text.isEmpty)
        #expect(blankResult.renderedLineCount == 0)
        #expect(blankResult.includedPronunciationCount == 0)
        #expect(blankResult.includedTranslationCount == 0)
    }

    @Test("Unicode 换行符（NEL / LS / PS）规范化为 \\n，且仅含这些字符的文档返回空串")
    func normalizesUnicodeNewlinesAndRejectsBlankUnicodeNewlineOnlyDoc() {
        let unicodeBlankOnly = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "\u{0085}\u{2028}\u{2029}"),
            LyricLine(startMs: 2_000, text: " \u{2028}\t\u{0085} \u{2029}")
        ])
        let blankResult = AppleMusicLyricsFormatter.format(
            document: unicodeBlankOnly, format: .originalPronunciationAndTranslation
        )
        #expect(blankResult.text.isEmpty)
        #expect(blankResult.renderedLineCount == 0)

        let mixedDoc = LyricDocument(lines: [
            LyricLine(
                startMs: 1_000,
                text: "晴空一缕\u{0085}  [00:02.00] \u{2028}微风拂面\u{2029}落叶归舟"
            )
        ])
        let mixedResult = AppleMusicLyricsFormatter.format(document: mixedDoc, format: .originalOnly)
        #expect(mixedResult.text == "晴空一缕\n微风拂面\n落叶归舟")
        #expect(mixedResult.renderedLineCount == 1)
    }
}
