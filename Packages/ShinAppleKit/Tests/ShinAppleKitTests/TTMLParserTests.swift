import Foundation
import Testing
@testable import ShinAppleKit

/// TTML / AMLL 解析器单元测试（全部为原创虚构歌词）。
@Suite("TTMLParser 解析测试")
struct TTMLParserTests {

    private static let fullFeatureTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xmlns:itunes="http://music.apple.com/lyric-ttml-internal"
        xmlns:tts="http://www.w3.org/ns/ttml#styling"
        xml:lang="ja">
      <head>
        <metadata>
          <ttm:agent xml:id="v1" type="person"/>
          <ttm:agent xml:id="v2" type="person"/>
          <ttm:agent xml:id="v1000" type="group"/>
          <amll:meta key="musicName" value="紙飛行機の灯台"/>
          <amll:meta key="artists" value="虚構楽団"/>
          <amll:meta key="album" value="架空の海港"/>
          <amll:meta key="ttmlAuthorGithubLogin" value="fictional-author"/>
          <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
            <translations>
              <translation type="subtitle" xml:lang="zh-SG">
                <text for="L1">蓝色的纸飞机与风</text>
                <text for="L2">港口灯光<span ttm:role="x-bg">（静静回响）</span></text>
              </translation>
            </translations>
            <transliterations>
              <transliteration xml:lang="ja-Latn">
                <text for="L1"><span>aoi</span> <span>fune</span></text>
                <text for="L2"><span>minato</span> <span ttm:role="x-bg"><span>hibiku</span></span></text>
              </transliteration>
            </transliterations>
          </iTunesMetadata>
        </metadata>
      </head>
      <body>
        <div>
          <p begin="0:01.000" end="0:04.000" ttm:agent="v1" itunes:key="L1">
            <span begin="0:01.000" end="0:02.000">Blue &amp; Gold</span> <span begin="0:02.000" end="0:03.500">Ship</span>
            <span ttm:role="x-translation" xml:lang="zh-CN">蓝金小船</span>
            <span ttm:role="x-roman" xml:lang="ja-Latn">aoi fune</span>
          </p>
          <p begin="5.000" dur="3.5s" ttm:agent="v2" itunes:key="L2">
            <span begin="5000ms" end="6200ms" tts:ruby="container"><span tts:ruby="base">港</span><span
              tts:ruby="textContainer"><span tts:ruby="text">みなと</span></span></span><span
              begin="6.2s" end="7.0s">の灯</span>
            <span ttm:role="x-bg" begin="00:06.500" end="00:08.000">
              （<span begin="00:06.500" end="00:07.200">遠く</span><span begin="00:07.200" end="00:08.000">響く</span>）
            </span>
          </p>
          <p begin="00:00:10.000" end="00:00:12.500" ttm:agent="v1000">
            全員で歌う夜明け
          </p>
        </div>
      </body>
    </tt>
    """

    @Test("逐字 TTML：缺 xmlns:amll 容错、词间空格、实体分片、元信息与双轨译文/注音去重")
    func wordTimedTTMLMetadataAndDualTrack() throws {
        let result = try LyricFixture.parse(Self.fullFeatureTTML, filename: "lighthouse.ttml")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(result.document.sourceFormat == .ttml)
        #expect(result.document.sourceLanguage == "ja")
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        #expect(result.document.metadata["ti"] == ["紙飛行機の灯台"])
        #expect(result.document.metadata["ar"] == ["虚構楽団"])
        #expect(result.document.metadata["al"] == ["架空の海港"])
        #expect(result.document.metadata["by"] == ["fictional-author"])
        #expect(result.document.metadata["agent:v1"] == ["person"])
        #expect(result.document.metadata["agent:v1000"] == ["group"])
        #expect(result.document.lines.count == 4)

        let line1 = result.document.lines[0]
        #expect(line1.text == "Blue & Gold Ship")
        #expect(line1.startMs == 1_000)
        #expect(line1.endMs == 4_000)
        #expect(line1.agentId == "v1")
        #expect(line1.isBackground == nil)
        #expect(line1.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 11, startMs: 1_000, endMs: 2_000),
            LyricWordSpan(utf16Location: 12, utf16Length: 4, startMs: 2_000, endMs: 3_500)
        ])
        // 行内 zh-CN 归一为 zh-Hans 且与侧车 zh-SG 去重不重复拼接
        #expect(line1.translations["zh-Hans"] == Translation(text: "蓝金小船", source: .imported, needsReview: false))
        #expect(line1.pronunciation == LinePronunciation(style: .romaji, text: "aoi fune", source: .imported()))
    }

    @Test("逐字 TTML：ruby 过滤、对唱 agent、背景和声扁平拆分（parentLineId）与行级合唱")
    func wordTimedTTMLRubyBackgroundAndChorus() throws {
        let result = try LyricFixture.parse(Self.fullFeatureTTML, filename: "lighthouse.ttml")
        #expect(result.isImportable)
        #expect(result.document.lines.count == 4)

        let line2 = result.document.lines[1]
        #expect(line2.text == "港の灯")
        #expect(line2.startMs == 5_000)
        #expect(line2.endMs == 8_500)
        #expect(line2.agentId == "v2")
        #expect(line2.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 5_000, endMs: 6_200),
            LyricWordSpan(utf16Location: 1, utf16Length: 2, startMs: 6_200, endMs: 7_000)
        ])
        #expect(line2.translations["zh-Hans"] == Translation(text: "港口灯光", source: .imported, needsReview: false))
        #expect(line2.pronunciation == LinePronunciation(style: .romaji, text: "minato", source: .imported()))

        let bgLine = result.document.lines[2]
        #expect(bgLine.id != line2.id)
        #expect(bgLine.isBackground == true)
        #expect(bgLine.parentLineId == line2.id)
        #expect(bgLine.agentId == "v2")
        #expect(bgLine.text == "遠く響く")
        #expect(bgLine.startMs == 6_500)
        #expect(bgLine.endMs == 8_000)
        #expect(bgLine.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 6_500, endMs: 7_200),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 7_200, endMs: 8_000)
        ])
        #expect(bgLine.translations["zh-Hans"] == Translation(text: "静静回响", source: .imported, needsReview: false))
        #expect(bgLine.pronunciation == LinePronunciation(style: .romaji, text: "hibiku", source: .imported()))

        let chorusLine = result.document.lines[3]
        #expect(chorusLine.text == "全員で歌う夜明け")
        #expect(chorusLine.startMs == 10_000)
        #expect(chorusLine.endMs == 12_500)
        #expect(chorusLine.agentId == "v1000")
        #expect(chorusLine.wordSpans == nil)
    }

    @Test("背景和声括号位于首尾 span 内部时，剥离括号并精确平移 wordSpans")
    func backgroundParensInsideSpansStripped() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p begin="1" end="4">
              <span begin="1" end="2">Wind</span>
              <span ttm:role="x-bg" begin="2" end="4">
                <span begin="2" end="3">(soft</span> <span begin="3" end="4">echo)</span>
                <span ttm:role="x-translation" xml:lang="zh-CN">轻柔回声</span>
                <span ttm:role="x-roman">soft echo</span>
              </span>
            </p>
          </div></body>
        </tt>
        """
        let result = try LyricFixture.parse(ttml, filename: "bg-parens.ttml")
        #expect(result.isImportable)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
        #expect(result.document.lines.count == 2)

        let bg = result.document.lines[1]
        #expect(bg.isBackground == true)
        #expect(bg.parentLineId == result.document.lines[0].id)
        #expect(bg.text == "soft echo")
        #expect(bg.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 2_000, endMs: 3_000),
            LyricWordSpan(utf16Location: 5, utf16Length: 4, startMs: 3_000, endMs: 4_000)
        ])
        #expect(bg.translations["zh-Hans"]?.text == "轻柔回声")
        #expect(bg.pronunciation?.text == "soft echo")
    }

    @Test("背景和声未写 begin 时：有逐字 spans 优先回填词起止，无 spans 回退继承主句时间")
    func backgroundWithoutBeginUsesWordSpansBeforeInheritedTiming() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p begin="5.0s" end="8.5s">
              <span begin="5.0s" end="6.5s">灯塔微光</span>
              <span ttm:role="x-bg">
                （<span begin="7.2s" end="8.0s">遥远</span><span begin="8.0s" end="8.8s">回声</span>）
              </span>
            </p>
            <p begin="10.0s" end="15.0s">
              <span begin="10.0s" end="11.5s">海港微风</span>
              <span ttm:role="x-bg" end="14.5s">
                (<span begin="12.0s" end="13.0s">轻柔</span><span begin="13.0s" end="14.0s">晚风</span>)
              </span>
            </p>
            <p begin="15.5s" end="19.0s">
              <span begin="15.5s" end="16.2s">星光帆影</span>
              <span ttm:role="x-bg" end="17.5s">
                (<span begin="16.0s" end="17.0s">轻轻</span><span begin="17.0s" end="18.2s">摇曳</span>)
              </span>
            </p>
            <p begin="20.0s" end="23.5s">
              纸船驶向岸
              <span ttm:role="x-bg">（静静漂流）</span>
            </p>
            <p begin="25.0s" end="29.0s">
              <span begin="25.0s" end="26.0s">潮声入夜</span>
              <span ttm:role="x-bg" begin="26.0s" end="28.0s">
                (<span begin="25.8s" end="27.0s">微风</span><span begin="27.0s" end="28.0s">轻和</span>)
              </span>
            </p>
          </div></body>
        </tt>
        """
        let result = try LyricFixture.parse(ttml, filename: "bg-timing.ttml")
        #expect(result.isImportable)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
        #expect(result.document.lines.count == 10)

        // 1. x-bg 无 begin/end 但有逐字 spans：直接用 spans 的 7200..8800，不被主句 5000 拉早，也不触发继承 end 警告
        let bgWordOnly = result.document.lines[1]
        #expect(bgWordOnly.isBackground == true)
        #expect(bgWordOnly.parentLineId == result.document.lines[0].id)
        #expect(bgWordOnly.text == "遥远回声")
        #expect(bgWordOnly.startMs == 7_200)
        #expect(bgWordOnly.endMs == 8_800)

        // 2. x-bg 无 begin、显式 end(14500) >= maxWordEnd(14000)：起点回填 12000，保留显式 end 14500
        let bgExplicitEnd = result.document.lines[3]
        #expect(bgExplicitEnd.startMs == 12_000)
        #expect(bgExplicitEnd.endMs == 14_500)

        // 3. x-bg 无 begin、显式 end(17500) < maxWordEnd(18200)：扩展至 18200 且仅此处产出 lineEndAdjustedToWordSpan 警告
        let bgExpandedEnd = result.document.lines[5]
        #expect(bgExpandedEnd.startMs == 16_000)
        #expect(bgExpandedEnd.endMs == 18_200)
        #expect(result.diagnostics.map(\.code) == [.lineEndAdjustedToWordSpan])

        // 4. x-bg 无 begin 且无 spans（纯行级背景和声）：仍回退继承主句 20000..23500
        let bgLineLevel = result.document.lines[7]
        #expect(bgLineLevel.isBackground == true)
        #expect(bgLineLevel.text == "静静漂流")
        #expect(bgLineLevel.startMs == 20_000)
        #expect(bgLineLevel.endMs == 23_500)
        #expect(bgLineLevel.wordSpans == nil)

        // 5. x-bg 显式写了 begin(26000) 且首词略早(25800)：保持原有 min(begin, minWordStart) 行为
        let bgExplicitBegin = result.document.lines[9]
        #expect(bgExplicitBegin.startMs == 25_800)
        #expect(bgExplicitBegin.endMs == 28_000)
    }

    @Test("TTML 时间格式全覆盖、小数超 3 位警告与非法时间报错（不归 0）")
    func timeFormatsAndInvalidTimeDiagnostics() throws {
        let validTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body><div>
            <p begin="02:10" end="02:15">分秒整数测试</p>
            <p begin="140" end="145.25">纯秒测试</p>
            <p begin="01:02:03.4567" end="01:02:05">时分秒截断测试</p>
          </div></body>
        </tt>
        """
        let valid = try LyricFixture.parse(validTTML, filename: "times.ttml")
        #expect(valid.isImportable)
        #expect(valid.diagnostics.map(\.code) == [.fractionDigitsTruncated])
        #expect(valid.document.lines.map(\.startMs) == [130_000, 140_000, 3_723_456])

        let invalidTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body><div>
            <p begin="not-a-time" end="0:03.000">非法时间句</p>
            <p begin="0:04.000" end="0:06.000">合法句</p>
          </div></body>
        </tt>
        """
        let invalid = try LyricFixture.parse(invalidTTML, filename: "bad-time.ttml")
        #expect(!invalid.isImportable)
        #expect(invalid.diagnostics.first?.severity == .error)
        #expect(invalid.diagnostics.first?.code == .timestampFormatInvalid)
        #expect(invalid.document.lines.map(\.text) == ["合法句"])
    }

    @Test("段落缺起止时间时按子词回填，韩语注音推断 hangulRomanization")
    func paragraphTimeBackfillAndKoreanPronunciation() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p>
              <span begin="1.0s" end="1.8s">별빛</span> <span begin="1.8s" end="2.6s">항구</span>
              <span ttm:role="x-roman" xml:lang="ko-Latn">byeolbit hanggu</span>
            </p>
          </div></body>
        </tt>
        """
        let result = try LyricFixture.parse(ttml, filename: "ko-sample.ttml")
        #expect(result.isImportable)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
        let line = try #require(result.document.lines.first)
        #expect(line.startMs == 1_000)
        #expect(line.endMs == 2_600)
        #expect(line.text == "별빛 항구")
        #expect(line.pronunciation == LinePronunciation(
            style: .hangulRomanization,
            text: "byeolbit hanggu",
            source: .imported()
        ))
    }

    @Test("XXE / <!DOCTYPE / <!ENTITY 预检拒绝")
    func doctypeAndEntityRejected() throws {
        let xxe = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE tt [
          <!ENTITY secret "should-never-expand">
        ]>
        <tt xmlns="http://www.w3.org/ns/ttml">
          <body><div><p begin="0:01.000" end="0:02.000">&secret;</p></div></body>
        </tt>
        """
        let result = try LyricFixture.parse(xxe, filename: "xxe.ttml")
        #expect(!result.isImportable)
        #expect(result.document.sourceFormat == .ttml)
        #expect(result.document.lines.isEmpty)
        #expect(result.diagnostics.first?.code == .xmlParseError)
        #expect(result.diagnostics.first?.severity == .error)
    }

    @Test("物理超 10,000 行 XML 放行，仅限制产出歌词行数；未知 amll:meta 超 1 KiB 截断")
    func physicalLinesOverTenThousandAllowedAndMetaTruncated() throws {
        let hugeCustomValue = String(repeating: "星", count: 500) // 1,500 UTF-8 字节 > 1 KiB
        var xml = """
        <tt xmlns="http://www.w3.org/ns/ttml">
          <head><metadata>
            <amll:meta key="customDirtyKey" value="\(hugeCustomValue)"/>
          </metadata></head>
          <body><div>
        """
        // 制造 > 10,500 个物理换行，但仅有 5 个 <p> 歌词行。
        for index in 0..<5 {
            xml.append("\n<p begin=\"\(index * 2)\" end=\"\(index * 2 + 1)\">")
            xml.append(String(repeating: "\n", count: 2_100))
            xml.append("第\(index + 1)句测试歌词</p>\n")
        }
        xml.append("</div></body></tt>")

        let result = try LyricFixture.parse(
            xml,
            filename: "many-newlines.ttml",
            options: LyricParseOptions(maxLines: 100, richFormatOriginalTextMaxBytes: 1_024)
        )
        #expect(result.isImportable)
        #expect(result.document.lines.count == 5)
        // 超过 richFormatOriginalTextMaxBytes 时 originalText 自动置 nil
        #expect(result.document.originalText == nil)
        #expect(result.diagnostics.contains { $0.code == .metadataValueTruncated })
        let storedMeta = try #require(result.document.metadata["customDirtyKey"]?.first)
        #expect(storedMeta.utf8.count <= 1_024)
    }
}

extension TTMLParserTests {

    @Test("背景和声支持全半角混配外层括号剥离并精确平移 wordSpans，拒绝非整体包裹括号误剥离")
    func backgroundMixedWidthParenthesesStrippedSafely() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p begin="1.0s" end="4.0s">
              <span begin="1.0s" end="2.0s">微光</span>
              <span ttm:role="x-bg">
                <span begin="2.0s" end="3.0s">(星光</span><span begin="3.0s" end="4.0s">回响）</span>
              </span>
            </p>
            <p begin="5.0s" end="8.0s">
              <span begin="5.0s" end="6.0s">潮声</span>
              <span ttm:role="x-bg">
                （<span begin="6.0s" end="7.0s">轻声</span><span begin="7.0s" end="8.0s">应和</span>)
              </span>
            </p>
            <p begin="9.0s" end="12.0s">
              <span begin="9.0s" end="10.0s">晚风</span>
              <span ttm:role="x-bg">
                <span begin="10.0s" end="11.0s">(微风)</span> <span begin="11.0s" end="12.0s">（轻拂）</span>
              </span>
            </p>
          </div></body>
        </tt>
        """

        let result = try LyricFixture.parse(ttml, filename: "bg-mixed-parens.ttml")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
        #expect(result.document.lines.count == 6)

        // 半角开 + 全角闭：剥离括号且 UTF-16 wordSpans 零错位
        let bgHalfOpenFullClose = result.document.lines[1]
        #expect(bgHalfOpenFullClose.text == "星光回响")
        #expect(bgHalfOpenFullClose.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_000, endMs: 3_000),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 3_000, endMs: 4_000)
        ])

        // 全角开 + 半角闭：剥离括号且 UTF-16 wordSpans 零错位
        let bgFullOpenHalfClose = result.document.lines[3]
        #expect(bgFullOpenHalfClose.text == "轻声应和")
        #expect(bgFullOpenHalfClose.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 6_000, endMs: 7_000),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 7_000, endMs: 8_000)
        ])

        // 非整体包裹的多组括号（即使首尾恰好为开闭括号）绝不被误剥离
        let bgMultiPairs = result.document.lines[5]
        #expect(bgMultiPairs.text == "(微风) （轻拂）")
        #expect(bgMultiPairs.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 10_000, endMs: 11_000),
            LyricWordSpan(utf16Location: 5, utf16Length: 4, startMs: 11_000, endMs: 12_000)
        ])
    }
}
