import Foundation
import ShinAppleKit

// 方案 C（1 条未使用源 → 2...4 条连续未使用非歧义目标行）的候选枚举与安全拆词投影。
// 严守：任一源词段横跨相邻目标行字符边界时整组拒绝，绝不拆词编造时间。

extension WordTimingMergeService {

    private struct PlanCUnitOwner {
        let groupIndex: Int
        let localUnitIndex: Int
    }

    static func collectPlanCCandidates(
        startTargetPos: Int,
        state: GapSearchState,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        var targetPositions: [Int] = []
        var totalUnits = 0
        for count in 1...maxCompositeGroupSize {
            let nextT = startTargetPos + count - 1
            guard nextT < state.gapTargetEnd,
                  !state.context.ambiguousPositions.contains(nextT),
                  !state.context.targets[nextT].keyUnits.isEmpty
            else {
                break
            }
            targetPositions.append(nextT)
            totalUnits += state.context.targets[nextT].keyUnits.count
            guard count >= 2 else { continue }

            for sPos in state.searchSources where !state.consumedSources.contains(sPos) {
                if candidates.count > limit { return }
                let source = state.context.sources[sPos]
                guard source.keyUnits.count == totalUnits,
                      let splitMatches = buildPlanCMatches(
                          targetPositions: targetPositions,
                          sourcePos: sPos,
                          targets: state.context.targets,
                          source: source
                      )
                else {
                    continue
                }
                let penalty = candidateTimePenaltyMs(
                    target: state.context.targets[startTargetPos],
                    sourcePositions: [sPos],
                    sources: state.context.sources,
                    coarseBaselineShiftMs: state.context.pairGuard.coarseBaselineShiftMs
                )
                candidates.append(
                    GapCandidate(
                        targetRange: startTargetPos..<(startTargetPos + count),
                        anchorSourceRange: sPos...sPos,
                        matches: splitMatches,
                        planPriority: 2,
                        primaryTargetCount: source.isBackground ? 0 : count,
                        timePenaltyMs: penalty
                    )
                )
            }
        }
    }

    private static func buildPlanCMatches(
        targetPositions: [Int],
        sourcePos: Int,
        targets: [TargetLineEntry],
        source: SourceLineEntry
    ) -> [PreparedMatch]? {
        guard let owners = buildPlanCOwnerTable(targetPositions: targetPositions, targets: targets, source: source),
              let spansByGroup = partitionPlanCSpans(
                  targetPositions: targetPositions, targets: targets, source: source, owners: owners
              )
        else {
            return nil
        }
        return finalizePlanCMatches(
            targetPositions: targetPositions,
            sourcePos: sourcePos,
            targets: targets,
            source: source,
            spansByGroup: spansByGroup
        )
    }

    private static func buildPlanCOwnerTable(
        targetPositions: [Int],
        targets: [TargetLineEntry],
        source: SourceLineEntry
    ) -> [PlanCUnitOwner]? {
        var owners: [PlanCUnitOwner] = []
        owners.reserveCapacity(source.keyUnits.count)
        var sourceCursor = 0
        for (groupIdx, tPos) in targetPositions.enumerated() {
            for (localIdx, tgtUnit) in targets[tPos].keyUnits.enumerated() {
                guard sourceCursor < source.keyUnits.count,
                      source.keyUnits[sourceCursor].character == tgtUnit.character
                else {
                    return nil
                }
                owners.append(PlanCUnitOwner(groupIndex: groupIdx, localUnitIndex: localIdx))
                sourceCursor += 1
            }
        }
        return sourceCursor == source.keyUnits.count ? owners : nil
    }

    private static func partitionPlanCSpans(
        targetPositions: [Int],
        targets: [TargetLineEntry],
        source: SourceLineEntry,
        owners: [PlanCUnitOwner]
    ) -> [[LyricWordSpan]]? {
        var spansByGroup = Array(repeating: [LyricWordSpan](), count: targetPositions.count)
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
            let startOwner = owners[unitRange.lowerBound]
            let endOwner = owners[unitRange.upperBound - 1]
            guard startOwner.groupIndex == endOwner.groupIndex else { return nil }
            let target = targets[targetPositions[startOwner.groupIndex]]
            let targetStart = target.keyUnits[startOwner.localUnitIndex].utf16Start
            let targetEnd = target.keyUnits[endOwner.localUnitIndex].utf16End
            let candidate = LyricWordSpan(
                utf16Location: targetStart,
                utf16Length: targetEnd - targetStart,
                startMs: span.startMs,
                endMs: span.endMs
            )
            guard appendOrMergeProjectedSpan(candidate, into: &spansByGroup[startOwner.groupIndex]) else {
                return nil
            }
        }
        return spansByGroup
    }

    private static func finalizePlanCMatches(
        targetPositions: [Int],
        sourcePos: Int,
        targets: [TargetLineEntry],
        source: SourceLineEntry,
        spansByGroup: [[LyricWordSpan]]
    ) -> [PreparedMatch]? {
        var results: [PreparedMatch] = []
        results.reserveCapacity(targetPositions.count)
        for (groupIdx, tPos) in targetPositions.enumerated() {
            let target = targets[tPos]
            guard !spansByGroup[groupIdx].isEmpty else { return nil }
            let absorbed = absorbAdjacentPunctuation(spansByGroup[groupIdx], graphemes: target.graphemes)
            guard let validated = validateProjectedSpans(absorbed, against: target.utf16Units),
                  let minStart = validated.map(\.startMs).min(),
                  let maxEnd = validated.map(\.endMs).max()
            else {
                return nil
            }
            results.append(
                PreparedMatch(
                    targetPos: tPos,
                    sourceStartMs: minStart,
                    sourceEndMs: maxEnd,
                    projectedSpans: validated,
                    sourceLineText: source.line.text,
                    anchorMinSourcePos: sourcePos,
                    anchorMaxSourcePos: sourcePos,
                    consumedSourcePositions: [sourcePos]
                )
            )
        }
        return results
    }
}
