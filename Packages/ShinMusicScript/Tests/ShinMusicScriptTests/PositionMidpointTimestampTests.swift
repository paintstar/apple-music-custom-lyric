import Foundation
import Testing
import ShinAppleKit
@testable import ShinMusicScript

// MARK: - playerPosition 就地单调中点打标测试

private final class FakeSBTrack: NSObject, SBMusicTrackProtocol {
    private let persistentIDs: [String]
    private var idReadIndex = 0
    private let titleDelayMs: UInt32

    init(persistentIDs: [String], titleDelayMs: UInt32 = 0) {
        self.persistentIDs = persistentIDs
        self.titleDelayMs = titleDelayMs
    }

    @objc var persistentID: String {
        let index = min(idReadIndex, persistentIDs.count - 1)
        idReadIndex += 1
        return persistentIDs[index]
    }

    @objc var name: String {
        if titleDelayMs > 0 {
            usleep(titleDelayMs * 1_000)
        }
        return "测试曲目甲"
    }

    @objc var artist: String { "测试歌手乙" }
    @objc var album: String { "测试专辑丙" }
    @objc var duration: Double { 180.0 }
}

private final class FakeSBApplication: NSObject, SBMusicApplicationProtocol {
    private let stateValue: Int
    private let positionValue: Double
    private let positionDelayMs: UInt32
    var positionReadCompletedAtMs: Int64 = 0

    init(
        state: Int = MusicScriptPlayerState.playing,
        position: Double = 42.5,
        positionDelayMs: UInt32 = 0
    ) {
        self.stateValue = state
        self.positionValue = position
        self.positionDelayMs = positionDelayMs
    }

    @objc var playerState: Int { stateValue }

    @objc var playerPosition: Double {
        if positionDelayMs > 0 {
            usleep(positionDelayMs * 1_000)
        }
        positionReadCompletedAtMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        return positionValue
    }
}

private final class FakeSBApplicationWithoutPosition: NSObject, SBMusicApplicationProtocol {
    @objc var playerState: Int { MusicScriptPlayerState.playing }
}

private final class MidpointDelayingExecutor: MusicScriptExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private let postPositionDelayMs: UInt32
    private var recordedMidpointMs: Int64?

    init(postPositionDelayMs: UInt32) {
        self.postPositionDelayMs = postPositionDelayMs
    }

    var lastMidpointMs: Int64? { lock.withLock { recordedMidpointMs } }

    func readSnapshot() -> MusicSnapshotOutcome {
        let before = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        usleep(4_000)
        let after = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let midpoint = before + (after - before) / 2
        lock.withLock { recordedMidpointMs = midpoint }
        usleep(postPositionDelayMs * 1_000)
        return Fixtures.snapshot(position: 25.0, positionSampledAtMonotonicMs: midpoint)
    }

    func play() throws {}
    func pause() throws {}
    func nextTrack() throws {}
    func previousTrack() throws {}
    func seek(toSeconds seconds: Double) throws {}
    func playPersistentID(_ persistentID: String) throws {}
}

struct PositionMidpointTimestampTests {

    @Test("ScriptingBridgeExecutor.readTrackSnapshot 在读取 playerPosition 处就地打标单调中点")
    func scriptingBridgeMarksPositionMidpointBeforeSubsequentFields() throws {
        let executor = ScriptingBridgeExecutor()
        let app = FakeSBApplication(position: 64.25, positionDelayMs: 12)
        let track = FakeSBTrack(persistentIDs: [Fixtures.pidA, Fixtures.pidA], titleDelayMs: 45)

        let beforeCallMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let outcome = executor.readTrackSnapshot(app: app, trackObject: track)
        let afterCallMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)

        guard case .snapshot(let raw) = outcome else {
            Issue.record("期望返回 .snapshot，实际 \(outcome)")
            return
        }
        let midpoint = try #require(raw.positionSampledAtMonotonicMs)
        #expect(raw.positionSeconds == 64.25)
        #expect(midpoint >= beforeCallMs)
        #expect(midpoint <= app.positionReadCompletedAtMs)
        // 后续 name 读取耗时 45ms，中点时刻应显著早于整个快照结束时刻。
        #expect(afterCallMs - midpoint >= 30)
    }

    @Test("playerPosition 不可用时不填写 positionSampledAtMonotonicMs，且不破坏同批身份一致性校验")
    func nilPositionAndIdentityChangePreserved() {
        let executor = ScriptingBridgeExecutor()

        let missingPosApp = FakeSBApplicationWithoutPosition()
        let stableTrack = FakeSBTrack(persistentIDs: [Fixtures.pidA, Fixtures.pidA])
        let missingOutcome = executor.readTrackSnapshot(app: missingPosApp, trackObject: stableTrack)
        guard case .snapshot(let raw) = missingOutcome else {
            Issue.record("期望返回 .snapshot，实际 \(missingOutcome)")
            return
        }
        #expect(raw.positionSeconds == nil)
        #expect(raw.positionSampledAtMonotonicMs == nil)

        let changingApp = FakeSBApplication(position: 10.0)
        let changingTrack = FakeSBTrack(persistentIDs: [Fixtures.pidA, Fixtures.pidB])
        let changedOutcome = executor.readTrackSnapshot(app: changingApp, trackObject: changingTrack)
        #expect(changedOutcome == .identityChangedDuringRead)
    }

    @Test("默认单调时钟下控制器采纳有效中点时刻，消除后置 AE 滞后且保留完整 requestDurationMs")
    func controllerUsesPositionMidpointWithDefaultClock() throws {
        let executor = MidpointDelayingExecutor(postPositionDelayMs: 40)
        let controller = MusicScriptPlaybackController(
            executor: executor,
            samplingIntervalMs: 60_000,
            startsSampler: false
        )

        #expect(controller.refreshOnce())
        let snapshot = controller.snapshot()
        let midpoint = try #require(executor.lastMidpointMs)
        #expect(snapshot.sampledAtMonotonicMs == midpoint)
        #expect(snapshot.requestDurationMs >= 30)
        #expect(snapshot.positionMs == 25_000)
    }

    @Test("非法或超前中点时刻回退至采样结束时刻，切歌丢弃批次后仍正常采纳下一帧中点")
    func invalidOrFutureMidpointFallsBackAndIdentityChangeSafe() {
        let nowMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let validMidpoint = nowMs - 15
        let futureMidpoint = nowMs + 60_000

        let executor = FakeMusicScriptExecutor(outcomes: [
            Fixtures.snapshot(position: 10.0, positionSampledAtMonotonicMs: 0),
            Fixtures.snapshot(position: 11.0, positionSampledAtMonotonicMs: futureMidpoint),
            .identityChangedDuringRead,
            Fixtures.snapshot(position: 12.0, pid: Fixtures.pidB, positionSampledAtMonotonicMs: validMidpoint)
        ])
        let controller = MusicScriptPlaybackController(
            executor: executor,
            samplingIntervalMs: 60_000,
            startsSampler: false
        )

        controller.refreshOnce()
        #expect(controller.snapshot().sampledAtMonotonicMs >= nowMs)

        controller.refreshOnce()
        let afterFuture = controller.snapshot()
        #expect(afterFuture.sampledAtMonotonicMs < futureMidpoint)
        #expect(afterFuture.sampledAtMonotonicMs >= nowMs)

        controller.refreshOnce()
        #expect(controller.snapshot().positionMs == 11_000)

        controller.refreshOnce()
        let finalSnapshot = controller.snapshot()
        #expect(finalSnapshot.trackRef == Fixtures.refB)
        #expect(finalSnapshot.sampledAtMonotonicMs == validMidpoint)
    }

    @Test("注入自定义 sampleTime 时行为零变化：忽略快照内置中点时刻")
    func customSampleTimeIgnoresSnapshotMidpoint() {
        let executor = FakeMusicScriptExecutor(outcomes: [
            Fixtures.snapshot(position: 15.0, positionSampledAtMonotonicMs: 1_234),
            Fixtures.snapshot(position: 16.0, positionSampledAtMonotonicMs: 2_345)
        ])
        let controller = MusicScriptPlaybackController(executor: executor, sampleTime: { 9_000 })

        controller.refreshOnce()
        #expect(controller.snapshot().sampledAtMonotonicMs == 9_000)
        #expect(controller.snapshot().requestDurationMs == 0)

        let directOverrideController = MusicScriptPlaybackController(
            executor: executor,
            samplingIntervalMs: 60_000,
            startsSampler: false
        )
        directOverrideController.sampleTime = { 8_500 }
        directOverrideController.refreshOnce()
        #expect(directOverrideController.snapshot().sampledAtMonotonicMs == 8_500)
    }
}
