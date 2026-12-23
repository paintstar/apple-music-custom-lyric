import Carbon
import CoreServices
import Foundation
import os
import Testing
import ShinAppleKit
@testable import ShinMusicScript

struct PlaybackContextStoreTests {
    @Test("透明文件持久化、旧 UserDefaults 一次性无感迁移、搬迁与名称快照")
    func filePersistenceMigrationAndRelocation() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinMusicScript.StoreTests.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let dirA = baseDir.appendingPathComponent("storage-a", isDirectory: true)
        let dirB = baseDir.appendingPathComponent("storage-b", isDirectory: true)
        let fileA = dirA.appendingPathComponent(MusicPlaybackContextStore.contextsFileName)
        let fileB = dirB.appendingPathComponent(MusicPlaybackContextStore.contextsFileName)
        let (defaults, domain) = isolatedDefaults("store-migration")
        defer { defaults.removePersistentDomain(forName: domain) }

        let legacyRecord = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidA, token: UUID(), trackIDs: [Fixtures.pidA, Fixtures.pidB],
            playbackRequested: false, usesUniqueName: true
        )
        defaults.set(try JSONEncoder().encode([legacyRecord]), forKey: MusicPlaybackContextStore.storageKey)

        // 1. 首次加载应从旧 UserDefaults 迁移至 JSON 文件并清除旧 key。
        let store = MusicPlaybackContextStore(fileURL: fileA, legacyDefaults: defaults)
        #expect(store.load() == [legacyRecord])
        #expect(FileManager.default.fileExists(atPath: fileA.path))
        #expect(defaults.data(forKey: MusicPlaybackContextStore.storageKey) == nil)
        #expect(store.ownedPlaylistNames() == [Fixtures.pidA: MusicPlaybackContextScripts.expectedName(for: legacyRecord)])

        let rawText = try String(contentsOf: fileA, encoding: .utf8)
        #expect(rawText.contains("\n") && rawText.contains("\"playlistID\""))

        // 2. 新增记录保存后重启重载一致。
        let secondRecord = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidB, token: UUID(), trackIDs: [Fixtures.pidB],
            playbackRequested: false, usesUniqueName: true
        )
        store.save([legacyRecord, secondRecord])
        let reloaded = MusicPlaybackContextStore(fileURL: fileA, legacyDefaults: defaults)
        #expect(reloaded.load() == [legacyRecord, secondRecord])
        #expect(reloaded.ownedPlaylistNames().count == 2)

        // 3. relocate 迁移至新目录并清理旧文件。
        let relocated = try store.relocate(to: fileB, records: [legacyRecord, secondRecord])
        #expect(relocated == [legacyRecord, secondRecord])
        #expect(FileManager.default.fileExists(atPath: fileB.path))
        #expect(!FileManager.default.fileExists(atPath: fileA.path))
        #expect(store.load() == [legacyRecord, secondRecord])
        #expect(store.ownedPlaylistNames().count == 2)
    }

    @Test("relocate 合并目标已有历史索引不覆盖，并清理旧 UserDefaults 键且同步内存")
    func relocateMergesTargetIndexAndClearsUserDefaults() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinMusicScript.RelocateMerge.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let dirA = baseDir.appendingPathComponent("dir-a", isDirectory: true)
        let dirB = baseDir.appendingPathComponent("dir-b", isDirectory: true)
        let dirC = baseDir.appendingPathComponent("dir-c", isDirectory: true)
        let sharedToken = UUID()
        let historicalOnly = MusicPlaybackContextOwnership(
            playlistID: "00000000000000C1", token: UUID(), trackIDs: [Fixtures.pidA],
            playbackRequested: true, usesUniqueName: true
        )
        let sharedOlder = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidB, token: sharedToken, trackIDs: [Fixtures.pidB],
            playbackRequested: true, usesUniqueName: true
        )
        let sharedNewer = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidB, token: sharedToken, trackIDs: [Fixtures.pidB, Fixtures.pidA],
            playbackRequested: false, usesUniqueName: true
        )
        let currentOnly = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidA, token: UUID(), trackIDs: [Fixtures.pidA],
            playbackRequested: false, usesUniqueName: true
        )

        MusicPlaybackContextStore(directory: dirB, legacyDefaults: nil).save([historicalOnly, sharedOlder])
        let storeA = MusicPlaybackContextStore(directory: dirA, legacyDefaults: nil)
        storeA.save([sharedNewer, currentOnly])

        let context = MusicPlaybackContext(executor: ContextFixture(), store: storeA)
        try context.relocateStorage(to: dirB)
        let expectedMerged = [historicalOnly, sharedNewer, currentOnly]
        #expect(context.owned == expectedMerged)
        #expect(context.ownedPlaylistNames().count == 3)
        #expect(MusicPlaybackContextStore(directory: dirB, legacyDefaults: nil).load() == expectedMerged)
        #expect(!FileManager.default.fileExists(atPath: dirA.appendingPathComponent(MusicPlaybackContextStore.contextsFileName).path))

        // 从 UserDefaults 后端迁移到已有目标文件：合并保留目标记录并清除旧 UserDefaults 键。
        let (defaults, domain) = isolatedDefaults("relocate-ud")
        defer { defaults.removePersistentDomain(forName: domain) }
        let udStore = MusicPlaybackContextStore(defaults: defaults)
        udStore.save([currentOnly])
        #expect(defaults.data(forKey: MusicPlaybackContextStore.storageKey) != nil)
        MusicPlaybackContextStore(directory: dirC, legacyDefaults: nil).save([historicalOnly])
        let fileC = dirC.appendingPathComponent(MusicPlaybackContextStore.contextsFileName)
        let udMerged = try udStore.relocate(to: fileC, records: [currentOnly])
        #expect(udMerged == [historicalOnly, currentOnly])
        #expect(defaults.data(forKey: MusicPlaybackContextStore.storageKey) == nil)
        #expect(udStore.load() == [historicalOnly, currentOnly])
    }

    @Test("clearIdleManagedPlaylists：进程内 15 秒宽限期跳过，超期或重启后按 Music 真实播放状态判定")
    func clearIdleGraceWindowAndRestartRespectsRealPlayback() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinMusicScript.IdleGrace.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let clock = OSAllocatedUnfairLock(initialState: UInt64(1_000_000_000))
        let fixture = ContextFixture()
        let store = MusicPlaybackContextStore(directory: baseDir, legacyDefaults: nil)
        let context = MusicPlaybackContext(executor: fixture, store: store, nowNanos: { clock.withLock { $0 } })
        let id1 = "00000000000000B1"
        let id2 = "00000000000000B2"
        let id3 = "00000000000000B3"

        // 1. 进程内刚超时：在 15 秒宽限期内直接跳过，不调用 remove。
        fixture.unconfirmedStartError = MusicPlaybackContextError(stage: .currentPlaylist, appleEventCode: -1712)
        #expect(throws: MusicPlaybackContextError.self) {
            try context.play([id1], startingAt: id1, in: .library, shuffleEnabled: false) {}
        }
        let pendingID1 = try #require(context.owned.first?.playlistID)
        clock.withLock { $0 += MusicPlaybackContext.idleCleanupGraceNanos - 1 }
        #expect(try context.clearIdleManagedPlaylists {} == .init(removedCount: 0, skippedPlayingCount: 1))
        #expect(fixture.playlists[pendingID1] != nil && fixture.removedIDs.isEmpty)

        // 2. 超过 15 秒：真在播时由 remove 判定返回 false 保留；空闲时正常清理。
        clock.withLock { $0 += 1 }
        fixture.currentPlaylistID = pendingID1
        #expect(try context.clearIdleManagedPlaylists {} == .init(removedCount: 0, skippedPlayingCount: 1))
        #expect(fixture.playlists[pendingID1] != nil)
        fixture.currentPlaylistID = nil
        #expect(try context.clearIdleManagedPlaylists {} == .init(removedCount: 1, skippedPlayingCount: 0))
        #expect(fixture.playlists.isEmpty && context.owned.isEmpty)

        // 3. 跨重启加载历史 playbackRequested == true 记录：不误判为进程内宽限，按真实播放状态分别清理/保留。
        for id in [id2, id3] {
            #expect(throws: MusicPlaybackContextError.self) {
                try context.play([id], startingAt: id, in: .library, shuffleEnabled: false) {}
            }
        }
        let playingID = try #require(context.owned.first?.playlistID)
        let idleID = try #require(context.owned.last?.playlistID)
        fixture.currentPlaylistID = playingID
        let restarted = MusicPlaybackContext(
            executor: fixture,
            store: MusicPlaybackContextStore(directory: baseDir, legacyDefaults: nil),
            nowNanos: { clock.withLock { $0 } }
        )
        #expect(try restarted.clearIdleManagedPlaylists {} == .init(removedCount: 1, skippedPlayingCount: 1))
        #expect(fixture.playlists[idleID] == nil && fixture.playlists[playingID] != nil)
        #expect(restarted.owned.count == 1 && restarted.owned.first?.playbackRequested == true)
        try restarted.cleanupOnQuit {}
        #expect(fixture.playlists.isEmpty)
    }

    @Test("控制器支持 playbackContextDirectory 初始化、串行迁移及空闲清理不 dispose")
    func controllerDirectoryInitRelocateAndClearIdle() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinMusicScript.CtrlStore.\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let dirA = baseDir.appendingPathComponent("dir-a", isDirectory: true)
        let dirB = baseDir.appendingPathComponent("dir-b", isDirectory: true)
        let fixture = DonorContextFixture()
        let context = MusicPlaybackContext(
            executor: fixture, store: MusicPlaybackContextStore(directory: dirA, legacyDefaults: nil)
        )

        // 建立 3 个上下文：第 1 个空闲、第 2 个正在播放、第 3 个待确认超时。
        let (id1, id2, id3) = ("00000000000000A1", "00000000000000A2", "00000000000000A3")
        try context.play([id1], startingAt: id1, in: .library, shuffleEnabled: false) {}
        try context.play([id2], startingAt: id2, in: .library, shuffleEnabled: false) {}
        fixture.unconfirmedStartError = MusicPlaybackContextError(stage: .currentPlaylist, appleEventCode: -1712)
        #expect(throws: MusicPlaybackContextError.self) {
            try context.play([id3], startingAt: id3, in: .library, shuffleEnabled: false) {}
        }
        fixture.unconfirmedStartError = nil

        let executor = FakeMusicScriptExecutor(repeating: Fixtures.snapshot())
        let controller = MusicScriptPlaybackController(executor: executor, playbackContext: context)
        let summary = try await controller.clearManagedPlaybackPlaylists()
        #expect(summary == MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 2))
        #expect(fixture.playlists.count == 2)

        try await controller.relocatePlaybackContextStorage(to: dirB)
        #expect(FileManager.default.fileExists(atPath: dirB.appendingPathComponent(MusicPlaybackContextStore.contextsFileName).path))
        #expect(!FileManager.default.fileExists(atPath: dirA.appendingPathComponent(MusicPlaybackContextStore.contextsFileName).path))

        try await controller.play()
        #expect(executor.recordedCommands == ["play"])
        controller.dispose()

        let fileBackedController = MusicScriptPlaybackController(
            executor: FakeMusicScriptExecutor(), startsSampler: false, playbackContextDirectory: dirB
        )
        #expect(fileBackedController.playbackContext.ownedPlaylistNames().count == 2)
        fileBackedController.dispose()
    }
}

struct PlaybackContextDonorCopyTests {
    @Test("465 首旋转仅规划 2 段 donor 复制，0 次主来源 append")
    func rotationOf465TracksUsesTwoDonorSegments() throws {
        let ids = (1...465).map { String(format: "%016X", $0) }
        let donor = MusicPlaybackContextOwnership(playlistID: Fixtures.pidA, token: UUID(), trackIDs: ids, usesUniqueName: true)
        let rotated = Array(ids[199...]) + ids[..<199]

        let segments = MusicPlaybackContext.planCopySegments(targetIDs: rotated, primarySource: .library, donors: [donor])
        #expect(segments == [
            .donor(donor, donorRange: 200...465, ids: Array(ids[199...])),
            .donor(donor, donorRange: 1...199, ids: Array(ids[..<199]))
        ])

        let fixture = DonorContextFixture()
        let (defaults, domain) = isolatedDefaults("donor-rotate")
        defer { defaults.removePersistentDomain(forName: domain) }
        let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
        try context.play(ids, startingAt: ids[0], in: .library, shuffleEnabled: false) {}
        let (primaryBefore, donorBefore) = (fixture.appendCount, fixture.donorAppendCount)

        try context.play(ids, startingAt: ids[199], in: .library, shuffleEnabled: false) {}
        #expect(fixture.currentIDs == rotated)
        #expect(fixture.appendCount == primaryBefore, "465 首旋转应全部由 donor 区间复制完成")
        #expect(fixture.donorAppendCount == donorBefore + 3, "266 首拆 256+10 与 199 首共 3 次批量 donor 复制")
    }

    @Test("新增 2 首删 1 首仅对新增走主来源，其余走 donor 连续区间")
    func incrementalEditUsesDonorAndMinimalPrimary() throws {
        let original = (1...465).map { String(format: "%016X", $0) }
        let added = ["1000000000000001", "1000000000000002"]
        var edited = added + original
        edited.remove(at: 2 + 199)

        let fixture = DonorContextFixture()
        let (defaults, domain) = isolatedDefaults("donor-edit")
        defer { defaults.removePersistentDomain(forName: domain) }
        let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
        try context.play(original, startingAt: original[0], in: .library, shuffleEnabled: false) {}
        let primaryBefore = fixture.appendCount

        try context.play(edited, startingAt: edited[0], in: .library, shuffleEnabled: false) {}
        #expect(fixture.currentIDs == edited)
        #expect(fixture.appendCount == primaryBefore + 1)
        #expect(fixture.lastPrimaryAppendIDs == added)
        #expect(fixture.donorAppendCount == 3)
    }

    @Test("多 donor 选择节省最多者，忽略短列表/同源/无连续段；donor 失效无缝回退主来源，严重错误含超时直抛")
    func donorSelectionFallbackAndFatalErrors() throws {
        let ids = (1...20).map { String(format: "%016X", $0) }
        let shortDonor = MusicPlaybackContextOwnership(playlistID: "0000000000000101", token: UUID(), trackIDs: [ids[0]])
        let sameSourceDonor = MusicPlaybackContextOwnership(playlistID: Fixtures.pidB, token: UUID(), trackIDs: ids)
        let smallDonor = MusicPlaybackContextOwnership(playlistID: "0000000000000102", token: UUID(), trackIDs: Array(ids.prefix(5)))
        let largeDonor = MusicPlaybackContextOwnership(playlistID: "0000000000000103", token: UUID(), trackIDs: ids)

        let picked = MusicPlaybackContext.planCopySegments(
            targetIDs: ids, primarySource: .playlist(id: Fixtures.pidB),
            donors: [shortDonor, sameSourceDonor, smallDonor, largeDonor]
        )
        #expect(picked == [.donor(largeDonor, donorRange: 1...20, ids: ids)])

        let reversed = MusicPlaybackContext.planCopySegments(
            targetIDs: Array(ids.reversed()), primarySource: .library, donors: [largeDonor]
        )
        #expect(reversed == [.primary(.library, ids: Array(ids.reversed()))])

        for donorError in [nil as (any Error)?, MusicPlaybackContextError(stage: .append, appleEventCode: -1728)] {
            let fixture = DonorContextFixture()
            let (defaults, domain) = isolatedDefaults("donor-fallback")
            defer { defaults.removePersistentDomain(forName: domain) }
            let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
            try context.play(ids, startingAt: ids[0], in: .library, shuffleEnabled: false) {}
            fixture.donorUnavailable = donorError == nil
            fixture.donorError = donorError
            try context.play(ids, startingAt: ids[10], in: .library, shuffleEnabled: false) {}
            #expect(fixture.currentIDs == Array(ids[10...]) + ids[..<10])
            #expect(fixture.donorAppendCount == 1, "同轮标记失效后后续段直接回退，不重复调用失效 donor")
            #expect(fixture.appendCount >= 2)
        }

        // 取消、权限拒绝(-1743)、Music 未运行(-600)、超时(-1712 / .timeout)必须原样直抛，不可回退主来源。
        let timeoutContextErr = MusicPlaybackContextError(stage: .append, appleEventCode: -1712)
        let fatalErrors: [any Error] = [
            CancellationError(),
            MusicPlaybackContextError(stage: .append, appleEventCode: -1743),
            MusicPlaybackContextError(stage: .append, appleEventCode: -600),
            timeoutContextErr,
            MusicScriptFailure.timeout
        ]
        for fatal in fatalErrors {
            #expect(MusicPlaybackContext.isNonRecoverableDonorError(fatal))
            let fixture = DonorContextFixture()
            let (defaults, domain) = isolatedDefaults("donor-fatal")
            defer { defaults.removePersistentDomain(forName: domain) }
            let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
            try context.play(ids, startingAt: ids[0], in: .library, shuffleEnabled: false) {}
            fixture.donorError = fatal
            let appendsBefore = fixture.appendCount
            do {
                try context.play(ids, startingAt: ids[5], in: .library, shuffleEnabled: false) {}
                Issue.record("严重错误不得静默回退")
            } catch let error as MusicPlaybackContextError where fatal is MusicPlaybackContextError {
                #expect(error == (fatal as? MusicPlaybackContextError))
            } catch let error as MusicScriptFailure where fatal is MusicScriptFailure {
                #expect(error == (fatal as? MusicScriptFailure))
            } catch is CancellationError where fatal is CancellationError {} catch {
                Issue.record("错误类型被掩盖: \(error)")
            }
            #expect(fixture.appendCount == appendsBefore)
        }
    }

    @Test("appendFromDonor 模板使用 10 秒超时、校验 donor 后复制并通过 Music 词典编译")
    func appendFromDonorTemplateCompilesAndValidates() async throws {
        let donor = MusicPlaybackContextOwnership(
            playlistID: Fixtures.pidA, token: UUID(), trackIDs: [Fixtures.pidA, Fixtures.pidB], usesUniqueName: true
        )
        let target = MusicPlaybackContextOwnership(playlistID: Fixtures.pidB, token: UUID(), trackIDs: [], usesUniqueName: true)
        let script = try MusicPlaybackContextScripts.appendFromDonor(
            [Fixtures.pidA, Fixtures.pidB], donorRange: 1...2, from: donor, to: target
        )
        #expect(script.contains("with timeout of 10 seconds") && script.contains("return \"donor-unavailable\""))
        let verifyRange = try #require(script.range(of: "if candidateDonorIDs is not expectedDonorIDs then return \"donor-unavailable\""))
        let duplicateRange = try #require(script.range(of: "duplicate (tracks 1 through 2 of donorPlaylist) to targetPlaylist"))
        #expect(verifyRange.upperBound < duplicateRange.lowerBound)
        try await MusicScriptTestExecution.compile(script)

        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicPlaybackContextScripts.appendFromDonor([Fixtures.pidA], donorRange: 1...2, from: donor, to: target)
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicPlaybackContextScripts.appendFromDonor([Fixtures.pidA], donorRange: 1...1, from: donor, to: donor)
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicPlaybackContextScripts.appendFromDonor(["bad-id"], donorRange: 1...1, from: donor, to: target)
        }
    }
}

struct PlaybackContextTimeoutAndPollingTests {
    @Test("默认保留上限为 2 个上下文；第 3 个时开始有界回收")
    func defaultRetainedCountIsTwo() throws {
        #expect(MusicPlaybackContext.defaultRetainedContextCount == 2)
        let fixture = ContextFixture()
        let (defaults, domain) = isolatedDefaults("retain-two")
        defer { defaults.removePersistentDomain(forName: domain) }
        let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
        for index in 1...2 {
            let id = String(format: "%016X", index)
            try context.play([id], startingAt: id, in: .library, shuffleEnabled: false) {}
        }
        #expect(fixture.playlists.count == 2 && fixture.removedIDs.isEmpty)
        let third = String(format: "%016X", 3)
        try context.play([third], startingAt: third, in: .library, shuffleEnabled: false) {}
        #expect(fixture.playlists.count == 2 && fixture.removedIDs.count == 1)
    }

    @Test("超时后（playbackRequested == true）重试同列表直接复用不重建；shuffle 同理")
    func timeoutReuseDoesNotRebuild() throws {
        let fixture = ContextFixture()
        let (defaults, domain) = isolatedDefaults("timeout-reuse")
        defer { defaults.removePersistentDomain(forName: domain) }
        let context = MusicPlaybackContext(executor: fixture, defaults: defaults)
        let list = [Fixtures.pidA, Fixtures.pidB]

        fixture.unconfirmedStartError = MusicPlaybackContextError(stage: .currentPlaylist, appleEventCode: -1712)
        #expect(throws: MusicPlaybackContextError.self) {
            try context.play(list, startingAt: Fixtures.pidA, in: .library, shuffleEnabled: false) {}
        }
        #expect(fixture.creationCount == 1 && fixture.appendCount == 1)
        fixture.unconfirmedStartError = nil
        try context.play(list, startingAt: Fixtures.pidA, in: .library, shuffleEnabled: false) {}
        #expect(fixture.creationCount == 1 && fixture.appendCount == 1 && fixture.currentIDs == list)

        let shuffleList = ["0000000000000011", "0000000000000012", "0000000000000013"]
        fixture.unconfirmedStartError = MusicPlaybackContextError(stage: .currentPlaylist, appleEventCode: -1712)
        #expect(throws: MusicPlaybackContextError.self) { try context.shuffle(shuffleList, in: .library) {} }
        #expect(fixture.creationCount == 2)
        fixture.unconfirmedStartError = nil
        try context.shuffle(Array(shuffleList.reversed()), in: .library) {}
        #expect(fixture.creationCount == 2 && Set(fixture.currentIDs) == Set(shuffleList))
    }

    @Test("confirmationBody O(1) 检查先于全表读取，shuffleCheck 严格在 memberCheck 后；各脚本超时配置准确")
    func confirmationLightweightShortCircuitsFullRead() async throws {
        let ids = (1...20).map { String(format: "%016X", $0) }
        let body = try MusicPlaybackContextScripts.confirmationBody(
            playlistID: Fixtures.pidB, expectedIDs: ids, selectedID: ids[0], shuffleEnabled: false, orderedMembers: true
        )
        let existsPlaylistIdx = try #require(body.range(of: "(exists current playlist)")).lowerBound
        let existsTrackIdx = try #require(body.range(of: "(exists current track)")).lowerBound
        let playlistIDIdx = try #require(body.range(of: "(persistent ID of current playlist)")).lowerBound
        let countIdx = try #require(body.range(of: "(count of tracks of current playlist)")).lowerBound
        let trackIdx = try #require(body.range(of: "(persistent ID of current track)")).lowerBound
        let playingIdx = try #require(body.range(of: "player state is not playing")).lowerBound
        let fullReadIdx = try #require(body.range(of: "get persistent ID of every track of current playlist")).lowerBound
        let memberCheckIdx = try #require(body.range(of: "if actualIDs is not expectedIDs then return \"mismatch\"")).lowerBound
        let shuffleIdx = try #require(body.range(of: "(shuffle enabled)")).lowerBound
        #expect(existsPlaylistIdx < existsTrackIdx && existsTrackIdx < playlistIDIdx && playlistIDIdx < countIdx)
        #expect(countIdx < trackIdx && trackIdx < playingIdx && playingIdx < fullReadIdx)
        #expect(fullReadIdx < memberCheckIdx && memberCheckIdx < shuffleIdx)

        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, playlistID: Fixtures.pidA) == "pending|0")
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, count: 19) == "mismatch|0")
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, trackID: ids[1]) == "pending-track|0")
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, playing: false) == "pending-playback|0")
        // 同曲目数但成员变动且随机未匹配：必须直接返回 mismatch 而非 pending-shuffle，防止误触发 resetShuffle 死循环。
        let sameCountMutated = Array(ids.prefix(19)) + ["00000000000000FF"]
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, shuffle: true, actualIDs: sameCountMutated) == "mismatch|1")
        let unorderedBody = try MusicPlaybackContextScripts.confirmationBody(
            playlistID: Fixtures.pidB, expectedIDs: ids, selectedID: nil, shuffleEnabled: true, orderedMembers: false
        )
        #expect(try await runConfirmationProbe(
            body: unorderedBody, expectedIDs: ids, shuffle: false, actualIDs: sameCountMutated
        ) == "mismatch|1")
        // 成员完全确认后才检查随机状态。
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids, shuffle: true) == "pending-shuffle|1")
        #expect(try await runConfirmationProbe(body: body, expectedIDs: ids) == "ok|1")

        let ownership = MusicPlaybackContextOwnership(playlistID: Fixtures.pidB, token: UUID(), trackIDs: [Fixtures.pidA])
        for tenSec in try [
            MusicPlaybackContextScripts.start(ownership, at: Fixtures.pidA, shuffleEnabled: false),
            MusicPlaybackContextScripts.playSource(.library, expectedIDs: [Fixtures.pidA], at: Fixtures.pidA),
            MusicPlaybackContextScripts.shuffleSource(.library, expectedIDs: [Fixtures.pidA]),
            MusicPlaybackContextScripts.shuffleManaged(ownership),
            MusicPlaybackContextScripts.replayShuffle(Fixtures.pidB, expectedIDs: [Fixtures.pidA], ownership: ownership),
            MusicPlaybackContextScripts.append([Fixtures.pidA], to: ownership, from: .library)
        ] { #expect(tenSec.contains("with timeout of 10 seconds")) }
        for fourSec in try [
            MusicPlaybackContextScripts.create(token: ownership.token),
            MusicPlaybackContextScripts.confirm(ownership, selectedID: Fixtures.pidA, shuffleEnabled: false),
            MusicPlaybackContextScripts.setShuffle(ownership, enabled: false),
            MusicPlaybackContextScripts.remove(ownership)
        ] { #expect(fourSec.contains("with timeout of 4 seconds")) }
    }

    private func runConfirmationProbe(
        body: String, expectedIDs: [String], playlistID: String = Fixtures.pidB, count: Int? = nil,
        trackID: String? = nil, shuffle: Bool = false, playing: Bool = true, actualIDs: [String]? = nil
    ) async throws -> String? {
        let actual = actualIDs ?? expectedIDs
        let literal = "{" + actual.map { "\"\($0)\"" }.joined(separator: ", ") + "}"
        let instrumented = body
            .replacingOccurrences(of: "(exists current playlist)", with: "hasPlaylist")
            .replacingOccurrences(of: "(exists current track)", with: "hasTrack")
            .replacingOccurrences(of: "(persistent ID of current playlist)", with: "currentPID")
            .replacingOccurrences(of: "(count of tracks of current playlist)", with: "trackCount")
            .replacingOccurrences(of: "(persistent ID of current track)", with: "currentTrackID")
            .replacingOccurrences(of: "(shuffle enabled)", with: "currentShuffle")
            .replacingOccurrences(of: "player state is not playing", with: "not isPlayingNow")
            .replacingOccurrences(of: "get persistent ID of every track of current playlist", with: "my readAllTracks()")
        return try await MusicScriptTestExecution.string("""
            property fullReadCount : 0
            on readAllTracks()
                set fullReadCount to fullReadCount + 1
                return \(literal)
            end readAllTracks
            on probe()
                set hasPlaylist to true
                set hasTrack to true
                set currentPID to "\(playlistID)"
                set trackCount to \(count ?? actual.count)
                set currentTrackID to "\(trackID ?? expectedIDs[0])"
                set currentShuffle to \(shuffle ? "true" : "false")
                set isPlayingNow to \(playing ? "true" : "false")
                \(instrumented)
            end probe
            set statusText to my probe()
            return statusText & "|" & (fullReadCount as text)
            """)
    }
}

private func isolatedDefaults(_ prefix: String) -> (UserDefaults, String) {
    let domain = "ShinMusicScript.\(prefix).\(UUID().uuidString)"
    return (UserDefaults(suiteName: domain)!, domain)
}
