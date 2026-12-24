import Foundation

struct MockLyricsRejection: Sendable {
    var cloudStatus: MusicTrackCloudStatus
    var detail: String
}

struct MockLibraryState: Sendable {
    var favorites: [String: Bool] = [:]
    var playbackContext: [MusicLibraryTrack] = []
    var pinnedManagedPlaylistID: String?
    var importedTracks: [MusicLibraryTrack] = []
    var customLyricsByPersistentID: [String: String] = [:]
    var cloudStatusByPersistentID: [String: MusicTrackCloudStatus] = [:]
    var lyricsRejectionsByPersistentID: [String: MockLyricsRejection] = [:]
}

/// 原创虚构资料库，仅供 Mock 模式；不读取用户歌曲或任何网络服务。
public enum MockMusicLibrary {
    /// 原创 Mock 歌单的固定协议身份，与真实 Music 资料库无关。
    static let playbackContextID = "C000000000000001"
    public static let tracks: [MusicLibraryTrack] = [
        MusicLibraryTrack(persistentID: "A000000000000001", title: "窗边的纸船", artist: "演示歌手甲", album: "晴日手记",
                          durationMs: 180_000, isFavorite: true, dateAdded: Date(timeIntervalSince1970: 1_700_000_003)),
        MusicLibraryTrack(persistentID: "A000000000000002", title: "雨后的长街", artist: "演示歌手甲", album: "晴日手记",
                          durationMs: 210_000, isFavorite: false, dateAdded: Date(timeIntervalSince1970: 1_700_000_002)),
        MusicLibraryTrack(persistentID: "A000000000000003", title: "夜色里的车站", artist: "演示歌手乙", album: "沿途微光",
                          durationMs: 195_000, isFavorite: true, dateAdded: Date(timeIntervalSince1970: 1_700_000_001)),
        MusicLibraryTrack(persistentID: "A000000000000004", title: "青い窓の約束", artist: "演示歌手乙", album: "沿途微光",
                          durationMs: 165_000, isFavorite: false, dateAdded: Date(timeIntervalSince1970: 1_700_000_000))
    ]

    public static let playlists: [MusicLibraryPlaylist] = [
        MusicLibraryPlaylist(id: "B000000000000005", name: "喜爱歌曲", isSmart: true),
        MusicLibraryPlaylist(id: "B000000000000001", name: "学习歌单", isFolder: true),
        MusicLibraryPlaylist(id: "B000000000000002", name: "每日轻听", parentID: "B000000000000001"),
        MusicLibraryPlaylist(id: "B000000000000003", name: "夜晚练习"),
        MusicLibraryPlaylist(id: "B000000000000004", name: "空白歌单")
    ]

    static func tracks(in source: MusicLibrarySource) throws -> [MusicLibraryTrack] {
        switch source {
        case .library: return tracks
        case .playlist(id: "B000000000000001"): return []
        case .playlist(id: "B000000000000002"): return [tracks[0], tracks[1], tracks[3]]
        case .playlist(id: "B000000000000003"): return [tracks[2], tracks[3]]
        case .playlist(id: "B000000000000004"): return []
        case .playlist: throw MusicLibraryError.sourceUnavailable
        }
    }
}

extension MockPlaybackController: MusicLibraryBrowsing {
    public func prepareMusicInBackground() async throws {
        try Task.checkCancellation()
    }

    public func loadPlaylists() async throws -> [MusicLibraryPlaylist] {
        try Task.checkCancellation()
        let context = mockLibraryState.withLock { $0.playbackContext }
        return MockMusicLibrary.playlists + (context.isEmpty ? [] : [
            MusicLibraryPlaylist(id: MockMusicLibrary.playbackContextID, name: "ShinApple · 当前播放", isManaged: true)
        ])
    }

    public func currentPlaybackSource() async throws -> MusicLibrarySource? {
        try Task.checkCancellation()
        return mockPlaybackSource()
    }

    public func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        try Task.checkCancellation()
        guard offset >= 0, (1...500).contains(limit) else { throw MusicLibraryError.invalidRequest }
        let tracks = try resolvedLibraryTracks(in: source)
        let start = min(offset, tracks.count)
        let end = start + min(limit, tracks.count - start)
        return MusicLibraryTrackPage(tracks: Array(tracks[start..<end]), totalCount: tracks.count,
                                     nextOffset: end < tracks.count ? end : nil)
    }

    public func loadTrackPersistentIDs(in source: MusicLibrarySource) async throws -> [String]? {
        try Task.checkCancellation()
        return try libraryTracks(in: source).map(\.persistentID)
    }

    public func loadTracks(
        byPersistentIDs persistentIDs: [String],
        in source: MusicLibrarySource
    ) async throws -> [MusicLibraryTrack] {
        try Task.checkCancellation()
        guard persistentIDs.allSatisfy(SongBinding.isValidPersistentID) else {
            throw MusicLibraryError.invalidRequest
        }
        let tracks = try resolvedLibraryTracks(in: source)
        guard !persistentIDs.isEmpty else { return [] }
        let requested = Set(persistentIDs.map { $0.uppercased() })
        return tracks.filter { requested.contains($0.persistentID.uppercased()) }
    }

    public func clearManagedPlaybackPlaylists() async throws -> MusicManagedPlaylistCleanupSummary {
        try Task.checkCancellation()
        let managedSource = MusicLibrarySource.playlist(id: MockMusicLibrary.playbackContextID)
        let status = snapshot().status
        let isManagedContextPlaying = mockPlaybackSource() == managedSource
            && (status == .playing || status == .paused || status == .buffering
                || status == .loading || status == .seeking)
        return mockLibraryState.withLock { state in
            guard !state.playbackContext.isEmpty else {
                return MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0)
            }
            let isPinned = state.pinnedManagedPlaylistID?.caseInsensitiveCompare(
                MockMusicLibrary.playbackContextID
            ) == .orderedSame
            if isManagedContextPlaying || isPinned {
                return MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 1)
            }
            state.playbackContext = []
            return MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 0)
        }
    }

    public func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {
        try Task.checkCancellation()
        let tracks = try libraryTracks(in: source)
        guard let index = tracks.firstIndex(where: { $0.trackRef == trackRef }) else {
            throw MusicLibraryError.sourceUnavailable
        }
        setMockQueue(tracks.map { track in
            MockTrack(identity: CatalogIdentity(storefront: "mock", catalogSongId: track.persistentID),
                      title: track.title, artist: track.artist, durationMs: track.durationMs, trackRef: track.trackRef)
        }, startAt: index, librarySource: source)
    }

    public func playTracks(_ trackRefs: [String], startingAt trackRef: String, in source: MusicLibrarySource,
                           shuffleEnabled: Bool?) async throws {
        try Task.checkCancellation()
        guard !trackRefs.isEmpty, Set(trackRefs).count == trackRefs.count,
              trackRefs.contains(trackRef) else { throw MusicLibraryError.invalidRequest }
        let available = try libraryTracks(in: source)
        let lookup = Dictionary(uniqueKeysWithValues: available.map { ($0.trackRef, $0) })
        let tracks = try trackRefs.map { ref in
            guard let track = lookup[ref] else { throw MusicLibraryError.sourceUnavailable }
            return track
        }
        mockLibraryState.withLock { $0.playbackContext = tracks }
        try await playTrack(trackRef, in: .playlist(id: MockMusicLibrary.playbackContextID))
        if let shuffleEnabled { _ = try await setShuffleEnabled(shuffleEnabled) }
    }

    public func shuffleTracks(_ trackRefs: [String], in source: MusicLibrarySource) async throws {
        try Task.checkCancellation()
        guard !trackRefs.isEmpty, Set(trackRefs).count == trackRefs.count else { throw MusicLibraryError.invalidRequest }
        let available = try libraryTracks(in: source)
        if case .playlist = source, source != .playlist(id: MockMusicLibrary.playbackContextID),
           available.count == trackRefs.count, Set(available.map(\.trackRef)) == Set(trackRefs) {
            guard let first = available.randomElement() else { throw MusicLibraryError.invalidRequest }
            try await playTrack(first.trackRef, in: source)
            _ = try await setShuffleEnabled(true)
        } else {
            try await playTracks(trackRefs, startingAt: trackRefs.randomElement()!, in: source, shuffleEnabled: true)
        }
    }

    private func resolvedLibraryTracks(in source: MusicLibrarySource) throws -> [MusicLibraryTrack] {
        let overrides = mockLibraryState.withLock { $0.favorites }
        return try libraryTracks(in: source).map { track in
            var copy = track
            copy.isFavorite = overrides[track.trackRef] ?? track.isFavorite
            return copy
        }
    }

    private func libraryTracks(in source: MusicLibrarySource) throws -> [MusicLibraryTrack] {
        if source == .playlist(id: "B000000000000005") {
            let (imported, overrides) = mockLibraryState.withLock { ($0.importedTracks, $0.favorites) }
            return (MockMusicLibrary.tracks + imported).filter { (overrides[$0.trackRef] ?? $0.isFavorite) == true }
        }
        if source == .playlist(id: MockMusicLibrary.playbackContextID) {
            return mockLibraryState.withLock { $0.playbackContext }
        }
        if source == .library {
            return MockMusicLibrary.tracks + mockLibraryState.withLock { $0.importedTracks }
        }
        return try MockMusicLibrary.tracks(in: source)
    }

    public func playTrackRef(_ trackRef: String) async throws {
        do {
            try await playTrack(trackRef, in: .library)
        } catch MusicLibraryError.sourceUnavailable {
            throw PlaybackError.trackUnavailable
        }
    }

    public func setFavorite(_ trackRef: String, value: Bool) async throws -> Bool {
        try await setFavorite(trackRef, value: value, in: .library)
    }

    public func setFavorite(_ trackRef: String, value: Bool, in source: MusicLibrarySource) async throws -> Bool {
        try Task.checkCancellation()
        guard try libraryTracks(in: source).contains(where: { $0.trackRef == trackRef }) else {
            throw MusicLibraryError.sourceUnavailable
        }
        mockLibraryState.withLock { $0.favorites[trackRef] = value }
        return value
    }

    public func importAudioFile(at fileURL: URL) async throws -> MusicLibraryImportedTrack {
        try Task.checkCancellation()
        let standardizedURL = fileURL.standardizedFileURL
        guard standardizedURL.isFileURL,
              FileManager.default.fileExists(atPath: standardizedURL.path) else {
            throw MusicLibraryError.invalidRequest
        }
        let rawTitle = standardizedURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "导入曲目" : rawTitle
        let track = mockLibraryState.withLock { state -> MusicLibraryTrack in
            let nextIndex = state.importedTracks.count + 1
            let persistentID = nextIndex <= 0xFFF
                ? String(format: "A000000000001%03X", nextIndex)
                : String(format: "A0000001%08X", nextIndex)
            let item = MusicLibraryTrack(
                persistentID: persistentID,
                title: title,
                durationMs: 180_000,
                isFavorite: false,
                dateAdded: Date()
            )
            state.importedTracks.append(item)
            return item
        }
        return MusicLibraryImportedTrack(track: track, resolvedFileURL: standardizedURL)
    }

    /// 供测试预设已有自定义歌词或读取写入结果（按大写 persistent ID 索引）。
    public var mockCustomLyricsByPersistentID: [String: String] {
        get { mockLibraryState.withLock { $0.customLyricsByPersistentID } }
        set {
            mockLibraryState.withLock { state in
                let previous = state.customLyricsByPersistentID
                var normalized: [String: String] = [:]
                normalized.reserveCapacity(newValue.count)
                for (key, value) in newValue where key == key.uppercased() {
                    normalized[key] = value
                }
                for (key, value) in newValue where key != key.uppercased() {
                    let upper = key.uppercased()
                    if normalized[upper] == nil || normalized[upper] == previous[upper] {
                        normalized[upper] = value
                    }
                }
                state.customLyricsByPersistentID = normalized
            }
        }
    }

    /// 测试配置钩子：为指定曲目模拟「音乐」拒绝写入自定义歌词（如订阅曲目）。
    public func setMockLyricsWriteRejection(
        forPersistentID persistentID: String,
        cloudStatus: MusicTrackCloudStatus = .subscription,
        detail: String = "「音乐」未保留写入的自定义歌词（该曲目可能受 Apple Music 订阅/曲库歌词策略限制）"
    ) {
        let normalizedID = persistentID.uppercased()
        mockLibraryState.withLock { state in
            state.lyricsRejectionsByPersistentID[normalizedID] = MockLyricsRejection(
                cloudStatus: cloudStatus,
                detail: detail
            )
        }
    }

    /// 清除指定曲目的拒绝写入模拟配置。
    public func clearMockLyricsWriteRejection(forPersistentID persistentID: String) {
        let normalizedID = persistentID.uppercased()
        mockLibraryState.withLock { state in
            _ = state.lyricsRejectionsByPersistentID.removeValue(forKey: normalizedID)
        }
    }

    /// 测试配置钩子：自定义指定曲目的模拟 iCloud 状态（默认 `.uploaded`）。
    public func setMockCloudStatus(_ cloudStatus: MusicTrackCloudStatus, forPersistentID persistentID: String) {
        let normalizedID = persistentID.uppercased()
        mockLibraryState.withLock { state in
            state.cloudStatusByPersistentID[normalizedID] = cloudStatus
        }
    }

    public func writeCustomLyrics(
        _ lyricsText: String,
        for trackRef: String,
        overwriteExisting: Bool
    ) async throws -> MusicLyricsWriteOutcome {
        try Task.checkCancellation()
        guard let persistentID = SongBinding.parsePersistentID(from: trackRef),
              lyricsText.utf8.count <= Self.maxMockLyricsUTF8Bytes,
              !lyricsText.unicodeScalars.contains(where: { $0.value == 0 }),
              !Self.normalizeMockLyrics(lyricsText).isEmpty else {
            throw MusicLibraryError.invalidRequest
        }
        let normalizedID = persistentID.uppercased()
        return mockLibraryState.withLock { state -> MusicLyricsWriteOutcome in
            let allTracks = MockMusicLibrary.tracks + state.importedTracks
            guard allTracks.contains(where: { $0.persistentID.uppercased() == normalizedID }) else {
                return MusicLyricsWriteOutcome(persistentID: persistentID, status: .trackNotInLibrary)
            }
            let rejection = state.lyricsRejectionsByPersistentID[normalizedID]
            let cloudStatus = rejection?.cloudStatus ?? state.cloudStatusByPersistentID[normalizedID] ?? .uploaded
            let existing = state.customLyricsByPersistentID[normalizedID] ?? ""
            let normalizedExisting = Self.normalizeMockLyrics(existing)
            if !overwriteExisting, !normalizedExisting.isEmpty {
                if normalizedExisting == Self.normalizeMockLyrics(lyricsText) {
                    return MusicLyricsWriteOutcome(
                        persistentID: persistentID,
                        status: .alreadyUpToDate(cloudStatus: cloudStatus)
                    )
                }
                return MusicLyricsWriteOutcome(
                    persistentID: persistentID,
                    status: .skippedExistingLyrics(
                        existingPreview: Self.previewMockLyrics(existing),
                        cloudStatus: cloudStatus
                    )
                )
            }
            if let rejection {
                return MusicLyricsWriteOutcome(
                    persistentID: persistentID,
                    status: .rejectedByMusic(cloudStatus: rejection.cloudStatus, detail: rejection.detail)
                )
            }
            if !overwriteExisting, cloudStatus.mayHaveAppleOfficialLyrics {
                return MusicLyricsWriteOutcome(
                    persistentID: persistentID,
                    status: .skippedPotentialAppleLyrics(cloudStatus: cloudStatus)
                )
            }
            state.customLyricsByPersistentID[normalizedID] = lyricsText
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .written(cloudStatus: cloudStatus)
            )
        }
    }

    private static let maxMockLyricsUTF8Bytes = 256 * 1_024

    private static func normalizeMockLyrics(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func previewMockLyrics(_ text: String, maxLength: Int = 120) -> String {
        let normalized = normalizeMockLyrics(text)
        guard normalized.count > maxLength else { return normalized }
        return String(normalized.prefix(maxLength)) + "…"
    }
}

extension MockPlaybackController {
    public func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext? {
        try Task.checkCancellation()
        let current = snapshot()
        let priorStatus: VocabularyPlaybackReturnContext.PriorStatus
        switch current.status {
        case .playing:
            priorStatus = .playing
        case .paused:
            priorStatus = .paused
        default:
            return nil
        }
        guard let trackKey = current.trackKey, let source = mockPlaybackSource() else { return nil }
        let options = try await readOptions()
        return VocabularyPlaybackReturnContext(
            trackKey: trackKey,
            trackTitle: current.title,
            artist: current.artist,
            positionMs: max(0, current.positionMs ?? 0),
            durationMs: current.durationMs,
            priorStatus: priorStatus,
            source: source,
            isManagedSource: source == .playlist(id: MockMusicLibrary.playbackContextID),
            shuffleEnabled: options.shuffleEnabled,
            repeatMode: options.repeatMode
        )
    }

    public func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool {
        try Task.checkCancellation()
        let tracks: [MusicLibraryTrack]
        do {
            tracks = try libraryTracks(in: context.source)
        } catch MusicLibraryError.sourceUnavailable {
            return false
        }
        guard let index = tracks.firstIndex(where: { $0.trackRef == context.trackKey }) else { return false }
        setMockQueue(tracks.map { track in
            MockTrack(
                identity: CatalogIdentity(storefront: "mock", catalogSongId: track.persistentID),
                title: track.title, artist: track.artist, durationMs: track.durationMs, trackRef: track.trackRef
            )
        }, startAt: index, librarySource: context.source)
        try await seek(positionMs: context.clampedRestorePositionMs)
        if let shuffleEnabled = context.shuffleEnabled { _ = try await setShuffleEnabled(shuffleEnabled) }
        if let repeatMode = context.repeatMode { _ = try await setRepeatMode(repeatMode) }
        if context.priorStatus == .paused { try await pause() }
        return true
    }

    public func setPinnedManagedPlaylistID(_ playlistID: String?) {
        mockLibraryState.withLock { state in
            state.pinnedManagedPlaylistID = playlistID
        }
    }
}
