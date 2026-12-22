import Foundation
import ShinAppleKit
import ShinAppServices
import ShinLyricsProvider

// 在线获取统一交付载荷的分发扩展：
// - `.lrc` 走原有双语合成器（BilingualLRCSynthesizer）链路；
// - `.ttml` 与 `.yrc` 绕过 LRC 双语合成器，直通 ImportWorkflowService.ingest；
// - `.yrc` 意外解析不可导入或报错且具备 `fallbackLRC` 时自动平滑回退原 LRC 合成链路。

@MainActor
extension ImportFlowModel {

    /// 以在线获取的统一载荷打开导入预览会话。
    func openSession(
        target newTarget: ImportSessionTarget,
        delivery: FetchedLyricsDelivery
    ) async {
        if delivery.format == .lrc {
            let merged = BilingualLRCSynthesizer.synthesizeWithStatus(
                originalLRC: delivery.originalLRC,
                translatedLRC: delivery.translatedLRC
            )
            await openSession(
                target: newTarget,
                provenance: delivery.provenance,
                fetchedLyrics: merged,
                preferredBilingualMode: delivery.preferredBilingualMode,
                warnings: delivery.warnings
            )
            return
        }

        let currentGeneration = beginSessionReset(
            target: newTarget,
            loadingPreview: true,
            warnings: delivery.warnings
        )
        do {
            try await service.openImportSession(target: newTarget, provenance: delivery.provenance)
            guard currentGeneration == operationGeneration else { return }
            try await ingestRichFetchedDelivery(delivery, generation: currentGeneration)
        } catch {
            failSessionOpen(error, generation: currentGeneration)
        }
    }

    private func ingestRichFetchedDelivery(
        _ delivery: FetchedLyricsDelivery,
        generation currentGeneration: Int
    ) async throws {
        let fallbackLRC = delivery.fallbackLRC?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? delivery.fallbackLRC : nil

        let preview: ImportPreview
        do {
            let candidate = try await service.ingest(
                fileData: Data(delivery.originalLRC.utf8),
                filename: nil,
                alignedTranslatedLRC: delivery.translatedLRC,
                alignedRomanizedLRC: delivery.romanizedLRC
            )
            guard currentGeneration == operationGeneration else { return }
            let needsYRCFallback = delivery.format == .yrc
                && (!candidate.isImportable || candidate.sourceFormat != .yrc || candidate.timedLineCount == 0)
            if needsYRCFallback, let fallbackLRC {
                let fallbackMerged = BilingualLRCSynthesizer.synthesizeWithStatus(
                    originalLRC: fallbackLRC,
                    translatedLRC: delivery.fallbackTranslatedLRC
                )
                try await ingestFetchedLyrics(
                    fallbackMerged,
                    preferredBilingualMode: delivery.preferredBilingualMode,
                    generation: currentGeneration
                )
                return
            }
            preview = candidate
        } catch is CancellationError {
            return
        } catch {
            if delivery.format == .yrc, let fallbackLRC, Self.isRecoverableRichParseError(error) {
                let fallbackMerged = BilingualLRCSynthesizer.synthesizeWithStatus(
                    originalLRC: fallbackLRC,
                    translatedLRC: delivery.fallbackTranslatedLRC
                )
                try await ingestFetchedLyrics(
                    fallbackMerged,
                    preferredBilingualMode: delivery.preferredBilingualMode,
                    generation: currentGeneration
                )
                return
            }
            throw error
        }

        let existing = try? await service.existingBindingInfo()
        guard currentGeneration == operationGeneration else { return }
        let translationStatus = Self.richTranslationStatus(for: preview, delivery: delivery)
        completeFetchedPreview(preview, existing: existing, translationStatus: translationStatus)
    }

    private static func richTranslationStatus(
        for preview: ImportPreview,
        delivery: FetchedLyricsDelivery
    ) -> BilingualLRCTranslationStatus {
        if preview.embeddedTranslationLineCount > 0 {
            return .matched(lineCount: preview.embeddedTranslationLineCount)
        }
        if delivery.translatedLRC?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return .unmatched
        }
        return .unavailable
    }

    private static func isRecoverableRichParseError(_ error: any Error) -> Bool {
        if error is LyricParseError { return true }
        if let importError = error as? ImportWorkflowError {
            switch importError {
            case .parseFailure, .schemaRejected, .previewHasErrors:
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - 预览期 AI 学习增强

    func currentDraftDocumentForStudy() async -> LyricDocument? {
        await service.currentDraftDocumentForStudy()
    }

    func applyAIStudyPreview(
        items: [AIStudyPreviewLine],
        task: AIStudyBatchTaskKind,
        modelName: String?,
        expectedDocument: LyricDocument,
        expectedGeneration: Int
    ) async throws {
        guard expectedGeneration == operationGeneration, case .ready = phase else {
            throw AIStudyWorkflowError.cancelled
        }

        var pronunciations: [UUID: LinePronunciation] = [:]
        var translations: [UUID: Translation] = [:]
        var language = LyricsSyncConstants.translationLanguage
        switch task {
        case .pronunciation(let style):
            pronunciations = AIStudyWorkflowService.mergedPronunciations(
                in: expectedDocument, items: items, style: style, modelName: modelName
            )
        case .translation(let targetLanguage):
            language = targetLanguage
            translations = AIStudyWorkflowService.mergedTranslations(
                in: expectedDocument, items: items, language: targetLanguage
            )
        }

        guard !Task.isCancelled, let updatedPreview = await service.applyStudyAnnotations(
            pronunciations: pronunciations,
            translations: translations,
            language: language,
            expectedDocument: expectedDocument
        ) else {
            throw AIStudyWorkflowError.editingError(.storeRejection("导入草稿已改变，请重新打开 AI 预览。"))
        }
        guard expectedGeneration == operationGeneration, case let .ready(_, existing) = phase else {
            throw AIStudyWorkflowError.cancelled
        }
        applyReadyPreview(updatedPreview, existing: existing)
    }
}
