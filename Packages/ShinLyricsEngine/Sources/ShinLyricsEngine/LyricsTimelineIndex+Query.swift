import Foundation

extension LyricsTimelineIndex {
    struct BuiltTimeline {
        let groups: [Group]
        let visibleSpans: [VisibleSpan]
        let prefixMaxEndMs: [Int64?]
    }

    // MARK: - 当前行与等待区间查询

    /// 查询 `playbackMs` 时刻应显示的内容（纯查询，不接触播放器）。
    ///
    /// 规则：
    /// - 不含显式 `endMs` 的文档（经典 LRC）：100% 沿用单组左闭右开规则；
    /// - 含显式 `endMs` 的文档：
    ///   - 支持重叠多行（对唱、主唱+背景和声），返回全部满足活跃条件的非空打轴行（保持文档来源顺序）；
    ///   - 所有已开始行均已超过 `effectiveEndMs` 且距下一非空可见行起点 `>= 3,000ms`，或已超过末句显式终点时，返回 `.cleared`；
    ///   - 显式句间间隙 `< 3,000ms`（正常换气间隙）保持上一活跃行避免闪烁；
    /// - `playbackMs` 为 nil、负数，或 `durationMs` 已知且 `playbackMs >= durationMs` 一律返回 `.noCurrentLine`。
    @discardableResult
    public func query(playbackMs: Int64?, durationMs: Int64?) -> LyricsTimelineQueryResult {
        guard let playbackMs, playbackMs >= 0 else {
            return .noCurrentLine
        }
        if hasExplicitEndMs {
            return queryWithExplicitEnd(playbackMs: playbackMs, durationMs: durationMs)
        }
        return queryClassic(playbackMs: playbackMs, durationMs: durationMs)
    }

    /// 当前是否位于有明确下一句的前奏/空白段。连续空白组共用稳定区间，
    /// 未知或负位置、曲末、无后续歌词的尾奏均返回 nil。
    public func waitingInterval(playbackMs: Int64?, durationMs: Int64?) -> LyricsWaitingInterval? {
        guard let playbackMs, playbackMs >= 0 else { return nil }
        if let durationMs, playbackMs >= durationMs { return nil }
        var low = 0
        var high = waitingIntervals.count
        while low < high {
            let mid = low + (high - low) / 2
            if waitingIntervals[mid].startMs <= playbackMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else { return nil }
        let interval = waitingIntervals[low - 1]
        guard playbackMs < interval.endMs else { return nil }
        // 下一句恰好在曲末或曲末之后也无法实际进入，不展示虚假的开唱等待。
        if let durationMs, interval.endMs >= durationMs { return nil }
        return interval
    }

    // MARK: - 查询私有实现

    /// 二分查找：最右一个 `startMs <= playbackMs` 的组；首组之前返回 nil。
    func groupIndex(atOrBefore playbackMs: Int64) -> Int? {
        var low = 0
        var high = groups.count - 1
        var found: Int?
        while low <= high {
            let mid = low + (high - low) / 2
            if groups[mid].startMs <= playbackMs {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    private func queryClassic(playbackMs: Int64, durationMs: Int64?) -> LyricsTimelineQueryResult {
        guard let groupIndex = groupIndex(atOrBefore: playbackMs) else {
            return .noCurrentLine
        }
        if isPastKnownEnd(groupIndex: groupIndex, playbackMs: playbackMs, durationMs: durationMs) {
            return .noCurrentLine
        }
        let group = groups[groupIndex]
        if group.isClear {
            return .cleared(boundary: LyricsTimelineClearBoundary(
                startMs: group.startMs,
                lineIds: group.lines.map(\.id)
            ))
        }
        return .current(lines: group.lines)
    }

    private func queryWithExplicitEnd(playbackMs: Int64, durationMs: Int64?) -> LyricsTimelineQueryResult {
        if let durationMs, playbackMs >= durationMs {
            return .noCurrentLine
        }
        guard let currentGroupIndex = groupIndex(atOrBefore: playbackMs) else {
            return .noCurrentLine
        }
        guard let lastVisibleIndex = lastVisibleSpanIndex(atOrBefore: playbackMs) else {
            let group = groups[currentGroupIndex]
            if group.isClear {
                return .cleared(boundary: LyricsTimelineClearBoundary(
                    startMs: group.startMs,
                    lineIds: group.lines.map(\.id)
                ))
            }
            return .noCurrentLine
        }

        let activeLines = collectActiveVisibleLines(from: lastVisibleIndex, playbackMs: playbackMs)
        if !activeLines.isEmpty {
            return .current(lines: activeLines)
        }

        guard let lastEndedMs = prefixMaxEndMs[lastVisibleIndex] else {
            return .noCurrentLine
        }

        let currentGroup = groups[currentGroupIndex]
        if currentGroup.isClear && currentGroup.startMs >= lastEndedMs {
            return .cleared(boundary: LyricsTimelineClearBoundary(
                startMs: currentGroup.startMs,
                lineIds: currentGroup.lines.map(\.id)
            ))
        }

        let nextVisibleIndex = lastVisibleIndex + 1
        if nextVisibleIndex >= visibleSpans.count {
            return .cleared(boundary: LyricsTimelineClearBoundary(startMs: lastEndedMs, lineIds: []))
        }

        let nextStartMs = visibleSpans[nextVisibleIndex].line.effectiveStartMs
        let gap = nextStartMs.subtractingReportingOverflow(lastEndedMs)
        if !gap.overflow && gap.partialValue >= LyricsWaitingInterval.minimumIndicatorDurationMs {
            return .cleared(boundary: LyricsTimelineClearBoundary(startMs: lastEndedMs, lineIds: []))
        }

        let heldLines = collectEndedVisibleLines(from: lastVisibleIndex, matchingEndMs: lastEndedMs)
        return heldLines.isEmpty ? .noCurrentLine : .current(lines: heldLines)
    }

    /// 二分查找：最右一个 `line.effectiveStartMs <= playbackMs` 的可见行。
    func lastVisibleSpanIndex(atOrBefore playbackMs: Int64) -> Int? {
        var low = 0
        var high = visibleSpans.count - 1
        var found: Int?
        while low <= high {
            let mid = low + (high - low) / 2
            if visibleSpans[mid].line.effectiveStartMs <= playbackMs {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    private func collectActiveVisibleLines(from lastIndex: Int, playbackMs: Int64) -> [LyricsTimelineLine] {
        var active: [VisibleSpan] = []
        var index = lastIndex
        while index >= 0 {
            if let maxEnd = prefixMaxEndMs[index], maxEnd <= playbackMs {
                break
            }
            let span = visibleSpans[index]
            if span.activeEndMs == nil || span.activeEndMs! > playbackMs {
                active.append(span)
            }
            index -= 1
        }
        active.sort { $0.sourceOrder < $1.sourceOrder }
        return active.map(\.line)
    }

    private func collectEndedVisibleLines(from lastIndex: Int, matchingEndMs targetEndMs: Int64) -> [LyricsTimelineLine] {
        var held: [VisibleSpan] = []
        var index = lastIndex
        while index >= 0 {
            if let maxEnd = prefixMaxEndMs[index], maxEnd < targetEndMs {
                break
            }
            let span = visibleSpans[index]
            if span.activeEndMs == targetEndMs {
                held.append(span)
            }
            index -= 1
        }
        held.sort { $0.sourceOrder < $1.sourceOrder }
        return held.map(\.line)
    }

    /// 末组边界：duration 已知且 playbackMs 已到达/越过结束时，歌曲已结束。
    /// 非末组区间连续（`< 下一组开始`），不受该规则影响；数据矛盾（时长早于末组起点）
    /// 时同样返回已结束，不虚构行。
    private func isPastKnownEnd(groupIndex: Int, playbackMs: Int64, durationMs: Int64?) -> Bool {
        guard groupIndex == groups.count - 1, let durationMs else { return false }
        return playbackMs >= durationMs
    }

    // MARK: - 索引构建

    /// 按有效起点分组，并在含显式 `endMs` 文档中一并构建可见区间表与前缀最大终点数组。
    static func buildTimeline(
        entries: [TimedEntry],
        sourceOffsetMs: Int64,
        userDelayMs: Int64,
        hasExplicitEndMs: Bool
    ) -> BuiltTimeline {
        var buckets: [Int64: [(sourceOrder: Int, line: LyricsTimelineLine)]] = [:]
        buckets.reserveCapacity(entries.count)
        for entry in entries {
            let effectiveStart = effectiveTimeMs(
                rawMs: entry.rawStartMs,
                sourceOffsetMs: sourceOffsetMs,
                userDelayMs: userDelayMs
            )
            let effectiveEnd = entry.rawEndMs.map {
                effectiveTimeMs(rawMs: $0, sourceOffsetMs: sourceOffsetMs, userDelayMs: userDelayMs)
            }
            let line = LyricsTimelineLine(
                id: entry.id,
                text: entry.text,
                effectiveStartMs: effectiveStart,
                effectiveEndMs: effectiveEnd,
                agentId: entry.agentId,
                isBackground: entry.isBackground
            )
            buckets[effectiveStart, default: []].append((entry.sourceOrder, line))
        }

        let sortedStarts = buckets.keys.sorted()
        var groups: [Group] = []
        groups.reserveCapacity(sortedStarts.count)
        for start in sortedStarts {
            let items = buckets[start] ?? []
            let lines = items.map(\.line)
            groups.append(Group(startMs: start, isClear: lines.allSatisfy(\.isBlank), lines: lines))
        }

        guard hasExplicitEndMs else {
            return BuiltTimeline(groups: groups, visibleSpans: [], prefixMaxEndMs: [])
        }

        var visibleSpans: [VisibleSpan] = []
        visibleSpans.reserveCapacity(entries.count)
        var prefixMaxEndMs: [Int64?] = []
        prefixMaxEndMs.reserveCapacity(entries.count)
        var runningMaxEnd: Int64?
        var runningHasOpenEnd = false

        for (groupIndex, start) in sortedStarts.enumerated() {
            guard !groups[groupIndex].isClear else { continue }
            let nextGroupStartMs: Int64? = (groupIndex + 1 < groups.count) ? groups[groupIndex + 1].startMs : nil
            let items = buckets[start] ?? []
            for item in items where !item.line.isBlank {
                let activeEndMs: Int64?
                if let explicitEnd = item.line.effectiveEndMs {
                    activeEndMs = max(item.line.effectiveStartMs, explicitEnd)
                } else {
                    activeEndMs = nextGroupStartMs
                }
                visibleSpans.append(VisibleSpan(
                    sourceOrder: item.sourceOrder,
                    line: item.line,
                    activeEndMs: activeEndMs
                ))
                if let activeEndMs {
                    if !runningHasOpenEnd {
                        runningMaxEnd = runningMaxEnd.map { max($0, activeEndMs) } ?? activeEndMs
                    }
                } else {
                    runningHasOpenEnd = true
                    runningMaxEnd = nil
                }
                prefixMaxEndMs.append(runningHasOpenEnd ? nil : runningMaxEnd)
            }
        }

        return BuiltTimeline(groups: groups, visibleSpans: visibleSpans, prefixMaxEndMs: prefixMaxEndMs)
    }

    private struct WaitingScanState {
        var hasVisibleGroup = false
        var clearStartMs: Int64?
        var anchorLineId: UUID?
        var segmentHasOpenEnd = false
        var segmentMaxEndMs: Int64?
    }

    /// 建索引时一次合并空白段与显式 `endMs` 段间空白，播放采样只需二分查找，不反复扫描歌词。
    static func buildWaitingIntervals(groups: [Group]) -> [LyricsWaitingInterval] {
        var result: [LyricsWaitingInterval] = []
        var state = WaitingScanState()

        for group in groups {
            if group.isClear {
                if state.clearStartMs == nil {
                    state.clearStartMs = group.startMs
                    state.anchorLineId = group.lines.first?.id
                }
                state.segmentHasOpenEnd = false
                continue
            }

            if let nextLine = group.lines.first(where: { !$0.isBlank }),
               let interval = makeWaitingInterval(
                   forGroupStartMs: group.startMs,
                   nextLineId: nextLine.id,
                   state: state
               ) {
                result.append(interval)
            }

            state.hasVisibleGroup = true
            state.clearStartMs = nil
            state.anchorLineId = nil
            var groupHasOpenEnd = false
            for line in group.lines where !line.isBlank {
                if let endMs = line.effectiveEndMs {
                    let clampedEnd = max(line.effectiveStartMs, endMs)
                    state.segmentMaxEndMs = state.segmentMaxEndMs.map { max($0, clampedEnd) } ?? clampedEnd
                } else {
                    groupHasOpenEnd = true
                }
            }
            state.segmentHasOpenEnd = groupHasOpenEnd
        }
        return result
    }

    private static func makeWaitingInterval(
        forGroupStartMs groupStartMs: Int64,
        nextLineId: UUID,
        state: WaitingScanState
    ) -> LyricsWaitingInterval? {
        if !state.hasVisibleGroup {
            guard groupStartMs > 0 else { return nil }
            return LyricsWaitingInterval(
                startMs: 0,
                endMs: groupStartMs,
                nextLineId: nextLineId,
                anchorLineId: state.anchorLineId,
                kind: .prelude
            )
        }

        if let explicitClearStart = state.clearStartMs {
            let effectiveStart = state.segmentMaxEndMs.map { max(explicitClearStart, $0) } ?? explicitClearStart
            let clampedStart = max(0, effectiveStart)
            guard clampedStart < groupStartMs else { return nil }
            return LyricsWaitingInterval(
                startMs: clampedStart,
                endMs: groupStartMs,
                nextLineId: nextLineId,
                anchorLineId: state.anchorLineId,
                kind: .interlude
            )
        }

        if !state.segmentHasOpenEnd, let prevEndMs = state.segmentMaxEndMs, prevEndMs < groupStartMs {
            let clampedStart = max(0, prevEndMs)
            guard clampedStart < groupStartMs else { return nil }
            return LyricsWaitingInterval(
                startMs: clampedStart,
                endMs: groupStartMs,
                nextLineId: nextLineId,
                anchorLineId: nil,
                kind: .interlude
            )
        }

        return nil
    }
}
