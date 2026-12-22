import Foundation
import ShinAppleKit
import Testing
@testable import ShinLyricsEngine

/// `playbackSegment` 显式 `endMs` 优先规则单测：
/// 未知时长末句、间奏前单句、重叠对唱与嵌套和声、同时间戳组、退化回退及偏移联动。
/// 全部测试文本均为原创虚构内容。
@Suite("显式终点播放区间查询")
struct ExplicitEndPlaybackSegmentTests {

    @Test("间奏前单句不拖带长伴奏；末句在 durationMs == nil 时仍可按显式终点复读")
    func interludePreLineAndLastLineWithoutDuration() {
        let beforeInterlude = LyricLine(startMs: 1_000, text: "间奏前原创句", endMs: 4_200)
        let lastLine = LyricLine(startMs: 25_000, text: "收尾原创句", endMs: 29_500)
        let doc = LyricDocument(sourceFormat: .ttml, lines: [beforeInterlude, lastLine])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 间奏前单句在 4_200 精准封口，不拖带至 25_000
        #expect(
            index.playbackSegment(fromLineId: beforeInterlude.id, toLineId: beforeInterlude.id, durationMs: 40_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 4_200)
        )
        #expect(
            index.playbackSegment(fromLineId: beforeInterlude.id, toLineId: beforeInterlude.id, durationMs: nil)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 4_200)
        )

        // 末句即使 durationMs == nil 也以显式 endMs 封口
        #expect(
            index.playbackSegment(fromLineId: lastLine.id, toLineId: lastLine.id, durationMs: nil)
                == LyricsPlaybackSegment(startMs: 25_000, endMs: 29_500)
        )
        // durationMs 更短时裁剪至 durationMs；durationMs <= startMs 返回 nil
        #expect(
            index.playbackSegment(fromLineId: lastLine.id, toLineId: lastLine.id, durationMs: 27_000)
                == LyricsPlaybackSegment(startMs: 25_000, endMs: 27_000)
        )
        #expect(index.playbackSegment(fromLineId: lastLine.id, toLineId: lastLine.id, durationMs: 25_000) == nil)
    }

    @Test("对唱重叠句不被下一声部截断；AB 范围与同时间戳组取最大有效 effectiveEndMs")
    func overlappingDuetNestedHarmonyAndSameTimestampGroup() {
        let mainLong = LyricLine(startMs: 1_000, text: "主唱长句", endMs: 7_500, agentId: "v1")
        let nestedBg = LyricLine(startMs: 2_000, text: "（短和声）", endMs: 4_000, isBackground: true)
        let duetOver = LyricLine(startMs: 5_000, text: "对唱声部", endMs: 9_000, agentId: "v2")
        let sameA = LyricLine(startMs: 12_000, text: "同组甲", endMs: 15_000)
        let sameB = LyricLine(startMs: 12_000, text: "同组乙", endMs: 16_500)
        let afterSame = LyricLine(startMs: 22_000, text: "尾声句", endMs: 24_000)

        let doc = LyricDocument(
            sourceFormat: .ttml,
            lines: [mainLong, nestedBg, duetOver, sameA, sameB, afterSame]
        )
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 主唱单句不被 2_000 的和声截断
        #expect(
            index.playbackSegment(fromLineId: mainLong.id, toLineId: mainLong.id, durationMs: 30_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 7_500)
        )
        // AB 选段 mainLong...nestedBg 取范围内最大 effectiveEndMs = 7_500（不截断 mainLong）
        #expect(
            index.playbackSegment(fromLineId: mainLong.id, toLineId: nestedBg.id, durationMs: 30_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 7_500)
        )
        // AB 选段 mainLong...duetOver 覆盖至 9_000
        #expect(
            index.playbackSegment(fromLineId: mainLong.id, toLineId: duetOver.id, durationMs: 30_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 9_000)
        )
        // 同时间戳组取同组最大 effectiveEndMs = 16_500
        #expect(
            index.playbackSegment(fromLineId: sameA.id, toLineId: sameA.id, durationMs: nil)
                == LyricsPlaybackSegment(startMs: 12_000, endMs: 16_500)
        )
        #expect(
            index.playbackSegment(fromLineId: sameB.id, toLineId: sameA.id, durationMs: nil)
                == LyricsPlaybackSegment(startMs: 12_000, endMs: 16_500)
        )
    }

    @Test("退化显式终点回退旧规则；偏移与混合无终点结束行保持正确覆盖")
    func degenerateFallbackOffsetAndHybridRange() {
        // 零时长显式 endMs == startMs -> 退化 <= startMs，回退到下一组起点 4_000
        let zeroDur = LyricLine(startMs: 1_000, text: "零时长退化句", endMs: 1_000)
        let nextLine = LyricLine(startMs: 4_000, text: "正常后续句", endMs: 7_000)
        let fallbackDoc = LyricDocument(sourceFormat: .lrc, lines: [zeroDur, nextLine])
        let fallbackIndex = LyricsTimelineIndex(document: fallbackDoc, userDelayMs: 0)
        #expect(
            fallbackIndex.playbackSegment(fromLineId: zeroDur.id, toLineId: zeroDur.id, durationMs: 10_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 4_000)
        )

        // 偏移联动：sourceOffset=200, userDelay=500 -> +300；调整到 -300 -> -500
        let offsetDoc = LyricDocument(
            sourceFormat: .krc,
            sourceOffsetMs: 200,
            lines: [LyricLine(startMs: 10_000, text: "偏移测试句", endMs: 13_000)]
        )
        let offsetIndex = LyricsTimelineIndex(document: offsetDoc, userDelayMs: 500)
        let offsetLineId = offsetDoc.lines[0].id
        #expect(
            offsetIndex.playbackSegment(fromLineId: offsetLineId, toLineId: offsetLineId, durationMs: nil)
                == LyricsPlaybackSegment(startMs: 10_300, endMs: 13_300)
        )
        #expect(
            offsetIndex.withUserDelayMs(-300).playbackSegment(
                fromLineId: offsetLineId, toLineId: offsetLineId, durationMs: nil
            ) == LyricsPlaybackSegment(startMs: 9_500, endMs: 12_500)
        )

        // 混合文档：startLine 有显式 endMs=4_000，endLine 无 endMs 位于 5_000，下组位于 9_000
        // AB 选段必须覆盖至 9_000，不得错误停在 4_000
        let hybridStart = LyricLine(startMs: 1_000, text: "混合首句", endMs: 4_000)
        let hybridEnd = LyricLine(startMs: 5_000, text: "混合无终点句")
        let hybridAfter = LyricLine(startMs: 9_000, text: "混合后句", endMs: 12_000)
        let hybridDoc = LyricDocument(sourceFormat: .lrc, lines: [hybridStart, hybridEnd, hybridAfter])
        let hybridIndex = LyricsTimelineIndex(document: hybridDoc, userDelayMs: 0)
        #expect(
            hybridIndex.playbackSegment(fromLineId: hybridStart.id, toLineId: hybridEnd.id, durationMs: 20_000)
                == LyricsPlaybackSegment(startMs: 1_000, endMs: 9_000)
        )
    }
}
