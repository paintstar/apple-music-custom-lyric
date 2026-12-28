import Foundation

extension LyricsTimelineIndex {
    /// 主歌词面板默认滚动前瞻提前量（整数毫秒）。
    public static let defaultScrollLookaheadMs: Int64 = 280
    /// 短句自适应截断比例（30%），避免快歌/rap 短句提前跳过。
    private static let adaptiveLookaheadNumerator: Int64 = 3
    private static let adaptiveLookaheadDenominator: Int64 = 10
    /// 把尾音留在阅读区，仅在最后约 100ms 开始移动，重叠演唱时以接唱点为界。
    private static let wordTailLookaheadMs: Int64 = 100

    private struct ScrollPresentationContext {
        let rawQuery: LyricsTimelineQueryResult
        let waiting: LyricsWaitingInterval?
        let playbackMs: Int64
        let durationMs: Int64?
        let effectiveLookahead: Int64
    }

    /// 主歌词面板前瞻呈现查询（纯函数、无副作用、所有坐标已含 `sourceOffsetMs` 与 `userDelayMs`）。
    public func scrollPresentation(
        playbackMs: Int64?,
        durationMs: Int64?,
        scrollLookaheadMs: Int64 = LyricsTimelineIndex.defaultScrollLookaheadMs,
        advanceShortGapToNext: Bool = true
    ) -> LyricsScrollPresentation {
        guard let playbackMs, playbackMs >= 0, durationMs.map({ playbackMs < $0 }) ?? true, !groups.isEmpty else {
            return Self.makePresentation(query: .noCurrentLine)
        }

        let context = ScrollPresentationContext(
            rawQuery: query(playbackMs: playbackMs, durationMs: durationMs),
            waiting: waitingInterval(playbackMs: playbackMs, durationMs: durationMs),
            playbackMs: playbackMs,
            durationMs: durationMs,
            effectiveLookahead: max(0, scrollLookaheadMs)
        )

        // 场景 A：长前奏 / 长间奏（>= 3_000ms，带三点等待指示）
        if let waiting = context.waiting, waiting.shouldShowIndicator {
            return presentationForIndicatorWaiting(waiting: waiting, context: context)
        }

        // 场景 B / C：显式 endMs 文档的短换气与并发活跃行
        if hasExplicitEndMs {
            if let explicit = presentationForExplicitEnd(
                context: context,
                advanceShortGapToNext: advanceShortGapToNext
            ) {
                return explicit
            }
        } else if case let .current(currentLines) = context.rawQuery,
                  let currentGroupIndex = groupIndex(atOrBefore: playbackMs) {
            // 场景 C（普通 LRC）：正在演唱的活跃组
            return presentationForClassicActive(
                currentLines: currentLines,
                currentGroupIndex: currentGroupIndex,
                context: context
            )
        }

        // 场景 D：短前奏（< 3_000ms）/ 短清屏（< 3_000ms）/ 尾奏
        return presentationForShortWaitingOrOutro(context: context)
    }

    // MARK: - 场景分发实现

    private static func makePresentation(
        query: LyricsTimelineQueryResult,
        waitingInterval: LyricsWaitingInterval? = nil,
        scrollAnchorLineId: UUID? = nil,
        prefersWaitingSlot: Bool = false,
        nextTransitionMs: Int64? = nil,
        upcomingActiveStartMs: Int64? = nil
    ) -> LyricsScrollPresentation {
        LyricsScrollPresentation(
            query: query,
            waitingInterval: waitingInterval,
            scrollAnchorLineId: scrollAnchorLineId,
            prefersWaitingSlot: prefersWaitingSlot,
            nextTransitionMs: nextTransitionMs,
            upcomingActiveStartMs: upcomingActiveStartMs
        )
    }

    private func presentationForIndicatorWaiting(
        waiting: LyricsWaitingInterval,
        context: ScrollPresentationContext
    ) -> LyricsScrollPresentation {
        let lead = min(context.effectiveLookahead, safeNonNegativeDifference(waiting.endMs, waiting.startMs))
        let preScrollAt = safeSubtract(waiting.endMs, lead)
        if lead > 0, let preScrollAt, context.playbackMs >= preScrollAt {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: waiting,
                scrollAnchorLineId: waiting.nextLineId,
                prefersWaitingSlot: false, nextTransitionMs: waiting.endMs
            )
        }
        let nextMs = (lead > 0 && preScrollAt.map { $0 > context.playbackMs } == true) ? preScrollAt! : waiting.endMs
        return Self.makePresentation(
            query: context.rawQuery, waitingInterval: waiting,
            scrollAnchorLineId: waiting.anchorLineId ?? waiting.nextLineId,
            prefersWaitingSlot: true, nextTransitionMs: nextMs
        )
    }

    private func presentationForClassicActive(
        currentLines: [LyricsTimelineLine],
        currentGroupIndex: Int,
        context: ScrollPresentationContext
    ) -> LyricsScrollPresentation {
        let currentAnchor = Self.preferredAnchorLine(in: currentLines)
        let nextGroupIndex = currentGroupIndex + 1
        guard nextGroupIndex < groups.count else {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting, scrollAnchorLineId: currentAnchor?.id
            )
        }
        let nextGroup = groups[nextGroupIndex]
        guard context.durationMs.map({ nextGroup.startMs < $0 }) ?? true else {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting, scrollAnchorLineId: currentAnchor?.id
            )
        }
        if nextGroup.isClear {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting,
                scrollAnchorLineId: currentAnchor?.id, nextTransitionMs: nextGroup.startMs
            )
        }

        let lineDurationMs = safeNonNegativeDifference(nextGroup.startMs, groups[currentGroupIndex].startMs)
        let adaptiveLead = adaptiveLookaheadMs(
            effectiveLookahead: context.effectiveLookahead, spanMs: lineDurationMs, anchor: currentAnchor, next: nextGroup
        )
        let preScrollAt = safeSubtract(nextGroup.startMs, adaptiveLead)
        if adaptiveLead > 0, let preScrollAt, context.playbackMs >= preScrollAt {
            let nextAnchor = Self.preferredAnchorLine(in: nextGroup.lines)?.id ?? currentAnchor?.id
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting,
                scrollAnchorLineId: nextAnchor, nextTransitionMs: nextGroup.startMs
            )
        }
        let nextMs = (adaptiveLead > 0 && preScrollAt.map { $0 > context.playbackMs } == true)
            ? preScrollAt!
            : nextGroup.startMs
        return Self.makePresentation(
            query: context.rawQuery, waitingInterval: context.waiting,
            scrollAnchorLineId: currentAnchor?.id, nextTransitionMs: nextMs
        )
    }

    private func presentationForExplicitEnd(
        context: ScrollPresentationContext,
        advanceShortGapToNext: Bool
    ) -> LyricsScrollPresentation? {
        guard let currentGroupIndex = groupIndex(atOrBefore: context.playbackMs),
              let lastVisibleIndex = lastVisibleSpanIndex(atOrBefore: context.playbackMs) else {
            return nil
        }

        let activeSpans = collectActiveVisibleSpans(from: lastVisibleIndex, playbackMs: context.playbackMs)
        if !activeSpans.isEmpty {
            return presentationForExplicitActive(
                activeSpans: activeSpans,
                currentGroupIndex: currentGroupIndex,
                lastVisibleIndex: lastVisibleIndex,
                context: context
            )
        }

        // 场景 B：显式 endMs 文档的 < 3_000ms 短换气间隙
        guard let lastEndedMs = prefixMaxEndMs[lastVisibleIndex] else { return nil }
        let currentGroup = groups[currentGroupIndex]
        if currentGroup.isClear && currentGroup.startMs >= lastEndedMs { return nil }

        let nextVisibleIndex = lastVisibleIndex + 1
        guard nextVisibleIndex < visibleSpans.count else { return nil }
        let nextStartMs = visibleSpans[nextVisibleIndex].line.effectiveStartMs
        let gap = nextStartMs.subtractingReportingOverflow(lastEndedMs)
        guard !gap.overflow, gap.partialValue < LyricsWaitingInterval.minimumIndicatorDurationMs else { return nil }

        let heldAnchor = Self.anchorId(from: context.rawQuery)
        guard context.durationMs.map({ nextStartMs < $0 }) ?? true else {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting, scrollAnchorLineId: heldAnchor
            )
        }
        if let interveningClearMs = firstClearGroupStart(afterGroupIndex: currentGroupIndex, beforeMs: nextStartMs) {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting,
                scrollAnchorLineId: heldAnchor, nextTransitionMs: interveningClearMs
            )
        }

        let nextGroupLines = collectVisibleGroupLines(startingAt: nextVisibleIndex, matchingStartMs: nextStartMs)
        let nextAnchor = Self.preferredAnchorLine(in: nextGroupLines)?.id
        if advanceShortGapToNext {
            return Self.makePresentation(
                query: .current(lines: nextGroupLines), waitingInterval: context.waiting,
                scrollAnchorLineId: nextAnchor, nextTransitionMs: nextStartMs,
                upcomingActiveStartMs: nextStartMs
            )
        }

        let preScrollAt = safeSubtract(nextStartMs, context.effectiveLookahead)
        if context.effectiveLookahead > 0, let preScrollAt, context.playbackMs >= preScrollAt {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: context.waiting,
                scrollAnchorLineId: nextAnchor ?? heldAnchor, nextTransitionMs: nextStartMs
            )
        }
        let nextMs = (context.effectiveLookahead > 0 && preScrollAt.map { $0 > context.playbackMs } == true)
            ? preScrollAt!
            : nextStartMs
        return Self.makePresentation(
            query: context.rawQuery, waitingInterval: context.waiting,
            scrollAnchorLineId: heldAnchor, nextTransitionMs: nextMs
        )
    }

    private func presentationForExplicitActive(
        activeSpans: [VisibleSpan],
        currentGroupIndex: Int,
        lastVisibleIndex: Int,
        context: ScrollPresentationContext
    ) -> LyricsScrollPresentation {
        let currentAnchor = Self.preferredAnchorLine(in: activeSpans.map(\.line))
        let endBounds = activeEndBounds(in: activeSpans, after: context.playbackMs)
        let nextAnySpanStartMs: Int64? = {
            let nextIndex = lastVisibleIndex + 1
            guard nextIndex < visibleSpans.count else { return nil }
            let startMs = visibleSpans[nextIndex].line.effectiveStartMs
            return (startMs > context.playbackMs && (context.durationMs.map { startMs < $0 } ?? true)) ? startMs : nil
        }()
        let lookaheadScan = scanUpcomingGroupForExplicitActive(
            afterGroupIndex: currentGroupIndex,
            durationMs: context.durationMs
        )

        var scrollAnchorLineId = currentAnchor?.id
        var preScrollCandidateMs: Int64?
        if let targetGroup = lookaheadScan.preScrollGroup {
            let lineSpan = safeNonNegativeDifference(
                targetGroup.startMs,
                currentAnchor?.effectiveStartMs ?? context.playbackMs
            )
            let adaptiveLead = adaptiveLookaheadMs(
                effectiveLookahead: context.effectiveLookahead, spanMs: lineSpan, anchor: currentAnchor, next: targetGroup
            )
            if adaptiveLead > 0, let preScrollAt = safeSubtract(targetGroup.startMs, adaptiveLead) {
                if context.playbackMs >= preScrollAt {
                    scrollAnchorLineId = Self.preferredAnchorLine(in: targetGroup.lines)?.id ?? currentAnchor?.id
                } else if endBounds.maxEndMs == nil || preScrollAt < endBounds.maxEndMs! {
                    preScrollCandidateMs = preScrollAt
                }
            }
        }

        let nextTransitionMs = earliestFutureTimestamp(
            after: context.playbackMs,
            candidates: [
                preScrollCandidateMs, endBounds.minEndMs, endBounds.maxEndMs,
                nextAnySpanStartMs, lookaheadScan.interveningClearStartMs
            ]
        )
        return Self.makePresentation(
            query: context.rawQuery, waitingInterval: context.waiting,
            scrollAnchorLineId: scrollAnchorLineId, nextTransitionMs: nextTransitionMs
        )
    }

    private func presentationForShortWaitingOrOutro(
        context: ScrollPresentationContext
    ) -> LyricsScrollPresentation {
        guard let waiting = context.waiting,
              waiting.endMs > context.playbackMs,
              context.durationMs.map({ waiting.endMs < $0 }) ?? true else {
            return Self.makePresentation(query: context.rawQuery, waitingInterval: context.waiting)
        }
        let lead = min(context.effectiveLookahead, safeNonNegativeDifference(waiting.endMs, waiting.startMs))
        let preScrollAt = safeSubtract(waiting.endMs, lead)
        if lead > 0, let preScrollAt, context.playbackMs >= preScrollAt {
            return Self.makePresentation(
                query: context.rawQuery, waitingInterval: waiting,
                scrollAnchorLineId: waiting.nextLineId, nextTransitionMs: waiting.endMs
            )
        }
        let nextMs = (lead > 0 && preScrollAt.map { $0 > context.playbackMs } == true) ? preScrollAt! : waiting.endMs
        return Self.makePresentation(query: context.rawQuery, waitingInterval: waiting, nextTransitionMs: nextMs)
    }

    // MARK: - 内部辅助函数

    private struct ExplicitActiveLookaheadScan {
        let preScrollGroup: Group?
        let interveningClearStartMs: Int64?
    }

    private func activeEndBounds(in spans: [VisibleSpan], after playbackMs: Int64) -> (minEndMs: Int64?, maxEndMs: Int64?) {
        var minEnd: Int64?
        var maxEnd: Int64?
        var hasOpenEnd = false
        for span in spans {
            if let endMs = span.activeEndMs {
                if endMs > playbackMs { minEnd = minEnd.map { min($0, endMs) } ?? endMs }
                if !hasOpenEnd { maxEnd = maxEnd.map { max($0, endMs) } ?? endMs }
            } else {
                hasOpenEnd = true
                maxEnd = nil
            }
        }
        return (minEnd, maxEnd)
    }

    /// 扫描当前活跃组之后的下一个含主唱行的可见组（无主唱行时退回下一可见组）；
    /// 若中间夹着显式清屏组且清屏起点早于候选组，则不对该组做预滚。
    private func scanUpcomingGroupForExplicitActive(
        afterGroupIndex: Int,
        durationMs: Int64?
    ) -> ExplicitActiveLookaheadScan {
        var firstClearStartMs: Int64?
        var firstVisibleGroup: Group?
        var nextPrimaryGroup: Group?

        for index in (afterGroupIndex + 1)..<groups.count {
            let group = groups[index]
            if let durationMs, group.startMs >= durationMs { break }
            if group.isClear {
                if firstClearStartMs == nil { firstClearStartMs = group.startMs }
                continue
            }
            if firstVisibleGroup == nil { firstVisibleGroup = group }
            if group.lines.contains(where: { !$0.isBlank && !$0.isBackground }) {
                nextPrimaryGroup = group
                break
            }
        }

        let candidate = nextPrimaryGroup ?? firstVisibleGroup
        let blockedByClear = candidate != nil && firstClearStartMs.map { $0 < candidate!.startMs } == true
        return ExplicitActiveLookaheadScan(
            preScrollGroup: blockedByClear ? nil : candidate,
            interveningClearStartMs: firstClearStartMs
        )
    }

    private func firstClearGroupStart(afterGroupIndex: Int, beforeMs limitMs: Int64) -> Int64? {
        for index in (afterGroupIndex + 1)..<groups.count {
            let group = groups[index]
            if group.startMs >= limitMs { break }
            if group.isClear { return group.startMs }
        }
        return nil
    }

    private func collectActiveVisibleSpans(from lastIndex: Int, playbackMs: Int64) -> [VisibleSpan] {
        var active: [VisibleSpan] = []
        var index = lastIndex
        while index >= 0 {
            if let maxEnd = prefixMaxEndMs[index], maxEnd <= playbackMs { break }
            let span = visibleSpans[index]
            if span.activeEndMs == nil || span.activeEndMs! > playbackMs { active.append(span) }
            index -= 1
        }
        active.sort { $0.sourceOrder < $1.sourceOrder }
        return active
    }

    private func collectVisibleGroupLines(startingAt startIndex: Int, matchingStartMs targetStartMs: Int64) -> [LyricsTimelineLine] {
        var result: [LyricsTimelineLine] = []
        var index = startIndex
        while index < visibleSpans.count, visibleSpans[index].line.effectiveStartMs == targetStartMs {
            result.append(visibleSpans[index].line)
            index += 1
        }
        return result
    }

    /// 首选锚点行选择：从非空行中优先选 `!isBackground`；多条重叠主唱行取 `effectiveStartMs` 最大，
    /// 同起点取文档顺序第一条；若全部为背景和声则按同样规则在全部非空行中选。
    static func preferredAnchorLine(in lines: [LyricsTimelineLine]) -> LyricsTimelineLine? {
        let nonBlank = lines.filter { !$0.isBlank }
        guard !nonBlank.isEmpty else { return nil }
        let primary = nonBlank.filter { !$0.isBackground }
        let pool = primary.isEmpty ? nonBlank : primary
        var best = pool[0]
        for line in pool.dropFirst() where line.effectiveStartMs > best.effectiveStartMs {
            best = line
        }
        return best
    }

    private static func anchorId(from result: LyricsTimelineQueryResult) -> UUID? {
        guard case let .current(lines) = result else { return nil }
        return preferredAnchorLine(in: lines)?.id
    }

    private func adaptiveLookaheadMs(
        effectiveLookahead: Int64, spanMs: Int64, anchor: LyricsTimelineLine?, next: Group
    ) -> Int64 {
        guard effectiveLookahead > 0, spanMs > 0 else { return 0 }
        let scaled = spanMs.multipliedReportingOverflow(by: Self.adaptiveLookaheadNumerator)
        let cap: Int64 = scaled.overflow
            ? (spanMs / Self.adaptiveLookaheadDenominator) * Self.adaptiveLookaheadNumerator
            : (scaled.partialValue / Self.adaptiveLookaheadDenominator)
        let lead = min(effectiveLookahead, cap)
        guard lead > Self.wordTailLookaheadMs, let anchor, !anchor.isBackground,
              let index = entryIndexById[anchor.id], let words = entries[index].wordSpans,
              let nextId = next.lines.first?.id, let nextIndex = entryIndexById[nextId] else { return lead }

        // 逐字时间片允许重叠，按有效片段的最晚终点保护尾音，不生成整行进度数组。
        let length = anchor.text.utf16.count
        let validWords = words.lazy.filter {
            $0.startMs >= 0 && $0.endMs >= $0.startMs && $0.utf16Location >= 0
                && $0.utf16Length > 0 && $0.utf16Location <= length - $0.utf16Length
        }
        guard let lastEnd = validWords.map(\.endMs).max() else { return lead }
        // 两个时间点的来源偏移和用户延迟相同，求差时抵消。只从下一组的有效起点减一次提前量。
        let gap = safeNonNegativeDifference(entries[nextIndex].rawStartMs, lastEnd)
        return Self.wordTailLookaheadMs + min(gap, lead - Self.wordTailLookaheadMs)
    }

    private func safeNonNegativeDifference(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let diff = lhs.subtractingReportingOverflow(rhs)
        if diff.overflow { return lhs >= rhs ? Int64.max : 0 }
        return max(0, diff.partialValue)
    }

    private func safeSubtract(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let result = lhs.subtractingReportingOverflow(rhs)
        return result.overflow ? nil : result.partialValue
    }

    private func earliestFutureTimestamp(after playbackMs: Int64, candidates: [Int64?]) -> Int64? {
        var earliest: Int64?
        for candidate in candidates {
            guard let candidate, candidate > playbackMs else { continue }
            earliest = earliest.map { min($0, candidate) } ?? candidate
        }
        return earliest
    }
}
