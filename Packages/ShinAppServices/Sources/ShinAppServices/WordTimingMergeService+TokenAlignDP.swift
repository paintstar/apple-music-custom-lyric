import Foundation

// 整句完整覆盖词对齐 DP（含长度比前置剪枝、连续两行不可达早退，以及数字后静默 `%` 符号阻断保护）。

extension WordTimingMergeService {

    static let maxCanonicalTokensPerLine = 128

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
        let exactBonus: Int
        let stepCount: Int
        let prevI: Int
        let prevJ: Int
        let isExactUnits: Bool

        func isBetter(than other: AlignDPState) -> Bool {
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
        guard tgtCount > 0, srcCount > 0,
              tgtCount <= maxCanonicalTokensPerLine, srcCount <= maxCanonicalTokensPerLine,
              tgtCount <= srcCount * 2 + 1, srcCount <= tgtCount * 2 + 1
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
        dp[0][0] = AlignDPState(exactBonus: 0, stepCount: 0, prevI: -1, prevJ: -1, isExactUnits: false)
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
        guard dp[tgtCount][srcCount] != nil else { return nil }
        return backtrackCanonicalSteps(dp: dp, targetTokens: targetTokens, sourceTokens: sourceTokens)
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
                        exactBonus: current.exactBonus + (isExact ? 2 : 0),
                        stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: isExact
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
                        exactBonus: current.exactBonus, stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: false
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
                        exactBonus: current.exactBonus, stepCount: current.stepCount + 1,
                        prevI: i, prevJ: j, isExactUnits: false
                    )
                )
            }
        }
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
