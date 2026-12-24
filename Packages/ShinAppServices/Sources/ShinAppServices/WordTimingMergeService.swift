import Foundation
import ShinAppleKit

// 无损逐字时间轴合并纯函数引擎。
//
// 铁律保证：
// - 原文档的 id、revision、sourceLanguage、sourceFormat、sourceOffsetMs、originalText、
//   originalFilename、metadata、createdAt、updatedAt 原样保留（确认落库时由工作流递增 revision）；
// - 原文档每一行的 id、text、translations、pronunciation、studyNote、agentId、isBackground、
//   parentLineId 100% 原样保留，绝不改写原行正文或稳定 UUID；
// - 仅对通过单调对齐（含锚点间隙 DP、复合拆并、括号投影与局部邻域逆序恢复）、UTF-16 安全投影、
//   时间基线校验与最终 Schema 守门的匹配行写入 startMs、endMs 与 wordSpans；任何风险或歧义均跳过以保护原句。

public enum WordTimingMergeService {

    /// 同音源基线判定阈值（毫秒）；超过时结合文档级中位数或原行起点做相对平移，避免破坏既有时间轴与 userDelayMs。
    static let sameBaselineThresholdMs: Int64 = 2_500

    /// 邻近未匹配行归类为 `.textDiff` 的最低字符重叠率阈值。
    static let textDiffSimilarityThreshold: Double = 0.45

    /// 单对时间戳差惩罚上限（避免极端时间戳在 DP 累加中溢出 Int64）。
    static let maxPairTimePenaltyMs: Int64 = 1_000_000_000

    /// 稀疏 DP 候选对上限；超出时退化为确定性单调贪心，避免极端重复输入耗尽内存。
    static let maxSparsePairCount = 250_000

    struct TimingOffsets {
        let existingOffsetMs: Int64
        let incomingOffsetMs: Int64
    }

    struct MergePassContext {
        let targets: [TargetLineEntry]
        let preparedByTarget: [Int: PreparedMatch]
        let offsets: TimingOffsets
        let globalBaselineShiftMs: Int64?
    }

    /// 纯函数：将 `incomingDocument` 的逐字时间轴无损合并到 `existingDocument`。
    public static func merge(
        existingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        incomingDocument: LyricDocument
    ) -> (mergedDocument: LyricDocument, preview: WordTimingMergePreview) {
        let targets = collectTargets(from: existingDocument, existingUserDelayMs: existingUserDelayMs)
        let sources = collectSources(from: incomingDocument)
        guard !targets.isEmpty, !sources.isEmpty else {
            return makeUnmatchedResult(
                existingDocument: existingDocument,
                incomingDocument: incomingDocument,
                existingUserDelayMs: existingUserDelayMs,
                targets: targets
            )
        }

        let coarseBaselineShiftMs = computeCoarseBaselineShiftMs(targets: targets, sources: sources)
        let ambiguousPositions = findAmbiguousUntimedTargets(targets: targets, sources: sources)
        let primaryMatched = alignMonotonically(
            targets: targets,
            sources: sources,
            ambiguousPositions: ambiguousPositions,
            coarseBaselineShiftMs: coarseBaselineShiftMs
        )
        var statuses = Array(repeating: WordTimingMergeLineStatus.unmatched, count: targets.count)
        let (preparedByTarget, composite) = collectAllPreparedMatches(
            AlignmentInputs(
                targets: targets,
                sources: sources,
                ambiguousPositions: ambiguousPositions,
                primaryMatched: primaryMatched,
                coarseBaselineShiftMs: coarseBaselineShiftMs
            ),
            statuses: &statuses
        )
        for tPos in composite.ambiguousTargets where preparedByTarget[tPos] == nil {
            statuses[tPos] = .ambiguous
        }

        let offsets = TimingOffsets(
            existingOffsetMs: existingDocument.sourceOffsetMs,
            incomingOffsetMs: incomingDocument.sourceOffsetMs
        )
        let context = MergePassContext(
            targets: targets,
            preparedByTarget: preparedByTarget,
            offsets: offsets,
            globalBaselineShiftMs: computeGlobalBaselineShiftMs(
                matches: Array(preparedByTarget.values), targets: targets, offsets: offsets
            )
        )

        var mergedLines = existingDocument.lines
        let modifiedPositions = applyAlignedTimings(context: context, mergedLines: &mergedLines, statuses: &statuses)
        enforceUnmatchedNeighborOrder(
            existingDocument: existingDocument,
            context: context,
            modifiedTargetPositions: modifiedPositions,
            mergedLines: &mergedLines
        )
        for (tPos, sourceText) in findGapTextDiffs(
            input: GapTextDiffInput(
                targets: targets, sources: sources, anchors: composite.anchors,
                consumedSources: composite.consumedSources, statuses: statuses,
                coarseBaselineShiftMs: coarseBaselineShiftMs
            )
        ) {
            statuses[tPos] = .textDiff(sourceLineText: sourceText)
        }

        let mergedDocument = applySchemaGatekeeper(
            existingDocument: existingDocument, mergedLines: &mergedLines,
            targets: targets, modifiedTargetPositions: modifiedPositions, statuses: &statuses
        )
        let hasExtra = hasIncomingExtraAnnotationsOrBackgrounds(
            incomingDocument: incomingDocument, sources: sources, consumedSources: composite.consumedSources
        )
        let preview = buildPreview(
            PreviewBuildInput(
                existingDocument: existingDocument, mergedLines: mergedDocument.lines,
                existingUserDelayMs: existingUserDelayMs, targets: targets,
                statuses: statuses, incomingHasExtraAnnotationsOrBackgrounds: hasExtra
            )
        )
        return (mergedDocument, preview)
    }

    private struct AlignmentInputs {
        let targets: [TargetLineEntry]
        let sources: [SourceLineEntry]
        let ambiguousPositions: Set<Int>
        let primaryMatched: [Int: Int]
        let coarseBaselineShiftMs: Int64?
    }

    private static func collectAllPreparedMatches(
        _ inputs: AlignmentInputs,
        statuses: inout [WordTimingMergeLineStatus]
    ) -> (preparedByTarget: [Int: PreparedMatch], composite: GapCompositeResult) {
        let (primaryPrepared, primaryAnchors) = preparePrimaryMatches(
            targets: inputs.targets,
            sources: inputs.sources,
            ambiguousPositions: inputs.ambiguousPositions,
            matchedSourceByTarget: inputs.primaryMatched,
            statuses: &statuses
        )
        let composite = resolveGapCompositeMatches(
            targets: inputs.targets,
            sources: inputs.sources,
            primaryAnchors: primaryAnchors,
            ambiguousPositions: inputs.ambiguousPositions,
            coarseBaselineShiftMs: inputs.coarseBaselineShiftMs
        )
        var preparedByTarget = primaryPrepared
        for (tPos, match) in composite.matchesByTarget {
            preparedByTarget[tPos] = match
        }
        return (preparedByTarget, composite)
    }

    private static func makeUnmatchedResult(
        existingDocument: LyricDocument,
        incomingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        targets: [TargetLineEntry]
    ) -> (mergedDocument: LyricDocument, preview: WordTimingMergePreview) {
        let statuses = Array(repeating: WordTimingMergeLineStatus.unmatched, count: targets.count)
        let hasExtra = hasIncomingExtraAnnotationsOrBackgrounds(
            incomingDocument: incomingDocument,
            sources: [],
            consumedSources: []
        )
        let preview = buildPreview(
            PreviewBuildInput(
                existingDocument: existingDocument,
                mergedLines: existingDocument.lines,
                existingUserDelayMs: existingUserDelayMs,
                targets: targets,
                statuses: statuses,
                incomingHasExtraAnnotationsOrBackgrounds: hasExtra
            )
        )
        return (existingDocument, preview)
    }

    private static func preparePrimaryMatches(
        targets: [TargetLineEntry],
        sources: [SourceLineEntry],
        ambiguousPositions: Set<Int>,
        matchedSourceByTarget: [Int: Int],
        statuses: inout [WordTimingMergeLineStatus]
    ) -> (prepared: [Int: PreparedMatch], anchors: [AlignmentAnchor]) {
        var prepared: [Int: PreparedMatch] = [:]
        var anchors: [AlignmentAnchor] = []
        anchors.reserveCapacity(matchedSourceByTarget.count)
        for tPos in targets.indices {
            if ambiguousPositions.contains(tPos) {
                statuses[tPos] = .ambiguous
                continue
            }
            guard let sPos = matchedSourceByTarget[tPos] else { continue }
            anchors.append(AlignmentAnchor(targetPos: tPos, minSourcePos: sPos, maxSourcePos: sPos))
            let target = targets[tPos]
            let source = sources[sPos]
            guard let projectedSpans = projectWordSpans(from: source, onto: target) else {
                statuses[tPos] = .textDiff(sourceLineText: source.line.text)
                continue
            }
            prepared[tPos] = PreparedMatch(
                targetPos: tPos,
                sourceStartMs: source.startMs,
                sourceEndMs: source.line.endMs,
                projectedSpans: projectedSpans,
                sourceLineText: source.line.text,
                anchorMinSourcePos: sPos,
                anchorMaxSourcePos: sPos,
                consumedSourcePositions: [sPos]
            )
        }
        return (prepared, anchors)
    }

    private static func applyAlignedTimings(
        context: MergePassContext,
        mergedLines: inout [LyricLine],
        statuses: inout [WordTimingMergeLineStatus]
    ) -> [Int] {
        var modifiedPositions: [Int] = []
        var previousMergedStartMs: Int64?
        for tPos in context.targets.indices {
            guard let match = context.preparedByTarget[tPos] else { continue }
            let target = context.targets[tPos]
            guard let aligned = alignTiming(
                match: match,
                onto: target,
                offsets: context.offsets,
                globalBaselineShiftMs: context.globalBaselineShiftMs,
                previousMergedStartMs: previousMergedStartMs
            ) else {
                statuses[tPos] = .unmatched
                continue
            }
            mergedLines[target.lineIndex].startMs = aligned.startMs
            mergedLines[target.lineIndex].endMs = aligned.endMs
            mergedLines[target.lineIndex].wordSpans = aligned.wordSpans
            previousMergedStartMs = max(previousMergedStartMs ?? aligned.startMs, aligned.startMs)
            modifiedPositions.append(tPos)
            statuses[tPos] = .matched(
                sourceLineText: match.sourceLineText,
                spanCount: aligned.wordSpans.count
            )
        }
        return modifiedPositions
    }

    // MARK: - 第五步：Schema 守门与预览构建

    private static func applySchemaGatekeeper(
        existingDocument: LyricDocument,
        mergedLines: inout [LyricLine],
        targets: [TargetLineEntry],
        modifiedTargetPositions: [Int],
        statuses: inout [WordTimingMergeLineStatus]
    ) -> LyricDocument {
        var merged = existingDocument
        merged.lines = mergedLines
        guard !LyricSchemaValidator.issues(in: merged).isEmpty else {
            return merged
        }
        for tPos in modifiedTargetPositions {
            let lineIndex = targets[tPos].lineIndex
            var probe = existingDocument
            probe.lines = [mergedLines[lineIndex]]
            if !LyricSchemaValidator.issues(in: probe).isEmpty {
                mergedLines[lineIndex] = existingDocument.lines[lineIndex]
                statuses[tPos] = .unmatched
            }
        }
        merged.lines = mergedLines
        return merged
    }

    private static func hasIncomingExtraAnnotationsOrBackgrounds(
        incomingDocument: LyricDocument,
        sources: [SourceLineEntry],
        consumedSources: Set<Int>
    ) -> Bool {
        let hasImportedAnnotations = incomingDocument.lines.contains { line in
            line.translations.values.contains { $0.source == .imported }
                || line.pronunciation?.source.kind == .imported
        }
        if hasImportedAnnotations { return true }

        let consumedLineIndices = Set(consumedSources.map { sources[$0].lineIndex })
        return incomingDocument.lines.enumerated().contains { idx, line in
            line.isBackground == true
                && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !consumedLineIndices.contains(idx)
        }
    }
}

private struct PreviewBuildInput {
    let existingDocument: LyricDocument
    let mergedLines: [LyricLine]
    let existingUserDelayMs: Int64
    let targets: [WordTimingMergeService.TargetLineEntry]
    let statuses: [WordTimingMergeLineStatus]
    let incomingHasExtraAnnotationsOrBackgrounds: Bool
}

private struct ExistingDocumentStats {
    let translationCount: Int
    let pronunciationCount: Int
    let studyNoteCount: Int
    let userTranslationCount: Int
    let userPronunciationCount: Int
    let isManuallyImportedOrEdited: Bool
}

private func summarizeExistingDocument(_ document: LyricDocument) -> ExistingDocumentStats {
    let translationCount = document.lines.filter { !$0.translations.isEmpty }.count
    let pronunciationCount = document.lines.filter { $0.pronunciation != nil }.count
    let studyNoteCount = document.lines.filter { $0.studyNote != nil }.count
    let userTranslationCount = document.lines.filter { line in
        line.translations.values.contains {
            $0.source != .imported && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }.count
    let userPronunciationCount = document.lines.filter { line in
        guard let pron = line.pronunciation else { return false }
        return pron.source.kind != .imported
            && !pron.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }.count
    let isManuallyImportedOrEdited = !document.hasFetchProvenance || !document.isUneditedSinceFetch
    return ExistingDocumentStats(
        translationCount: translationCount,
        pronunciationCount: pronunciationCount,
        studyNoteCount: studyNoteCount,
        userTranslationCount: userTranslationCount,
        userPronunciationCount: userPronunciationCount,
        isManuallyImportedOrEdited: isManuallyImportedOrEdited
    )
}

private func buildPreview(_ input: PreviewBuildInput) -> WordTimingMergePreview {
    let skippedById = LyricMetadataLineClassifier.classifyLines(in: input.existingDocument)
    var matchedCount = 0
    var textDiffCount = 0
    var ambiguousCount = 0
    var unmatchedCount = 0
    var mergedWordTimedCount = 0
    var mergedMissingVocalCount = 0
    var lineResults: [WordTimingMergeLineResult] = []
    lineResults.reserveCapacity(input.targets.count)

    for tPos in input.targets.indices {
        let target = input.targets[tPos]
        let status = input.statuses[tPos]
        switch status {
        case .matched: matchedCount += 1
        case .textDiff: textDiffCount += 1
        case .ambiguous: ambiguousCount += 1
        case .unmatched: unmatchedCount += 1
        }
        let hasWordSpans = input.mergedLines[target.lineIndex].wordSpans?.isEmpty == false
        if hasWordSpans {
            mergedWordTimedCount += 1
        } else {
            let reason = skippedById[target.line.id]
            let isNonVocal = reason == .creditMetadata || reason == .sectionOrNonVocalMarker
            if !isNonVocal {
                mergedMissingVocalCount += 1
            }
        }
        lineResults.append(
            WordTimingMergeLineResult(
                id: target.line.id,
                lineIndex: target.lineIndex,
                existingText: target.line.text,
                existingStartMs: target.line.startMs,
                status: status
            )
        )
    }
    let stats = summarizeExistingDocument(input.existingDocument)
    return WordTimingMergePreview(
        existingDocumentId: input.existingDocument.id,
        existingRevision: input.existingDocument.revision,
        existingUserDelayMs: input.existingUserDelayMs,
        totalTargetLines: lineResults.count,
        matchedExactCount: matchedCount,
        textDiffCount: textDiffCount,
        ambiguousCount: ambiguousCount,
        unmatchedCount: unmatchedCount,
        existingTranslationCount: stats.translationCount,
        existingPronunciationCount: stats.pronunciationCount,
        existingStudyNoteCount: stats.studyNoteCount,
        lineResults: lineResults,
        mergedWordTimedLineCount: mergedWordTimedCount,
        mergedMissingWordTimingLineCount: mergedMissingVocalCount,
        incomingHasExtraAnnotationsOrBackgrounds: input.incomingHasExtraAnnotationsOrBackgrounds,
        existingUserTranslationCount: stats.userTranslationCount,
        existingUserPronunciationCount: stats.userPronunciationCount,
        existingIsManuallyImportedOrEdited: stats.isManuallyImportedOrEdited
    )
}
