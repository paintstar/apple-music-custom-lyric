import Foundation
import ShinAppleKit

// 无损逐字时间轴合并的文本规范化、候选收集与第一步单调加权对齐（稀疏 DP）。

extension WordTimingMergeService {

    struct TargetLineEntry {
        let lineIndex: Int
        let line: LyricLine
        let normalized: String
        let utf16Units: [UInt16]
        let leadingUTF16: Int
        let trimmedUTF16: [UInt16]
        let effectiveStartMs: Int64?
        /// 有效字符匹配键（忽略标点、空白、大小写与全半角，见 `+MatchKey`）。
        let matchKey: String
        let keyUnits: [MatchKeyUnit]
        let graphemes: [GraphemeSlot]
    }

    struct SourceLineEntry {
        let lineIndex: Int
        let line: LyricLine
        let startMs: Int64
        let wordSpans: [LyricWordSpan]
        let isBackground: Bool
        let parentLineId: UUID?
        let normalized: String
        let utf16Units: [UInt16]
        let leadingUTF16: Int
        let trimmedEndUTF16: Int
        let trimmedUTF16: [UInt16]
        let effectiveStartMs: Int64
        let matchKey: String
        let keyUnits: [MatchKeyUnit]
        let graphemes: [GraphemeSlot]
    }

    private struct AlignmentScore: Comparable {
        var matchCount: Int
        var primarySourceScore: Int
        var totalTimePenaltyMs: Int64
        var exactProjectableScore: Int
        var tieBreakPenalty: Int64

        static let zero = AlignmentScore(
            matchCount: 0,
            primarySourceScore: 0,
            totalTimePenaltyMs: 0,
            exactProjectableScore: 0,
            tieBreakPenalty: 0
        )

        static func < (lhs: AlignmentScore, rhs: AlignmentScore) -> Bool {
            if lhs.matchCount != rhs.matchCount {
                return lhs.matchCount < rhs.matchCount
            }
            if lhs.primarySourceScore != rhs.primarySourceScore {
                return lhs.primarySourceScore < rhs.primarySourceScore
            }
            if lhs.totalTimePenaltyMs != rhs.totalTimePenaltyMs {
                return lhs.totalTimePenaltyMs > rhs.totalTimePenaltyMs
            }
            if lhs.exactProjectableScore != rhs.exactProjectableScore {
                return lhs.exactProjectableScore < rhs.exactProjectableScore
            }
            return lhs.tieBreakPenalty > rhs.tieBreakPenalty
        }

        func adding(_ other: AlignmentScore) -> AlignmentScore {
            let (timeSum, timeOverflow) = totalTimePenaltyMs.addingReportingOverflow(other.totalTimePenaltyMs)
            let (tieSum, tieOverflow) = tieBreakPenalty.addingReportingOverflow(other.tieBreakPenalty)
            return AlignmentScore(
                matchCount: matchCount + other.matchCount,
                primarySourceScore: primarySourceScore + other.primarySourceScore,
                totalTimePenaltyMs: timeOverflow ? Int64.max : timeSum,
                exactProjectableScore: exactProjectableScore + other.exactProjectableScore,
                tieBreakPenalty: tieOverflow ? Int64.max : tieSum
            )
        }
    }

    private struct MatchNode {
        let targetPos: Int
        let sourcePos: Int
        let score: AlignmentScore
        let previousNodeIndex: Int?
    }

    private struct FenwickEntry {
        var score: AlignmentScore
        var nodeIndex: Int?
    }

    private struct FenwickMaxTree {
        private var tree: [FenwickEntry]

        init(count: Int) {
            self.tree = Array(
                repeating: FenwickEntry(score: .zero, nodeIndex: nil),
                count: count + 1
            )
        }

        func queryMax(upToZeroBased index: Int) -> FenwickEntry {
            guard index >= 0 else {
                return FenwickEntry(score: .zero, nodeIndex: nil)
            }
            var best = FenwickEntry(score: .zero, nodeIndex: nil)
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

        mutating func updateMax(atZeroBased index: Int, entry: FenwickEntry) {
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

    private struct TrimSlice {
        let utf16Units: [UInt16]
        let leadingUTF16: Int
        let trimmedEndUTF16: Int
        let trimmedUTF16: [UInt16]
    }

    // MARK: - 规范化与候选收集

    /// 规范化文本：NFKC + 去首尾空白 + 合并连续空白 + 忽略大小写。
    static func normalizeText(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let trimmed = nfkc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var collapsed = ""
        collapsed.reserveCapacity(trimmed.count)
        var inWhitespace = false
        for character in trimmed {
            if character.isWhitespace {
                if !inWhitespace {
                    collapsed.append(" ")
                    inWhitespace = true
                }
            } else {
                collapsed.append(character)
                inWhitespace = false
            }
        }
        return collapsed.lowercased()
    }

    static func collectTargets(
        from document: LyricDocument,
        existingUserDelayMs: Int64
    ) -> [TargetLineEntry] {
        var result: [TargetLineEntry] = []
        result.reserveCapacity(document.lines.count)
        for (index, line) in document.lines.enumerated() {
            let normalized = normalizeText(line.text)
            guard !normalized.isEmpty else { continue }
            let slice = trimmedUTF16Slice(of: line.text)
            let profile = makeMatchKeyProfile(text: line.text, normalized: normalized)
            let effectiveStartMs: Int64? = line.startMs.flatMap { rawStart in
                effectiveTimeMs(
                    rawMs: rawStart,
                    sourceOffsetMs: document.sourceOffsetMs,
                    userDelayMs: existingUserDelayMs
                )
            }
            result.append(
                TargetLineEntry(
                    lineIndex: index,
                    line: line,
                    normalized: normalized,
                    utf16Units: slice.utf16Units,
                    leadingUTF16: slice.leadingUTF16,
                    trimmedUTF16: slice.trimmedUTF16,
                    effectiveStartMs: effectiveStartMs,
                    matchKey: profile.matchKey,
                    keyUnits: profile.units,
                    graphemes: profile.graphemes
                )
            )
        }
        return result
    }

    static func collectSources(from document: LyricDocument) -> [SourceLineEntry] {
        var result: [SourceLineEntry] = []
        result.reserveCapacity(document.lines.count)
        for (index, line) in document.lines.enumerated() {
            guard let startMs = line.startMs,
                  let wordSpans = line.wordSpans,
                  !wordSpans.isEmpty
            else {
                continue
            }
            let normalized = normalizeText(line.text)
            guard !normalized.isEmpty else { continue }
            guard let effectiveStartMs = effectiveTimeMs(
                rawMs: startMs,
                sourceOffsetMs: document.sourceOffsetMs,
                userDelayMs: 0
            ) else {
                continue
            }
            let slice = trimmedUTF16Slice(of: line.text)
            let profile = makeMatchKeyProfile(text: line.text, normalized: normalized)
            result.append(
                SourceLineEntry(
                    lineIndex: index,
                    line: line,
                    startMs: startMs,
                    wordSpans: wordSpans,
                    isBackground: line.isBackground == true,
                    parentLineId: line.parentLineId,
                    normalized: normalized,
                    utf16Units: slice.utf16Units,
                    leadingUTF16: slice.leadingUTF16,
                    trimmedEndUTF16: slice.trimmedEndUTF16,
                    trimmedUTF16: slice.trimmedUTF16,
                    effectiveStartMs: effectiveStartMs,
                    matchKey: profile.matchKey,
                    keyUnits: profile.units,
                    graphemes: profile.graphemes
                )
            )
        }
        return result
    }

    // MARK: - 第一步：歧义识别与全局单调对齐

    static func findAmbiguousUntimedTargets(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry]
    ) -> Set<Int> {
        var targetCounts: [String: Int] = [:]
        for target in targets {
            targetCounts[target.matchKey, default: 0] += 1
        }
        var primarySourceCounts: [String: Int] = [:]
        var totalSourceCounts: [String: Int] = [:]
        for source in sources {
            totalSourceCounts[source.matchKey, default: 0] += 1
            if !source.isBackground {
                primarySourceCounts[source.matchKey, default: 0] += 1
            }
        }
        var ambiguous = Set<Int>()
        for (tPos, target) in targets.enumerated() {
            guard target.line.startMs == nil else { continue }
            let primaryCount = primarySourceCounts[target.matchKey, default: 0]
            let referenceCount = primaryCount > 0
                ? primaryCount
                : totalSourceCounts[target.matchKey, default: 0]
            let tgtCount = targetCounts[target.matchKey, default: 0]
            if referenceCount > 0, tgtCount != referenceCount {
                ambiguous.insert(tPos)
            }
        }
        return ambiguous
    }

    static func alignMonotonically(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        ambiguousPositions: Set<Int>,
        coarseBaselineShiftMs: Int64?
    ) -> [Int: Int] {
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

        var candidatePairCount = 0
        for (tPos, target) in targets.enumerated() where !ambiguousPositions.contains(tPos) {
            candidatePairCount += sourceIndicesByNorm[target.matchKey]?.count ?? 0
            if candidatePairCount > maxSparsePairCount {
                return greedyMonotonicAlign(
                    targets: targets,
                    sources: sources,
                    ambiguousPositions: ambiguousPositions,
                    sourceIndicesByNorm: sourceIndicesByNorm,
                    pairGuard: pairGuard
                )
            }
        }
        guard candidatePairCount > 0 else { return [:] }

        var fenwick = FenwickMaxTree(count: sources.count)
        var nodes: [MatchNode] = []
        nodes.reserveCapacity(candidatePairCount)
        var bestOverallIndex: Int?

        for (tPos, target) in targets.enumerated() where !ambiguousPositions.contains(tPos) {
            guard let sourcePositions = sourceIndicesByNorm[target.matchKey] else { continue }
            // 按 sPos 降序遍历，保证同一 target 行不会在同一轮互相串用。
            for sPos in sourcePositions.reversed() {
                let source = sources[sPos]
                guard pairGuard.isAllowed(target: target, targetPos: tPos, source: source, sourcePos: sPos) else {
                    continue
                }
                let prev = fenwick.queryMax(upToZeroBased: sPos - 1)
                let pairContribution = scoreForPair(
                    target: target,
                    targetPos: tPos,
                    source: source,
                    sourcePos: sPos,
                    baselineShiftMs: coarseBaselineShiftMs ?? 0
                )
                let totalScore = prev.score.adding(pairContribution)
                let nodeIndex = nodes.count
                nodes.append(
                    MatchNode(
                        targetPos: tPos, sourcePos: sPos, score: totalScore, previousNodeIndex: prev.nodeIndex
                    )
                )
                fenwick.updateMax(atZeroBased: sPos, entry: FenwickEntry(score: totalScore, nodeIndex: nodeIndex))
                if bestOverallIndex == nil || nodes[bestOverallIndex!].score < totalScore {
                    bestOverallIndex = nodeIndex
                }
            }
        }

        var matched: [Int: Int] = [:]
        var cursor = bestOverallIndex
        while let idx = cursor {
            matched[nodes[idx].targetPos] = nodes[idx].sourcePos
            cursor = nodes[idx].previousNodeIndex
        }
        return matched
    }

    private static func greedyMonotonicAlign(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        ambiguousPositions: Set<Int>,
        sourceIndicesByNorm: [String: [Int]],
        pairGuard: PrimaryPairGuard
    ) -> [Int: Int] {
        var matched: [Int: Int] = [:]
        var minSourcePos = 0
        for (tPos, target) in targets.enumerated() where !ambiguousPositions.contains(tPos) {
            guard let candidates = sourceIndicesByNorm[target.matchKey] else { continue }
            if let chosen = candidates.first(where: { sPos in
                sPos >= minSourcePos
                    && pairGuard.isAllowed(target: target, targetPos: tPos, source: sources[sPos], sourcePos: sPos)
            }) {
                matched[tPos] = chosen
                minSourcePos = chosen + 1
            }
        }
        return matched
    }

    private static func scoreForPair(
        target: TargetLineEntry,
        targetPos: Int,
        source: SourceLineEntry,
        sourcePos: Int,
        baselineShiftMs: Int64
    ) -> AlignmentScore {
        let timePenalty: Int64
        if let targetEffective = target.effectiveStartMs {
            timePenalty = min(
                adjustedTimeDifference(
                    targetEffective: targetEffective,
                    sourceEffective: source.effectiveStartMs,
                    baselineShiftMs: baselineShiftMs
                ),
                maxPairTimePenaltyMs
            )
        } else {
            timePenalty = 0
        }

        let exactScore: Int
        if target.utf16Units == source.utf16Units {
            exactScore = 2
        } else if target.trimmedUTF16 == source.trimmedUTF16 {
            exactScore = 1
        } else {
            exactScore = 0
        }

        let indexDelta = Int64(abs(targetPos - sourcePos))
        return AlignmentScore(
            matchCount: 1,
            primarySourceScore: source.isBackground ? 0 : 1,
            totalTimePenaltyMs: timePenalty,
            exactProjectableScore: exactScore,
            tieBreakPenalty: indexDelta
        )
    }

    // MARK: - 通用数值与 UTF-16 工具

    private static func trimmedUTF16Slice(of text: String) -> TrimSlice {
        let utf16Units = Array(text.utf16)
        var startIndex = text.startIndex
        while startIndex < text.endIndex, text[startIndex].isWhitespace {
            startIndex = text.index(after: startIndex)
        }
        var endIndex = text.endIndex
        while endIndex > startIndex {
            let prev = text.index(before: endIndex)
            if text[prev].isWhitespace {
                endIndex = prev
            } else {
                break
            }
        }
        let leadingUTF16 = text.utf16.distance(from: text.startIndex, to: startIndex)
        let trimmedEndUTF16 = text.utf16.distance(from: text.startIndex, to: endIndex)
        let trimmed = leadingUTF16 < trimmedEndUTF16
            ? Array(utf16Units[leadingUTF16..<trimmedEndUTF16])
            : []
        return TrimSlice(
            utf16Units: utf16Units,
            leadingUTF16: leadingUTF16,
            trimmedEndUTF16: trimmedEndUTF16,
            trimmedUTF16: trimmed
        )
    }

    private static func effectiveTimeMs(
        rawMs: Int64,
        sourceOffsetMs: Int64,
        userDelayMs: Int64
    ) -> Int64? {
        let (minusOffset, overflow1) = rawMs.subtractingReportingOverflow(sourceOffsetMs)
        guard !overflow1 else { return nil }
        let (effective, overflow2) = minusOffset.addingReportingOverflow(userDelayMs)
        guard !overflow2 else { return nil }
        return effective
    }

    static func clampedAbsoluteDifference(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (diff, overflow) = lhs.subtractingReportingOverflow(rhs)
        if overflow { return Int64.max }
        if diff == Int64.min { return Int64.max }
        return abs(diff)
    }
}
