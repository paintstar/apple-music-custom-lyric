import Foundation
import Testing
@testable import ShinAppleKit

/// 明文 KRC 解析与加密二进制 `.krc` 前置拦截测试（全部为原创虚构歌词）。
@Suite("KRCParser 解析测试")
struct KRCParserTests {

    @Test("明文 KRC 逐字解析 + [offset:] 不烘焙 + [language:base64] 双语与音译")
    func plaintextKRCWithEmbeddedLanguage() throws {
        let languageJSON = """
        {
          "version": 1,
          "content": [
            {"type": 0, "language": 0, "lyricContent": [["a", "o", "i"], ["ka", "ze"]]},
            {"type": 1, "language": 0, "lyricContent": [["蓝色的夜空"], ["微风拂过"]]}
          ]
        }
        """
        let base64 = Data(languageJSON.utf8).base64EncodedString()
        let krc = """
        [ti:夜航纸鹤]
        [ar:虚构歌手]
        [offset:250]
        [language:\(base64)]
        [1000,2000]<0,500,0>青<500,700,0>い<1200,800,0>空
        [4000,1500]<0,600,0>風<600,1200,0>🎵
        """

        let result = try LyricFixture.parse(krc, filename: "night-crane.krc")
        #expect(result.isImportable)
        #expect(result.document.sourceFormat == .krc)
        #expect(result.document.sourceOffsetMs == 250)
        #expect(result.document.metadata["ti"] == ["夜航纸鹤"])
        // 巨型 [language:...] 原始 Base64 不写入展示 metadata
        #expect(result.document.metadata["language"] == nil)
        #expect(LyricSchemaValidator.issues(in: result.document).isEmpty)

        #expect(result.document.lines.count == 2)
        let first = result.document.lines[0]
        #expect(first.startMs == 1_000)
        #expect(first.endMs == 3_000)
        #expect(first.text == "青い空")
        #expect(first.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: 1_500),
            LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 1_500, endMs: 2_200),
            LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 2_200, endMs: 3_000)
        ])
        #expect(first.translations["zh-Hans"] == Translation(text: "蓝色的夜空", source: .imported, needsReview: false))
        #expect(first.pronunciation == LinePronunciation(style: .romaji, text: "a o i", source: .imported()))

        // 第二行末词结束时间 4000+600+1200=5800 > 4000+1500=5500，应自动扩展 endMs 并报 warning
        let second = result.document.lines[1]
        #expect(second.startMs == 4_000)
        #expect(second.endMs == 5_800)
        #expect(second.text == "風🎵")
        #expect(second.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 4_000, endMs: 4_600),
            LyricWordSpan(utf16Location: 1, utf16Length: 2, startMs: 4_600, endMs: 5_800)
        ])
        #expect(second.translations["zh-Hans"]?.text == "微风拂过")
        #expect(second.pronunciation == LinePronunciation(style: .romaji, text: "ka ze", source: .imported()))
        #expect(result.diagnostics.contains { $0.code == .lineEndAdjustedToWordSpan && $0.severity == .warning })
    }

    @Test("KRC [language:...] Base64 损坏与行数不匹配均安全降级，不阻断原文导入")
    func corruptedAndMismatchedLanguageDegradesSafely() throws {
        let badBase64KRC = """
        [language:%%%not-valid-base64%%%]
        [1000,1000]<0,500,0>晨<500,500,0>光
        """
        let badResult = try LyricFixture.parse(badBase64KRC, filename: "bad-lang.krc")
        #expect(badResult.isImportable)
        #expect(badResult.document.lines.map(\.text) == ["晨光"])
        #expect(badResult.diagnostics.contains { $0.code == .embeddedLanguageInvalid && $0.severity == .warning })

        let mismatchedJSON = """
        {"version":1,"content":[{"type":1,"language":0,"lyricContent":[["第一句译文"]]}]}
        """
        let mismatchedKRC = """
        [language:\(Data(mismatchedJSON.utf8).base64EncodedString())]
        [1000,1000]<0,1000,0>第一句
        [2500,1000]<0,1000,0>第二句
        """
        let mismatchResult = try LyricFixture.parse(mismatchedKRC, filename: "mismatch.krc")
        #expect(mismatchResult.isImportable)
        #expect(mismatchResult.document.lines.count == 2)
        #expect(mismatchResult.document.lines[0].translations["zh-Hans"]?.text == "第一句译文")
        #expect(mismatchResult.document.lines[1].translations.isEmpty)
        #expect(
            mismatchResult.diagnostics.contains {
                $0.code == .embeddedLanguageLineCountMismatch && $0.severity == .warning
            }
        )
    }

    @Test("KRC 负行起点与 Int64 溢出报错；负词时长/偏移裁剪警告")
    func krcNegativeAndOverflowHandling() throws {
        let clampedKRC = "[2000,1000]<-100,-50,0>星<200,300,0>河\n"
        let clamped = try LyricFixture.parse(clampedKRC, filename: "clamp.krc")
        #expect(clamped.isImportable)
        #expect(clamped.document.lines[0].wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 2_000, endMs: 2_000),
            LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 2_200, endMs: 2_500)
        ])
        #expect(clamped.diagnostics.filter { $0.code == .negativeDurationClamped }.count == 2)

        let errorKRC = """
        [-500,1000]<0,500,0>非法负起点
        [99999999999999999999,1000]<0,500,0>溢出起点
        [1000,1000]<0,500,0>正常句
        """
        let errored = try LyricFixture.parse(errorKRC, filename: "error.krc")
        #expect(!errored.isImportable)
        #expect(errored.document.lines.map(\.text) == ["正常句"])
        #expect(errored.diagnostics.filter { $0.severity == .error }.count == 2)
    }

    @Test("加密二进制 .krc（krc1 魔数）在 UTF-8 解码前立即报错并给出清晰中文指引")
    func encryptedKRCBinaryInterceptedBeforeDecoding() {
        // krc1 魔数后故意拼非法 UTF-8 字节（0xFF, 0xFE, 0x80），证明在文本解码前已被拦截。
        let encryptedData = Data([0x6B, 0x72, 0x63, 0x31, 0xFF, 0xFE, 0x80, 0x01])
        #expect(throws: LyricParseError.unsupportedEncryptedFormat(formatName: "KRC")) {
            try LyricsParser.parse(encryptedData, filename: "encrypted.krc")
        }
        let error = LyricParseError.unsupportedEncryptedFormat(formatName: "KRC")
        let description = error.errorDescription ?? ""
        #expect(description.contains("加密二进制"))
        #expect(description.contains(".krc"))
        #expect(description.contains("明文 KRC"))
        #expect(description.contains("TTML"))
        #expect(description.contains("增强型 LRC"))
    }

    @Test("KRC 体积超过 richFormatOriginalTextMaxBytes 时 originalText 置 nil")
    func richFormatOriginalTextCappedForKRC() throws {
        let krc = "[1000,1000]<0,500,0>纸<500,500,0>船\n"
        let smallLimit = try LyricFixture.parse(
            krc,
            filename: "small-cap.krc",
            options: LyricParseOptions(richFormatOriginalTextMaxBytes: 10)
        )
        #expect(smallLimit.document.sourceFormat == .krc)
        #expect(smallLimit.document.originalText == nil)

        let generousLimit = try LyricFixture.parse(
            krc,
            filename: "large-cap.krc",
            options: LyricParseOptions(richFormatOriginalTextMaxBytes: 1_024)
        )
        #expect(generousLimit.document.originalText == krc)
    }
}
