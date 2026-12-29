import Foundation
import ShinAppleKit
import Testing
@testable import ShinAppServices

@Suite("LyricsAudioLatencyCompensator 音频输出延迟补偿测试")
struct LyricsAudioLatencyCompensatorTests {

    private static let trackAlpha = "music-script:persistent:ALPHA00000000001"
    private static let trackBeta = "music-script:persistent:BETA000000000002"
    private static let docAlpha = UUID(uuidString: "10000000-2000-3000-4000-500000000001")!

    private func makeSnapshot(
        trackRef: String? = LyricsAudioLatencyCompensatorTests.trackAlpha,
        trackEpoch: Int = 1,
        sessionEpoch: Int = 1,
        positionMs: Int64?,
        status: PlayerStatus = .playing,
        sampledAtMonotonicMs: Int64 = 1_000
    ) -> PlaybackSnapshot {
        PlaybackSnapshot(
            trackEpoch: trackEpoch,
            title: "虚构示例曲目",
            artist: "虚构演奏者",
            positionMs: positionMs,
            durationMs: 240_000,
            status: status,
            sessionEpoch: sessionEpoch,
            trackRef: trackRef,
            sampledAtMonotonicMs: sampledAtMonotonicMs
        )
    }

    private func makeSmoothContext(
        isPlaying: Bool = true,
        trackEpoch: Int = 1,
        trackKey: String = LyricsAudioLatencyCompensatorTests.trackAlpha
    ) -> KaraokeSmoothClock.Context {
        KaraokeSmoothClock.Context(
            isPlaying: isPlaying,
            trackEpoch: trackEpoch,
            trackKey: trackKey,
            documentId: Self.docAlpha,
            userDelayMs: 0
        )
    }

    // MARK: - 延迟换算与默认提供方

    @Test("computeOutputLatencyMs：蓝牙、内置声卡、非法采样率与超大帧数钳位")
    func computeOutputLatencyMsCoversNormalAndEdgeCases() {
        // 高延迟蓝牙：19_104 + 512 帧 @ 44.1kHz -> 444.807ms -> 445ms
        let bluetoothMs = LyricsAudioLatencyCompensator.computeOutputLatencyMs(
            sampleRate: 44_100,
            deviceLatencyFrames: 19_104,
            safetyOffsetFrames: 0,
            bufferFrameSize: 512,
            streamLatencyFrames: 0
        )
        #expect(bluetoothMs == 445)

        // 内置声卡：60 + 48 + 512 + 183 帧 @ 48kHz -> 16.729ms -> 17ms
        let builtInMs = LyricsAudioLatencyCompensator.computeOutputLatencyMs(
            sampleRate: 48_000,
            deviceLatencyFrames: 60,
            safetyOffsetFrames: 48,
            bufferFrameSize: 512,
            streamLatencyFrames: 183
        )
        #expect(builtInMs == 17)

        // 零、负、NaN、无穷大采样率返回 0
        for badRate in [0.0, -48_000.0, .nan, .infinity, -.infinity] {
            let result = LyricsAudioLatencyCompensator.computeOutputLatencyMs(
                sampleRate: badRate,
                deviceLatencyFrames: 512,
                safetyOffsetFrames: 48,
                bufferFrameSize: 512,
                streamLatencyFrames: 128
            )
            #expect(result == 0)
        }

        // 超大异常帧数与极小采样率均安全钳位至 2_000ms 不溢出
        let hugeFrames = LyricsAudioLatencyCompensator.computeOutputLatencyMs(
            sampleRate: 44_100,
            deviceLatencyFrames: .max,
            safetyOffsetFrames: .max,
            bufferFrameSize: .max,
            streamLatencyFrames: .max
        )
        #expect(hugeFrames == LyricsAudioLatencyCompensator.maxOutputLatencyMs)

        let tinyRateOverflow = LyricsAudioLatencyCompensator.computeOutputLatencyMs(
            sampleRate: 1e-308,
            deviceLatencyFrames: .max,
            safetyOffsetFrames: 0,
            bufferFrameSize: 0,
            streamLatencyFrames: 0
        )
        #expect(tinyRateOverflow == LyricsAudioLatencyCompensator.maxOutputLatencyMs)

        // clampedLatencyMs 与 ZeroAudioOutputLatencyProvider
        #expect(LyricsAudioLatencyCompensator.clampedLatencyMs(-50) == 0)
        #expect(LyricsAudioLatencyCompensator.clampedLatencyMs(445) == 445)
        #expect(LyricsAudioLatencyCompensator.clampedLatencyMs(9_999) == 2_000)

        let zeroProvider = ZeroAudioOutputLatencyProvider()
        #expect(zeroProvider.currentOutputLatencyMs == 0)
        zeroProvider.stop()
    }

    // MARK: - 连续播放、曲首等待期与中途附着

    @Test("曲首 [0, latency) 钳位与 outputLatencyHoldMs 倒计数，越过后连续扣延迟")
    func trackStartHoldsAtZeroThenSubtractsLatency() {
        var compensator = LyricsAudioLatencyCompensator()
        let latency: Int64 = 445

        let startSnap = makeSnapshot(positionMs: 0, sampledAtMonotonicMs: 1_000)
        compensator.observe(snapshot: startSnap)
        #expect(compensator.floorPositionMs == 0)

        // 曲首等待期倒计数
        let hold100 = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 100, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(hold100 == PlaybackEstimate(positionMs: 0, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 345))
        #expect(hold100.isHoldingOutputLatency)

        let hold444 = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 444, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(hold444 == PlaybackEstimate(positionMs: 0, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 1))

        // 刚好达到 latency：结束等待并恢复外推状态
        let boundary = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 445, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(boundary == PlaybackEstimate(positionMs: 0, isExtrapolated: true, isStale: false, outputLatencyHoldMs: 0))
        #expect(!boundary.isHoldingOutputLatency)

        // 连续播放扣除延迟（快照与估计一致）
        let steadySnap = makeSnapshot(positionMs: 12_445, sampledAtMonotonicMs: 13_445)
        compensator.observe(snapshot: steadySnap)
        #expect(compensator.compensate(snapshot: steadySnap, outputLatencyMs: latency).positionMs == 12_000)

        let steadyEst = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 12_545, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(steadyEst == PlaybackEstimate(positionMs: 12_100, isExtrapolated: true, isStale: false, outputLatencyHoldMs: 0))
    }

    @Test("中途附着已有播放曲目：floor 保持 0，立即对齐 raw - latency")
    func midTrackAttachAlignsDirectlyWithoutHold() {
        var compensator = LyricsAudioLatencyCompensator()
        let snap = makeSnapshot(positionMs: 45_000, sampledAtMonotonicMs: 5_000)
        compensator.observe(snapshot: snap)
        #expect(compensator.floorPositionMs == 0)

        let compensatedSnap = compensator.compensate(snapshot: snap, outputLatencyMs: 445)
        #expect(compensatedSnap.positionMs == 44_555)

        let compensatedEst = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 45_100, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: 445
        )
        #expect(compensatedEst == PlaybackEstimate(positionMs: 44_655, isExtrapolated: true, isStale: false, outputLatencyHoldMs: 0))
    }

    // MARK: - 显式跳转、外部拖动与暂停恢复

    @Test("显式正向/反向 seek 与跨曲跳播：落地锁定下界不倒退，失配超限自动放弃")
    func explicitSeekForwardBackwardAndMismatchRecovery() {
        var compensator = LyricsAudioLatencyCompensator()
        let latency: Int64 = 445

        compensator.observe(snapshot: makeSnapshot(positionMs: 10_000, sampledAtMonotonicMs: 1_000))

        // 显式正向 seek 至 60_000：在容差内确认落地
        compensator.recordExplicitSeek(toMs: 60_000, trackKey: Self.trackAlpha, trackEpoch: 1, sessionEpoch: 1)
        #expect(compensator.floorPositionMs == 60_000)
        // 旧位置滞后样本（1 次失配）保留待确认下界
        compensator.observe(snapshot: makeSnapshot(positionMs: 10_200, sampledAtMonotonicMs: 1_200))
        #expect(compensator.floorPositionMs == 60_000)
        // 落地样本 60_100（在 ±800ms 容差内）确认并消费待确认目标
        compensator.observe(snapshot: makeSnapshot(positionMs: 60_100, sampledAtMonotonicMs: 1_400))
        #expect(compensator.floorPositionMs == 60_000)
        let holdAfterForward = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 60_150, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(holdAfterForward == PlaybackEstimate(positionMs: 60_000, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 295))

        // 显式反向 seek 至 20_000
        compensator.recordExplicitSeek(toMs: 20_000, trackKey: Self.trackAlpha, trackEpoch: 1, sessionEpoch: 1)
        compensator.observe(snapshot: makeSnapshot(positionMs: 20_050, sampledAtMonotonicMs: 2_000))
        #expect(compensator.floorPositionMs == 20_000)

        // 跨曲跳播（trackEpoch 递增且 trackKey 匹配）：保留目标下界
        compensator.recordExplicitSeek(toMs: 35_000, trackKey: Self.trackBeta, trackEpoch: 2, sessionEpoch: 1)
        compensator.observe(snapshot: makeSnapshot(
            trackRef: Self.trackBeta,
            trackEpoch: 3,
            positionMs: 35_120,
            sampledAtMonotonicMs: 2_400
        ))
        #expect(compensator.floorPositionMs == 35_000)

        // 连续 3 次失配样本后自动放弃待确认目标，回落到当前样本位置
        compensator.recordExplicitSeek(toMs: 90_000, trackKey: Self.trackBeta, trackEpoch: 3, sessionEpoch: 1)
        compensator.observe(snapshot: makeSnapshot(
            trackRef: Self.trackBeta, trackEpoch: 3, positionMs: 36_000, sampledAtMonotonicMs: 2_800
        ))
        compensator.observe(snapshot: makeSnapshot(
            trackRef: Self.trackBeta, trackEpoch: 3, positionMs: 36_400, sampledAtMonotonicMs: 3_200
        ))
        #expect(compensator.floorPositionMs == 90_000)
        compensator.observe(snapshot: makeSnapshot(
            trackRef: Self.trackBeta, trackEpoch: 3, positionMs: 36_800, sampledAtMonotonicMs: 3_600
        ))
        #expect(compensator.floorPositionMs == 36_800)
    }

    @Test("外部拖动进度（后退与大幅前跳）刷新下界，正常前进不误触")
    func externalBackwardAndForwardScrubUpdatesFloor() {
        var compensator = LyricsAudioLatencyCompensator()
        compensator.observe(snapshot: makeSnapshot(positionMs: 30_000, sampledAtMonotonicMs: 1_000))
        #expect(compensator.floorPositionMs == 0)

        // 正常推进 400ms：不刷新下界
        compensator.observe(snapshot: makeSnapshot(positionMs: 30_400, sampledAtMonotonicMs: 1_400))
        #expect(compensator.floorPositionMs == 0)

        // 外部后退超过 150ms 阈值
        compensator.observe(snapshot: makeSnapshot(positionMs: 15_000, sampledAtMonotonicMs: 1_800))
        #expect(compensator.floorPositionMs == 15_000)

        // 外部大幅前跳（经过 400ms，位置跳变 +40_000 > 400 + 1_200）
        compensator.observe(snapshot: makeSnapshot(positionMs: 55_000, sampledAtMonotonicMs: 2_200))
        #expect(compensator.floorPositionMs == 55_000)
    }

    @Test("暂停保持原值、恢复播放不倒退，以及显式 seek 失败清理与陈旧态行为")
    func pauseResumeClearFailedSeekAndStaleSemantics() {
        var compensator = LyricsAudioLatencyCompensator()
        let latency: Int64 = 445

        compensator.observe(snapshot: makeSnapshot(positionMs: 20_000, status: .playing, sampledAtMonotonicMs: 1_000))
        // 暂停态原样返回，不扣延迟
        let pausedSnap = makeSnapshot(positionMs: 20_300, status: .paused, sampledAtMonotonicMs: 1_300)
        compensator.observe(snapshot: pausedSnap)
        #expect(compensator.compensate(snapshot: pausedSnap, outputLatencyMs: latency).positionMs == 20_300)

        let pausedEst = PlaybackEstimate(positionMs: 20_300, isExtrapolated: false, isStale: false)
        #expect(compensator.compensate(estimate: pausedEst, isPlaying: false, outputLatencyMs: latency) == pausedEst)

        // 恢复播放：floor 锚定恢复点 20_300，扣延迟不倒退并进入等待期
        let resumedSnap = makeSnapshot(positionMs: 20_300, status: .playing, sampledAtMonotonicMs: 2_000)
        compensator.observe(snapshot: resumedSnap)
        #expect(compensator.floorPositionMs == 20_300)
        #expect(compensator.compensate(snapshot: resumedSnap, outputLatencyMs: latency).positionMs == 20_300)
        let resumeHold = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 20_400, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(resumeHold == PlaybackEstimate(positionMs: 20_300, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 345))

        // 陈旧估计不输出 holdMs
        let staleEst = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 20_400, isExtrapolated: false, isStale: true),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(staleEst == PlaybackEstimate(positionMs: 20_300, isExtrapolated: false, isStale: true, outputLatencyHoldMs: 0))

        // 显式 seek 失败后 clearPendingExplicitSeek 释放高位下界，不卡死播放
        compensator.recordExplicitSeek(toMs: 80_000, trackKey: Self.trackAlpha, trackEpoch: 1, sessionEpoch: 1)
        #expect(compensator.floorPositionMs == 80_000)
        compensator.clearPendingExplicitSeek(currentRawPositionMs: 21_000, outputLatencyMs: latency)
        #expect(compensator.floorPositionMs == 20_555)
        let afterClear = compensator.compensate(
            estimate: PlaybackEstimate(positionMs: 21_000, isExtrapolated: true, isStale: false),
            isPlaying: true,
            outputLatencyMs: latency
        )
        #expect(afterClear == PlaybackEstimate(positionMs: 20_555, isExtrapolated: true, isStale: false, outputLatencyHoldMs: 0))

        // currentRawPositionMs == nil 时回退至 0；reset 彻底归零
        compensator.recordExplicitSeek(toMs: 50_000, trackKey: Self.trackAlpha, trackEpoch: 1, sessionEpoch: 1)
        compensator.clearPendingExplicitSeek(currentRawPositionMs: nil, outputLatencyMs: latency)
        #expect(compensator.floorPositionMs == 0)

        compensator.reset()
        #expect(compensator == LyricsAudioLatencyCompensator())
    }

    // MARK: - KaraokeSmoothClock 120Hz 联动

    @Test("与 KaraokeSmoothClock 联动：等待期内 120Hz 稳锁 floor，结束后首帧无缝推进")
    func smoothClockLocksDuringLatencyHoldAndAdvancesSeamlesslyAfter() throws {
        var compensator = LyricsAudioLatencyCompensator()
        var interp = InterpolatedPlaybackClock()
        var smooth = KaraokeSmoothClock()
        let ctx = makeSmoothContext()
        let latency: Int64 = 445

        // 从 10_000 显式跳转落地，进入 445ms 输出缓冲等待期
        compensator.observe(snapshot: makeSnapshot(positionMs: 1_000, sampledAtMonotonicMs: 0))
        compensator.recordExplicitSeek(toMs: 10_000, trackKey: Self.trackAlpha, trackEpoch: 1, sessionEpoch: 1)
        compensator.observe(snapshot: makeSnapshot(positionMs: 10_000, sampledAtMonotonicMs: 1_000))
        interp.apply(sample: PlaybackSample(positionMs: 10_000, sampledAtMonotonicMs: 1_000, isPlaying: true, trackEpoch: 1))

        let frameIntervalMs = 1_000.0 / 120.0
        var lastHoldVisual: Double?
        var firstReleaseVisual: Double?
        var releaseFrameNowMs: Double?

        // 连续运行 70 帧（约 583ms），跨越 445ms 等待边界
        for frame in 0..<70 {
            let preciseNow = 1_000.0 + Double(frame) * frameIntervalMs
            let intNow = Int64(preciseNow.rounded())
            let rawEstimate = interp.estimate(nowMonotonicMs: intNow)
            let compensated = compensator.compensate(
                estimate: rawEstimate,
                isPlaying: true,
                outputLatencyMs: latency
            )
            let rawVisual = smooth.step(
                estimate: compensated,
                preciseNowMonotonicMs: preciseNow,
                context: ctx
            )
            let visual = try #require(rawVisual)

            if compensated.isHoldingOutputLatency {
                #expect(visual == 10_000.0)
                lastHoldVisual = visual
            } else if firstReleaseVisual == nil {
                firstReleaseVisual = visual
                releaseFrameNowMs = preciseNow
                // 首帧立即向前无缝推进，既不回跳也不出现大跳变
                #expect(visual > 10_000.0)
                #expect(visual - 10_000.0 <= frameIntervalMs * 1.25)
            } else {
                // 等待期结束后持续严格单调推进
                let previous = try #require(lastHoldVisual)
                #expect(visual >= previous)
            }
            lastHoldVisual = visual
        }

        #expect(firstReleaseVisual != nil)
        let releaseTime = try #require(releaseFrameNowMs)
        #expect(releaseTime >= 1_445.0)
        #expect(releaseTime < 1_460.0)
    }
}
