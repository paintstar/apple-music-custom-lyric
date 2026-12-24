import Foundation
import ShinAppleKit

// 词级规范等价对齐结果的零编造时间戳安全投影与 Pass 1.5 候选收集。

extension WordTimingMergeService {

    struct CanonicalLineProjection {
        let spans: [LyricWordSpan]
        let startMs: Int64
        let endMs: Int64?
    }

    private struct TrimmedSourceSpan {
        let spanIndex: Int
        let trimmedUTF16Range: Range<Int>
    }

    private struct TokenProjectionTarget {
        let tokens: [CanonicalToken]
        let keyUnits: [MatchKeyUnit]
        let graphemes: [GraphemeSlot]
        let utf16Units: [UInt16]
        let allowedRanges: [Range<Int>]?
        let enforceSingleSegmentPerGroup: Bool
    }

    private struct StepSpanGroup {
        let stepRange: ClosedRange<Int>
        let spanIndices: [Int]
    }

    // MARK: - 公开内部入口（全行 / 子切片 / outsideSegments / Pass 1.5）

    /// 全行词级规范等价投影（含跳过边缘叹词后的精确行起止时间，供 Pass 1.5 与 Pass 3 使用）。
    static func projectCanonicalLine(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> CanonicalLineProjection? {
        let targetTokens = tokenizeCanonical(text: target.line.text, keyUnits: target.keyUnits)
        let sourceTokens = tokenizeCanonical(text: source.line.text, keyUnits: source.keyUnits)
        let projTarget = TokenProjectionTarget(
            tokens: targetTokens,
            keyUnits: target.keyUnits,
            graphemes: target.graphemes,
            utf16Units: target.utf16Units,
            allowedRanges: nil,
            enforceSingleSegmentPerGroup: false
        )
        return projectCanonicalTokens(source: source, sourceTokens: sourceTokens, target: projTarget)
    }

    /// 全行词级规范等价投影（仅取 `spans` 便捷入口）。
    static func projectCanonicalWordSpans(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        projectCanonicalLine(from: source, onto: target)?.spans
    }

    /// 方案 A 主句回退：将主唱源词级规范投影到目标行的 `outsideSegments`（禁止单 span 跨括号间隔，
    /// 且标点吸收严格限制在 `outsideSegments` 范围内）。
    static func projectCanonicalOntoOutsideSegments(
        source: SourceLineEntry,
        layout: ParenthesizedLayout,
        target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        let targetTokens = tokenizeOutsideSegments(
            text: target.line.text,
            keyUnits: target.keyUnits,
            outsideSegments: layout.outsideSegments
        )
        let sourceTokens = tokenizeCanonical(text: source.line.text, keyUnits: source.keyUnits)
        let projTarget = TokenProjectionTarget(
            tokens: targetTokens,
            keyUnits: target.keyUnits,
            graphemes: target.graphemes,
            utf16Units: target.utf16Units,
            allowedRanges: layout.outsideSegments.map(\.utf16Range),
            enforceSingleSegmentPerGroup: true
        )
        return projectCanonicalTokens(source: source, sourceTokens: sourceTokens, target: projTarget)?.spans
    }

    /// 方案 A 括号段回退：将子 `x-bg` 词级规范投影到目标行指定括号段，标点吸收限于 `paren.outerUTF16Range`。
    static func projectCanonicalOntoParenSegment(
        source: SourceLineEntry,
        paren: ParenSegment,
        target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        let targetTokens = tokenizeCanonical(
            text: target.line.text,
            keyUnits: target.keyUnits,
            within: paren.innerUTF16Range
        )
        let sourceTokens = tokenizeCanonical(text: source.line.text, keyUnits: source.keyUnits)
        let projTarget = TokenProjectionTarget(
            tokens: targetTokens,
            keyUnits: target.keyUnits,
            graphemes: target.graphemes,
            utf16Units: target.utf16Units,
            allowedRanges: [paren.outerUTF16Range],
            enforceSingleSegmentPerGroup: false
        )
        return projectCanonicalTokens(source: source, sourceTokens: sourceTokens, target: projTarget)?.spans
    }

    /// Pass 1.5：在间隙中枚举所有词级规范等价 1:1 候选（遵守 `PrimaryPairGuard` 跨段偏差守卫）。
    static func collectTokenCanonicalCandidates(
        tPos: Int,
        state: GapSearchState,
        pairGuard: PrimaryPairGuard,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        let target = state.context.targets[tPos]
        let targetTokens = tokenizeCanonical(text: target.line.text, keyUnits: target.keyUnits)
        guard !targetTokens.isEmpty, targetTokens.count <= maxCanonicalTokensPerLine else { return }

        let projTarget = TokenProjectionTarget(
            tokens: targetTokens,
            keyUnits: target.keyUnits,
            graphemes: target.graphemes,
            utf16Units: target.utf16Units,
            allowedRanges: nil,
            enforceSingleSegmentPerGroup: false
        )
        for sPos in state.searchSources where !state.consumedSources.contains(sPos) {
            if candidates.count > limit { return }
            let source = state.context.sources[sPos]
            guard pairGuard.isAllowed(target: target, targetPos: tPos, source: source, sourcePos: sPos) else {
                continue
            }
            let sourceTokens = state.cachedSourceTokens[sPos]
                ?? tokenizeCanonical(text: source.line.text, keyUnits: source.keyUnits)
            guard let projection = projectCanonicalTokens(
                source: source, sourceTokens: sourceTokens, target: projTarget
            ) else {
                continue
            }
            let match = PreparedMatch(
                targetPos: tPos,
                sourceStartMs: projection.startMs,
                sourceEndMs: projection.endMs,
                projectedSpans: projection.spans,
                sourceLineText: source.line.text,
                anchorMinSourcePos: sPos,
                anchorMaxSourcePos: sPos,
                consumedSourcePositions: [sPos]
            )
            let penalty = candidateTimePenaltyMs(
                target: target,
                sourcePositions: [sPos],
                sources: state.context.sources,
                coarseBaselineShiftMs: pairGuard.coarseBaselineShiftMs
            )
            candidates.append(
                GapCandidate(
                    targetRange: tPos..<(tPos + 1),
                    anchorSourceRange: sPos...sPos,
                    matches: [match],
                    planPriority: 2,
                    primaryTargetCount: source.isBackground ? 0 : 1,
                    timePenaltyMs: penalty
                )
            )
        }
    }

    // MARK: - 零编造时间戳投影

    private static func projectCanonicalTokens(
        source: SourceLineEntry,
        sourceTokens: [CanonicalToken],
        target: TokenProjectionTarget
    ) -> CanonicalLineProjection? {
        guard let steps = alignCanonicalTokens(
            targetTokens: target.tokens,
            sourceTokens: sourceTokens,
            targetKeyUnits: target.keyUnits,
            sourceKeyUnits: source.keyUnits
        ),
              let firstStep = steps.first,
              let lastStep = steps.last,
              let trimmedSpans = computeTrimmedSourceSpans(source: source)
        else {
            return nil
        }
        let stepGroups = groupStepsByOverlappingSpans(steps: steps, trimmedSpans: trimmedSpans)
        var projected: [LyricWordSpan] = []
        projected.reserveCapacity(source.wordSpans.count)

        for group in stepGroups where !group.spanIndices.isEmpty {
            guard appendProjectedStepGroup(
                group: group, steps: steps, source: source, target: target, into: &projected
            ) else {
                return nil
            }
        }
        guard !projected.isEmpty else { return nil }
        let effectiveAllowed = clippedAllowedRangesForBoundarySkip(
            firstStep: firstStep, lastStep: lastStep, target: target
        )
        let absorbed = absorbAdjacentPunctuation(
            projected, graphemes: target.graphemes, allowedRanges: effectiveAllowed
        )
        guard let validated = validateProjectedSpans(absorbed, against: target.utf16Units) else {
            return nil
        }
        let skippedLeadingSource = firstStep.sourceTokenRange.lowerBound > 0
        let skippedTrailingSource = lastStep.sourceTokenRange.upperBound < sourceTokens.count
        let startMs = skippedLeadingSource ? (validated.map(\.startMs).min() ?? source.startMs) : source.startMs
        let endMs = skippedTrailingSource ? validated.map(\.endMs).max() : source.line.endMs
        return CanonicalLineProjection(spans: validated, startMs: startMs, endMs: endMs)
    }

    /// 当目标句首/句尾存在被跳过的叹词 token 时，裁剪标点吸收边界，避免把被跳过的叹词或其紧随标点吸进核心词段。
    private static func clippedAllowedRangesForBoundarySkip(
        firstStep: CanonicalAlignStep,
        lastStep: CanonicalAlignStep,
        target: TokenProjectionTarget
    ) -> [Range<Int>]? {
        let firstIdx = firstStep.targetTokenRange.lowerBound
        let lastUpper = lastStep.targetTokenRange.upperBound
        guard firstIdx > 0 || lastUpper < target.tokens.count else {
            return target.allowedRanges
        }
        var clipLower = 0
        if firstIdx > 0 {
            var slotByStart: [Int: GraphemeSlot] = [:]
            for slot in target.graphemes { slotByStart[slot.utf16Start] = slot }
            var cursor = target.tokens[firstIdx - 1].utf16Range.upperBound
            let firstAlignedStart = firstStep.targetUTF16Range.lowerBound
            while let slot = slotByStart[cursor],
                  slot.isAbsorbable, !slot.isOpeningPunctuation, slot.utf16End <= firstAlignedStart {
                cursor = slot.utf16End
            }
            clipLower = cursor
        }
        var clipUpper = target.utf16Units.count
        if lastUpper < target.tokens.count {
            var slotByEnd: [Int: GraphemeSlot] = [:]
            for slot in target.graphemes { slotByEnd[slot.utf16End] = slot }
            var cursor = target.tokens[lastUpper].utf16Range.lowerBound
            let lastAlignedEnd = lastStep.targetUTF16Range.upperBound
            while let slot = slotByEnd[cursor],
                  slot.isAbsorbable, slot.isOpeningPunctuation, slot.utf16Start >= lastAlignedEnd {
                cursor = slot.utf16Start
            }
            clipUpper = cursor
        }
        let clipRange = clipLower..<max(clipLower, clipUpper)
        guard let existingRanges = target.allowedRanges else {
            return [clipRange]
        }
        return existingRanges.compactMap { range in
            let lo = max(range.lowerBound, clipRange.lowerBound)
            let hi = min(range.upperBound, clipRange.upperBound)
            return lo < hi ? (lo..<hi) : nil
        }
    }

    private static func appendProjectedStepGroup(
        group: StepSpanGroup,
        steps: [CanonicalAlignStep],
        source: SourceLineEntry,
        target: TokenProjectionTarget,
        into projected: inout [LyricWordSpan]
    ) -> Bool {
        if target.enforceSingleSegmentPerGroup {
            let firstSeg = target.tokens[steps[group.stepRange.lowerBound].targetTokenRange.lowerBound].segmentIndex
            let lastSeg = target.tokens[steps[group.stepRange.upperBound].targetTokenRange.upperBound - 1].segmentIndex
            guard firstSeg == lastSeg else { return false }
        }
        let groupSpans = group.spanIndices.map { source.wordSpans[$0] }
        if group.stepRange.count == 1,
           let exactSubSpans = projectExactSingleStepSubSpans(
               step: steps[group.stepRange.lowerBound],
               groupSpans: groupSpans,
               source: source,
               targetKeyUnits: target.keyUnits
           ) {
            return exactSubSpans.allSatisfy { appendOrMergeProjectedSpan($0, into: &projected) }
        }
        let targetStart = steps[group.stepRange.lowerBound].targetUTF16Range.lowerBound
        let targetEnd = steps[group.stepRange.upperBound].targetUTF16Range.upperBound
        guard let minStart = groupSpans.map(\.startMs).min(),
              let maxEnd = groupSpans.map(\.endMs).max()
        else {
            return false
        }
        let mergedSpan = LyricWordSpan(
            utf16Location: targetStart,
            utf16Length: targetEnd - targetStart,
            startMs: minStart,
            endMs: maxEnd
        )
        return appendOrMergeProjectedSpan(mergedSpan, into: &projected)
    }

    private static func computeTrimmedSourceSpans(source: SourceLineEntry) -> [TrimmedSourceSpan]? {
        var nonSpaceRanges: [Range<Int>] = []
        var cursor = 0
        for ch in source.line.text {
            let start = cursor
            let end = start + ch.utf16.count
            cursor = end
            if !ch.isWhitespace {
                nonSpaceRanges.append(start..<end)
            }
        }
        var result: [TrimmedSourceSpan] = []
        result.reserveCapacity(source.wordSpans.count)
        var previousEnd = 0
        for (idx, span) in source.wordSpans.enumerated() {
            guard let rawEnd = validatedSourceSpanEnd(
                span: span, previousEnd: previousEnd, limit: source.utf16Units.count
            ) else {
                return nil
            }
            previousEnd = rawEnd
            if let trimmed = clippedNonSpaceRange(span.utf16Location..<rawEnd, nonSpaceRanges: nonSpaceRanges) {
                result.append(TrimmedSourceSpan(spanIndex: idx, trimmedUTF16Range: trimmed))
            }
        }
        return result
    }

    private static func clippedNonSpaceRange(
        _ spanRange: Range<Int>,
        nonSpaceRanges: [Range<Int>]
    ) -> Range<Int>? {
        var trimStart: Int?
        var trimEnd: Int?
        for range in nonSpaceRanges {
            if range.upperBound <= spanRange.lowerBound { continue }
            if range.lowerBound >= spanRange.upperBound { break }
            let clippedStart = max(range.lowerBound, spanRange.lowerBound)
            let clippedEnd = min(range.upperBound, spanRange.upperBound)
            if clippedEnd > clippedStart {
                if trimStart == nil { trimStart = clippedStart }
                trimEnd = clippedEnd
            }
        }
        guard let trimStart, let trimEnd, trimEnd > trimStart else { return nil }
        return trimStart..<trimEnd
    }

    private static func groupStepsByOverlappingSpans(
        steps: [CanonicalAlignStep],
        trimmedSpans: [TrimmedSourceSpan]
    ) -> [StepSpanGroup] {
        var spanIndicesByStep = Array(repeating: [Int](), count: steps.count)
        var linkedWithNext = Array(repeating: false, count: steps.count)

        for item in trimmedSpans {
            guard let hitRange = overlappingStepRange(for: item.trimmedUTF16Range, in: steps) else {
                continue
            }
            for stepIdx in hitRange {
                spanIndicesByStep[stepIdx].append(item.spanIndex)
            }
            for stepIdx in hitRange.lowerBound..<hitRange.upperBound {
                linkedWithNext[stepIdx] = true
            }
        }
        return buildMergedStepGroups(
            stepCount: steps.count,
            spanIndicesByStep: spanIndicesByStep,
            linkedWithNext: linkedWithNext
        )
    }

    private static func overlappingStepRange(
        for trimmedRange: Range<Int>,
        in steps: [CanonicalAlignStep]
    ) -> ClosedRange<Int>? {
        var firstHit: Int?
        var lastHit: Int?
        for (stepIdx, step) in steps.enumerated() where step.sourceUTF16Range.overlaps(trimmedRange) {
            if firstHit == nil { firstHit = stepIdx }
            lastHit = stepIdx
        }
        guard let firstHit, let lastHit else { return nil }
        return firstHit...lastHit
    }

    private static func buildMergedStepGroups(
        stepCount: Int,
        spanIndicesByStep: [[Int]],
        linkedWithNext: [Bool]
    ) -> [StepSpanGroup] {
        var groups: [StepSpanGroup] = []
        var idx = 0
        while idx < stepCount {
            let start = idx
            while idx + 1 < stepCount, linkedWithNext[idx] {
                idx += 1
            }
            let end = idx
            var seen = Set<Int>()
            var combined: [Int] = []
            for stepIdx in start...end {
                for spanIdx in spanIndicesByStep[stepIdx] where seen.insert(spanIdx).inserted {
                    combined.append(spanIdx)
                }
            }
            combined.sort()
            groups.append(StepSpanGroup(stepRange: start...end, spanIndices: combined))
            idx += 1
        }
        return groups
    }

    private static func projectExactSingleStepSubSpans(
        step: CanonicalAlignStep,
        groupSpans: [LyricWordSpan],
        source: SourceLineEntry,
        targetKeyUnits: [MatchKeyUnit]
    ) -> [LyricWordSpan]? {
        guard step.isExactUnits,
              let srcUnitRange = step.sourceUnitRange,
              let tgtUnitRange = step.targetUnitRange
        else {
            return nil
        }
        return projectWordSpansByUnits(
            sourceSpans: groupSpans,
            sourceUTF16Count: source.utf16Units.count,
            sourceUnits: source.keyUnits[srcUnitRange],
            targetUnits: targetKeyUnits[tgtUnitRange]
        )
    }
}
