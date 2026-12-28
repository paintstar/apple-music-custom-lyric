import Foundation
import ShinAppleKit
import Testing
@testable import ShinLyricsEngine

/// 主歌词面板前瞻呈现 API（`LyricsTimelineIndex.scrollPresentation`）单测。
/// 全部歌词文本均为原创虚构内容。
@Suite("主歌词前瞻滚动呈现")
struct ScrollPresentationTests {

    @Test("显式 endMs 短换气（< 3s）：唱完即滑并提前聚焦下一句，且不改变权威 query 语义")
    func explicitEndShortGapAdvancesImmediatelyToNextGroup() throws {
        let line1 = LyricLine(startMs: 1_000, text: "原创山岚轻拂松林", endMs: 4_000)
        // 1_500ms 短换气（< 3_000ms），同时间戳双行组
        let line2a = LyricLine(startMs: 5_500, text: "原创溪水绕过石桥", endMs: 8_500)
        let line2b = LyricLine(startMs: 5_500, text: "原创石桥映出远星", endMs: 8_500)
        let doc = LyricDocument(sourceFormat: .ttml, lines: [line1, line2a, line2b])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 唱完前 100ms（3_900ms）：间隙 1_500ms >= 280ms，仍保持 line1，在 4_000ms 唤醒
        let beforeEnd = index.scrollPresentation(playbackMs: 3_900, durationMs: 20_000)
        #expect(try #require(currentLines(of: beforeEnd.query)).map(\.id) == [line1.id])
        #expect(beforeEnd.scrollAnchorLineId == line1.id)
        #expect(!beforeEnd.prefersWaitingSlot)
        #expect(beforeEnd.nextTransitionMs == 4_000)
        #expect(beforeEnd.upcomingActiveStartMs == nil)

        // 4_000ms 唱完瞬间：权威 query 仍保持旧句 line1（不破坏既有契约）
        #expect(try #require(currentLines(of: index.query(playbackMs: 4_000, durationMs: 20_000))).map(\.id) == [line1.id])

        // scrollPresentation（advanceShortGapToNext: true）立即滑向并聚焦下一组 [line2a, line2b]
        let inGap = index.scrollPresentation(playbackMs: 4_000, durationMs: 20_000)
        #expect(try #require(currentLines(of: inGap.query)).map(\.id) == [line2a.id, line2b.id])
        #expect(inGap.scrollAnchorLineId == line2a.id)
        #expect(!inGap.prefersWaitingSlot)
        #expect(inGap.upcomingActiveStartMs == 5_500)
        #expect(inGap.nextTransitionMs == 5_500)
        #expect(inGap.waitingInterval?.shouldShowIndicator == false)

        // advanceShortGapToNext: false 时保持旧句焦点，仅在 5_500 - 280 = 5_220ms 提前预滚视口
        let conservativeEarly = index.scrollPresentation(
            playbackMs: 4_500, durationMs: 20_000, advanceShortGapToNext: false
        )
        #expect(try #require(currentLines(of: conservativeEarly.query)).map(\.id) == [line1.id])
        #expect(conservativeEarly.scrollAnchorLineId == line1.id)
        #expect(conservativeEarly.nextTransitionMs == 5_220)
        #expect(conservativeEarly.upcomingActiveStartMs == nil)

        let conservativePreScroll = index.scrollPresentation(
            playbackMs: 5_220, durationMs: 20_000, advanceShortGapToNext: false
        )
        #expect(try #require(currentLines(of: conservativePreScroll.query)).map(\.id) == [line1.id])
        #expect(conservativePreScroll.scrollAnchorLineId == line2a.id)
        #expect(conservativePreScroll.nextTransitionMs == 5_500)
        #expect(conservativePreScroll.upcomingActiveStartMs == nil)
    }

    @Test("显式 endMs 紧贴无缝句（0ms 与 150ms 间隙）：提前滚视口且不抢断旧句高亮")
    func explicitEndTightLinesPreScrollWithoutCuttingActiveLine() throws {
        // 0ms 紧贴：line1 [1_000, 4_000) -> line2 [4_000, 7_000)
        // 150ms 极短隙：line2 [4_000, 7_000) -> line3 [7_150, 10_000)
        let line1 = LyricLine(startMs: 1_000, text: "原创纸鸢迎风起", endMs: 4_000)
        let line2 = LyricLine(startMs: 4_000, text: "原创长线牵云端", endMs: 7_000)
        let line3 = LyricLine(startMs: 7_150, text: "原创晚霞落湖心", endMs: 10_000)
        let doc = LyricDocument(sourceFormat: .yrc, lines: [line1, line2, line3])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 0ms 紧贴：3_719ms 尚未进入 280ms 预滚窗
        let beforeTight = index.scrollPresentation(playbackMs: 3_719, durationMs: 20_000)
        #expect(try #require(currentLines(of: beforeTight.query)).map(\.id) == [line1.id])
        #expect(beforeTight.scrollAnchorLineId == line1.id)
        #expect(beforeTight.nextTransitionMs == 3_720)

        // 3_720ms 进入预滚：视口滑向 line2，但 query 仍保持 line1（绝不截断逐字高亮）
        let inTightPreScroll = index.scrollPresentation(playbackMs: 3_720, durationMs: 20_000)
        #expect(try #require(currentLines(of: inTightPreScroll.query)).map(\.id) == [line1.id])
        #expect(inTightPreScroll.scrollAnchorLineId == line2.id)
        #expect(!inTightPreScroll.prefersWaitingSlot)
        #expect(inTightPreScroll.nextTransitionMs == 4_000)
        #expect(inTightPreScroll.upcomingActiveStartMs == nil)

        // 150ms 极短隙：line2 -> line3 起点跨度 3_150ms，adaptiveLead = 280ms，preScrollAt = 6_870ms (< 7_000ms)
        let beforeShortGapPreScroll = index.scrollPresentation(playbackMs: 6_800, durationMs: 20_000)
        #expect(beforeShortGapPreScroll.scrollAnchorLineId == line2.id)
        #expect(beforeShortGapPreScroll.nextTransitionMs == 6_870)

        let inShortGapPreScroll = index.scrollPresentation(playbackMs: 6_870, durationMs: 20_000)
        #expect(try #require(currentLines(of: inShortGapPreScroll.query)).map(\.id) == [line2.id])
        #expect(inShortGapPreScroll.scrollAnchorLineId == line3.id)
        #expect(inShortGapPreScroll.nextTransitionMs == 7_000)

        // 7_000ms line2 唱完后进入 150ms 短换气：聚焦 line3 且锚点无缝保持 line3
        let afterLine2End = index.scrollPresentation(playbackMs: 7_000, durationMs: 20_000)
        #expect(try #require(currentLines(of: afterLine2End.query)).map(\.id) == [line3.id])
        #expect(afterLine2End.scrollAnchorLineId == line3.id)
        #expect(afterLine2End.upcomingActiveStartMs == 7_150)
        #expect(afterLine2End.nextTransitionMs == 7_150)
    }

    @Test("逐字预滚保护最晚的主唱尾音，换气可提前，重叠不拖延接唱", arguments: [false, true])
    func wordTailLookahead(explicitEnd: Bool) {
        // 两句净偏移均为 -300ms，接唱点为 3_700ms；前一个字的延音比后一个更长。
        let cases: [(end: Int64, lead: Int64)] = [(4_000, 100), (3_850, 250), (3_500, 280), (6_000, 100)]
        for (end, lead) in cases {
            let main = LyricLine(startMs: 1_000, text: "纸舟", endMs: explicitEnd ? max(end, 4_000) : nil, wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: end),
                LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 2_500, endMs: 3_400)
            ])
            let harmony = LyricLine(startMs: 1_000, text: "风", endMs: explicitEnd ? 6_500 : nil, wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: 6_500)
            ], isBackground: true)
            let next = LyricLine(startMs: 4_000, text: "停在苇丛间")
            let doc = LyricDocument(sourceOffsetMs: 500, lines: [harmony, main, next])
            let index = LyricsTimelineIndex(document: doc, userDelayMs: 200)
            let start = 3_700 - lead
            let before = index.scrollPresentation(playbackMs: start - 1, durationMs: nil)
            #expect(before.scrollAnchorLineId == main.id)
            #expect(before.nextTransitionMs == start)
            let moving = index.scrollPresentation(playbackMs: start, durationMs: nil)
            #expect(moving.scrollAnchorLineId == next.id)
            #expect(moving.query == index.query(playbackMs: start, durationMs: nil))
            #expect(moving.nextTransitionMs == 3_700)
            #expect(index.scrollPresentation(playbackMs: start, durationMs: nil, scrollLookaheadMs: 0).scrollAnchorLineId == main.id)
        }
    }

    @Test("极长延音不溢出，逐字短句仍受 30% 上限约束")
    func wordTailLookaheadBounds() {
        let long = LyricLine(startMs: 0, text: "桥", wordSpans: [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 0, endMs: .max)
        ])
        let short = LyricLine(startMs: 1_000, text: "灯", wordSpans: [
            LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: 1_200)
        ])
        let doc = LyricDocument(lines: [long, short, LyricLine(startMs: 1_200, text: "映入水面")])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 1)
        #expect(index.scrollPresentation(playbackMs: 500, durationMs: nil).nextTransitionMs == 901)
        #expect(index.scrollPresentation(playbackMs: 1_100, durationMs: nil).nextTransitionMs == 1_141)
    }

    @Test("长前奏与长间奏（>= 3s）：等待期停靠等待槽，末尾 280ms 脱离等待槽预滚向正文")
    func longPreludeAndInterludePreScrollOutOfWaitingSlot() throws {
        // 长前奏 [0, 4_000) -> line1 [4_000, 7_000) -> 显式长间奏 [7_000, 11_000) -> line2 [11_000, 14_000)
        let line1 = LyricLine(startMs: 4_000, text: "原创钟声敲破晨雾", endMs: 7_000)
        let line2 = LyricLine(startMs: 11_000, text: "原创白帆驶出港湾", endMs: 14_000)
        let doc = LyricDocument(sourceFormat: .ttml, lines: [line1, line2])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 长前奏中段：停靠等待槽（prefersWaitingSlot = true），唤醒于 3_720ms
        let preludeMid = index.scrollPresentation(playbackMs: 1_500, durationMs: 20_000)
        #expect(preludeMid.query == .noCurrentLine)
        #expect(preludeMid.waitingInterval?.shouldShowIndicator == true)
        #expect(preludeMid.scrollAnchorLineId == line1.id)
        #expect(preludeMid.prefersWaitingSlot)
        #expect(preludeMid.nextTransitionMs == 3_720)

        // 长前奏末尾 280ms：不提前高亮，保留三点等待，prefersWaitingSlot 翻为 false 预滚向正文
        let preludeTail = index.scrollPresentation(playbackMs: 3_720, durationMs: 20_000)
        #expect(preludeTail.query == .noCurrentLine)
        #expect(preludeTail.waitingInterval?.shouldShowIndicator == true)
        #expect(preludeTail.scrollAnchorLineId == line1.id)
        #expect(!preludeTail.prefersWaitingSlot)
        #expect(preludeTail.nextTransitionMs == 4_000)

        // 显式长间奏 [7_000, 11_000)：先停等待槽，10_720ms 脱离等待槽预滚向 line2 正文
        let interludeMid = index.scrollPresentation(playbackMs: 8_000, durationMs: 20_000)
        #expect(clearedBoundary(of: interludeMid.query)?.startMs == 7_000)
        #expect(interludeMid.waitingInterval?.kind == .interlude)
        #expect(interludeMid.scrollAnchorLineId == line2.id)
        #expect(interludeMid.prefersWaitingSlot)
        #expect(interludeMid.nextTransitionMs == 10_720)

        let interludeTail = index.scrollPresentation(playbackMs: 10_720, durationMs: 20_000)
        #expect(clearedBoundary(of: interludeTail.query)?.startMs == 7_000)
        #expect(interludeTail.waitingInterval?.shouldShowIndicator == true)
        #expect(interludeTail.scrollAnchorLineId == line2.id)
        #expect(!interludeTail.prefersWaitingSlot)
        #expect(interludeTail.nextTransitionMs == 11_000)

        // LRC 空白行锚定长间奏：等待期锚定 blankLine.id，末尾 280ms 切换为 nextLine.id 且 prefersWaitingSlot = false
        let lrcFirst = LyricLine(startMs: 0, text: "原创旧街灯影")
        let lrcBlank = LyricLine(startMs: 3_000, text: " ")
        let lrcNext = LyricLine(startMs: 7_000, text: "原创微雨渐停")
        let lrcIndex = LyricsTimelineIndex(document: LyricDocument(lines: [lrcFirst, lrcBlank, lrcNext]), userDelayMs: 0)

        let lrcMid = lrcIndex.scrollPresentation(playbackMs: 4_000, durationMs: 15_000)
        #expect(lrcMid.scrollAnchorLineId == lrcBlank.id)
        #expect(lrcMid.prefersWaitingSlot)
        #expect(lrcMid.nextTransitionMs == 6_720)

        let lrcTail = lrcIndex.scrollPresentation(playbackMs: 6_720, durationMs: 15_000)
        #expect(lrcTail.scrollAnchorLineId == lrcNext.id)
        #expect(!lrcTail.prefersWaitingSlot)
        #expect(lrcTail.nextTransitionMs == 7_000)
    }

    @Test("普通 LRC：常规句 280ms 预滚、短句 30% 自适应缩减、下一组为空白清屏不提前滚向空白")
    func classicLrcAdaptiveLookaheadAndClearGuard() throws {
        // 常规句 2_000ms -> 短句 400ms (30% = 120ms) -> 正常句 2_000ms -> 空白清屏
        let line1 = LyricLine(startMs: 0, text: "原创常规第一句")
        let shortLine = LyricLine(startMs: 2_000, text: "原创快节奏短句")
        let line3 = LyricLine(startMs: 2_400, text: "原创随后第三句")
        let clearLine = LyricLine(startMs: 4_400, text: "")
        let line4 = LyricLine(startMs: 8_000, text: "原创间奏后一句")
        let doc = LyricDocument(sourceFormat: .lrc, lines: [line1, shortLine, line3, clearLine, line4])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // line1 (0..<2_000)：lead = min(280, 600) = 280 -> preScrollAt = 1_720
        let l1Before = index.scrollPresentation(playbackMs: 1_719, durationMs: 15_000)
        #expect(l1Before.scrollAnchorLineId == line1.id)
        #expect(l1Before.nextTransitionMs == 1_720)

        let l1Pre = index.scrollPresentation(playbackMs: 1_720, durationMs: 15_000)
        #expect(try #require(currentLines(of: l1Pre.query)).map(\.id) == [line1.id])
        #expect(l1Pre.scrollAnchorLineId == shortLine.id)
        #expect(l1Pre.nextTransitionMs == 2_000)

        // shortLine (2_000..<2_400，400ms)：adaptiveLead = 400 * 3 / 10 = 120 -> preScrollAt = 2_280
        let shortBefore = index.scrollPresentation(playbackMs: 2_279, durationMs: 15_000)
        #expect(shortBefore.scrollAnchorLineId == shortLine.id)
        #expect(shortBefore.nextTransitionMs == 2_280)

        let shortPre = index.scrollPresentation(playbackMs: 2_280, durationMs: 15_000)
        #expect(try #require(currentLines(of: shortPre.query)).map(\.id) == [shortLine.id])
        #expect(shortPre.scrollAnchorLineId == line3.id)
        #expect(shortPre.nextTransitionMs == 2_400)

        // line3 (2_400..<4_400) 下一组为 clearLine：在 4_300ms 也不提前滚向空白/三点
        let beforeClear = index.scrollPresentation(playbackMs: 4_300, durationMs: 15_000)
        #expect(beforeClear.scrollAnchorLineId == line3.id)
        #expect(!beforeClear.prefersWaitingSlot)
        #expect(beforeClear.nextTransitionMs == 4_400)
    }

    @Test("重叠对唱与嵌套背景和声：背景和声不抢锚点，后起主唱行接管锚点不倒退，主唱不被打断")
    func overlappingDuetAndBackgroundHarmonyAnchoring() throws {
        // 文档顺序故意交错：duetLine 排在 mainLine 之前，验证仍按最新开唱的 effectiveStartMs 选锚点
        let duetLine = LyricLine(startMs: 3_000, text: "原创副声部接唱", endMs: 7_000, agentId: "v2")
        let mainLine = LyricLine(startMs: 1_000, text: "原创主声部铺陈", endMs: 6_000, agentId: "v1")
        let bgLine = LyricLine(startMs: 1_800, text: "（原创轻声和声）", endMs: 2_600, agentId: "v1", isBackground: true)
        let afterDuet = LyricLine(startMs: 8_000, text: "原创合声收尾", endMs: 10_000, agentId: "v1")
        let doc = LyricDocument(sourceFormat: .ttml, lines: [duetLine, mainLine, bgLine, afterDuet])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        // 1_700ms：紧临背景和声 bgLine (1_800ms)，但背景和声不触发预滚；仅在 1_800ms 唤醒开启并发高亮
        let beforeBg = index.scrollPresentation(playbackMs: 1_700, durationMs: 20_000)
        #expect(beforeBg.scrollAnchorLineId == mainLine.id)
        #expect(beforeBg.nextTransitionMs == 1_800)

        // 2_000ms：mainLine + bgLine 并发，锚点仍坚守主唱 mainLine；在 bgLine 终点 2_600ms 唤醒
        let withBg = index.scrollPresentation(playbackMs: 2_000, durationMs: 20_000)
        #expect(try #require(currentLines(of: withBg.query)).map(\.id) == [mainLine.id, bgLine.id])
        #expect(withBg.scrollAnchorLineId == mainLine.id)
        #expect(withBg.nextTransitionMs == 2_600)

        // 2_720ms（duetLine 3_000ms 前 280ms）：提前预滚向 duetLine，同时保持 mainLine 高亮不断
        let preDuet = index.scrollPresentation(playbackMs: 2_720, durationMs: 20_000)
        #expect(try #require(currentLines(of: preDuet.query)).map(\.id) == [mainLine.id])
        #expect(preDuet.scrollAnchorLineId == duetLine.id)
        #expect(preDuet.nextTransitionMs == 3_000)

        // 3_500ms：duetLine(3_000) 与 mainLine(1_000) 重叠，选最新开唱主唱 duetLine，绝不倒回 mainLine
        let overlapping = index.scrollPresentation(playbackMs: 3_500, durationMs: 20_000)
        #expect(try #require(currentLines(of: overlapping.query)).map(\.id) == [duetLine.id, mainLine.id])
        #expect(overlapping.scrollAnchorLineId == duetLine.id)
        #expect(overlapping.nextTransitionMs == 6_000)

        // 纯背景和声场景：全部为背景行时按最新开唱选择背景锚点
        let bgOnly1 = LyricLine(startMs: 1_000, text: "（和声一）", endMs: 4_000, isBackground: true)
        let bgOnly2 = LyricLine(startMs: 2_000, text: "（和声二）", endMs: 5_000, isBackground: true)
        let bgOnlyIndex = LyricsTimelineIndex(document: LyricDocument(sourceFormat: .ttml, lines: [bgOnly1, bgOnly2]), userDelayMs: 0)
        let bgOnlyPres = bgOnlyIndex.scrollPresentation(playbackMs: 2_500, durationMs: 10_000)
        #expect(bgOnlyPres.scrollAnchorLineId == bgOnly2.id)
    }

    @Test("偏移一致性、零前瞻（Reduce Motion/暂停）、短前奏、短清屏、尾奏与无效时间")
    func offsetsReduceMotionShortIntroOutroAndInvalidTimes() throws {
        // rawStart: 1_500, 5_000; sourceOffsetMs = 500, userDelayMs = 200 -> 净偏移 -300ms
        // effective: line1 [1_200, 3_200), line2 [4_700, 6_700)（短前奏 1_200ms，短换气 1_500ms，尾奏 >= 6_700ms）
        let line1 = LyricLine(startMs: 1_500, text: "原创偏移首句", endMs: 3_500)
        let line2 = LyricLine(startMs: 5_000, text: "原创偏移末句", endMs: 7_000)
        let doc = LyricDocument(sourceFormat: .ttml, sourceOffsetMs: 500, lines: [line1, line2])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 200)

        // 短前奏 [0, 1_200)：前段无锚点，920ms（1_200 - 280）预滚向 line1
        let shortIntroMid = index.scrollPresentation(playbackMs: 500, durationMs: 12_000)
        #expect(shortIntroMid.query == .noCurrentLine)
        #expect(shortIntroMid.scrollAnchorLineId == nil)
        #expect(!shortIntroMid.prefersWaitingSlot)
        #expect(shortIntroMid.nextTransitionMs == 920)

        let shortIntroPre = index.scrollPresentation(playbackMs: 920, durationMs: 12_000)
        #expect(shortIntroPre.query == .noCurrentLine)
        #expect(shortIntroPre.scrollAnchorLineId == line1.id)
        #expect(!shortIntroPre.prefersWaitingSlot)
        #expect(shortIntroPre.nextTransitionMs == 1_200)

        // scrollLookaheadMs = 0（Reduce Motion / 暂停）：关闭短前奏预滚，但保留短换气推进
        let reducedIntro = index.scrollPresentation(playbackMs: 1_000, durationMs: 12_000, scrollLookaheadMs: 0)
        #expect(reducedIntro.scrollAnchorLineId == nil)
        #expect(reducedIntro.nextTransitionMs == 1_200)

        let reducedShortGap = index.scrollPresentation(playbackMs: 3_200, durationMs: 12_000, scrollLookaheadMs: 0)
        #expect(try #require(currentLines(of: reducedShortGap.query)).map(\.id) == [line2.id])
        #expect(reducedShortGap.scrollAnchorLineId == line2.id)
        #expect(reducedShortGap.upcomingActiveStartMs == 4_700)

        // 尾奏（>= 6_700ms）：清屏且无后续行
        let outro = index.scrollPresentation(playbackMs: 6_700, durationMs: 12_000)
        #expect(clearedBoundary(of: outro.query)?.startMs == 6_700)
        #expect(outro.scrollAnchorLineId == nil)
        #expect(!outro.prefersWaitingSlot)
        #expect(outro.nextTransitionMs == nil)

        // 短清屏（LRC < 3s 空白）：前段无锚点，末尾 280ms 预滚向下一句
        let clearDoc = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "原创开场"),
            LyricLine(startMs: 2_000, text: ""),
            LyricLine(startMs: 3_500, text: "原创复唱")
        ])
        let clearIndex = LyricsTimelineIndex(document: clearDoc, userDelayMs: 0)
        let shortClearMid = clearIndex.scrollPresentation(playbackMs: 2_500, durationMs: 10_000)
        #expect(shortClearMid.scrollAnchorLineId == nil)
        #expect(shortClearMid.nextTransitionMs == 3_220)
        let shortClearPre = clearIndex.scrollPresentation(playbackMs: 3_220, durationMs: 10_000)
        #expect(shortClearPre.scrollAnchorLineId == clearDoc.lines[2].id)
        #expect(shortClearPre.nextTransitionMs == 3_500)

        // 无效与越界时间：nil / 负数 / >= durationMs / 空索引
        let empty = LyricsScrollPresentation(
            query: .noCurrentLine, waitingInterval: nil,
            scrollAnchorLineId: nil, prefersWaitingSlot: false,
            nextTransitionMs: nil, upcomingActiveStartMs: nil
        )
        #expect(index.scrollPresentation(playbackMs: nil, durationMs: 12_000) == empty)
        #expect(index.scrollPresentation(playbackMs: -1, durationMs: 12_000) == empty)
        #expect(index.scrollPresentation(playbackMs: 12_000, durationMs: 12_000) == empty)
        #expect(index.scrollPresentation(playbackMs: 12_500, durationMs: 12_000) == empty)
        let emptyIndex = LyricsTimelineIndex(document: LyricDocument(lines: [LyricLine(startMs: nil, text: "纯文本")]), userDelayMs: 0)
        #expect(emptyIndex.scrollPresentation(playbackMs: 1_000, durationMs: 12_000) == empty)
    }
}
