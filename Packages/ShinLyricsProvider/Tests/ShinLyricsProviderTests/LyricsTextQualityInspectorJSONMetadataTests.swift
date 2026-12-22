import Foundation
import Testing
@testable import ShinLyricsProvider

// 网易云 LRC 内嵌 JSON 制作人行防泄漏与演职员署名预览回退测试（全部使用原创虚构文本）。

@Suite("LyricsTextInspectorJSONMetadata")
struct LyricsTextInspectorJSONMetadataTests {

    @Test("LRC 内嵌网易云 JSON 制作人行与署名行：清洗、预览、悬停预览均不泄漏原始 JSON 且优先展示正文")
    func lrcSkipsNeteaseJSONMetadataAndPrioritizesBodyInPreview() {
        let rawLRC = """
        {"t":0,"c":[{"tx":"作曲: "},{"tx":"白川夏"}]}
        {"t":500,"c":[{"tx":"作词: "},{"tx":"青木春"}]}
        [00:00.80]{"t":800,"c":[{"tx":"编曲: "},{"tx":"森田秋"}]}
        [00:01.00]作词：青木春
        [00:02.00]作曲：白川夏
        [00:03.00]编曲：森田秋
        [00:05.00]纸舟穿过晨雾河湾
        [00:09.00]风铃轻响在窗台边
        [00:13.00]微光落在安静木桥
        """

        let cleaned = LyricsTextQualityInspector.extractCleanedLines(from: rawLRC)
        #expect(cleaned == [
            "作词：青木春",
            "作曲：白川夏",
            "编曲：森田秋",
            "纸舟穿过晨雾河湾",
            "风铃轻响在窗台边",
            "微光落在安静木桥"
        ])
        #expect(cleaned.allSatisfy { !$0.contains("{") && !$0.contains("\"tx\"") })

        let preview = LyricsTextQualityInspector.previewText(from: rawLRC)
        let tooltip = LyricsTextQualityInspector.tooltipPreviewText(from: rawLRC)
        #expect(preview == "纸舟穿过晨雾河湾 / 风铃轻响在窗台边")
        #expect(tooltip == "纸舟穿过晨雾河湾\n风铃轻响在窗台边\n微光落在安静木桥")

        let inspection = LyricsTextQualityInspector.inspect(
            syncedLyrics: rawLRC,
            plainLyrics: nil,
            format: .lrc
        )
        #expect(!inspection.isSuspectedRomajiLyrics)
        #expect(inspection.preview == "纸舟穿过晨雾河湾 / 风铃轻响在窗台边")
        #expect(inspection.tooltipPreview == "纸舟穿过晨雾河湾\n风铃轻响在窗台边\n微光落在安静木桥")
    }

    @Test("含网易云 JSON 制作人行的日语罗马音 LRC：跳过 JSON 行后仍准确识别疑似罗马音且预览无 JSON")
    func romajiLRCWithNeteaseJSONMetadataDetectedCleanly() {
        let rawRomajiLRC = """
        {"t":0,"c":[{"tx":"作曲: "},{"tx":"白川夏"}]}
        {"t":400,"c":[{"tx":"作词: "},{"tx":"青木春"}]}
        [00:01.00]作词：青木春
        [00:02.00]作曲：白川夏
        [00:05.00]Kimi no koto zutto omotte iru
        [00:09.00]Yoru no sora ni kaze ga fuku
        [00:13.00]Namida wa mou misenai kara
        """

        let inspection = LyricsTextQualityInspector.inspect(
            syncedLyrics: rawRomajiLRC,
            plainLyrics: nil,
            format: .lrc
        )
        #expect(inspection.isSuspectedRomajiLyrics)
        #expect(LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(rawRomajiLRC, format: .lrc))
        #expect(inspection.preview == "Kimi no koto zutto omotte iru / Yoru no sora ni kaze ga fuku")
        #expect(inspection.preview?.contains("{") == false)
        #expect(inspection.tooltipPreview?.contains("\"tx\"") == false)
    }

    @Test("全文仅含演职员署名行时回退保留预览，仅含 JSON 制作人行时视为空并允许回退纯文本")
    func creditOnlyFallbackAndJSONOnlyEmptyBehavior() {
        let creditsOnly = """
        {"t":0,"c":[{"tx":"制作人: "},{"tx":"高桥冬"}]}
        [00:01.00]作词：青木春
        [00:02.00]作曲：白川夏
        """
        #expect(LyricsTextQualityInspector.previewText(from: creditsOnly) == "作词：青木春 / 作曲：白川夏")
        #expect(LyricsTextQualityInspector.tooltipPreviewText(from: creditsOnly) == "作词：青木春\n作曲：白川夏")

        let jsonOnly = """
        {"t":0,"c":[{"tx":"作词: "},{"tx":"青木春"}]}
        {"t":500,"c":[{"tx":"作曲: "},{"tx":"白川夏"}]}
        """
        #expect(LyricsTextQualityInspector.extractCleanedLines(from: jsonOnly, format: .lrc).isEmpty)
        #expect(LyricsTextQualityInspector.inspect(syncedLyrics: jsonOnly, plainLyrics: nil, format: .lrc) == .empty)

        let withPlainFallback = LyricsTextQualityInspector.inspect(
            syncedLyrics: jsonOnly,
            plainLyrics: "清晨微风穿过纸窗\n港湾灯塔静静发亮",
            format: .lrc
        )
        #expect(withPlainFallback.preview == "清晨微风穿过纸窗 / 港湾灯塔静静发亮")
    }
}
