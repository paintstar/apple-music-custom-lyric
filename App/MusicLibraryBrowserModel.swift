import Foundation
import ShinAppleKit

/// 官方「音乐」资料库的浏览目的地；与本机学习歌词库分开保存。
enum MusicLibraryDestination: Hashable, Sendable {
    case search, recent, artists, albums, songs
    case playlist(String)

    var source: MusicLibrarySource {
        if case let .playlist(id) = self { return .playlist(id: id) }
        return .library
    }

    var title: String {
        switch self {
        case .search: return "搜索"
        case .recent: return "最近添加"
        case .artists: return "艺人"
        case .albums: return "专辑"
        case .songs: return "歌曲"
        case .playlist: return "播放列表"
        }
    }

    var symbol: String {
        switch self {
        case .search: return "magnifyingglass"
        case .recent: return "clock"
        case .artists: return "music.mic"
        case .albums: return "square.stack"
        case .songs: return "music.note"
        case .playlist: return "music.note.list"
        }
    }
}

struct MusicLibraryGroup: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let tracks: [MusicLibraryTrack]
}

/// 首次同步自动读完分页，渐进展示；支持磁盘缓存秒开与增量增删核对；浏览、筛选和搜索不会发播放命令。
@MainActor
final class MusicLibraryBrowserModel: ObservableObject {
    @Published private(set) var playlists: [MusicLibraryPlaylist] = []
    @Published private(set) var destination: MusicLibraryDestination = .recent
    @Published private(set) var tracks: [MusicLibraryTrack] = []
    @Published private(set) var filteredTracks: [MusicLibraryTrack] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isPlayingRequest = false
    @Published private(set) var pendingPlayTrackID: String?
    /// 已确认的播放上下文变更；同一首歌换列表时也应重新读取当前列表。
    @Published private(set) var confirmedPlaybackContextVersion = 0
    /// 用户刷新资料库时，让仍挂载的缺失封面重新尝试；不跟随播放采样更新。
    @Published private(set) var artworkRequestVersion = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var playbackError: String?
    @Published private(set) var favoriteWrites: Set<String> = []
    @Published private(set) var totalCount = 0
    @Published private(set) var nextOffset: Int?
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var syncStatusNote: String?
    @Published private(set) var playlistSort = MusicLibraryPlaylistSort()
    @Published var searchText = "" { didSet { if searchText != oldValue { scheduleFilter() } } }
    @Published var selectedGroupID: String?
    /// 视图移出树（完整/紧凑播放器）后仍保留稳定行定位与选择。
    @Published var selectedTrackID: String?
    var scrollOffsetY: Double = 0
    private(set) var scrollResetSequence = 0

    let service: MusicLibraryBrowsing?
    /// 用户从资料库或歌单显式发起播放前触发（用于清除待返回例句书签等跨曲上下文）。
    var onWillBeginPlayback: (@MainActor () -> Void)?
    private let sortPreferences: MusicLibraryPlaylistSortPreferences
    var diskCache: (any MusicLibraryDiskCaching)?
    var loadTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    private var playTask: Task<Void, Never>?
    var playlistTask: Task<Void, Never>?
    var diskPersistTask: Task<Void, Never>?
    private var favoriteTasks: [String: Task<Void, Never>] = [:]
    var loadSequence = 0
    private var filterSequence = 0
    private var playSequence = 0
    var playlistSequence = 0
    var didStart = false
    var isTerminating = false
    var cache: [MusicLibrarySource: CachedPage] = [:]
    var syncedSourcesInSession: Set<MusicLibrarySource> = []
    var hasSyncedPlaylistsInSession = false
    private var latestPlaybackSnapshot = PlaybackSnapshot()
    private var pendingTimeoutReconciliation: PendingTimeoutReconciliation?

    /// 资料库分页参数，限制单次脚本和界面载入量；与曲目内容无关。
    static let pageSize = 200
    static let maxIncrementalFetchCount = 50
    static let maxIncrementalFetchRatio = 0.3

    enum SyncMode {
        case incremental
        case full
    }

    struct CachedPage {
        var tracks: [MusicLibraryTrack]
        var total: Int
        var next: Int?
    }

    init(
        service: MusicLibraryBrowsing?,
        sortDefaults: UserDefaults = .standard,
        diskCache: (any MusicLibraryDiskCaching)? = nil
    ) {
        self.service = service
        self.diskCache = diskCache
        sortPreferences = MusicLibraryPlaylistSortPreferences(defaults: sortDefaults)
    }

    deinit {
        loadTask?.cancel(); filterTask?.cancel(); playTask?.cancel(); playlistTask?.cancel()
        diskPersistTask?.cancel()
        favoriteTasks.values.forEach { $0.cancel() }
    }

    func cancelForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        loadSequence += 1; filterSequence += 1; playSequence += 1; playlistSequence += 1
        loadTask?.cancel(); filterTask?.cancel(); playTask?.cancel(); playlistTask?.cancel()
        diskPersistTask?.cancel()
        favoriteTasks.values.forEach { $0.cancel() }
        favoriteTasks.removeAll()
        isLoading = false; isPlayingRequest = false; pendingPlayTrackID = nil
        pendingTimeoutReconciliation = nil; favoriteWrites.removeAll()
    }

    func startIfNeeded() {
        guard !isTerminating, !didStart else { return }
        didStart = true
        if diskCache != nil {
            startWithDiskCacheHydration()
        } else {
            loadPage(reset: true, includePlaylists: true, mode: .full)
        }
    }

    func select(_ destination: MusicLibraryDestination) {
        guard !isTerminating, self.destination != destination else { return }
        let changedSource = self.destination.source != destination.source
        self.destination = destination
        if case let .playlist(id) = destination { playlistSort = sortPreferences.value(for: id) }
        playSequence += 1
        playTask?.cancel()
        isPlayingRequest = false
        pendingPlayTrackID = nil
        pendingTimeoutReconciliation = nil
        selectedGroupID = nil
        selectedTrackID = nil
        scrollOffsetY = 0
        scrollResetSequence += 1
        searchText = ""
        playbackError = nil
        if changedSource {
            loadSequence += 1
            loadTask?.cancel()
            isLoading = false
            errorMessage = nil
            if isFolder {
                apply(CachedPage(tracks: [], total: 0, next: nil), immediateFilter: true)
                if !hasSyncedPlaylistsInSession { refreshPlaylists() }
            } else if let page = cache[destination.source] {
                apply(page, immediateFilter: true)
                // 旧源的分页快照可能已被其他歌单替换，半页缓存必须从新快照续接。
                if page.next != nil {
                    loadPage(reset: true, includePlaylists: !hasSyncedPlaylistsInSession, mode: .full)
                } else if !syncedSourcesInSession.contains(destination.source), service != nil {
                    loadPage(reset: true, includePlaylists: !hasSyncedPlaylistsInSession, mode: .incremental)
                }
            } else {
                tracks = []
                filteredTracks = []
                totalCount = 0
                nextOffset = nil
                loadPage(reset: true, includePlaylists: !hasSyncedPlaylistsInSession, mode: .full)
            }
        } else {
            scheduleFilter()
        }
    }

    func reload() {
        guard !isTerminating else { return }
        artworkRequestVersion += 1
        hasSyncedPlaylistsInSession = false
        syncedSourcesInSession.removeAll()
        loadPage(reset: true, includePlaylists: true, mode: .full)
    }

    func play(_ track: MusicLibraryTrack) {
        beginPlayback(track, shuffleEnabled: nil, playbackStarted: nil)
    }

    func playFromStart(shuffleEnabled: Bool, playbackStarted: (@MainActor () -> Void)? = nil) {
        let currentTracks = displayedTracks
        guard !isFolder, let start = currentTracks.first else { return }
        beginPlayback(start, shuffleEnabled: shuffleEnabled, playbackStarted: playbackStarted)
    }

    /// 当「音乐」快照已进入超时目标集合的播放态时，自动清除因 -1712 确认超时遗留的黄色告警。
    func reconcilePlaybackSnapshot(_ snapshot: PlaybackSnapshot) {
        latestPlaybackSnapshot = snapshot
        guard !isTerminating, !isPlayingRequest, playbackError != nil,
              let pending = pendingTimeoutReconciliation,
              snapshot.status == .playing,
              let trackKey = snapshot.trackKey,
              pending.targetTrackKeys.contains(trackKey) else { return }
        let didAdvanceEpoch = snapshot.sessionEpoch != pending.baselineSessionEpoch
            || snapshot.trackEpoch > pending.baselineTrackEpoch
        guard !pending.requiresEpochAdvance || didAdvanceEpoch else { return }
        playbackError = nil
        pendingTimeoutReconciliation = nil
    }

    private func beginPlayback(
        _ track: MusicLibraryTrack,
        shuffleEnabled: Bool?,
        playbackStarted: (@MainActor () -> Void)?
    ) {
        guard !isTerminating, let service else { return }
        let trackRefs = displayedTracks.map(\.trackRef)
        guard !isFolder, trackRefs.contains(track.trackRef) else { return }
        if isPlayingRequest, pendingPlayTrackID == track.id, shuffleEnabled == nil {
            return
        }
        onWillBeginPlayback?()
        playSequence += 1
        let sequence = playSequence
        let source = destination.source
        let baseline = latestPlaybackSnapshot
        let targetTrackKeys: Set<String> = shuffleEnabled == true ? Set(trackRefs) : [track.trackRef]
        let requiresEpochAdvance = shuffleEnabled == true
            || (baseline.trackKey == track.trackRef && baseline.status == .playing)
        let timeoutReconciliation = PendingTimeoutReconciliation(
            targetTrackKeys: targetTrackKeys,
            requiresEpochAdvance: requiresEpochAdvance,
            baselineSessionEpoch: baseline.sessionEpoch,
            baselineTrackEpoch: baseline.trackEpoch
        )
        playTask?.cancel()
        playbackError = nil
        pendingTimeoutReconciliation = nil
        isPlayingRequest = true
        pendingPlayTrackID = shuffleEnabled == nil ? track.id : nil
        playTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await service.prepareMusicInBackground()
                try Task.checkCancellation()
                if shuffleEnabled == true {
                    try await service.shuffleTracks(trackRefs, in: source)
                } else {
                    try await service.playTracks(trackRefs, startingAt: track.trackRef,
                                                 in: source, shuffleEnabled: shuffleEnabled)
                }
                try Task.checkCancellation()
                guard let self, sequence == self.playSequence else { return }
                self.isPlayingRequest = false
                self.pendingPlayTrackID = nil
                self.pendingTimeoutReconciliation = nil
                self.confirmedPlaybackContextVersion += 1
                playbackStarted?()
            } catch {
                guard let self, sequence == self.playSequence else { return }
                self.isPlayingRequest = false
                self.pendingPlayTrackID = nil
                if !(error is CancellationError) {
                    self.playbackError = Self.message(for: error, playing: true)
                    if (error as? MusicPlaybackContextError)?.appleEventCode == -1712 {
                        self.pendingTimeoutReconciliation = timeoutReconciliation
                    } else {
                        self.pendingTimeoutReconciliation = nil
                    }
                }
            }
        }
    }

    func setFavorite(_ track: MusicLibraryTrack, value: Bool) {
        guard !isTerminating, let service, !favoriteWrites.contains(track.trackRef) else { return }
        let trackRef = track.trackRef
        let source = destination.source
        favoriteWrites.insert(trackRef)
        playbackError = nil
        pendingTimeoutReconciliation = nil
        favoriteTasks[trackRef] = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let confirmed = try await service.setFavorite(trackRef, value: value, in: source)
                guard let self, !self.isTerminating, !Task.isCancelled else { return }
                self.updateFavorite(trackRef, value: confirmed)
                self.favoriteWrites.remove(trackRef)
                self.favoriteTasks[trackRef] = nil
                // Music 管理喜爱及智能歌单的成员，不能用本地标记推算或沿用旧成员缓存。
                self.invalidateFavoriteMembership(changedIn: source)
                if confirmed != value, self.tracks.contains(where: { $0.trackRef == trackRef }) {
                    self.pendingTimeoutReconciliation = nil
                    self.playbackError = "喜爱标记未保存，请刷新资料库后重试。"
                }
            } catch {
                guard let self, !self.isTerminating, !Task.isCancelled else { return }
                self.favoriteWrites.remove(trackRef)
                self.favoriteTasks[trackRef] = nil
                if self.tracks.contains(where: { $0.trackRef == trackRef }) {
                    self.pendingTimeoutReconciliation = nil
                    self.playbackError = "喜爱标记未保存，请刷新资料库后重试。"
                }
            }
        }
    }

    func apply(_ page: CachedPage, immediateFilter: Bool = false) {
        tracks = page.tracks
        totalCount = page.total
        nextOffset = page.next
        if immediateFilter {
            filterSequence += 1
            filterTask?.cancel()
            filteredTracks = Self.filteredAndSorted(
                tracks: page.tracks,
                query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
                destination: destination,
                playlistSort: playlistSort
            )
        } else {
            scheduleFilter()
        }
    }

    func scheduleFilter() {
        guard !isTerminating else { return }
        filterSequence += 1
        let sequence = filterSequence
        let tracks = tracks
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = destination
        let playlistSort = playlistSort
        filterTask?.cancel()
        filterTask = Task { [weak self] in
            // 快速分页和连续输入合并为一次过滤，避免每一页都重排整个资料库。
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                Self.filteredAndSorted(tracks: tracks, query: query, destination: destination, playlistSort: playlistSort)
            }.value
            guard let self, !Task.isCancelled, sequence == self.filterSequence else { return }
            self.filteredTracks = result
        }
    }

    // MARK: - 供 CacheSync 扩展使用的内部受控状态写入入口

    func setLoadingState(_ loading: Bool) { isLoading = loading }
    func setErrorState(_ message: String?) { errorMessage = message }
    func setPlaylistsState(_ list: [MusicLibraryPlaylist]) {
        playlists = list.filter { !$0.isManaged }
    }
    func setSyncMetadata(syncedAt: Date?, note: String?) {
        lastSyncedAt = syncedAt
        syncStatusNote = note
    }
    func setTrackFavoriteLocally(_ trackRef: String, value: Bool) {
        for index in tracks.indices where tracks[index].trackRef == trackRef {
            tracks[index].isFavorite = value
        }
    }
    func resetDisplayStateForCacheClear() {
        tracks = []
        filteredTracks = []
        totalCount = 0
        nextOffset = nil
        lastSyncedAt = nil
        syncStatusNote = nil
        errorMessage = nil
        artworkRequestVersion += 1
    }
}

extension MusicLibraryBrowserModel {
    struct PendingTimeoutReconciliation: Equatable {
        let targetTrackKeys: Set<String>
        let requiresEpochAdvance: Bool
        let baselineSessionEpoch: Int
        let baselineTrackEpoch: Int
    }

    var title: String {
        if let group = selectedGroup { return group.title }
        if case let .playlist(id) = destination {
            return playlists.first { $0.id == id }?.name ?? "播放列表"
        }
        return destination.title
    }

    var selectedGroup: MusicLibraryGroup? { grouped(tracks).first { $0.id == selectedGroupID } }
    var displayedTracks: [MusicLibraryTrack] {
        guard let selectedGroup else { return filteredTracks }
        let ids = Set(selectedGroup.tracks.map(\.id))
        return filteredTracks.filter { ids.contains($0.id) }
    }
    var hasMore: Bool { nextOffset != nil }
    var isAvailable: Bool { service != nil }
    var isPartial: Bool { tracks.count < totalCount }
    var isFolder: Bool {
        guard case let .playlist(id) = destination else { return false }
        return playlists.first { $0.id == id }?.isFolder == true
    }
    var childPlaylists: [MusicLibraryPlaylist] {
        guard case let .playlist(id) = destination else { return [] }
        return playlists.filter { $0.parentID == id }
    }
    var groups: [MusicLibraryGroup] { grouped(filteredTracks) }
    var browsingService: MusicLibraryBrowsing? { service }

    private func grouped(_ items: [MusicLibraryTrack]) -> [MusicLibraryGroup] {
        guard destination == .artists || destination == .albums else { return [] }
        let byArtist = destination == .artists
        let grouped = Dictionary(grouping: items) { track in
            if byArtist { return track.artist?.nonemptyLibraryText ?? "未知艺人" }
            let albumArtist = track.albumArtist?.nonemptyLibraryText ?? track.artist ?? ""
            return (track.album?.nonemptyLibraryText ?? "未知专辑") + "\u{1f}" + albumArtist
        }
        return grouped.map { key, values in
            MusicLibraryGroup(
                id: key,
                title: byArtist ? key : values.first?.album?.nonemptyLibraryText ?? "未知专辑",
                subtitle: byArtist ? "\(values.count) 首歌曲"
                    : values.first?.albumArtist?.nonemptyLibraryText ?? values.first?.artist?.nonemptyLibraryText ?? "未知艺人",
                tracks: values
            )
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// 外部导入新音频曲目后，保留资料库缓存并标记待核对；当前浏览库页时立即走轻量增量同步。
    func refreshAfterLibraryImport() {
        guard !isTerminating else { return }
        syncedSourcesInSession.remove(.library)
        if destination.source == .library {
            didStart = true
            loadPage(reset: true, includePlaylists: !hasSyncedPlaylistsInSession, mode: .incremental)
        }
    }

    func setPlaylistSort(_ sort: MusicLibraryPlaylistSort) {
        guard !isTerminating, case let .playlist(id) = destination, sort != playlistSort else { return }
        playlistSort = sort
        sortPreferences.save(sort, for: id)
        scheduleFilter()
    }

    func selectGroup(_ id: String?) {
        selectedGroupID = id; selectedTrackID = nil; scrollOffsetY = 0; scrollResetSequence += 1
    }

    func loadMore() {
        guard nextOffset != nil, !isLoading else { return }
        loadPage(reset: true, includePlaylists: false, mode: .full)
    }

    func waitForTrackRows() async { await loadTask?.value; await filterTask?.value }
    func waitForDiskPersistence() async { await diskPersistTask?.value }

    func artworkData(for trackRef: String, in source: MusicLibrarySource? = nil) async -> Data? {
        guard !isTerminating, !Task.isCancelled, let service else { return nil }
        let data = try? await service.artworkData(for: trackRef, in: source ?? destination.source)
        guard !isTerminating, !Task.isCancelled else { return nil }
        return data
    }
}

private extension String {
    var nonemptyLibraryText: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
