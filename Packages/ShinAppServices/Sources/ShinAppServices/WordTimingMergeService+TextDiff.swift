import Foundation

// 无损逐字时间轴合并的第四步：未匹配行在锚点窗口内的邻近文本差异识别。

extension WordTimingMergeService {

    private struct GapDiffCandidate {
        let targetPos: Int
        let sourcePos: Int
        let similarity: Double
        let timeDiffMs: Int64
    }

    struct GapTextDiffInput {
        let targets: [TargetLineEntry]
        let sources: [SourceLineEntry]
        let anchors: [AlignmentAnchor]
        let consumedSources: Set<Int>
        let statuses: [WordTimingMergeLineStatus]
        let coarseBaselineShiftMs: Int64?
    }

    static func findGapTextDiffs(input: GapTextDiffInput) -> [Int: String] {
        let gaps = computeGaps(
            anchors: input.anchors,
            targetCount: input.targets.count,
            sourceCount: input.sources.count
        )
        var diffs: [Int: String] = [:]
        for gap in gaps {
            let gapTargets = gap.targetRange.filter { input.statuses[$0] == .unmatched }
            guard !gapTargets.isEmpty else { continue }
            let gapSources = gap.sourceRange.filter { !input.consumedSources.contains($0) }
            guard !gapSources.isEmpty else { continue }
            let gapMatches = matchGapDiffs(
                gapTargets: gapTargets,
                gapSources: gapSources,
                input: input
            )
            for (tPos, sourceText) in gapMatches {
                diffs[tPos] = sourceText
            }
        }
        return diffs
    }

    private static func matchGapDiffs(
        gapTargets: [Int],
        gapSources: [Int],
        input: GapTextDiffInput
    ) -> [Int: String] {
        let baseline = input.coarseBaselineShiftMs ?? 0
        var candidates: [GapDiffCandidate] = []
        for (offsetIndex, tPos) in gapTargets.enumerated() {
            let target = input.targets[tPos]
            guard !target.matchKey.hasPrefix(punctuationOnlyKeyPrefix) else { continue }
            let windowSources = boundedGapWindow(
                gapSources: gapSources,
                targetOffset: offsetIndex,
                totalGapTargets: gapTargets.count
            )
            for sPos in windowSources {
                let source = input.sources[sPos]
                guard !source.matchKey.hasPrefix(punctuationOnlyKeyPrefix) else { continue }
                let timeDiff: Int64
                if let targetEffective = target.effectiveStartMs {
                    let adjusted = adjustedTimeDifference(
                        targetEffective: targetEffective,
                        sourceEffective: source.effectiveStartMs,
                        baselineShiftMs: baseline
                    )
                    // 两侧均已打轴时拦截跨段无关句乱连。
                    guard adjusted <= maxPrimaryCrossSectionDiffMs else { continue }
                    timeDiff = adjusted
                } else {
                    timeDiff = Int64(abs(tPos - sPos))
                }
                let similarity = textDiffSimilarity(target: target, source: source)
                guard similarity >= textDiffSimilarityThreshold else { continue }
                candidates.append(
                    GapDiffCandidate(
                        targetPos: tPos,
                        sourcePos: sPos,
                        similarity: similarity,
                        timeDiffMs: timeDiff
                    )
                )
            }
        }
        return selectMonotonicGapDiffs(candidates: candidates, sources: input.sources)
    }

    private static func selectMonotonicGapDiffs(
        candidates: [GapDiffCandidate],
        sources: [SourceLineEntry]
    ) -> [Int: String] {
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.similarity != rhs.similarity { return lhs.similarity > rhs.similarity }
            if lhs.timeDiffMs != rhs.timeDiffMs { return lhs.timeDiffMs < rhs.timeDiffMs }
            if lhs.targetPos != rhs.targetPos { return lhs.targetPos < rhs.targetPos }
            return lhs.sourcePos < rhs.sourcePos
        }
        var selectedPairs: [(targetPos: Int, sourcePos: Int)] = []
        var result: [Int: String] = [:]
        for candidate in sorted {
            let conflicts = selectedPairs.contains { existing in
                existing.targetPos == candidate.targetPos
                    || existing.sourcePos == candidate.sourcePos
                    || (candidate.targetPos < existing.targetPos && candidate.sourcePos > existing.sourcePos)
                    || (candidate.targetPos > existing.targetPos && candidate.sourcePos < existing.sourcePos)
            }
            guard !conflicts else { continue }
            selectedPairs.append((candidate.targetPos, candidate.sourcePos))
            result[candidate.targetPos] = sources[candidate.sourcePos].line.text
        }
        return result
    }

    private static func boundedGapWindow(
        gapSources: [Int],
        targetOffset: Int,
        totalGapTargets: Int
    ) -> ArraySlice<Int> {
        guard gapSources.count > 16 else { return gapSources[...] }
        let ratio = Double(targetOffset) / Double(max(totalGapTargets, 1))
        let center = Int((ratio * Double(gapSources.count)).rounded(.down))
        let low = max(0, center - 8)
        let high = min(gapSources.count, center + 9)
        return gapSources[low..<high]
    }

    /// 结合 `matchKey`（已含 NFKC、小写、简繁归一与去标点）字符 LCS 与纯拉丁多词短句词级重叠门控。
    private static func textDiffSimilarity(target: TargetLineEntry, source: SourceLineEntry) -> Double {
        if !containsEastAsianScript(target.matchKey), !containsEastAsianScript(source.matchKey) {
            let lhsTokens = extractWordTokens(fromNormalized: target.normalized)
            let rhsTokens = extractWordTokens(fromNormalized: source.normalized)
            if lhsTokens.count >= 2, rhsTokens.count >= 2 {
                let shared = sharedTokenCount(lhsTokens, rhsTokens)
                let wordDice = (2.0 * Double(shared)) / Double(lhsTokens.count + rhsTokens.count)
                guard shared >= 1 || wordDice >= 0.25 else {
                    return 0
                }
            }
        }
        return textSimilarity(target.matchKey, source.matchKey)
    }

    /// 基于去除空白后的字符 LCS 重叠率（兼顾中日韩与拉丁语序，降低无序单字误报）。
    static func textSimilarity(_ lhsNormalized: String, _ rhsNormalized: String) -> Double {
        let lhsChars = lhsNormalized.filter { !$0.isWhitespace }
        let rhsChars = rhsNormalized.filter { !$0.isWhitespace }
        let total = lhsChars.count + rhsChars.count
        guard total > 0 else { return 0 }
        let left = Array(lhsChars)
        let right = Array(rhsChars)
        if left.count * right.count > 250_000 {
            return multisetOverlap(left, right)
        }
        var previous = Array(repeating: 0, count: right.count + 1)
        var current = Array(repeating: 0, count: right.count + 1)
        for i in 0..<left.count {
            for j in 0..<right.count {
                if left[i] == right[j] {
                    current[j + 1] = previous[j] + 1
                } else {
                    current[j + 1] = max(previous[j + 1], current[j])
                }
            }
            swap(&previous, &current)
            for j in 0..<current.count {
                current[j] = 0
            }
        }
        return (2.0 * Double(previous[right.count])) / Double(total)
    }

    static func containsEastAsianScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3400...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x20000...0x2FA1F).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0x1100...0x11FF).contains(v)
        }
    }

    private static func extractWordTokens(fromNormalized normalized: String) -> [String] {
        normalized.split(whereSeparator: \.isWhitespace).compactMap { part in
            let cleaned = String(part.filter { !isIgnorableInMatchKey($0) })
            return cleaned.isEmpty ? nil : cleaned
        }
    }

    private static func sharedTokenCount(_ left: [String], _ right: [String]) -> Int {
        var counts: [String: Int] = [:]
        for token in left { counts[token, default: 0] += 1 }
        var shared = 0
        for token in right {
            if let remaining = counts[token], remaining > 0 {
                shared += 1
                counts[token] = remaining - 1
            }
        }
        return shared
    }

    private static func multisetOverlap(_ left: [Character], _ right: [Character]) -> Double {
        var counts: [Character: Int] = [:]
        for ch in left { counts[ch, default: 0] += 1 }
        var shared = 0
        for ch in right {
            if let remaining = counts[ch], remaining > 0 {
                shared += 1
                counts[ch] = remaining - 1
            }
        }
        return (2.0 * Double(shared)) / Double(left.count + right.count)
    }
}
