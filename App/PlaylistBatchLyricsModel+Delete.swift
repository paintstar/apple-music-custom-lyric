import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices

// 主页列表批量删除关联歌词扩展：扫描预览、范围筛选、宿主互斥锁协同、
// 暂停后台自动获取、版本乐观校验删除与共享文档保护。

@MainActor
extension PlaylistBatchLyricsModel {
    private struct DeleteExecutionCounts {
        var unlinkedCount = 0
        var deletedDocIds: Set<UUID> = []
        var touchedDocIds: Set<UUID> = []
        var alreadyUnboundCount = 0
        var skippedChangedCount = 0
        var failedCount = 0

        var keptSharedDocumentCount: Int {
            touchedDocIds.subtracting(deletedDocIds).count
        }
    }

    @discardableResult
    func prepareBatchDelete(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) -> Task<BatchDeletePreview?, Never>? {
        guard !isInvalidated, !isSuspended, !isBusy, canDeleteAssociations?() ?? true else { return nil }
        let uniqueTracks = Self.deduplicatedTracks(tracks)
        guard !uniqueTracks.isEmpty else {
            banner = BatchBanner(tone: .info, text: "「\(listTitle)」中暂无可操作的歌曲。")
            return nil
        }

        prepareDeleteGeneration += 1
        let generation = prepareDeleteGeneration
        prepareDeleteTask?.cancel()
        clearAllConfirmationStates()
        banner = nil
        phase = .preparingDelete

        let task = Task<BatchDeletePreview?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                if self.prepareDeleteGeneration == generation {
                    self.prepareDeleteTask = nil
                    if case .preparingDelete = self.phase { self.phase = .idle }
                }
            }
            return await self.scanDeletePreview(
                uniqueTracks: uniqueTracks, listTitle: listTitle,
                isPartialList: isPartialList, generation: generation
            )
        }
        prepareDeleteTask = task
        return task
    }

    /// 异步计算删除预览，供测试与调用方直接等待结果。
    func computeDeletePreview(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) async -> BatchDeletePreview? {
        guard let task = prepareBatchDelete(
            tracks: tracks, listTitle: listTitle, isPartialList: isPartialList
        ) else { return nil }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelDeleteConfirmation(_ expected: BatchDeletePreview? = nil) {
        if let expected,
           deleteConfirmation?.id != expected.id,
           pendingDeleteConfirmation?.id != expected.id {
            return
        }
        prepareDeleteGeneration += 1
        prepareDeleteTask?.cancel()
        prepareDeleteTask = nil
        confirmationDismissTask?.cancel()
        confirmationDismissTask = nil
        deleteConfirmation = nil
        pendingDeleteConfirmation = nil
        if case .preparingDelete = phase { phase = .idle }
    }

    @discardableResult
    func confirmBatchDelete(
        _ confirmed: BatchDeletePreview? = nil,
        scope: BatchDeleteScope
    ) -> Task<Void, Never>? {
        guard !isInvalidated, !isSuspended, !isBusy,
              let preview = confirmed ?? pendingDeleteConfirmation ?? deleteConfirmation,
              pendingDeleteConfirmation?.id == preview.id,
              canDeleteAssociations?() ?? true else { return nil }
        let targets = preview.targets(for: scope)
        clearAllConfirmationStates()
        guard !targets.isEmpty else { return nil }
        guard beginDeletionLock?() ?? true else {
            banner = BatchBanner(tone: .warning, text: "已有其他歌词删除操作正在进行，请稍候再试。")
            return nil
        }

        banner = nil
        let run = PlaylistBatchRun()
        activeRun = run
        phase = .deleting(BatchDeleteProgress(
            listTitle: preview.listTitle, completed: 0,
            total: targets.count, currentTrackTitle: targets.first?.title ?? ""
        ))

        let task = Task { [weak self] in
            guard let self else { return }
            await withTaskCancellationHandler {
                await self.performBatchDelete(preview: preview, targets: targets, scope: scope, run: run)
            } onCancel: { run.invalidate() }
        }
        activeTask = task
        return task
    }

    /// 异步执行批量删除并等待完成，供测试直接校验收尾状态。
    func runBatchDelete(
        _ confirmed: BatchDeletePreview? = nil,
        scope: BatchDeleteScope
    ) async {
        guard let task = confirmBatchDelete(confirmed, scope: scope) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func scanDeletePreview(
        uniqueTracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool,
        generation: Int
    ) async -> BatchDeletePreview? {
        do {
            let allBindings = try await store.allBindings()
            guard isPreviewScanActive(generation) else { return nil }
            let index = Self.indexBindings(allBindings)
            let boundPairs: [(track: MusicLibraryTrack, binding: SongBinding)] = uniqueTracks.compactMap { track in
                index.byTrackKey[track.trackRef].map { (track, $0) }
            }
            guard !boundPairs.isEmpty else {
                banner = BatchBanner(tone: .info, text: "「\(listTitle)」中暂无已关联的本地歌词。")
                return nil
            }
            guard let targets = try await resolveDeleteTargets(boundPairs: boundPairs, generation: generation) else {
                return nil
            }
            guard !targets.isEmpty else {
                banner = BatchBanner(tone: .info, text: "「\(listTitle)」中暂无已关联的本地歌词。")
                return nil
            }
            let preview = Self.buildDeletePreview(
                targets: targets, listTitle: listTitle, isPartialList: isPartialList,
                referencesByDoc: index.trackKeysByDocId
            )
            clearAllConfirmationStates()
            deleteConfirmation = preview
            pendingDeleteConfirmation = preview
            return preview
        } catch {
            guard !isInvalidated, prepareDeleteGeneration == generation, !(error is CancellationError) else {
                return nil
            }
            banner = BatchBanner(tone: .error, text: "读取列表歌词关联失败：\(ErrorText.describe(error))")
            return nil
        }
    }

    private static func indexBindings(
        _ bindings: [SongBinding]
    ) -> (byTrackKey: [String: SongBinding], trackKeysByDocId: [UUID: Set<String>]) {
        var byTrackKey: [String: SongBinding] = [:]
        var trackKeysByDocId: [UUID: Set<String>] = [:]
        for binding in bindings {
            byTrackKey[binding.trackKey] = binding
            trackKeysByDocId[binding.lyricDocumentId, default: []].insert(binding.trackKey)
        }
        return (byTrackKey, trackKeysByDocId)
    }

    private func resolveDeleteTargets(
        boundPairs: [(track: MusicLibraryTrack, binding: SongBinding)],
        generation: Int
    ) async throws -> [BatchDeleteTarget]? {
        var docsById: [UUID: LyricDocument] = [:]
        for docId in Set(boundPairs.map(\.binding.lyricDocumentId)) {
            guard isPreviewScanActive(generation) else { return nil }
            if let document = try await store.document(id: docId) { docsById[docId] = document }
        }
        guard isPreviewScanActive(generation) else { return nil }
        return boundPairs.compactMap { pair in
            guard let doc = docsById[pair.binding.lyricDocumentId] else { return nil }
            let untouchedAuto = doc.isAutoFetched && doc.isUneditedSinceFetch && !doc.hasManualTranslation
            return BatchDeleteTarget(
                trackKey: pair.track.trackRef, title: pair.track.title,
                documentId: doc.id, revision: doc.revision, isUntouchedAuto: untouchedAuto
            )
        }
    }

    private func isPreviewScanActive(_ generation: Int) -> Bool {
        !isInvalidated && !isSuspended && prepareDeleteGeneration == generation && !Task.isCancelled
    }

    private static func buildDeletePreview(
        targets: [BatchDeleteTarget],
        listTitle: String,
        isPartialList: Bool,
        referencesByDoc: [UUID: Set<String>]
    ) -> BatchDeletePreview {
        let autoTargets = targets.filter(\.isUntouchedAuto)
        let allCounts = countDocumentImpact(for: targets, referencesByDoc: referencesByDoc)
        let autoCounts = countDocumentImpact(for: autoTargets, referencesByDoc: referencesByDoc)
        return BatchDeletePreview(
            listTitle: listTitle, isPartialList: isPartialList, targets: targets,
            totalBoundCount: targets.count, autoCount: autoTargets.count,
            manualCount: targets.count - autoTargets.count,
            allDeleteDocumentCount: allCounts.deleted, allSharedDocumentCount: allCounts.shared,
            autoOnlyDeleteDocumentCount: autoCounts.deleted, autoOnlySharedDocumentCount: autoCounts.shared
        )
    }

    private static func countDocumentImpact(
        for selectedTargets: [BatchDeleteTarget],
        referencesByDoc: [UUID: Set<String>]
    ) -> (deleted: Int, shared: Int) {
        let selectedKeys = Set(selectedTargets.map(\.trackKey))
        var deleted = 0
        var shared = 0
        for docId in Set(selectedTargets.map(\.documentId)) {
            let refs = referencesByDoc[docId] ?? []
            if refs.isSubset(of: selectedKeys) { deleted += 1 } else { shared += 1 }
        }
        return (deleted, shared)
    }

    private func performBatchDelete(
        preview: BatchDeletePreview,
        targets: [BatchDeleteTarget],
        scope: BatchDeleteScope,
        run: PlaylistBatchRun
    ) async {
        var resumeAutoFetch: (() -> Void)?
        defer {
            resumeAutoFetch?()
            activeRun = nil
            activeTask = nil
            phase = .idle
            endDeletionLock?()
        }

        do {
            resumeAutoFetch = try await onWillDeleteAssociations?(Set(targets.map(\.trackKey)))
        } catch {
            if !isInvalidated && !(error is CancellationError) {
                banner = BatchBanner(
                    tone: .error,
                    text: "无法安全暂停后台自动获取，未删除歌词：\(ErrorText.describe(error))"
                )
            }
            return
        }
        guard run.isValid, !Task.isCancelled, !isInvalidated else { return }

        let service = LyricsAssociationService(store: store)
        var counts = DeleteExecutionCounts()
        var cancelled = false
        for (index, target) in targets.enumerated() {
            guard run.isValid, !Task.isCancelled else { cancelled = true; break }
            phase = .deleting(BatchDeleteProgress(
                listTitle: preview.listTitle, completed: index,
                total: targets.count, currentTrackTitle: target.title
            ))
            await deleteSingleTarget(target, using: service, counts: &counts, cancelled: &cancelled)
            if cancelled { break }
        }

        if counts.unlinkedCount > 0 { onLibraryChanged?() }
        guard !isInvalidated else { return }
        banner = Self.makeDeleteSummaryBanner(
            preview: preview, scope: scope, counts: counts,
            cancelled: cancelled || !run.isValid || Task.isCancelled
        )
    }

    private func deleteSingleTarget(
        _ target: BatchDeleteTarget,
        using service: LyricsAssociationService,
        counts: inout DeleteExecutionCounts,
        cancelled: inout Bool
    ) async {
        do {
            guard try await store.binding(forTrackKey: target.trackKey) != nil else {
                counts.alreadyUnboundCount += 1
                return
            }
            let deletedDoc = try await service.deleteAssociation(
                forTrackKey: target.trackKey,
                expectedDocumentId: target.documentId,
                expectedRevision: target.revision
            )
            counts.unlinkedCount += 1
            counts.touchedDocIds.insert(target.documentId)
            if deletedDoc { counts.deletedDocIds.insert(target.documentId) }
        } catch is CancellationError {
            cancelled = true
        } catch let error as ShinAppleDataError {
            switch error {
            case .revisionConflict, .invalidBinding, .documentNotFound:
                counts.skippedChangedCount += 1
            default:
                counts.failedCount += 1
            }
        } catch {
            counts.failedCount += 1
        }
    }

    private static func makeDeleteSummaryBanner(
        preview: BatchDeletePreview,
        scope: BatchDeleteScope,
        counts: DeleteExecutionCounts,
        cancelled: Bool
    ) -> BatchBanner {
        let scopePrefix = scope == .autoOnly ? "自动获取歌词" : "列表关联歌词"
        var parts = [
            cancelled
                ? "已取消删除「\(preview.listTitle)」的\(scopePrefix)"
                : "已完成「\(preview.listTitle)」\(scopePrefix)清理"
        ]
        if counts.unlinkedCount > 0 { parts.append("解除 \(counts.unlinkedCount) 首关联") }
        if !counts.deletedDocIds.isEmpty { parts.append("删除 \(counts.deletedDocIds.count) 份独占歌词") }
        if counts.keptSharedDocumentCount > 0 {
            parts.append("保留 \(counts.keptSharedDocumentCount) 份与其他歌曲共享的歌词")
        }
        if counts.skippedChangedCount > 0 { parts.append("跳过 \(counts.skippedChangedCount) 首期间发生修改的歌曲") }
        if counts.alreadyUnboundCount > 0 { parts.append("\(counts.alreadyUnboundCount) 首已无关联") }
        if counts.failedCount > 0 { parts.append("\(counts.failedCount) 首删除失败") }
        let tone: BatchBannerTone = cancelled ? .info
            : (counts.failedCount > 0 && counts.unlinkedCount == 0 ? .error
                : (counts.failedCount > 0 || counts.skippedChangedCount > 0 ? .warning
                    : (counts.unlinkedCount > 0 ? .success : .info)))
        return BatchBanner(tone: tone, text: parts.joined(separator: "，") + "。")
    }
}
