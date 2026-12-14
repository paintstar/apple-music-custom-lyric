import Foundation
import Testing
import ShinAppleKit
@testable import ShinAppServices

// 第一层本地非歌词行识别器与第三层翻译同文去重器单测。
// 全部使用原创虚构文本，不依赖网络或外部文件。

@Suite("本地非歌词行识别与同文去重")
struct LyricMetadataLineClassifierTests {

    private static func makeDocument(
        lines texts: [String],
        metadata: [String: [String]] = [:]
    ) -> LyricDocument {
        let lines = texts.enumerated().map { index, text in
            LyricLine(startMs: Int64(index * 1_000), text: text)
        }
        return LyricDocument(sourceLanguage: "zh", sourceFormat: .lrc, metadata: metadata, lines: lines)
    }

    @Test("展示文案与全部枚举值覆盖")
    func skipReasonDisplayLabels() {
        #expect(LyricSkipReason.creditMetadata.displayLabel == "制作信息 · 已跳过")
        #expect(LyricSkipReason.sectionOrNonVocalMarker.displayLabel == "结构标记 · 已跳过")
        #expect(LyricSkipReason.aiSkipped.displayLabel == "无需处理 · 已跳过")
        #expect(LyricSkipReason.identicalToOriginal.displayLabel == "与原文相同 · 已跳过")
    }

    @Test("多语种强制作岗位词、复合键与中英混排键识别")
    func strongCreditRolesAndCompoundKeys() {
        let texts = [
            "作词 : 林虚构",
            "作詞：星野虚构",
            "作曲 : 晨雾",
            "作词/作曲 : 林虚构",
            "编曲/制作人 : 陆虚构",
            "混音师 Mixing Engineer：Alpha Studio",
            "母带制作 Mastering Engineer: Beta Lab",
            "出品 Produced by : Gamma Music",
            "人声录音棚 Vocal Recording Studio : Delta Room",
            "Lyrics by : Sample Writer",
            "작사 : 김가상",
            "작곡 : 이가상",
            "편곡 : 박가상",
            "프로듀서 : 최가상",
            "믹싱 : 정가상",
            "마스터링 : 한가상",
            "这是第一句正常的原创歌词"
        ]
        let doc = Self.makeDocument(lines: texts)
        let classified = LyricMetadataLineClassifier.classifyLines(in: doc)

        for index in 0..<(texts.count - 1) {
            #expect(classified[doc.lines[index].id] == .creditMetadata, "应识别制作信息：\(texts[index])")
        }
        #expect(classified[doc.lines.last!.id] == nil)
    }

    @Test("首尾演职员区块、上下文岗位词与斜杠续行传播")
    func headerAndFooterCreditsWithContinuation() {
        var texts: [String] = [
            "作词 : 林虚构",
            "词/曲 : 晨雾",
            "和声、说唱 : 甲 / 乙",
            "吉他 : 张虚构",
            "노래 : 박가상",
            "录音棚 : Alpha Studio",
            "/Beta Studio",
            "／Gamma Orchestra"
        ]
        // 填充足够多正文行，把中段正文推到首 15 行与尾 12 行之外。
        let bodyStart = texts.count
        for index in 1...25 {
            texts.append("虚构星河正文第 \(index) 句")
        }
        // 正文中间夹一条孤立斜杠行，前一行不是制作信息，绝不误判。
        let straySlashIndex = texts.count
        texts.append("/星光落在湖面")
        for index in 26...35 {
            texts.append("虚构星河正文第 \(index) 句")
        }
        // 尾部 15 行演职员表（含超出 12 行的紧邻上下文岗位词与续行）。
        let footerStart = texts.count
        let footerCredits = [
            "吉他 : 尾段吉他手",
            "贝斯 : 尾段贝斯手",
            "钢琴 : 尾段钢琴手",
            "鼓 : 尾段鼓手",
            "弦乐 : 星光弦乐团",
            "/远岸室内乐团",
            "小提琴 : 虚构甲",
            "大提琴 : 虚构乙",
            "和声 : 虚构丙",
            "人声 : 虚构丁",
            "监制 : 虚构戊",
            "企划 : 虚构己",
            "文案 : 虚构庚",
            "Piano: Sample Pianist",
            "母带工程 : 虚构辛"
        ]
        texts.append(contentsOf: footerCredits)

        let doc = Self.makeDocument(lines: texts)
        let classified = LyricMetadataLineClassifier.classifyLines(in: doc)

        for index in 0..<bodyStart {
            #expect(classified[doc.lines[index].id] == .creditMetadata, "头部演职员行 \(index) 应跳过")
        }
        for index in bodyStart..<footerStart {
            #expect(classified[doc.lines[index].id] == nil, "正文行 \(index) 不应误判：\(texts[index])")
        }
        #expect(classified[doc.lines[straySlashIndex].id] == nil)
        for index in footerStart..<texts.count {
            #expect(classified[doc.lines[index].id] == .creditMetadata, "尾部演职员行 \(index) 应跳过：\(texts[index])")
        }
    }

    @Test("首行标题署名识别（含繁简、顺序翻转与歌名自带连字符）")
    func firstLineTitleAndArtistHeader() {
        let titleOnly = Self.makeDocument(
            lines: ["星燈之夜", "星灯之夜"],
            metadata: ["ti": ["星灯之夜"]]
        )
        let titleOnlyMap = LyricMetadataLineClassifier.classifyLines(in: titleOnly)
        #expect(titleOnlyMap[titleOnly.lines[0].id] == .creditMetadata)
        #expect(titleOnlyMap[titleOnly.lines[1].id] == nil)

        let titleDashArtist = Self.makeDocument(
            lines: ["Pre-Dawn - Star-Light", "Walking in the quiet dawn"],
            metadata: ["ti": ["Pre-Dawn"], "ar": ["Star-Light"]]
        )
        let dashMap = LyricMetadataLineClassifier.classifyLines(in: titleDashArtist)
        #expect(dashMap[titleDashArtist.lines[0].id] == .creditMetadata)
        #expect(dashMap[titleDashArtist.lines[1].id] == nil)

        let artistEmDashTitle = Self.makeDocument(
            lines: ["虚构歌手 — 虚构曲名", "微风拂过清晨的港湾"],
            metadata: ["ti": ["虚构曲名"], "ar": ["虚构歌手"]]
        )
        let emDashMap = LyricMetadataLineClassifier.classifyLines(in: artistEmDashTitle)
        #expect(emDashMap[artistEmDashTitle.lines[0].id] == .creditMetadata)
        #expect(emDashMap[artistEmDashTitle.lines[1].id] == nil)
    }

    @Test("结构标记、纯音乐占位与纯符号行识别")
    func sectionMarkersAndNonVocalLines() {
        let markerTexts = [
            "[Intro]", "[Verse]", "[Verse 1]", "[Verse 2]", "[Pre-Chorus]",
            "[Chorus]", "[Post-Chorus]", "[Bridge]", "[Outro]", "[Interlude]",
            "[Instrumental]", "[Hook]", "[Solo]", "[Break]", "[Refrain]", "[Coda]",
            "[间奏]", "[前奏]", "[尾奏]", "[副歌]", "[主歌]",
            "【间奏】", "（间奏）", "【間奏】", "(Verse 1)",
            "纯音乐，请欣赏", "纯音乐, 请欣赏", "純音樂，請欣賞", "纯音乐",
            "Pure Music", "Instrumental", "End", "Music",
            "---", "♪ ♫", "...", "——"
        ]
        let doc = Self.makeDocument(lines: markerTexts + ["海浪在月光下轻轻退去"])
        let classified = LyricMetadataLineClassifier.classifyLines(in: doc)

        for index in 0..<markerTexts.count {
            #expect(
                classified[doc.lines[index].id] == .sectionOrNonVocalMarker,
                "应识别结构/非人声标记：\(markerTexts[index])"
            )
        }
        #expect(classified[doc.lines.last!.id] == nil)
    }

    @Test("防误杀回归：伴唱圆括号、对话冒号、拟声词与正文泛化词绝不误杀")
    func falsePositiveGuards() {
        var texts: [String] = []
        for index in 1...16 {
            texts.append("开篇正常原创歌词第 \(index) 句")
        }
        let guardedLines = [
            "(Look out for yourself)",
            "(远方传来的回声)",
            "[I will find you tonight]",
            "她说：明天见",
            "她说，歌手：总在夜里唱",
            "我写了这首歌，演唱：只为你",
            "我写了这首歌/演唱：只为你",
            "她说 演唱：只为你",
            "He whispered: stay with me",
            "She told the producer: wait for dawn",
            "La la la",
            "Ah——",
            "End of the quiet night",
            "Music fades into the harbor",
            "吉他：在晚风里轻轻响起",
            "歌：唱给远方未归的人",
            "Piano: echoes down the hallway"
        ]
        let guardStart = texts.count
        texts.append(contentsOf: guardedLines)
        for index in 1...14 {
            texts.append("尾声正常原创歌词第 \(index) 句")
        }

        let doc = Self.makeDocument(lines: texts)
        let classified = LyricMetadataLineClassifier.classifyLines(in: doc)

        for offset in 0..<guardedLines.count {
            let line = doc.lines[guardStart + offset]
            #expect(classified[line.id] == nil, "正文歌词绝不应误杀：\(line.text)")
        }
    }

    @Test("短歌防误杀与值句末标点防线；真实首尾演职员块仍全命中")
    func shortSongFalsePositiveGuardsAndRealCreditsBlocks() {
        // 18 行无演职员头短歌：第 4 行、第 6 行、倒数第 3 行及首行带抒情标点的上下文词均不误杀。
        var shortSongTexts = (1...18).map { "短歌正常星河歌词第 \($0) 句" }
        shortSongTexts[0] = "歌：你听见远方的回声了吗？"
        shortSongTexts[1] = "吉他：在夏夜里多么动听！"
        shortSongTexts[3] = "吉他：在晚风里轻轻响起"
        shortSongTexts[5] = "Piano: echoes down the hallway"
        shortSongTexts[15] = "歌：唱给远方未归的人"
        let shortSong = Self.makeDocument(lines: shortSongTexts)
        let shortClassified = LyricMetadataLineClassifier.classifyLines(in: shortSong)
        #expect(shortClassified.isEmpty)

        // 真实首段（前 8 行连续演职员）+ 正文 + 真实尾段（连续演职员与 "/" 续行）100% 准确命中。
        let headerBlock = [
            "作词 : 林虚构",
            "作曲 : 晨雾",
            "编曲 : 陆虚构",
            "吉他 : 张虚构",
            "钢琴 : 李虚构",
            "助理 : 王虚构",
            "木吉他/贝斯 : 赵虚构",
            "音频编辑 Mixing Engineer : Alpha"
        ]
        let bodyBlock = [
            "月光穿过清晨的窗台",
            "微风带来远方海港的歌声",
            "她说，歌手：总在夜里唱",
            "我写了这首歌，演唱：只为你"
        ]
        let footerBlock = [
            "弦乐 : 星光弦乐团",
            "混音 : Alpha Studio",
            "母带 : Beta Lab",
            "出品 : Gamma Music",
            "/某人@Studios"
        ]
        let fullDoc = Self.makeDocument(lines: headerBlock + bodyBlock + footerBlock)
        let fullClassified = LyricMetadataLineClassifier.classifyLines(in: fullDoc)
        for index in 0..<headerBlock.count {
            #expect(fullClassified[fullDoc.lines[index].id] == .creditMetadata)
        }
        let bodyStart = headerBlock.count
        let footerStart = bodyStart + bodyBlock.count
        for index in bodyStart..<footerStart {
            #expect(fullClassified[fullDoc.lines[index].id] == nil)
        }
        for index in footerStart..<fullDoc.lines.count {
            #expect(fullClassified[fullDoc.lines[index].id] == .creditMetadata)
        }
    }

    @Test("翻译同文去重：全半角、繁简、大小写与标点符号空白归一化")
    func translationIdenticalComparison() {
        #expect(LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "作詞 : Sample Writer",
            translation: "作词：Sample Writer"
        ))
        #expect(LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "La la la",
            translation: "LA, la la!"
        ))
        #expect(LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "La la la ~",
            translation: "La la la"
        ))
        #expect(LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "La la la ♪♫",
            translation: "La la la"
        ))
        #expect(LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "  Hello   World  ",
            translation: "hello world."
        ))
        #expect(!LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "Blue sky above the harbor",
            translation: "港口上方的蔚蓝天空"
        ))
        #expect(!LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "作词 : Sample Writer",
            translation: "Lyrics by: Sample Writer"
        ))
        #expect(!LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "...",
            translation: "..."
        ))
        #expect(!LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "♪ ♫",
            translation: "♪ ♫"
        ))
        #expect(!LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(
            original: "",
            translation: ""
        ))
    }
}
