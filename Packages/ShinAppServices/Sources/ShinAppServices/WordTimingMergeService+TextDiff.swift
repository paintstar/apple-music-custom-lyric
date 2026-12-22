import Foundation

// 无损逐字时间轴合并的第四步：未匹配行在锚点窗口内的邻近文本差异识别。

extension WordTimingMergeService {

    private struct GapCandidate {
        let targetPos: Int
        let sourcePos: Int
        let similarity: Double
        let timeDiffMs: Int64
    }

    static func findGapTextDiffs(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        matchedSourceByTarget: [Int: Int],
        statuses: [WordTimingMergeLineStatus]
    ) -> [Int: String] {
        let anchors = matchedSourceByTarget
            .map { (targetPos: $0.key, sourcePos: $0.value) }
            .sorted { $0.targetPos < $1.targetPos }

        var boundaries: [(targetPos: Int, sourcePos: Int)] = [(-1, -1)]
        boundaries.append(contentsOf: anchors)
        boundaries.append((targets.count, sources.count))

        var diffs: [Int: String] = [:]
        for idx in 0..<(boundaries.count - 1) {
            let startTarget = boundaries[idx].targetPos + 1
            let endTarget = boundaries[idx + 1].targetPos
            let startSource = boundaries[idx].sourcePos + 1
            let endSource = boundaries[idx + 1].sourcePos
            guard startTarget < endTarget, startSource < endSource else { continue }

            let gapTargets = (startTarget..<endTarget).filter { statuses[$0] == .unmatched }
            guard !gapTargets.isEmpty else { continue }
            let gapSources = Array(startSource..<endSource)
            let gapMatches = matchGapDiffs(
                gapTargets: gapTargets,
                gapSources: gapSources,
                targets: targets,
                sources: sources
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
        targets: [TargetLineEntry],
        sources: [SourceLineEntry]
    ) -> [Int: String] {
        var candidates: [GapCandidate] = []
        for (offsetIndex, tPos) in gapTargets.enumerated() {
            let target = targets[tPos]
            let windowSources = boundedGapWindow(
                gapSources: gapSources,
                targetOffset: offsetIndex,
                totalGapTargets: gapTargets.count
            )
            for sPos in windowSources {
                let source = sources[sPos]
                let similarity = textSimilarity(target.normalized, source.normalized)
                guard similarity >= textDiffSimilarityThreshold else { continue }
                let timeDiff = target.effectiveStartMs.map {
                    clampedAbsoluteDifference($0, source.effectiveStartMs)
                } ?? Int64(abs(tPos - sPos))
                candidates.append(
                    GapCandidate(
                        targetPos: tPos,
                        sourcePos: sPos,
                        similarity: similarity,
                        timeDiffMs: timeDiff
                    )
                )
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.similarity != rhs.similarity { return lhs.similarity > rhs.similarity }
            if lhs.timeDiffMs != rhs.timeDiffMs { return lhs.timeDiffMs < rhs.timeDiffMs }
            if lhs.targetPos != rhs.targetPos { return lhs.targetPos < rhs.targetPos }
            return lhs.sourcePos < rhs.sourcePos
        }

        var usedTargets = Set<Int>()
        var usedSources = Set<Int>()
        var result: [Int: String] = [:]
        for candidate in candidates {
            guard !usedTargets.contains(candidate.targetPos),
                  !usedSources.contains(candidate.sourcePos)
            else {
                continue
            }
            usedTargets.insert(candidate.targetPos)
            usedSources.insert(candidate.sourcePos)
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
