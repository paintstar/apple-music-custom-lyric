import Foundation
import Testing
@testable import ShinAppleKit

/// 网易云 YRC 逐字解析、格式嗅探隔离及 `ytlrc` / `yromalrc` 对齐挂载测试（全部为原创虚构歌词）。
@Suite("YRCParser 解析与对齐测试")
struct YRCParserTests {

    @Test("YRC JSON 制作人行 + 逐字行绝对毫秒解析 + [offset:] 不烘焙 + Schema 校验全绿")
    func jsonCreditsAndWordTimedLinesWithAbsoluteMs() throws {
        let yrc = """
        [ti:港湾纸灯]
        [ar:虚构声线]
        [offset:180]
        {"t":0,"c":[{"tx":"作词: "},{"tx":"演示作者"}]}
        {"t":1000,"c":[{"tx":"作曲: "},{"tx":"演示作曲","li":"meta-ignored"}]}
        [10000,2600](10000,500,0)星(10500,700,1)光(11200,800,0)落(12000,0,0)，
        [14000,2000](14000,600,0)🎵(14600,700,0)(14600,700,0)海(15300,700)风
        {"t":25000,"c":[{"tx":"混音: "},{"tx":"演示工程"}]}
        """

        let result = try LyricFixture.parse(yrc, filename: "harbor-lantern.txt")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(result.document.sourceFormat == .yrc)
        #expect(LyricSourceFormat.yrc.rawValue == "yrc")
        #expect(result.document.sourceOffsetMs == 180)
        #expect(result.document.metadata["ti"] == ["港湾纸灯"])
        #expect(result.document.metadata["ar"] == ["虚构声线"])
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        let encoded = try JSONEncoder().encode(result.document)
        #expect(LyricSchemaValidator.issuesInBackupJSON(encoded).isEmpty)
        let decoded = try JSONDecoder().decode(LyricDocument.self, from: encoded)
        #expect(decoded.sourceFormat == .yrc)

        #expect(result.document.lines.count == 5)

        let credit1 = result.document.lines[0]
        #expect(credit1.startMs == 0)
        #expect(credit1.endMs == nil)
        #expect(credit1.wordSpans == nil)
        #expect(credit1.text == "作词: 演示作者")

        let credit2 = result.document.lines[1]
        #expect(credit2.startMs == 1_000)
        #expect(credit2.text == "作曲: 演示作曲")

        // 绝对毫秒（10000/10500/11200/12000）绝不再叠加 lineStartMs；标点零时长允许 endMs == startMs
        let line1 = result.document.lines[2]
        #expect(line1.startMs == 10_000)
        #expect(line1.endMs == 12_600)
        #expect(line1.text == "星光落，")
        #expect(line1.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 10_000, endMs: 10_500),
            LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 10_500, endMs: 11_200),
            LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 11_200, endMs: 12_000),
            LyricWordSpan(utf16Location: 3, utf16Length: 1, startMs: 12_000, endMs: 12_000)
        ])

        // Emoji 代理对 UTF-16 长度 2；空词 (14600,700,0) 不产 span；容错 2 元组 (15300,700)
        let line2 = result.document.lines[3]
        #expect(line2.text == "🎵海风")
        #expect(line2.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 14_000, endMs: 14_600),
            LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 14_600, endMs: 15_300),
            LyricWordSpan(utf16Location: 3, utf16Length: 1, startMs: 15_300, endMs: 16_000)
        ])

        let credit3 = result.document.lines[4]
        #expect(credit3.startMs == 25_000)
        #expect(credit3.text == "混音: 演示工程")
        #expect(credit3.endMs == nil)
        #expect(credit3.wordSpans == nil)
    }

    @Test("中英空格保留、独立空格词不产 span、正文含字面圆括号不被误切")
    func preservesSpacesAndLiteralParentheses() throws {
        let yrc = """
        [2000,2500](2000,500,0)Paper (2500,400,0)boat(2900,100,0) (3000,700,0)(live)
        [5000,2000](5000,600,0)(和声) (5600,700,0)星光(1)(6300,700,0)((echo))
        """

        let result = try LyricFixture.parse(yrc, filename: "spaces-parens.yrc")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        let line1 = result.document.lines[0]
        #expect(line1.text == "Paper boat (live)")
        #expect(line1.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 2_000, endMs: 2_500),
            LyricWordSpan(utf16Location: 6, utf16Length: 4, startMs: 2_500, endMs: 2_900),
            LyricWordSpan(utf16Location: 11, utf16Length: 6, startMs: 3_000, endMs: 3_700)
        ])

        let line2 = result.document.lines[1]
        #expect(line2.text == "(和声) 星光(1)((echo))")
        #expect(line2.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 5_000, endMs: 5_600),
            LyricWordSpan(utf16Location: 5, utf16Length: 5, startMs: 5_600, endMs: 6_300),
            LyricWordSpan(utf16Location: 10, utf16Length: 8, startMs: 6_300, endMs: 7_000)
        ])
    }

    @Test("负时长裁剪、末词超界扩行 endMs、非法/空白 JSON 元数据安全降级、负起点与溢出报错")
    func diagnosticsClampingExpansionAndErrors() throws {
        let degradedYRC = """
        {not valid json
        {"t":0,"c":[{"tx":"   "}]}
        {"t":-50,"c":[{"tx":"负时间制作人"}]}
        {"t":99999999999999999999,"c":[{"tx":"溢出制作人"}]}
        [3000,-100](3000,400,0)夜(3400,-80,0)空(3400,900,0)船
        """

        let degraded = try LyricFixture.parse(degradedYRC, filename: "degraded.yrc")
        #expect(degraded.isImportable)
        #expect(LyricSchemaValidator.issues(in: degraded.document).isEmpty)
        #expect(degraded.document.lines.count == 1)

        let line = degraded.document.lines[0]
        #expect(line.startMs == 3_000)
        // 行时长 -100 裁剪为 0（endMs=3000），末词 endMs=4300 > 3000 自动扩界
        #expect(line.endMs == 4_300)
        #expect(line.text == "夜空船")
        #expect(line.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 3_000, endMs: 3_400),
            LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 3_400, endMs: 3_400),
            LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 3_400, endMs: 4_300)
        ])
        #expect(degraded.diagnostics.filter { $0.code == .metadataLineInvalid && $0.severity == .warning }.count == 2)
        #expect(degraded.diagnostics.filter { $0.code == .timestampOutOfRange && $0.severity == .warning }.count == 2)
        #expect(degraded.diagnostics.filter { $0.code == .negativeDurationClamped }.count == 2)
        #expect(degraded.diagnostics.contains { $0.code == .lineEndAdjustedToWordSpan && $0.severity == .warning })

        let errorYRC = """
        [-200,1000](1000,500,0)负起点
        [99999999999999999999,1000](1000,500,0)溢出起点
        [1000,1000](9223372036854775807,500,0)词时间溢出
        [1000,1000](1000,500,0)保留句
        """
        let errored = try LyricFixture.parse(errorYRC, filename: "errors.yrc")
        #expect(!errored.isImportable)
        #expect(errored.document.lines.map(\.text) == ["保留句"])
        #expect(errored.diagnostics.filter { $0.severity == .error && $0.code == .timestampOutOfRange }.count == 2)
        #expect(errored.diagnostics.filter { $0.severity == .error && $0.code == .wordTimestampOutOfRange }.count == 1)
    }

    @Test("超过 maxWordSpansPerLine 与 maxTotalWordSpans 抛出 tooManyWordSpans")
    func wordSpanLimitsEnforced() {
        let yrc = "[1000,2000](1000,400,0)甲(1400,400,0)乙(1800,400,0)丙\n"
        #expect(throws: LyricParseError.tooManyWordSpans(limit: 2, actual: 3)) {
            try LyricFixture.parse(
                yrc,
                filename: "limit.yrc",
                options: LyricParseOptions(maxWordSpansPerLine: 2)
            )
        }
        let twoLines = """
        [1000,1000](1000,500,0)甲(1500,500,0)乙
        [3000,1000](3000,500,0)丙(3500,500,0)丁
        """
        #expect(throws: LyricParseError.tooManyWordSpans(limit: 3, actual: 4)) {
            try LyricFixture.parse(
                twoLines,
                filename: "total-limit.yrc",
                options: LyricParseOptions(maxWordSpansPerLine: 5, maxTotalWordSpans: 3)
            )
        }
    }

    @Test("YRC、QRC、KRC、LRC 与纯文本嗅探互不误判")
    func formatSniffingIsolation() throws {
        let yrcSample = """
        [ti:嗅探示例]
        [1000,2000](1000,600,0)星(1600,600,0)海
        """
        let yrcJSONOnlyPairSample = """
        {"t":0,"c":[{"tx":"作词: 虚构"}]}
        [1000,2000](1000,600)星(1600,600)海
        """
        let qrcSample = """
        [ti:嗅探示例]
        [1000,2000]Count (1,2,3)(1000,600) 星(1600,600)海(2200,400)
        """
        let krcSample = """
        [ti:嗅探示例]
        [1000,2000]<0,600,0>星<600,600,0>海
        """
        let lrcSample = """
        [ti:嗅探示例]
        [00:01.00]<00:01.00>星<00:01.60>海<00:02.20>
        """

        #expect(try LyricFixture.parse(yrcSample, filename: "a.txt").document.sourceFormat == .yrc)
        #expect(try LyricFixture.parse(yrcJSONOnlyPairSample, filename: "b.txt").document.sourceFormat == .yrc)
        #expect(try LyricFixture.parse(qrcSample, filename: "c.txt").document.sourceFormat == .qrc)
        #expect(try LyricFixture.parse(krcSample, filename: "d.txt").document.sourceFormat == .krc)
        #expect(try LyricFixture.parse(lrcSample, filename: "e.txt").document.sourceFormat == .lrc)
    }

    @Test("YRC 超过 richFormatOriginalTextMaxBytes（64 KiB）时 originalText 置 nil")
    func richFormatOriginalTextCappedForYRC() throws {
        let yrc = "[1000,1000](1000,500,0)纸(1500,500,0)灯\n"
        let capped = try LyricFixture.parse(
            yrc,
            filename: "capped.yrc",
            options: LyricParseOptions(richFormatOriginalTextMaxBytes: 12)
        )
        #expect(capped.document.sourceFormat == .yrc)
        #expect(capped.document.originalText == nil)

        let kept = try LyricFixture.parse(
            yrc,
            filename: "kept.yrc",
            options: LyricParseOptions(richFormatOriginalTextMaxBytes: 65_536)
        )
        #expect(kept.document.originalText == yrc)
    }

    @Test("attachAlignedAnnotations：精确匹配、优先非 JSON 行、重复时间戳按序、≤15ms 唯一容差、冲突跳过、绝不覆盖人工译文与零修改 wordSpans/line.id")
    func attachAlignedAnnotationsBehavior() throws {
        let yrc = """
        {"t":0,"c":[{"tx":"作词: 虚构作者"}]}
        [0,1800](0,900,0)青(900,900,0)い空
        [5000,2000](5000,1000,0)夜(6000,1000,0)風
        [5000,2000](5000,1000,0)星(6000,1000,0)灯
        [10004,1500](10004,700,0)紙(10704,800,0)船
        [15000,1500](15000,700,0)灯(15700,800,0)台
        [20000,1500](20000,700,0)潮(20700,800,0)騒
        [25000,1000]
        """

        let parsed = try LyricFixture.parse(yrc, filename: "ja-song.yrc")
        var baseDoc = parsed.document
        // 在第 3 行（第 2 个 startMs=5000 的行）预置人工译文，验证绝不被覆盖
        baseDoc.lines[3].translations["zh-Hans"] = Translation(text: "人工手写星灯", source: .manual, needsReview: false)
        let originalIds = baseDoc.lines.map(\.id)
        let originalTexts = baseDoc.lines.map(\.text)
        let originalWordSpans = baseDoc.lines.map(\.wordSpans)

        let ytlrc = """
        [by:译者示例]
        [00:00.000]蓝色的天空
        [00:05.000]夜风轻拂
        [00:05.000]导入星灯（不应覆盖人工）
        [00:10.000]纸船（4ms 容差唯一匹配）
        [00:14.992]冲突候选一
        [00:15.008]冲突候选二
        [00:20.020]超出15ms容差跳过
        [00:25.000]
        """
        let yromalrc = """
        [00:00.000]a o i so ra
        [00:05.000]yo ka ze
        [00:10.015]ka mi bu ne
        """

        let attached = YRCParser.attachAlignedAnnotations(
            to: baseDoc,
            translatedLRC: ytlrc,
            romanizedLRC: yromalrc
        )

        // 严格保持所有 line.id、line.text、wordSpans 零变化
        #expect(attached.document.lines.map(\.id) == originalIds)
        #expect(attached.document.lines.map(\.text) == originalTexts)
        #expect(attached.document.lines.map(\.wordSpans) == originalWordSpans)
        #expect(LyricSchemaValidator.issues(in: attached.document).isEmpty)

        // 精确命中 2 行（0ms 优先逐字行 + 第一个 5000ms）+ 容差命中 1 行（10004ms）= 3
        #expect(attached.matchedTranslationCount == 3)
        #expect(attached.matchedPronunciationCount == 3)

        // t=0 JSON 制作人行未抢走 0ms 译文
        #expect(attached.document.lines[0].translations.isEmpty)
        #expect(attached.document.lines[1].translations["zh-Hans"] == Translation(
            text: "蓝色的天空", source: .imported, needsReview: false
        ))
        // 同时间戳 5000ms 按序配对；第 2 条不覆盖已有人工译文
        #expect(attached.document.lines[2].translations["zh-Hans"]?.text == "夜风轻拂")
        #expect(attached.document.lines[3].translations["zh-Hans"] == Translation(
            text: "人工手写星灯", source: .manual, needsReview: false
        ))
        // 10004ms 与 10000ms 差 4ms（≤15ms 且唯一无冲突）命中
        #expect(attached.document.lines[4].translations["zh-Hans"]?.text == "纸船（4ms 容差唯一匹配）")
        // 15000ms 有两条 8ms 容差候选冲突，双方跳过
        #expect(attached.document.lines[5].translations.isEmpty)
        // 20000ms 与 20020ms 差 20ms > 15ms，跳过
        #expect(attached.document.lines[6].translations.isEmpty)
        // 空行忽略
        #expect(attached.document.lines[7].translations.isEmpty)

        // 日语假名与同曲汉字行自动推断为 .romaji
        #expect(attached.document.lines[1].pronunciation == LinePronunciation(
            style: .romaji, text: "a o i so ra", source: .imported(), needsReview: false
        ))
        #expect(attached.document.lines[2].pronunciation == LinePronunciation(
            style: .romaji, text: "yo ka ze", source: .imported(), needsReview: false
        ))
        // 10004ms 与 10015ms 差 11ms（≤15ms）命中
        #expect(attached.document.lines[4].pronunciation == LinePronunciation(
            style: .romaji, text: "ka mi bu ne", source: .imported(), needsReview: false
        ))
    }

    @Test("attachAlignedAnnotations 注音样式推断：韩文→hangulRomanization、其他语种回退传入默认样式")
    func pronunciationStyleInferenceForKoreanAndFallback() throws {
        let koYRC = "[1000,1500](1000,700,0)별빛(1700,800,0) 아래\n"
        let koDoc = try LyricFixture.parse(koYRC, filename: "ko.yrc").document
        let koAttached = YRCParser.attachAlignedAnnotations(
            to: koDoc,
            translatedLRC: nil,
            romanizedLRC: "[00:01.000]byeolbit arae"
        )
        #expect(koAttached.matchedPronunciationCount == 1)
        #expect(koAttached.document.lines[0].pronunciation == LinePronunciation(
            style: .hangulRomanization,
            text: "byeolbit arae",
            source: .imported(),
            needsReview: false
        ))

        let enYRC = "[1000,1500](1000,700,0)Paper (1700,800,0)lantern\n"
        let enDoc = try LyricFixture.parse(enYRC, filename: "en.yrc").document
        let enAttached = YRCParser.attachAlignedAnnotations(
            to: enDoc,
            translatedLRC: nil,
            romanizedLRC: "[00:01.000]peɪpər læntərn",
            pronunciationStyle: .ipa
        )
        #expect(enAttached.matchedPronunciationCount == 1)
        #expect(enAttached.document.lines[0].pronunciation == LinePronunciation(
            style: .ipa,
            text: "peɪpər læntərn",
            source: .imported(),
            needsReview: false
        ))
    }

    @Test("attachAlignedAnnotations：一对多容差歧义、多余重复精确时间戳不外溢及纯文本/空输入安全无改动")
    func attachAlignedAnnotationsAmbiguityAndEdgeCases() throws {
        let yrc = """
        [10000,500](10000,500,0)近邻甲
        [10010,500](10010,500,0)近邻乙
        [20000,500](20000,500,0)精确甲
        [20010,500](20010,500,0)邻近乙
        """
        let doc = try LyricFixture.parse(yrc, filename: "edge.yrc").document

        // 10005ms 同时距 10000ms 和 10010ms 均 ≤15ms，不唯一应跳过；
        // 20000ms 有两条译文，第一条精确命中精确甲，第二条有精确桶不应通过容差外溢到 20010ms 的邻近乙。
        let ytlrc = """
        [00:10.005]歧义译文不应匹配
        [00:20.000]精确甲译文
        [00:20.000]多余同时间戳译文不应外溢
        """
        let attached = YRCParser.attachAlignedAnnotations(to: doc, translatedLRC: ytlrc, romanizedLRC: nil)
        #expect(attached.matchedTranslationCount == 1)
        #expect(attached.matchedPronunciationCount == 0)
        #expect(attached.document.lines[0].translations.isEmpty)
        #expect(attached.document.lines[1].translations.isEmpty)
        #expect(attached.document.lines[2].translations["zh-Hans"]?.text == "精确甲译文")
        #expect(attached.document.lines[3].translations.isEmpty)

        // 纯文本与 nil 输入不报错、不改动文档
        let noop = YRCParser.attachAlignedAnnotations(
            to: doc,
            translatedLRC: "无时间戳纯文本译文",
            romanizedLRC: nil
        )
        #expect(noop.document == doc)
        #expect(noop.matchedTranslationCount == 0)
        #expect(noop.matchedPronunciationCount == 0)
    }
}

extension YRCParserTests {

    @Test("YRC 词起点早于行头 startMs 时同步前扩 lineStartMs，满足 startMs <= minWordStart <= maxWordEnd <= endMs")
    func wordStartEarlierThanLineHeaderExpandsLineStartMs() throws {
        let yrc = """
        [10000,2000](9940,560,0)星(10500,700,0)光(11200,800,0)船
        [15000,1500](14920,600,0)纸(15520,1200,0)帆
        [20000,1500](20000,500,0)风(19960,600,0)起
        """

        let result = try LyricFixture.parse(yrc, filename: "early-word.yrc")
        #expect(result.isImportable)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
        #expect(result.document.lines.count == 3)

        let line1 = result.document.lines[0]
        #expect(line1.startMs == 9_940)
        #expect(line1.endMs == 12_000)
        #expect(line1.text == "星光船")

        // 首词早于行头且末词晚于行尾：两端均扩展，仅末词超界产出 lineEndAdjustedToWordSpan 警告
        let line2 = result.document.lines[1]
        #expect(line2.startMs == 14_920)
        #expect(line2.endMs == 16_720)
        #expect(line2.text == "纸帆")
        #expect(result.diagnostics.map(\.code) == [.lineEndAdjustedToWordSpan])

        // 非首词出现更早的 minWordStart 时同样前扩行起点
        let line3 = result.document.lines[2]
        #expect(line3.startMs == 19_960)
        #expect(line3.endMs == 21_500)
        #expect(line3.text == "风起")

        for line in result.document.lines {
            let start = try #require(line.startMs)
            let end = try #require(line.endMs)
            let spans = try #require(line.wordSpans)
            let minWordStart = try #require(spans.map(\.startMs).min())
            let maxWordEnd = try #require(spans.map(\.endMs).max())
            #expect(start <= minWordStart)
            #expect(minWordStart <= maxWordEnd)
            #expect(maxWordEnd <= end)
        }
    }

    @Test("attachAlignedAnnotations 透传 yrcHeaderStartMsByLineId：首词早于行头 60ms 精确/容差挂载且不重复、不改 startMs/wordSpans")
    func attachAlignedAnnotationsWithExpandedLineStartUsesHeaderTimestamps() throws {
        let yrc = """
        [10000,2000](9940,560,0)星(10500,700,0)光(11200,800,0)船
        [15000,2000](14940,560,0)海(15500,1500,0)风
        [20000,1500](19995,505,0)灯(20500,1000,0)塔
        [25000,1500](25000,700,0)纸(25700,800,0)帆
        """

        let parsed = try LyricFixture.parse(yrc, filename: "early-header-align.yrc")
        let baseDoc = parsed.document
        #expect(baseDoc.lines.count == 4)
        #expect(baseDoc.lines[0].startMs == 9_940)
        #expect(baseDoc.lines[1].startMs == 14_940)
        #expect(baseDoc.lines[2].startMs == 19_995)
        #expect(parsed.yrcHeaderStartMsByLineId[baseDoc.lines[0].id] == 10_000)
        #expect(parsed.yrcHeaderStartMsByLineId[baseDoc.lines[1].id] == 15_000)
        #expect(parsed.yrcHeaderStartMsByLineId[baseDoc.lines[2].id] == 20_000)
        #expect(parsed.yrcHeaderStartMsByLineId[baseDoc.lines[3].id] == nil)

        let ytlrc = """
        [00:10.000]星光小船译文
        [00:10.000]多余同时间戳不应重复挂载
        [00:15.006]海风容差译文
        [00:20.004]灯塔双锚点去重容差译文
        """
        let yromalrc = """
        [00:10.000]xing guang chuan
        [00:15.006]hai feng
        [00:20.004]deng ta
        """

        let attached = YRCParser.attachAlignedAnnotations(
            to: baseDoc,
            translatedLRC: ytlrc,
            romanizedLRC: yromalrc,
            headerStartMsByLineId: parsed.yrcHeaderStartMsByLineId
        )

        #expect(attached.matchedTranslationCount == 3)
        #expect(attached.matchedPronunciationCount == 3)
        #expect(attached.document.lines.map(\.id) == baseDoc.lines.map(\.id))
        #expect(attached.document.lines.map(\.startMs) == [9_940, 14_940, 19_995, 25_000])
        #expect(attached.document.lines.map(\.wordSpans) == baseDoc.lines.map(\.wordSpans))
        #expect(LyricSchemaValidator.issues(in: attached.document).isEmpty)

        #expect(attached.document.lines[0].translations["zh-Hans"]?.text == "星光小船译文")
        #expect(attached.document.lines[0].pronunciation?.text == "xing guang chuan")
        #expect(attached.document.lines[1].translations["zh-Hans"]?.text == "海风容差译文")
        #expect(attached.document.lines[1].pronunciation?.text == "hai feng")
        #expect(attached.document.lines[2].translations["zh-Hans"]?.text == "灯塔双锚点去重容差译文")
        #expect(attached.document.lines[2].pronunciation?.text == "deng ta")
        #expect(attached.document.lines[3].translations.isEmpty)

        // 同时出现展开后 startMs 与原始 headerStartMs 两条译文时，同一行只被消费一次、不重复挂载
        let dualTimestampLRC = """
        [00:09.940]首词时间译文
        [00:10.000]行头时间译文
        """
        let deduped = YRCParser.attachAlignedAnnotations(
            to: baseDoc,
            translatedLRC: dualTimestampLRC,
            romanizedLRC: nil,
            headerStartMsByLineId: parsed.yrcHeaderStartMsByLineId
        )
        #expect(deduped.matchedTranslationCount == 1)
        #expect(deduped.document.lines[0].translations["zh-Hans"]?.text == "首词时间译文")
    }
}
