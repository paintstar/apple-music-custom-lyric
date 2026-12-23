import Foundation
import ShinAppleKit

// 未匹配邻行保序守卫：排除演职员/非人声标记行作为阻塞源，并对连带越过相邻未匹配演唱行的
// 单个或连续匹配行执行原子成组重锚，保护播放与展示顺序不倒挂。

extension WordTimingMergeService {

    private struct NeighborGuardContext {
        let context: MergePassContext
        let modifiedPositions: [Int]
        let nonVocalLineIndices: Set<Int>
        let nonBlockingForUnmatched: Set<Int>
    }

    static func enforceUnmatchedNeighborOrder(
        existingDocument: LyricDocument,
        context: MergePassContext,
        modifiedTargetPositions: [Int],
        mergedLines: inout [LyricLine]
    ) {
        guard !modifiedTargetPositions.isEmpty else { return }
        let nonVocalById = LyricMetadataLineClassifier.classifyLines(in: existingDocument)
        let nonVocalLineIndices = Set(
            existingDocument.lines.enumerated().compactMap { idx, line -> Int? in
                guard let reason = nonVocalById[line.id] else { return nil }
                return (reason == .creditMetadata || reason == .sectionOrNonVocalMarker) ? idx : nil
            }
        )
        guard areTimedLinesNonDecreasing(existingDocument.lines, excluding: nonVocalLineIndices) else {
            return
        }
        let matchedLineIndices = Set(modifiedTargetPositions.map { context.targets[$0].lineIndex })
        let nonBlockingForUnmatched = matchedLineIndices.union(nonVocalLineIndices)
        let guardCtx = NeighborGuardContext(
            context: context,
            modifiedPositions: modifiedTargetPositions,
            nonVocalLineIndices: nonVocalLineIndices,
            nonBlockingForUnmatched: nonBlockingForUnmatched
        )
        for posIdx in modifiedTargetPositions.indices {
            repairViolationIfNeeded(at: posIdx, guardCtx: guardCtx, mergedLines: &mergedLines)
        }
        for posIdx in modifiedTargetPositions.indices.reversed() {
            repairViolationIfNeeded(at: posIdx, guardCtx: guardCtx, mergedLines: &mergedLines)
        }
    }

    private static func repairViolationIfNeeded(
        at posIdx: Int,
        guardCtx: NeighborGuardContext,
        mergedLines: inout [LyricLine]
    ) {
        let tPos = guardCtx.modifiedPositions[posIdx]
        let target = guardCtx.context.targets[tPos]
        guard let match = guardCtx.context.preparedByTarget[tPos],
              !match.allowsOverlapWithPrevious,
              let currentStartMs = mergedLines[target.lineIndex].startMs
        else {
            return
        }
        let prevUnmatched = nearestStartMs(
            in: mergedLines, from: target.lineIndex, step: -1, excluding: guardCtx.nonBlockingForUnmatched
        )
        let nextUnmatched = nearestStartMs(
            in: mergedLines, from: target.lineIndex, step: 1, excluding: guardCtx.nonBlockingForUnmatched
        )
        if let prevUnmatched, currentStartMs < prevUnmatched {
            let range = expandRightBlockedGroup(from: posIdx, guardCtx: guardCtx, mergedLines: mergedLines)
            reanchorGroupAtomically(range: range, guardCtx: guardCtx, mergedLines: &mergedLines)
        } else if let nextUnmatched, currentStartMs > nextUnmatched {
            let range = expandLeftBlockedGroup(from: posIdx, guardCtx: guardCtx, mergedLines: mergedLines)
            reanchorGroupAtomically(range: range, guardCtx: guardCtx, mergedLines: &mergedLines)
        }
    }

    private static func expandRightBlockedGroup(
        from startIdx: Int,
        guardCtx: NeighborGuardContext,
        mergedLines: [LyricLine]
    ) -> ClosedRange<Int> {
        var endIdx = startIdx
        var anchorStart = guardCtx.context.targets[guardCtx.modifiedPositions[startIdx]].line.startMs ?? Int64.max
        while endIdx + 1 < guardCtx.modifiedPositions.count {
            let currLineIdx = guardCtx.context.targets[guardCtx.modifiedPositions[endIdx]].lineIndex
            let nextTarget = guardCtx.context.targets[guardCtx.modifiedPositions[endIdx + 1]]
            if hasBlockingUnmatchedBetween(currLineIdx, nextTarget.lineIndex, in: mergedLines, guardCtx: guardCtx) {
                break
            }
            guard let nextCurrent = mergedLines[nextTarget.lineIndex].startMs, nextCurrent < anchorStart else {
                break
            }
            endIdx += 1
            anchorStart = nextTarget.line.startMs ?? anchorStart
        }
        return startIdx...endIdx
    }

    private static func expandLeftBlockedGroup(
        from endIdx: Int,
        guardCtx: NeighborGuardContext,
        mergedLines: [LyricLine]
    ) -> ClosedRange<Int> {
        var startIdx = endIdx
        var anchorStart = guardCtx.context.targets[guardCtx.modifiedPositions[endIdx]].line.startMs ?? Int64.min
        while startIdx > 0 {
            let currLineIdx = guardCtx.context.targets[guardCtx.modifiedPositions[startIdx]].lineIndex
            let prevTarget = guardCtx.context.targets[guardCtx.modifiedPositions[startIdx - 1]]
            if hasBlockingUnmatchedBetween(prevTarget.lineIndex, currLineIdx, in: mergedLines, guardCtx: guardCtx) {
                break
            }
            guard let prevCurrent = mergedLines[prevTarget.lineIndex].startMs, prevCurrent > anchorStart else {
                break
            }
            startIdx -= 1
            anchorStart = prevTarget.line.startMs ?? anchorStart
        }
        return startIdx...endIdx
    }

    private static func hasBlockingUnmatchedBetween(
        _ lowerLineIdx: Int,
        _ upperLineIdx: Int,
        in lines: [LyricLine],
        guardCtx: NeighborGuardContext
    ) -> Bool {
        guard lowerLineIdx + 1 < upperLineIdx else { return false }
        for idx in (lowerLineIdx + 1)..<upperLineIdx {
            if !guardCtx.nonBlockingForUnmatched.contains(idx), lines[idx].startMs != nil {
                return true
            }
        }
        return false
    }

    private static func reanchorGroupAtomically(
        range: ClosedRange<Int>,
        guardCtx: NeighborGuardContext,
        mergedLines: inout [LyricLine]
    ) {
        let firstLineIdx = guardCtx.context.targets[guardCtx.modifiedPositions[range.lowerBound]].lineIndex
        let lastLineIdx = guardCtx.context.targets[guardCtx.modifiedPositions[range.upperBound]].lineIndex
        let prevAny = nearestStartMs(in: mergedLines, from: firstLineIdx, step: -1, excluding: guardCtx.nonVocalLineIndices)
        let nextAny = nearestStartMs(in: mergedLines, from: lastLineIdx, step: 1, excluding: guardCtx.nonVocalLineIndices)

        var proposed: [(lineIndex: Int, aligned: AlignedLineTiming)] = []
        proposed.reserveCapacity(range.count)
        var runningFloor = prevAny
        for idx in range {
            let tPos = guardCtx.modifiedPositions[idx]
            let target = guardCtx.context.targets[tPos]
            guard let targetStartMs = target.line.startMs,
                  let match = guardCtx.context.preparedByTarget[tPos],
                  let converted = convertPreparedTiming(match: match, offsets: guardCtx.context.offsets)
            else {
                return
            }
            if let floor = runningFloor, targetStartMs < floor { return }
            if idx == range.upperBound, let ceiling = nextAny, targetStartMs > ceiling { return }
            let (delta, overflow) = targetStartMs.subtractingReportingOverflow(converted.startMs)
            guard !overflow,
                  let reanchored = applyShiftDelta(
                      delta, startMs: converted.startMs, endMs: converted.endMs,
                      spans: converted.spans, previousMergedStartMs: runningFloor
                  )
            else {
                return
            }
            proposed.append((target.lineIndex, reanchored))
            runningFloor = reanchored.startMs
        }
        for item in proposed {
            mergedLines[item.lineIndex].startMs = item.aligned.startMs
            mergedLines[item.lineIndex].endMs = item.aligned.endMs
            mergedLines[item.lineIndex].wordSpans = item.aligned.wordSpans
        }
    }

    private static func nearestStartMs(
        in lines: [LyricLine],
        from lineIndex: Int,
        step: Int,
        excluding: Set<Int>?
    ) -> Int64? {
        var idx = lineIndex + step
        while idx >= 0 && idx < lines.count {
            if let excluding, excluding.contains(idx) {
                idx += step
                continue
            }
            if let startMs = lines[idx].startMs {
                return startMs
            }
            idx += step
        }
        return nil
    }

    private static func areTimedLinesNonDecreasing(_ lines: [LyricLine], excluding: Set<Int>) -> Bool {
        var previous: Int64?
        for (idx, line) in lines.enumerated() where !excluding.contains(idx) {
            guard let startMs = line.startMs else { continue }
            if let prev = previous, startMs < prev {
                return false
            }
            previous = startMs
        }
        return true
    }
}
