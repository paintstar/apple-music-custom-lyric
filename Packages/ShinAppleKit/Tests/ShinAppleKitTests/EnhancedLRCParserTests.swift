import Foundation
import Testing
@testable import ShinAppleKit

/// 增强型 LRC（Enhanced LRC）与富格式解析限制测试（原创虚构歌词）。
@Suite("EnhancedLRC 与富格式限制")
struct EnhancedLRCParserTests {

    @Test("行内 <mm:ss.ff> 产出 wordSpans，行尾闭合标签提供 endMs，无闭合标签时 endMs 为 nil")
    func inlineWordTagsAndClosingEndMs() throws {
        let lrc = """
        [ti:星河站台]
        [00:01.00]<00:01.00>星光 <00:01.50>纸船<00:02.25>
        [00:03.00]微风 <00:03.400>吹过 <00:04>海港
        """
        let result = try LyricFixture.parse(lrc, filename: "platform.lrc")
        #expect(result.isImportable)
        #expect(result.diagnostics.isEmpty)
        #expect(result.document.sourceFormat == .lrc)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        let first = result.document.lines[0]
        #expect(first.startMs == 1_000)
        #expect(first.endMs == 2_250)
        #expect(first.text == "星光 纸船")
        #expect(first.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 1_000, endMs: 1_500),
            LyricWordSpan(utf16Location: 3, utf16Length: 2, startMs: 1_500, endMs: 2_250)
        ])

        let second = result.document.lines[1]
        #expect(second.startMs == 3_000)
        #expect(second.endMs == nil)
        #expect(second.text == "微风 吹过 海港")
        #expect(second.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 3_000, endMs: 3_400),
            LyricWordSpan(utf16Location: 3, utf16Length: 3, startMs: 3_400, endMs: 4_000),
            LyricWordSpan(utf16Location: 6, utf16Length: 2, startMs: 4_000, endMs: 4_000)
        ])
    }

    @Test("不合法或非时间戳的 <...>（如 <Chorus>、表情、<00:99.00>）保留在正文文本中")
    func nonTimestampAngleBracketsPreservedLiterally() throws {
        let lrc = """
        [00:01.00]<Chorus> <^_^> <3 星光
        [00:05.00]<00:05.00>灯火 <00:99.00> <00:05.50>依旧<00:06.00>
        """
        let result = try LyricFixture.parse(lrc, filename: "literal-angles.lrc")
        #expect(result.isImportable)
        #expect(result.document.lines[0].text == "<Chorus> <^_^> <3 星光")
        #expect(result.document.lines[0].wordSpans == nil)

        let second = result.document.lines[1]
        #expect(second.text == "灯火 <00:99.00> 依旧")
        #expect(second.endMs == 6_000)
        #expect(second.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 14, startMs: 5_000, endMs: 5_500),
            LyricWordSpan(utf16Location: 14, utf16Length: 2, startMs: 5_500, endMs: 6_000)
        ])
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)
    }

    @Test("单行多行首时间戳展开：合法相对平移保留逐字时间；冲突时安全降级为行级时间并警告")
    func multiLeadingTimestampsExpansion() throws {
        // 合法相对平移：+30,000ms
        let shiftedLRC = "[00:10.00][00:40.00]<00:10.00>啦 <00:10.50>啦<00:11.00>\n"
        let shifted = try LyricFixture.parse(shiftedLRC, filename: "repeat.lrc")
        #expect(shifted.isImportable)
        #expect(shifted.diagnostics.isEmpty)
        #expect(shifted.document.lines.count == 2)
        #expect(shifted.document.lines[0].id != shifted.document.lines[1].id)
        #expect(shifted.document.lines[0].startMs == 10_000)
        #expect(shifted.document.lines[0].endMs == 11_000)
        #expect(shifted.document.lines[1].startMs == 40_000)
        #expect(shifted.document.lines[1].endMs == 41_000)
        #expect(shifted.document.lines[1].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 40_000, endMs: 40_500),
            LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 40_500, endMs: 41_000)
        ])
        #expect(LyricSchemaValidator.issues(in: shifted.document).isEmpty)

        // 冲突场景：行内词 00:09.50 早于锚点 00:10.00，平移到 00:00.20 会得到 -300ms → 降级为行级时间
        let conflictLRC = "[00:10.00][00:00.20]<00:09.50>早 <00:10.50>词<00:11.00>\n"
        let conflict = try LyricFixture.parse(conflictLRC, filename: "conflict.lrc")
        #expect(conflict.isImportable)
        #expect(conflict.diagnostics.contains { $0.code == .wordSpansDroppedOnMultiTimestamp })
        #expect(LyricSchemaValidator.issues(in: conflict.document).isEmpty)
        let degraded = try #require(conflict.document.lines.first { $0.startMs == 200 })
        #expect(degraded.text == "早 词")
        #expect(degraded.wordSpans == nil)
        #expect(degraded.endMs == nil)
    }

    @Test("LyricParseOptions 新增默认限制与 wordSpans 超限拦截")
    func parseOptionsDefaultsAndWordSpanLimit() {
        let defaults = LyricParseOptions()
        #expect(defaults.maxWordSpansPerLine == 1_000)
        #expect(defaults.maxTotalWordSpans == 50_000)
        #expect(defaults.richFormatOriginalTextMaxBytes == 65_536)

        let lrc = "[00:01.00]<00:01.00>甲<00:01.10>乙<00:01.20>丙<00:01.30>\n"
        #expect(throws: LyricParseError.tooManyWordSpans(limit: 2, actual: 3)) {
            try LyricFixture.parse(lrc, options: LyricParseOptions(maxWordSpansPerLine: 2))
        }
    }
}
