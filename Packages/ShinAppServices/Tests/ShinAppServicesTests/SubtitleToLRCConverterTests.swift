import Foundation
import Testing
@testable import ShinAppServices

@Suite("SubtitleToLRCConverter")
struct SubtitleToLRCConverterTests {

    @Test("WebVTT 解析：支持元信息头、MM:SS 与 HH:MM:SS 时间轴、分钟超 59 及跳过 NOTE/STYLE/REGION")
    func webVTTParsingAndSkippedBlocks() {
        let vtt = """
        \u{FEFF}WEBVTT
        Kind: captions
        Language: ja

        STYLE
        ::cue {
          color: white;
        }

        REGION
        id:bottom
        width:50%

        NOTE 这是注释块
        不应被当成歌词

        cue-01
        00:01.200 --> 00:04.500 align:start position:10%
        晨风轻拂山谷

        01:02:03.450 --> 01:02:07.000
        星光落满归途
        """

        let result = SubtitleToLRCConverter.convert(vtt)
        #expect(result.lineCount == 2)
        #expect(result.lrcText == """
        [00:01.200]晨风轻拂山谷
        [62:03.450]星光落满归途
        """)
    }

    @Test("SRT 解析：支持逗号毫秒、CRLF 换行、纯序号行与缺失空行的连续块")
    func srtParsingWithCommaMillisAndCompactBlocks() {
        let srt = "1\r\n00:00:02,050 --> 00:00:05,100\r\n测试第一句\r\n第二小行\r\n2\r\n00:00:06,500 --> 00:00:09,000\r\n测试第二句\r\n"

        let result = SubtitleToLRCConverter.convert(srt)
        #expect(result.lineCount == 2)
        #expect(result.lrcText == """
        [00:02.050]测试第一句 第二小行
        [00:06.500]测试第二句
        """)
    }

    @Test("标签清理与 HTML 实体解码：移除内联标签和时间戳标签，防止实体二次解码并保留普通尖括号")
    func inlineTagsAndHTMLEntities() {
        let vtt = """
        WEBVTT

        00:05.000 --> 00:09.000
        <i><c.yellow>夜色</c></i><00:06.250>与&amp;风声 &lt;星海&gt; &quot;回响&quot; &#39;序曲&#39;&nbsp;完

        00:10.000 --> 00:12.000
        <v Narrator>节奏 1 < 2 且 &amp;lt; 不被二次解码</v>
        """

        let result = SubtitleToLRCConverter.convert(vtt)
        #expect(result.lineCount == 2)
        #expect(result.lrcText == """
        [00:05.000]夜色与&风声 <星海> "回响" '序曲' 完
        [00:10.000]节奏 1 < 2 且 &lt; 不被二次解码
        """)
    }

    @Test("相邻重复去重：去除连续相同滚动帧，保留非相邻复现副歌")
    func deduplicatesAdjacentIdenticalCuesOnly() {
        let vtt = """
        WEBVTT

        00:01.000 --> 00:02.000
        晴空下的回音

        00:02.000 --> 00:03.500
        <b>晴空下的回音</b>

        00:04.000 --> 00:06.000
        云影掠过屋檐

        00:08.000 --> 00:10.000
        晴空下的回音
        """

        let result = SubtitleToLRCConverter.convert(vtt)
        #expect(result.lineCount == 3)
        #expect(result.lrcText == """
        [00:01.000]晴空下的回音
        [00:04.000]云影掠过屋檐
        [00:08.000]晴空下的回音
        """)
    }

    @Test("首尾片段裁剪偏移：按原始区间过滤并平移起点，跨起点 cue 钳位到 0")
    func trimStartAndTrimEndOffset() {
        let vtt = """
        WEBVTT

        00:02.000 --> 00:10.000
        结束正好等于起点应滤除

        00:08.000 --> 00:12.500
        跨起点应保留并钳位为零

        00:15.250 --> 00:18.000
        区间内正常平移

        00:25.000 --> 00:28.000
        起点正好等于终点应滤除

        00:30.000 --> 00:32.000
        超出终点应滤除
        """

        let result = SubtitleToLRCConverter.convert(
            vtt,
            trimStartMs: 10_000,
            trimEndMs: 25_000
        )
        #expect(result.lineCount == 2)
        #expect(result.lrcText == """
        [00:00.000]跨起点应保留并钳位为零
        [00:05.250]区间内正常平移
        """)
    }

    @Test("parseTrimTimestampMs：支持秒数、mm:ss、hh:mm:ss 与小数秒，拒绝非法格式")
    func parseTrimTimestampMsCases() {
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("15") == 15_000)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("15.5") == 15_500)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("00:15") == 15_000)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("01:23.5") == 83_500)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("01:02:03.25") == 3_723_250)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("  02:00.125 ") == 120_125)

        #expect(SubtitleToLRCConverter.parseTrimTimestampMs(nil) == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("   ") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("-00:10") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("00:60") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("01:60:00") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("abc") == nil)
        #expect(SubtitleToLRCConverter.parseTrimTimestampMs("01:02:03:04") == nil)
    }

    @Test("空字幕、仅注释块或无有效 cue 时返回空结果")
    func emptyAndMalformedSubtitles() {
        #expect(SubtitleToLRCConverter.convert("") == SubtitleConversionResult(lrcText: "", lineCount: 0))
        #expect(SubtitleToLRCConverter.convert("WEBVTT\n\nNOTE 只有注释") == SubtitleConversionResult(lrcText: "", lineCount: 0))
        #expect(SubtitleToLRCConverter.convert("1\n不是时间轴\n杂项文本") == SubtitleConversionResult(lrcText: "", lineCount: 0))
        #expect(
            SubtitleToLRCConverter.convert("WEBVTT\n\n00:01.000 --> 00:02.000\n<i>   </i>")
                == SubtitleConversionResult(lrcText: "", lineCount: 0)
        )
    }

    @Test("防御性边界：倒置或空裁剪区间直接返回空结果；过滤 NUL 实体码点不产生空字符")
    func defensiveBoundsForTrimRangeAndNullEntities() {
        let vtt = """
        WEBVTT

        00:05.000 --> 00:20.000
        跨区间测试句
        """
        #expect(
            SubtitleToLRCConverter.convert(vtt, trimStartMs: 10_000, trimEndMs: 10_000)
                == SubtitleConversionResult(lrcText: "", lineCount: 0)
        )
        #expect(
            SubtitleToLRCConverter.convert(vtt, trimStartMs: 15_000, trimEndMs: 10_000)
                == SubtitleConversionResult(lrcText: "", lineCount: 0)
        )

        let nulEntityVTT = """
        WEBVTT

        00:01.000 --> 00:03.000
        安全&#0;文本&#x0;与&#x00;过滤&#x21;
        """
        let result = SubtitleToLRCConverter.convert(nulEntityVTT)
        #expect(result.lineCount == 1)
        #expect(!result.lrcText.unicodeScalars.contains { $0.value == 0 })
        #expect(result.lrcText == "[00:01.000]安全&#0;文本&#x0;与&#x00;过滤!")
    }
}
