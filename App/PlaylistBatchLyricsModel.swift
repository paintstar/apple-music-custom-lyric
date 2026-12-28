import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 主页展示列表的批量歌词操作状态机：
// - 批量获取缺失歌词：为当前展示列表中未关联歌词的歌曲串行拉取排序第一的同步歌词，已有歌词一律跳过；
// - 批量删除列表歌词：扫描当前展示列表关联与文档归属，经二次确认后按锁协同与版本校验逐曲解绑；
// - 运行令牌与生命周期守卫确保取消、退出与切换保存位置期间旧异步结果不会继续写入。

/// 跨线程同步检查批量任务有效性，不携带任何用户歌词数据。
final class PlaylistBatchRun: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    var isValid: Bool { lock.withLock { valid } }
    func invalidate() { lock.withLock { valid = false } }
    func check() throws { guard isValid else { throw CancellationError() } }
}

@MainActor
final class PlaylistBatchLyricsModel: ObservableObject {

    struct BatchFetchPreview: Identifiable, Equatable, Sendable {
        let id = UUID()
        let listTitle: String
        let isPartialList: Bool
        let totalTrackCount: Int
        let existingCount: Int
        let missingTracks: [MusicLibraryTrack]

        var missingCount: Int { missingTracks.count }
    }

    struct BatchFetchProgress: Equatable, Sendable {
        let listTitle: String
        let completed: Int
        let total: Int
        let currentTrackTitle: String
        let importedCount: Int
        let skippedExistingCount: Int
        let unmatchedCount: Int
        let failedCount: Int

        var fraction: Double {
            total > 0 ? min(max(Double(completed) / Double(total), 0), 1) : 0
        }
    }

    struct BatchDeleteProgress: Equatable, Sendable {
        let listTitle: String
        let completed: Int
        let total: Int
        let currentTrackTitle: String

        var fraction: Double {
            total > 0 ? min(max(Double(completed) / Double(total), 0), 1) : 0
        }
    }

    struct BatchDeleteTarget: Equatable, Sendable {
        let trackKey: String
        let title: String
        let documentId: UUID
        let revision: Int
        let isUntouchedAuto: Bool
    }

    enum BatchDeleteScope: Equatable, Sendable {
        case autoOnly
        case all
    }

    struct BatchDeletePreview: Identifiable, Equatable, Sendable {
        let id = UUID()
        let listTitle: String
        let isPartialList: Bool
        let targets: [BatchDeleteTarget]
        let totalBoundCount: Int
        let autoCount: Int
        let manualCount: Int
        let allDeleteDocumentCount: Int
        let allSharedDocumentCount: Int
        let autoOnlyDeleteDocumentCount: Int
        let autoOnlySharedDocumentCount: Int

        var hasMixedSources: Bool { autoCount > 0 && manualCount > 0 }

        func targets(for scope: BatchDeleteScope) -> [BatchDeleteTarget] {
            scope == .autoOnly ? targets.filter(\.isUntouchedAuto) : targets
        }

        func deleteDocumentCount(for scope: BatchDeleteScope) -> Int {
            scope == .autoOnly ? autoOnlyDeleteDocumentCount : allDeleteDocumentCount
        }

        func sharedDocumentCount(for scope: BatchDeleteScope) -> Int {
            scope == .autoOnly ? autoOnlySharedDocumentCount : allSharedDocumentCount
        }
    }

    enum BatchBannerTone: Equatable, Sendable { case info, success, warning, error }

    struct BatchBanner: Equatable, Sendable {
        let id = UUID()
        let tone: BatchBannerTone
        let text: String
    }

    enum Phase: Equatable, Sendable {
        case idle
        case preparingFetch
        case fetching(BatchFetchProgress)
        case preparingDelete
        case deleting(BatchDeleteProgress)
    }

    @Published var phase: Phase = .idle
    @Published var fetchConfirmation: BatchFetchPreview?
    @Published var deleteConfirmation: BatchDeletePreview?
    @Published var banner: BatchBanner?

    let store: GRDBLyricsStore
    let fetchService: any LyricsFetchServicing

    var onLibraryChanged: (() -> Void)?
    var onDidImportTrack: ((String) -> Void)?
    var canDeleteAssociations: (() -> Bool)?
    var beginDeletionLock: (() -> Bool)?
    var endDeletionLock: (() -> Void)?
    var onWillDeleteAssociations: ((Set<String>) async throws -> (() -> Void)?)?

    var isInvalidated = false
    var isSuspended = false
    var activeRun: PlaylistBatchRun?
    var activeTask: Task<Void, Never>?
    var prepareFetchGeneration = 0
    var prepareFetchTask: Task<BatchFetchPreview?, Never>?
    var prepareDeleteGeneration = 0
    var prepareDeleteTask: Task<BatchDeletePreview?, Never>?

    var isBusy: Bool { phase != .idle }
    var isPreparingFetch: Bool { if case .preparingFetch = phase { return true }; return false }
    var isFetching: Bool { if case .fetching = phase { return true }; return false }
    var isDeleting: Bool { if case .deleting = phase { return true }; return false }
    var isPreparingDelete: Bool { if case .preparingDelete = phase { return true }; return false }

    init(store: GRDBLyricsStore, fetchService: any LyricsFetchServicing) {
        self.store = store
        self.fetchService = fetchService
    }

    /// 按 trackRef 去重并保持原展示顺序。
    static func deduplicatedTracks(_ tracks: [MusicLibraryTrack]) -> [MusicLibraryTrack] {
        var seen: Set<String> = []
        return tracks.filter { seen.insert($0.trackRef).inserted }
    }

    func cancelActiveOperation() {
        activeRun?.invalidate()
        activeTask?.cancel()
        prepareFetchGeneration += 1
        prepareFetchTask?.cancel()
        prepareFetchTask = nil
        fetchConfirmation = nil
        prepareDeleteGeneration += 1
        prepareDeleteTask?.cancel()
        prepareDeleteTask = nil
        deleteConfirmation = nil
        if case .preparingFetch = phase { phase = .idle }
        if case .preparingDelete = phase { phase = .idle }
    }

    func dismissBanner() { banner = nil }

    func invalidate() {
        isInvalidated = true
        isSuspended = true
        cancelActiveOperation()
        banner = nil
    }

    /// 保存位置切换前停止在途批量获取并等待挂起事务落盘。
    func suspendAndWait() async {
        isSuspended = true
        cancelActiveOperation()
        await activeTask?.value
        try? await store.waitForPendingWrites()
    }

    func resume() {
        guard !isInvalidated else { return }
        isSuspended = false
    }
}

// MARK: - 批量获取：预检确认与启动入口

@MainActor
extension PlaylistBatchLyricsModel {
    @discardableResult
    func prepareBatchFetch(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) -> Task<BatchFetchPreview?, Never>? {
        guard !isInvalidated, !isSuspended, !isBusy else { return nil }
        let uniqueTracks = Self.deduplicatedTracks(tracks)
        guard !uniqueTracks.isEmpty else {
            banner = BatchBanner(tone: .info, text: "「\(listTitle)」中暂无可获取歌词的歌曲。")
            return nil
        }

        prepareFetchGeneration += 1
        let generation = prepareFetchGeneration
        prepareFetchTask?.cancel()
        fetchConfirmation = nil
        deleteConfirmation = nil
        banner = nil
        phase = .preparingFetch

        let task = Task<BatchFetchPreview?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                if self.prepareFetchGeneration == generation {
                    self.prepareFetchTask = nil
                    if case .preparingFetch = self.phase { self.phase = .idle }
                }
            }
            return await self.scanFetchPreview(
                uniqueTracks: uniqueTracks, listTitle: listTitle,
                isPartialList: isPartialList, generation: generation
            )
        }
        prepareFetchTask = task
        return task
    }

    /// 异步计算批量获取预览，供测试与调用方直接等待结果。
    func computeFetchPreview(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) async -> BatchFetchPreview? {
        guard let task = prepareBatchFetch(
            tracks: tracks, listTitle: listTitle, isPartialList: isPartialList
        ) else { return nil }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelFetchConfirmation(_ expected: BatchFetchPreview? = nil) {
        if let expected, fetchConfirmation?.id != expected.id { return }
        prepareFetchGeneration += 1
        prepareFetchTask?.cancel()
        prepareFetchTask = nil
        fetchConfirmation = nil
        if case .preparingFetch = phase { phase = .idle }
    }

    @discardableResult
    func confirmBatchFetch(_ confirmed: BatchFetchPreview? = nil) -> Task<Void, Never>? {
        guard !isInvalidated, !isSuspended, !isBusy,
              let preview = confirmed ?? fetchConfirmation,
              fetchConfirmation?.id == preview.id else { return nil }
        fetchConfirmation = nil
        guard !preview.missingTracks.isEmpty else { return nil }
        return launchPreparedBatchFetch(
            missingTracks: preview.missingTracks,
            skippedExistingCount: preview.existingCount,
            listTitle: preview.listTitle,
            isPartialList: preview.isPartialList
        )
    }

    /// 异步执行已确认的批量获取并等待结束，方便测试直接验证。
    func runConfirmedBatchFetch(_ confirmed: BatchFetchPreview? = nil) async {
        guard let task = confirmBatchFetch(confirmed) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func scanFetchPreview(
        uniqueTracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool,
        generation: Int
    ) async -> BatchFetchPreview? {
        do {
            let existingKeys = Set((try await store.allBindings()).map(\.trackKey))
            guard isFetchPreviewScanActive(generation) else { return nil }
            let missingTracks = uniqueTracks.filter { !existingKeys.contains($0.trackRef) }
            guard !missingTracks.isEmpty else {
                let scopeHint = isPartialList ? "当前已同步的 " : ""
                banner = BatchBanner(
                    tone: .info,
                    text: "「\(listTitle)」中的 \(scopeHint)\(uniqueTracks.count) 首歌曲均已有本地歌词，无需获取。"
                )
                return nil
            }
            let preview = BatchFetchPreview(
                listTitle: listTitle,
                isPartialList: isPartialList,
                totalTrackCount: uniqueTracks.count,
                existingCount: uniqueTracks.count - missingTracks.count,
                missingTracks: missingTracks
            )
            fetchConfirmation = preview
            return preview
        } catch {
            guard !isInvalidated, prepareFetchGeneration == generation, !(error is CancellationError) else {
                return nil
            }
            banner = BatchBanner(tone: .error, text: "检查「\(listTitle)」已有歌词失败：\(ErrorText.describe(error))")
            return nil
        }
    }

    private func isFetchPreviewScanActive(_ generation: Int) -> Bool {
        !isInvalidated && !isSuspended && prepareFetchGeneration == generation && !Task.isCancelled
    }
}
