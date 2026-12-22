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
}

private final class UnsupportedMusicLibraryStub: MusicLibraryBrowsing {
    func prepareMusicInBackground() async throws {}
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] { [] }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        MusicLibraryTrackPage(tracks: [], totalCount: 0, nextOffset: nil)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {}
}
