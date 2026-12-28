import Foundation
import Testing
@testable import ShinAppleKit

struct MusicLibraryTests {
    @Test("随机完整原歌单保留来源，随机筛选集合隔离且下一首仍属于当前集合")
    func shuffleSourceAndFilteredContext() async throws {
        let player = MockPlaybackController()
        let source = MusicLibrarySource.playlist(id: "B000000000000002")
        let original = try await player.loadTracks(in: source, offset: 0, limit: 200).tracks
        try await player.shuffleTracks(original.map(\.trackRef), in: source)
        #expect(try await player.currentPlaybackSource() == source)
        #expect(try await player.loadTracks(in: source, offset: 0, limit: 200).tracks == original)
        #expect(try await player.readOptions().shuffleEnabled == true)
        let refs = [original[0].trackRef]
        try await player.shuffleTracks(refs, in: source)
        let filteredSource = try #require(try await player.currentPlaybackSource())
        #expect(filteredSource != source)
        #expect(try await player.loadTracks(in: filteredSource, offset: 0, limit: 200).tracks.map(\.trackRef) == refs)
        try await player.next()
        #expect(refs.contains(player.snapshot().trackRef ?? ""))
        #expect(try await player.loadTracks(in: source, offset: 0, limit: 200).tracks == original)
    }

    @Test("可见喜爱列表建立真实上下文，下一首/上一首和结束续播都不扩展到全库")
    func filteredPlaybackContext() async throws {
        let player = MockPlaybackController()
        let nativeSource = MusicLibrarySource.playlist(id: "B000000000000005")
        let favorites = try await player.loadTracks(in: nativeSource, offset: 0, limit: 200).tracks
        let refs = favorites.map(\.trackRef)
        try await player.playTracks(refs, startingAt: refs[0], in: nativeSource, shuffleEnabled: true)
        let source = try #require(try await player.currentPlaybackSource())
        #expect(source != .library)
        #expect(try await player.readOptions().shuffleEnabled == true)
        #expect(try await player.loadTracks(in: source, offset: 0, limit: 200).tracks == favorites)
        try await player.next()
        #expect(player.snapshot().trackRef == refs[1])
        try await player.previous()
        #expect(player.snapshot().trackRef == refs[0])
        player.advanceTime(byMs: favorites[0].durationMs!)
        #expect(player.snapshot().trackRef == refs[1])
        player.advanceTime(byMs: favorites[1].durationMs!)
        #expect(player.snapshot().status == .ended)
        #expect(player.snapshot().trackRef == refs[1])
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await player.playTracks([refs[0], refs[0]], startingAt: refs[0], in: .library, shuffleEnabled: false)
        }
        #expect(try await player.loadTracks(in: source, offset: 0, limit: 200).tracks == favorites)
    }

    @Test("Mock 资料库分页不漏曲目，非法分页拒绝，空歌单可区分")
    func pagesAndEmptyPlaylist() async throws {
        let player = MockPlaybackController()
        try await player.prepareMusicInBackground()
        let first = try await player.loadTracks(in: .library, offset: 0, limit: 2)
        let second = try await player.loadTracks(in: .library, offset: first.nextOffset!, limit: 2)
        #expect(first.tracks + second.tracks == MockMusicLibrary.tracks)
        #expect(first.totalCount == 4 && second.nextOffset == nil)
        let empty = try await player.loadTracks(in: .playlist(id: "B000000000000004"), offset: 0, limit: 200)
        #expect(empty.tracks.isEmpty && empty.totalCount == 0 && empty.nextOffset == nil)
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await player.loadTracks(in: .library, offset: -1, limit: 200)
        }
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await player.loadTracks(in: .library, offset: 0, limit: Int.max)
        }
    }

    @Test("Mock 点歌保留原歌单上下文与脚本身份，下一首不会跳到资料库顺序")
    func playbackUsesPlaylistContext() async throws {
        let player = MockPlaybackController()
        let source = MusicLibrarySource.playlist(id: "B000000000000002")
        #expect(try await player.currentPlaybackSource() == nil)
        try await player.playTrack(MockMusicLibrary.tracks[1].trackRef, in: source)
        #expect(try await player.currentPlaybackSource() == source)
        #expect(player.snapshot().trackRef == MockMusicLibrary.tracks[1].trackRef)
        try await player.next()
        #expect(try await player.currentPlaybackSource() == source)
        #expect(player.snapshot().trackRef == MockMusicLibrary.tracks[3].trackRef)
        try await player.previous()
        #expect(player.snapshot().trackRef == MockMusicLibrary.tracks[1].trackRef)
        #expect(try await player.currentPlaybackSource() == source)
        await #expect(throws: MusicLibraryError.sourceUnavailable) {
            try await player.playTrack(MockMusicLibrary.tracks[2].trackRef, in: source)
        }
        #expect(player.snapshot().trackRef == MockMusicLibrary.tracks[1].trackRef)
        #expect(try await player.currentPlaybackSource() == source)
        player.setMockQueue([])
        #expect(try await player.currentPlaybackSource() == nil)
    }

    @Test("Mock 喜爱修改只影响指定曲目，刷新后保留；封面缺失不假造")
    func favoriteAndArtwork() async throws {
        let player = MockPlaybackController()
        let target = MockMusicLibrary.tracks[0].trackRef
        #expect(try await player.setFavorite(target, value: false) == false)
        let page = try await player.loadTracks(in: .library, offset: 0, limit: 200)
        #expect(page.tracks[0].isFavorite == false)
        #expect(page.tracks[2].isFavorite == true)
        let source = MusicLibrarySource.playlist(id: "B000000000000005")
        let favorites = try await player.loadTracks(in: source, offset: 0, limit: 200).tracks
        #expect(favorites.map(\.trackRef) == [MockMusicLibrary.tracks[2].trackRef])
        #expect(try await player.setFavorite(favorites[0].trackRef, value: false, in: source) == false)
        #expect(try await player.loadTracks(in: source, offset: 0, limit: 200).tracks.isEmpty)
        #expect(try await player.artworkData(for: target) == nil)
        await #expect(throws: MusicLibraryError.sourceUnavailable) {
            try await player.setFavorite("untrusted-input", value: true)
        }
    }

    @Test("SongBinding.parsePersistentID、自定义歌词同步模型与协议默认实现")
    func lyricsSyncModelsAndPersistentIDParsing() async throws {
        #expect(SongBinding.parsePersistentID(from: "music-script:persistent:A000000000000001") == "A000000000000001")
        #expect(SongBinding.parsePersistentID(from: "apple-music:catalog:cn:12345") == nil)
        #expect(SongBinding.parsePersistentID(from: "music-script:persistent:not-hex") == nil)
        #expect(SongBinding.parsePersistentID(from: "") == nil)

        #expect(AppleMusicLyricsFormat.allCases.map(\.displayName) == ["仅原文", "原文 + 译文", "原文 + 注音 + 译文"])
        #expect(AppleMusicLyricsFormat.originalOnly.id == AppleMusicLyricsFormat.originalOnly.rawValue)
        #expect(MusicTrackCloudStatus.uploaded.displayName == "已上传")
        #expect(MusicTrackCloudStatus.subscription.displayName == "Apple Music 订阅")
        #expect(MusicTrackCloudStatus.notUploaded.displayName == "未上传本地文件")
        #expect(!MusicTrackCloudStatus.uploaded.mayHaveAppleOfficialLyrics)
        #expect(!MusicTrackCloudStatus.notUploaded.mayHaveAppleOfficialLyrics)
        #expect(!MusicTrackCloudStatus.ineligible.mayHaveAppleOfficialLyrics)
        #expect(MusicTrackCloudStatus.subscription.mayHaveAppleOfficialLyrics)
        #expect(MusicTrackCloudStatus.matched.mayHaveAppleOfficialLyrics)
        #expect(MusicTrackCloudStatus.purchased.mayHaveAppleOfficialLyrics)
        #expect(MusicTrackCloudStatus.unknown.mayHaveAppleOfficialLyrics)

        let stub = UnsupportedMusicLibraryStub()
        await #expect(throws: MusicLibraryError.unsupported) {
            try await stub.writeCustomLyrics("测试歌词", for: MockMusicLibrary.tracks[0].trackRef, overwriteExisting: false)
        }
    }

    @Test("MockPlaybackController 写入自定义歌词校验空白/NUL、大小写不敏感匹配与防覆盖 Apple 官方歌词保护")
    func mockWriteCustomLyricsValidationAndCaseInsensitivity() async throws {
        let player = MockPlaybackController()
        let track = MockMusicLibrary.tracks[0]
        for invalid in ["", "  \r\n\t ", "\0", "窗边\0纸船"] {
            await #expect(throws: MusicLibraryError.invalidRequest) {
                try await player.writeCustomLyrics(invalid, for: track.trackRef, overwriteExisting: false)
            }
        }
        // 纯本地 / 自传曲目无实质自定义歌词时可直接写入（含大小写不敏感匹配与纯空白旧歌词）
        let lowerPID = track.persistentID.lowercased()
        let lowerRef = SongBinding.trackKey(persistentID: lowerPID)
        for safeStatus in [MusicTrackCloudStatus.uploaded, .notUploaded, .ineligible] {
            player.setMockCloudStatus(safeStatus, forPersistentID: lowerPID)
            player.mockCustomLyricsByPersistentID[lowerPID] = " \r\n\t "
            let written = try await player.writeCustomLyrics("晴日纸船", for: lowerRef, overwriteExisting: false)
            #expect(written == MusicLyricsWriteOutcome(persistentID: lowerPID, status: .written(cloudStatus: safeStatus)))
            #expect(player.mockCustomLyricsByPersistentID[track.persistentID] == "晴日纸船")
        }

        // Apple Music 订阅 / 匹配 / 已购 / 未知云状态曲目在未确认覆盖时绝不静默写入，确认后可正常写入
        let protectedTrack = MockMusicLibrary.tracks[2]
        for guardedStatus in [MusicTrackCloudStatus.purchased, .subscription, .matched, .unknown] {
            player.setMockCloudStatus(guardedStatus, forPersistentID: protectedTrack.persistentID)
            player.mockCustomLyricsByPersistentID[protectedTrack.persistentID] = " \r\n "
            let skipped = try await player.writeCustomLyrics(
                "夜色车站",
                for: protectedTrack.trackRef,
                overwriteExisting: false
            )
            #expect(skipped == MusicLyricsWriteOutcome(
                persistentID: protectedTrack.persistentID,
                status: .skippedPotentialAppleLyrics(cloudStatus: guardedStatus)
            ))
            #expect(player.mockCustomLyricsByPersistentID[protectedTrack.persistentID] == " \r\n ")

            let confirmed = try await player.writeCustomLyrics(
                "夜色车站",
                for: protectedTrack.trackRef,
                overwriteExisting: true
            )
            #expect(confirmed == MusicLyricsWriteOutcome(
                persistentID: protectedTrack.persistentID,
                status: .written(cloudStatus: guardedStatus)
            ))
            #expect(player.mockCustomLyricsByPersistentID[protectedTrack.persistentID] == "夜色车站")
        }

        player.setMockLyricsWriteRejection(forPersistentID: MockMusicLibrary.tracks[1].persistentID.lowercased())
        let rejected = try await player.writeCustomLyrics(
            "尝试写入",
            for: MockMusicLibrary.tracks[1].trackRef,
            overwriteExisting: true
        )
        if case .rejectedByMusic(let status, _) = rejected.status {
            #expect(status == .subscription)
        } else {
            Issue.record("预期大小写不敏感命中拒绝规则")
        }
    }

    @Test("资料库模型与磁盘快照 v2 归一化 Codable 往返一致且来源键格式稳定")
    func diskSnapshotAndModelsCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let fullTrack = MusicLibraryTrack(
            persistentID: "A000000000000099", title: "晨雾里的纸风车", artist: "虚构歌者丙", albumArtist: "虚构合辑",
            album: "微风练习册", durationMs: 204_500, isFavorite: true, dateAdded: Date(timeIntervalSince1970: 1_700_000_123)
        )
        let minimalTrack = MusicLibraryTrack(persistentID: "A00000000000009A", title: "雨滴素描")
        #expect(try decoder.decode(MusicLibraryTrack.self, from: encoder.encode(fullTrack)) == fullTrack)
        #expect(try decoder.decode(MusicLibraryTrack.self, from: encoder.encode(minimalTrack)) == minimalTrack)
        let playlist = MusicLibraryPlaylist(
            id: "B000000000000099", name: "精听分组", isFolder: false, parentID: "B000000000000001", isSmart: true
        )
        let secondPlaylist = MusicLibraryPlaylist(id: "B00000000000009A", name: "晨练清单")
        #expect(try decoder.decode(MusicLibraryPlaylist.self, from: encoder.encode(playlist)) == playlist)
        #expect(MusicLibraryDiskSnapshot.sourceKey(for: .library) == "library")
        #expect(MusicLibraryDiskSnapshot.sourceKey(for: .playlist(id: playlist.id)) == "playlist:B000000000000099")
        let empty = MusicLibraryDiskSnapshot()
        #expect(empty.schemaVersion == MusicLibraryDiskSnapshot.currentSchemaVersion && empty.schemaVersion == 2)
        #expect(MusicLibraryDiskSnapshot.supportedSchemaVersions == [1, 2] && empty.isSupportedSchemaVersion)
        #expect(empty.playlists.isEmpty && empty.sources.isEmpty)
        let snapshot = MusicLibraryDiskSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500), playlists: [playlist, secondPlaylist],
            sources: [
                MusicLibraryDiskSnapshot.sourceKey(for: .library): [fullTrack, minimalTrack],
                MusicLibraryDiskSnapshot.sourceKey(for: .playlist(id: playlist.id)): [fullTrack],
                MusicLibraryDiskSnapshot.sourceKey(for: .playlist(id: secondPlaylist.id)): [minimalTrack, fullTrack]
            ]
        )
        let encoded = try encoder.encode(snapshot)
        let jsonText = try #require(String(data: encoded, encoding: .utf8))
        let obj = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(obj["tracksByID"] != nil && obj["sourceTrackIDs"] != nil && obj["sources"] == nil && obj["sourceTrackOverrides"] == nil)
        #expect(jsonText.components(separatedBy: fullTrack.title).count - 1 == 1)
        #expect(jsonText.components(separatedBy: minimalTrack.title).count - 1 == 1)
        #expect(try decoder.decode(MusicLibraryDiskSnapshot.self, from: encoded) == snapshot)
    }

    @Test("增量 ID 读取、按 ID 批量过滤及协议默认实现语义正确")
    func incrementalTrackLoadingAndDefaultImplementations() async throws {
        let stub = UnsupportedMusicLibraryStub()
        #expect(try await stub.loadTrackPersistentIDs(in: .library) == nil)
        await #expect(throws: MusicLibraryError.unsupported) {
            try await stub.loadTracks(byPersistentIDs: ["A000000000000001"], in: .library)
        }
        #expect(
            try await stub.clearManagedPlaybackPlaylists()
                == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0)
        )

        let player = MockPlaybackController()
        let libraryIDs = try #require(try await player.loadTrackPersistentIDs(in: .library))
        #expect(libraryIDs == MockMusicLibrary.tracks.map(\.persistentID))

        let playlistSource = MusicLibrarySource.playlist(id: "B000000000000002")
        let playlistIDs = try #require(try await player.loadTrackPersistentIDs(in: playlistSource))
        #expect(playlistIDs == ["A000000000000001", "A000000000000002", "A000000000000004"])
        #expect(try await player.loadTrackPersistentIDs(in: .playlist(id: "B000000000000004")) == [])

        _ = try await player.setFavorite(MockMusicLibrary.tracks[1].trackRef, value: true, in: playlistSource)
        let filtered = try await player.loadTracks(
            byPersistentIDs: ["a000000000000002", "A000000000000003", "A000000000000004"],
            in: playlistSource
        )
        #expect(filtered.map(\.persistentID) == ["A000000000000002", "A000000000000004"])
        #expect(filtered[0].isFavorite == true)
        #expect(try await player.loadTracks(byPersistentIDs: [], in: playlistSource).isEmpty)

        for invalidID in ["", "not-hex", String(repeating: "F", count: 65)] {
            await #expect(throws: MusicLibraryError.invalidRequest) {
                try await player.loadTracks(byPersistentIDs: [invalidID], in: .library)
            }
        }
        let missingSource = MusicLibrarySource.playlist(id: "FFFFFFFFFFFFFFFF")
        await #expect(throws: MusicLibraryError.sourceUnavailable) {
            try await player.loadTrackPersistentIDs(in: missingSource)
        }
        await #expect(throws: MusicLibraryError.sourceUnavailable) {
            try await player.loadTracks(byPersistentIDs: ["A000000000000001"], in: missingSource)
        }
    }

    @Test("清理托管播放列表跳过播放/暂停中上下文，闲置或停止后可安全清理")
    func clearManagedPlaybackPlaylistsSkipsActiveAndRemovesIdle() async throws {
        let player = MockPlaybackController()
        let emptyCleanup = try await player.clearManagedPlaybackPlaylists()
        #expect(emptyCleanup == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0))

        let refs = [MockMusicLibrary.tracks[0].trackRef, MockMusicLibrary.tracks[2].trackRef]
        try await player.playTracks(refs, startingAt: refs[0], in: .library, shuffleEnabled: false)
        let skippedWhilePlaying = try await player.clearManagedPlaybackPlaylists()
        #expect(skippedWhilePlaying == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 1))
        #expect(try await player.loadPlaylists().contains(where: { $0.id == MockMusicLibrary.playbackContextID }))

        try await player.pause()
        let skippedWhilePaused = try await player.clearManagedPlaybackPlaylists()
        #expect(skippedWhilePaused == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 1))

        try await player.playTrack(MockMusicLibrary.tracks[1].trackRef, in: .library)
        let removedAfterSwitch = try await player.clearManagedPlaybackPlaylists()
        #expect(removedAfterSwitch == MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 0))
        #expect(!(try await player.loadPlaylists().contains(where: { $0.id == MockMusicLibrary.playbackContextID })))
        #expect(
            try await player.clearManagedPlaybackPlaylists()
                == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0)
        )

        try await player.playTracks(refs, startingAt: refs[0], in: .library, shuffleEnabled: false)
        try await player.stop()
        let removedAfterStop = try await player.clearManagedPlaybackPlaylists()
        #expect(removedAfterStop == MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 0))
        #expect(!(try await player.loadPlaylists().contains(where: { $0.id == MockMusicLibrary.playbackContextID })))
    }

    @Test("MusicLibraryPlaylist.isManaged 兼容旧 JSON 缺省解码、支持往返编解码且 Mock 仅标记托管歌单")
    func managedPlaylistFlagCompatibilityAndMockMarking() async throws {
        let legacyJSON = Data(#"{"id":"B000000000000088","name":"旧缓存歌单","isFolder":false,"isSmart":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(MusicLibraryPlaylist.self, from: legacyJSON)
        #expect(decodedLegacy == MusicLibraryPlaylist(id: "B000000000000088", name: "旧缓存歌单", isSmart: true))
        #expect(decodedLegacy.isManaged == false)

        let managed = MusicLibraryPlaylist(id: "C000000000000088", name: "托管临时清单", isManaged: true)
        let roundTrip = try JSONDecoder().decode(MusicLibraryPlaylist.self, from: JSONEncoder().encode(managed))
        #expect(roundTrip == managed && roundTrip.isManaged == true)

        let player = MockPlaybackController()
        let refs = [MockMusicLibrary.tracks[0].trackRef]
        try await player.playTracks(refs, startingAt: refs[0], in: .library, shuffleEnabled: false)
        let playlists = try await player.loadPlaylists()
        let managedPlaylist = try #require(playlists.first(where: { $0.id == MockMusicLibrary.playbackContextID }))
        #expect(managedPlaylist.isManaged == true)
        let normalPlaylists = playlists.filter { $0.id != MockMusicLibrary.playbackContextID }
        #expect(!normalPlaylists.isEmpty && normalPlaylists.allSatisfy { !$0.isManaged })
    }
}

private final class UnsupportedMusicLibraryStub: MusicLibraryBrowsing {
    func prepareMusicInBackground() async throws {}
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] { [] }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        MusicLibraryTrackPage(tracks: [], totalCount: 0, nextOffset: nil)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {}
}

@Suite("例句返程书签与恢复原队列")
struct VocabularyPlaybackReturnContextTests {
    private func makeContext(positionMs: Int64, durationMs: Int64?) -> VocabularyPlaybackReturnContext {
        VocabularyPlaybackReturnContext(
            trackKey: MockMusicLibrary.tracks[0].trackRef, positionMs: positionMs,
            durationMs: durationMs, priorStatus: .playing, source: .library
        )
    }

    @Test("clampedRestorePositionMs 边界：不足 500ms 归零、曲末留 500ms 余量、无时长原值保留")
    func clampedRestorePositionBoundaries() {
        #expect(makeContext(positionMs: -10, durationMs: 180_000).clampedRestorePositionMs == 0)
        #expect(makeContext(positionMs: 499, durationMs: 180_000).clampedRestorePositionMs == 0)
        #expect(makeContext(positionMs: 500, durationMs: 180_000).clampedRestorePositionMs == 500)
        #expect(makeContext(positionMs: 179_800, durationMs: 180_000).clampedRestorePositionMs == 179_500)
        #expect(makeContext(positionMs: 600, durationMs: 800).clampedRestorePositionMs == 0)
        #expect(makeContext(positionMs: 12_345, durationMs: nil).clampedRestorePositionMs == 12_345)
        #expect(makeContext(positionMs: 499, durationMs: nil).clampedRestorePositionMs == 0)
    }

    @Test("PlaybackController 默认协议扩展安全返回 nil / false 且固定 ID 为空实现")
    func defaultPlaybackControllerExtensionSafety() async throws {
        let stub = DefaultPlaybackControllerStub()
        #expect(try await stub.captureVocabularyReturnContext() == nil)
        #expect(try await stub.restoreVocabularyReturnContext(makeContext(positionMs: 5_000, durationMs: 180_000)) == false)
        stub.setPinnedManagedPlaylistID(MockMusicLibrary.playbackContextID)
    }

    @Test("MockPlaybackController 返程书签捕获、跨曲例句后精准恢复与固定托管清单保护")
    func captureRestoreAndPinManagedContext() async throws {
        let player = MockPlaybackController()
        #expect(try await player.captureVocabularyReturnContext() == nil)

        let playlist = MusicLibrarySource.playlist(id: "B000000000000002")
        try await player.playTrack(MockMusicLibrary.tracks[1].trackRef, in: playlist)
        try await player.stop()
        #expect(try await player.captureVocabularyReturnContext() == nil)

        // 普通歌单暂停态捕获 -> 跨曲例句 -> 一键恢复原歌单/秒数/选项/暂停态
        try await player.playTrack(MockMusicLibrary.tracks[1].trackRef, in: playlist)
        _ = try await player.setShuffleEnabled(true)
        _ = try await player.setRepeatMode(.all)
        player.advanceTime(byMs: 42_000)
        try await player.pause()
        let pausedCtx = try #require(try await player.captureVocabularyReturnContext())
        #expect(pausedCtx.trackKey == MockMusicLibrary.tracks[1].trackRef && pausedCtx.source == playlist)
        #expect(pausedCtx.priorStatus == .paused && !pausedCtx.isManagedSource && pausedCtx.positionMs == 42_000)
        #expect(pausedCtx.shuffleEnabled == true && pausedCtx.repeatMode == .all)

        let exampleRes = try await player.playVocabularyExample(
            trackKey: MockMusicLibrary.tracks[2].trackRef, positionMs: 12_000, replacingQueueFor: player.snapshot()
        )
        #expect(exampleRes == .played)
        _ = try await player.setShuffleEnabled(false)
        _ = try await player.setRepeatMode(.one)

        #expect(try await player.restoreVocabularyReturnContext(pausedCtx) == true)
        #expect(try await player.currentPlaybackSource() == playlist)
        let restored = player.snapshot()
        #expect(restored.trackRef == MockMusicLibrary.tracks[1].trackRef && restored.positionMs == 42_000)
        #expect(restored.status == .paused)
        let opts = try await player.readOptions()
        #expect(opts.shuffleEnabled == true && opts.repeatMode == .all)
        try await player.next()
        #expect(player.snapshot().trackRef == MockMusicLibrary.tracks[3].trackRef)

        // 托管清单播放态捕获 + 固定 ID 防清理 -> 跨曲例句 -> 恢复托管清单
        let managedRefs = [MockMusicLibrary.tracks[0].trackRef, MockMusicLibrary.tracks[2].trackRef]
        try await player.playTracks(managedRefs, startingAt: managedRefs[0], in: .library, shuffleEnabled: false)
        _ = try await player.setRepeatMode(.off)
        player.advanceTime(byMs: 179_800)
        let managedCtx = try #require(try await player.captureVocabularyReturnContext())
        #expect(managedCtx.isManagedSource && managedCtx.priorStatus == .playing)
        #expect(managedCtx.clampedRestorePositionMs == 179_500)

        player.setPinnedManagedPlaylistID(MockMusicLibrary.playbackContextID)
        _ = try await player.playVocabularyExample(
            trackKey: MockMusicLibrary.tracks[3].trackRef, positionMs: 8_000, replacingQueueFor: player.snapshot()
        )
        #expect(
            try await player.clearManagedPlaybackPlaylists()
                == MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 1)
        )
        #expect(try await player.restoreVocabularyReturnContext(managedCtx) == true)
        #expect(try await player.currentPlaybackSource() == .playlist(id: MockMusicLibrary.playbackContextID))
        #expect(player.snapshot().trackRef == managedRefs[0] && player.snapshot().positionMs == 179_500)
        #expect(player.snapshot().status == .playing)

        // 解除固定后清理托管清单，缺失来源/曲目返回 false
        player.setPinnedManagedPlaylistID(nil)
        try await player.playTrack(MockMusicLibrary.tracks[1].trackRef, in: .library)
        #expect(
            try await player.clearManagedPlaybackPlaylists()
                == MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 0)
        )
        #expect(try await player.restoreVocabularyReturnContext(managedCtx) == false)
        let missingSourceCtx = VocabularyPlaybackReturnContext(
            trackKey: MockMusicLibrary.tracks[0].trackRef, positionMs: 5_000,
            priorStatus: .playing, source: .playlist(id: "FFFFFFFFFFFFFFFF")
        )
        #expect(try await player.restoreVocabularyReturnContext(missingSourceCtx) == false)
    }
}

private final class DefaultPlaybackControllerStub: PlaybackController {
    func snapshot() -> PlaybackSnapshot { PlaybackSnapshot(trackEpoch: 0, status: .idle) }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle { StubHandle() }
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {}
    func play() async throws {}
    func pause() async throws {}
    func seek(positionMs: Int64) async throws {}
    func next() async throws {}
    func previous() async throws {}
    func dispose() {}
    private final class StubHandle: PlaybackSubscriptionHandle { func cancel() {} }
}

@Suite("资料库磁盘快照跨源冲突覆盖与 v1 兼容")
struct MusicLibraryDiskSnapshotTests {
    @Test("跨源同 ID 字段差异无损往返、v1 旧格式无缝兼容且损坏引用抛错")
    func snapshotOverridesAndLegacyCompat() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let base = MusicLibraryTrack(persistentID: "A001", title: "小径", isFavorite: false)
        let variant = MusicLibraryTrack(persistentID: "A001", title: "小径", isFavorite: true)
        let playlist = MusicLibraryPlaylist(id: "P001", name: "常听")
        let libKey = MusicLibraryDiskSnapshot.sourceKey(for: .library)
        let plKey = MusicLibraryDiskSnapshot.sourceKey(for: .playlist(id: "P001"))
        let ts = Date(timeIntervalSince1970: 1_700_000_500)
        let conflict = MusicLibraryDiskSnapshot(updatedAt: ts, playlists: [playlist], sources: [libKey: [base], plKey: [variant]])
        let conflictData = try encoder.encode(conflict)
        let conflictObj = try #require(JSONSerialization.jsonObject(with: conflictData) as? [String: Any])
        let overrides = try #require(conflictObj["sourceTrackOverrides"] as? [String: Any])
        #expect(overrides[plKey] != nil && overrides[libKey] == nil)
        #expect(try decoder.decode(MusicLibraryDiskSnapshot.self, from: conflictData) == conflict)
        let v1Raw = #"{"schemaVersion":1,"updatedAt":"2023-11-14T22:21:40Z","playlists":[{"id":"P001","name":"常听","#
            + #""isFolder":false,"isSmart":false}],"sources":{"library":[{"persistentID":"A001","title":"小径","#
            + #""isFavorite":false}],"playlist:P001":[{"persistentID":"A001","title":"小径","isFavorite":true}]}}"#
        let expectedV1 = MusicLibraryDiskSnapshot(schemaVersion: 1, updatedAt: ts, playlists: [playlist], sources: conflict.sources)
        let decodedV1 = try decoder.decode(MusicLibraryDiskSnapshot.self, from: Data(v1Raw.utf8))
        #expect(decodedV1 == expectedV1 && decodedV1.schemaVersion == 1 && decodedV1.isSupportedSchemaVersion)
        let v1Obj = try #require(JSONSerialization.jsonObject(with: try encoder.encode(expectedV1)) as? [String: Any])
        #expect(v1Obj["sources"] != nil && v1Obj["tracksByID"] == nil)
        let missing = Data((#"{"schemaVersion":2,"updatedAt":"2023-11-14T22:21:40Z","playlists":[],"tracksByID":{},"#
            + #""sourceTrackIDs":{"library":["MISSING"]}}"#).utf8)
        #expect(throws: DecodingError.self) { _ = try decoder.decode(MusicLibraryDiskSnapshot.self, from: missing) }
        let futureRaw = Data(#"{"schemaVersion":101,"updatedAt":"2023-11-14T22:21:40Z","playlists":[],"sources":{}}"#.utf8)
        let future = try decoder.decode(MusicLibraryDiskSnapshot.self, from: futureRaw)
        #expect(future.schemaVersion == 101 && !future.isSupportedSchemaVersion)
    }
}
