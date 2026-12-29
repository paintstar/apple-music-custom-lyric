import AppKit
import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices

// AppModel 的歌词库构建与保存位置切换。
// 权威快照与 @Published 属性声明仍由 AppModel.swift 维护；本扩展只做
// 「由一个 store 重建歌词服务全家」与「运行期切换保存位置」两件事。

@MainActor
extension AppModel {

    /// 由一个 store 重建歌词服务全家（面板/协调器/导入/编辑/库管理）。
    /// 首次初始化与保存位置切换共用；调用方负责先持有 store 与目录。
    func installLyricsServiceGraph(store: GRDBLyricsStore, note: String) {
        pendingPostImportTapSyncDocumentId = nil
        lyricsStoreChangesTask?.cancel()
        lyricsStoreChangesTask = nil
        autoFetch?.invalidateCurrentRun()
        playlistBatchLyrics?.invalidate()
        library?.deactivateResources()
        lyricsDatabaseNote = note
        let panel = LyricsPanelModel(store: store)
        // 同步协调器：显示变化桥接主线程推给面板；
        // 偏移持久化失败以中文提示呈现；延迟写入真实歌词库。
        let coordinator = PlaybackLyricsCoordinator(
            onDisplayChange: { [weak self] _ in
                Task { @MainActor in
                    guard let self, let display = self.lyricsCoordinator?.currentDisplay() else { return }
                    self.lyricsPanel?.apply(display: display)
                }
            },
            onDelayPersistError: { [weak self] error, target in
                Task { @MainActor in
                    guard target.isValid() else { return }
                    self?.playbackMessage = "偏移保存失败：\(ErrorText.describe(error))"
                }
            },
            delayWriter: PlaybackLyricsCoordinator.standardDelayWriter(store: store)
        )
        lyricsCoordinator = coordinator
        // 初始化期间可能没有新采样（例如暂停）；先补齐已有快照，关联结果才有效。
        coordinator.update(snapshot: lyricsSynchronizedSnapshot(for: snapshot))
        panel.livePlaybackState = makeLivePlaybackStateProvider()
        panel.attach(coordinator: coordinator)
        panel.onABLoopActivated = { [weak self] segment in
            self?.seekToABLoopStartIfNeeded(segment)
        }
        lyricsPanel = panel
        updateLyricsScrollSuspension()
        let flow = ImportFlowModel(store: store, isMock: isMock)
        flow.onDidConfirm = { [weak self, weak flow] confirmation, openTapSync in
            guard let self, let flow else { return }
            self.finishLyricsImport(confirmation, from: flow, openTapSyncAfterSave: openTapSync)
        }
        importFlow = flow
        // 编辑器：保存成功后同样刷新面板，译文/待复核即时生效。
        let editor = LyricsEditorModel(store: store, isMock: isMock)
        editor.onDidCommit = { [weak self] in
            self?.refreshLyricsPanel()
        }
        editor.onDidCommitDocument = { [weak self] documentId in
            self?.triggerAutoSyncToAppleMusicIfEnabled(documentId: documentId)
        }
        lyricsEditor = editor
        // 本地歌词库：删除/换绑/备份导入后刷新面板与概览。
        let libraryModel = LyricsLibraryModel(store: store)
        libraryModel.onLibraryChanged = { [weak self] in
            self?.refreshLyricsPanel()
            NotificationCenter.default.post(name: .shinVocabularyDidChange, object: store)
        }
        libraryModel.canDeleteResources = { [weak self, weak libraryModel] in
            guard let self, let libraryModel else { return false }
            return self.library === libraryModel && !self.isSwitchingStorage
        }
        libraryModel.onWillDeleteResources = { [weak self, weak libraryModel] trackKeys in
            guard let self, let libraryModel, self.library === libraryModel,
                  let autoFetch = self.autoFetch else { return nil }
            let shouldResume = try await autoFetch.suspendForResourceDeletion(trackKeys: trackKeys)
            return { [weak self, weak autoFetch] in
                guard let self, let autoFetch, self.autoFetch === autoFetch, shouldResume else { return }
                autoFetch.resume()
            }
        }
        library = libraryModel
        // 歌单自动获取：落位/清理后刷新面板；启动就绪后自动跑一轮。
        let autoFetchModel = AutoFetchModel(
            store: store,
            library: controller as? MusicLibraryBrowsing,
            fetchService: isMock ? MockLyricsFetchService() : LiveLyricsFetchService(amllClient: amllClient)
        )
        autoFetchModel.onLibraryChanged = { [weak self] in
            self?.refreshLyricsPanel()
        }
        autoFetch = autoFetchModel
        playlistBatchLyrics = makePlaylistBatchLyricsModel(store: store, libraryModel: libraryModel)
        installLyricsStudy(store: store)
        configureAppleMusicLyricsSync(store: store)
        observeLyricsStoreChanges(store, panel: panel)
    }

    /// 同一首歌暂停播放时，导入、后台获取或其他实例的写入也须使空态收敛。
    /// 文件事件由数据层合并；播放位置采样不参与数据库查询。
    private func makeLivePlaybackStateProvider() -> () -> LyricsPanelModel.LivePlaybackState {
        { [weak self] in
            guard let self else {
                return LyricsPanelModel.LivePlaybackState(
                    trackKey: nil,
                    trackEpoch: 0,
                    authoritativePositionMs: nil,
                    durationMs: nil,
                    isPlaying: false,
                    isPendingSeek: false,
                    estimate: .none
                )
            }
            let currentSnapshot = self.snapshot
            let estimate = self.lyricsEstimatedPositionMs(nowMonotonicMs: Self.monotonicNowMs())
            return LyricsPanelModel.LivePlaybackState(
                trackKey: currentSnapshot.trackKey,
                trackEpoch: currentSnapshot.trackEpoch,
                authoritativePositionMs: self.lyricsSynchronizedSnapshot(for: currentSnapshot).positionMs,
                durationMs: currentSnapshot.durationMs,
                isPlaying: currentSnapshot.status == .playing,
                isPendingSeek: self.pendingSeek != nil,
                estimate: estimate
            )
        }
    }

    private func observeLyricsStoreChanges(_ store: GRDBLyricsStore, panel: LyricsPanelModel) {
        let changes = store.changes()
        lyricsStoreChangesTask = Task { [weak self, weak panel] in
            for await _ in changes {
                guard let self, let panel, !Task.isCancelled, !self.isTerminating,
                      self.lyricsPanel === panel else { return }
                self.refreshLyricsPanel()
                panel.reloadStudyMarks()
                NotificationCenter.default.post(name: .shinVocabularyDidChange, object: store)
            }
        }
    }

    /// 保存成功后收起导入页，在目标仍为当前歌曲时立即回到当前歌词。
    /// 若用户选择「保存并开始打轴」，先暂存文档 ID，待导入 sheet 关闭后再打开编辑器避免连续弹窗丢失。
    func finishLyricsImport(
        _ confirmation: ImportConfirmation,
        from flow: ImportFlowModel,
        openTapSyncAfterSave: Bool = false
    ) {
        guard importFlow === flow else { return }
        if openTapSyncAfterSave && !isTerminating && !isSwitchingStorage {
            pendingPostImportTapSyncDocumentId = confirmation.document.id
        } else {
            pendingPostImportTapSyncDocumentId = nil
        }
        isImportPresented = false
        flow.finish()
        lyricsStudy?.clearTransientOverlays(forDocumentId: confirmation.document.id)
        if !confirmation.didMergeWordTimings {
            triggerAutoSyncToAppleMusicIfEnabled(
                documentId: confirmation.document.id,
                preferredTrackKey: confirmation.binding.trackKey
            )
        }
        let flowGeneration = flow.operationGeneration
        let trackKey = confirmation.binding.trackKey
        guard currentTrackKey == trackKey, let panel = lyricsPanel else { return }
        let epoch = snapshot.trackEpoch
        Task { [weak self, weak panel, weak flow] in
            guard let self, let panel, let flow, self.importFlow === flow,
                  flow.operationGeneration == flowGeneration, self.lyricsPanel === panel,
                  self.currentTrackKey == trackKey, self.snapshot.trackEpoch == epoch else { return }
            await panel.refresh(trackKey: trackKey, trackEpoch: epoch)
            guard self.importFlow === flow, flow.operationGeneration == flowGeneration,
                  self.lyricsPanel === panel, self.currentTrackKey == trackKey,
                  self.snapshot.trackEpoch == epoch, panel.displayedTrackEpoch == epoch,
                  panel.currentDocumentId == confirmation.document.id else { return }
            if let display = self.lyricsCoordinator?.currentDisplay() { panel.apply(display: display) }
            panel.resumeFollowing()
        }
    }

    /// 导入 sheet 退场完成后衔接待进入空格打轴的文档。
    func handleImportSheetDismissed() {
        let docId = pendingPostImportTapSyncDocumentId
        pendingPostImportTapSyncDocumentId = nil
        guard let docId, !isTerminating, !isSwitchingStorage, lyricsEditor != nil else { return }
        beginLyricsEditing(documentId: docId, enterTapSyncOnOpen: true)
    }

    private func makePlaylistBatchLyricsModel(
        store: GRDBLyricsStore,
        libraryModel: LyricsLibraryModel
    ) -> PlaylistBatchLyricsModel {
        let batchLyrics = PlaylistBatchLyricsModel(
            store: store,
            fetchService: isMock ? MockLyricsFetchService() : LiveLyricsFetchService(amllClient: amllClient)
        )
        batchLyrics.onDidImportTrack = { [weak self] trackKey in
            guard let self, self.currentTrackKey == trackKey else { return }
            self.refreshLyricsPanel()
        }
        batchLyrics.onLibraryChanged = { [weak self] in
            guard let self else { return }
            self.refreshLyricsPanel()
            Task { await self.library?.refresh() }
            NotificationCenter.default.post(name: .shinVocabularyDidChange, object: store)
        }
        batchLyrics.canDeleteAssociations = { [weak self, weak batchLyrics] in
            guard let self, let batchLyrics else { return false }
            return self.playlistBatchLyrics === batchLyrics && !self.isSwitchingStorage && !self.isTerminating
        }
        batchLyrics.beginDeletionLock = { [weak self, weak libraryModel] in
            guard let self, let libraryModel, self.library === libraryModel else { return false }
            return libraryModel.beginAssociationDeletion()
        }
        batchLyrics.endDeletionLock = { [weak libraryModel] in
            libraryModel?.finishAssociationDeletion()
        }
        batchLyrics.onWillDeleteAssociations = { [weak self, weak batchLyrics] trackKeys in
            guard let self, let batchLyrics, self.playlistBatchLyrics === batchLyrics,
                  let autoFetch = self.autoFetch else { return nil }
            let shouldResume = try await autoFetch.suspendForResourceDeletion(trackKeys: trackKeys)
            return { [weak self, weak autoFetch] in
                guard let self, let autoFetch, self.autoFetch === autoFetch, shouldResume else { return }
                autoFetch.resume()
            }
        }
        return batchLyrics
    }

    private func suspendServicesForStorageSwitch() async -> (() -> Void)? {
        let previousAutoFetch = autoFetch
        let previousBatch = playlistBatchLyrics
        let previousStore = lyricsStore
        let restore: () -> Void = { [weak self] in
            self?.restoreAfterAbortedStorageSwitch(
                previousAutoFetch: previousAutoFetch, previousBatchLyrics: previousBatch, previousStore: previousStore
            )
        }
        do {
            try await previousAutoFetch?.suspendAndWait()
            await previousBatch?.suspendAndWait()
            return restore
        } catch {
            restore()
            storageSwitchMessage = "无法安全停止自动获取，已继续使用原位置：\(ErrorText.describe(error))"
            return nil
        }
    }

    private func restoreAfterAbortedStorageSwitch(
        previousAutoFetch: AutoFetchModel?,
        previousBatchLyrics: PlaylistBatchLyricsModel?,
        previousStore: GRDBLyricsStore?
    ) {
        if autoFetch === previousAutoFetch { previousAutoFetch?.resume() }
        if playlistBatchLyrics === previousBatchLyrics { previousBatchLyrics?.resume() }
        if lyricsStore === previousStore, let previousStore {
            configureAppleMusicLyricsSync(store: previousStore)
        }
    }

    private func prepareLyricsStorageSwitch() -> Bool {
        guard !isSwitchingStorage else { return false }
        guard playlistBatchLyrics?.isDeleting != true else {
            storageSwitchMessage = "正在删除列表关联歌词，请完成后再切换保存位置。"
            return false
        }
        guard library?.isDeletingResources != true else {
            storageSwitchMessage = "正在删除本地资源，请完成后再切换保存位置。"
            return false
        }
        playlistBatchLyrics?.cancelFetchConfirmation()
        playlistBatchLyrics?.cancelDeleteConfirmation()
        library?.cancelResourceDeletion()
        library?.cancelDeletion()
        return true
    }

    private func dismissPresentedStudySheetsForStorageSwitch() {
        clearVocabularyReturnContext()
        pendingPostImportTapSyncDocumentId = nil
        isImportPresented = false
        isLyricsEditorPresented = false
        isAIStudyPreviewPresented = false
        aiStudyPreviewModel?.invalidate()
        aiStudyPreviewModel = nil
        isAIKeyPointsPresented = false
        aiKeyPointsModel?.invalidate()
        aiKeyPointsModel = nil
        appleMusicLyricsSync.invalidate()
    }

    /// 切换歌词库保存位置。directory = nil 表示恢复默认目录。
    /// 安全序列：校验目标目录 → 目标为空且源库有数据时在线备份（一致性快照）
    /// → 打开新库 → 关闭进行中的导入/编辑窗口并重建服务全家 → 持久化偏好。
    /// 任何一步失败：旧库、旧模型与偏好全部保持原状，仅更新结果说明。
    /// 旧位置的数据库文件始终不修改、不删除（留作安全副本，由用户手动清理）。
    func switchLyricsStorage(to directory: URL?) async {
        guard prepareLyricsStorageSwitch() else { return }
        guard !isMock else {
            storageSwitchMessage = "模拟模式使用一次性临时目录，不支持更改保存位置。"
            return
        }
        isSwitchingStorage = true
        defer { isSwitchingStorage = false }

        let targetDirectory: URL
        let isDefaultTarget: Bool
        do {
            if let directory {
                targetDirectory = directory
                isDefaultTarget = false
            } else {
                targetDirectory = try LyricsDatabase.defaultRealDirectory()
                isDefaultTarget = true
            }
            try LyricsDatabase.ensureUsableDirectory(targetDirectory)
        } catch {
            storageSwitchMessage = "无法使用所选位置：\(ErrorText.describe(error))"
            return
        }
        if targetDirectory.path == lyricsDatabaseDirectory?.path {
            storageSwitchMessage = "已在当前保存位置：\(targetDirectory.path)"
            LyricsDatabase.storeOverride(isDefaultTarget ? nil : targetDirectory)
            return
        }
        lyricsStudy?.dismissLinePopover(clearSelection: false)
        appleMusicLyricsSync.invalidate()
        guard let restoreAfterSwitch = await suspendServicesForStorageSwitch() else { return }
        defer { restoreAfterSwitch() }

        let targetPath = targetDirectory.appendingPathComponent("lyrics.sqlite").path
        let targetHasDatabase = FileManager.default.fileExists(atPath: targetPath)

        // 目标为空且源库有数据 → 在线备份搬运（源库全程可用）。
        // 目标已有数据库 → 直接使用（不合并，导入不覆盖旧数据的同一原则）。
        if !targetHasDatabase, let oldStore = lyricsStore, await oldStore.hasAnyContent() {
            do {
                let path = targetPath
                try await Task.detached(priority: .userInitiated) {
                    try oldStore.backupDatabase(toFileAt: path)
                }.value
            } catch {
                storageSwitchMessage = "迁移数据失败，已继续使用原位置（原数据未受影响）：\(ErrorText.describe(error))"
                return
            }
        }

        // 其他实例可能在检查后创建目标库。打开失败时保留目标文件，继续使用源库。
        let newStore: GRDBLyricsStore
        do {
            let path = targetPath
            newStore = try await Task.detached(priority: .userInitiated) {
                try GRDBLyricsStore(path: path)
            }.value
        } catch {
            storageSwitchMessage = "打开新位置失败，已继续使用原位置：\(ErrorText.describe(error))"
            return
        }

        // 关闭可能打开的导入/编辑窗口（其中的未保存草稿会随旧模型释放），
        // 然后在新库上重建服务全家并强制当前歌曲重新装载。
        dismissPresentedStudySheetsForStorageSwitch()
        lyricsStore = newStore
        lyricsDatabaseDirectory = targetDirectory
        installLyricsServiceGraph(store: newStore, note: LyricsDatabase.locationNote(
            for: targetDirectory, isDefault: isDefaultTarget
        ))
        resetLyricsTrackCache()
        LyricsDatabase.storeOverride(isDefaultTarget ? nil : targetDirectory)
        storageSwitchMessage = targetHasDatabase
            ? "已切换到：\(targetDirectory.path)（该位置已有歌词库，直接使用，未与旧位置合并）。"
            : "已切换到：\(targetDirectory.path)。旧位置的数据文件已保留作安全副本，确认无误后可手动清理。"
        refreshLyricsPanel()
    }
}
