import Foundation
import ShinAppleData
import ShinAppleKit
import ShinAppServices

// MARK: - Apple Music 自定义歌词同步状态与交互模型

/// 协调单曲手动同步、已有歌词确认覆盖、保存后防抖自动同步与全库批量同步的状态机。
/// 保存后防抖自动同步与全库批量同步工作流见 `AppleMusicLyricsSyncModel+BackgroundSync.swift`。
@MainActor
final class AppleMusicLyricsSyncModel: ObservableObject {
    struct AutoSyncJob: Equatable {
        let documentId: UUID
        let preferredTrackKey: String?
    }

    private static let shortToastDurationNs: UInt64 = 4_500_000_000
    private static let longToastDurationNs: UInt64 = 7_000_000_000
    static let autoSyncDebounceNs: UInt64 = 1_200_000_000
    private static let overwriteDismissGraceNs: UInt64 = 100_000_000
    private static let cancelledReason = "已取消同步。"

    @Published private(set) var isSyncingSingle = false
    @Published private(set) var activeSingleDocumentId: UUID?
    @Published private(set) var feedback: AppleMusicSyncFeedback?
    @Published var pendingOverwrite: AppleMusicOverwriteRequest?
    @Published var isBatchSheetPresented = false
    @Published var batchFormat: AppleMusicLyricsFormat = AppleMusicLyricsSyncSettings.currentFormat()
    @Published var batchOverwriteExisting = false
    @Published private(set) var isBatchRunning = false
    @Published private(set) var isCancellingBatch = false
    @Published private(set) var batchProgress: AppleMusicBatchSyncProgress?
    @Published private(set) var batchReport: AppleMusicBatchSyncReport?

    /// 当前是否处于单曲或批量同步忙态（供界面实时禁用重复入口）。
    var isBusy: Bool { isSyncingSingle || isBatchRunning }

    var service: AppleMusicLyricsSyncService?
    private var generation = 0
    private var singleRequestSequence = 0
    var autoRunSequence = 0
    private var batchRunSequence = 0
    private var activeSingleTask: Task<Void, Never>?
    var activeAutoTask: Task<Void, Never>?
    var autoSyncDebounceTask: Task<Void, Never>?
    var pendingAutoQueue: [AutoSyncJob] = []
    var currentAutoJob: AutoSyncJob?
    var activeBatchTask: Task<Void, Never>?
    private var activeOverwriteRequest: AppleMusicOverwriteRequest?
    private var overwriteDismissTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?

    var currentGeneration: Int { generation }
    var hasActiveOverwriteRequest: Bool { activeOverwriteRequest != nil }

    deinit {
        activeSingleTask?.cancel()
        activeAutoTask?.cancel()
        autoSyncDebounceTask?.cancel()
        activeBatchTask?.cancel()
        overwriteDismissTask?.cancel()
        toastDismissTask?.cancel()
    }

    /// 歌词库初始化或切换后重新绑定服务，并使上一代所有异步结果与弹窗失效。
    func configure(store: GRDBLyricsStore?, writer: (any MusicLibraryBrowsing)?) {
        generation += 1
        resetStateAndCancelTasks()
        if let store, let writer {
            service = AppleMusicLyricsSyncService(store: store, writer: writer)
        } else {
            service = nil
        }
    }

    /// 退出应用或切换存储库前调用：递增代际、取消所有在途任务与定时器并卸载服务。
    func invalidate() {
        generation += 1
        resetStateAndCancelTasks()
        service = nil
    }

    func dismissFeedback() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        feedback = nil
    }

    // MARK: - 内部状态转换与跨扩展协同

    func showFeedback(tone: AppleMusicSyncFeedback.Tone, title: String, detail: String?) {
        toastDismissTask?.cancel()
        let next = AppleMusicSyncFeedback(tone: tone, title: title, detail: detail)
        feedback = next
        let durationNs: UInt64 = (tone == .success || tone == .info)
            ? Self.shortToastDurationNs
            : Self.longToastDurationNs
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled, let self, self.feedback?.id == next.id else { return }
            self.feedback = nil
            self.toastDismissTask = nil
        }
    }

    func prepareBatchRunState() -> (generation: Int, sequence: Int) {
        singleRequestSequence += 1
        activeSingleTask?.cancel()
        activeSingleTask = nil
        isSyncingSingle = false
        activeSingleDocumentId = nil
        autoRunSequence += 1
        activeAutoTask?.cancel()
        activeAutoTask = nil
        autoSyncDebounceTask?.cancel()
        autoSyncDebounceTask = nil
        pendingAutoQueue.removeAll()
        currentAutoJob = nil
        clearOverwriteDialogState()

        activeBatchTask?.cancel()
        batchRunSequence += 1
        isBatchRunning = true
        isCancellingBatch = false
        batchReport = nil
        batchProgress = AppleMusicBatchSyncProgress(
            completedTracks: 0,
            totalTracks: 0,
            currentTrackTitle: nil
        )
        return (generation, batchRunSequence)
    }

    func resetIdleBatchPresentation() {
        batchFormat = AppleMusicLyricsSyncSettings.currentFormat()
        batchOverwriteExisting = false
        batchProgress = nil
        batchReport = nil
    }

    func setBatchFailureReport(_ report: AppleMusicBatchSyncReport) {
        batchReport = report
    }

    func applyBatchProgressIfCurrent(
        _ progress: AppleMusicBatchSyncProgress,
        expectedGeneration: Int,
        expectedSequence: Int
    ) {
        guard generation == expectedGeneration,
              batchRunSequence == expectedSequence,
              isBatchRunning else {
            return
        }
        batchProgress = progress
    }

    func completeBatchRunIfCurrent(
        _ report: AppleMusicBatchSyncReport,
        expectedGeneration: Int,
        expectedSequence: Int
    ) {
        guard generation == expectedGeneration,
              batchRunSequence == expectedSequence else {
            return
        }
        isBatchRunning = false
        isCancellingBatch = false
        activeBatchTask = nil
        batchReport = report
    }

    func markBatchCancelling() {
        guard isBatchRunning else { return }
        isCancellingBatch = true
        activeBatchTask?.cancel()
    }

    private func resetStateAndCancelTasks() {
        singleRequestSequence += 1
        autoRunSequence += 1
        batchRunSequence += 1
        activeSingleTask?.cancel()
        activeSingleTask = nil
        activeAutoTask?.cancel()
        activeAutoTask = nil
        autoSyncDebounceTask?.cancel()
        autoSyncDebounceTask = nil
        pendingAutoQueue.removeAll()
        currentAutoJob = nil
        activeBatchTask?.cancel()
        activeBatchTask = nil
        clearOverwriteDialogState()
        toastDismissTask?.cancel()
        toastDismissTask = nil
        isSyncingSingle = false
        activeSingleDocumentId = nil
        feedback = nil
        isBatchSheetPresented = false
        isBatchRunning = false
        isCancellingBatch = false
        batchProgress = nil
        batchReport = nil
    }
}

// MARK: - 手动单曲同步与覆盖确认

@MainActor
extension AppleMusicLyricsSyncModel {
    func syncManually(
        documentId: UUID,
        preferredTrackKey: String? = nil,
        format: AppleMusicLyricsFormat? = nil,
        overwriteExisting: Bool = false
    ) {
        guard let service else {
            showFeedback(
                tone: .warning,
                title: "无法同步到「音乐」",
                detail: "当前歌词库或「音乐」连接未就绪。"
            )
            return
        }
        guard !isBatchRunning else {
            showFeedback(
                tone: .info,
                title: "批量同步正在进行中",
                detail: "请等待批量同步完成或取消后再同步单曲。"
            )
            return
        }

        let (expectedGeneration, expectedSequence) = beginSingleManualOperation(documentId: documentId)
        let resolvedFormat = format ?? AppleMusicLyricsSyncSettings.currentFormat()

        activeSingleTask = Task { [weak self] in
            let report = await service.syncDocument(
                documentId: documentId,
                preferredTrackKey: preferredTrackKey,
                format: resolvedFormat,
                overwriteExisting: overwriteExisting
            )
            guard let self, !Task.isCancelled,
                  self.generation == expectedGeneration,
                  self.singleRequestSequence == expectedSequence else {
                return
            }
            self.finishSingleManualOperation()
            self.handleManualReport(
                report,
                preferredTrackKey: preferredTrackKey,
                overwriteExisting: overwriteExisting,
                expectedGeneration: expectedGeneration
            )
            self.resumeAutoSyncIfIdle()
        }
    }

    /// 用户确认覆盖弹窗后，仅针对首轮冲突曲目子集并校验首轮文档 revision 执行定向覆盖。
    func confirmPendingOverwrite(_ request: AppleMusicOverwriteRequest) {
        guard request.generation == generation,
              activeOverwriteRequest?.id == request.id else {
            return
        }
        clearOverwriteDialogState()

        guard let service else {
            showFeedback(
                tone: .warning,
                title: "无法同步到「音乐」",
                detail: request.priorSummaryNote ?? "当前歌词库或「音乐」连接未就绪。"
            )
            return
        }
        guard !isBatchRunning else {
            showFeedback(
                tone: .info,
                title: "批量同步正在进行中",
                detail: "请等待批量同步完成或取消后再同步单曲。"
            )
            return
        }

        let (expectedGeneration, expectedSequence) = beginSingleManualOperation(documentId: request.documentId)
        activeSingleTask = Task { [weak self] in
            let secondRound = await service.syncDocument(
                documentId: request.documentId,
                targetTrackKeys: request.conflictTrackKeys,
                expectedRevision: request.expectedRevision,
                format: request.format,
                overwriteExisting: true
            )
            guard let self, !Task.isCancelled,
                  self.generation == expectedGeneration,
                  self.singleRequestSequence == expectedSequence else {
                return
            }
            self.finishSingleManualOperation()
            self.handleOverwriteSecondRound(secondRound, request: request)
            self.resumeAutoSyncIfIdle()
        }
    }

    /// 用户点击「取消」：若首轮已有非冲突曲目产生结果，弹出完整首轮汇总避免丢失。
    func cancelPendingOverwrite(_ request: AppleMusicOverwriteRequest) {
        guard request.generation == generation,
              activeOverwriteRequest?.id == request.id else {
            if pendingOverwrite?.id == request.id {
                pendingOverwrite = nil
            }
            return
        }
        clearOverwriteDialogState()
        presentCancelledOverwriteSummaryIfNeeded(for: request)
        resumeAutoSyncIfIdle()
    }

    /// 对话框收起（含按钮点击前收起与按 Esc 取消）：延后短暂宽限窗口检查是否已被确认或取消消费。
    func handleOverwriteDialogDismissed() {
        pendingOverwrite = nil
        guard let activeRequest = activeOverwriteRequest else { return }
        let expectedGeneration = generation
        overwriteDismissTask?.cancel()
        overwriteDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.overwriteDismissGraceNs)
            guard !Task.isCancelled, let self else { return }
            self.overwriteDismissTask = nil
            guard self.generation == expectedGeneration,
                  self.activeOverwriteRequest?.id == activeRequest.id else {
                return
            }
            self.activeOverwriteRequest = nil
            self.presentCancelledOverwriteSummaryIfNeeded(for: activeRequest)
            self.resumeAutoSyncIfIdle()
        }
    }

    private func beginSingleManualOperation(documentId: UUID) -> (Int, Int) {
        pauseAutoSyncForManualOperation(excluding: documentId)
        activeSingleTask?.cancel()
        clearOverwriteDialogState()
        singleRequestSequence += 1
        isSyncingSingle = true
        activeSingleDocumentId = documentId
        return (generation, singleRequestSequence)
    }

    private func finishSingleManualOperation() {
        isSyncingSingle = false
        activeSingleDocumentId = nil
        activeSingleTask = nil
    }

    private func clearOverwriteDialogState() {
        overwriteDismissTask?.cancel()
        overwriteDismissTask = nil
        pendingOverwrite = nil
        activeOverwriteRequest = nil
    }

    private func handleManualReport(
        _ report: AppleMusicDocumentSyncReport,
        preferredTrackKey: String?,
        overwriteExisting: Bool,
        expectedGeneration: Int
    ) {
        if let reason = report.failureReason {
            if reason != Self.cancelledReason {
                showFeedback(tone: .error, title: "写入「音乐」自定义歌词失败", detail: reason)
            }
            return
        }

        let conflictItems = report.confirmationConflicts
        if !overwriteExisting, !conflictItems.isEmpty, let firstConflict = conflictItems.first {
            let (conflictKind, existingPreview) = Self.resolveConflictMetadata(for: report)
            let priorNonConflictItems = report.items.filter { item in
                switch item.outcome {
                case .skippedExistingLyrics, .skippedPotentialAppleLyrics:
                    return false
                default:
                    return true
                }
            }
            let request = AppleMusicOverwriteRequest(
                documentId: report.documentId,
                preferredTrackKey: preferredTrackKey,
                format: report.format,
                conflictKind: conflictKind,
                trackLabel: AppleMusicSyncReportFormatter.trackLabel(for: firstConflict),
                existingPreview: existingPreview,
                conflictCount: conflictItems.count,
                generation: expectedGeneration,
                expectedRevision: report.documentRevision,
                conflictTrackKeys: report.conflictTrackKeys,
                conflictItems: conflictItems,
                priorNonConflictItems: priorNonConflictItems,
                conflictSummaryLabel: AppleMusicSyncReportFormatter.conflictSummaryLabel(for: conflictItems),
                priorSummaryNote: AppleMusicSyncReportFormatter.priorSummaryNote(for: priorNonConflictItems)
            )
            activeOverwriteRequest = request
            pendingOverwrite = request
            return
        }

        let summary = AppleMusicSyncReportFormatter.manualFeedback(for: report)
        showFeedback(tone: summary.tone, title: summary.title, detail: summary.detail)
    }

    private static func resolveConflictMetadata(
        for report: AppleMusicDocumentSyncReport
    ) -> (AppleMusicOverwriteRequest.ConflictKind, String?) {
        let existingItems = report.existingConflicts
        let potentialItems = report.potentialAppleLyricsConflicts
        let preview: String?
        if case let .skippedExistingLyrics(text, _) = existingItems.first?.outcome {
            preview = text
        } else {
            preview = nil
        }
        if !existingItems.isEmpty && !potentialItems.isEmpty {
            return (.mixed, preview)
        }
        if !existingItems.isEmpty {
            return (.existingCustomLyrics, preview)
        }
        if case let .skippedPotentialAppleLyrics(cloudStatus) = potentialItems.first?.outcome {
            return (.potentialAppleOfficialLyrics(cloudStatus: cloudStatus), nil)
        }
        return (.potentialAppleOfficialLyrics(cloudStatus: .unknown), nil)
    }

    private func handleOverwriteSecondRound(
        _ secondRound: AppleMusicDocumentSyncReport,
        request: AppleMusicOverwriteRequest
    ) {
        if let reason = secondRound.failureReason {
            if reason != Self.cancelledReason {
                let summary = AppleMusicSyncReportFormatter.overwriteFailureFeedback(
                    reason: reason,
                    priorItems: request.priorNonConflictItems
                )
                showFeedback(tone: summary.tone, title: summary.title, detail: summary.detail)
            }
            return
        }

        let mergedReport = AppleMusicDocumentSyncReport(
            documentId: request.documentId,
            documentRevision: secondRound.documentRevision ?? request.expectedRevision,
            format: request.format,
            formatResult: secondRound.formatResult,
            items: request.priorNonConflictItems + secondRound.items,
            failureReason: nil
        )
        let summary = AppleMusicSyncReportFormatter.manualFeedback(for: mergedReport)
        showFeedback(tone: summary.tone, title: summary.title, detail: summary.detail)
    }

    private func presentCancelledOverwriteSummaryIfNeeded(for request: AppleMusicOverwriteRequest) {
        guard !request.priorNonConflictItems.isEmpty else { return }
        let report = AppleMusicDocumentSyncReport(
            documentId: request.documentId,
            documentRevision: request.expectedRevision,
            format: request.format,
            formatResult: nil,
            items: request.priorNonConflictItems + request.conflictItems,
            failureReason: nil
        )
        let summary = AppleMusicSyncReportFormatter.manualFeedback(for: report)
        showFeedback(tone: summary.tone, title: summary.title, detail: summary.detail)
    }
}
