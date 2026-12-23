import Foundation
import ShinAppleKit

// 锚点间隙复合匹配：在第一步 1:1 单调对齐的间隙中，按三阶段恢复复合与局部逆序匹配：
// - Pass 1（高精度 DP）：方案 A（主句 + 子 x-bg）、方案 B（多源/跨 x-bg 主唱→1目标）、方案 C（1源→多目标）；
// - Pass 2（兜底 DP）：方案 D1/D2（单侧多出括号附注/和声的局部安全投影）；
// - Pass 3（局部邻域逆序）：恢复前导抢拍 x-bg 与重叠对唱（不插入单调锚点）。

extension WordTimingMergeService {

    struct AlignmentAnchor {
        let targetPos: Int
        let minSourcePos: Int
        let maxSourcePos: Int
    }

    struct PreparedMatch {
        let targetPos: Int
        let sourceStartMs: Int64
        let sourceEndMs: Int64?
        let projectedSpans: [LyricWordSpan]
        let sourceLineText: String
        /// 参与单调锚点划界的源区间（方案 A 仅锁定主唱行，避免尾随子 x-bg 吞掉中间主句）。
        let anchorMinSourcePos: Int
        let anchorMaxSourcePos: Int
        /// 实际消耗的全部源行下标（用于互斥与排除 textDiff）。
        let consumedSourcePositions: [Int]
        /// 允许与前一行时间重叠（前导抢拍和声 / 重叠对唱），跳过 `previousMergedStartMs` 强制前推。
        let allowsOverlapWithPrevious: Bool

        init(
            targetPos: Int,
            sourceStartMs: Int64,
            sourceEndMs: Int64?,
            projectedSpans: [LyricWordSpan],
            sourceLineText: String,
            anchorMinSourcePos: Int,
            anchorMaxSourcePos: Int,
            consumedSourcePositions: [Int],
            allowsOverlapWithPrevious: Bool = false
        ) {
            self.targetPos = targetPos
            self.sourceStartMs = sourceStartMs
            self.sourceEndMs = sourceEndMs
            self.projectedSpans = projectedSpans
            self.sourceLineText = sourceLineText
            self.anchorMinSourcePos = anchorMinSourcePos
            self.anchorMaxSourcePos = anchorMaxSourcePos
            self.consumedSourcePositions = consumedSourcePositions
            self.allowsOverlapWithPrevious = allowsOverlapWithPrevious
        }
    }

    struct GapCompositeResult {
        let matchesByTarget: [Int: PreparedMatch]
        let anchors: [AlignmentAnchor]
        let consumedSources: Set<Int>
        let ambiguousTargets: Set<Int>
    }

    enum GapPassKind {
        case exactComposite
        case tokenCanonical
        case parenFallback
    }

    struct GapRunContext {
        let targets: [TargetLineEntry]
        let sources: [SourceLineEntry]
        let ambiguousPositions: Set<Int>
        let pairGuard: PrimaryPairGuard
    }

    struct GapSearchState {
        let context: GapRunContext
        let gapTargetEnd: Int
        let searchSources: Range<Int>
        let consumedSources: Set<Int>
        let cachedSourceTokens: [Int: [CanonicalToken]]

        init(
            context: GapRunContext,
            gapTargetEnd: Int,
            searchSources: Range<Int>,
            consumedSources: Set<Int>,
            cachedSourceTokens: [Int: [CanonicalToken]] = [:]
        ) {
            self.context = context
            self.gapTargetEnd = gapTargetEnd
            self.searchSources = searchSources
            self.consumedSources = consumedSources
            self.cachedSourceTokens = cachedSourceTokens
        }
    }

    private struct GapPassAccumulator {
        var anchors: [AlignmentAnchor]
        var consumedSources: Set<Int>
        var ambiguousPositions: Set<Int>
        var matchesByTarget: [Int: PreparedMatch]
    }

    static let maxCompositeGroupSize = 4

    static func resolveGapCompositeMatches(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        primaryAnchors: [AlignmentAnchor],
        ambiguousPositions: Set<Int>,
        coarseBaselineShiftMs: Int64?
    ) -> GapCompositeResult {
        var consumedSources = Set<Int>()
        for anchor in primaryAnchors {
            for sPos in anchor.minSourcePos...anchor.maxSourcePos {
                consumedSources.insert(sPos)
            }
        }
        var acc = GapPassAccumulator(
            anchors: primaryAnchors.sorted { $0.targetPos < $1.targetPos },
            consumedSources: consumedSources,
            ambiguousPositions: ambiguousPositions,
            matchesByTarget: [:]
        )

        var sourceIndicesByNorm: [String: [Int]] = [:]
        for (sPos, source) in sources.enumerated() {
            sourceIndicesByNorm[source.matchKey, default: []].append(sPos)
        }
        let pairGuard = makePrimaryPairGuard(
            targets: targets,
            sources: sources,
            sourceIndicesByNorm: sourceIndicesByNorm,
            coarseBaselineShiftMs: coarseBaselineShiftMs
        )

        // Pass 1：高精度精确全句匹配（方案 A / B / C）。
        runGapPass(targets: targets, sources: sources, pairGuard: pairGuard, acc: &acc, passKind: .exactComposite)
        // Pass 1.5：词级规范等价 1:1 匹配（连字符拉音、数字/%、常见缩约与合写）。
        runGapPass(targets: targets, sources: sources, pairGuard: pairGuard, acc: &acc, passKind: .tokenCanonical)
        // Pass 2：在剩余子间隙执行单侧括号附注局部安全投影（方案 D1 / D2）。
        runGapPass(targets: targets, sources: sources, pairGuard: pairGuard, acc: &acc, passKind: .parenFallback)
        // Pass 3：局部邻域逆序配对（前导抢拍 x-bg 与重叠对唱，不插入单调锚点）。
        let pass3Context = GapRunContext(
            targets: targets, sources: sources, ambiguousPositions: acc.ambiguousPositions, pairGuard: pairGuard
        )
        resolvePass3LocalSwaps(
            context: pass3Context,
            anchors: acc.anchors,
            coarseBaselineShiftMs: coarseBaselineShiftMs,
            consumedSources: &acc.consumedSources,
            matchesByTarget: &acc.matchesByTarget
        )
        return GapCompositeResult(
            matchesByTarget: acc.matchesByTarget,
            anchors: acc.anchors,
            consumedSources: acc.consumedSources,
            ambiguousTargets: acc.ambiguousPositions
        )
    }

    static func computeGaps(
        anchors: [AlignmentAnchor],
        targetCount: Int,
        sourceCount: Int
    ) -> [(targetRange: Range<Int>, sourceRange: Range<Int>)] {
        let sorted = anchors.sorted { $0.targetPos < $1.targetPos }
        var boundaries: [AlignmentAnchor] = [
            AlignmentAnchor(targetPos: -1, minSourcePos: -1, maxSourcePos: -1)
        ]
        boundaries.append(contentsOf: sorted)
        boundaries.append(
            AlignmentAnchor(targetPos: targetCount, minSourcePos: sourceCount, maxSourcePos: sourceCount)
        )
        var gaps: [(targetRange: Range<Int>, sourceRange: Range<Int>)] = []
        for idx in 0..<(boundaries.count - 1) {
            let startTarget = boundaries[idx].targetPos + 1
            let endTarget = boundaries[idx + 1].targetPos
            let startSource = boundaries[idx].maxSourcePos + 1
            let endSource = boundaries[idx + 1].minSourcePos
            if startTarget < endTarget, startSource < endSource {
                gaps.append((startTarget..<endTarget, startSource..<endSource))
            }
        }
        return gaps
    }

    private static func runGapPass(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        pairGuard: PrimaryPairGuard,
        acc: inout GapPassAccumulator,
        passKind: GapPassKind
    ) {
        let context = GapRunContext(
            targets: targets, sources: sources, ambiguousPositions: acc.ambiguousPositions, pairGuard: pairGuard
        )
        let gaps = computeGaps(anchors: acc.anchors, targetCount: targets.count, sourceCount: sources.count)
        var addedAny = false
        for gap in gaps {
            let outcome = solveGap(
                targetRange: gap.targetRange,
                sourceRange: gap.sourceRange,
                context: context,
                consumedSources: acc.consumedSources,
                passKind: passKind
            )
            acc.ambiguousPositions.formUnion(outcome.ambiguousTargets)
            for candidate in outcome.selected {
                let candidateConsumed = candidate.consumedSourceSet
                guard acc.consumedSources.isDisjoint(with: candidateConsumed) else {
                    continue
                }
                for item in candidate.matches {
                    acc.matchesByTarget[item.targetPos] = item
                    acc.anchors.append(
                        AlignmentAnchor(
                            targetPos: item.targetPos,
                            minSourcePos: item.anchorMinSourcePos,
                            maxSourcePos: item.anchorMaxSourcePos
                        )
                    )
                }
                acc.consumedSources.formUnion(candidateConsumed)
                addedAny = true
            }
        }
        if addedAny {
            acc.anchors.sort { $0.targetPos < $1.targetPos }
        }
    }

    // MARK: - 方案 B：2...4 条连续源或连续未消费主唱子序列 → 1 目标行

    static func collectPlanBCandidates(
        tPos: Int,
        state: GapSearchState,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        let target = state.context.targets[tPos]
        guard !target.keyUnits.isEmpty else { return }
        collectPlanBContiguousCandidates(tPos: tPos, target: target, state: state, limit: limit, into: &candidates)
        collectPlanBPrimarySubsequenceCandidates(tPos: tPos, target: target, state: state, limit: limit, into: &candidates)
    }

    private static func collectPlanBContiguousCandidates(
        tPos: Int,
        target: TargetLineEntry,
        state: GapSearchState,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        let targetCount = target.keyUnits.count
        for sStart in state.searchSources where !state.consumedSources.contains(sStart) {
            var totalUnits = 0
            for count in 1...maxCompositeGroupSize {
                if candidates.count > limit { return }
                let lastPos = sStart + count - 1
                guard lastPos < state.searchSources.upperBound,
                      !state.consumedSources.contains(lastPos),
                      !state.context.sources[lastPos].keyUnits.isEmpty
                else {
                    break
                }
                totalUnits += state.context.sources[lastPos].keyUnits.count
                if totalUnits > targetCount { break }
                guard count >= 2, totalUnits == targetCount else { continue }
                let groupPositions = Array(sStart...lastPos)
                appendPlanBCandidateIfValid(
                    tPos: tPos, target: target, groupPositions: groupPositions,
                    context: state.context, into: &candidates
                )
            }
        }
    }

    /// 跨过夹在中间的未消费 `x-bg` 合并 2...4 条连续未消费主唱源；物理连续窗口跳过防重。
    private static func collectPlanBPrimarySubsequenceCandidates(
        tPos: Int,
        target: TargetLineEntry,
        state: GapSearchState,
        limit: Int,
        into candidates: inout [GapCandidate]
    ) {
        let primaryPositions = state.searchSources.filter {
            !state.consumedSources.contains($0) && !state.context.sources[$0].isBackground
        }
        guard primaryPositions.count >= 2 else { return }
        let targetCount = target.keyUnits.count
        for pStart in 0..<primaryPositions.count {
            var totalUnits = 0
            for count in 1...maxCompositeGroupSize {
                if candidates.count > limit { return }
                let pEnd = pStart + count - 1
                guard pEnd < primaryPositions.count else { break }
                let sPos = primaryPositions[pEnd]
                guard !state.context.sources[sPos].keyUnits.isEmpty else { break }
                totalUnits += state.context.sources[sPos].keyUnits.count
                if totalUnits > targetCount { break }
                guard count >= 2, totalUnits == targetCount else { continue }
                let firstPos = primaryPositions[pStart]
                let lastPos = primaryPositions[pEnd]
                // 物理连续时已由全源连续窗口覆盖，跳过避免重复候选。
                guard lastPos - firstPos + 1 > count else { continue }
                let groupPositions = Array(primaryPositions[pStart...pEnd])
                appendPlanBCandidateIfValid(
                    tPos: tPos, target: target, groupPositions: groupPositions,
                    context: state.context, into: &candidates
                )
            }
        }
    }

    private static func appendPlanBCandidateIfValid(
        tPos: Int,
        target: TargetLineEntry,
        groupPositions: [Int],
        context: GapRunContext,
        into candidates: inout [GapCandidate]
    ) {
        let sources = context.sources
        guard let firstPos = groupPositions.first,
              let lastPos = groupPositions.last,
              let match = buildPlanBMatch(tPos: tPos, target: target, sourcePositions: groupPositions, sources: sources)
        else {
            return
        }
        let allBackground = groupPositions.allSatisfy { sources[$0].isBackground }
        let penalty = candidateTimePenaltyMs(
            target: target,
            sourcePositions: groupPositions,
            sources: sources,
            coarseBaselineShiftMs: context.pairGuard.coarseBaselineShiftMs
        )
        candidates.append(
            GapCandidate(
                targetRange: tPos..<(tPos + 1),
                anchorSourceRange: firstPos...lastPos,
                matches: [match],
                planPriority: 2,
                primaryTargetCount: allBackground ? 0 : 1,
                timePenaltyMs: penalty
            )
        )
    }

    private static func buildPlanBMatch(
        tPos: Int,
        target: TargetLineEntry,
        sourcePositions: [Int],
        sources: [SourceLineEntry]
    ) -> PreparedMatch? {
        guard let firstPos = sourcePositions.first, let lastPos = sourcePositions.last else {
            return nil
        }
        var mergedSpans: [LyricWordSpan] = []
        var unitOffset = 0
        for sPos in sourcePositions {
            let source = sources[sPos]
            let sliceEnd = unitOffset + source.keyUnits.count
            guard let part = projectWordSpansByUnits(
                sourceSpans: source.wordSpans,
                sourceUTF16Count: source.utf16Units.count,
                sourceUnits: source.keyUnits[...],
                targetUnits: target.keyUnits[unitOffset..<sliceEnd]
            ) else {
                return nil
            }
            for span in part {
                guard appendOrMergeProjectedSpan(span, into: &mergedSpans) else { return nil }
            }
            unitOffset = sliceEnd
        }
        guard !mergedSpans.isEmpty else { return nil }
        let absorbed = absorbAdjacentPunctuation(mergedSpans, graphemes: target.graphemes)
        guard let validated = validateProjectedSpans(absorbed, against: target.utf16Units) else {
            return nil
        }
        let entries = sourcePositions.map { sources[$0] }
        let startMs = entries.map(\.startMs).min() ?? entries[0].startMs
        let endMs = entries.compactMap(effectiveSourceEndMs).max()
        return PreparedMatch(
            targetPos: tPos,
            sourceStartMs: startMs,
            sourceEndMs: endMs,
            projectedSpans: validated,
            sourceLineText: entries.map(\.line.text).joined(separator: " "),
            anchorMinSourcePos: firstPos,
            anchorMaxSourcePos: lastPos,
            consumedSourcePositions: sourcePositions
        )
    }

    static func effectiveSourceEndMs(_ source: SourceLineEntry) -> Int64? {
        source.line.endMs ?? source.wordSpans.map(\.endMs).max()
    }
}
