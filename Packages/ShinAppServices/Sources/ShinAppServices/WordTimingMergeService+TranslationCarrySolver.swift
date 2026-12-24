import Foundation
import ShinAppleKit

// 译文继承的单调 Fenwick DP 求解器与零覆盖写入。

private struct CarryOverScore: Comparable {
    var matchCount: Int
    var primaryIncomingCount: Int
    var planPrioritySum: Int
    var totalTimePenaltyMs: Int64
    var tieBreakPenalty: Int64

    static let zero = CarryOverScore(
        matchCount: 0, primaryIncomingCount: 0, planPrioritySum: 0, totalTimePenaltyMs: 0, tieBreakPenalty: 0
    )

    static func < (lhs: CarryOverScore, rhs: CarryOverScore) -> Bool {
        if lhs.matchCount != rhs.matchCount { return lhs.matchCount < rhs.matchCount }
        if lhs.primaryIncomingCount != rhs.primaryIncomingCount {
            return lhs.primaryIncomingCount < rhs.primaryIncomingCount
        }
        if lhs.planPrioritySum != rhs.planPrioritySum { return lhs.planPrioritySum < rhs.planPrioritySum }
        if lhs.totalTimePenaltyMs != rhs.totalTimePenaltyMs {
            return lhs.totalTimePenaltyMs > rhs.totalTimePenaltyMs
        }
        return lhs.tieBreakPenalty > rhs.tieBreakPenalty
    }

    func adding(_ other: CarryOverScore) -> CarryOverScore {
        let (tSum, tOver) = totalTimePenaltyMs.addingReportingOverflow(other.totalTimePenaltyMs)
        let (bSum, bOver) = tieBreakPenalty.addingReportingOverflow(other.tieBreakPenalty)
        return CarryOverScore(
            matchCount: matchCount + other.matchCount,
            primaryIncomingCount: primaryIncomingCount + other.primaryIncomingCount,
            planPrioritySum: planPrioritySum + other.planPrioritySum,
            totalTimePenaltyMs: tOver ? Int64.max : tSum,
            tieBreakPenalty: bOver ? Int64.max : bSum
        )
    }
}

private struct CarryOverFenwick {
    private var scores: [CarryOverScore]
    private var indices: [Int?]

    init(count: Int) {
        self.scores = Array(repeating: .zero, count: count + 1)
        self.indices = Array(repeating: nil, count: count + 1)
    }

    func queryMax(upToZeroBased index: Int) -> (score: CarryOverScore, nodeIndex: Int?) {
        guard index >= 0 else { return (.zero, nil) }
        var bestScore = CarryOverScore.zero
        var bestNode: Int?
        var cursor = index + 1
        while cursor > 0 {
            if let node = indices[cursor], bestNode == nil || bestScore < scores[cursor] {
                bestScore = scores[cursor]
                bestNode = node
            }
            cursor -= cursor & -cursor
        }
        return (bestScore, bestNode)
    }

    mutating func updateMax(atZeroBased index: Int, score: CarryOverScore, nodeIndex: Int) {
        var cursor = index + 1
        while cursor < scores.count {
            if indices[cursor] == nil || scores[cursor] < score {
                scores[cursor] = score
                indices[cursor] = nodeIndex
            }
            cursor += cursor & -cursor
        }
    }
}

private struct CarryDPNode {
    let anchor: WordTimingMergeService.CarryOverAnchor
    let score: CarryOverScore
    let prev: Int?
}

private struct CarryPendingUpdate {
    let extMax: Int
    let score: CarryOverScore
    let nodeIndex: Int
}

extension WordTimingMergeService {

    private static func candidateScore(_ item: CarryOverCandidate) -> CarryOverScore {
        CarryOverScore(
            matchCount: 1,
            primaryIncomingCount: item.isPrimaryIncoming ? 1 : 0,
            planPrioritySum: item.priority,
            totalTimePenaltyMs: item.timePenaltyMs,
            tieBreakPenalty: Int64(abs(item.incomingPos - item.existingRange.lowerBound))
        )
    }

    static func computeCarryGaps(
        anchors: [CarryOverAnchor], incomingCount: Int, existingCount: Int
    ) -> [(incomingRange: Range<Int>, existingRange: Range<Int>)] {
        let sorted = anchors.sorted { $0.incomingPos < $1.incomingPos }
        var bounds = [CarryOverAnchor(incomingPos: -1, existingRange: -1 ... -1)]
        bounds.append(contentsOf: sorted)
        bounds.append(CarryOverAnchor(incomingPos: incomingCount, existingRange: existingCount...existingCount))
        var gaps: [(Range<Int>, Range<Int>)] = []
        for idx in 0..<(bounds.count - 1) {
            let iStart = bounds[idx].incomingPos + 1
            let iEnd = bounds[idx + 1].incomingPos
            let eStart = bounds[idx].existingRange.upperBound + 1
            let eEnd = bounds[idx + 1].existingRange.lowerBound
            if iStart < iEnd, eStart < eEnd { gaps.append((iStart..<iEnd, eStart..<eEnd)) }
        }
        return gaps
    }

    static func filterAmbiguousUntimedCarryCandidates(
        _ candidates: [CarryOverCandidate], ctx: CarryOverContext
    ) -> [CarryOverCandidate] {
        guard !candidates.isEmpty else { return [] }
        var extByInc: [Int: Set<ClosedRange<Int>>] = [:]
        var incByExt: [ClosedRange<Int>: Set<Int>] = [:]
        for item in candidates {
            extByInc[item.incomingPos, default: []].insert(item.existingRange)
            incByExt[item.existingRange, default: []].insert(item.incomingPos)
        }
        return candidates.filter { item in
            let incUntimed = ctx.incoming[item.incomingPos].line.startMs == nil
            let extUntimed = item.existingRange.contains { ctx.existing[$0].line.startMs == nil }
            if incUntimed && (extByInc[item.incomingPos]?.count ?? 0) > 1 { return false }
            if extUntimed && (incByExt[item.existingRange]?.count ?? 0) > 1 { return false }
            return true
        }
    }

    static func selectCarryCandidatesMonotonically(
        candidates: [CarryOverCandidate], incomingRange: Range<Int>, existingRange: Range<Int>
    ) -> [CarryOverAnchor] {
        guard !candidates.isEmpty, !incomingRange.isEmpty, !existingRange.isEmpty else { return [] }
        if candidates.count > maxSparsePairCount {
            return selectCarryCandidatesGreedily(candidates, existingOffset: existingRange.lowerBound)
        }
        var buckets = Array(repeating: [CarryOverCandidate](), count: incomingRange.count)
        for item in candidates {
            let offset = item.incomingPos - incomingRange.lowerBound
            if offset >= 0 && offset < buckets.count { buckets[offset].append(item) }
        }
        var fenwick = CarryOverFenwick(count: existingRange.count)
        var nodes: [CarryDPNode] = []
        nodes.reserveCapacity(candidates.count)
        var bestIdx: Int?

        for bucket in buckets where !bucket.isEmpty {
            var updates: [CarryPendingUpdate] = []
            for item in bucket {
                let eMin = item.existingRange.lowerBound - existingRange.lowerBound
                let eMax = item.existingRange.upperBound - existingRange.lowerBound
                guard eMin >= 0, eMax < existingRange.count else { continue }
                let prev = fenwick.queryMax(upToZeroBased: eMin - 1)
                let total = prev.score.adding(candidateScore(item))
                let nodeIdx = nodes.count
                let anchor = CarryOverAnchor(incomingPos: item.incomingPos, existingRange: item.existingRange)
                nodes.append(CarryDPNode(anchor: anchor, score: total, prev: prev.nodeIndex))
                updates.append(CarryPendingUpdate(extMax: eMax, score: total, nodeIndex: nodeIdx))
                if bestIdx == nil || nodes[bestIdx!].score < total { bestIdx = nodeIdx }
            }
            for upd in updates {
                fenwick.updateMax(atZeroBased: upd.extMax, score: upd.score, nodeIndex: upd.nodeIndex)
            }
        }
        var result: [CarryOverAnchor] = []
        var cursor = bestIdx
        while let idx = cursor {
            result.append(nodes[idx].anchor)
            cursor = nodes[idx].prev
        }
        return result.reversed()
    }

    static func selectCarryCandidatesGreedily(
        _ candidates: [CarryOverCandidate], existingOffset: Int
    ) -> [CarryOverAnchor] {
        var result: [CarryOverAnchor] = []
        var lastInc = -1
        var minExt = existingOffset
        for item in candidates.sorted(by: {
            $0.incomingPos != $1.incomingPos ? $0.incomingPos < $1.incomingPos : candidateScore($1) < candidateScore($0)
        }) {
            guard item.incomingPos > lastInc, item.existingRange.lowerBound >= minExt else { continue }
            result.append(CarryOverAnchor(incomingPos: item.incomingPos, existingRange: item.existingRange))
            lastInc = item.incomingPos
            minExt = item.existingRange.upperBound + 1
        }
        return result
    }

    static func applyCarriedTranslations(
        anchors: [CarryOverAnchor], ctx: CarryOverContext, into incomingDocument: LyricDocument
    ) -> (document: LyricDocument, carriedLineCount: Int) {
        guard !anchors.isEmpty else { return (incomingDocument, 0) }
        var incomingLangs = Set<String>()
        for line in incomingDocument.lines {
            for (lang, trans) in line.translations where !trans.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                incomingLangs.insert(lang)
            }
        }
        var outputLines = incomingDocument.lines
        var carriedCount = 0
        for anchor in anchors where mergeCarriedTranslationsIntoLine(
            anchor: anchor, ctx: ctx, incomingLangs: incomingLangs, outputLines: &outputLines
        ) {
            carriedCount += 1
        }
        guard carriedCount > 0 else { return (incomingDocument, 0) }
        var updated = incomingDocument
        updated.lines = outputLines
        return (updated, carriedCount)
    }

    private static func mergeCarriedTranslationsIntoLine(
        anchor: CarryOverAnchor,
        ctx: CarryOverContext,
        incomingLangs: Set<String>,
        outputLines: inout [LyricLine]
    ) -> Bool {
        let incEntry = ctx.incoming[anchor.incomingPos]
        var line = outputLines[incEntry.lineIndex]
        if line.isBackground == true,
           !anchor.existingRange.allSatisfy({ ctx.existing[$0].line.isBackground == true }) {
            return false
        }
        let candidates = collectAnchorTranslations(range: anchor.existingRange, existing: ctx.existing)
        guard !candidates.isEmpty else { return false }
        let isPureFiller = isAllBoundaryVocalFillerLine(
            tokenizeCanonical(text: line.text, keyUnits: incEntry.keyUnits)
        )
        var didCarry = false
        for lang in candidates.keys.sorted() {
            let currentText = line.translations[lang]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard currentText.isEmpty, !(incomingLangs.contains(lang) && isPureFiller),
                  let text = candidates[lang]
            else { continue }
            line.translations[lang] = Translation(text: text, source: .imported, needsReview: false)
            didCarry = true
        }
        if didCarry { outputLines[incEntry.lineIndex] = line }
        return didCarry
    }

    private static func collectAnchorTranslations(
        range: ClosedRange<Int>, existing: [TargetLineEntry]
    ) -> [String: String] {
        guard let firstPos = range.first else { return [:] }
        var result: [String: String] = [:]
        for lang in existing[firstPos].line.translations.keys.sorted() {
            var uniqueParts: [String] = []
            var allValid = true
            for ePos in range {
                let raw = existing[ePos].line.translations[lang]
                let cleaned = raw?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard raw?.needsReview == false, !cleaned.isEmpty else {
                    allValid = false
                    break
                }
                if !uniqueParts.contains(cleaned) { uniqueParts.append(cleaned) }
            }
            if allValid, !uniqueParts.isEmpty {
                result[lang] = uniqueParts.joined(separator: " ")
            }
        }
        return result
    }
}
