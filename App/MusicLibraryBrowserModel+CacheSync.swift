import Foundation
import ShinAppleKit

/// 资料库磁盘缓存秒开、增量增删同步与持久化逻辑；保持仅依赖 `Foundation` 与 `ShinAppleKit`。
@MainActor
extension MusicLibraryBrowserModel {

    /// 切换缓存目录修复或初始化后挂接新磁盘缓存，并立即持久化当前已有完整数据。
    func updateDiskCache(_ newCache: (any MusicLibraryDiskCaching)?) {
        diskCache = newCache
        guard newCache != nil, !isTerminating else { return }
        if !playlists.isEmpty || cache.values.contains(where: { $0.next == nil }) {
            persistDiskCacheSnapshot()
        }
    }

    /// 清空内存缓存与同步记录并触发全量重新同步。
    func clearLocalCacheAndReload() {
        guard !isTerminating else { return }
        loadSequence += 1
        loadTask?.cancel()
        diskPersistTask?.cancel()
        diskPersistTask = nil
        cache.removeAll()
        syncedSourcesInSession.removeAll()
        hasSyncedPlaylistsInSession = false
        resetDisplayStateForCacheClear()
        didStart = true
        loadPage(reset: true, includePlaylists: true, mode: .full)
    }

    func startWithDiskCacheHydration() {
        guard !isTerminating else { return }
        loadSequence += 1
        let sequence = loadSequence
        let activeDiskCache = diskCache
        loadTask?.cancel()
        setLoadingState(true)
        setErrorState(nil)
        loadTask = Task { [weak self] in
            let snapshot = await activeDiskCache?.loadSnapshot()
            guard let self, !self.isTerminating, !Task.isCancelled, sequence == self.loadSequence else { return }
            let syncMode: SyncMode
            if let snapshot {
                self.hydrate(from: snapshot)
                syncMode = .incremental
            } else {
                syncMode = .full
            }
            guard let service = self.service else {
                self.setLoadingState(false)
                if snapshot == nil {
                    self.setErrorState("当前播放源不提供资料库浏览。")
                }
                return
            }
            let directorySequence = self.preparePlaylistRefresh(if: true)
            let request = SyncRequest(
                source: self.destination.source,
                initialOffset: 0,
                reset: true,
                includePlaylists: true,
                directorySequence: directorySequence,
                mode: syncMode,
                sequence: sequence
            )
            do {
                try await self.performSync(service: service, request: request)
            } catch {
                guard sequence == self.loadSequence else { return }
                self.setLoadingState(false)
                if !(error is CancellationError) {
                    self.setErrorState(Self.message(for: error))
                }
            }
        }
    }

    func loadPage(reset: Bool, includePlaylists: Bool, mode: SyncMode) {
        guard !isTerminating else { return }
        guard let service else {
            setErrorState("当前播放源不提供资料库浏览。")
            return
        }
        loadSequence += 1
        let sequence = loadSequence
        let source = destination.source
        let initialOffset = reset ? 0 : nextOffset ?? 0
        let directorySequence = preparePlaylistRefresh(if: includePlaylists)
        loadTask?.cancel()
        setLoadingState(true)
        setErrorState(nil)
        let request = SyncRequest(
            source: source,
            initialOffset: initialOffset,
            reset: reset,
            includePlaylists: includePlaylists,
            directorySequence: directorySequence,
            mode: mode,
            sequence: sequence
        )
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performSync(service: service, request: request)
            } catch {
                guard sequence == self.loadSequence else { return }
                self.setLoadingState(false)
                if !(error is CancellationError) {
                    self.setErrorState(Self.message(for: error))
                }
            }
        }
    }

    private struct SyncRequest {
        let source: MusicLibrarySource
        let initialOffset: Int
        let reset: Bool
        let includePlaylists: Bool
        let directorySequence: Int
        let mode: SyncMode
        let sequence: Int
    }

    private func performSync(service: MusicLibraryBrowsing, request: SyncRequest) async throws {
        try Task.checkCancellation()
        try await service.prepareMusicInBackground()
        try Task.checkCancellation()
        if request.includePlaylists {
            let loadedPlaylists = try await service.loadPlaylists()
            guard request.sequence == loadSequence else { return }
            applyPlaylists(loadedPlaylists, sequence: request.directorySequence)
        }
        guard request.sequence == loadSequence, request.source == destination.source else { return }
        if isFolder {
            apply(CachedPage(tracks: [], total: 0, next: nil), immediateFilter: true)
            setSyncMetadata(syncedAt: Date(), note: nil)
            persistDiskCacheSnapshot()
            setLoadingState(false)
            return
        }
        if request.mode == .incremental,
           try await syncTracksIncrementally(service: service, source: request.source, sequence: request.sequence) {
            guard request.sequence == loadSequence else { return }
            setLoadingState(false)
            return
        }
        try await collectPages(
            service: service,
            source: request.source,
            offset: request.initialOffset,
            reset: request.reset,
            sequence: request.sequence
        )
        guard request.sequence == loadSequence, request.source == destination.source else { return }
        syncedSourcesInSession.insert(request.source)
        setSyncMetadata(syncedAt: Date(), note: request.mode == .full ? "已完整同步" : "已同步资料库")
        persistDiskCacheSnapshot()
        setLoadingState(false)
    }

    /// 针对已有完整缓存的来源核对 live persistent IDs，处理无变化、删除与小批量新增，避免全量拉取。
    private func syncTracksIncrementally(
        service: MusicLibraryBrowsing,
        source: MusicLibrarySource,
        sequence: Int
    ) async throws -> Bool {
        guard let cachedPage = cache[source],
              cachedPage.next == nil,
              !cachedPage.tracks.isEmpty else { return false }
        guard let liveIDs = try await service.loadTrackPersistentIDs(in: source) else {
            return false
        }
        try Task.checkCancellation()
        guard sequence == loadSequence, source == destination.source else { return true }

        var existingByID: [String: MusicLibraryTrack] = [:]
        existingByID.reserveCapacity(cachedPage.tracks.count)
        for track in cachedPage.tracks where existingByID[track.persistentID] == nil {
            existingByID[track.persistentID] = track
        }

        var seenLive: Set<String> = []
        seenLive.reserveCapacity(liveIDs.count)
        let orderedLiveIDs = liveIDs.filter { seenLive.insert($0).inserted }
        let addedIDs = orderedLiveIDs.filter { existingByID[$0] == nil }
        let removedCount = existingByID.keys.filter { !seenLive.contains($0) }.count

        if addedIDs.isEmpty {
            let updatedTracks = orderedLiveIDs.compactMap { existingByID[$0] }
            let note = removedCount > 0
                ? "已增量同步（移除 \(removedCount) 首）"
                : "已与「音乐」核对，无新增或删除"
            commitIncrementalTracks(updatedTracks, for: source, note: note)
            return true
        }

        let allowedCount = Double(max(orderedLiveIDs.count, 1)) * Self.maxIncrementalFetchRatio
        guard addedIDs.count <= Self.maxIncrementalFetchCount,
              Double(addedIDs.count) <= allowedCount else {
            return false
        }

        let fetched = try await service.loadTracks(byPersistentIDs: addedIDs, in: source)
        try Task.checkCancellation()
        guard sequence == loadSequence, source == destination.source else { return true }

        var mergedByID = existingByID
        for track in fetched {
            mergedByID[track.persistentID] = track
        }
        guard addedIDs.allSatisfy({ mergedByID[$0] != nil }) else {
            return false
        }
        let mergedTracks = orderedLiveIDs.compactMap { mergedByID[$0] }
        guard mergedTracks.count == orderedLiveIDs.count else {
            return false
        }
        let note = removedCount > 0
            ? "已增量同步（新增 \(addedIDs.count) 首，移除 \(removedCount) 首）"
            : "已增量同步（新增 \(addedIDs.count) 首）"
        commitIncrementalTracks(mergedTracks, for: source, note: note)
        return true
    }

    private func commitIncrementalTracks(
        _ updatedTracks: [MusicLibraryTrack],
        for source: MusicLibrarySource,
        note: String
    ) {
        let updatedPage = CachedPage(tracks: updatedTracks, total: updatedTracks.count, next: nil)
        cache[source] = updatedPage
        if updatedTracks != tracks || totalCount != updatedTracks.count || nextOffset != nil {
            apply(updatedPage, immediateFilter: true)
        }
        syncedSourcesInSession.insert(source)
        setSyncMetadata(syncedAt: Date(), note: note)
        persistDiskCacheSnapshot()
    }

    private func collectPages(
        service: MusicLibraryBrowsing,
        source: MusicLibrarySource,
        offset initialOffset: Int,
        reset: Bool,
        sequence: Int
    ) async throws {
        var offset = initialOffset
        var accumulated = reset ? [] : tracks
        var seen = Set(accumulated.map(\.id))
        while true {
            let page = try await service.loadTracks(in: source, offset: offset, limit: Self.pageSize)
            try Task.checkCancellation()
            guard sequence == loadSequence, source == destination.source else { return }
            if let next = page.nextOffset, next <= offset { throw MusicLibraryError.contentsChanged }
            accumulated.append(contentsOf: page.tracks.filter { seen.insert($0.id).inserted })
            let cached = CachedPage(tracks: accumulated, total: page.totalCount, next: page.nextOffset)
            cache[source] = cached
            apply(cached)
            guard let next = page.nextOffset else { break }
            offset = next
        }
    }

    private func hydrate(from snapshot: MusicLibraryDiskSnapshot) {
        let managedPlaylistIDs = Set(snapshot.playlists.filter(\.isManaged).map(\.id))
        setPlaylistsState(snapshot.playlists)
        for (key, tracks) in snapshot.sources {
            guard let source = Self.source(fromKey: key) else { continue }
            if case let .playlist(id) = source, managedPlaylistIDs.contains(id) { continue }
            cache[source] = CachedPage(tracks: tracks, total: tracks.count, next: nil)
        }
        setSyncMetadata(syncedAt: snapshot.updatedAt, note: "已从本地缓存快速载入")
        if isFolder {
            apply(CachedPage(tracks: [], total: 0, next: nil), immediateFilter: true)
        } else if let page = cache[destination.source] {
            apply(page, immediateFilter: true)
        }
    }

    private static func source(fromKey key: String) -> MusicLibrarySource? {
        if key == "library" { return .library }
        let prefix = "playlist:"
        guard key.hasPrefix(prefix) else { return nil }
        let id = String(key.dropFirst(prefix.count))
        return id.isEmpty ? nil : .playlist(id: id)
    }

    func persistDiskCacheSnapshot() {
        guard let diskCache, !isTerminating else { return }
        var sources: [String: [MusicLibraryTrack]] = [:]
        for (source, page) in cache where page.next == nil {
            sources[MusicLibraryDiskSnapshot.sourceKey(for: source)] = page.tracks
        }
        let snapshot = MusicLibraryDiskSnapshot(
            schemaVersion: MusicLibraryDiskSnapshot.currentSchemaVersion,
            updatedAt: lastSyncedAt ?? Date(),
            playlists: playlists,
            sources: sources
        )
        let previous = diskPersistTask
        diskPersistTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            try? await diskCache.saveSnapshot(snapshot)
        }
    }

    func updateFavorite(_ trackRef: String, value: Bool) {
        for key in Array(cache.keys) {
            guard var page = cache[key] else { continue }
            for index in page.tracks.indices where page.tracks[index].trackRef == trackRef {
                page.tracks[index].isFavorite = value
            }
            cache[key] = page
        }
        setTrackFavoriteLocally(trackRef, value: value)
        scheduleFilter()
        persistDiskCacheSnapshot()
    }

    func invalidateFavoriteMembership(changedIn source: MusicLibrarySource) {
        refreshPlaylists()
        syncedSourcesInSession = syncedSourcesInSession.filter { key in
            if case .playlist = key { return false }
            return source == .library || key != .library
        }
        let isPlaylist = if case .playlist = destination.source { true } else { false }
        if isPlaylist || isLoading || source != .library {
            loadPage(reset: true, includePlaylists: false, mode: .incremental)
        }
    }

    func preparePlaylistRefresh(if requested: Bool) -> Int {
        if requested { playlistSequence += 1; playlistTask?.cancel() }
        return playlistSequence
    }

    func applyPlaylists(_ loadedPlaylists: [MusicLibraryPlaylist], sequence: Int) {
        guard sequence == playlistSequence else { return }
        hasSyncedPlaylistsInSession = true
        let visiblePlaylists = loadedPlaylists.filter { !$0.isManaged }
        setPlaylistsState(visiblePlaylists)
        let validPlaylistIDs = Set(visiblePlaylists.map(\.id))
        for key in Array(cache.keys) {
            if case let .playlist(id) = key, !validPlaylistIDs.contains(id) {
                cache[key] = nil
                syncedSourcesInSession.remove(key)
            }
        }
        if case let .playlist(id) = destination,
           loadedPlaylists.contains(where: { $0.id == id && $0.isManaged }) {
            select(.recent)
        }
    }

    func refreshPlaylists() {
        guard !isTerminating, let service else { return }
        playlistSequence += 1
        let sequence = playlistSequence
        playlistTask?.cancel()
        playlistTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await service.prepareMusicInBackground()
                let loadedPlaylists = try await service.loadPlaylists()
                guard let self, !self.isTerminating, !Task.isCancelled, sequence == self.playlistSequence else { return }
                self.applyPlaylists(loadedPlaylists, sequence: sequence)
                self.persistDiskCacheSnapshot()
            } catch {
                guard let self, !self.isTerminating, !Task.isCancelled, sequence == self.playlistSequence else { return }
                self.setErrorState(Self.message(for: error))
            }
        }
    }

    nonisolated static func filteredAndSorted(
        tracks: [MusicLibraryTrack],
        query: String,
        destination: MusicLibraryDestination,
        playlistSort: MusicLibraryPlaylistSort
    ) -> [MusicLibraryTrack] {
        var filtered = tracks.filter { track in
            query.isEmpty || [track.title, track.artist ?? "", track.album ?? ""]
                .contains { $0.localizedStandardContains(query) }
        }
        if destination == .recent {
            filtered.sort {
                let left = $0.dateAdded ?? .distantPast
                let right = $1.dateAdded ?? .distantPast
                return left == right ? $0.id < $1.id : left > right
            }
        } else if case .playlist = destination {
            filtered = playlistSort.applying(to: filtered)
        }
        return filtered
    }

    /// 浏览页与当前播放列表共用固定错误说明，不透传系统或脚本原始文本。
    static func message(for error: Error, playing: Bool = false) -> String {
        if let error = error as? MusicPlaybackContextError { return error.localizedDescription }
        if let error = error as? MusicLibraryError { return error.localizedDescription }
        if let error = error as? PlaybackError {
            switch error {
            case .unauthorized: return "需要允许 ShinApple 控制「音乐」App。请在系统设置的自动化权限中允许后重试。"
            case .musicNotRunning: return "暂时无法启动「音乐」App，请打开一次音乐后重试。"
            case .trackUnavailable: return "这首歌曲目前无法播放，请刷新资料库后重试。"
            default: break
            }
        }
        // 不展示执行器的原始脚本/错误内容，以免泄露资料库字段。
        return playing ? "播放未成功，请检查「音乐」App 后重试。" : "资料库暂时无法读取，请检查「音乐」App 和自动化权限后重试。"
    }
}
