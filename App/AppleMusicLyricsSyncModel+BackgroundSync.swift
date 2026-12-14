import Foundation
import ShinAppleKit
import ShinAppServices

// MARK: - 保存后防抖自动同步与全库批量同步

@MainActor
extension AppleMusicLyricsSyncModel {
    /// 保存或导入歌词成功后入队并开启 1.2 秒防抖合并；连续编辑同一文档仅写最新结果。
    func triggerAutoSyncIfEnabled(documentId: UUID, preferredTrackKey: String? = nil) {
        guard AppleMusicLyricsSyncSettings.currentAutoSyncEnabled(),
              service != nil,
              !isBatchRunning else {
            return
        }
        enqueueAutoSyncJob(documentId: documentId, preferredTrackKey: preferredTrackKey)
        scheduleAutoSyncDebounce()
    }

    func pauseAutoSyncForManualOperation(excluding documentId: UUID) {
        autoSyncDebounceTask?.cancel()
        autoSyncDebounceTask = nil
        if let running = currentAutoJob, running.documentId != documentId {
            enqueueAutoSyncJob(documentId: running.documentId, preferredTrackKey: running.preferredTrackKey)
        }
        autoRunSequence += 1
        activeAutoTask?.cancel()
        activeAutoTask = nil
        currentAutoJob = nil
        pendingAutoQueue.removeAll { $0.documentId == documentId }
    }

    func resumeAutoSyncIfIdle() {
        guard !isSyncingSingle, !isBatchRunning, !hasActiveOverwriteRequest,
              !pendingAutoQueue.isEmpty else {
            return
        }
        scheduleAutoSyncDebounce()
    }

    private func enqueueAutoSyncJob(documentId: UUID, preferredTrackKey: String?) {
        if let index = pendingAutoQueue.firstIndex(where: { $0.documentId == documentId }) {
            let existing = pendingAutoQueue.remove(at: index)
            let mergedTrackKey: String? = (existing.preferredTrackKey == preferredTrackKey)
                ? preferredTrackKey
                : nil
            pendingAutoQueue.append(AutoSyncJob(documentId: documentId, preferredTrackKey: mergedTrackKey))
        } else {
            pendingAutoQueue.append(AutoSyncJob(documentId: documentId, preferredTrackKey: preferredTrackKey))
        }
    }

    private func scheduleAutoSyncDebounce() {
        autoSyncDebounceTask?.cancel()
        autoSyncDebounceTask = nil
        guard !pendingAutoQueue.isEmpty,
              AppleMusicLyricsSyncSettings.currentAutoSyncEnabled(),
              service != nil,
              !isSyncingSingle,
              !isBatchRunning,
              !hasActiveOverwriteRequest else {
            return
        }
        let expectedGeneration = currentGeneration
        autoSyncDebounceTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: Self.autoSyncDebounceNs)
            guard !Task.isCancelled, let self, self.currentGeneration == expectedGeneration else { return }
            self.autoSyncDebounceTask = nil
            self.startAutoSyncLoopIfNeeded()
        }
    }

    private func startAutoSyncLoopIfNeeded() {
        guard activeAutoTask == nil,
              autoSyncDebounceTask == nil,
              !isSyncingSingle,
              !isBatchRunning,
              !hasActiveOverwriteRequest,
              !pendingAutoQueue.isEmpty else {
            return
        }
        autoRunSequence += 1
        let expectedGeneration = currentGeneration
        let expectedSequence = autoRunSequence
        activeAutoTask = Task(priority: .utility) { [weak self] in
            await self?.drainAutoSyncQueue(
                expectedGeneration: expectedGeneration,
                expectedSequence: expectedSequence
            )
        }
    }

    private func drainAutoSyncQueue(expectedGeneration: Int, expectedSequence: Int) async {
        defer {
            if currentGeneration == expectedGeneration, autoRunSequence == expectedSequence {
                activeAutoTask = nil
                currentAutoJob = nil
            }
        }
        while !Task.isCancelled,
              currentGeneration == expectedGeneration,
              autoRunSequence == expectedSequence,
              !isSyncingSingle,
              !isBatchRunning,
              !hasActiveOverwriteRequest,
              autoSyncDebounceTask == nil,
              !pendingAutoQueue.isEmpty {
            guard AppleMusicLyricsSyncSettings.currentAutoSyncEnabled(),
                  let service else {
                pendingAutoQueue.removeAll()
                return
            }
            let job = pendingAutoQueue.removeFirst()
            currentAutoJob = job
            let format = AppleMusicLyricsSyncSettings.currentFormat()
            let report = await service.syncDocument(
                documentId: job.documentId,
                preferredTrackKey: job.preferredTrackKey,
                format: format,
                overwriteExisting: false
            )
            guard !Task.isCancelled,
                  currentGeneration == expectedGeneration,
                  autoRunSequence == expectedSequence else {
                return
            }
            currentAutoJob = nil
            if report.writtenCount > 0 {
                let hasSubscription = AppleMusicSyncReportFormatter.containsSubscriptionWrite(report.items)
                let detail = hasSubscription
                    ? "已回读确认写入；订阅曲目是否同步到手机取决于 Apple Music 资料库策略。"
                    : nil
                showFeedback(
                    tone: .success,
                    title: "已自动同步到「音乐」自定义歌词",
                    detail: detail
                )
            }
        }
    }

    // MARK: - 全库批量同步

    func openBatchSheet() {
        if !isBatchRunning {
            resetIdleBatchPresentation()
        }
        isBatchSheetPresented = true
    }

    func startBatchSync() {
        guard !isBatchRunning else { return }
        guard let service else {
            setBatchFailureReport(AppleMusicBatchSyncReport(
                format: batchFormat,
                items: [],
                cancelled: false,
                failureReason: "当前歌词库或「音乐」连接未就绪。"
            ))
            return
        }

        let token = prepareBatchRunState()
        let format = batchFormat
        let overwriteExisting = batchOverwriteExisting

        activeBatchTask = Task { [weak self] in
            let report = await service.syncAllEligibleDocuments(
                format: format,
                overwriteExisting: overwriteExisting,
                onProgress: { [weak self] progress in
                    await MainActor.run {
                        self?.applyBatchProgressIfCurrent(
                            progress,
                            expectedGeneration: token.generation,
                            expectedSequence: token.sequence
                        )
                    }
                }
            )
            guard let self else { return }
            self.completeBatchRunIfCurrent(
                report,
                expectedGeneration: token.generation,
                expectedSequence: token.sequence
            )
        }
    }

    func cancelBatchSync() {
        markBatchCancelling()
    }

    func dismissBatchSheet() {
        cancelBatchSync()
        isBatchSheetPresented = false
    }

    func handleBatchSheetDismissed() {
        if isBatchRunning {
            cancelBatchSync()
        }
    }
}
