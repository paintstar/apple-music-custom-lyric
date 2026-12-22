import Foundation
import ShinAppleKit
import Testing
@testable import ShinLyricsEngine

/// `effectiveTimeMs` 偏移唯一公式、`withUserDelayMs` 零烘焙与 `wordProgresses` 逐字进度单测。
/// 全部测试文本均为原创虚构内容。
@Suite("逐字进度与零烘焙偏移")
struct WordProgressTests {

    @Test("effectiveTimeMs 唯一定义点与 effectiveStartMs 转发及偏移查询一致")
    func effectiveTimeFormulaAndHelperQueries() throws {
        let timedId = UUID()
        let plainId = UUID()
        let untimedId = UUID()
        let emptySpanId = UUID()
        let spans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 10_000, endMs: 10_400),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 10_400, endMs: 11_000)
        ]
        let doc = LyricDocument(
            sourceFormat: .ttml,
            sourceOffsetMs: 200,
            lines: [
                LyricLine(id: timedId, startMs: 10_000, text: "微风拂面", endMs: 11_000, wordSpans: spans),
                LyricLine(id: plainId, startMs: 12_000, text: "星河入梦"),
                LyricLine(id: emptySpanId, startMs: 13_000, text: "空片归一", endMs: 14_000, wordSpans: []),
                LyricLine(id: untimedId, startMs: nil, text: "未打轴行")
            ]
        )

        #expect(LyricsTimelineIndex.effectiveTimeMs(rawMs: 10_000, sourceOffsetMs: 200, userDelayMs: 500) == 10_300)
        #expect(
            LyricsTimelineIndex.effectiveStartMs(lineStartMs: 10_000, sourceOffsetMs: 200, userDelayMs: 500)
                == LyricsTimelineIndex.effectiveTimeMs(rawMs: 10_000, sourceOffsetMs: 200, userDelayMs: 500)
        )

        let index = LyricsTimelineIndex(document: doc, userDelayMs: 500)
        #expect(index.hasAnyWordSpans)
        #expect(index.hasWordSpans(forLineId: timedId))
        #expect(!index.hasWordSpans(forLineId: plainId))
        #expect(!index.hasWordSpans(forLineId: emptySpanId))
        #expect(!index.hasWordSpans(forLineId: untimedId))
        #expect(!index.hasWordSpans(forLineId: UUID()))

        #expect(index.effectiveStartMs(forLineId: timedId) == 10_300)
        #expect(index.effectiveEndMs(forLineId: timedId) == 11_300)
        #expect(index.effectiveEndMs(forLineId: plainId) == nil)
        #expect(index.effectiveEndMs(forLineId: untimedId) == nil)
        #expect(index.effectiveEndMs(forLineId: UUID()) == nil)

        // 仅含空 wordSpans 的文档视作无逐字时间片
        let noSpanDoc = LyricDocument(
            sourceFormat: .lrc,
            lines: [LyricLine(startMs: 1_000, text: "纯行级测试", wordSpans: [])]
        )
        #expect(!LyricsTimelineIndex(document: noSpanDoc, userDelayMs: 0).hasAnyWordSpans)
    }

    @Test("withUserDelayMs 多次调整对行终点与逐字时间片零烘焙、无累计漂移")
    func repeatedDelayAdjustmentsDoNotBakeWordSpans() throws {
        let lineId = UUID()
        let spans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_000, endMs: 2_500),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 2_500, endMs: 3_500)
        ]
        let doc = LyricDocument(
            sourceFormat: .qrc,
            sourceOffsetMs: 100,
            lines: [LyricLine(id: lineId, startMs: 2_000, text: "晨雾轻散", endMs: 3_500, wordSpans: spans)]
        )

        var index = LyricsTimelineIndex(document: doc, userDelayMs: 0)
        let delays: [Int64] = [0, 300, 750, 750, -400, 150, 0]
        for delay in delays {
            index = index.withUserDelayMs(delay)
            let shift = delay - 100
            #expect(index.effectiveStartMs(forLineId: lineId) == 2_000 + shift)
            #expect(index.effectiveEndMs(forLineId: lineId) == 3_500 + shift)

            // 采样第一词正中时刻：raw 2_250 -> playback = 2_250 + shift
            let midpointPlayback = 2_250 + shift
            let progresses = try #require(index.wordProgresses(forLineId: lineId, playbackMs: midpointPlayback))
            #expect(progresses.count == 2)
            #expect(progresses[0].effectiveStartMs == 2_000 + shift)
            #expect(progresses[0].effectiveEndMs == 2_500 + shift)
            #expect(abs(progresses[0].progress - 0.5) < 1e-9)
            #expect(progresses[0].isActive && !progresses[0].isCompleted)
            #expect(progresses[1].effectiveStartMs == 2_500 + shift)
            #expect(progresses[1].effectiveEndMs == 3_500 + shift)
            #expect(progresses[1].progress == 0.0)
            #expect(!progresses[1].isActive && !progresses[1].isCompleted)
        }

        // 原文档保持原样，未发生烘焙
        #expect(doc.lines[0].startMs == 2_000)
        #expect(doc.lines[0].endMs == 3_500)
        #expect(doc.lines[0].wordSpans == spans)
    }

    @Test("wordProgresses 覆盖零时长标点、延音微重叠、负有效起点与非法输入")
    func wordProgressesCoversZeroDurationOverlapOffsetsAndInvalidInputs() throws {
        let lineId = UUID()
        let plainId = UUID()
        let spans = [
            // 词 0 与词 1 在 [1_400, 1_600] 存在延音微重叠
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_600),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_400, endMs: 2_000),
            // 零时长标点（startMs == endMs）
            LyricWordSpan(utf16Location: 4, utf16Length: 1, startMs: 2_000, endMs: 2_000)
        ]
        let doc = LyricDocument(
            sourceFormat: .krc,
            sourceOffsetMs: 0,
            lines: [
                LyricLine(id: lineId, startMs: 1_000, text: "纸船远去。", endMs: 2_000, wordSpans: spans),
                LyricLine(id: plainId, startMs: 3_000, text: "普通行无逐字")
            ]
        )
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 非法或缺失输入一律返回 nil
        #expect(index.wordProgresses(forLineId: lineId, playbackMs: nil) == nil)
        #expect(index.wordProgresses(forLineId: lineId, playbackMs: -1) == nil)
        #expect(index.wordProgresses(forLineId: plainId, playbackMs: 3_000) == nil)
        #expect(index.wordProgresses(forLineId: UUID(), playbackMs: 1_500) == nil)

        // 延音微重叠中点 1_500：词 0 进度 500/600、词 1 进度 100/600、标点未开始 0.0
        let overlap = try #require(index.wordProgresses(forLineId: lineId, playbackMs: 1_500))
        #expect(abs(overlap[0].progress - (500.0 / 600.0)) < 1e-9)
        #expect(overlap[0].isActive && !overlap[0].isCompleted)
        #expect(abs(overlap[1].progress - (100.0 / 600.0)) < 1e-9)
        #expect(overlap[1].isActive && !overlap[1].isCompleted)
        #expect(overlap[2].progress == 0.0)
        #expect(!overlap[2].isActive && !overlap[2].isCompleted)

        // 零时长标点边界：1_999 为 0.0，2_000 立即跃迁为 1.0（isCompleted == true, isActive == false）
        let beforePunct = try #require(index.wordProgresses(forLineId: lineId, playbackMs: 1_999))
        #expect(beforePunct[2].progress == 0.0)
        let atPunct = try #require(index.wordProgresses(forLineId: lineId, playbackMs: 2_000))
        #expect(atPunct[0].isCompleted && atPunct[1].isCompleted && atPunct[2].isCompleted)
        #expect(!atPunct[2].isActive)
        #expect(atPunct[2].progress == 1.0)

        // 正负偏移与负有效起点（sourceOffset=1_200, userDelay=-100 -> shift=-1_300）
        // 词 0 有效区间 [-300, 300]，playbackMs=0 恰好位于正中 -> 0.5
        let shiftedDoc = LyricDocument(
            sourceFormat: .krc,
            sourceOffsetMs: 1_200,
            lines: doc.lines
        )
        let shiftedIndex = LyricsTimelineIndex(document: shiftedDoc, userDelayMs: -100)
        let atZero = try #require(shiftedIndex.wordProgresses(forLineId: lineId, playbackMs: 0))
        #expect(atZero[0].effectiveStartMs == -300)
        #expect(atZero[0].effectiveEndMs == 300)
        #expect(abs(atZero[0].progress - 0.5) < 1e-9)
        #expect(atZero[0].isActive)
    }

    @Test("LyricsWordProgress 构造严格夹紧 progress 至 0...1（含 NaN 与越界值）")
    func wordProgressClampsValues() {
        let low = LyricsWordProgress(utf16Location: 0, utf16Length: 1, effectiveStartMs: 0, effectiveEndMs: 100, progress: -0.25)
        #expect(low.progress == 0.0 && !low.isActive && !low.isCompleted)

        let high = LyricsWordProgress(utf16Location: 0, utf16Length: 1, effectiveStartMs: 0, effectiveEndMs: 100, progress: 1.75)
        #expect(high.progress == 1.0 && !high.isActive && high.isCompleted)

        let nan = LyricsWordProgress(utf16Location: 0, utf16Length: 1, effectiveStartMs: 0, effectiveEndMs: 100, progress: .nan)
        #expect(nan.progress == 0.0 && !nan.isActive && !nan.isCompleted)

        let inf = LyricsWordProgress(utf16Location: 0, utf16Length: 1, effectiveStartMs: 0, effectiveEndMs: 100, progress: .infinity)
        #expect(inf.progress == 1.0 && inf.isCompleted)
    }
}
