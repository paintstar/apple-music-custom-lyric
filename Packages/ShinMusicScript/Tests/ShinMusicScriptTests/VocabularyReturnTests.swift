import CoreServices
import Foundation
import os
import Testing
import ShinAppleKit
@testable import ShinMusicScript

struct VocabularyReturnScriptParsingTests {
    @Test("captureSource 与三种循环恢复静态脚本通过本机 Music 词典编译，不发送事件")
    func staticTemplatesCompileAgainstMusicDictionary() async throws {
        #expect(MusicVocabularyReturnScripts.captureSource.contains("if application id \"com.apple.Music\" is not running"))
        #expect(MusicVocabularyReturnScripts.captureSource.contains("tracks of library playlist 1 whose persistent ID is activePID"))
        #expect(MusicVocabularyReturnScripts.captureSource.contains("tracks of cp whose persistent ID is activePID"))
        try await MusicScriptTestExecution.compile(MusicVocabularyReturnScripts.captureSource)
        for mode in PlaybackRepeatMode.allCases {
            let script = MusicVocabularyReturnScripts.restoreRepeatScript(mode)
            #expect(script.contains("set song repeat to \(mode.rawValue)"))
            try await MusicScriptTestExecution.compile(script)
        }
    }

    @Test("parseCapture 正确解析托管清单、普通歌单、资料库、三种循环模式及位置/时长换算")
    func parseCaptureValidBranches() throws {
        let managedPID = "00000000000000M1".replacingOccurrences(of: "M", with: "A")
        let normalPID = "00000000000000B2"
        let ownedIDs: Set<String> = [managedPID]

        // 1. 托管清单 + paused + repeat .one + shuffle true + 浮点秒数四舍五入
        let managedDesc = makeList([
            .init(string: "ok"), .init(string: Fixtures.pidA), .init(string: "原创春风"), .init(string: "演示歌手"),
            .init(string: "paused"), .init(double: 42.3456), .init(double: 210.5),
            .init(string: "user"), .init(string: managedPID), .init(string: "true"), .init(string: "one")
        ])
        let managed = try #require(try MusicVocabularyReturnScripts.parseCapture(managedDesc, ownedPlaylistIDs: ownedIDs))
        #expect(managed.trackKey == SongBinding.trackKey(persistentID: Fixtures.pidA))
        #expect(managed.trackTitle == "原创春风" && managed.artist == "演示歌手")
        #expect(managed.positionMs == 42_346 && managed.durationMs == 210_500)
        #expect(managed.priorStatus == .paused && managed.source == .playlist(id: managedPID))
        #expect(managed.isManagedSource && managed.shuffleEnabled == true && managed.repeatMode == .one)

        // 2. 普通用户歌单 + playing + repeat .all + shuffle false + 缺失位置(-1.0)归零
        let normalDesc = makeList([
            .init(string: "ok"), .init(string: Fixtures.pidB), .init(string: ""), .init(string: ""),
            .init(string: "playing"), .init(double: -1.0), .init(double: -1.0),
            .init(string: "user"), .init(string: normalPID), .init(string: "false"), .init(string: "all")
        ])
        let normal = try #require(try MusicVocabularyReturnScripts.parseCapture(normalDesc, ownedPlaylistIDs: ownedIDs))
        #expect(normal.trackTitle == nil && normal.artist == nil)
        #expect(normal.positionMs == 0 && normal.durationMs == nil)
        #expect(normal.priorStatus == .playing && normal.source == .playlist(id: normalPID))
        #expect(!normal.isManagedSource && normal.shuffleEnabled == false && normal.repeatMode == .all)

        // 3. 资料库 + repeat .off + shuffle unknown
        let libraryDesc = makeList([
            .init(string: "ok"), .init(string: Fixtures.pidA), .init(string: "原创远行"), .init(string: "合集"),
            .init(string: "playing"), .init(double: 15.0), .init(double: 180.0),
            .init(string: "library"), .init(string: ""), .init(string: "unknown"), .init(string: "off")
        ])
        let library = try #require(try MusicVocabularyReturnScripts.parseCapture(libraryDesc, ownedPlaylistIDs: ownedIDs))
        #expect(library.source == .library && !library.isManagedSource)
        #expect(library.shuffleEnabled == nil && library.repeatMode == .off)
        #expect(library.positionMs == 15_000 && library.durationMs == 180_000)
    }

    @Test("parseCapture 对 none、nil、非法 PID/来源返回 nil；对畸形描述符抛错")
    func parseCaptureRejectsInvalidPayloads() throws {
        #expect(try MusicVocabularyReturnScripts.parseCapture(nil, ownedPlaylistIDs: []) == nil)
        #expect(try MusicVocabularyReturnScripts.parseCapture(makeList([.init(string: "none")]), ownedPlaylistIDs: []) == nil)

        let badTrackPID = makeList([
            .init(string: "ok"), .init(string: "not-a-pid"), .init(string: "曲"), .init(string: "人"),
            .init(string: "playing"), .init(double: 10), .init(double: 100),
            .init(string: "library"), .init(string: ""), .init(string: "false"), .init(string: "off")
        ])
        #expect(try MusicVocabularyReturnScripts.parseCapture(badTrackPID, ownedPlaylistIDs: []) == nil)

        let badUserPlaylistPID = makeList([
            .init(string: "ok"), .init(string: Fixtures.pidA), .init(string: "曲"), .init(string: "人"),
            .init(string: "playing"), .init(double: 10), .init(double: 100),
            .init(string: "user"), .init(string: "invalid-pl"), .init(string: "false"), .init(string: "unknown")
        ])
        #expect(try MusicVocabularyReturnScripts.parseCapture(badUserPlaylistPID, ownedPlaylistIDs: []) == nil)

        let badKind = makeList([
            .init(string: "ok"), .init(string: Fixtures.pidA), .init(string: "曲"), .init(string: "人"),
            .init(string: "playing"), .init(double: 10), .init(double: 100),
            .init(string: "radio"), .init(string: ""), .init(string: "false"), .init(string: "off")
        ])
        #expect(try MusicVocabularyReturnScripts.parseCapture(badKind, ownedPlaylistIDs: []) == nil)

        #expect(throws: MusicScriptFailure.self) {
            _ = try MusicVocabularyReturnScripts.parseCapture(.init(string: "broken"), ownedPlaylistIDs: [])
        }
        #expect(throws: MusicScriptFailure.self) {
            _ = try MusicVocabularyReturnScripts.parseCapture(makeList([.init(string: "ok"), .init(string: "short")]), ownedPlaylistIDs: [])
        }
    }

    private func makeList(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor(listDescriptor: ())
        for (index, item) in items.enumerated() { list.insert(item, at: index + 1) }
        return list
    }
}

struct VocabularyReturnPinningTests {
    @Test("固定托管清单免于 finishConfirmedPlayback 回收与 clearIdleManagedPlaylists 清理，解除后恢复回收，退出仍清理")
    func pinnedManagedPlaylistSurvivesReclamationAndIdleCleanupUntilUnpinned() throws {
        let fixture = ContextFixture()
        let domain = "ShinMusicScript.pinning-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let context = MusicPlaybackContext(executor: fixture, defaults: defaults, retainedContextCount: 2)

        let id1 = "00000000000000D1"
        let id2 = "00000000000000D2"
        let id3 = "00000000000000D3"
        let id4 = "00000000000000D4"
        try context.play([id1], startingAt: id1, in: .library, shuffleEnabled: false) {}
        let pinnedID = try #require(fixture.currentPlaylistID)
        context.setPinnedPlaylistID(pinnedID)
        #expect(context.ownership(forPlaylistID: pinnedID)?.trackIDs == [id1])
        #expect(context.ownership(forPlaylistID: pinnedID.lowercased())?.playlistID == pinnedID)

        // 连续播放多个新上下文触发 finishConfirmedPlayback 回收：pinnedID 必须保留，其他旧清单被回收。
        try context.play([id2], startingAt: id2, in: .library, shuffleEnabled: false) {}
        try context.play([id3], startingAt: id3, in: .library, shuffleEnabled: false) {}
        #expect(fixture.playlists[pinnedID] != nil)
        #expect(fixture.playlists.count == 2)

        // clearIdleManagedPlaylists：即便已非当前播放，固定清单也跳过并计入 skippedPlayingCount。
        fixture.currentPlaylistID = nil
        let summaryWhilePinned = try context.clearIdleManagedPlaylists {}
        #expect(summaryWhilePinned == MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 1))
        #expect(fixture.playlists[pinnedID] != nil && fixture.playlists.count == 1)

        // cleanupOnQuit 仍可正常清理固定的未修改托管清单。
        try context.cleanupOnQuit {}
        #expect(fixture.playlists.isEmpty && context.owned.isEmpty)

        // 解除固定后恢复正常回收。
        try context.play([id1], startingAt: id1, in: .library, shuffleEnabled: false) {}
        let secondPinned = try #require(fixture.currentPlaylistID)
        context.setPinnedPlaylistID(secondPinned)
        try context.play([id2], startingAt: id2, in: .library, shuffleEnabled: false) {}
        context.setPinnedPlaylistID(nil)
        try context.play([id4], startingAt: id4, in: .library, shuffleEnabled: false) {}
        #expect(fixture.playlists[secondPinned] == nil && fixture.playlists.count == 2)
    }
}

struct VocabularyReturnControllerTests {
    @Test("captureVocabularyReturnContext 透传托管清单 ID 集合；setPinnedManagedPlaylistID 透传至 playbackContext")
    func capturePassesOwnedIDsAndPinForwards() async throws {
        let contextFixture = ContextFixture()
        let (defaults, domain) = isolatedDefaults("capture-pin")
        defer { defaults.removePersistentDomain(forName: domain) }
        let playbackContext = MusicPlaybackContext(executor: contextFixture, defaults: defaults)
        try playbackContext.play([Fixtures.pidA], startingAt: Fixtures.pidA, in: .library, shuffleEnabled: false) {}
        let managedID = try #require(contextFixture.currentPlaylistID)

        let expectedContext = VocabularyPlaybackReturnContext(
            trackKey: Fixtures.refA, trackTitle: "原创曲目", positionMs: 12_000, durationMs: 200_000,
            priorStatus: .playing, source: .playlist(id: managedID), isManagedSource: true,
            shuffleEnabled: false, repeatMode: .all
        )
        let returnExec = FakeVocabularyReturnExecutor(captureResult: expectedContext)
        let controller = MusicScriptPlaybackController(
            executor: FakeMusicScriptExecutor(), playbackContext: playbackContext,
            vocabularyReturnExecutor: returnExec, lyricsRecoveryTiming: .fastTest
        )
        defer { controller.dispose() }

        controller.setPinnedManagedPlaylistID(managedID)
        #expect(playbackContext.isPinnedPlaylist(managedID))
        let captured = try await controller.captureVocabularyReturnContext()
        #expect(captured == expectedContext)
        #expect(returnExec.capturedOwnedIDs == [Set([managedID])])
    }

    @Test("Fast Path 0：同曲未换队列时仅恢复循环、精确位置与暂停/播放态，不触发换队列")
    func sameTrackFastPathRestoresWithoutSwitchingQueue() async throws {
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 90.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .notFirst })
        let returnExec = FakeVocabularyReturnExecutor()
        let controller = MusicScriptPlaybackController(
            executor: exec, lyricsRecoverer: recoverer,
            vocabularyReturnExecutor: returnExec, lyricsRecoveryTiming: .fastTest
        )
        defer { controller.dispose() }

        let bookmark = VocabularyPlaybackReturnContext(
            trackKey: Fixtures.refA, positionMs: 32_500, durationMs: 200_000,
            priorStatus: .paused, source: .playlist(id: Fixtures.pidB),
            shuffleEnabled: false, repeatMode: .one
        )
        let ok = try await controller.restoreVocabularyReturnContext(bookmark)
        #expect(ok)
        #expect(recoverer.restartCallCount == 0 && recoverer.fallbackCallCount == 0)
        #expect(returnExec.restoredRepeats == [.one])
        #expect(exec.recordedSeekTargets.contains { abs($0 - 32.5) < 0.01 })
        #expect(exec.recordedCommands.contains("pause"))
        #expect(controller.snapshot().status == .paused)

        // 无效 trackKey 直接返回 false。
        let invalid = VocabularyPlaybackReturnContext(
            trackKey: "invalid-key", positionMs: 1_000, priorStatus: .playing, source: .library
        )
        #expect(try await controller.restoreVocabularyReturnContext(invalid) == false)
    }

    @Test("Tier 1 固定托管清单首曲走 reuse 秒级复用，并复原循环、位置与暂停态")
    func managedFirstTrackReusesOwnershipAndRestoresOptions() async throws {
        let ids = [Fixtures.pidA, Fixtures.pidB, "00000000000000C3"]
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 10.0, pid: "00000000000000E9", duration: 150.0)
        )
        let contextExec = RecordingManagedReturnContextExecutor(onStart: { pid in
            exec.startPlaying(pid: pid, position: 0, duration: 200)
        })
        let (defaults, domain) = isolatedDefaults("managed-reuse")
        defer { defaults.removePersistentDomain(forName: domain) }
        let playbackContext = MusicPlaybackContext(executor: contextExec, defaults: defaults)
        try playbackContext.play(ids, startingAt: ids[0], in: .library, shuffleEnabled: false) {}
        let managedID = try #require(contextExec.currentPlaylistID)

        // 模拟切去例句曲目，再恢复原托管清单首曲。
        exec.startPlaying(pid: "00000000000000E9", position: 10.0, duration: 150.0)
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .notFirst })
        let returnExec = FakeVocabularyReturnExecutor()
        let controller = MusicScriptPlaybackController(
            executor: exec, playbackContext: playbackContext, lyricsRecoverer: recoverer,
            vocabularyReturnExecutor: returnExec, lyricsRecoveryTiming: .fastTest
        )
        defer { controller.dispose() }
        controller.setPinnedManagedPlaylistID(managedID)

        let bookmark = VocabularyPlaybackReturnContext(
            trackKey: Fixtures.refA, positionMs: 48_000, durationMs: 200_000,
            priorStatus: .paused, source: .playlist(id: managedID),
            isManagedSource: true, shuffleEnabled: false, repeatMode: .all
        )
        #expect(try await controller.restoreVocabularyReturnContext(bookmark))
        #expect(contextExec.reuseCallCount == 1)
        #expect(recoverer.restartCallCount == 0 && recoverer.fallbackCallCount == 0)
        #expect(returnExec.restoredRepeats == [.all])
        #expect(exec.recordedSeekTargets.contains { abs($0 - 48.0) < 0.01 })
        #expect(controller.snapshot().status == .paused)
    }

    @Test("托管清单中间曲顺序走批量旋转播放、随机开走 fallback 并恢复随机/循环/秒数")
    func managedMiddleTrackRotatesSequentiallyAndUsesFallbackWhenShuffled() async throws {
        let ids = ["0000000000000001", "0000000000000002", "0000000000000003", "0000000000000004"]
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 5.0, pid: "00000000000000E9", duration: 120.0)
        )
        let contextExec = RecordingManagedReturnContextExecutor(onStart: { pid in
            exec.startPlaying(pid: pid, position: 0, duration: 240)
        })
        let (defaults, domain) = isolatedDefaults("managed-middle")
        defer { defaults.removePersistentDomain(forName: domain) }
        let playbackContext = MusicPlaybackContext(executor: contextExec, defaults: defaults)
        try playbackContext.play(ids, startingAt: ids[0], in: .library, shuffleEnabled: false) {}
        let managedID = try #require(contextExec.currentPlaylistID)

        let recoverer = FakeLyricsPlaybackRecoverer(
            restartHandler: { _, _, _, _ in .notFirst },
            fallbackHandler: { pid, _, _ in exec.startPlaying(pid: pid, position: 0, duration: 240) }
        )
        let returnExec = FakeVocabularyReturnExecutor()
        let controller = MusicScriptPlaybackController(
            executor: exec, playbackContext: playbackContext, lyricsRecoverer: recoverer,
            vocabularyReturnExecutor: returnExec, lyricsRecoveryTiming: .fastTest
        )
        defer { controller.dispose() }

        // 1. 顺序恢复第 3 首：按原托管清单旋转为 [3, 4, 1, 2]。
        exec.startPlaying(pid: "00000000000000E9", position: 5.0, duration: 120.0)
        let seqBookmark = VocabularyPlaybackReturnContext(
            trackKey: SongBinding.trackKey(persistentID: ids[2]), positionMs: 25_000, durationMs: 240_000,
            priorStatus: .playing, source: .playlist(id: managedID),
            isManagedSource: true, shuffleEnabled: false, repeatMode: .off
        )
        #expect(try await controller.restoreVocabularyReturnContext(seqBookmark))
        #expect(contextExec.currentIDs == [ids[2], ids[3], ids[0], ids[1]])
        #expect(contextExec.lastAppendSource == .playlist(id: managedID))
        #expect(returnExec.restoredRepeats == [.off])
        #expect(exec.recordedSeekTargets.contains { abs($0 - 25.0) < 0.01 })

        // 2. 随机开恢复第 2 首：直接 playTrackFallback + 恢复 shuffle == true。
        exec.startPlaying(pid: "00000000000000E9", position: 5.0, duration: 120.0)
        let shuffleBookmark = VocabularyPlaybackReturnContext(
            trackKey: SongBinding.trackKey(persistentID: ids[1]), positionMs: 60_000, durationMs: 240_000,
            priorStatus: .paused, source: .playlist(id: managedID),
            isManagedSource: true, shuffleEnabled: true, repeatMode: .one
        )
        #expect(try await controller.restoreVocabularyReturnContext(shuffleBookmark))
        #expect(recoverer.fallbackCallCount == 1 && recoverer.restoredShuffles == [true])
        #expect(returnExec.restoredRepeats == [.off, .one])
        #expect(controller.snapshot().status == .paused)
    }

    @Test("普通歌单非首曲经 libraryCache 在播放队列外读 ID 后走 Tier 2 恢复，并复原循环、位置与状态")
    func normalPlaylistNonFirstTrackRestoresViaLibraryCache() async throws {
        let playlistID = "00000000000000F1"
        let ids = [Fixtures.pidA, Fixtures.pidB, "00000000000000F3"]
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 8.0, pid: "00000000000000E9", duration: 180.0)
        )
        let reader = DetailedLyricsWriteReaderFixture(playlistIDs: ids) { _, _, _ in
            throw MusicScriptFailure.commandUnsupported("unused")
        }
        let tier2ContextExec = FakeTier2ContextExecutor { pid in exec.startPlaying(pid: pid, position: 0, duration: 220) }
        let (defaults, domain) = isolatedDefaults("tier2-return")
        defer { defaults.removePersistentDomain(forName: domain) }
        let playbackContext = MusicPlaybackContext(executor: tier2ContextExec, defaults: defaults)
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .notFirst })
        let returnExec = FakeVocabularyReturnExecutor()
        let controller = MusicScriptPlaybackController(
            executor: exec, playbackContext: playbackContext, libraryReader: reader,
            lyricsRecoverer: recoverer, vocabularyReturnExecutor: returnExec,
            lyricsRecoveryTiming: .fastTest, executionGate: MusicScriptExecutionGate()
        )
        defer { controller.dispose() }

        let bookmark = VocabularyPlaybackReturnContext(
            trackKey: Fixtures.refB, positionMs: 73_200, durationMs: 220_000,
            priorStatus: .paused, source: .playlist(id: playlistID),
            isManagedSource: false, shuffleEnabled: false, repeatMode: .all
        )
        #expect(try await controller.restoreVocabularyReturnContext(bookmark))
        #expect(reader.recordedReadIDsCount == 1)
        #expect(recoverer.restartCallCount == 1 && recoverer.fallbackCallCount == 0)
        #expect(tier2ContextExec.playCalls.count == 1)
        #expect(tier2ContextExec.playCalls[0].ids == [Fixtures.pidB, "00000000000000F3", Fixtures.pidA])
        #expect(tier2ContextExec.playCalls[0].startID == Fixtures.pidB)
        #expect(returnExec.restoredRepeats == [.all])
        #expect(exec.recordedSeekTargets.contains { abs($0 - 73.2) < 0.01 })
        #expect(controller.snapshot().status == .paused)
    }

    private func isolatedDefaults(_ prefix: String) -> (UserDefaults, String) {
        let domain = "ShinMusicScript.vocab-return.\(prefix).\(UUID().uuidString)"
        return (UserDefaults(suiteName: domain)!, domain)
    }
}

private final class FakeVocabularyReturnExecutor: MusicVocabularyReturnExecuting, @unchecked Sendable {
    private struct Records: Sendable {
        var capturedOwnedIDs: [Set<String>] = []
        var restoredRepeats: [PlaybackRepeatMode] = []
    }
    private let captureResult: VocabularyPlaybackReturnContext?
    private let records = OSAllocatedUnfairLock(initialState: Records())

    init(captureResult: VocabularyPlaybackReturnContext? = nil) { self.captureResult = captureResult }
    var capturedOwnedIDs: [Set<String>] { records.withLock { $0.capturedOwnedIDs } }
    var restoredRepeats: [PlaybackRepeatMode] { records.withLock { $0.restoredRepeats } }

    func capture(ownedPlaylistIDs: Set<String>, checkCancellation: () throws -> Void) throws -> VocabularyPlaybackReturnContext? {
        try checkCancellation()
        records.withLock { $0.capturedOwnedIDs.append(ownedPlaylistIDs) }
        return captureResult
    }

    func restoreRepeat(_ mode: PlaybackRepeatMode, checkCancellation: () throws -> Void) throws {
        try checkCancellation()
        records.withLock { $0.restoredRepeats.append(mode) }
    }
}

private final class RecordingManagedReturnContextExecutor: MusicPlaybackContextExecuting, @unchecked Sendable {
    private let base = ContextFixture()
    private let onStart: @Sendable (String) -> Void
    var reuseCallCount = 0
    var lastAppendSource: MusicLibrarySource?
    var currentPlaylistID: String? { base.currentPlaylistID }
    var currentIDs: [String] { base.currentIDs }

    init(onStart: @escaping @Sendable (String) -> Void) { self.onStart = onStart }

    func create(token: UUID, checkCancellation: () throws -> Void) throws -> String {
        try base.create(token: token, checkCancellation: checkCancellation)
    }
    func append(_ ids: [String], to ownership: MusicPlaybackContextOwnership, from source: MusicLibrarySource,
                checkCancellation: () throws -> Void) throws -> [String] {
        lastAppendSource = source
        return try base.append(ids, to: ownership, from: source, checkCancellation: checkCancellation)
    }
    func start(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws {
        try base.start(ownership, at: persistentID, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
        onStart(persistentID)
    }
    func reuse(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws -> Bool {
        reuseCallCount += 1
        let reused = try base.reuse(ownership, at: persistentID, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
        if reused { onStart(persistentID) }
        return reused
    }
    func playSource(_ ids: [String], at persistentID: String, in source: MusicLibrarySource, shuffleEnabled: Bool?,
                    checkCancellation: () throws -> Void) throws -> Bool {
        try base.playSource(ids, at: persistentID, in: source, shuffleEnabled: shuffleEnabled, checkCancellation: checkCancellation)
    }
    func shuffleSource(_ ids: [String], in source: MusicLibrarySource, checkCancellation: () throws -> Void) throws -> Bool {
        try base.shuffleSource(ids, in: source, checkCancellation: checkCancellation)
    }
    func shuffleManaged(_ ownership: MusicPlaybackContextOwnership, checkCancellation: () throws -> Void) throws -> Bool {
        try base.shuffleManaged(ownership, checkCancellation: checkCancellation)
    }
    func remove(_ ownership: MusicPlaybackContextOwnership) throws -> Bool { try base.remove(ownership) }
    func stopForCleanup(checkCancellation: () throws -> Void) throws -> Bool {
        try base.stopForCleanup(checkCancellation: checkCancellation)
    }
    func remove(_ ownership: MusicPlaybackContextOwnership, allowStoppedCurrent: Bool,
                checkCancellation: () throws -> Void) throws -> Bool {
        try base.remove(ownership, allowStoppedCurrent: allowStoppedCurrent, checkCancellation: checkCancellation)
    }
}
