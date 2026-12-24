import Foundation
import ShinAppleKit

// `.replaceBinding` 模式下从原绑定文档向新文档安全补齐缺失译文（纯函数、零覆盖、防哼唱与和声污染）。

extension WordTimingMergeService {

    struct CarryOverAnchor {
        let incomingPos: Int
        let existingRange: ClosedRange<Int>
    }

    struct CarryOverCandidate {
        let incomingPos: Int
        let existingRange: ClosedRange<Int>
        let isPrimaryIncoming: Bool
        let priority: Int
        let timePenaltyMs: Int64
    }

    struct CarryOverContext {
        let existing: [TargetLineEntry]
        let incoming: [TargetLineEntry]
        let existingCountsByKey: [String: Int]
        let incomingCountsByKey: [String: Int]
        let ambiguousExisting: Set<Int>
        let ambiguousIncoming: Set<Int>
        let coarseShiftMs: Int64?
    }

    /// 纯函数：将 `existingDocument` 中匹配行的非空、非待复核译文安全补齐到 `incomingDocument` 的缺失译文行。
    public static func carryOverMissingTranslations(
        from existingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        into incomingDocument: LyricDocument
    ) -> (document: LyricDocument, carriedLineCount: Int) {
        let hasUsableExisting = existingDocument.lines.contains { line in
            !normalizeText(line.text).isEmpty && line.translations.values.contains { trans in
                !trans.needsReview && !trans.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        guard hasUsableExisting else { return (incomingDocument, 0) }

        let existingEntries = collectTargets(from: existingDocument, existingUserDelayMs: existingUserDelayMs)
        let incomingEntries = collectTargets(from: incomingDocument, existingUserDelayMs: 0)
        guard !existingEntries.isEmpty, !incomingEntries.isEmpty else { return (incomingDocument, 0) }

        let ctx = buildCarryOverContext(existing: existingEntries, incoming: incomingEntries)
        var anchors = alignCarryOverPrimary(ctx: ctx)
        resolveCarryOverGapOneToOne(ctx: ctx, anchors: &anchors)
        resolveCarryOverGapManyToOne(ctx: ctx, anchors: &anchors)
        return applyCarriedTranslations(anchors: anchors, ctx: ctx, into: incomingDocument)
    }

    private static func buildCarryOverContext(
        existing: [TargetLineEntry], incoming: [TargetLineEntry]
    ) -> CarryOverContext {
        var extCounts: [String: Int] = [:]
        for item in existing { extCounts[item.matchKey, default: 0] += 1 }
        var incPrimaryCounts: [String: Int] = [:]
        var incTotalCounts: [String: Int] = [:]
        for item in incoming {
            incTotalCounts[item.matchKey, default: 0] += 1
            if item.line.isBackground != true { incPrimaryCounts[item.matchKey, default: 0] += 1 }
        }
        var ambExt = Set<Int>()
        for (ePos, item) in existing.enumerated() where item.line.startMs == nil {
            let pCount = incPrimaryCounts[item.matchKey, default: 0]
            let refCount = pCount > 0 ? pCount : incTotalCounts[item.matchKey, default: 0]
            if refCount > 0, extCounts[item.matchKey, default: 0] != refCount { ambExt.insert(ePos) }
        }
        var ambInc = Set<Int>()
        for (iPos, item) in incoming.enumerated() where item.line.startMs == nil {
            let sameCount = item.line.isBackground == true
                ? incTotalCounts[item.matchKey, default: 0]
                : incPrimaryCounts[item.matchKey, default: 0]
            let refCount = extCounts[item.matchKey, default: 0]
            if refCount > 0, sameCount != refCount { ambInc.insert(iPos) }
        }
        return CarryOverContext(
            existing: existing, incoming: incoming,
            existingCountsByKey: extCounts, incomingCountsByKey: incTotalCounts,
            ambiguousExisting: ambExt, ambiguousIncoming: ambInc,
            coarseShiftMs: computeCarryOverCoarseShift(existing: existing, incoming: incoming)
        )
    }

    private static func computeCarryOverCoarseShift(
        existing: [TargetLineEntry], incoming: [TargetLineEntry]
    ) -> Int64? {
        var extUnique: [String: (count: Int, effMs: Int64?)] = [:]
        for item in existing where item.line.isBackground != true {
            extUnique[item.matchKey] = ((extUnique[item.matchKey]?.count ?? 0) + 1, item.effectiveStartMs)
        }
        var incUnique: [String: (count: Int, effMs: Int64?)] = [:]
        for item in incoming where item.line.isBackground != true {
            incUnique[item.matchKey] = ((incUnique[item.matchKey]?.count ?? 0) + 1, item.effectiveStartMs)
        }
        var diffs: [Int64] = []
        for (key, extInfo) in extUnique {
            guard extInfo.count == 1, let extMs = extInfo.effMs,
                  let incInfo = incUnique[key], incInfo.count == 1, let incMs = incInfo.effMs
            else { continue }
            let (diff, overflow) = extMs.subtractingReportingOverflow(incMs)
            if !overflow { diffs.append(diff) }
        }
        guard diffs.count >= 2 else { return nil }
        diffs.sort()
        let mid = diffs.count / 2
        return diffs.count.isMultiple(of: 2) ? overflowSafeMidpoint(diffs[mid - 1], diffs[mid]) : diffs[mid]
    }
}

// MARK: - 主唱单调对齐与间隙恢复（词级规范等价、单侧括号附注与多对一合并）

extension WordTimingMergeService {

    private static func isCarryPairTimeAllowed(ctx: CarryOverContext, ePos: Int, iPos: Int) -> Bool {
        let ext = ctx.existing[ePos]
        let inc = ctx.incoming[iPos]
        guard let extEff = ext.effectiveStartMs, let incEff = inc.effectiveStartMs else { return true }
        if let shift = ctx.coarseShiftMs {
            return adjustedTimeDifference(
                targetEffective: extEff, sourceEffective: incEff, baselineShiftMs: shift
            ) <= maxPrimaryCrossSectionDiffMs
        }
        guard ctx.existing.count >= 3, ctx.incoming.count >= 3 else { return true }
        guard clampedAbsoluteDifference(extEff, incEff) > maxPrimaryCrossSectionDiffMs else { return true }
        let isShort = inc.keyUnits.count <= 8 || ext.keyUnits.count <= 8
        let isRep = ctx.existingCountsByKey[ext.matchKey, default: 0] > 1
            || ctx.incomingCountsByKey[inc.matchKey, default: 0] > 1
        return !(isShort || isRep || abs(ePos - iPos) >= 3)
    }

    private static func carryTimePenalty(ctx: CarryOverContext, ePos: Int, iPos: Int) -> Int64 {
        guard let extEff = ctx.existing[ePos].effectiveStartMs,
              let incEff = ctx.incoming[iPos].effectiveStartMs
        else { return maxPrimaryCrossSectionDiffMs + 1 }
        return min(
            adjustedTimeDifference(
                targetEffective: extEff, sourceEffective: incEff, baselineShiftMs: ctx.coarseShiftMs ?? 0
            ),
            maxPairTimePenaltyMs
        )
    }

    private static func alignCarryOverPrimary(ctx: CarryOverContext) -> [CarryOverAnchor] {
        var extIndicesByKey: [String: [Int]] = [:]
        for (ePos, item) in ctx.existing.enumerated() where !ctx.ambiguousExisting.contains(ePos) {
            extIndicesByKey[item.matchKey, default: []].append(ePos)
        }
        var candidates: [CarryOverCandidate] = []
        for (iPos, inc) in ctx.incoming.enumerated() where !ctx.ambiguousIncoming.contains(iPos) {
            guard let extList = extIndicesByKey[inc.matchKey] else { continue }
            for ePos in extList where isCarryPairTimeAllowed(ctx: ctx, ePos: ePos, iPos: iPos) {
                let sameLayer = (inc.line.isBackground == true) == (ctx.existing[ePos].line.isBackground == true)
                candidates.append(CarryOverCandidate(
                    incomingPos: iPos, existingRange: ePos...ePos,
                    isPrimaryIncoming: inc.line.isBackground != true,
                    priority: sameLayer ? 4 : 3,
                    timePenaltyMs: carryTimePenalty(ctx: ctx, ePos: ePos, iPos: iPos)
                ))
                if candidates.count > maxSparsePairCount {
                    return selectCarryCandidatesGreedily(candidates, existingOffset: 0)
                }
            }
        }
        return selectCarryCandidatesMonotonically(
            candidates: candidates, incomingRange: 0..<ctx.incoming.count, existingRange: 0..<ctx.existing.count
        )
    }

    private static func resolveCarryOverGapOneToOne(ctx: CarryOverContext, anchors: inout [CarryOverAnchor]) {
        let gaps = computeCarryGaps(anchors: anchors, incomingCount: ctx.incoming.count, existingCount: ctx.existing.count)
        var added: [CarryOverAnchor] = []
        for gap in gaps {
            let extTokens = Dictionary(uniqueKeysWithValues: gap.existingRange.map { ePos in
                (ePos, tokenizeCanonical(text: ctx.existing[ePos].line.text, keyUnits: ctx.existing[ePos].keyUnits))
            })
            let incTokens = Dictionary(uniqueKeysWithValues: gap.incomingRange.map { iPos in
                (iPos, tokenizeCanonical(text: ctx.incoming[iPos].line.text, keyUnits: ctx.incoming[iPos].keyUnits))
            })
            var raw: [CarryOverCandidate] = []
            for iPos in gap.incomingRange where !ctx.ambiguousIncoming.contains(iPos) {
                for ePos in gap.existingRange where !ctx.ambiguousExisting.contains(ePos) {
                    guard isCarryPairTimeAllowed(ctx: ctx, ePos: ePos, iPos: iPos),
                          let priority = matchGapOneToOnePriority(
                              ext: ctx.existing[ePos], inc: ctx.incoming[iPos],
                              extTok: extTokens[ePos] ?? [], incTok: incTokens[iPos] ?? []
                          )
                    else { continue }
                    raw.append(CarryOverCandidate(
                        incomingPos: iPos, existingRange: ePos...ePos,
                        isPrimaryIncoming: ctx.incoming[iPos].line.isBackground != true,
                        priority: priority, timePenaltyMs: carryTimePenalty(ctx: ctx, ePos: ePos, iPos: iPos)
                    ))
                }
            }
            let filtered = filterAmbiguousUntimedCarryCandidates(raw, ctx: ctx)
            added.append(contentsOf: selectCarryCandidatesMonotonically(
                candidates: filtered, incomingRange: gap.incomingRange, existingRange: gap.existingRange
            ))
        }
        if !added.isEmpty {
            anchors.append(contentsOf: added)
            anchors.sort { $0.incomingPos < $1.incomingPos }
        }
    }

    private static func matchGapOneToOnePriority(
        ext: TargetLineEntry, inc: TargetLineEntry, extTok: [CanonicalToken], incTok: [CanonicalToken]
    ) -> Int? {
        if alignCanonicalTokens(
            targetTokens: incTok, sourceTokens: extTok, targetKeyUnits: inc.keyUnits, sourceKeyUnits: ext.keyUnits
        ) != nil {
            return 2
        }
        guard inc.line.isBackground != true else { return nil }
        if let extLayout = splitParenthesizedSegments(
            text: ext.line.text, keyUnits: ext.keyUnits, graphemes: ext.graphemes
        ), extLayout.outsideUnits.count >= 2 {
            if unitsEqual(extLayout.outsideUnits, inc.keyUnits) { return 1 }
            let extOutTokens = tokenizeOutsideSegments(
                text: ext.line.text, keyUnits: ext.keyUnits, outsideSegments: extLayout.outsideSegments
            )
            if alignCanonicalTokens(
                targetTokens: incTok, sourceTokens: extOutTokens,
                targetKeyUnits: inc.keyUnits, sourceKeyUnits: ext.keyUnits
            ) != nil {
                return 1
            }
        }
        if ext.line.isBackground != true,
           let incLayout = splitParenthesizedSegments(
               text: inc.line.text, keyUnits: inc.keyUnits, graphemes: inc.graphemes
           ),
           incLayout.outsideUnits.count >= 2, unitsEqual(incLayout.outsideUnits, ext.keyUnits) {
            return 1
        }
        return nil
    }

    private static func resolveCarryOverGapManyToOne(ctx: CarryOverContext, anchors: inout [CarryOverAnchor]) {
        let gaps = computeCarryGaps(anchors: anchors, incomingCount: ctx.incoming.count, existingCount: ctx.existing.count)
        var added: [CarryOverAnchor] = []
        for gap in gaps where gap.existingRange.count >= 2 {
            var raw: [CarryOverCandidate] = []
            for iPos in gap.incomingRange where !ctx.ambiguousIncoming.contains(iPos) {
                let inc = ctx.incoming[iPos]
                guard inc.line.isBackground != true, !inc.keyUnits.isEmpty else { continue }
                appendManyToOneCandidates(
                    iPos: iPos, inc: inc, existingGap: gap.existingRange, ctx: ctx, into: &raw
                )
            }
            let filtered = filterAmbiguousUntimedCarryCandidates(raw, ctx: ctx)
            added.append(contentsOf: selectCarryCandidatesMonotonically(
                candidates: filtered, incomingRange: gap.incomingRange, existingRange: gap.existingRange
            ))
        }
        if !added.isEmpty {
            anchors.append(contentsOf: added)
            anchors.sort { $0.incomingPos < $1.incomingPos }
        }
    }

    private static func appendManyToOneCandidates(
        iPos: Int, inc: TargetLineEntry, existingGap: Range<Int>,
        ctx: CarryOverContext, into candidates: inout [CarryOverCandidate]
    ) {
        let targetUnitCount = inc.keyUnits.count
        for eStart in existingGap where !ctx.ambiguousExisting.contains(eStart) {
            var unitCount = 0
            for length in 1...maxCompositeGroupSize {
                let eEnd = eStart + length - 1
                guard eEnd < existingGap.upperBound,
                      !ctx.ambiguousExisting.contains(eEnd),
                      !ctx.existing[eEnd].keyUnits.isEmpty
                else { break }
                unitCount += ctx.existing[eEnd].keyUnits.count
                if unitCount > targetUnitCount { break }
                guard length >= 2, unitCount == targetUnitCount,
                      isCarryPairTimeAllowed(ctx: ctx, ePos: eStart, iPos: iPos),
                      concatenatedUnitsEqual(existing: ctx.existing, range: eStart...eEnd, targetUnits: inc.keyUnits)
                else { continue }
                candidates.append(CarryOverCandidate(
                    incomingPos: iPos, existingRange: eStart...eEnd, isPrimaryIncoming: true,
                    priority: 2, timePenaltyMs: carryTimePenalty(ctx: ctx, ePos: eStart, iPos: iPos)
                ))
            }
        }
    }

    private static func concatenatedUnitsEqual(
        existing: [TargetLineEntry], range: ClosedRange<Int>, targetUnits: [MatchKeyUnit]
    ) -> Bool {
        var cursor = 0
        for ePos in range {
            let slice = existing[ePos].keyUnits
            let next = cursor + slice.count
            guard next <= targetUnits.count, unitsEqual(slice[...], targetUnits[cursor..<next]) else { return false }
            cursor = next
        }
        return cursor == targetUnits.count
    }
}
