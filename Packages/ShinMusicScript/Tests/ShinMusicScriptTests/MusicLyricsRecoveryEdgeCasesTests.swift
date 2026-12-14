import Foundation
import os
import ShinAppleKit
import Testing
@testable import ShinMusicScript

struct MusicLyricsRecoveryEdgeCasesTests {
    private static let playlistID = "AABBCCDDEEFF0011"

    @Test("C1：recovering 期间后台采样读到同曲 playing @ 0:00 被抑制，直到恢复完成后才发布最终位置")
    func suppressesZeroPlayingDuringRecoveryUntilFinalRefresh() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 42.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let clock = OSAllocatedUnfairLock(initialState: Int64(1_000))
        let controllerBox = OSAllocatedUnfairLock<MusicScriptPlaybackController?>(initialState: nil)
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            // 起播瞬间 Music 回到 0:00，在 seek 前发生后台采样
            executor.startPlaying(pid: pid, position: 0.0, duration: 200.0)
            clock.withLock { $0 += 30 }
            controllerBox.withLock { $0 }?.refreshOnce()
            return .started(previousShuffle: false)
        })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 42.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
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
        _ = try await controller.writeCustomLyrics("晴空手记", for: Fixtures.refA, overwriteExisting: true)

        let positions = received.withLock { $0.compactMap(\.positionMs) }
        #expect(!positions.contains(0))
        #expect(controller.snapshot().positionMs == 42_000)
        #expect(controller.snapshot().status == .playing)
    }

    @Test("150ms 观察窗口内异步掉播直接衔接恢复；静默吞 play 停在 paused 时自动补播且不改 epoch")
    func observationWindowHandlesImmediateDropAndSwallowedPlay() async throws {
        // 1. 150ms 观察窗口内掉播 -> writeCustomLyrics 返回前即完成恢复
        let dropExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 33.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let dropRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            dropExec.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: false)
        })
        let dropReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            // 写完返回 resumed，但在观察窗口采样前 Music 异步掉播
            dropExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .resumed, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 33.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let dropClock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let dropController = MusicScriptPlaybackController(
            executor: dropExec, libraryReader: dropReader, lyricsRecoverer: dropRecoverer,
            sampleTime: { dropClock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        dropController.refreshOnce()
        _ = try await dropController.writeCustomLyrics("微光初照", for: Fixtures.refA, overwriteExisting: true)
        #expect(dropRecoverer.restartCallCount == 1)
        #expect(dropController.snapshot().status == .playing)
        #expect(dropController.snapshot().positionMs == 33_000)

        // 2. resumed + playing 但 Music 静默吞 play 仍卡在 paused -> 自动补发 executor.play()
        let swallowedExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 48.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let swallowedRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .notFirst })
        let swallowedReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            swallowedExec.setOutcome(Fixtures.snapshot(
                state: MusicScriptPlayerState.paused, position: 48.0, pid: pid, duration: 200.0
            ))
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .resumed, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 48.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let swallowedClock = OSAllocatedUnfairLock(initialState: Int64(20_000))
        let swallowedController = MusicScriptPlaybackController(
            executor: swallowedExec, libraryReader: swallowedReader, lyricsRecoverer: swallowedRecoverer,
            sampleTime: { swallowedClock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        swallowedController.refreshOnce()
        let epochBefore = swallowedController.currentUserPlaybackActionEpoch
        _ = try await swallowedController.writeCustomLyrics("海风长歌", for: Fixtures.refA, overwriteExisting: true)
        #expect(swallowedExec.recordedCommands == ["play"])
        #expect(swallowedController.snapshot().status == .playing)
        #expect(swallowedController.currentUserPlaybackActionEpoch == epochBefore)
    }

    @Test("C2：并发双写引用计数 inFlight 互不误删，且非法参数预校验绝不污染保护态")
    func concurrentInFlightReferenceCountingAndInvalidPrecheck() async throws {
        let firstEntered = MusicTestSignal()
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondEntered = MusicTestSignal()
        let releaseSecond = DispatchSemaphore(value: 0)
        defer {
            releaseFirst.signal()
            releaseSecond.signal()
        }
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 20.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let callIndex = OSAllocatedUnfairLock(initialState: 0)
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            let current = callIndex.withLock { value -> Int in
                value += 1
                return value
            }
            if current == 1 {
                firstEntered.signal()
                _ = releaseFirst.wait(timeout: .now() + 5)
                throw MusicScriptFailure.timeout
            }
            secondEntered.signal()
            _ = releaseSecond.wait(timeout: .now() + 5)
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: nil
            )
        }
        let clock = OSAllocatedUnfairLock(initialState: Int64(30_000))
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()

        // 非法参数在安装保护前直接拒绝，不残留 inFlight
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.writeCustomLyrics("   ", for: Fixtures.refA, overwriteExisting: true)
        }
        #expect(controller.currentLyricsWriteReadback == nil)

        // 第一路写入进入 readQueue 并持有 token A
        let firstTask = Task.detached(priority: .userInitiated) {
            try await controller.writeCustomLyrics("歌词甲", for: Fixtures.refA, overwriteExisting: true)
        }
        #expect(await firstEntered.wait(timeout: .seconds(5)))

        // 第二路写入并发排队并合并 token B（此时 tokens.count == 2）
        let secondTask = Task.detached(priority: .userInitiated) {
            try await controller.writeCustomLyrics("歌词乙", for: Fixtures.refB, overwriteExisting: true)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (controller.currentLyricsWriteReadback?.inFlightTokens.count ?? 0) < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(controller.currentLyricsWriteReadback?.inFlightTokens.count == 2)

        // 第一路抛错退出，第二路进入执行中：只移除 token A，第二路的 inFlight 保护仍生效并抑制 noTrack
        releaseFirst.signal()
        _ = await firstTask.result
        #expect(await secondEntered.wait(timeout: .seconds(5)))
        #expect(controller.currentLyricsWriteReadback?.inFlightTokens.count == 1)
        executor.dropToNoTrack()
        controller.refreshOnce()
        #expect(controller.snapshot().status == .playing)

        // 放行第二路，完成后引用计数归零，保护释放
        releaseSecond.signal()
        _ = try await secondTask.value
        #expect(controller.currentLyricsWriteReadback == nil)
    }

    @Test("C2：调用方取消 writeCustomLyrics 时仅结束等待，后台恢复任务继续完成暂停与随机还原")
    func callerCancellationDoesNotTruncateDetachedRecovery() async throws {
        let enteredRecovery = MusicTestSignal()
        let releaseRecovery = DispatchSemaphore(value: 0)
        defer { releaseRecovery.signal() }
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.paused, position: 60.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            enteredRecovery.signal()
            _ = releaseRecovery.wait(timeout: .now() + 5)
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: true)
        })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .paused, priorPositionSeconds: 60.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: true
                )
            )
        }
        let clock = OSAllocatedUnfairLock(initialState: Int64(40_000))
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()

        let writeTask = Task { try await controller.writeCustomLyrics("风穿过长街", for: Fixtures.refA, overwriteExisting: true) }
        #expect(await enteredRecovery.wait(timeout: .seconds(5)))

        // 取消调用方写入任务：writeTask 立刻提前返回已成功结局，但恢复任务不被取消
        writeTask.cancel()
        let outcome = try await writeTask.value
        #expect(outcome == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))

        // 放行恢复任务，验证其完整恢复 shuffle、seek 60s 并重新 pause
        releaseRecovery.signal()
        await controller.waitForActiveLyricsRecovery()
        #expect(recoverer.restoredShuffles == [true])
        #expect(executor.recordedSeekTargets == [60.0])
        #expect(controller.snapshot().status == .paused)
        #expect(controller.snapshot().positionMs == 60_000)
    }

    @Test("I4：低位置 targetSeconds = 1.0s 遭遇零点回弹（0.1s）仍准确触发补 seek")
    func lowTargetPositionCatchesZeroBounceAndRetriesSeek() async throws {
        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 1.0, pid: Fixtures.pidA, duration: 200.0),
            bounceZeroOnce: true
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: false)
        })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 1.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer, lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()
        _ = try await controller.writeCustomLyrics("开场第一句", for: Fixtures.refA, overwriteExisting: true)
        #expect(executor.recordedSeekTargets == [1.0, 1.0])
        #expect(controller.snapshot().positionMs == 1_000)
    }

    @Test("I2 & I3：暂停恢复中 seek 失败仍兜底 re-pause；tier1DisabledShuffle 在 priorShuffle=nil 与超时时仍还原 shuffle")
    func pausedSeekFailureRePausesAndTierOneShuffleAlwaysRestores() async throws {
        // 1. paused 曲目恢复中 seek 失败且意外变为 playing -> defer 兜底重新 pause
        let failSeekExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.paused, position: 50.0, pid: Fixtures.pidA, duration: 200.0),
            failSeekError: MusicScriptFailure.timeout,
            unpauseOnSeekFailure: true
        )
        let failSeekRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            failSeekExec.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: false)
        })
        let failSeekReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            failSeekExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .paused, priorPositionSeconds: 50.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let failSeekController = MusicScriptPlaybackController(
            executor: failSeekExec, libraryReader: failSeekReader,
            lyricsRecoverer: failSeekRecoverer, lyricsRecoveryTiming: .fastTest
        )
        failSeekController.refreshOnce()
        _ = try await failSeekController.writeCustomLyrics("深夜灯火", for: Fixtures.refA, overwriteExisting: true)
        #expect(failSeekController.snapshot().status == .paused)
        #expect(failSeekExec.recordedCommands.filter { $0 == "pause" }.count >= 2)

        // 2. priorShuffleEnabled == nil 且就绪等待超时（一直 noTrack）-> 仍按 tier1DisabledShuffle 还原 shuffle
        let timeoutExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 40.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let timeoutRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in
            // 保持掉播状态模拟就绪等待超时
            .started(previousShuffle: true)
        })
        let timeoutReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            timeoutExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 40.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .playlist(id: Self.playlistID), priorShuffleEnabled: nil
                )
            )
        }
        let shortTimeoutTiming = MusicLyricsRecoveryTiming(
            postWriteObservationDelayNs: 5_000_000,
            readinessTimeout: .milliseconds(25),
            readinessPollInterval: 0.005,
            seekConfirmTimeout: .milliseconds(25),
            seekConfirmPollInterval: 0.005
        )
        let timeoutController = MusicScriptPlaybackController(
            executor: timeoutExec, libraryReader: timeoutReader,
            lyricsRecoverer: timeoutRecoverer, lyricsRecoveryTiming: shortTimeoutTiming
        )
        timeoutController.refreshOnce()
        _ = try await timeoutController.writeCustomLyrics("微雨黄昏", for: Fixtures.refA, overwriteExisting: true)
        #expect(timeoutRecoverer.restoredShuffles == [true])
    }
}

extension MusicLyricsRecoveryEdgeCasesTests {
    @Test("I5 & Minor 9：批量写入不缩短同曲 2.5s 观察窗口，新写入自然播完清理旧 watch")
    func batchKeepsWatchDeadlineAndNaturalEndClearsOldWatch() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 30.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let phase = OSAllocatedUnfairLock(initialState: 0)
        let batchReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            let step = phase.withLock { v -> Int in v += 1; return v }
            let action: MusicLyricsPlaybackPreservation.Action = (step == 1) ? .resumed : .intact
            let targetPID = (step == 1) ? Fixtures.pidA : Fixtures.pidB
            let pos = (step == 1) ? 30.0 : (step == 2 ? 30.2 : 199.2)
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: action, targetPersistentID: targetPID, activePersistentID: Fixtures.pidA,
                    priorState: .playing, priorPositionSeconds: pos, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let batchController = MusicScriptPlaybackController(
            executor: exec, libraryReader: batchReader,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        batchController.refreshOnce()
        // 第一首写当前曲 A -> 截止时间 10_000 + 2_500 = 12_500
        _ = try await batchController.writeCustomLyrics("歌词一", for: Fixtures.refA, overwriteExisting: true)
        // 100ms 后写非当前曲 B（默认 1.5s 截止 11_600）-> 保留原截止 12_500（窗口剩余 2_400）
        clock.withLock { $0 += 100 }
        _ = try await batchController.writeCustomLyrics("歌词二", for: Fixtures.refB, overwriteExisting: true)
        if case .watchingPostWrite(_, let armedAt, let windowMs, _) = batchController.currentLyricsWriteReadback?.mode {
            #expect(armedAt + windowMs == 12_500)
        } else {
            Issue.record("预期保留同曲 watchingPostWrite 保护")
        }
        // 第三次写入观测到临近自然播完 -> 立即清理同曲旧 watchingPostWrite
        _ = try await batchController.writeCustomLyrics("歌词三", for: Fixtures.refB, overwriteExisting: true)
        #expect(batchController.currentLyricsWriteReadback == nil)
    }

    @Test("I6：playTrack 与 playTrackRef 在读取曲目列表前即刻抢占恢复并清空保护")
    func playTrackAndPlayTrackRefPreemptBeforeReadingTracks() async throws {
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 30.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let preemptedBeforeRead = OSAllocatedUnfairLock(initialState: [Bool]())
        let controllerRef = OSAllocatedUnfairLock<MusicScriptPlaybackController?>(initialState: nil)
        let preemptReader = DetailedLyricsWriteReaderFixture(
            tracksHandler: { _ in
                let cleared = controllerRef.withLock { $0?.currentLyricsWriteReadback == nil }
                preemptedBeforeRead.withLock { $0.append(cleared) }
                throw MusicLibraryError.sourceUnavailable
            },
            resultProvider: { pid, _, _ in
                MusicLyricsWriteExecutionResult(
                    outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                    playbackPreservation: MusicLyricsPlaybackPreservation(
                        action: .intact, targetPersistentID: Fixtures.pidB, activePersistentID: Fixtures.pidA,
                        priorState: .playing, priorPositionSeconds: 40.0, priorDurationSeconds: 200.0,
                        priorPlaylist: .library, priorShuffleEnabled: false
                    )
                )
            }
        )
        let preemptController = MusicScriptPlaybackController(
            executor: exec, libraryReader: preemptReader, lyricsRecoveryTiming: .fastTest
        )
        controllerRef.withLock { $0 = preemptController }
        defer { controllerRef.withLock { $0 = nil } }

        preemptController.refreshOnce()
        _ = try await preemptController.writeCustomLyrics("歌词四", for: Fixtures.refB, overwriteExisting: true)
        #expect(preemptController.currentLyricsWriteReadback != nil)
        let epochBeforePlayTrack = preemptController.currentUserPlaybackActionEpoch
        _ = try? await preemptController.playTrack(Fixtures.refB, in: .library)
        #expect(preemptController.currentUserPlaybackActionEpoch > epochBeforePlayTrack)

        _ = try await preemptController.writeCustomLyrics("歌词五", for: Fixtures.refB, overwriteExisting: true)
        #expect(preemptController.currentLyricsWriteReadback != nil)
        let epochBeforePlayRef = preemptController.currentUserPlaybackActionEpoch
        _ = try? await preemptController.playTrackRef(Fixtures.refB)
        #expect(preemptController.currentUserPlaybackActionEpoch > epochBeforePlayRef)
        #expect(preemptedBeforeRead.withLock { $0 } == [true, true])
    }
}
