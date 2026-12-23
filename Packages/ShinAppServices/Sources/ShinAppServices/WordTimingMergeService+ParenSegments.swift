import Foundation
import ShinAppleKit

// 顶层括号分段解析、局部安全投影，以及依赖括号分段的锚点间隙复合方案（方案 A / D1 / D2）。

extension WordTimingMergeService {

    struct OutsideSegment {
        let utf16Range: Range<Int>
        let units: [MatchKeyUnit]
    }

    struct ParenSegment {
        let outerUTF16Range: Range<Int>
        let innerUTF16Range: Range<Int>
        let units: [MatchKeyUnit]
    }

    struct ParenthesizedLayout {
        let outsideSegments: [OutsideSegment]
        let parenSegments: [ParenSegment]
        let outsideUnits: [MatchKeyUnit]
        /// 与 `outsideUnits` 等长，标记每个 unit 归属第几个 `outsideSegments`。
        let outsideSegmentIndexByUnit: [Int]
    }

    private struct OpenParenState {
        let outerStart: Int
        let innerStart: Int
    }

    private struct RawParenRange {
        let outer: Range<Int>
        let inner: Range<Int>
    }

    private enum OutsideSpanClassification {
        case parenOnly
        case outsideOnly(firstOffset: Int, lastOffset: Int)
        case mixedBoundary
    }

    /// 扫描顶层配对 `(...)` 与 `（...）`（拒绝嵌套、未闭合或错配括号）。
    /// 返回 nil 表示不含合法顶层括号分段或任一括号段为空。
    static func splitParenthesizedSegments(
        text: String,
        keyUnits: [MatchKeyUnit],
        graphemes _: [GraphemeSlot]
    ) -> ParenthesizedLayout? {
        guard let parsed = scanRawParenRanges(in: text) else { return nil }
        var parenSegments: [ParenSegment] = []
        parenSegments.reserveCapacity(parsed.ranges.count)
        for pair in parsed.ranges {
            let innerUnits = units(in: keyUnits, within: pair.inner)
            guard !innerUnits.isEmpty else { return nil }
            parenSegments.append(
                ParenSegment(outerUTF16Range: pair.outer, innerUTF16Range: pair.inner, units: innerUnits)
            )
        }

        var outsideSegments: [OutsideSegment] = []
        var outsideUnits: [MatchKeyUnit] = []
        var outsideSegmentIndexByUnit: [Int] = []
        var outStart = 0
        for pair in parsed.ranges {
            if outStart < pair.outer.lowerBound {
                appendOutsideSegmentIfNonEmpty(
                    range: outStart..<pair.outer.lowerBound,
                    allUnits: keyUnits,
                    outsideSegments: &outsideSegments,
                    outsideUnits: &outsideUnits,
                    outsideSegmentIndexByUnit: &outsideSegmentIndexByUnit
                )
            }
            outStart = pair.outer.upperBound
        }
        if outStart < parsed.totalUTF16 {
            appendOutsideSegmentIfNonEmpty(
                range: outStart..<parsed.totalUTF16,
                allUnits: keyUnits,
                outsideSegments: &outsideSegments,
                outsideUnits: &outsideUnits,
                outsideSegmentIndexByUnit: &outsideSegmentIndexByUnit
            )
        }

        return ParenthesizedLayout(
            outsideSegments: outsideSegments,
            parenSegments: parenSegments,
            outsideUnits: outsideUnits,
            outsideSegmentIndexByUnit: outsideSegmentIndexByUnit
        )
    }

    /// 将源行词段安全投影到目标行的 `outsideSegments`（禁止单 span 跨越括号间隔，
    /// 且标点吸收严格限制在 `outsideSegments` 范围内，绝不拉伸或抢夺括号内容）。
    static func projectSourceOntoOutsideSegments(
        source: SourceLineEntry,
        layout: ParenthesizedLayout,
        targetGraphemes: [GraphemeSlot],
        targetUTF16Units: [UInt16]
    ) -> [LyricWordSpan]? {
        guard !layout.outsideUnits.isEmpty else { return nil }
        let segmentIndexByUnit = layout.outsideSegmentIndexByUnit
        guard let rawProjected = projectWordSpansByUnits(
            sourceSpans: source.wordSpans,
            sourceUTF16Count: source.utf16Units.count,
            sourceUnits: source.keyUnits[...],
            targetUnits: layout.outsideUnits[...],
            validateUnitRange: { firstOffset, lastOffset in
                segmentIndexByUnit[firstOffset] == segmentIndexByUnit[lastOffset]
            }
        ) else {
            return nil
        }
        let absorbed = absorbAdjacentPunctuation(
            rawProjected,
            graphemes: targetGraphemes,
            allowedRanges: layout.outsideSegments.map(\.utf16Range)
        )
        return validateProjectedSpans(absorbed, against: targetUTF16Units)
    }

    /// 方案 D2 投影：仅筛选完整落在源行 `outsideSegments` 内的词段投影到目标行，
    /// 任一词段横跨括号内外时返回 nil（绝不拆词编造时间）。
    static func projectSourceOutsideOntoTarget(
        source: SourceLineEntry,
        sourceLayout: ParenthesizedLayout,
        target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        guard sourceLayout.outsideUnits.count >= 2,
              unitsEqual(sourceLayout.outsideUnits, target.keyUnits)
        else {
            return nil
        }
        let outsideOffsets = mapOutsideUnitOffsets(sourceUnits: source.keyUnits, sourceLayout: sourceLayout)
        var projected: [LyricWordSpan] = []
        projected.reserveCapacity(source.wordSpans.count)
        var previousSourceEnd = 0
        var unitCursor = 0

        for span in source.wordSpans {
            guard let rawEnd = validatedSourceSpanEnd(
                span: span, previousEnd: previousSourceEnd, limit: source.utf16Units.count
            ) else {
                return nil
            }
            previousSourceEnd = rawEnd
            let unitRange = advanceUnitRange(
                in: source.keyUnits, cursor: &unitCursor, startUTF16: span.utf16Location, endUTF16: rawEnd
            )
            guard !unitRange.isEmpty else { continue }
            switch classifyOutsideSpan(unitRange: unitRange, outsideOffsets: outsideOffsets) {
            case .parenOnly:
                continue
            case .mixedBoundary:
                return nil
            case .outsideOnly(let firstOffset, let lastOffset):
                let targetStart = target.keyUnits[firstOffset].utf16Start
                let targetEnd = target.keyUnits[lastOffset].utf16End
                let candidate = LyricWordSpan(
                    utf16Location: targetStart,
                    utf16Length: targetEnd - targetStart,
                    startMs: span.startMs,
                    endMs: span.endMs
                )
                guard appendOrMergeProjectedSpan(candidate, into: &projected) else { return nil }
            }
        }
        guard !projected.isEmpty else { return nil }
        let absorbed = absorbAdjacentPunctuation(projected, graphemes: target.graphemes)
        return validateProjectedSpans(absorbed, against: target.utf16Units)
    }

    // MARK: - 方案 A：主句 + 同 parentLineId 子 x-bg 联合投影（全表查找跨锚点子 x-bg）

    static func collectPlanACandidates(
        tPos: Int,
        state: GapSearchState,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        let target = state.context.targets[tPos]
        guard let layout = splitParenthesizedSegments(
            text: target.line.text, keyUnits: target.keyUnits, graphemes: target.graphemes
        ), !layout.outsideUnits.isEmpty else {
            return
        }

        for mainPos in state.searchSources where !state.consumedSources.contains(mainPos) {
            if candidates.count > limit { return }
            let mainSource = state.context.sources[mainPos]
            guard !mainSource.isBackground else { continue }
            // TTMLParser 按 startMs 重排全曲：若尾随 x-bg 起唱晚于下一主句，
            // 它可能排在当前间隙或下一锚点之后；按唯一 parentLineId 全表查找并排除已消费源。
            let childPositions = state.context.sources.indices.filter { sPos in
                !state.consumedSources.contains(sPos)
                    && state.context.sources[sPos].isBackground
                    && state.context.sources[sPos].parentLineId == mainSource.line.id
            }
            guard childPositions.count >= layout.parenSegments.count,
                  let outsideSpans = projectPlanAOutside(mainSource: mainSource, layout: layout, target: target),
                  let childResult = matchAndProjectBackgroundSubsequence(
                      childPositions: childPositions,
                      parenSegments: layout.parenSegments,
                      target: target,
                      sources: state.context.sources
                  ),
                  let match = finalizePlanAMatch(
                      tPos: tPos,
                      mainPos: mainPos,
                      childPositions: childResult.positions,
                      combinedSpans: outsideSpans + childResult.spans,
                      context: state.context
                  )
            else {
                continue
            }
            let penalty = candidateTimePenaltyMs(
                target: target,
                sourcePositions: [mainPos] + childResult.positions,
                sources: state.context.sources,
                coarseBaselineShiftMs: state.context.pairGuard.coarseBaselineShiftMs
            )
            candidates.append(
                GapCandidate(
                    targetRange: tPos..<(tPos + 1),
                    anchorSourceRange: mainPos...mainPos,
                    matches: [match],
                    planPriority: 3,
                    primaryTargetCount: 1,
                    timePenaltyMs: penalty
                )
            )
        }
    }

    private static func projectPlanAOutside(
        mainSource: SourceLineEntry,
        layout: ParenthesizedLayout,
        target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        if unitsEqual(mainSource.keyUnits, layout.outsideUnits),
           let exact = projectSourceOntoOutsideSegments(
               source: mainSource, layout: layout,
               targetGraphemes: target.graphemes, targetUTF16Units: target.utf16Units
           ) {
            return exact
        }
        return projectCanonicalOntoOutsideSegments(source: mainSource, layout: layout, target: target)
    }

    private static func matchAndProjectBackgroundSubsequence(
        childPositions: [Int],
        parenSegments: [ParenSegment],
        target: TargetLineEntry,
        sources: [SourceLineEntry]
    ) -> (positions: [Int], spans: [LyricWordSpan])? {
        var matchedPositions: [Int] = []
        var matchedSpans: [LyricWordSpan] = []
        matchedPositions.reserveCapacity(parenSegments.count)
        var cursor = 0
        for paren in parenSegments {
            var found: (pos: Int, spans: [LyricWordSpan])?
            while cursor < childPositions.count {
                let candidate = childPositions[cursor]
                cursor += 1
                if let projected = projectPlanAChild(
                    child: sources[candidate], paren: paren, target: target
                ) {
                    found = (candidate, projected)
                    break
                }
            }
            guard let matched = found else { return nil }
            matchedPositions.append(matched.pos)
            matchedSpans.append(contentsOf: matched.spans)
        }
        return (matchedPositions, matchedSpans)
    }

    private static func projectPlanAChild(
        child: SourceLineEntry,
        paren: ParenSegment,
        target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        if unitsEqual(child.keyUnits, paren.units),
           let raw = projectWordSpansByUnits(
               sourceSpans: child.wordSpans,
               sourceUTF16Count: child.utf16Units.count,
               sourceUnits: child.keyUnits[...],
               targetUnits: paren.units[...]
           ) {
            return absorbAdjacentPunctuation(
                raw, graphemes: target.graphemes, allowedRanges: [paren.outerUTF16Range]
            )
        }
        return projectCanonicalOntoParenSegment(source: child, paren: paren, target: target)
    }

    private static func finalizePlanAMatch(
        tPos: Int,
        mainPos: Int,
        childPositions: [Int],
        combinedSpans: [LyricWordSpan],
        context: GapRunContext
    ) -> PreparedMatch? {
        let target = context.targets[tPos]
        let mainSource = context.sources[mainPos]
        let sortedSpans = combinedSpans.sorted { $0.utf16Location < $1.utf16Location }
        guard let validated = validateProjectedSpans(sortedSpans, against: target.utf16Units) else {
            return nil
        }
        let allPositions = [mainPos] + childPositions
        let allEntries = allPositions.map { context.sources[$0] }
        let startMs = allEntries.map(\.startMs).min() ?? mainSource.startMs
        let endMs = allEntries.compactMap(effectiveSourceEndMs).max()
        return PreparedMatch(
            targetPos: tPos,
            sourceStartMs: startMs,
            sourceEndMs: endMs,
            projectedSpans: validated,
            sourceLineText: allEntries.map(\.line.text).joined(separator: " "),
            anchorMinSourcePos: mainPos,
            anchorMaxSourcePos: mainPos,
            consumedSourcePositions: allPositions,
            allowsOverlapWithPrevious: startMs < mainSource.startMs
        )
    }

    // MARK: - 方案 D1/D2：单侧多出括号附注/和声局部安全投影

    static func collectPlanD1Candidates(
        tPos: Int, state: GapSearchState, limit: Int, into candidates: inout [GapCandidate]
    ) {
        let target = state.context.targets[tPos]
        guard let layout = splitParenthesizedSegments(
            text: target.line.text, keyUnits: target.keyUnits, graphemes: target.graphemes
        ), layout.outsideUnits.count >= 2 else { return }

        for sPos in state.searchSources where !state.consumedSources.contains(sPos) {
            if candidates.count > limit { return }
            let source = state.context.sources[sPos]
            guard !source.isBackground,
                  unitsEqual(source.keyUnits, layout.outsideUnits),
                  let projected = projectSourceOntoOutsideSegments(
                      source: source, layout: layout,
                      targetGraphemes: target.graphemes, targetUTF16Units: target.utf16Units
                  )
            else { continue }
            let match = PreparedMatch(
                targetPos: tPos, sourceStartMs: source.startMs, sourceEndMs: source.line.endMs,
                projectedSpans: projected, sourceLineText: source.line.text,
                anchorMinSourcePos: sPos, anchorMaxSourcePos: sPos, consumedSourcePositions: [sPos]
            )
            let penalty = candidateTimePenaltyMs(
                target: target,
                sourcePositions: [sPos],
                sources: state.context.sources,
                coarseBaselineShiftMs: state.context.pairGuard.coarseBaselineShiftMs
            )
            candidates.append(GapCandidate(
                targetRange: tPos..<(tPos + 1), anchorSourceRange: sPos...sPos,
                matches: [match], planPriority: 2, primaryTargetCount: 1, timePenaltyMs: penalty
            ))
        }
    }

    static func collectPlanD2Candidates(
        tPos: Int, state: GapSearchState, limit: Int, into candidates: inout [GapCandidate]
    ) {
        let target = state.context.targets[tPos]
        guard target.keyUnits.count >= 2 else { return }

        for sPos in state.searchSources where !state.consumedSources.contains(sPos) {
            if candidates.count > limit { return }
            let source = state.context.sources[sPos]
            guard let sourceLayout = splitParenthesizedSegments(
                text: source.line.text, keyUnits: source.keyUnits, graphemes: source.graphemes
            ),
                  let projected = projectSourceOutsideOntoTarget(source: source, sourceLayout: sourceLayout, target: target),
                  let minStart = projected.map(\.startMs).min(),
                  let maxEnd = projected.map(\.endMs).max()
            else { continue }
            let match = PreparedMatch(
                targetPos: tPos, sourceStartMs: minStart, sourceEndMs: maxEnd,
                projectedSpans: projected, sourceLineText: source.line.text,
                anchorMinSourcePos: sPos, anchorMaxSourcePos: sPos, consumedSourcePositions: [sPos]
            )
            let penalty = candidateTimePenaltyMs(
                target: target,
                sourcePositions: [sPos],
                sources: state.context.sources,
                coarseBaselineShiftMs: state.context.pairGuard.coarseBaselineShiftMs
            )
            candidates.append(GapCandidate(
                targetRange: tPos..<(tPos + 1), anchorSourceRange: sPos...sPos,
                matches: [match], planPriority: 1,
                primaryTargetCount: source.isBackground ? 0 : 1, timePenaltyMs: penalty
            ))
        }
    }

    // MARK: - 私有辅助

    private static func scanRawParenRanges(in text: String) -> (ranges: [RawParenRange], totalUTF16: Int)? {
        var openState: OpenParenState?
        var ranges: [RawParenRange] = []
        var cursor = 0
        for character in text {
            let start = cursor
            let end = start + character.utf16.count
            cursor = end
            if isOpeningParen(character) {
                guard openState == nil else { return nil }
                openState = OpenParenState(outerStart: start, innerStart: end)
            } else if isClosingParen(character) {
                guard let state = openState else { return nil }
                ranges.append(RawParenRange(outer: state.outerStart..<end, inner: state.innerStart..<start))
                openState = nil
            }
        }
        guard openState == nil, !ranges.isEmpty else { return nil }
        return (ranges, cursor)
    }

    private static func classifyOutsideSpan(
        unitRange: Range<Int>,
        outsideOffsets: [Int?]
    ) -> OutsideSpanClassification {
        var firstOutside: Int?
        var lastOutside: Int?
        var sawParen = false
        for idx in unitRange {
            if let offset = outsideOffsets[idx] {
                if firstOutside == nil { firstOutside = offset }
                lastOutside = offset
            } else {
                sawParen = true
            }
        }
        if sawParen {
            return firstOutside == nil ? .parenOnly : .mixedBoundary
        }
        guard let firstOutside, let lastOutside else { return .parenOnly }
        return .outsideOnly(firstOffset: firstOutside, lastOffset: lastOutside)
    }

    private static func isOpeningParen(_ character: Character) -> Bool {
        character == "(" || character == "（"
    }

    private static func isClosingParen(_ character: Character) -> Bool {
        character == ")" || character == "）"
    }

    private static func units(in allUnits: [MatchKeyUnit], within range: Range<Int>) -> [MatchKeyUnit] {
        allUnits.filter { $0.utf16Start >= range.lowerBound && $0.utf16End <= range.upperBound }
    }

    private static func appendOutsideSegmentIfNonEmpty(
        range: Range<Int>,
        allUnits: [MatchKeyUnit],
        outsideSegments: inout [OutsideSegment],
        outsideUnits: inout [MatchKeyUnit],
        outsideSegmentIndexByUnit: inout [Int]
    ) {
        let segUnits = units(in: allUnits, within: range)
        guard !segUnits.isEmpty else { return }
        let segIndex = outsideSegments.count
        outsideSegments.append(OutsideSegment(utf16Range: range, units: segUnits))
        outsideUnits.append(contentsOf: segUnits)
        outsideSegmentIndexByUnit.append(contentsOf: repeatElement(segIndex, count: segUnits.count))
    }

    private static func mapOutsideUnitOffsets(
        sourceUnits: [MatchKeyUnit],
        sourceLayout: ParenthesizedLayout
    ) -> [Int?] {
        var result: [Int?] = Array(repeating: nil, count: sourceUnits.count)
        var outsideCursor = 0
        for (idx, unit) in sourceUnits.enumerated() where outsideCursor < sourceLayout.outsideUnits.count {
            let candidate = sourceLayout.outsideUnits[outsideCursor]
            if candidate.utf16Start == unit.utf16Start,
               candidate.utf16End == unit.utf16End,
               candidate.character == unit.character {
                result[idx] = outsideCursor
                outsideCursor += 1
            }
        }
        return result
    }
}
