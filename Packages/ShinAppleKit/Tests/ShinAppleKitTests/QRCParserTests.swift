import Foundation
import Testing
@testable import ShinAppleKit

/// 明文 QRC 解析测试：XML 外壳裸换行、字面圆括号保护、绝对词时间与 LRC 自动回退（原创虚构歌词）。
@Suite("QRCParser 解析测试")
struct QRCParserTests {

    @Test("QRC XML 外壳保留属性裸换行与 XML 实体反转义，字面括号不受破坏，词时间为绝对毫秒")
    func xmlWrappedQRCWithBareNewlinesAndLiteralParens() throws {
        let qrcXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <QrcInfos>
          <QrcHeadInfo SaveTime="100" Version="100"/>
          <LyricInfo LyricCount="1">
            <Lyric_1 LyricType="1" LyricContent="[ti:晴空 &amp; 纸船]
        [offset:-150]
        [1000,2000]Hello (live)(1200,300) &quot;world&quot;(1500,400)&#10;[4000,1000](Chorus)(4000,500) &amp;lt;tag&amp;gt;(4500,500)
        [6000,1200]"/>
          </LyricInfo>
        </QrcInfos>
        """

        let result = try LyricFixture.parse(qrcXML, filename: "harbor.qrc")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(result.document.sourceFormat == .qrc)
        #expect(result.document.sourceOffsetMs == -150)
        #expect(result.document.metadata["ti"] == ["晴空 & 纸船"])
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        #expect(result.document.lines.count == 3)

        // 第一行：绝对词时间（1200、1500），绝不叠加 lineStartMs（1000）
        let line1 = result.document.lines[0]
        #expect(line1.startMs == 1_000)
        #expect(line1.endMs == 3_000)
        #expect(line1.text == "Hello (live) \"world\"")
        #expect(line1.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 12, startMs: 1_200, endMs: 1_500),
            LyricWordSpan(utf16Location: 12, utf16Length: 8, startMs: 1_500, endMs: 1_900)
        ])

        // 第二行：(Chorus) 保留；&amp;lt; 单遍解码为 &lt;，不双重反转义
        let line2 = result.document.lines[1]
        #expect(line2.startMs == 4_000)
        #expect(line2.endMs == 5_000)
        #expect(line2.text == "(Chorus) &lt;tag&gt;")
        #expect(line2.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 8, startMs: 4_000, endMs: 4_500),
            LyricWordSpan(utf16Location: 8, utf16Length: 12, startMs: 4_500, endMs: 5_000)
        ])

        // 第三行：定时空白行保留且 wordSpans 为 nil
        let blankLine = result.document.lines[2]
        #expect(blankLine.startMs == 6_000)
        #expect(blankLine.endMs == 7_200)
        #expect(blankLine.text.isEmpty)
        #expect(blankLine.wordSpans == nil)
    }

    @Test("裸 QRC 文本（无 XML 外壳）正确识别与解析，支持空白与负时长裁剪")
    func bareQRCTextParsing() throws {
        let bareQRC = """
        [ti:夏夜钟楼]
        [2000,1000]星( 2000 , 400 )光(2400,-100)
        [4000,1500]钟(4000,1000)声(5000,800)
        """
        let result = try LyricFixture.parse(bareQRC, filename: "clocktower.txt")
        #expect(result.isImportable)
        #expect(result.document.sourceFormat == .qrc)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        #expect(result.document.lines[0].text == "星光")
        #expect(result.document.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 2_000, endMs: 2_400),
            LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 2_400, endMs: 2_400)
        ])
        // 第二行末词结束 5800 > 4000 + 1500 = 5500，应自动扩展 endMs
        #expect(result.document.lines[1].endMs == 5_800)
        #expect(result.diagnostics.contains { $0.code == .negativeDurationClamped })
        #expect(result.diagnostics.contains { $0.code == .lineEndAdjustedToWordSpan })
    }

    @Test("QRC XML 内装标准 LRC 时自动回退走 LRC 解析器")
    func qrcXMLContainingStandardLRCFallsBackToLRC() throws {
        let lrcInsideQRCXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <QrcInfos>
          <LyricInfo LyricCount="1">
            <Lyric_1 LyricType="1" LyricContent="[ti:回退测试曲]&#10;[00:01.50]第一句虚构歌词&#10;[00:04.00]第二句虚构歌词"/>
          </LyricInfo>
        </QrcInfos>
        """
        let result = try LyricFixture.parse(lrcInsideQRCXML, filename: "fallback.qrc")
        #expect(result.isImportable)
        #expect(result.document.sourceFormat == .lrc)
        #expect(result.document.metadata["ti"] == ["回退测试曲"])
        #expect(result.document.lines.map(\.startMs) == [1_500, 4_000])
        #expect(result.document.lines.map(\.text) == ["第一句虚构歌词", "第二句虚构歌词"])
    }

    @Test("QRC XML 缺少或空 LyricContent 报 xmlParseError")
    func qrcXMLMissingLyricContentReportsError() throws {
        let emptyXML = "<QrcInfos><LyricInfo><Lyric_1 LyricType=\"1\" LyricContent=\"\"/></LyricInfo></QrcInfos>"
        let result = try LyricFixture.parse(emptyXML, filename: "empty.qrc")
        #expect(!result.isImportable)
        #expect(result.diagnostics.first?.code == .xmlParseError)
    }
}
