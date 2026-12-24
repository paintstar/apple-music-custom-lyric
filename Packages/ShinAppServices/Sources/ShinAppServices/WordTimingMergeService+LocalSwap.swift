import Foundation
import ShinAppleKit

// Step 1 跨段时间偏差守卫（粗粒度基线计算与过滤）及 Pass 3 局部邻域逆序配对（前导抢拍和声/重叠对唱恢复）。

extension WordTimingMergeService {

    /// Step 1 单调硬锚点允许的最大跨段偏差（毫秒）；超出则禁止提前锁定为硬锚点。
    static let maxPrimaryCrossSectionDiffMs: Int64 = 15_000

    /// Pass 3 局部邻域重叠对唱/和声配对的最大时间差（毫秒）。
    private static let maxLocalSwapTimeDiffMs: Int64 = 1_500

    /// 粗粒度基线中位数所需的最小唯一匹配样本数。
    private static let minCoarseBaselineSamples = 2

    struct PrimaryPairGuard {
        let targetCount: Int
        let sourceCount: Int
        let targetCountsByKey: [String: Int]
        let sourceCountsByKey: [String: Int]
        let coarseBaselineShiftMs: Int64?

        func isAllowed(
            target: TargetLineEntry,
            targetPos: Int,
            source: SourceLineEntry,
            sourcePos: Int
        ) -> Bool {
            guard let targetEffective = target.effectiveStartMs else {
                return true
            }
            if let baseline = coarseBaselineShiftMs {
                let diff = WordTimingMergeService.adjustedTimeDifference(
                    targetEffective: targetEffective,
                    sourceEffective: source.effectiveStartMs,
                    baselineShiftMs: baseline
                )
                return diff <= WordTimingMergeService.maxPrimaryCrossSectionDiffMs
            }
            guard targetCount >= 3, sourceCount >= 3 else {
                return true
            }
            let rawDiff = WordTimingMergeService.clampedAbsoluteDifference(targetEffective, source.effectiveStartMs)
            guard rawDiff > WordTimingMergeService.maxPrimaryCrossSectionDiffMs else {
                return true
            }
            let isShort = target.keyUnits.count <= 8
            let isRepeatedTarget = targetCountsByKey[target.matchKey, default: 0] > 1
            let isRepeatedSource = sourceCountsByKey[target.matchKey, default: 0] > 1
            let isFarIndex = abs(targetPos - sourcePos) >= 3
            return !(isShort || isRepeatedTarget || isRepeatedSource || isFarIndex)
        }
    }

    private struct LocalSwapSearchContext {
        let sources: [SourceLineEntry]
        let consumedSources: Set<Int>
        let baseline: Int64
    }

    private struct LocalSwapQualification {
        let isParentChild: Bool
        let adjustedDiffMs: Int64
        let sourceDistance: Int
    }

    private struct LocalSwapCandidate {
        let sourcePos: Int
        let projection: CanonicalLineProjection
        let isExactKey: Bool
        let qualification: LocalSwapQualification

        func isBetter(than other: LocalSwapCandidate) -> Bool {
            if qualification.isParentChild != other.qualification.isParentChild {
                return qualification.isParentChild
            }
            if isExactKey != other.isExactKey {
                return isExactKey
            }
            if qualification.adjustedDiffMs != other.qualification.adjustedDiffMs {
                return qualification.adjustedDiffMs < other.qualification.adjustedDiffMs
            }
            if qualification.sourceDistance != other.qualification.sourceDistance {
                return qualification.sourceDistance < other.qualification.sourceDistance
            }
            return sourcePos < other.sourcePos
        }
    }

    static func makePrimaryPairGuard(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        sourceIndicesByNorm: [String: [Int]],
        coarseBaselineShiftMs: Int64?
    ) -> PrimaryPairGuard {
        var targetCountsByKey: [String: Int] = [:]
        for target in targets {
            targetCountsByKey[target.matchKey, default: 0] += 1
        }
        let sourceCountsByKey = sourceIndicesByNorm.mapValues(\.count)
        return PrimaryPairGuard(
            targetCount: targets.count,
            sourceCount: sources.count,
            targetCountsByKey: targetCountsByKey,
            sourceCountsByKey: sourceCountsByKey,
            coarseBaselineShiftMs: coarseBaselineShiftMs
        )
    }

    /// 收集唯一精确匹配对（目标 1 次且主唱源 1 次、目标有时间轴）的时间差中位数作为粗粒度基线。
    static func computeCoarseBaselineShiftMs(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry]
    ) -> Int64? {
        var targetByKey: [String: (count: Int, effectiveStartMs: Int64?)] = [:]
        for target in targets {
            let prev = targetByKey[target.matchKey]
            targetByKey[target.matchKey] = ((prev?.count ?? 0) + 1, target.effectiveStartMs)
        }
        var primarySourceByKey: [String: (count: Int, effectiveStartMs: Int64)] = [:]
        for source in sources where !source.isBackground {
            let prev = primarySourceByKey[source.matchKey]
            primarySourceByKey[source.matchKey] = ((prev?.count ?? 0) + 1, source.effectiveStartMs)
        }

        var diffs: [Int64] = []
        for (key, targetInfo) in targetByKey {
            guard targetInfo.count == 1,
                  let targetEffective = targetInfo.effectiveStartMs,
                  let sourceInfo = primarySourceByKey[key],
                  sourceInfo.count == 1
            else {
                continue
            }
            let (diff, overflow) = targetEffective.subtractingReportingOverflow(sourceInfo.effectiveStartMs)
            if !overflow {
                diffs.append(diff)
            }
        }
        guard diffs.count >= minCoarseBaselineSamples else { return nil }
        diffs.sort()
        let mid = diffs.count / 2
        if diffs.count.isMultiple(of: 2) {
            return overflowSafeMidpoint(diffs[mid - 1], diffs[mid])
        }
        return diffs[mid]
    }

    static func adjustedTimeDifference(
        targetEffective: Int64,
        sourceEffective: Int64,
        baselineShiftMs: Int64
    ) -> Int64 {
        let (shiftedSource, overflow) = sourceEffective.addingReportingOverflow(baselineShiftMs)
        guard !overflow else { return Int64.max }
        return clampedAbsoluteDifference(targetEffective, shiftedSource)
    }

    /// Pass 3：在 Pass 1 与 Pass 2 之后，对仍未匹配且非歧义的目标行，检查相邻锚点附近的未消费源，
    /// 恢复因前导抢拍和声或重叠对唱排序倒置而被单调对齐漏掉的局部配对（不插入单调 anchors）。
    static func resolvePass3LocalSwaps(
        context: GapRunContext,
        anchors: [AlignmentAnchor],
        coarseBaselineShiftMs: Int64?,
        consumedSources: inout Set<Int>,
        matchesByTarget: inout [Int: PreparedMatch]
    ) {
        let anchorByTarget = Dictionary(
            anchors.map { ($0.targetPos, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let matchedTargets = Set(anchorByTarget.keys).union(matchesByTarget.keys)
        var sourcePositionsByKey: [String: [Int]] = [:]
        for (sPos, source) in context.sources.enumerated() where !consumedSources.contains(sPos) {
            sourcePositionsByKey[source.matchKey, default: []].append(sPos)
        }
        let baseline = coarseBaselineShiftMs ?? 0

        for tPos in context.targets.indices {
            guard !matchedTargets.contains(tPos),
                  !context.ambiguousPositions.contains(tPos)
            else {
                continue
            }
            let adjacentSourcePositions = adjacentAnchorSources(for: tPos, anchorByTarget: anchorByTarget)
            guard !adjacentSourcePositions.isEmpty else { continue }

            let target = context.targets[tPos]
            let candidateSourcePositions = collectLocalSwapSourcePositions(
                target: target,
                adjacentSourcePositions: adjacentSourcePositions,
                sourcePositionsByKey: sourcePositionsByKey,
                sources: context.sources,
                consumedSources: consumedSources
            )
            guard !candidateSourcePositions.isEmpty else { continue }
            let searchContext = LocalSwapSearchContext(
                sources: context.sources,
                consumedSources: consumedSources,
                baseline: baseline
            )
            guard let best = selectBestLocalSwapCandidate(
                target: target,
                candidateSourcePositions: candidateSourcePositions,
                adjacentSourcePositions: adjacentSourcePositions,
                searchContext: searchContext
            ) else {
                continue
            }

            let source = context.sources[best.sourcePos]
            matchesByTarget[tPos] = PreparedMatch(
                targetPos: tPos,
                sourceStartMs: best.projection.startMs,
                sourceEndMs: best.projection.endMs,
                projectedSpans: best.projection.spans,
                sourceLineText: source.line.text,
                anchorMinSourcePos: best.sourcePos,
                anchorMaxSourcePos: best.sourcePos,
                consumedSourcePositions: [best.sourcePos],
                allowsOverlapWithPrevious: true
            )
            consumedSources.insert(best.sourcePos)
        }
    }

    // MARK: - 私有辅助

    private static func adjacentAnchorSources(
        for targetPos: Int,
        anchorByTarget: [Int: AlignmentAnchor]
    ) -> [Int] {
        var result: [Int] = []
        for neighborT in [targetPos - 1, targetPos + 1] {
            if let anchor = anchorByTarget[neighborT] {
                for sPos in anchor.minSourcePos...anchor.maxSourcePos {
                    result.append(sPos)
                }
            }
        }
        return result
    }

    private static func collectLocalSwapSourcePositions(
        target: TargetLineEntry,
        adjacentSourcePositions: [Int],
        sourcePositionsByKey: [String: [Int]],
        sources: [SourceLineEntry],
        consumedSources: Set<Int>
    ) -> [Int] {
        var result: [Int] = []
        var seen = Set<Int>()
        if let exact = sourcePositionsByKey[target.matchKey] {
            for sPos in exact where !consumedSources.contains(sPos) && seen.insert(sPos).inserted {
                result.append(sPos)
            }
        }
        let adjacentParentIds = Set(adjacentSourcePositions.map { sources[$0].line.id })
        for (sPos, source) in sources.enumerated() where !consumedSources.contains(sPos) && !seen.contains(sPos) {
            let isChild = source.parentLineId.map { adjacentParentIds.contains($0) } ?? false
            let isNear = adjacentSourcePositions.contains { abs(sPos - $0) <= 2 }
            if isChild || isNear {
                seen.insert(sPos)
                result.append(sPos)
            }
        }
        return result
    }

    private static func selectBestLocalSwapCandidate(
        target: TargetLineEntry,
        candidateSourcePositions: [Int],
        adjacentSourcePositions: [Int],
        searchContext: LocalSwapSearchContext
    ) -> LocalSwapCandidate? {
        var best: LocalSwapCandidate?
        for sPos in candidateSourcePositions where !searchContext.consumedSources.contains(sPos) {
            let source = searchContext.sources[sPos]
            guard let qualification = qualifyLocalSwap(
                target: target,
                sourcePos: sPos,
                adjacentSourcePositions: adjacentSourcePositions,
                searchContext: searchContext
            ) else {
                continue
            }
            let isExactKey = source.matchKey == target.matchKey
            let projection: CanonicalLineProjection?
            if isExactKey {
                projection = projectWordSpans(from: source, onto: target).map {
                    CanonicalLineProjection(spans: $0, startMs: source.startMs, endMs: source.line.endMs)
                }
            } else {
                projection = projectCanonicalLine(from: source, onto: target)
            }
            guard let projection else { continue }
            let candidate = LocalSwapCandidate(
                sourcePos: sPos,
                projection: projection,
                isExactKey: isExactKey,
                qualification: qualification
            )
            if best == nil || candidate.isBetter(than: best!) {
                best = candidate
            }
        }
        return best
    }

    private static func qualifyLocalSwap(
        target: TargetLineEntry,
        sourcePos: Int,
        adjacentSourcePositions: [Int],
        searchContext: LocalSwapSearchContext
    ) -> LocalSwapQualification? {
        let source = searchContext.sources[sourcePos]
        let adjustedDiff: Int64? = target.effectiveStartMs.map {
            adjustedTimeDifference(
                targetEffective: $0,
                sourceEffective: source.effectiveStartMs,
                baselineShiftMs: searchContext.baseline
            )
        }
        var matchedParentChild = false
        var matchedProximity = false
        var minDistance = Int.max
        for adjSourcePos in adjacentSourcePositions {
            let distance = abs(sourcePos - adjSourcePos)
            if source.parentLineId == searchContext.sources[adjSourcePos].line.id {
                if adjustedDiff == nil || adjustedDiff! <= maxPrimaryCrossSectionDiffMs {
                    matchedParentChild = true
                    minDistance = min(minDistance, distance)
                }
            } else if distance <= 2, let diff = adjustedDiff, diff <= maxLocalSwapTimeDiffMs {
                matchedProximity = true
                minDistance = min(minDistance, distance)
            }
        }
        guard matchedParentChild || matchedProximity else { return nil }
        return LocalSwapQualification(
            isParentChild: matchedParentChild,
            adjustedDiffMs: adjustedDiff ?? 0,
            sourceDistance: minDistance
        )
    }
}
