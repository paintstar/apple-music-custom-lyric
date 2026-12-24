import Foundation
import ShinAppleKit

// MARK: - 导入工作流：预览构建与来源注记

extension ImportWorkflowService {

    private struct PreviewAnnotationSummary {
        let totalLineCount: Int
        let timedLineCount: Int
        let untimedLineCount: Int
        let metadata: [String: [String]]
        let sourceOffsetMs: Int64
        let pronunciationLineCount: Int
        let aiTranslationLineCount: Int
        let embeddedTranslationLineCount: Int
        let embeddedPronunciationLineCount: Int
        let nonBlankLineCount: Int
        let wordTimedLineCount: Int
        let expectsWordTimings: Bool
        let previewLines: [ImportPreviewLine]
        let includeEmbeddedTranslations: Bool
        let includeEmbeddedPronunciations: Bool
        let wordTimingMerge: WordTimingMergePreview?
        let commitMode: ImportCommitMode
        let inheritExistingTranslationsOnReplace: Bool
        let inheritedTranslationLineCount: Int
    }

    /// 把来源注记写入待保存文档（在线获取路径）；手动导入原样返回。
    /// revisionAtFetch 记录注记时刻的文档 revision，是「落位后是否经人工编辑」
    /// 的判定基准（自动删除管线对照用）。
    static func annotatedDocument(
        provenance: FetchProvenance?,
        for document: LyricDocument
    ) -> LyricDocument {
        guard let provenance else { return document }
        var annotated = document
        let fields = provenance.metadataFields(
            fetchedAt: LyricTimestamp.now(),
            revisionAtFetch: document.revision
        )
        for (key, values) in fields {
            annotated.metadata[key] = values
        }
        return annotated
    }

    /// 构造非合并路径落库的最终文档：先记录原始获取基线 `revisionAtFetch`，
    /// 若在线获取预览期合入了有效 AI 学习译注则递增 `revision` 以纳入人工/AI 成果保护。
    func buildEffectiveCommitDocument(for file: IngestedFile, onlyIfUnbound: Bool) -> LyricDocument {
        let baseDocument = onlyIfUnbound
            ? projectedBaseDocument(for: file)
            : effectiveReplaceBaseDocument(for: file).document
        let currentProvenance = sessionProvenance()
        let annotatedBase = Self.annotatedDocument(provenance: currentProvenance, for: baseDocument)
        var effectiveDocument = mergingStudyAnnotations(into: annotatedBase)
        if !onlyIfUnbound, currentProvenance != nil, effectiveDocument.lines != annotatedBase.lines {
            effectiveDocument.revision = annotatedBase.revision + 1
        }
        return effectiveDocument
    }

    func makeCurrentPreview(for file: IngestedFile) -> ImportPreview {
        let projectedBase = projectedBaseDocument(for: file)
        let aiTranslatedLineIDs = Set(studyTranslationsByLanguage.values.flatMap(\.keys))
        let aiTranslationCount = projectedBase.lines.filter { aiTranslatedLineIDs.contains($0.id) }.count
        let embeddedTranslationCount = file.document.lines.filter { line in
            line.translations.values.contains { $0.source == .imported }
        }.count
        let embeddedPronunciationCount = file.document.lines.filter { line in
            line.pronunciation?.source.kind == .imported
        }.count

        let displayDocument: LyricDocument
        let lineCountSource: LyricDocument
        let expectsWordTimings: Bool
        let activeInheritedCount: Int
        if commitMode == .mergeWordTimings, let outcome = wordTimingMergeOutcome {
            displayDocument = outcome.mergedDocument
            lineCountSource = outcome.mergedDocument
            expectsWordTimings = true
            activeInheritedCount = 0
        } else {
            let replaceBase = effectiveReplaceBaseDocument(for: file)
            let studiedDocument = mergingStudyAnnotations(into: replaceBase.document)
            displayDocument = studiedDocument
            lineCountSource = studiedDocument
            expectsWordTimings = Self.expectsWordTimings(
                sourceFormat: studiedDocument.sourceFormat,
                provenance: sessionProvenance()
            )
            activeInheritedCount = replaceBase.inheritedLineCount
        }

        let totalLineCount = lineCountSource.lines.count
        let timedLineCount = lineCountSource.lines.filter { $0.startMs != nil }.count
        let pronunciationCount = displayDocument.lines.filter { $0.pronunciation != nil }.count
        let previewLines = Self.buildPreviewLines(from: displayDocument)
        let nonBlankLineCount = previewLines.count
        let wordTimedCount = previewLines.filter(\.hasWordSpans).count
        return Self.makePreview(
            for: file,
            bilingualOutcome: bilingualOutcome,
            summary: PreviewAnnotationSummary(
                totalLineCount: totalLineCount,
                timedLineCount: timedLineCount,
                untimedLineCount: totalLineCount - timedLineCount,
                metadata: lineCountSource.metadata,
                sourceOffsetMs: lineCountSource.sourceOffsetMs,
                pronunciationLineCount: pronunciationCount,
                aiTranslationLineCount: aiTranslationCount,
                embeddedTranslationLineCount: embeddedTranslationCount,
                embeddedPronunciationLineCount: embeddedPronunciationCount,
                nonBlankLineCount: nonBlankLineCount,
                wordTimedLineCount: wordTimedCount,
                expectsWordTimings: expectsWordTimings,
                previewLines: previewLines,
                includeEmbeddedTranslations: includeEmbeddedTranslations,
                includeEmbeddedPronunciations: includeEmbeddedPronunciations,
                wordTimingMerge: wordTimingMergePreview,
                commitMode: commitMode,
                inheritExistingTranslationsOnReplace: inheritExistingTranslationsOnReplace,
                inheritedTranslationLineCount: activeInheritedCount
            )
        )
    }

    func makeStandalonePreview(for file: IngestedFile) -> ImportPreview {
        let embeddedTranslationCount = file.document.lines.filter { line in
            line.translations.values.contains { $0.source == .imported }
        }.count
        let embeddedPronunciationCount = file.document.lines.filter { line in
            line.pronunciation?.source.kind == .imported
        }.count
        let totalLineCount = file.document.lines.count
        let timedLineCount = file.document.lines.filter { $0.startMs != nil }.count
        let previewLines = Self.buildPreviewLines(from: file.document)
        let nonBlankLineCount = previewLines.count
        let wordTimedCount = previewLines.filter(\.hasWordSpans).count
        let expectsWordTimings = Self.expectsWordTimings(
            sourceFormat: file.document.sourceFormat,
            provenance: nil
        )
        return Self.makePreview(
            for: file,
            bilingualOutcome: nil,
            summary: PreviewAnnotationSummary(
                totalLineCount: totalLineCount,
                timedLineCount: timedLineCount,
                untimedLineCount: totalLineCount - timedLineCount,
                metadata: file.document.metadata,
                sourceOffsetMs: file.document.sourceOffsetMs,
                pronunciationLineCount: embeddedPronunciationCount,
                aiTranslationLineCount: 0,
                embeddedTranslationLineCount: embeddedTranslationCount,
                embeddedPronunciationLineCount: embeddedPronunciationCount,
                nonBlankLineCount: nonBlankLineCount,
                wordTimedLineCount: wordTimedCount,
                expectsWordTimings: expectsWordTimings,
                previewLines: previewLines,
                includeEmbeddedTranslations: true,
                includeEmbeddedPronunciations: true,
                wordTimingMerge: nil,
                commitMode: .replaceBinding,
                inheritExistingTranslationsOnReplace: true,
                inheritedTranslationLineCount: 0
            )
        )
    }

    /// 由 ingest 结果构建预览模型（统计、元信息、offset、诊断直传；
    /// 双语映射结果存在时附双语统计与对照区数据）。
    private static func makePreview(
        for file: IngestedFile,
        bilingualOutcome: BilingualMappingOutcome?,
        summary: PreviewAnnotationSummary
    ) -> ImportPreview {
        let document = file.document
        let bilingual = bilingualOutcome.map { outcome in
            BilingualPreviewInfo(
                mode: outcome.mode,
                originalLineCount: outcome.originalLineCount,
                translatedLineCount: outcome.translatedLineCount,
                warnings: outcome.warnings,
                pairRows: outcome.pairRows
            )
        }
        return ImportPreview(
            documentId: document.id,
            filename: document.originalFilename,
            sourceFormat: document.sourceFormat,
            diagnostics: file.diagnostics,
            totalLineCount: summary.totalLineCount,
            timedLineCount: summary.timedLineCount,
            untimedLineCount: summary.untimedLineCount,
            metadata: summary.metadata,
            sourceOffsetMs: summary.sourceOffsetMs,
            pairedTimestampsAvailable: BilingualImportMapper.hasPairableGroups(document),
            bilingual: bilingual,
            pronunciationLineCount: summary.pronunciationLineCount,
            aiTranslationLineCount: summary.aiTranslationLineCount,
            embeddedTranslationLineCount: summary.embeddedTranslationLineCount,
            embeddedPronunciationLineCount: summary.embeddedPronunciationLineCount,
            wordTimedLineCount: summary.wordTimedLineCount,
            includeEmbeddedTranslations: summary.includeEmbeddedTranslations,
            includeEmbeddedPronunciations: summary.includeEmbeddedPronunciations,
            wordTimingMerge: summary.wordTimingMerge,
            commitMode: summary.commitMode,
            nonBlankLineCount: summary.nonBlankLineCount,
            expectsWordTimings: summary.expectsWordTimings,
            previewLines: summary.previewLines,
            inheritExistingTranslationsOnReplace: summary.inheritExistingTranslationsOnReplace,
            inheritedTranslationLineCount: summary.inheritedTranslationLineCount
        )
    }

    private static func buildPreviewLines(from document: LyricDocument) -> [ImportPreviewLine] {
        let skippedById = LyricMetadataLineClassifier.classifyLines(in: document)
        return document.lines.compactMap { line in
            guard let cleanText = nonEmptyTrimmed(line.text) else { return nil }
            let reason = skippedById[line.id]
            let isMetadataOrMarker = reason == .creditMetadata || reason == .sectionOrNonVocalMarker
            return ImportPreviewLine(
                id: line.id,
                startMs: line.startMs,
                text: cleanText,
                translationText: preferredTranslationText(in: line),
                pronunciationText: nonEmptyTrimmed(line.pronunciation?.text),
                hasWordSpans: line.wordSpans?.isEmpty == false,
                isBackground: line.isBackground == true,
                isMetadataOrMarker: isMetadataOrMarker
            )
        }
    }

    private static func expectsWordTimings(
        sourceFormat: LyricSourceFormat,
        provenance: FetchProvenance?
    ) -> Bool {
        if provenance?.provider == FetchProvenance.amllTtmlDbProvider {
            return true
        }
        switch sourceFormat {
        case .ttml, .yrc, .qrc, .krc:
            return true
        case .lrc, .text, .nativeJSON:
            return false
        }
    }

    private static func preferredTranslationText(in line: LyricLine) -> String? {
        if let preferred = nonEmptyTrimmed(line.translations[BilingualImportMapper.translationLanguageKey]?.text) {
            return preferred
        }
        for key in line.translations.keys.sorted() {
            if let fallback = nonEmptyTrimmed(line.translations[key]?.text) {
                return fallback
            }
        }
        return nil
    }

    private static func nonEmptyTrimmed(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
