import Foundation
import ShinAppleKit
import Testing
@testable import ShinLyricsEngine

/// 显式 `endMs` 文档的时间轴查询与等待区间单测：
/// 重叠对唱/背景和声并发活跃、短换气防闪烁、长间奏清屏与 `.interlude` 语义、长尾奏清屏及混合文档。
/// 全部测试文本均为原创虚构内容。
@Suite("显式终点时间轴与重叠声部")
struct ExplicitEndTimelineTests {

    @Test("对唱重叠与主唱嵌套背景和声：并发活跃、保持来源顺序、和声结束不截断主唱")
    func overlappingDuetAndNestedHarmony() throws {
        // 故意让文档顺序与起始时间交错，检验返回严格遵守文档来源顺序
        let duetLine = LyricLine(startMs: 3_000, text: "副声部遥遥回应", endMs: 7_000, agentId: "v2")
        let mainLine = LyricLine(startMs: 1_000, text: "主声部长句铺展", endMs: 6_000, agentId: "v1")
        let bgLine = LyricLine(startMs: 2_000, text: "（轻声和声）", endMs: 4_000, agentId: "v1", isBackground: true)
        let doc = LyricDocument(sourceFormat: .ttml, lines: [duetLine, mainLine, bgLine])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        #expect(index.query(playbackMs: 999, durationMs: 20_000) == .noCurrentLine)

        // 1_000..1_999：仅主唱活跃
        let t1 = try #require(currentLines(of: index.query(playbackMs: 1_500, durationMs: 20_000)))
        #expect(t1.map(\.id) == [mainLine.id])
        #expect(t1[0].effectiveEndMs == 6_000)
        #expect(t1[0].agentId == "v1")
        #expect(!t1[0].isBackground)

        // 2_000..2_999：主唱 + 背景和声
        let t2 = try #require(currentLines(of: index.query(playbackMs: 2_500, durationMs: 20_000)))
        #expect(t2.map(\.id) == [mainLine.id, bgLine.id])
        #expect(t2[1].isBackground)

        // 3_000..3_999：三行并发，严格按文档来源顺序 [duetLine, mainLine, bgLine]
        let t3 = try #require(currentLines(of: index.query(playbackMs: 3_500, durationMs: 20_000)))
        #expect(t3.map(\.id) == [duetLine.id, mainLine.id, bgLine.id])
        #expect(t3[0].agentId == "v2")

        // 4_000..5_999：背景和声已结束，主唱与对唱继续保持活跃（和声绝不截断主唱）
        let t4 = try #require(currentLines(of: index.query(playbackMs: 4_500, durationMs: 20_000)))
        #expect(t4.map(\.id) == [duetLine.id, mainLine.id])

        // 6_000..6_999：主唱结束，仅对唱活跃
        let t6 = try #require(currentLines(of: index.query(playbackMs: 6_500, durationMs: 20_000)))
        #expect(t6.map(\.id) == [duetLine.id])

        // 嵌套重叠期不得产生虚假间奏等待槽
        #expect(index.waitingInterval(playbackMs: 4_500, durationMs: 20_000) == nil)
    }

    @Test("显式句间间隙：<3s 换气保持上一活跃行不闪烁，>=3s 间奏清屏且 kind == .interlude")
    func shortBreathHoldsPreviousAndLongInterludeClears() throws {
        let line1 = LyricLine(startMs: 1_000, text: "原创雨点落屋檐", endMs: 4_000)
        let bgInLine1 = LyricLine(startMs: 1_500, text: "（沙沙轻响）", endMs: 2_500, isBackground: true)
        // 与 line1 间隔 2_999ms（< 3_000ms），属于正常换气间隙
        let line2 = LyricLine(startMs: 6_999, text: "原创风声过长街", endMs: 10_000)
        // 与 line2 间隔恰好 3_000ms（>= 3_000ms），进入显式间奏清屏与等待圆点
        let line3 = LyricLine(startMs: 13_000, text: "原创灯火照归舟", endMs: 16_000)

        let doc = LyricDocument(sourceFormat: .ttml, lines: [line1, bgInLine1, line2, line3])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 4_000..6_998：短换气不闪烁，且回持最后结束的主唱行 line1（而非更早结束的 bgInLine1）
        for sample: Int64 in [4_000, 5_500, 6_998] {
            let held = try #require(currentLines(of: index.query(playbackMs: sample, durationMs: 30_000)))
            #expect(held.map(\.id) == [line1.id], "playback=\(sample)")
        }
        // 短换气仍可查询到等待区间，但 shouldShowIndicator == false 且不进入 indicatorIntervals
        let shortWait = try #require(index.waitingInterval(playbackMs: 4_500, durationMs: 30_000))
        #expect(shortWait.startMs == 4_000 && shortWait.endMs == 6_999)
        #expect(shortWait.nextLineId == line2.id && shortWait.anchorLineId == nil)
        #expect(shortWait.kind == .interlude && !shortWait.shouldShowIndicator)

        // 10_000..12_999：>= 3_000ms 显式间奏，query 返回 .cleared，waitingInterval 为 .interlude 且显示圆点
        for sample: Int64 in [10_000, 11_500, 12_999] {
            let boundary = try #require(clearedBoundary(of: index.query(playbackMs: sample, durationMs: 30_000)))
            #expect(boundary == LyricsTimelineClearBoundary(startMs: 10_000, lineIds: []))
        }
        let longWait = try #require(index.waitingInterval(playbackMs: 10_000, durationMs: 30_000))
        #expect(longWait == LyricsWaitingInterval(
            startMs: 10_000, endMs: 13_000, nextLineId: line3.id, anchorLineId: nil, kind: .interlude
        ))
        #expect(longWait.shouldShowIndicator)
        #expect(index.indicatorIntervals == [longWait])

        // 曲首前奏（0..<1_000）kind 显式为 .prelude 且 anchorLineId == nil
        let prelude = try #require(index.waitingInterval(playbackMs: 0, durationMs: 30_000))
        #expect(prelude == LyricsWaitingInterval(
            startMs: 0, endMs: 1_000, nextLineId: line1.id, anchorLineId: nil, kind: .prelude
        ))
        #expect(!prelude.shouldShowIndicator)
    }

    @Test("多行同时结束且短换气时一起保持，避免双声部回退抖动")
    func simultaneousEndingLinesHeldTogetherInShortGap() throws {
        let voiceA = LyricLine(startMs: 1_000, text: "齐唱声部甲", endMs: 5_000, agentId: "v1")
        let voiceB = LyricLine(startMs: 2_000, text: "齐唱声部乙", endMs: 5_000, agentId: "v2")
        let nextLine = LyricLine(startMs: 6_500, text: "下一段旋律", endMs: 9_000, agentId: "v1")
        let doc = LyricDocument(sourceFormat: .ttml, lines: [voiceA, voiceB, nextLine])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        let held = try #require(currentLines(of: index.query(playbackMs: 5_800, durationMs: 15_000)))
        #expect(held.map(\.id) == [voiceA.id, voiceB.id])
    }

    @Test("末句显式 endMs 后的长尾奏清屏，且 playbackMs >= durationMs 仍返回 .noCurrentLine")
    func outroClearsAfterLastExplicitEndAndRespectsDuration() throws {
        let line1 = LyricLine(startMs: 1_000, text: "开篇原创句", endMs: 4_000)
        let lastLine = LyricLine(startMs: 5_000, text: "收尾原创句", endMs: 8_000)
        let doc = LyricDocument(sourceFormat: .qrc, lines: [line1, lastLine])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        #expect(try #require(currentLines(of: index.query(playbackMs: 7_999, durationMs: 20_000))).map(\.id) == [lastLine.id])

        // 超过末句显式终点：durationMs 已知与未知均返回 .cleared，且尾奏无 waitingInterval
        let outroWithDuration = try #require(clearedBoundary(of: index.query(playbackMs: 8_000, durationMs: 20_000)))
        #expect(outroWithDuration == LyricsTimelineClearBoundary(startMs: 8_000, lineIds: []))
        let outroWithoutDuration = try #require(clearedBoundary(of: index.query(playbackMs: 60_000, durationMs: nil)))
        #expect(outroWithoutDuration == LyricsTimelineClearBoundary(startMs: 8_000, lineIds: []))
        #expect(index.waitingInterval(playbackMs: 12_000, durationMs: 20_000) == nil)

        // 到达或越过 durationMs 返回 .noCurrentLine
        #expect(index.query(playbackMs: 20_000, durationMs: 20_000) == .noCurrentLine)
        #expect(index.query(playbackMs: 20_001, durationMs: 20_000) == .noCurrentLine)
    }

    @Test("混合文档（显式 endMs + 无 endMs 行 + LRC 空白清屏行）语义互不干扰")
    func hybridDocumentRespectsBlankAnchorsAndOpenEndedLines() throws {
        let openLine = LyricLine(startMs: 1_000, text: "传统无终点句")
        let timedLine = LyricLine(startMs: 10_000, text: "增强有终点句", endMs: 13_000)
        let blankLine = LyricLine(startMs: 13_500, text: " ")
        let finalLine = LyricLine(startMs: 18_000, text: "空白后一句", endMs: 21_000)
        let doc = LyricDocument(sourceFormat: .lrc, lines: [openLine, timedLine, blankLine, finalLine])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 无终点行 openLine 延续到 10_000，不推测间奏
        #expect(try #require(currentLines(of: index.query(playbackMs: 8_000, durationMs: 30_000))).map(\.id) == [openLine.id])
        #expect(index.waitingInterval(playbackMs: 8_000, durationMs: 30_000) == nil)

        // blankLine 锚定了 13_500..18_000 间奏，不重复生成未锚定间奏
        let anchoredInterlude = try #require(index.waitingInterval(playbackMs: 14_000, durationMs: 30_000))
        #expect(anchoredInterlude == LyricsWaitingInterval(
            startMs: 13_500, endMs: 18_000, nextLineId: finalLine.id, anchorLineId: blankLine.id, kind: .interlude
        ))
        #expect(index.indicatorIntervals == [anchoredInterlude])

        let blankCleared = try #require(clearedBoundary(of: index.query(playbackMs: 14_000, durationMs: 30_000)))
        #expect(blankCleared == LyricsTimelineClearBoundary(startMs: 13_500, lineIds: [blankLine.id]))
    }

    @Test("LyricsWaitingInterval.init 缺省 kind 向后兼容推断规则")
    func waitingIntervalInitDefaultKindCompatibility() {
        let nextId = UUID()
        let anchorId = UUID()
        let inferredPrelude = LyricsWaitingInterval(startMs: 0, endMs: 4_000, nextLineId: nextId, anchorLineId: nil)
        #expect(inferredPrelude.kind == .prelude)

        let inferredInterlude = LyricsWaitingInterval(startMs: 5_000, endMs: 9_000, nextLineId: nextId, anchorLineId: anchorId)
        #expect(inferredInterlude.kind == .interlude)

        let explicitInterlude = LyricsWaitingInterval(
            startMs: 5_000, endMs: 9_000, nextLineId: nextId, anchorLineId: nil, kind: .interlude
        )
        #expect(explicitInterlude.kind == .interlude && explicitInterlude.anchorLineId == nil)
    }

    @Test("5,000 行含显式 endMs 与逐字时间片：查询与词进度性能稳定")
    func fiveThousandExplicitEndLinesPerformance() throws {
        let count = 5_000
        var lines: [LyricLine] = []
        lines.reserveCapacity(count)
        for i in 0..<count {
            let start = Int64(i) * 1_000
            let end = start + 800
            let spans = [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: start, endMs: start + 400),
                LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: start + 400, endMs: end)
            ]
            lines.append(LyricLine(startMs: start, text: "原创测试", endMs: end, wordSpans: spans))
        }
        let doc = LyricDocument(sourceFormat: .ttml, lines: lines)
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        let startClock = ContinuousClock.now
        for i in 0..<count {
            let playback = Int64(i) * 1_000 + 200
            let hit = try #require(currentLines(of: index.query(playbackMs: playback, durationMs: 6_000_000)))
            #expect(hit.count == 1 && hit[0].id == lines[i].id)
            let words = try #require(index.wordProgresses(forLineId: lines[i].id, playbackMs: playback))
            #expect(abs(words[0].progress - 0.5) < 1e-9)
        }
        let elapsed = ContinuousClock.now - startClock
        #expect(elapsed < .seconds(2), "5,000 次显式终点+词进度查询耗时 \(elapsed)")
    }
}
