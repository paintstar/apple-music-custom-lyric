import Foundation
import os
import ShinAppleKit
import Testing
@testable import ShinMusicScript

struct MusicLyricsRecoveryControllerTests {
    private static let playlistID = "AABBCCDDEEFF0011"
    private static let pidC = "1122334455667788"

    @Test("场景 1a：写入期间同步掉播自动 Tier 1 恢复曲目、shuffle 与位置（含首次回弹归零补 seek），订阅者全程无 noTrack")
    func syncDropRecoversFirstTrackWithShuffleAndBounceRetry() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 42.0, pid: Fixtures.pidA, duration: 200.0),
            bounceZeroOnce: true
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: true)
        })
        let clock = OSAllocatedUnfairLock(initialState: Int64(1_000))
        let controllerBox = OSAllocatedUnfairLock<MusicScriptPlaybackController?>(initialState: nil)
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            // 模拟写入期间 Music 同步丢弃 current track，并发生并发采样
            executor.dropToNoTrack()
            clock.withLock { $0 += 100 }
            controllerBox.withLock { $0 }?.refreshOnce()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 42.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .playlist(id: Self.playlistID), priorShuffleEnabled: true
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        controllerBox.withLock { $0 = controller }
        defer { controllerBox.withLock { $0 = nil } }
        let received = OSAllocatedUnfairLock(initialState: [PlaybackSnapshot]())
        let sub = controller.subscribe { snap in received.withLock { $0.append(snap) } }
        defer { sub.cancel() }

        controller.refreshOnce()
        #expect(controller.snapshot().status == .playing)
        #expect(controller.snapshot().positionMs == 42_000)

        let outcome = try await controller.writeCustomLyrics("第一句原创歌词", for: Fixtures.refA, overwriteExisting: true)
        #expect(outcome == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))
        #expect(recoverer.restartCallCount == 1)
        #expect(recoverer.fallbackCallCount == 0)
        #expect(recoverer.restoredShuffles == [true])
        // 首次 seek 回弹到 0.1s 触发了一次补 seek
        #expect(executor.recordedSeekTargets == [42.0, 42.0])
        #expect(controller.snapshot().status == .playing)
        #expect(controller.snapshot().trackRef == Fixtures.refA)
        #expect(controller.snapshot().positionMs == 42_000)
        #expect(received.withLock { $0.allSatisfy { $0.status != .noTrack && $0.status != .idle } })
    }

    @Test("场景 1b & 1c：Tier 1 返回 not_first 时走 Tier 2 歌单上下文恢复；无歌单来源时走 Tier 3 兜底")
    func tier2PlaylistContextAndTier3Fallback() async throws {
        // Tier 2：用户歌单中非首曲 -> 读取单列 persistentIDs -> playbackContext.play 恢复
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 65.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let contextExec = FakeTier2ContextExecutor { pid in
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
        }
        let suiteName = "ShinMusicScript.lyricsRecovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let context = MusicPlaybackContext(executor: contextExec, defaults: defaults)
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .notFirst })
        let reader = DetailedLyricsWriteReaderFixture(
            playlistIDs: [Fixtures.pidB, Fixtures.pidA, Self.pidC]
        ) { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 65.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .playlist(id: Self.playlistID), priorShuffleEnabled: false
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, playbackContext: context, libraryReader: reader,
            lyricsRecoverer: recoverer, lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()
        _ = try await controller.writeCustomLyrics("晴空与纸船", for: Fixtures.refA, overwriteExisting: true)
        #expect(recoverer.restartCallCount == 1)
        #expect(reader.recordedReadIDsCount == 1)
        #expect(contextExec.playCalls.count == 1)
        #expect(contextExec.playCalls[0].startID == Fixtures.pidA)
        #expect(recoverer.fallbackCallCount == 0)
        #expect(controller.snapshot().positionMs == 65_000)

        // Tier 3：无 priorPlaylist 时直接走 playTrackFallback
        let fallbackExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 28.0, pid: Fixtures.pidA, duration: 180.0)
        )
        let fallbackRecoverer = FakeLyricsPlaybackRecoverer(
            restartHandler: { _, _, _, _ in .notFirst },
            fallbackHandler: { pid, _, _ in fallbackExec.startPlaying(pid: pid, position: 0, duration: 180.0) }
        )
        let fallbackReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            fallbackExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 28.0, priorDurationSeconds: 180.0,
                    priorPlaylist: nil, priorShuffleEnabled: nil
                )
            )
        }
        let fallbackController = MusicScriptPlaybackController(
            executor: fallbackExec, libraryReader: fallbackReader,
            lyricsRecoverer: fallbackRecoverer, lyricsRecoveryTiming: .fastTest
        )
        fallbackController.refreshOnce()
        _ = try await fallbackController.writeCustomLyrics("微风拂过海岸", for: Fixtures.refA, overwriteExisting: true)
        #expect(fallbackRecoverer.fallbackCallCount == 1)
        #expect(fallbackController.snapshot().positionMs == 28_000)
    }

    @Test("场景 2：原先暂停态写入后同步掉播，恢复到原位置并重新 pause，不意外放声且无 noTrack")
    func pausedSyncDropRestoresPositionAndRePauses() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.paused, position: 55.5, pid: Fixtures.pidA, duration: 210.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            executor.startPlaying(pid: pid, position: 0, duration: 210.0)
            return .started(previousShuffle: false)
        })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .matched)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .paused, priorPositionSeconds: 55.5, priorDurationSeconds: 210.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer, lyricsRecoveryTiming: .fastTest
        )
        let received = OSAllocatedUnfairLock(initialState: [PlaybackSnapshot]())
        let sub = controller.subscribe { snap in received.withLock { $0.append(snap) } }
        defer { sub.cancel() }

        controller.refreshOnce()
        #expect(controller.snapshot().status == .paused)

        _ = try await controller.writeCustomLyrics("静夜窗灯", for: Fixtures.refA, overwriteExisting: true)
        #expect(executor.recordedSeekTargets == [55.5])
        let pauseIndex = try #require(executor.recordedCommands.firstIndex(of: "pause"))
        let seekIndex = try #require(executor.recordedCommands.firstIndex(of: "seek"))
        #expect(pauseIndex < seekIndex)
        #expect(controller.snapshot().status == .paused)
        #expect(controller.snapshot().trackRef == Fixtures.refA)
        #expect(controller.snapshot().positionMs == 55_500)
        #expect(received.withLock { $0.allSatisfy { $0.status != .noTrack && $0.status != .idle } })
    }

    @Test("场景 3：写入后 200ms 异步掉播（resumed -> 后续采样 noCurrentTrack）触发一次性延迟恢复，订阅者全程无 noTrack")
    func delayedAsyncDropTriggersOneShotRecoveryWithoutFlicker() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 73.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: false)
        })
        let clock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .resumed, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 73.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        let received = OSAllocatedUnfairLock(initialState: [PlaybackSnapshot]())
        let sub = controller.subscribe { snap in received.withLock { $0.append(snap) } }
        defer { sub.cancel() }

        controller.refreshOnce()
        // 写入返回 resumed，150ms 内仍正常在播，writeCustomLyrics 正常返回并挂起 watchingPostWrite
        _ = try await controller.writeCustomLyrics("远方的云影", for: Fixtures.refA, overwriteExisting: true)
        #expect(recoverer.restartCallCount == 0)

        // 200ms 时 Music 落盘完成导致异步掉播
        clock.withLock { $0 += 200 }
        executor.dropToNoTrack()
        controller.refreshOnce()
        // 恢复期间再次采样仍为 noCurrentTrack -> 只抑制不二次触发
        clock.withLock { $0 += 50 }
        controller.refreshOnce()

        await controller.waitForActiveLyricsRecovery()

        #expect(recoverer.restartCallCount == 1)
        #expect(executor.recordedSeekTargets == [73.0])
        #expect(controller.snapshot().status == .playing)
        #expect(controller.snapshot().trackRef == Fixtures.refA)
        #expect(controller.snapshot().positionMs == 73_000)
        #expect(received.withLock { $0.allSatisfy { $0.status != .noTrack && $0.status != .idle } })
    }

    @Test("场景 4：保护期内用户手动 stop 或 next 时 userPlaybackActionEpoch 立即生效，绝不反抢用户操作")
    func userStopAndNextOverrideProtectionWithoutFightingBack() async throws {
        // 4a. 写后观察窗口内用户主动 stop -> 不抑制 .noTrack、不触发恢复
        let stopExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 30.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let stopRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in
            .started(previousShuffle: false)
        })
        let stopReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .resumed, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 30.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let stopController = MusicScriptPlaybackController(
            executor: stopExec, libraryReader: stopReader, lyricsRecoverer: stopRecoverer, lyricsRecoveryTiming: .fastTest
        )
        stopController.refreshOnce()
        _ = try await stopController.writeCustomLyrics("微光初照", for: Fixtures.refA, overwriteExisting: true)
        try await stopController.stop()
        #expect(stopController.snapshot().status == .noTrack)
        #expect(stopRecoverer.restartCallCount == 0)

        // 4b. 恢复进行中途用户主动 next -> 中止恢复，不 seek/不回切旧曲，稳稳落在新曲 pidB
        let enteredRecovery = MusicTestSignal()
        let releaseRecovery = DispatchSemaphore(value: 0)
        defer { releaseRecovery.signal() }
        let nextExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 30.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let nextRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, checkCancel in
            enteredRecovery.signal()
            _ = releaseRecovery.wait(timeout: .now() + 5)
            try checkCancel()
            return .started(previousShuffle: false)
        })
        let nextReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .resumed, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 30.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let nextClock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let nextController = MusicScriptPlaybackController(
            executor: nextExec, libraryReader: nextReader, lyricsRecoverer: nextRecoverer,
            sampleTime: { nextClock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        nextController.refreshOnce()
        _ = try await nextController.writeCustomLyrics("微光初照", for: Fixtures.refA, overwriteExisting: true)

        nextExec.dropToNoTrack()
        nextController.refreshOnce()
        #expect(await enteredRecovery.wait(timeout: .seconds(5)))

        let epochBeforeNext = nextController.currentUserPlaybackActionEpoch
        let nextTask = Task { try await nextController.next() }
        // 观测 userPlaybackActionEpoch 递增（短让出协作线程避免自旋饿死 nextTask）后放行恢复线程
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while nextController.currentUserPlaybackActionEpoch == epochBeforeNext && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(nextController.currentUserPlaybackActionEpoch > epochBeforeNext)
        releaseRecovery.signal()
        try await nextTask.value
        await nextController.waitForActiveLyricsRecovery()

        #expect(nextController.snapshot().trackRef == Fixtures.refB)
        #expect(nextExec.recordedSeekTargets.isEmpty)
    }
}

extension MusicLyricsRecoveryControllerTests {
    @Test("场景 5：接近自然播完（duration - position <= 1.2s）时不强行重播，正常清理保护")
    func nearNaturalEndDoesNotForceRestart() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 199.1, pid: Fixtures.pidA, duration: 200.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in
            .started(previousShuffle: false)
        })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 199.1, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer, lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()
        _ = try await controller.writeCustomLyrics("曲终余韵", for: Fixtures.refA, overwriteExisting: true)
        #expect(recoverer.restartCallCount == 0)
        #expect(recoverer.fallbackCallCount == 0)
        #expect(executor.recordedSeekTargets.isEmpty)

        // 保护已清理，后续采样应如实反映自然停止
        controller.refreshOnce()
        #expect(controller.snapshot().status == .noTrack)
    }

    @Test("场景 6：已有歌词冲突或写非当前曲目无掉播时，绝不触发恢复或干扰当前播放")
    func existingConflictAndNonActiveTrackDoNotInterfere() async throws {
        // 6a. existing_lyrics 冲突（playbackPreservation == nil）
        let conflictExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 40.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let conflictRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .started(previousShuffle: false) })
        let conflictReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(
                    persistentID: pid,
                    status: .skippedExistingLyrics(existingPreview: "原有歌词", cloudStatus: .uploaded)
                ),
                playbackPreservation: nil
            )
        }
        let conflictController = MusicScriptPlaybackController(
            executor: conflictExec, libraryReader: conflictReader,
            lyricsRecoverer: conflictRecoverer, lyricsRecoveryTiming: .fastTest
        )
        conflictController.refreshOnce()
        let skipped = try await conflictController.writeCustomLyrics("新歌词", for: Fixtures.refA, overwriteExisting: false)
        if case .skippedExistingLyrics = skipped.status {} else {
            Issue.record("预期返回 skippedExistingLyrics")
        }
        #expect(conflictRecoverer.restartCallCount == 0)
        #expect(conflictRecoverer.fallbackCallCount == 0)
        #expect(conflictExec.recordedCommands.isEmpty)

        // 6b. 写非当前曲目 pidB，当前曲目 pidA 正常在播（intact）-> 不短等阻塞、不触发恢复、窗口到期后释放
        let otherExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 50.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let otherRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .started(previousShuffle: false) })
        let clock = OSAllocatedUnfairLock(initialState: Int64(20_000))
        let otherReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .intact, targetPersistentID: pid, activePersistentID: Fixtures.pidA,
                    priorState: .playing, priorPositionSeconds: 50.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let otherController = MusicScriptPlaybackController(
            executor: otherExec, libraryReader: otherReader, lyricsRecoverer: otherRecoverer,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        otherController.refreshOnce()
        let otherWritten = try await otherController.writeCustomLyrics("另一首歌词", for: Fixtures.refB, overwriteExisting: true)
        #expect(otherWritten == MusicLyricsWriteOutcome(persistentID: Fixtures.pidB, status: .written(cloudStatus: .uploaded)))
        otherExec.startPlaying(pid: Fixtures.pidA, position: 51.0, duration: 200.0)
        clock.withLock { $0 += 1_000 }
        otherController.refreshOnce()
        #expect(otherController.snapshot().positionMs == 51_000)
        #expect(otherRecoverer.restartCallCount == 0)
        #expect(otherRecoverer.fallbackCallCount == 0)
        #expect(otherExec.recordedCommands.isEmpty)
    }
}
