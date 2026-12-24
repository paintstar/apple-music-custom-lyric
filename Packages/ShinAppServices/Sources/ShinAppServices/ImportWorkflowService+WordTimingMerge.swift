import Foundation
import ShinAppleKit
import ShinAppleData

// MARK: - 导入工作流：无损补充逐字时间轴集成

struct WordTimingMergeBaseline: Sendable {
    let binding: SongBinding
    let document: LyricDocument
    let existingVocabularyCount: Int
}

extension ImportWorkflowService {

    /// 切换导入确认时的写入模式（无损补充逐字时间轴 / 替换为新文档）。
    /// - 当无有效可合并预览（`wordTimingMerge?.canApply != true`）时，请求 `.mergeWordTimings`
    ///   不会切入无效状态，保持 `.replaceBinding` 并返回最新预览。
    /// - 会话未打开或尚未 ingest 时返回 `nil`。
    @discardableResult
    public func setCommitMode(_ mode: ImportCommitMode) -> ImportPreview? {
        guard phase == .open, let file = ingested else { return nil }
        switch mode {
        case .replaceBinding:
            commitMode = .replaceBinding
        case .mergeWordTimings:
            guard wordTimingMergePreview?.canApply == true else {
                commitMode = .replaceBinding
                return makeCurrentPreview(for: file)
            }
            commitMode = .mergeWordTimings
        }
        return makeCurrentPreview(for: file)
    }

    /// 切换 `.replaceBinding` 模式下是否从原绑定文档自动继承匹配行的缺失译文（幂等）。
    /// - Returns: 更新后的预览；会话未打开或尚未 ingest 时返回 `nil`。
    @discardableResult
    public func setInheritExistingTranslationsOnReplace(_ inherit: Bool) -> ImportPreview? {
        guard phase != .completed else { return nil }
        inheritExistingTranslationsOnReplace = inherit
        guard phase == .open, let file = ingested else { return nil }
        return makeCurrentPreview(for: file)
    }

    func resetWordTimingMergeState() {
        commitMode = .replaceBinding
        inheritExistingTranslationsOnReplace = true
        wordTimingMergeBaseline = nil
        wordTimingMergeOutcome = nil
    }

    /// `.replaceBinding` 草稿与提交的统一基础文档（在 `projectedBaseDocument` 之上按开关合入原绑定文档匹配译文）。
    func effectiveReplaceBaseDocument(
        for file: IngestedFile
    ) -> (document: LyricDocument, inheritedLineCount: Int) {
        let base = projectedBaseDocument(for: file)
        guard inheritExistingTranslationsOnReplace,
              let baseline = wordTimingMergeBaseline,
              wordTimingMergeOutcome != nil
        else {
            return (base, 0)
        }
        let carried = WordTimingMergeService.carryOverMissingTranslations(
            from: baseline.document,
            existingUserDelayMs: baseline.binding.userDelayMs,
            into: base
        )
        return (carried.document, carried.carriedLineCount)
    }

    /// 当新导入文档含逐字时间轴且目标曲目已有绑定文档时，读取基线并自动计算无损合并预览。
    func refreshWordTimingMergeBaseline(
        for file: IngestedFile,
        target: ImportSessionTarget,
        generation: Int
    ) async {
        guard let binding = try? await store.binding(forTrackKey: target.trackKey),
              let existingDocument = try? await store.document(id: binding.lyricDocumentId)
        else {
            return
        }
        let vocabularyCount = (try? await store.vocabularyOccurrences(forDocumentId: existingDocument.id).count) ?? 0
        guard generation == ingestGeneration, phase == .open else {
            return
        }
        wordTimingMergeBaseline = WordTimingMergeBaseline(
            binding: binding,
            document: existingDocument,
            existingVocabularyCount: vocabularyCount
        )
        recomputeWordTimingMerge(for: file, resetCommitModeToDefault: true)
    }

    /// 按当前有效文档重算无损合并预览（支持 `setBilingualMode` 及内置译注开关切换场景）。
    func recomputeWordTimingMerge(
        for file: IngestedFile,
        resetCommitModeToDefault: Bool
    ) {
        guard let baseline = wordTimingMergeBaseline else {
            wordTimingMergeOutcome = nil
            commitMode = .replaceBinding
            return
        }
        let incoming = projectedBaseDocument(for: file)
        guard incoming.lines.contains(where: { $0.wordSpans?.isEmpty == false }) else {
            wordTimingMergeOutcome = nil
            commitMode = .replaceBinding
            return
        }
        let rawOutcome = WordTimingMergeService.merge(
            existingDocument: baseline.document,
            existingUserDelayMs: baseline.binding.userDelayMs,
            incomingDocument: incoming
        )
        let carryOutcome = WordTimingMergeService.carryOverMissingTranslations(
            from: baseline.document,
            existingUserDelayMs: baseline.binding.userDelayMs,
            into: incoming
        )
        let enrichedPreview = rawOutcome.preview.withWorkflowEnrichment(
            existingVocabularyCount: baseline.existingVocabularyCount,
            replaceableInheritedTranslationCount: carryOutcome.carriedLineCount
        )
        wordTimingMergeOutcome = (mergedDocument: rawOutcome.mergedDocument, preview: enrichedPreview)
        if resetCommitModeToDefault {
            commitMode = enrichedPreview.recommendedCommitMode
        } else if !enrichedPreview.canApply {
            commitMode = .replaceBinding
        }
    }

    /// 以「无损补充逐字时间轴」模式原子更新既有文档：
    /// - 保持原文档 id、行 UUID、正文、译注、笔记、元信息与原 SongBinding（含 userDelayMs）；
    /// - 提交 `revision = baseline.document.revision + 1` 至 `store.updateDocument`，
    ///   由存储层事务原子校验 `expectedRevision == storedRevision`，并发编辑必抛 `revisionConflict`。
    func commitWordTimingMerge(
        for file: IngestedFile,
        fixedTarget: ImportSessionTarget,
        isValid: @escaping @Sendable () -> Bool
    ) async throws -> ImportConfirmation {
        guard let baseline = wordTimingMergeBaseline else {
            throw ImportWorkflowError.storeRejection("当前歌曲尚无已绑定的本地歌词文档，无法执行无损合并。")
        }
        let incoming = projectedBaseDocument(for: file)
        let mergeOutcome = WordTimingMergeService.merge(
            existingDocument: baseline.document,
            existingUserDelayMs: baseline.binding.userDelayMs,
            incomingDocument: incoming
        )
        guard mergeOutcome.preview.canApply else {
            throw ImportWorkflowError.storeRejection("未匹配到可补充逐字时间轴的歌词行，无法执行无损合并。")
        }
        var mergedDocument = mergeOutcome.mergedDocument
        mergedDocument.revision = baseline.document.revision + 1
        mergedDocument.updatedAt = LyricTimestamp.now()

        do {
            guard isValid() else { throw CancellationError() }
            guard let liveBinding = try await store.binding(forTrackKey: fixedTarget.trackKey),
                  liveBinding.lyricDocumentId == baseline.document.id
            else {
                throw ImportWorkflowError.storeRejection(
                    "目标歌曲的歌词关联已变化，未能合并逐字时间轴，请重新打开导入预览。"
                )
            }
            guard isValid() else { throw CancellationError() }
            try await store.updateDocument(mergedDocument)
            phase = .completed
            return ImportConfirmation(
                document: mergedDocument,
                binding: liveBinding,
                replacedBinding: nil,
                documentsLosingLastBinding: [],
                didMergeWordTimings: true
            )
        } catch {
            if error is CancellationError { throw error }
            throw ImportWorkflowError.mapStoreError(error)
        }
    }
}
