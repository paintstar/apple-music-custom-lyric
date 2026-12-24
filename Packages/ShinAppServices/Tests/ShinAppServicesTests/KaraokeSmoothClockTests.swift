import Foundation
import Testing
@testable import ShinAppServices

// 展示层丝滑平滑时钟单测：全部使用注入单调时钟，不依赖真实计时器。
struct KaraokeSmoothClockTests {

    private func makeContext(
        isPlaying: Bool = true,
        trackEpoch: Int = 1,
        trackKey: String = "music:pid:0A1B2C3D4E5F6071",
        documentId: UUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        userDelayMs: Int64 = 0
    ) -> KaraokeSmoothClock.Context {
        KaraokeSmoothClock.Context(
            isPlaying: isPlaying,
            trackEpoch: trackEpoch,
            trackKey: trackKey,
            documentId: documentId,
            userDelayMs: userDelayMs
        )
    }

    // MARK: - 连续 60/120fps 平滑推进

    @Test("60fps 与 120fps 连续播放：无漂移、无跳变且保留双精度连续性")
    func steady60And120FpsProgressionHasZeroBias() {
        for frameStepMs in [Int64(16), Int64(8)] {
            var smooth = KaraokeSmoothClock()
            var interp = InterpolatedPlaybackClock()
            let ctx = makeContext()

            interp.apply(sample: PlaybackSample(
                positionMs: 10_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 1
            ))

            var previous: Double?
            for frame in 0...60 {
                let nowMs = Int64(frame) * frameStepMs
                let estimate = interp.estimate(nowMonotonicMs: nowMs)
                let visual = smooth.step(estimate: estimate, nowMonotonicMs: nowMs, context: ctx)
                #expect(visual == Double(10_000 + nowMs))
                if let prev = previous, let current = visual {
                    #expect(current - prev == Double(frameStepMs))
                }
                previous = visual
            }
        }
    }

    // MARK: - 锁相速率倍率

    @Test("锁相倍率：死区内为 1.0，小偏差至多 ±6%，中等偏差连续加大至 ±25% 且对偏差单调连续")
    func rateMultiplierIsGentleContinuousAndBounded() {
        #expect(KaraokeSmoothClock.rateMultiplier(forError: 0) == 1.0)
        #expect(KaraokeSmoothClock.rateMultiplier(forError: 5) == 1.0)
        #expect(KaraokeSmoothClock.rateMultiplier(forError: -5) == 1.0)
        // 典型 400ms 采样相位抖动 ±40ms：速率变化不超过 ±6%
        let plus40 = KaraokeSmoothClock.rateMultiplier(forError: 40)
        let minus40 = KaraokeSmoothClock.rateMultiplier(forError: -40)
        #expect(abs(plus40 - (1.0 + 34.0 / 800.0)) < 1e-12)
        #expect(abs(minus40 - (1.0 - 34.0 / 800.0)) < 1e-12)
        for err in stride(from: -120.0, through: 120.0, by: 1.0) {
            let rate = KaraokeSmoothClock.rateMultiplier(forError: err)
            #expect(abs(rate - 1.0) <= KaraokeSmoothClock.gentleMaxRateDelta + 1e-12)
        }
        // 中等偏差上限 ±25%，且整个区间对偏差单调、无突变
        #expect(abs(KaraokeSmoothClock.rateMultiplier(forError: 260) - 1.25) < 1e-12)
        #expect(abs(KaraokeSmoothClock.rateMultiplier(forError: -260) - 0.75) < 1e-12)
        var previous = KaraokeSmoothClock.rateMultiplier(forError: -260)
        for err in stride(from: -259.5, through: 260.0, by: 0.5) {
            let rate = KaraokeSmoothClock.rateMultiplier(forError: err)
            #expect(rate >= previous - 1e-12)
            #expect(rate - previous < 0.01)
            previous = rate
        }
    }

    // MARK: - ±40ms 采样抖动：单调不倒退、速率变化不可察觉

    @Test("正偏差 +40ms 抖动：以至多 +6% 温和加速追平且不瞬移")
    func positiveJitterCatchesUpSmoothlyWithoutTeleport() throws {
        var smooth = KaraokeSmoothClock()
        var interp = InterpolatedPlaybackClock()
        let ctx = makeContext()

        interp.apply(sample: PlaybackSample(
            positionMs: 10_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 1
        ))
        // 稳定推进到 t=384ms
        for stepIndex in 0...24 {
            let nowMs = Int64(stepIndex) * 16
            _ = smooth.step(estimate: interp.estimate(nowMonotonicMs: nowMs), nowMonotonicMs: nowMs, context: ctx)
        }
        #expect(smooth.visualPositionMs == 10_384.0)

        // t=400ms 到达新样本，超前 +40ms（权威位置 10_440 而非 10_400）
        interp.apply(sample: PlaybackSample(
            positionMs: 10_440, sampledAtMonotonicMs: 400, isPlaying: true, trackEpoch: 1
        ))
        let firstRaw = smooth.step(
            estimate: interp.estimate(nowMonotonicMs: 400),
            nowMonotonicMs: 400,
            context: ctx
        )
        let firstCatchUp = try #require(firstRaw)
        let expectedFirst = 10_384.0 + 16.0 * KaraokeSmoothClock.rateMultiplier(forError: 40)
        #expect(abs(firstCatchUp - expectedFirst) < 1e-9)
        #expect(firstCatchUp > 10_400.0)
        #expect(firstCatchUp < 10_440.0)
        // 保留亚毫秒双精度小数
        #expect(firstCatchUp.truncatingRemainder(dividingBy: 1.0) > 0)

        // 继续播放 60 帧：单调渐进收敛，帧增量不超过 +6%，绝不反超
        var last = firstCatchUp
        for stepIndex in 1...60 {
            let nowMs = 400 + Int64(stepIndex) * 16
            if stepIndex % 25 == 0 {
                interp.apply(sample: PlaybackSample(
                    positionMs: 10_440 + Int64(stepIndex) * 16,
                    sampledAtMonotonicMs: nowMs,
                    isPlaying: true,
                    trackEpoch: 1
                ))
            }
            let estimate = interp.estimate(nowMonotonicMs: nowMs)
            let stepped = smooth.step(estimate: estimate, nowMonotonicMs: nowMs, context: ctx)
            let visual = try #require(stepped)
            #expect(visual > last)
            #expect(visual - last <= 16.0 * (1.0 + KaraokeSmoothClock.gentleMaxRateDelta) + 1e-9)
            #expect(visual <= Double(estimate.positionMs!) + KaraokeSmoothClock.maxLeadMs)
            last = visual
        }
        let finalTarget = Double(interp.estimate(nowMonotonicMs: 400 + 60 * 16).positionMs!)
        #expect(finalTarget - last < 40.0)
        #expect(finalTarget - last > 0)
    }

    @Test("负偏差 -40ms 与反复 ±40ms 抖动：严格单调、帧速率始终在 ±6% 内且持续收敛")
    func negativeAndAlternatingJitterStayStrictlyMonotonicWithoutStall() throws {
        var smooth = KaraokeSmoothClock()
        var interp = InterpolatedPlaybackClock()
        let ctx = makeContext()

        interp.apply(sample: PlaybackSample(
            positionMs: 20_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 1
        ))
        for stepIndex in 0...24 {
            let nowMs = Int64(stepIndex) * 16
            _ = smooth.step(estimate: interp.estimate(nowMonotonicMs: nowMs), nowMonotonicMs: nowMs, context: ctx)
        }
        #expect(smooth.visualPositionMs == 20_384.0)

        // t=400ms 新样本落后 -40ms（权威位置 20_360 而非 20_400）
        interp.apply(sample: PlaybackSample(
            positionMs: 20_360, sampledAtMonotonicMs: 400, isPlaying: true, trackEpoch: 1
        ))
        let slowedRaw = smooth.step(
            estimate: interp.estimate(nowMonotonicMs: 400),
            nowMonotonicMs: 400,
            context: ctx
        )
        let slowed = try #require(slowedRaw)
        let expectedSlowed = 20_384.0 + 16.0 * KaraokeSmoothClock.rateMultiplier(forError: -40)
        #expect(abs(slowed - expectedSlowed) < 1e-9)
        #expect(slowed - 20_384.0 >= 16.0 * (1.0 - KaraokeSmoothClock.gentleMaxRateDelta) - 1e-9)

        // 连续多轮 400ms 采样夹杂 ±40ms 抖动：全程严格单调，帧增量受 [0.94x, 1.06x] 约束
        let jitterSequence: [Int64] = [-40, 40, -35, 30, -40, 0]
        var last = slowed
        var nowMs: Int64 = 400
        var maxAbsError = 0.0
        for (round, jitter) in jitterSequence.enumerated() {
            let sampleAt = Int64(round + 2) * 400
            while nowMs < sampleAt {
                nowMs += 16
                if nowMs == sampleAt {
                    interp.apply(sample: PlaybackSample(
                        positionMs: 20_000 + sampleAt + jitter,
                        sampledAtMonotonicMs: sampleAt,
                        isPlaying: true,
                        trackEpoch: 1
                    ))
                }
                let estimate = interp.estimate(nowMonotonicMs: nowMs)
                let stepped = smooth.step(estimate: estimate, nowMonotonicMs: nowMs, context: ctx)
                let visual = try #require(stepped)
                let delta = visual - last
                #expect(delta >= 16.0 * (1.0 - KaraokeSmoothClock.gentleMaxRateDelta) - 1e-9)
                #expect(delta <= 16.0 * (1.0 + KaraokeSmoothClock.gentleMaxRateDelta) + 1e-9)
                #expect(visual <= Double(estimate.positionMs!) + KaraokeSmoothClock.maxLeadMs)
                maxAbsError = max(maxAbsError, abs(Double(estimate.positionMs!) - visual))
                last = visual
            }
        }
        // 视觉位置始终贴近权威估计（抖动幅度量级），不累积漂移
        #expect(maxAbsError < 90)
    }

    // MARK: - 大跳变与超限负偏差

    @Test("大跳变 abs(err) > 260（前向与后向 seek）瞬时归正至目标位置")
    func largeSeekSnapsImmediately() {
        var smooth = KaraokeSmoothClock()
        let ctx = makeContext()

        _ = smooth.step(
            estimate: PlaybackEstimate(positionMs: 30_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 0,
            context: ctx
        )
        // 前向 seek：predicted = 30_016，target = 30_277（err = +261 > 260）
        let forward = smooth.step(
            estimate: PlaybackEstimate(positionMs: 30_277, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 16,
            context: ctx
        )
        #expect(forward == 30_277.0)

        // 后向 seek：predicted = 30_293，target = 30_000（err = -293 < -260）
        let backward = smooth.step(
            estimate: PlaybackEstimate(positionMs: 30_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 32,
            context: ctx
        )
        #expect(backward == 30_000.0)
    }

    @Test("超前超过 maxLead 的负偏差：原地等待不倒退，待权威追上后恢复推进")
    func excessNegativeErrorHoldsWithoutRegression() throws {
        var smooth = KaraokeSmoothClock()
        let ctx = makeContext()

        _ = smooth.step(
            estimate: PlaybackEstimate(positionMs: 15_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 0,
            context: ctx
        )
        // predicted = 15_016，target = 14_820（err = -196，落入 [-260, -140)）
        let heldRaw = smooth.step(
            estimate: PlaybackEstimate(positionMs: 14_820, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 16,
            context: ctx
        )
        let held = try #require(heldRaw)
        #expect(held == 15_000.0)

        // 权威位置以 1x 前进：视觉位置单调不减，并在偏差回到 maxLead 内后恢复推进
        var last = held
        var resumed = false
        for frame in 2...40 {
            let nowMs = Int64(frame) * 16
            let target = 14_820 + Int64(frame - 1) * 16
            let stepped = smooth.step(
                estimate: PlaybackEstimate(positionMs: target, isExtrapolated: true, isStale: false),
                nowMonotonicMs: nowMs,
                context: ctx
            )
            let visual = try #require(stepped)
            #expect(visual >= last)
            #expect(visual <= max(last, Double(target) + KaraokeSmoothClock.maxLeadMs))
            if visual > last { resumed = true }
            last = visual
        }
        #expect(resumed)
    }

    // MARK: - 冻结、上下文变化与 1000ms 外推上限

    @Test("暂停、恢复、无位置、切歌、换文档、调偏移与 reset 均立即归正")
    func snapAndFreezeOnPauseNullAndContextChanges() {
        var smooth = KaraokeSmoothClock()
        let docA = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let docB = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let playingA = makeContext(isPlaying: true, trackEpoch: 1, trackKey: "music:pid:A", documentId: docA, userDelayMs: 0)

        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 0,
            context: playingA
        ) == 5_000.0)

        // 暂停：立即冻结至目标值，不随单调时钟继续推进
        let pausedA = makeContext(isPlaying: false, trackEpoch: 1, trackKey: "music:pid:A", documentId: docA, userDelayMs: 0)
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_080, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 100,
            context: pausedA
        ) == 5_080.0)
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_080, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 5_000,
            context: pausedA
        ) == 5_080.0)

        // 恢复播放：立即重新锚定
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_100, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 5_016,
            context: playingA
        ) == 5_100.0)

        // 调偏移（userDelayMs 变化）：即便偏差仅 +30ms 也立即归正
        let delayedCtx = makeContext(isPlaying: true, trackEpoch: 1, trackKey: "music:pid:A", documentId: docA, userDelayMs: 250)
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_146, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 5_032,
            context: delayedCtx
        ) == 5_146.0)

        // 换文档（documentId 变化）：立即归正
        let switchedDoc = makeContext(isPlaying: true, trackEpoch: 1, trackKey: "music:pid:A", documentId: docB, userDelayMs: 250)
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_210, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 5_048,
            context: switchedDoc
        ) == 5_210.0)

        // 切歌（trackEpoch / trackKey 变化）：立即归正
        let switchedTrack = makeContext(isPlaying: true, trackEpoch: 2, trackKey: "music:pid:B", documentId: docB, userDelayMs: 250)
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 5_260, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 5_064,
            context: switchedTrack
        ) == 5_260.0)

        // 无位置：归零为 nil
        #expect(smooth.step(estimate: .none, nowMonotonicMs: 5_080, context: switchedTrack) == nil)
        #expect(smooth.visualPositionMs == nil)

        // reset 清空全部状态
        _ = smooth.step(
            estimate: PlaybackEstimate(positionMs: 1_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 5_100,
            context: switchedTrack
        )
        smooth.reset()
        #expect(smooth == KaraokeSmoothClock())
        #expect(smooth.visualPositionMs == nil)
    }

    @Test("联调 InterpolatedPlaybackClock：严守 1000ms 外推上限并在 isStale 时立即归正冻结")
    func enforcesExtrapolationCapAndFreezesWhenStale() {
        var interp = InterpolatedPlaybackClock()
        var smooth = KaraokeSmoothClock()
        let ctx = makeContext()

        interp.apply(sample: PlaybackSample(
            positionMs: 10_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 1
        ))
        // 在 0...1000ms 内平滑推进到 11_000ms
        for stepIndex in 0...62 {
            let nowMs = Int64(stepIndex) * 16
            _ = smooth.step(estimate: interp.estimate(nowMonotonicMs: nowMs), nowMonotonicMs: nowMs, context: ctx)
        }
        // 引入 40ms 负偏差样本，模拟此前存在微小视觉超前，随后长时间断采触发 isStale
        interp.apply(sample: PlaybackSample(
            positionMs: 10_960, sampledAtMonotonicMs: 1_000, isPlaying: true, trackEpoch: 1
        ))
        _ = smooth.step(estimate: interp.estimate(nowMonotonicMs: 1_000), nowMonotonicMs: 1_000, context: ctx)
        // t=2_001ms 超过 1000ms 外推上限：InterpolatedPlaybackClock 标记 isStale 且上限为 11_960
        let staleEstimate = interp.estimate(nowMonotonicMs: 2_001)
        #expect(staleEstimate.isStale)
        #expect(staleEstimate.positionMs == 11_960)

        let frozenAtCap = smooth.step(estimate: staleEstimate, nowMonotonicMs: 2_001, context: ctx)
        #expect(frozenAtCap == 11_960.0)
        // 继续推进到 60 秒后，始终冻结在 11_960ms，绝不越过外推上限
        let stillFrozen = smooth.step(estimate: interp.estimate(nowMonotonicMs: 60_000), nowMonotonicMs: 60_000, context: ctx)
        #expect(stillFrozen == 11_960.0)
    }

    @Test("帧间隔钳位 0...100ms：防御重复时间戳、单调倒退与长时间掉帧")
    func frameDeltaClampingHandlesZeroRegressionAndHitch() throws {
        var smooth = KaraokeSmoothClock()
        let ctx = makeContext()

        _ = smooth.step(
            estimate: PlaybackEstimate(positionMs: 10_000, isExtrapolated: false, isStale: false),
            nowMonotonicMs: 1_000,
            context: ctx
        )
        // 同毫秒重复查询（dt = 0）：保持不动
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 10_010, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 1_000,
            context: ctx
        ) == 10_000.0)

        // 单调时钟倒退（dt 钳位至 0）：不倒退
        #expect(smooth.step(
            estimate: PlaybackEstimate(positionMs: 10_010, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 900,
            context: ctx
        ) == 10_000.0)

        // 长时间掉帧 250ms（dt 钳位至 100ms），偏差 +50ms：按 100ms 步进且不越界
        let hitchRaw = smooth.step(
            estimate: PlaybackEstimate(positionMs: 10_150, isExtrapolated: true, isStale: false),
            nowMonotonicMs: 1_150,
            context: ctx
        )
        let afterHitch = try #require(hitchRaw)
        let expectedHitch = 10_000.0 + 100.0 * KaraokeSmoothClock.rateMultiplier(forError: 50)
        #expect(abs(afterHitch - expectedHitch) < 1e-9)
        #expect(afterHitch <= 10_150.0 + KaraokeSmoothClock.maxLeadMs)
    }
}

extension KaraokeSmoothClockTests {

    @Test("120Hz 亚毫秒双精度（1000.0 / 120.0 ms）连续帧步进零量化抖动")
    func subMs120HzZeroJitter() throws {
        var smooth = KaraokeSmoothClock()
        var interp = InterpolatedPlaybackClock()
        let ctx = makeContext()
        let framePeriodMs = 1_000.0 / 120.0

        interp.apply(sample: PlaybackSample(
            positionMs: 10_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 1
        ))

        let initialRaw = smooth.step(
            estimate: interp.estimate(nowMonotonicMs: 0),
            preciseNowMonotonicMs: 0.0,
            context: ctx
        )
        var previous = try #require(initialRaw)
        #expect(previous == 10_000.0)

        var lastSampleBucket: Int64 = 0
        for frame in 1...180 {
            let preciseNowMs = Double(frame) * framePeriodMs
            let nowIntMs = Int64(preciseNowMs)
            let sampleBucket = (nowIntMs / 400) * 400
            if sampleBucket > lastSampleBucket {
                lastSampleBucket = sampleBucket
                interp.apply(sample: PlaybackSample(
                    positionMs: 10_000 + sampleBucket,
                    sampledAtMonotonicMs: sampleBucket,
                    isPlaying: true,
                    trackEpoch: 1
                ))
            }

            let estimate = interp.estimate(nowMonotonicMs: nowIntMs)
            let stepped = smooth.step(
                estimate: estimate,
                preciseNowMonotonicMs: preciseNowMs,
                context: ctx
            )
            let current = try #require(stepped)
            let delta = current - previous
            #expect(abs(delta - framePeriodMs) < 1e-6)
            previous = current
        }
        #expect(abs(previous - 11_500.0) < 1e-6)

        // 非有限帧时间戳（NaN / Infinity）安全回退按归正冻结处理，且不污染后续正常帧步进
        for nonFinite in [Double.nan, .infinity, -.infinity] {
            let frozenRaw = smooth.step(
                estimate: PlaybackEstimate(positionMs: 11_520, isExtrapolated: false, isStale: false),
                preciseNowMonotonicMs: nonFinite,
                context: ctx
            )
            let frozen = try #require(frozenRaw)
            #expect(frozen == 11_520.0)
        }
        let recoveredAnchorRaw = smooth.step(
            estimate: PlaybackEstimate(positionMs: 11_525, isExtrapolated: true, isStale: false),
            preciseNowMonotonicMs: 1_525.0,
            context: ctx
        )
        let recoveredAnchor = try #require(recoveredAnchorRaw)
        #expect(recoveredAnchor == 11_525.0)
        let recoveredNextRaw = smooth.step(
            estimate: PlaybackEstimate(positionMs: 11_533, isExtrapolated: true, isStale: false),
            preciseNowMonotonicMs: 1_525.0 + framePeriodMs,
            context: ctx
        )
        let recoveredNext = try #require(recoveredNextRaw)
        #expect(abs((recoveredNext - recoveredAnchor) - framePeriodMs) < 1e-6)
    }
}
