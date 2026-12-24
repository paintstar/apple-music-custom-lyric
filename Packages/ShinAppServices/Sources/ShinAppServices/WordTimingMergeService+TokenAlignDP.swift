import Foundation

// 整句完整覆盖词对齐 DP（含长度比前置剪枝、连续两行不可达早退、句首/句尾受控纯语气叹词跳过与实义门控，
// 以及数字后静默 `%` 符号阻断保护）。

extension WordTimingMergeService {

    static let maxCanonicalTokensPerLine = 128

    /// 单侧句首或句尾最多允许跳过的独立纯语气叹词词元数。
    static let maxBoundaryFillerSkip = 2

    struct CanonicalAlignStep {
        let targetTokenRange: Range<Int>
        let sourceTokenRange: Range<Int>
        let targetUTF16Range: Range<Int>
        let sourceUTF16Range: Range<Int>
        let targetUnitRange: Range<Int>?
        let sourceUnitRange: Range<Int>?
        let isExactUnits: Bool
    }

    private struct AlignDPState {
        let skippedBoundaryTokens: Int
        let exactBonus: Int
        let stepCount: Int
        let prevI: Int
        let prevJ: Int
        let isExactUnits: Bool
        let isBoundarySkip: Bool

        func isBetter(than other: AlignDPState) -> Bool {
            if skippedBoundaryTokens != other.skippedBoundaryTokens {
                return skippedBoundaryTokens < other.skippedBoundaryTokens
            }
            if exactBonus != other.exactBonus { return exactBonus > other.exactBonus }
            return stepCount < other.stepCount
        }
    }

    private struct CanonicalAlignInput {
        let targetTokens: [CanonicalToken]
        let sourceTokens: [CanonicalToken]
        let targetKeyUnits: [MatchKeyUnit]
        let sourceKeyUnits: [MatchKeyUnit]
    }

    static func alignCanonicalTokens(
        targetTokens: [CanonicalToken],
        sourceTokens: [CanonicalToken],
        targetKeyUnits: [MatchKeyUnit],
        sourceKeyUnits: [MatchKeyUnit]
    ) -> [CanonicalAlignStep]? {
        let tgtCount = targetTokens.count
        let srcCount = sourceTokens.count
        let boundaryMargin = maxBoundaryFillerSkip * 2
        guard tgtCount > 0, srcCount > 0,
              tgtCount <= maxCanonicalTokensPerLine, srcCount <= maxCanonicalTokensPerLine,
              tgtCount <= srcCount * 2 + 1 + boundaryMargin,
              srcCount <= tgtCount * 2 + 1 + boundaryMargin
        else {
            return nil
        }

        let input = CanonicalAlignInput(
            targetTokens: targetTokens,
            sourceTokens: sourceTokens,
            targetKeyUnits: targetKeyUnits,
            sourceKeyUnits: sourceKeyUnits
        )
        var dp: [[AlignDPState?]] = Array(
            repeating: Array(repeating: nil, count: srcCount + 1),
            count: tgtCount + 1
        )
        var rowReachable = Array(repeating: false, count: tgtCount + 1)
        dp[0][0] = AlignDPState(
            skippedBoundaryTokens: 0,
            exactBonus: 0,
            stepCount: 0,
            prevI: -1,
            prevJ: -1,
            isExactUnits: false,
            isBoundarySkip: false
        )
        rowReachable[0] = true

        for i in 0...tgtCount {
            if !rowReachable[i] {
                // 最大步长为 +2；连续两行无任何可达状态则后续永远不可达，立即早退。
                if i > 0 && !rowReachable[i - 1] {
                    return nil
                }
                continue
            }
            for j in 0...srcCount {
                guard let current = dp[i][j] else { continue }
                relaxCanonicalTransitions(
                    from: (i, j),
                    current: current,
                    input: input,
                    dp: &dp,
                    rowReachable: &rowReachable
                )
            }
        }
        guard let finalState = dp[tgtCount][srcCount] else { return nil }
        let steps = backtrackCanonicalSteps(dp: dp, targetTokens: targetTokens, sourceTokens: sourceTokens)
        guard !steps.isEmpty else { return nil }
        if finalState.skippedBoundaryTokens > 0,
           !passesBoundarySkipCoreGate(steps: steps, targetTokens: targetTokens) {
            return nil
        }
        return steps
    }

    private static func relaxCanonicalTransitions(
        from pos: (i: Int, j: Int),
        current: AlignDPState,
        input: CanonicalAlignInput,
        dp: inout [[AlignDPState?]],
        rowReachable: inout [Bool]
    ) {
        let i = pos.i
        let j = pos.j
        let tgtCount = input.targetTokens.count
        let srcCount = input.sourceTokens.count

        relaxBoundaryFillerSkips(
            from: pos, current: current, input: input, dp: &dp, rowReachable: &rowReachable
        )
        if i < tgtCount, j < srcCount {
            let quality = matchTokensOneToOne(
                input.targetTokens[i], input.sourceTokens[j],
                lhsUnits: input.targetKeyUnits, rhsUnits: input.sourceKeyUnits
            )
            if quality != .none {
                let isExact = quality == .exactUnits
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: i + 1, nextJ: j + 1,
                    candidate: AlignDPState(
                        skippedBoundaryTokens: current.skippedBoundaryTokens,
                        exactBonus: current.exactBonus + (isExact ? 2 : 0),
                        stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: isExact, isBoundarySkip: false
                    )
                )
            }
        }
        if i < tgtCount, j + 1 < srcCount {
            let matches = matchesOneToTwo(
                single: input.targetTokens[i],
                pairFirst: input.sourceTokens[j],
                pairSecond: input.sourceTokens[j + 1]
            ) || matchesNumberWithSilentPercent(
                numberOnly: input.targetTokens[i],
                numberToken: input.sourceTokens[j],
                percentToken: input.sourceTokens[j + 1]
            )
            if matches {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: i + 1, nextJ: j + 2,
                    candidate: AlignDPState(
                        skippedBoundaryTokens: current.skippedBoundaryTokens,
                        exactBonus: current.exactBonus, stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: false, isBoundarySkip: false
                    )
                )
            }
        }
        if i + 1 < tgtCount, j < srcCount {
            let matches = matchesOneToTwo(
                single: input.sourceTokens[j],
                pairFirst: input.targetTokens[i],
                pairSecond: input.targetTokens[i + 1]
            ) || matchesNumberWithSilentPercent(
                numberOnly: input.sourceTokens[j],
                numberToken: input.targetTokens[i],
                percentToken: input.targetTokens[i + 1]
            )
            if matches {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: i + 2, nextJ: j + 1,
                    candidate: AlignDPState(
                        skippedBoundaryTokens: current.skippedBoundaryTokens,
                        exactBonus: current.exactBonus, stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: false, isBoundarySkip: false
                    )
                )
            }
        }
    }

    private static func relaxBoundaryFillerSkips(
        from pos: (i: Int, j: Int),
        current: AlignDPState,
        input: CanonicalAlignInput,
        dp: inout [[AlignDPState?]],
        rowReachable: inout [Bool]
    ) {
        let i = pos.i
        let j = pos.j
        let tgtCount = input.targetTokens.count
        let srcCount = input.sourceTokens.count

        if current.stepCount == 0 {
            if j == 0, i < min(tgtCount, maxBoundaryFillerSkip),
               isBoundaryVocalFillerToken(input.targetTokens[i]) {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: i + 1, nextJ: 0,
                    candidate: makeSkipState(from: pos, current: current)
                )
            }
            if i == 0, j < min(srcCount, maxBoundaryFillerSkip),
               isBoundaryVocalFillerToken(input.sourceTokens[j]) {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: 0, nextJ: j + 1,
                    candidate: makeSkipState(from: pos, current: current)
                )
            }
        } else {
            if j == srcCount, i < tgtCount, (tgtCount - i) <= maxBoundaryFillerSkip,
               input.targetTokens[i..<tgtCount].allSatisfy(isBoundaryVocalFillerToken) {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: i + 1, nextJ: srcCount,
                    candidate: makeSkipState(from: pos, current: current)
                )
            }
            if i == tgtCount, j < srcCount, (srcCount - j) <= maxBoundaryFillerSkip,
               input.sourceTokens[j..<srcCount].allSatisfy(isBoundaryVocalFillerToken) {
                updateDP(
                    &dp, rowReachable: &rowReachable, nextI: tgtCount, nextJ: j + 1,
                    candidate: makeSkipState(from: pos, current: current)
                )
            }
        }
    }

    private static func makeSkipState(
        from pos: (i: Int, j: Int),
        current: AlignDPState
    ) -> AlignDPState {
        AlignDPState(
            skippedBoundaryTokens: current.skippedBoundaryTokens + 1,
            exactBonus: current.exactBonus,
            stepCount: current.stepCount,
            prevI: pos.i,
            prevJ: pos.j,
            isExactUnits: false,
            isBoundarySkip: true
        )
    }

    /// 核心实义门控：发生句首/句尾叹词跳过时，核心对齐切片必须含至少 1 个非叹词实义词元，
    /// 且至少包含 2 个词元（或单个长词 >= 5 个有效字符，防止 "Glow!" / "Bay!" 等单极短词误吸）。
    private static func passesBoundarySkipCoreGate(
        steps: [CanonicalAlignStep],
        targetTokens: [CanonicalToken]
    ) -> Bool {
        guard let firstStep = steps.first, let lastStep = steps.last else {
            return false
        }
        let alignedRange = firstStep.targetTokenRange.lowerBound..<lastStep.targetTokenRange.upperBound
        let alignedTargetSlice = targetTokens[alignedRange]
        guard alignedTargetSlice.contains(where: { !isBoundaryVocalFillerToken($0) }) else {
            return false
        }
        let alignedUnitCount = alignedTargetSlice.reduce(0) { $0 + ($1.unitRange?.count ?? 0) }
        return alignedTargetSlice.count >= 2 || alignedUnitCount >= 5
    }

    private static func matchesNumberWithSilentPercent(
        numberOnly: CanonicalToken,
        numberToken: CanonicalToken,
        percentToken: CanonicalToken
    ) -> Bool {
        guard numberToken.segmentIndex == percentToken.segmentIndex,
              !percentToken.precededByPunctuationBarrier,
              case let .number(a) = numberOnly.kind,
              case let .number(b) = numberToken.kind,
              a == b,
              case .percent(isSymbol: true) = percentToken.kind
        else {
            return false
        }
        return true
    }

    private static func updateDP(
        _ dp: inout [[AlignDPState?]],
        rowReachable: inout [Bool],
        nextI: Int,
        nextJ: Int,
        candidate: AlignDPState
    ) {
        if let existing = dp[nextI][nextJ], !candidate.isBetter(than: existing) {
            return
        }
        dp[nextI][nextJ] = candidate
        rowReachable[nextI] = true
    }

    private static func backtrackCanonicalSteps(
        dp: [[AlignDPState?]],
        targetTokens: [CanonicalToken],
        sourceTokens: [CanonicalToken]
    ) -> [CanonicalAlignStep] {
        var steps: [CanonicalAlignStep] = []
        var curI = targetTokens.count
        var curJ = sourceTokens.count
        while curI > 0 || curJ > 0 {
            guard let state = dp[curI][curJ] else { break }
            if state.isBoundarySkip {
                curI = state.prevI
                curJ = state.prevJ
                continue
            }
            let tRange = state.prevI..<curI
            let sRange = state.prevJ..<curJ
            let tUTF16 = targetTokens[tRange.lowerBound].utf16Range.lowerBound
                ..< targetTokens[tRange.upperBound - 1].utf16Range.upperBound
            let sUTF16 = sourceTokens[sRange.lowerBound].utf16Range.lowerBound
                ..< sourceTokens[sRange.upperBound - 1].utf16Range.upperBound
            let tUnit = (tRange.count == 1) ? targetTokens[tRange.lowerBound].unitRange : nil
            let sUnit = (sRange.count == 1) ? sourceTokens[sRange.lowerBound].unitRange : nil
            steps.append(
                CanonicalAlignStep(
                    targetTokenRange: tRange,
                    sourceTokenRange: sRange,
                    targetUTF16Range: tUTF16,
                    sourceUTF16Range: sUTF16,
                    targetUnitRange: tUnit,
                    sourceUnitRange: sUnit,
                    isExactUnits: state.isExactUnits
                )
            )
            curI = state.prevI
            curJ = state.prevJ
        }
        return steps.reversed()
    }
}
