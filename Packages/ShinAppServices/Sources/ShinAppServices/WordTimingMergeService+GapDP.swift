import Foundation
import ShinAppleKit

// 锚点间隙内的单调扫描线 Fenwick DP 求解器：
// 消除大间隙内重复副歌导致的左向右贪心前跳饿死；候选超限时退化为确定性贪心，确保时间与内存有界。

extension WordTimingMergeService {

    /// 单间隙扫描线 DP 的候选总数上限；超出极端重复输入时退化为确定性单调贪心。
    static let maxGapCandidateCount = 4_000

    struct GapCandidate {
        let targetRange: Range<Int>
        let anchorSourceRange: ClosedRange<Int>
        let matches: [PreparedMatch]
        let planPriority: Int
        let primaryTargetCount: Int
        let timePenaltyMs: Int64

        var dpScore: GapDPScore {
            GapDPScore(
                matchedTargetCount: targetRange.count,
                primaryTargetCount: primaryTargetCount,
                planPrioritySum: planPriority * targetRange.count,
                totalTimePenaltyMs: min(timePenaltyMs, WordTimingMergeService.maxPairTimePenaltyMs),
                tieBreakPenalty: Int64(anchorSourceRange.lowerBound)
            )
        }

        var consumedSourceSet: Set<Int> {
            var set = Set<Int>()
            for match in matches {
                set.formUnion(match.consumedSourcePositions)
            }
            return set
        }
    }

    struct GapDPScore: Comparable {
        var matchedTargetCount: Int
        var primaryTargetCount: Int
        var planPrioritySum: Int
        var totalTimePenaltyMs: Int64
        var tieBreakPenalty: Int64

        static let zero = GapDPScore(
            matchedTargetCount: 0,
            primaryTargetCount: 0,
            planPrioritySum: 0,
            totalTimePenaltyMs: 0,
            tieBreakPenalty: 0
        )

        static func < (lhs: GapDPScore, rhs: GapDPScore) -> Bool {
            if lhs.matchedTargetCount != rhs.matchedTargetCount {
                return lhs.matchedTargetCount < rhs.matchedTargetCount
            }
            if lhs.primaryTargetCount != rhs.primaryTargetCount {
                return lhs.primaryTargetCount < rhs.primaryTargetCount
            }
            if lhs.planPrioritySum != rhs.planPrioritySum {
                return lhs.planPrioritySum < rhs.planPrioritySum
            }
            if lhs.totalTimePenaltyMs != rhs.totalTimePenaltyMs {
                return lhs.totalTimePenaltyMs > rhs.totalTimePenaltyMs
            }
            return lhs.tieBreakPenalty > rhs.tieBreakPenalty
        }

        func adding(_ other: GapDPScore) -> GapDPScore {
            let (timeSum, timeOverflow) = totalTimePenaltyMs.addingReportingOverflow(other.totalTimePenaltyMs)
            let (tieSum, tieOverflow) = tieBreakPenalty.addingReportingOverflow(other.tieBreakPenalty)
            return GapDPScore(
                matchedTargetCount: matchedTargetCount + other.matchedTargetCount,
                primaryTargetCount: primaryTargetCount + other.primaryTargetCount,
                planPrioritySum: planPrioritySum + other.planPrioritySum,
                totalTimePenaltyMs: timeOverflow ? Int64.max : timeSum,
                tieBreakPenalty: tieOverflow ? Int64.max : tieSum
            )
        }
    }

    private struct GapDPNode {
        let candidate: GapCandidate
        let score: GapDPScore
        let previousNodeIndex: Int?
    }

    private struct GapFenwickEntry {
        var score: GapDPScore
        var nodeIndex: Int?
    }

    private struct GapPendingUpdate {
        let sourceMaxOffset: Int
        let entry: GapFenwickEntry
    }

    private struct GapFenwickMaxTree {
        private var tree: [GapFenwickEntry]

        init(count: Int) {
            self.tree = Array(
                repeating: GapFenwickEntry(score: .zero, nodeIndex: nil),
                count: count + 1
            )
        }

        func queryMax(upToZeroBased index: Int) -> GapFenwickEntry {
            guard index >= 0 else {
                return GapFenwickEntry(score: .zero, nodeIndex: nil)
            }
            var best = GapFenwickEntry(score: .zero, nodeIndex: nil)
            var cursor = index + 1
            while cursor > 0 {
                let entry = tree[cursor]
                if entry.nodeIndex != nil, best.nodeIndex == nil || best.score < entry.score {
                    best = entry
                }
                cursor -= cursor & -cursor
            }
            return best
        }

        mutating func updateMax(atZeroBased index: Int, entry: GapFenwickEntry) {
            var cursor = index + 1
            while cursor < tree.count {
                let current = tree[cursor]
                if current.nodeIndex == nil || current.score < entry.score {
                    tree[cursor] = entry
                }
                cursor += cursor & -cursor
            }
        }
    }

    /// 在单间隙内通过扫描线 Fenwick DP 选出总分最优的单调不重叠候选链。
    static func selectGapCandidatesByDP(
        candidates: [GapCandidate],
        targetRange: Range<Int>,
        sourceRange: Range<Int>
    ) -> [GapCandidate] {
        let targetCount = targetRange.count
        let sourceCount = sourceRange.count
        guard !candidates.isEmpty, targetCount > 0, sourceCount > 0 else { return [] }

        let buckets = bucketizeGapCandidates(candidates, targetRange: targetRange)
        var fenwick = GapFenwickMaxTree(count: sourceCount)
        var pendingUpdates = Array(repeating: [GapPendingUpdate](), count: targetCount + 1)
        var nodes: [GapDPNode] = []
        nodes.reserveCapacity(candidates.count)
        var bestOverallIndex: Int?

        for tStart in 0..<targetCount {
            flushPendingUpdates(pendingUpdates[tStart], into: &fenwick)
            for candidate in buckets[tStart] {
                let srcMinOffset = candidate.anchorSourceRange.lowerBound - sourceRange.lowerBound
                let srcMaxOffset = candidate.anchorSourceRange.upperBound - sourceRange.lowerBound
                let targetEndOffset = candidate.targetRange.upperBound - targetRange.lowerBound
                guard srcMinOffset >= 0, srcMaxOffset < sourceCount, targetEndOffset <= targetCount else {
                    continue
                }
                let prev = fenwick.queryMax(upToZeroBased: srcMinOffset - 1)
                let totalScore = prev.score.adding(candidate.dpScore)
                let nodeIndex = nodes.count
                nodes.append(
                    GapDPNode(candidate: candidate, score: totalScore, previousNodeIndex: prev.nodeIndex)
                )
                pendingUpdates[targetEndOffset].append(
                    GapPendingUpdate(
                        sourceMaxOffset: srcMaxOffset,
                        entry: GapFenwickEntry(score: totalScore, nodeIndex: nodeIndex)
                    )
                )
                updateBestNodeIndex(&bestOverallIndex, candidateIndex: nodeIndex, score: totalScore, nodes: nodes)
            }
        }
        return backtrackGapDP(nodes: nodes, bestIndex: bestOverallIndex)
    }

    private static func bucketizeGapCandidates(
        _ candidates: [GapCandidate],
        targetRange: Range<Int>
    ) -> [[GapCandidate]] {
        var buckets = Array(repeating: [GapCandidate](), count: targetRange.count)
        for candidate in candidates {
            let startOffset = candidate.targetRange.lowerBound - targetRange.lowerBound
            if startOffset >= 0 && startOffset < targetRange.count {
                buckets[startOffset].append(candidate)
            }
        }
        return buckets
    }

    private static func flushPendingUpdates(
        _ updates: [GapPendingUpdate],
        into fenwick: inout GapFenwickMaxTree
    ) {
        for pending in updates {
            fenwick.updateMax(atZeroBased: pending.sourceMaxOffset, entry: pending.entry)
        }
    }

    private static func updateBestNodeIndex(
        _ bestIndex: inout Int?,
        candidateIndex: Int,
        score: GapDPScore,
        nodes: [GapDPNode]
    ) {
        if let current = bestIndex {
            if nodes[current].score < score {
                bestIndex = candidateIndex
            }
        } else {
            bestIndex = candidateIndex
        }
    }

    private static func backtrackGapDP(nodes: [GapDPNode], bestIndex: Int?) -> [GapCandidate] {
        var selected: [GapCandidate] = []
        var cursor = bestIndex
        while let idx = cursor {
            selected.append(nodes[idx].candidate)
            cursor = nodes[idx].previousNodeIndex
        }
        return selected.reversed()
    }

    struct GapSolveOutcome {
        let selected: [GapCandidate]
        let ambiguousTargets: Set<Int>
    }

    /// 在单间隙内收集候选、拦截无时间轴歧义目标并运行扫描线 DP；候选超限时退化为确定性单调贪心。
    static func solveGap(
        targetRange: Range<Int>,
        sourceRange: Range<Int>,
        context: GapRunContext,
        consumedSources: Set<Int>,
        passKind: GapPassKind
    ) -> GapSolveOutcome {
        let cachedSourceTokens: [Int: [CanonicalToken]] = (passKind == .tokenCanonical)
            ? buildGapSourceTokenCache(
                sourceRange: sourceRange, sources: context.sources, consumedSources: consumedSources
            )
            : [:]
        let state = GapSearchState(
            context: context,
            gapTargetEnd: targetRange.upperBound,
            searchSources: sourceRange,
            consumedSources: consumedSources,
            cachedSourceTokens: cachedSourceTokens
        )
        var allCandidates: [GapCandidate] = []
        for tPos in targetRange where !context.ambiguousPositions.contains(tPos) {
            let remaining = maxGapCandidateCount - allCandidates.count
            let local = collectCandidatesAtTarget(
                tPos: tPos,
                state: state,
                passKind: passKind,
                limit: remaining
            )
            allCandidates.append(contentsOf: local)
            if allCandidates.count > maxGapCandidateCount {
                let newlyAmbiguous = findAmbiguousUntimedGapTargets(candidates: allCandidates, context: context)
                let guardedContext = GapRunContext(
                    targets: context.targets,
                    sources: context.sources,
                    ambiguousPositions: context.ambiguousPositions.union(newlyAmbiguous),
                    pairGuard: context.pairGuard
                )
                let greedy = selectGapCandidatesGreedily(
                    targetRange: targetRange,
                    sourceRange: sourceRange,
                    context: guardedContext,
                    consumedSources: consumedSources,
                    passKind: passKind
                )
                return GapSolveOutcome(selected: greedy, ambiguousTargets: newlyAmbiguous)
            }
        }
        let newlyAmbiguous = findAmbiguousUntimedGapTargets(candidates: allCandidates, context: context)
        let filteredCandidates = newlyAmbiguous.isEmpty
            ? allCandidates
            : allCandidates.filter { candidate in
                !candidate.targetRange.contains { newlyAmbiguous.contains($0) }
            }
        let selected = selectGapCandidatesByDP(
            candidates: filteredCandidates,
            targetRange: targetRange,
            sourceRange: sourceRange
        )
        return GapSolveOutcome(selected: selected, ambiguousTargets: newlyAmbiguous)
    }

    private static func buildGapSourceTokenCache(
        sourceRange: Range<Int>,
        sources: [SourceLineEntry],
        consumedSources: Set<Int>
    ) -> [Int: [CanonicalToken]] {
        var cache: [Int: [CanonicalToken]] = [:]
        cache.reserveCapacity(sourceRange.count)
        for sPos in sourceRange where !consumedSources.contains(sPos) {
            let source = sources[sPos]
            cache[sPos] = tokenizeCanonical(text: source.line.text, keyUnits: source.keyUnits)
        }
        return cache
    }

    private struct UntimedBipartiteGraph {
        let sourcesByTarget: [Range<Int>: Set<[Int]>]
        let targetsBySource: [[Int]: Set<Range<Int>>]
        let isPrimaryBySource: [[Int]: Bool]
    }

    /// 构建「目标区间 ↔ 候选源签名」二部图连通分量拦截无时间轴歧义：
    /// - 共享任一候选源签名的目标（含跨词形无时间轴重复、已打轴与无时间轴同源竞争）归入同一分量；
    /// - 若分量存在主唱源组则按主唱源组数计（与 Step 1 主唱优先口径一致，避免 1 主唱 + 1 同文 x-bg 误伤）；
    /// - 当有效源组数 != 分量总目标数时，将该分量内所有无时间轴目标标为 `.ambiguous`。
    private static func findAmbiguousUntimedGapTargets(
        candidates: [GapCandidate],
        context: GapRunContext
    ) -> Set<Int> {
        guard !candidates.isEmpty else { return [] }
        let graph = buildUntimedBipartiteGraph(candidates: candidates)
        var visitedTargets = Set<Range<Int>>()
        var ambiguous = Set<Int>()

        for startTarget in graph.sourcesByTarget.keys where !visitedTargets.contains(startTarget) {
            let (compTargets, compSources) = exploreBipartiteComponent(
                from: startTarget, graph: graph, visitedTargets: &visitedTargets
            )
            let untimedInComp = compTargets.flatMap { range in
                range.filter { context.targets[$0].line.startMs == nil }
            }
            guard !untimedInComp.isEmpty else { continue }
            let primarySourceCount = compSources.filter { graph.isPrimaryBySource[$0] == true }.count
            let effectiveSourceCount = primarySourceCount > 0 ? primarySourceCount : compSources.count
            if effectiveSourceCount > 0 && effectiveSourceCount != compTargets.count {
                ambiguous.formUnion(untimedInComp)
            }
        }
        return ambiguous
    }

    private static func buildUntimedBipartiteGraph(candidates: [GapCandidate]) -> UntimedBipartiteGraph {
        var sourcesByTarget: [Range<Int>: Set<[Int]>] = [:]
        var targetsBySource: [[Int]: Set<Range<Int>>] = [:]
        var isPrimaryBySource: [[Int]: Bool] = [:]
        for candidate in candidates {
            let sig = candidate.consumedSourceSet.sorted()
            sourcesByTarget[candidate.targetRange, default: []].insert(sig)
            targetsBySource[sig, default: []].insert(candidate.targetRange)
            if candidate.primaryTargetCount > 0 {
                isPrimaryBySource[sig] = true
            } else if isPrimaryBySource[sig] == nil {
                isPrimaryBySource[sig] = false
            }
        }
        return UntimedBipartiteGraph(
            sourcesByTarget: sourcesByTarget,
            targetsBySource: targetsBySource,
            isPrimaryBySource: isPrimaryBySource
        )
    }

    private static func exploreBipartiteComponent(
        from startTarget: Range<Int>,
        graph: UntimedBipartiteGraph,
        visitedTargets: inout Set<Range<Int>>
    ) -> (targets: Set<Range<Int>>, sources: Set<[Int]>) {
        var compTargets: Set<Range<Int>> = [startTarget]
        var compSources: Set<[Int]> = []
        var queue: [Range<Int>] = [startTarget]
        visitedTargets.insert(startTarget)

        var head = 0
        while head < queue.count {
            let currentTarget = queue[head]
            head += 1
            for sourceSig in graph.sourcesByTarget[currentTarget] ?? [] {
                guard compSources.insert(sourceSig).inserted else { continue }
                for neighborTarget in graph.targetsBySource[sourceSig] ?? [] where visitedTargets.insert(neighborTarget).inserted {
                    compTargets.insert(neighborTarget)
                    queue.append(neighborTarget)
                }
            }
        }
        return (compTargets, compSources)
    }

    static func collectCandidatesAtTarget(
        tPos: Int,
        state: GapSearchState,
        passKind: GapPassKind,
        limit: Int
    ) -> [GapCandidate] {
        var candidates: [GapCandidate] = []
        switch passKind {
        case .exactComposite:
            collectPlanACandidates(tPos: tPos, state: state, limit: limit, into: &candidates)
            collectPlanBCandidates(tPos: tPos, state: state, limit: limit, into: &candidates)
            collectPlanCCandidates(startTargetPos: tPos, state: state, limit: limit, into: &candidates)
        case .tokenCanonical:
            collectTokenCanonicalCandidates(
                tPos: tPos,
                state: state,
                pairGuard: state.context.pairGuard,
                limit: limit,
                into: &candidates
            )
        case .parenFallback:
            collectPlanD1Candidates(tPos: tPos, state: state, limit: limit, into: &candidates)
            collectPlanD2Candidates(tPos: tPos, state: state, limit: limit, into: &candidates)
        }
        return candidates
    }

    static func candidateTimePenaltyMs(
        target: TargetLineEntry,
        sourcePositions: [Int],
        sources: [SourceLineEntry],
        coarseBaselineShiftMs: Int64?
    ) -> Int64 {
        guard let targetEffective = target.effectiveStartMs else {
            return maxPrimaryCrossSectionDiffMs + 1
        }
        guard let sourceEffective = sourcePositions.map({ sources[$0].effectiveStartMs }).min() else {
            return 0
        }
        return min(
            adjustedTimeDifference(
                targetEffective: targetEffective,
                sourceEffective: sourceEffective,
                baselineShiftMs: coarseBaselineShiftMs ?? 0
            ),
            maxPairTimePenaltyMs
        )
    }

    /// 候选超过 `maxGapCandidateCount` 时的确定性单调贪心回退，保证有界内存与耗时。
    static func selectGapCandidatesGreedily(
        targetRange: Range<Int>,
        sourceRange: Range<Int>,
        context: GapRunContext,
        consumedSources: Set<Int>,
        passKind: GapPassKind
    ) -> [GapCandidate] {
        let cachedSourceTokens: [Int: [CanonicalToken]] = (passKind == .tokenCanonical)
            ? buildGapSourceTokenCache(
                sourceRange: sourceRange, sources: context.sources, consumedSources: consumedSources
            )
            : [:]
        var selected: [GapCandidate] = []
        var localConsumed = consumedSources
        var sourceCursor = sourceRange.lowerBound
        var tPos = targetRange.lowerBound
        while tPos < targetRange.upperBound && sourceCursor < sourceRange.upperBound {
            guard !context.ambiguousPositions.contains(tPos) else {
                tPos += 1
                continue
            }
            let state = GapSearchState(
                context: context,
                gapTargetEnd: targetRange.upperBound,
                searchSources: sourceCursor..<sourceRange.upperBound,
                consumedSources: localConsumed,
                cachedSourceTokens: cachedSourceTokens
            )
            let localCandidates = collectCandidatesAtTarget(
                tPos: tPos,
                state: state,
                passKind: passKind,
                limit: maxGapCandidateCount
            )
            guard let best = localCandidates.max(by: { $0.dpScore < $1.dpScore }) else {
                tPos += 1
                continue
            }
            selected.append(best)
            localConsumed.formUnion(best.consumedSourceSet)
            sourceCursor = max(sourceCursor, best.anchorSourceRange.upperBound + 1)
            tPos = best.targetRange.upperBound
        }
        return selected
    }
}
