import Foundation
import ShinAppleKit

// MARK: - 导入工作流：预览期 AI 注音与译文合入

extension ImportWorkflowService {

    // MARK: - 内置双语/注音直通开关

    /// 切换是否保留源文档自带的 `.imported` 译文（幂等）。
    /// 仅在投影生效文档时生效，不破坏原始 `ingested` 文档，也不清除预览期 AI 新生成的译文/注音。
    /// - Returns: 更新后的预览；会话未打开或尚未 ingest 时返回 `nil`。
    @discardableResult
    public func setIncludeEmbeddedTranslations(_ include: Bool) -> ImportPreview? {
        guard phase != .completed else { return nil }
        includeEmbeddedTranslations = include
        guard phase == .open, let file = ingested else { return nil }
        recomputeWordTimingMerge(for: file, resetCommitModeToDefault: false)
        return makeCurrentPreview(for: file)
    }

    /// 切换是否保留源文档自带的 `.imported()` 注音（幂等）。
    /// 仅在投影生效文档时生效，不破坏原始 `ingested` 文档，也不清除预览期 AI 新生成的译文/注音。
    /// - Returns: 更新后的预览；会话未打开或尚未 ingest 时返回 `nil`。
    @discardableResult
    public func setIncludeEmbeddedPronunciations(_ include: Bool) -> ImportPreview? {
        guard phase != .completed else { return nil }
        includeEmbeddedPronunciations = include
        guard phase == .open, let file = ingested else { return nil }
        recomputeWordTimingMerge(for: file, resetCommitModeToDefault: false)
        return makeCurrentPreview(for: file)
    }

    /// 投影应用了内置译注开关与双语映射的基础文档（不含预览期 AI 注解）。
    /// 不修改 `file.document` 与 `bilingualOutcome`，反复切换开关完全幂等。
    func projectedBaseDocument(for file: IngestedFile) -> LyricDocument {
        let candidate = bilingualOutcome?.document ?? file.document
        guard !includeEmbeddedTranslations || !includeEmbeddedPronunciations else {
            return candidate
        }
        let sourceByID: [UUID: LyricLine]? = bilingualOutcome == nil
            ? nil
            : Dictionary(
                file.document.lines.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        var projected = candidate
        for index in projected.lines.indices {
            let lineID = projected.lines[index].id
            let sourceLine = sourceByID?[lineID]
            if !includeEmbeddedTranslations {
                projected.lines[index].translations = projected.lines[index].translations.filter { key, value in
                    guard value.source == .imported else { return true }
                    if sourceByID != nil {
                        return sourceLine?.translations[key] != value
                    }
                    return false
                }
            }
            if !includeEmbeddedPronunciations,
               projected.lines[index].pronunciation?.source.kind == .imported {
                projected.lines[index].pronunciation = nil
            }
        }
        return projected
    }

    /// 获取导入预览期当前待保存的草稿文档（含内置译注开关、已应用的双语映射与 AI 学习注解）。
    /// 仅在 `.open` 且已成功 `ingest` 时返回文档，其余状态返回 nil。
    public func currentDraftDocumentForStudy() -> LyricDocument? {
        guard phase == .open, let file = ingested else { return nil }
        let baseDocument = effectiveReplaceBaseDocument(for: file).document
        return mergingStudyAnnotations(into: baseDocument)
    }

    /// 在导入预览期合入预览确认后的行级注音与译文（按稳定 `line.id` 匹配）。
    /// - 仅更新当前预览文档中存在的有效行且非空的注解；
    /// - 多次分批合入（如先生成注音再生成译文）互不清除；
    /// - 重新 `ingest` 或切换 `setBilingualMode` 会重置已缓存的 AI 注解。
    @discardableResult
    public func applyStudyAnnotations(
        pronunciations: [UUID: LinePronunciation],
        translations: [UUID: Translation],
        language: String,
        expectedDocument: LyricDocument? = nil
    ) -> ImportPreview? {
        guard !Task.isCancelled, phase == .open, let file = ingested else { return nil }
        let baseDocument = effectiveReplaceBaseDocument(for: file).document
        if let expectedDocument, mergingStudyAnnotations(into: baseDocument) != expectedDocument {
            return nil
        }
        let baseLinesByID = Dictionary(
            baseDocument.lines.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for (lineId, incoming) in pronunciations {
            guard let baseLine = baseLinesByID[lineId] else { continue }
            let cleanText = incoming.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty else { continue }
            var normalized = incoming
            normalized.text = cleanText
            if baseLine.pronunciation == normalized {
                studyPronunciations.removeValue(forKey: lineId)
            } else {
                studyPronunciations[lineId] = normalized
            }
        }

        applyStudyTranslations(translations, language: language, baseLinesByID: baseLinesByID)
        return makeCurrentPreview(for: file)
    }

    private func applyStudyTranslations(
        _ translations: [UUID: Translation], language: String, baseLinesByID: [UUID: LyricLine]
    ) {
        let cleanLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLanguage.isEmpty else { return }
        for (lineId, incoming) in translations {
            guard let baseLine = baseLinesByID[lineId] else { continue }
            let cleanText = incoming.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty else { continue }
            var normalized = incoming
            normalized.text = cleanText
            if baseLine.translations[cleanLanguage] == normalized {
                studyTranslationsByLanguage[cleanLanguage]?.removeValue(forKey: lineId)
            } else {
                studyTranslationsByLanguage[cleanLanguage, default: [:]][lineId] = normalized
            }
        }
    }

    func resetStudyAnnotations() {
        studyPronunciations = [:]
        studyTranslationsByLanguage = [:]
    }

    func mergingStudyAnnotations(into document: LyricDocument) -> LyricDocument {
        guard !studyPronunciations.isEmpty || !studyTranslationsByLanguage.isEmpty else {
            return document
        }
        var merged = document
        for index in merged.lines.indices {
            let lineId = merged.lines[index].id
            if let pronunciation = studyPronunciations[lineId] {
                merged.lines[index].pronunciation = pronunciation
            }
            for (language, map) in studyTranslationsByLanguage {
                if let translation = map[lineId] {
                    merged.lines[index].translations[language] = translation
                }
            }
        }
        return merged
    }
}
