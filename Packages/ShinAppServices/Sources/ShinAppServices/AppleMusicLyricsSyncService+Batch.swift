import Foundation
import ShinAppleData
import ShinAppleKit

// MARK: - Apple Music 自定义歌词全库批量同步

extension AppleMusicLyricsSyncService {
    private struct BatchTrackTarget: Sendable {
        let binding: SongBinding
        let persistentID: String
    }

    private struct BatchDocumentPlan: Sendable {
        let summary: DocumentSummary
        let targets: [BatchTrackTarget]
    }

    private struct BatchRunContext {
        let totalTracks: Int
        let format: AppleMusicLyricsFormat
        let overwriteExisting: Bool
        let translationLanguage: String
        let onProgress: (@Sendable (AppleMusicBatchSyncProgress) async -> Void)?
    }

    private struct BatchRunState {
        var items: [AppleMusicTrackSyncItemResult]
        var completedTracks = 0
        var skippedEmptyDocumentCount = 0

        init(capacity: Int) {
            items = []
            items.reserveCapacity(capacity)
        }
    }

    /// 扫描全库含有效本机 persistent ID 绑定的文档，逐篇格式化并串行写入「音乐」App。
    public func syncAllEligibleDocuments(
        format: AppleMusicLyricsFormat,
        overwriteExisting: Bool,
        translationLanguage: String = AppleMusicLyricsFormatter.defaultTranslationLanguage,
        onProgress: (@Sendable (AppleMusicBatchSyncProgress) async -> Void)? = nil
    ) async -> AppleMusicBatchSyncReport {
        if Task.isCancelled {
            return AppleMusicBatchSyncReport(format: format, items: [], cancelled: true)
        }

        let plans: [BatchDocumentPlan]
        let totalTracks: Int
        do {
            (plans, totalTracks) = try await buildBatchPlans()
        } catch {
            if error is CancellationError || Task.isCancelled {
                return AppleMusicBatchSyncReport(format: format, items: [], cancelled: true)
            }
            return AppleMusicBatchSyncReport(
                format: format,
                items: [],
                cancelled: false,
                failureReason: AppleMusicLyricsSyncMapper.describeError(error)
            )
        }

        if Task.isCancelled {
            return AppleMusicBatchSyncReport(format: format, items: [], cancelled: true)
        }
        guard totalTracks > 0 else {
            await onProgress?(AppleMusicBatchSyncProgress(
                completedTracks: 0,
                totalTracks: 0,
                currentTrackTitle: nil
            ))
            return AppleMusicBatchSyncReport(format: format, items: [], cancelled: false)
        }

        let context = BatchRunContext(
            totalTracks: totalTracks,
            format: format,
            overwriteExisting: overwriteExisting,
            translationLanguage: translationLanguage,
            onProgress: onProgress
        )
        return await runBatchPlans(plans, context: context)
    }

    private func buildBatchPlans() async throws -> ([BatchDocumentPlan], Int) {
        let summaries = try await store.allDocumentSummaries()
        if Task.isCancelled { throw CancellationError() }
        let bindings = try await store.allBindings()
        if Task.isCancelled { throw CancellationError() }

        var bindingsByDocument: [UUID: [SongBinding]] = [:]
        for binding in bindings {
            bindingsByDocument[binding.lyricDocumentId, default: []].append(binding)
        }

        var plans: [BatchDocumentPlan] = []
        var seenPersistentIDs: Set<String> = []
        var totalTracks = 0

        for summary in summaries {
            if Task.isCancelled { throw CancellationError() }
            guard summary.lineCount > 0,
                  let docBindings = bindingsByDocument[summary.id],
                  !docBindings.isEmpty else {
                continue
            }
            var targets: [BatchTrackTarget] = []
            for binding in docBindings {
                guard let persistentID = SongBinding.parsePersistentID(from: binding.trackKey) else {
                    continue
                }
                guard seenPersistentIDs.insert(persistentID.uppercased()).inserted else {
                    continue
                }
                targets.append(BatchTrackTarget(binding: binding, persistentID: persistentID))
            }
            if !targets.isEmpty {
                plans.append(BatchDocumentPlan(summary: summary, targets: targets))
                totalTracks += targets.count
            }
        }
        return (plans, totalTracks)
    }

    private func runBatchPlans(
        _ plans: [BatchDocumentPlan],
        context: BatchRunContext
    ) async -> AppleMusicBatchSyncReport {
        var state = BatchRunState(capacity: context.totalTracks)

        for plan in plans {
            let cancelled = await processBatchPlan(plan, context: context, state: &state)
            if cancelled {
                return AppleMusicBatchSyncReport(
                    format: context.format,
                    items: state.items,
                    cancelled: true,
                    skippedEmptyDocumentCount: state.skippedEmptyDocumentCount
                )
            }
        }

        if Task.isCancelled {
            return AppleMusicBatchSyncReport(
                format: context.format,
                items: state.items,
                cancelled: true,
                skippedEmptyDocumentCount: state.skippedEmptyDocumentCount
            )
        }
        await context.onProgress?(AppleMusicBatchSyncProgress(
            completedTracks: state.completedTracks,
            totalTracks: context.totalTracks,
            currentTrackTitle: nil
        ))
        return AppleMusicBatchSyncReport(
            format: context.format,
            items: state.items,
            cancelled: false,
            skippedEmptyDocumentCount: state.skippedEmptyDocumentCount
        )
    }

    private func processBatchPlan(
        _ plan: BatchDocumentPlan,
        context: BatchRunContext,
        state: inout BatchRunState
    ) async -> Bool {
        if Task.isCancelled { return true }

        let document: LyricDocument?
        do {
            document = try await store.document(id: plan.summary.id)
        } catch {
            if error is CancellationError || Task.isCancelled { return true }
            appendDocumentLoadFailures(
                for: plan.targets,
                message: AppleMusicLyricsSyncMapper.describeError(error),
                state: &state
            )
            return await notifyIntermediateProgressIfNeeded(context: context, completedTracks: state.completedTracks)
        }

        guard let document else {
            state.completedTracks += plan.targets.count
            state.skippedEmptyDocumentCount += plan.targets.count
            return await notifyIntermediateProgressIfNeeded(context: context, completedTracks: state.completedTracks)
        }
        let formatted = AppleMusicLyricsFormatter.format(
            document: document,
            format: context.format,
            translationLanguage: context.translationLanguage
        )
        guard !formatted.text.isEmpty else {
            state.completedTracks += plan.targets.count
            state.skippedEmptyDocumentCount += plan.targets.count
            return await notifyIntermediateProgressIfNeeded(context: context, completedTracks: state.completedTracks)
        }

        return await writeBatchTargets(
            plan,
            formattedText: formatted.text,
            context: context,
            state: &state
        )
    }

    private func notifyIntermediateProgressIfNeeded(
        context: BatchRunContext,
        completedTracks: Int
    ) async -> Bool {
        guard completedTracks < context.totalTracks else {
            return Task.isCancelled
        }
        await context.onProgress?(AppleMusicBatchSyncProgress(
            completedTracks: completedTracks,
            totalTracks: context.totalTracks,
            currentTrackTitle: nil
        ))
        return Task.isCancelled
    }

    private func appendDocumentLoadFailures(
        for targets: [BatchTrackTarget],
        message: String,
        state: inout BatchRunState
    ) {
        for target in targets {
            state.items.append(AppleMusicTrackSyncItemResult(
                trackKey: target.binding.trackKey,
                persistentID: target.persistentID,
                titleHint: target.binding.titleHint,
                artistHint: target.binding.artistHint,
                outcome: .failed(message: message)
            ))
            state.completedTracks += 1
        }
    }

    private func writeBatchTargets(
        _ plan: BatchDocumentPlan,
        formattedText: String,
        context: BatchRunContext,
        state: inout BatchRunState
    ) async -> Bool {
        for target in plan.targets {
            if Task.isCancelled { return true }
            let currentTitle = target.binding.titleHint
                ?? plan.summary.titleHint
                ?? plan.summary.originalFilename
            await context.onProgress?(AppleMusicBatchSyncProgress(
                completedTracks: state.completedTracks,
                totalTracks: context.totalTracks,
                currentTrackTitle: currentTitle
            ))
            if Task.isCancelled { return true }

            switch await writeSingleTrack(
                binding: target.binding,
                persistentID: target.persistentID,
                lyricsText: formattedText,
                overwriteExisting: context.overwriteExisting
            ) {
            case .cancelled:
                return true
            case .completed(let item):
                state.items.append(item)
                state.completedTracks += 1
            }
        }
        return false
    }
}
