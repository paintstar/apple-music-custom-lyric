import Foundation
import ShinAppleKit

// 无损逐字时间轴合并纯函数引擎。
//
// 铁律保证：
// - 原文档的 id、revision、sourceLanguage、sourceFormat、sourceOffsetMs、originalText、
//   originalFilename、metadata、createdAt、updatedAt 原样保留（确认落库时由工作流递增 revision）；
// - 原文档每一行的 id、text、translations、pronunciation、studyNote、agentId、isBackground、
//   parentLineId 100% 原样保留，绝不改写原行正文或稳定 UUID；
// - 仅对通过单调对齐、UTF-16 安全投影、时间基线校验与最终 Schema 守门的匹配行写入
//   startMs、endMs 与 wordSpans；任何风险或歧义均跳过以保护原句。

public enum WordTimingMergeService {

    /// 同音源基线判定阈值（毫秒）；超过时按原行起点做相对平移，避免破坏既有时间轴与 userDelayMs。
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
        let sources: [SourceLineEntry]
        let ambiguousPositions: Set<Int>
        let matchedSourceByTarget: [Int: Int]
        let offsets: TimingOffsets
    }

    /// 纯函数：将 `incomingDocument` 的逐字时间轴无损合并到 `existingDocument`。
    public static func merge(
        existingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        incomingDocument: LyricDocument
    ) -> (mergedDocument: LyricDocument, preview: WordTimingMergePreview) {
        let targets = collectTargets(
            from: existingDocument,
            existingUserDelayMs: existingUserDelayMs
        )
        let sources = collectSources(from: incomingDocument)
        guard !targets.isEmpty, !sources.isEmpty else {
            return makeUnmatchedResult(
                existingDocument: existingDocument,
                existingUserDelayMs: existingUserDelayMs,
                targets: targets
            )
        }

        let ambiguousPositions = findAmbiguousUntimedTargets(targets: targets, sources: sources)
        let matchedSourceByTarget = alignMonotonically(
            targets: targets,
            sources: sources,
            ambiguousPositions: ambiguousPositions
        )
        let context = MergePassContext(
            targets: targets,
            sources: sources,
            ambiguousPositions: ambiguousPositions,
            matchedSourceByTarget: matchedSourceByTarget,
            offsets: TimingOffsets(
                existingOffsetMs: existingDocument.sourceOffsetMs,
                incomingOffsetMs: incomingDocument.sourceOffsetMs
            )
        )

        var mergedLines = existingDocument.lines
        var statuses = Array(repeating: WordTimingMergeLineStatus.unmatched, count: targets.count)
        let modifiedPositions = applyAlignedTimings(
            context: context,
            mergedLines: &mergedLines,
            statuses: &statuses
        )
        let gapDiffs = findGapTextDiffs(
            targets: targets,
            sources: sources,
            matchedSourceByTarget: matchedSourceByTarget,
            statuses: statuses
        )
        for (tPos, sourceText) in gapDiffs {
            statuses[tPos] = .textDiff(sourceLineText: sourceText)
        }

        let mergedDocument = applySchemaGatekeeper(
            existingDocument: existingDocument,
            mergedLines: &mergedLines,
            targets: targets,
            modifiedTargetPositions: modifiedPositions,
            statuses: &statuses
        )
        let preview = buildPreview(
            existingDocument: existingDocument,
            existingUserDelayMs: existingUserDelayMs,
            targets: targets,
            statuses: statuses
        )
        return (mergedDocument, preview)
    }

    private static func makeUnmatchedResult(
        existingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        targets: [TargetLineEntry]
    ) -> (mergedDocument: LyricDocument, preview: WordTimingMergePreview) {
        let statuses = Array(repeating: WordTimingMergeLineStatus.unmatched, count: targets.count)
        let preview = buildPreview(
            existingDocument: existingDocument,
            existingUserDelayMs: existingUserDelayMs,
            targets: targets,
            statuses: statuses
        )
        return (existingDocument, preview)
    }

    private static func applyAlignedTimings(
        context: MergePassContext,
        mergedLines: inout [LyricLine],
        statuses: inout [WordTimingMergeLineStatus]
    ) -> [Int] {
        var modifiedPositions: [Int] = []
        var previousMergedStartMs: Int64?
        for tPos in context.targets.indices {
            if context.ambiguousPositions.contains(tPos) {
                statuses[tPos] = .ambiguous
                continue
            }
            guard let sPos = context.matchedSourceByTarget[tPos] else {
                continue
            }
            let target = context.targets[tPos]
            let source = context.sources[sPos]
            guard let projectedSpans = projectWordSpans(from: source, onto: target) else {
                statuses[tPos] = .textDiff(sourceLineText: source.line.text)
                continue
            }
            guard let aligned = alignTiming(
                from: source,
                projectedSpans: projectedSpans,
                onto: target,
                offsets: context.offsets,
                previousMergedStartMs: previousMergedStartMs
            ) else {
                statuses[tPos] = .unmatched
                continue
            }
            mergedLines[target.lineIndex].startMs = aligned.startMs
            mergedLines[target.lineIndex].endMs = aligned.endMs
            mergedLines[target.lineIndex].wordSpans = aligned.wordSpans
            previousMergedStartMs = aligned.startMs
            modifiedPositions.append(tPos)
            statuses[tPos] = .matched(
                sourceLineText: source.line.text,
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

    private static func buildPreview(
        existingDocument: LyricDocument,
        existingUserDelayMs: Int64,
        targets: [TargetLineEntry],
        statuses: [WordTimingMergeLineStatus]
    ) -> WordTimingMergePreview {
        var matchedCount = 0
        var textDiffCount = 0
        var ambiguousCount = 0
        var unmatchedCount = 0
        var lineResults: [WordTimingMergeLineResult] = []
        lineResults.reserveCapacity(targets.count)
        for tPos in targets.indices {
            let target = targets[tPos]
            let status = statuses[tPos]
            switch status {
            case .matched: matchedCount += 1
            case .textDiff: textDiffCount += 1
            case .ambiguous: ambiguousCount += 1
            case .unmatched: unmatchedCount += 1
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
        return WordTimingMergePreview(
            existingDocumentId: existingDocument.id,
            existingRevision: existingDocument.revision,
            existingUserDelayMs: existingUserDelayMs,
            totalTargetLines: lineResults.count,
            matchedExactCount: matchedCount,
            textDiffCount: textDiffCount,
            ambiguousCount: ambiguousCount,
            unmatchedCount: unmatchedCount,
            existingTranslationCount: existingDocument.lines.filter { !$0.translations.isEmpty }.count,
            existingPronunciationCount: existingDocument.lines.filter { $0.pronunciation != nil }.count,
            existingStudyNoteCount: existingDocument.lines.filter { $0.studyNote != nil }.count,
            lineResults: lineResults
        )
    }
}
