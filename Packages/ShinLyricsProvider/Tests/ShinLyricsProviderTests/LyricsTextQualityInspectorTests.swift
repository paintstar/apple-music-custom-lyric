import Foundation
import Testing
@testable import ShinLyricsProvider

// 歌词文本清洗、预览提取与疑似日语罗马音歌词检测单测（纯函数，全部使用原创虚构文本）。

@Suite("LyricsTextQualityInspector")
struct LyricsTextQualityInspectorTests {

    // MARK: - 清洗与预览

    @Test("清洗歌词：统一换行与 BOM、跳过元数据行、剥离行首与逐字时间标签并过滤纯符号间奏行")
    func extractCleanedLinesNormalizesAndFiltersNoise() {
        let raw = [
            "\u{FEFF}[ti:虚构夜航曲]",
            "  [ar:虚构歌手甲]  ",
            "[al:测试专辑]",
            "[by:测试者]",
            "[offset:+200]",
            "[length:03:20]",
            "[re:TestEditor]",
            "[ve:1.0]",
            "",
            "   ",
            "[00:00.50] ♪ ",
            "[00:01.00]---",
            "[00:02.00]...",
            "[00:05.00]第一句虚构歌词",
            "[00:10.50][01:10.50]  双标签副歌行  ",
            "[00:15.00]<00:15.00>Yoru <00:15.60>no <00:16.20>sora",
            "[0:20:500]单分钟双冒号毫秒行",
            "[00:25.00]   ♪ ~~~ ♪   ",
            "[00:30.00]2026"
        ].joined(separator: "\r\n")

        let lines = LyricsTextQualityInspector.extractCleanedLines(from: raw)
        #expect(lines == [
            "第一句虚构歌词",
            "双标签副歌行",
            "Yoru no sora",
            "单分钟双冒号毫秒行",
            "2026"
        ])

        let crOnly = "[ti:仅CR]\r[00:01.00]首行\r[00:02.00]次行"
        #expect(LyricsTextQualityInspector.extractCleanedLines(from: crOnly) == ["首行", "次行"])
    }

    @Test("摘要预览与悬停预览：支持 1 行、多行拼接、超长截断与空输入")
    func previewAndTooltipFormatting() {
        #expect(LyricsTextQualityInspector.previewText(from: nil) == nil)
        #expect(LyricsTextQualityInspector.tooltipPreviewText(from: nil) == nil)
        #expect(LyricsTextQualityInspector.previewText(from: "[ti:无正文]\n[00:01.00]♪\n---") == nil)
        #expect(LyricsTextQualityInspector.previewText(from: "[00:01.00]单行测试", maxLines: 0) == nil)

        #expect(LyricsTextQualityInspector.previewText(from: "[00:01.00]只有一行正文") == "只有一行正文")

        let multiLine = """
        [ti:虚构夜曲]
        [00:01.00]第一行虚构正文
        [00:04.00]第二行虚构正文
        [00:08.00]第三行虚构正文
        [00:12.00]第四行虚构正文
        [00:16.00]第五行虚构正文
        """
        #expect(LyricsTextQualityInspector.previewText(from: multiLine) == "第一行虚构正文 / 第二行虚构正文")
        #expect(
            LyricsTextQualityInspector.tooltipPreviewText(from: multiLine)
                == "第一行虚构正文\n第二行虚构正文\n第三行虚构正文\n第四行虚构正文"
        )

        let truncatedPreview = LyricsTextQualityInspector.previewText(
            from: multiLine,
            maxLines: 2,
            maxCharacters: 10
        )
        #expect(truncatedPreview != nil)
        #expect(truncatedPreview?.hasSuffix("…") == true)
        #expect((truncatedPreview?.count ?? 0) <= 10)

        let truncatedTooltip = LyricsTextQualityInspector.tooltipPreviewText(
            from: multiLine,
            maxLines: 4,
            maxCharacters: 15
        )
        #expect(truncatedTooltip != nil)
        #expect(truncatedTooltip?.hasSuffix("…") == true)
        #expect((truncatedTooltip?.count ?? 0) <= 15)
    }

    // MARK: - 包内罗马音工具扩展校验

    @Test("唇音拨音开关：allowLabialNasalM 仅在显式开启时放行 mb/mp/mm，不改变既有公开转换行为")
    func labialNasalMOptInDoesNotAlterPublicTransliterator() {
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("gambaru"))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("sempai"))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("shimpai"))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("amma"))

        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("gambaru", allowLabialNasalM: true))
        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("sempai", allowLabialNasalM: true))
        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("shimpai", allowLabialNasalM: true))
        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("amma", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("bomb", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("lamp", allowLabialNasalM: true))

        #expect(JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji("gambaru") == nil)
        #expect(JapaneseRomajiTransliterator.isCommonEnglishWord("home"))
        #expect(!JapaneseRomajiTransliterator.isCommonEnglishWord("kokoro"))
        #expect(JapaneseRomajiTransliterator.isCJKOrKanaOrHangulScalar(UnicodeScalar("あ")))
        #expect(JapaneseRomajiTransliterator.isCJKOrKanaOrHangulScalar(UnicodeScalar("漢")))
        #expect(!JapaneseRomajiTransliterator.isCJKOrKanaOrHangulScalar(UnicodeScalar("a")))
    }

    // MARK: - 疑似日语罗马音歌词识别

    @Test("疑似日语罗马音识别：纯罗马音、混少量英文、Hepburn 长音与唇音拨音均命中")
    func detectsSuspectedJapaneseRomajiLyrics() {
        let pureRomaji = """
        [ti:Fictional Night Harbor]
        [00:01.00]Kimi no koto zutto omotte iru
        [00:05.00]Yoru no sora ni kaze ga fuku
        [00:09.00]Namida wa mou misenai yo
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(pureRomaji))

        let mixedWithEnglishAndMacrons = """
        [00:01.00]Baby kimi to gambaru ashita e
        [00:05.00]Shimpai shinai de hontō no yūki
        [00:09.00]Sempai no kotoba wa zutto koko ni aru
        [00:13.00]Arigatō no omoi wo shin'ai no hito e
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(mixedWithEnglishAndMacrons))

        let nfdAndCircumflex = """
        [00:01.00]Kono yoru ni honto\u{0304} no yume wo mita
        [00:05.00]Mô sukoshi dake futari de arukou
        [00:09.00]Kokoro no naka kara arigatô
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(nfdAndCircumflex))
    }

    // MARK: - 误报防护

    @Test("误报防护：真日文、英文、高频短词英文、欧陆语言、韩语罗马音与过短文本均返回 false")
    func rejectsNonRomajiAndShortTexts() {
        let genuineJapanese = """
        [00:01.00]夜の港に風が吹く
        [00:05.00]静かな波に星が揺れる
        [00:09.00]遠くの灯りを見つめていた
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(genuineJapanese))

        let japaneseWithEnglishChorus = """
        [00:01.00]夜空を越えて走れ
        [00:05.00]We chase the silver horizon tonight
        [00:09.00]Dancing under quiet harbor lights
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(japaneseWithEnglishChorus))

        let ordinaryEnglish = """
        [00:01.00]Walking down the silent avenue tonight
        [00:05.00]Paper lanterns drifting across the river
        [00:09.00]Holding onto every distant melody
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(ordinaryEnglish))

        let cvShortEnglishWords = """
        [00:01.00]No one came home in time to save me
        [00:05.00]More rain more pain no hero here so bare
        [00:09.00]We made a fine line one more time to go
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(cvShortEnglishWords))

        let frenchLyrics = """
        [00:01.00]Dans la nuit étoilée je marche près du port
        [00:05.00]Les vagues légères effacent nos pas
        [00:09.00]Un doux souvenir reste gravé déjà
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(frenchLyrics))

        let spanishLyrics = """
        [00:01.00]Bajo la luna azul sueño con volver
        [00:05.00]El viento de mañana canta sin temor
        [00:09.00]Guardando cada canción en mi corazón
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(spanishLyrics))

        let germanLyrics = """
        [00:01.00]Über leise Straßen zieht der Abendwind
        [00:05.00]Späte Lichter spiegeln sich im Wasser
        [00:09.00]Wir träumen weiter bis der Morgen kommt
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(germanLyrics))

        let unaccentedItalianLyrics = """
        [00:01.00]Sotto la luna bianca canto una canzone
        [00:05.00]Il vento porta lontano le parole del mare
        [00:09.00]Senza paura cammino verso il sole
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(unaccentedItalianLyrics))

        let koreanRomajiLyrics = """
        [00:01.00]Neoreul bogo sipeo bamhaneul arae
        [00:05.00]Uri hamkke geotdeon gil wie
        [00:09.00]Gaseumi ttwineun i sungan saranghae
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(koreanRomajiLyrics))

        let singleLine = "[00:01.00]Kimi no koto zutto omotte iru yoru no sora ni kaze ga fuku"
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(singleLine))

        let tooFewTokens = """
        [00:01.00]Kimi wa sora
        [00:05.00]Yume ga aru
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(tooFewTokens))
    }
}

@Suite("LyricsTextQualityRegressions")
struct LyricsTextQualityRegressionTests {

    @Test("H1/L1 词表互斥与英文流行副歌回归：完整英文排除词表与日语特征词无交集，且全合法音节英文副歌返回 false")
    func commonEnglishDisjointAndEnglishPopChorusRejected() {
        #expect(
            LyricsTextQualityInspector.allEnglishExclusionWordSet.isDisjoint(
                with: LyricsTextQualityInspector.distinctiveJapaneseWordSet
            )
        )
        #expect(
            JapaneseRomajiTransliterator.commonEnglishWordSet.isDisjoint(
                with: ["are", "sore", "ore", "tame", "ten", "yo", "a", "i", "you"]
            )
        )

        let englishPopChorus = """
        [00:01.00]You are one I see before sunrise
        [00:05.00]We are made to shine inside some noise
        [00:09.00]I see you rise beside a pure shore
        [00:13.00]You are fine no more shame before we go
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(englishPopChorus))

        let englishCollisionWords = """
        [00:01.00]Yo you are too sore to tame some ore
        [00:05.00]We are here before sunrise to shine more
        [00:09.00]She made a pure house beside a quiet shore
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(englishCollisionWords))
    }

    @Test("M2 东亚文字组合门槛：演职员署名罗马音可检出，含 10 个日文正文字符的短篇混合不误报")
    func creditLineKanjiInLongRomajiDetectedWhileShortMixedRejected() {
        let romajiWithCredits = """
        [00:00.00]作詞：青木春 作曲：白川夏
        [00:05.00]Kimi no koto zutto omotte iru yoru no sora ni
        [00:09.00]Shizuka na kaze ga fuku minato no akari wo miteru
        [00:13.00]Namida wa mou misenai kara ashita e arukou
        [00:17.00]Kokoro no naka ni nokoru kotoba wo dakishimete
        [00:21.00]Futari de mita yume no tsudzuki wo sagashiteru
        [00:25.00]Itsumo no michi wo hitori de aruiteru yoru ni
        [00:29.00]Kono omoi ga todoku made utai tsudzukeru kara
        [00:33.00]Daremo shiranai sekai no hate made ikou
        [00:37.00]Hontou no egao wo mou ichido misete hoshii
        [00:41.00]Arigatou no kotoba wo kaze ni nosete okuru
        [00:45.00]Kitto mata aeru kara daijoubu da to shinjite
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiWithCredits))

        // 首行为真实日文歌词正文（10 个东亚文字，东亚占比约 6.5%，处于 [3%, 8%) 区间）：组合门槛短路为 false
        let shortMixedWithTenKanji = """
        [00:00.00]静かな夜空に星が瞬く
        [00:05.00]Kimi no koto zutto omotte iru yoru no sora ni
        [00:09.00]Shizuka na kaze ga fuku minato no akari wo miteru
        [00:13.00]Namida wa mou misenai kara ashita e arukou
        [00:17.00]Kokoro no naka ni nokoru kotoba wo miteru
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(shortMixedWithTenKanji))
    }

    @Test("M3 单趟 inspect：syncedLyrics 仅含元数据与占位符号时回退 plainLyrics 生成预览与罗马音判定")
    func inspectFallsBackToPlainLyricsWhenSyncedCleansToEmpty() {
        let noiseSynced = """
        [ti:虚构夜航曲]
        [ar:虚构歌手甲]
        [00:01.00]♪
        [00:03.00]---
        """
        let plainRomaji = """
        Kimi no koto zutto omotte iru
        Yoru no sora ni kaze ga fuku
        Namida wa mou misenai kara
        """

        let inspection = LyricsTextQualityInspector.inspect(
            syncedLyrics: noiseSynced,
            plainLyrics: plainRomaji
        )
        #expect(inspection.isSuspectedRomajiLyrics)
        #expect(inspection.preview == "Kimi no koto zutto omotte iru / Yoru no sora ni kaze ga fuku")
        #expect(
            inspection.tooltipPreview
                == "Kimi no koto zutto omotte iru\nYoru no sora ni kaze ga fuku\nNamida wa mou misenai kara"
        )

        // OnlineLyricsCandidate 初始化直接复用 inspect 回退能力
        let candidate = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 7701,
            title: "虚构夜航曲",
            artists: ["虚构歌手甲"],
            hasSyncedLyrics: false,
            prefetchedSyncedLyrics: noiseSynced,
            prefetchedPlainLyrics: plainRomaji
        )
        #expect(candidate.isSuspectedRomajiLyrics)
        #expect(candidate.lyricsPreview == inspection.preview)
        #expect(candidate.lyricsPreviewTooltip == inspection.tooltipPreview)

        // 两者清洗后均为空时返回 .empty
        let emptyResult = LyricsTextQualityInspector.inspect(syncedLyrics: noiseSynced, plainLyrics: "[Intro]\n♪")
        #expect(emptyResult == .empty)
    }

    @Test("L1 段落标签过滤、Unicode 行分隔符与预览截断边界（含斜杠边界与 maxCharacters <= 1）")
    func sectionTagsUnicodeSeparatorsAndPreviewTruncationBoundaries() {
        let rawWithSectionsAndUnicodeBreaks = [
            "[Intro]",
            "[Verse 1]",
            "[00:05.00][Chorus]",
            "[PRE-CHORUS 2]",
            "[Guitar Solo]",
            "[VERSE II]",
            "[00:10.00]第一句正文\u{2028}[00:14.00]第二句正文\u{2029}[00:18.00][Bridge]\u{2028}[00:22.00][Verse 1] 紧跟正文"
        ].joined(separator: "\n")

        #expect(
            LyricsTextQualityInspector.extractCleanedLines(from: rawWithSectionsAndUnicodeBreaks)
                == ["第一句正文", "第二句正文", "[Verse 1] 紧跟正文"]
        )

        let twoLines = "[00:01.00]ABCDE\n[00:02.00]FGHIJ"
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 0) == nil)
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: -4) == nil)
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 1) == "…")
        #expect(LyricsTextQualityInspector.previewText(from: "[00:01.00]A", maxCharacters: 1) == "A")

        // "ABCDE / FGHIJ" 截断在 " / " 分隔符附近时不得残留 " /…" 或 "/…"
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 7) == "ABCDE…")
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 8) == "ABCDE…")
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 9) == "ABCDE…")
        #expect(LyricsTextQualityInspector.previewText(from: twoLines, maxCharacters: 10) == "ABCDE / F…")
    }

    @Test("L2 唇音拨音词首限制、dzu 支持、不放行 v 行音节及单引号尾撇号统一剥离")
    func labialNasalMLeadingGuardDzuAndApostropheStripping() {
        // 拒绝词首 mba/mpo/mma 与非法辅音簇 tumble/ammma，放行非词首 kompyuta
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("mba", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("mpo", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("mma", allowLabialNasalM: true))
        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("kompyuta", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("tumble", allowLabialNasalM: true))
        #expect(!JapaneseRomajiTransliterator.isValidRomajiWord("ammma", allowLabialNasalM: true))

        // 支持 dzu（如 tsudzuku），同时绝不放行 va/vi/vu/ve/vo 以防误判英文词
        #expect(JapaneseRomajiTransliterator.isValidRomajiWord("tsudzuku"))
        #expect(JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji("tsudzuku") == "つづく")
        for englishVWord in ["save", "wave", "have", "move", "diva"] {
            #expect(!JapaneseRomajiTransliterator.isValidRomajiWord(englishVWord, allowLabialNasalM: true))
        }

        // 单引号/弯引号包裹词统一剥离首尾撇号，仅保留词中撇号
        let extracted = LyricsTextQualityInspector.extractLatinTokens(
            from: ["'gomen' ’man’ shin'ai don't 'kan'"]
        )
        #expect(extracted == ["gomen", "man", "shin'ai", "don't", "kan"])
        #expect(LyricsTextQualityInspector.distinctiveJapaneseWordSet.contains("gomen"))
        #expect(JapaneseRomajiTransliterator.isCommonEnglishWord("man"))

        let quotedRomaji = """
        [00:01.00]'Gomen' to kimi wa sotto itta
        [00:05.00]Shin'ai no yume ga koko ni aru
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(quotedRomaji))
    }

    @Test("L2 网易云长演职员块防漏报：前 8 行中文演职员署名 + 纯日语罗马音歌词准确检出 true")
    func neteaseLongCreditBlockBeforeRomajiLyricsStillDetected() {
        let romajiAfterEightChineseCredits = """
        [00:00.00]作词：青木春
        [00:00.50]作曲：白川夏
        [00:01.00]编曲：森田秋
        [00:01.50]制作人：高桥冬
        [00:02.00]吉他：星野光
        [00:02.50]录音：虚构录音室
        [00:03.00]混音：虚拟混音师
        [00:03.50]母带：虚拟母带师
        [00:05.00]Kimi no koto zutto omotte iru
        [00:09.00]Yoru no sora ni kaze ga fuku
        [00:13.00]Namida wa mou misenai kara
        [00:17.00]Kokoro no naka kara arigatou
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiAfterEightChineseCredits))

        let romajiAfterEnglishAndMixedCredits = """
        [00:00.00]Lyrics: 青木春
        [00:00.50]Composer: 白川夏
        [00:01.00]OP：虚构音乐出版
        [00:01.50]Mixing: 虚拟混音工坊
        [00:05.00]Kimi wa zutto koko ni iru
        [00:09.00]Yoru no sora ni yume ga aru
        """
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiAfterEnglishAndMixedCredits))
    }

    @Test("L3 去重特征词门槛：仅反复出现 ni/wa 两个助词的类斯瓦希里语全合法 CV 歌词返回 false")
    func repeatedTwoParticlesSwahiliLikeLyricsRejected() {
        let swahiliLikeLyrics = """
        [00:01.00]Safari wa bahari ni nuru moyo
        [00:05.00]Siku wa jua ni furaha roho
        [00:09.00]Watu wa kijiji ni amani dunia
        """
        #expect(!LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(swahiliLikeLyrics))
    }

    @Test("Nit 带时间戳元数据行与带附注段落标签不进入清洗正文和预览")
    func timestampedMetadataAndAnnotatedSectionTagsExcludedFromPreview() {
        let raw = """
        [00:05.00][ti:x]
        [00:06.00] [ar:虚构歌手甲]
        [Verse 1: Singer]
        [Chorus - A]
        [00:07.00][Outro: Piano]
        [00:10.00]第一句虚构歌词正文
        [00:14.00]第二句虚构歌词正文
        """
        #expect(
            LyricsTextQualityInspector.extractCleanedLines(from: raw)
                == ["第一句虚构歌词正文", "第二句虚构歌词正文"]
        )
        #expect(
            LyricsTextQualityInspector.previewText(from: raw)
                == "第一句虚构歌词正文 / 第二句虚构歌词正文"
        )
        #expect(
            LyricsTextQualityInspector.tooltipPreviewText(from: raw)
                == "第一句虚构歌词正文\n第二句虚构歌词正文"
        )
    }
}
