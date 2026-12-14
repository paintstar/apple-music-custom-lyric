import Foundation
import os
import ShinAppleKit
import Testing
@testable import ShinMusicScript

struct MusicLyricsRecoveryFinalizationTests {
    @Test("Important：Recovery 1 收尾 sampleOnceAsync 期间，新写入 dropped 不误 join 旧任务而是发起 Recovery 2")
    func finalizingSampleDoesNotSwallowNewDroppedWriteRecovery() async throws {
        let enteredFinalizeSample = MusicTestSignal()
        let releaseFinalizeSample = DispatchSemaphore(value: 0)
        defer { releaseFinalizeSample.signal() }

        let executor = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 40.0, pid: Fixtures.pidA, duration: 200.0)
        )
        let controllerBox = OSAllocatedUnfairLock<MusicScriptPlaybackController?>(initialState: nil)
        let finalizeIntercepted = OSAllocatedUnfairLock(initialState: false)
        let restartCount = OSAllocatedUnfairLock(initialState: 0)

        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            let count = restartCount.withLock { v -> Int in v += 1; return v }
            executor.startPlaying(pid: pid, position: 0, duration: 200.0)
            if count == 1 {
                // Recovery 1 起播完成后安装拦截：等其清理 .recovering 进入 sampleOnceAsync 时卡住握手
                executor.setOnReadSnapshot {
                    let isFinalizing = controllerBox.withLock { $0?.currentLyricsWriteReadback == nil }
                    guard isFinalizing else { return }
                    let shouldBlock = finalizeIntercepted.withLock { already -> Bool in
                        guard !already else { return false }
                        already = true
                        return true
                    }
                    guard shouldBlock else { return }
                    executor.setOnReadSnapshot(nil)
                    enteredFinalizeSample.signal()
                    _ = releaseFinalizeSample.wait(timeout: .now() + 5)
                }
            }
            return .started(previousShuffle: false)
        })

        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            executor.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .playing, priorPositionSeconds: 40.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: false
                )
            )
        }
        let clock = OSAllocatedUnfairLock(initialState: Int64(10_000))
        let controller = MusicScriptPlaybackController(
            executor: executor, libraryReader: reader, lyricsRecoverer: recoverer,
            sampleTime: { clock.withLock { $0 } }, lyricsRecoveryTiming: .fastTest
        )
        controllerBox.withLock { $0 = controller }
        defer { controllerBox.withLock { $0 = nil } }

        controller.refreshOnce()

        // 发起 Write 1 -> 触发 Recovery 1，并在 Recovery 1 进入 sampleOnceAsync 收尾时挂起
        let writeOne = Task.detached(priority: .userInitiated) {
            try await controller.writeCustomLyrics("第一段歌词", for: Fixtures.refA, overwriteExisting: true)
        }
        #expect(await enteredFinalizeSample.wait(timeout: .seconds(5)))

        // Recovery 1 正在收尾采样期间发起 Write 2（返回 .dropped）：应立即登记新 .recovering，而非误 join 收尾中的 Recovery 1
        let writeTwo = Task.detached(priority: .userInitiated) {
            try await controller.writeCustomLyrics("第二段歌词", for: Fixtures.refA, overwriteExisting: true)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.currentLyricsWriteReadback?.isRecovering != true && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(controller.currentLyricsWriteReadback?.isRecovering == true)

        // 放行 Recovery 1 的收尾采样，验证 Recovery 2 完整执行（restartCallCount == 2）
        releaseFinalizeSample.signal()
        _ = try await writeOne.value
        _ = try await writeTwo.value
        await controller.waitForActiveLyricsRecovery()

        #expect(recoverer.restartCallCount == 2)
        #expect(controller.snapshot().status == .playing)
        #expect(controller.snapshot().positionMs == 40_000)
    }

    @Test("Minor 1 & 2：原暂停曲目先止声再恢复 shuffle；seek 抛 CancellationError 时未抢占仍由 defer 兜底 pause")
    func pausedStopsAudioBeforeShuffleAndCompensatesAfterSeekCancellation() async throws {
        // 1. paused + tier1DisabledShuffle -> 事件顺序严格满足 pause 先于 restoreShuffle 先于 seek
        let timeline = OSAllocatedUnfairLock(initialState: [String]())
        let orderExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.paused, position: 52.0, pid: Fixtures.pidA, duration: 200.0),
            onCommand: { cmd in timeline.withLock { $0.append(cmd) } }
        )
        let orderRecoverer = FakeLyricsPlaybackRecoverer(
            restartHandler: { pid, _, _, _ in
                orderExec.startPlaying(pid: pid, position: 0, duration: 200.0)
                return .started(previousShuffle: true)
            },
            restoreShuffleHandler: { enabled in
                timeline.withLock { $0.append("restoreShuffle:\(enabled)") }
            }
        )
        let orderReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            orderExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .paused, priorPositionSeconds: 52.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: true
                )
            )
        }
        let orderController = MusicScriptPlaybackController(
            executor: orderExec, libraryReader: orderReader, lyricsRecoverer: orderRecoverer, lyricsRecoveryTiming: .fastTest
        )
        orderController.refreshOnce()
        _ = try await orderController.writeCustomLyrics("静谧夜色", for: Fixtures.refA, overwriteExisting: true)

        let events = timeline.withLock { $0 }
        let pauseIdx = try #require(events.firstIndex(of: "pause"))
        let shuffleIdx = try #require(events.firstIndex(of: "restoreShuffle:true"))
        let seekIdx = try #require(events.firstIndex(of: "seek"))
        #expect(pauseIdx < shuffleIdx)
        #expect(shuffleIdx < seekIdx)
        #expect(orderController.snapshot().status == .paused)

        // 2. seek 因瞬态 -1728 抛出 CancellationError 且意外恢复播放，但用户未抢占 -> defer 仍兜底 re-pause
        let cancelSeekExec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.paused, position: 52.0, pid: Fixtures.pidA, duration: 200.0),
            failSeekError: CancellationError(),
            unpauseOnSeekFailure: true
        )
        let cancelSeekRecoverer = FakeLyricsPlaybackRecoverer(restartHandler: { pid, _, _, _ in
            cancelSeekExec.startPlaying(pid: pid, position: 0, duration: 200.0)
            return .started(previousShuffle: true)
        })
        let cancelSeekReader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            cancelSeekExec.dropToNoTrack()
            return MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(persistentID: pid, status: .written(cloudStatus: .uploaded)),
                playbackPreservation: MusicLyricsPlaybackPreservation(
                    action: .dropped, targetPersistentID: pid, activePersistentID: pid,
                    priorState: .paused, priorPositionSeconds: 52.0, priorDurationSeconds: 200.0,
                    priorPlaylist: .library, priorShuffleEnabled: true
                )
            )
        }
        let cancelSeekController = MusicScriptPlaybackController(
            executor: cancelSeekExec, libraryReader: cancelSeekReader,
            lyricsRecoverer: cancelSeekRecoverer, lyricsRecoveryTiming: .fastTest
        )
        cancelSeekController.refreshOnce()
        _ = try await cancelSeekController.writeCustomLyrics("秋风落叶", for: Fixtures.refA, overwriteExisting: true)
        #expect(cancelSeekRecoverer.restoredShuffles == [true])
        #expect(cancelSeekExec.recordedCommands.filter { $0 == "pause" }.count >= 2)
        #expect(cancelSeekController.snapshot().status == .paused)
    }
}
