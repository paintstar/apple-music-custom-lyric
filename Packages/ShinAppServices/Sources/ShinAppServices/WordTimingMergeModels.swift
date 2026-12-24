import Foundation

// 无损逐字时间轴合并的数据模型：供导入预览、提交模式切换与差异展示共用。
// 所有行标识均以原文档稳定 `line.id` 锚定，绝不依赖可变数组下标。

/// 导入确认时的写入模式。
public enum ImportCommitMode: String, Equatable, Sendable {
    /// 仅补充逐字时间轴到当前歌曲已绑定的本地文档（保留原文、UUID、译注、笔记、生词与偏移）。
    case mergeWordTimings
    /// 导入为新歌词文档并替换当前曲目关联（原有行为）。
    case replaceBinding
}

/// 单行逐字时间轴无损合并的匹配状态。
public enum WordTimingMergeLineStatus: Equatable, Sendable {
    /// 原文精确或无歧义归一匹配，已生成合法 UTF-16 wordSpans（附 sourceLineText / spanCount）。
    case matched(sourceLineText: String, spanCount: Int)
    /// 顺序/位置相邻但存在文本差异或无法安全重投影 UTF-16 偏移，已跳过保护原句。
    case textDiff(sourceLineText: String)
    /// 重复句或无时间参考存在歧义，已跳过保护原句。
    case ambiguous
    /// 在新导入逐字歌词中无对应行，已跳过保留原句。
    case unmatched
}

/// 原文档单行在无损合并预览中的结果投影。
public struct WordTimingMergeLineResult: Identifiable, Equatable, Sendable {
    /// 原文档稳定 `line.id`。
    public let id: UUID
    /// 原文档行序号（0-based）。
    public let lineIndex: Int
    public let existingText: String
    public let existingStartMs: Int64?
    public let status: WordTimingMergeLineStatus

    public init(
        id: UUID,
        lineIndex: Int,
        existingText: String,
        existingStartMs: Int64?,
        status: WordTimingMergeLineStatus
    ) {
        self.id = id
        self.lineIndex = lineIndex
        self.existingText = existingText
        self.existingStartMs = existingStartMs
        self.status = status
    }
}

/// 为当前歌曲已有文档无损补充逐字时间轴的预览摘要。
public struct WordTimingMergePreview: Equatable, Sendable {
    public let existingDocumentId: UUID
    public let existingRevision: Int
    public let existingUserDelayMs: Int64
    /// 原文档非空行数。
    public let totalTargetLines: Int
    public let matchedExactCount: Int
    public let textDiffCount: Int
    public let ambiguousCount: Int
    public let unmatchedCount: Int
    public let existingTranslationCount: Int
    public let existingPronunciationCount: Int
    public let existingStudyNoteCount: Int
    /// 合并后文档非空行中含非空 `wordSpans` 的总行数（含原本已有逐字的行）。
    public let mergedWordTimedLineCount: Int
    /// 合并后文档非空行中仍缺少逐字时间轴的行数（`max(0, totalTargetLines - mergedWordTimedLineCount)`）。
    public let mergedMissingWordTimingLineCount: Int
    /// 原文档当前已关联的生词本出处数（纯函数默认 0，工作流刷新基线时填充）。
    public let existingVocabularyCount: Int
    /// 待导入源文档是否包含未并入原文档的内置译文、内置注音或未消费的背景和声行。
    public let incomingHasExtraAnnotationsOrBackgrounds: Bool
    /// 原文档中含有非 `.imported`（即 `.manual` 人工录入/编辑）非空译文的行数；
    /// 预览期或入库后生成的 AI 译文均递增 `revision` 并由 `existingIsManuallyImportedOrEdited` 捕获保护。
    public let existingUserTranslationCount: Int
    /// 原文档中含有非 `.imported`（即 `source.kind != .imported`）非空注音的行数。
    public let existingUserPronunciationCount: Int
    /// 原文档是否为手动导入（无在线获取注记）或在线获取后经过编辑（`revision != revisionAtFetch`）。
    public let existingIsManuallyImportedOrEdited: Bool
    /// 在 `.replaceBinding` 模式下可从原文档安全补齐到新文档缺失译文行的行数。
    public let replaceableInheritedTranslationCount: Int
    public let lineResults: [WordTimingMergeLineResult]

    public var canApply: Bool { matchedExactCount > 0 }

    /// 原文档是否存在真正属于用户或 AI 生成的学习数据或同步延迟（不含在线源原样附带的 `.imported` 译注）。
    public var existingHasUserStudyData: Bool {
        existingUserTranslationCount > 0
            || existingUserPronunciationCount > 0
            || existingStudyNoteCount > 0
            || existingVocabularyCount > 0
            || existingUserDelayMs != 0
    }

    /// 动态推荐的确认提交模式：
    /// 原文档含个人学习成果或系手动导入/获取后编辑过时推荐 `.mergeWordTimings`；
    /// 原文档仅为未经编辑的在线获取歌词且无个人学习成果（或不可应用合并）时推荐 `.replaceBinding`。
    public var recommendedCommitMode: ImportCommitMode {
        guard canApply else { return .replaceBinding }
        if existingHasUserStudyData || existingIsManuallyImportedOrEdited {
            return .mergeWordTimings
        }
        return .replaceBinding
    }

    public init(
        existingDocumentId: UUID,
        existingRevision: Int,
        existingUserDelayMs: Int64,
        totalTargetLines: Int,
        matchedExactCount: Int,
        textDiffCount: Int,
        ambiguousCount: Int,
        unmatchedCount: Int,
        existingTranslationCount: Int,
        existingPronunciationCount: Int,
        existingStudyNoteCount: Int,
        lineResults: [WordTimingMergeLineResult],
        mergedWordTimedLineCount: Int? = nil,
        mergedMissingWordTimingLineCount: Int? = nil,
        existingVocabularyCount: Int = 0,
        incomingHasExtraAnnotationsOrBackgrounds: Bool = false,
        existingUserTranslationCount: Int = 0,
        existingUserPronunciationCount: Int = 0,
        existingIsManuallyImportedOrEdited: Bool = false,
        replaceableInheritedTranslationCount: Int = 0
    ) {
        self.existingDocumentId = existingDocumentId
        self.existingRevision = existingRevision
        self.existingUserDelayMs = existingUserDelayMs
        self.totalTargetLines = totalTargetLines
        self.matchedExactCount = matchedExactCount
        self.textDiffCount = textDiffCount
        self.ambiguousCount = ambiguousCount
        self.unmatchedCount = unmatchedCount
        self.existingTranslationCount = existingTranslationCount
        self.existingPronunciationCount = existingPronunciationCount
        self.existingStudyNoteCount = existingStudyNoteCount
        let resolvedWordTimed = mergedWordTimedLineCount ?? matchedExactCount
        self.mergedWordTimedLineCount = resolvedWordTimed
        self.mergedMissingWordTimingLineCount = mergedMissingWordTimingLineCount
            ?? max(0, totalTargetLines - resolvedWordTimed)
        self.existingVocabularyCount = existingVocabularyCount
        self.incomingHasExtraAnnotationsOrBackgrounds = incomingHasExtraAnnotationsOrBackgrounds
        self.existingUserTranslationCount = existingUserTranslationCount
        self.existingUserPronunciationCount = existingUserPronunciationCount
        self.existingIsManuallyImportedOrEdited = existingIsManuallyImportedOrEdited
        self.replaceableInheritedTranslationCount = replaceableInheritedTranslationCount
        self.lineResults = lineResults
    }

    func withExistingVocabularyCount(_ count: Int) -> WordTimingMergePreview {
        withWorkflowEnrichment(
            existingVocabularyCount: count,
            replaceableInheritedTranslationCount: replaceableInheritedTranslationCount
        )
    }

    func withWorkflowEnrichment(
        existingVocabularyCount: Int,
        replaceableInheritedTranslationCount: Int
    ) -> WordTimingMergePreview {
        WordTimingMergePreview(
            existingDocumentId: existingDocumentId,
            existingRevision: existingRevision,
            existingUserDelayMs: existingUserDelayMs,
            totalTargetLines: totalTargetLines,
            matchedExactCount: matchedExactCount,
            textDiffCount: textDiffCount,
            ambiguousCount: ambiguousCount,
            unmatchedCount: unmatchedCount,
            existingTranslationCount: existingTranslationCount,
            existingPronunciationCount: existingPronunciationCount,
            existingStudyNoteCount: existingStudyNoteCount,
            lineResults: lineResults,
            mergedWordTimedLineCount: mergedWordTimedLineCount,
            mergedMissingWordTimingLineCount: mergedMissingWordTimingLineCount,
            existingVocabularyCount: existingVocabularyCount,
            incomingHasExtraAnnotationsOrBackgrounds: incomingHasExtraAnnotationsOrBackgrounds,
            existingUserTranslationCount: existingUserTranslationCount,
            existingUserPronunciationCount: existingUserPronunciationCount,
            existingIsManuallyImportedOrEdited: existingIsManuallyImportedOrEdited,
            replaceableInheritedTranslationCount: replaceableInheritedTranslationCount
        )
    }
}
