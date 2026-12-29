import Foundation

/// 展示层逐字歌词丝滑平滑时钟（纯逻辑值类型；时间由调用方注入，不充当权威播放进度）。
///
/// 设计原则：
/// - **仅作展示层平滑**：输入来自 `InterpolatedPlaybackClock.estimate(nowMonotonicMs:)`，
///   不替代权威播放快照，也绝不突破 1000ms 外推上限；
/// - **温和锁相、严格单调**：400ms 采样新锚点到达产生的小幅相位抖动（±几十毫秒）只以 ±6% 以内的速度倍率
///   渐进追平，肉眼不可见忽快忽慢；中等偏差连续加大至 ±25% 归正；视觉位置绝不倒退；
/// - **冻结与归正优先**：无位置、陈旧（`isStale`）、非播放态或上下文变化（切歌/换文档/调偏移）时
///   立即归正并冻结。
public struct KaraokeSmoothClock: Equatable, Sendable {

    /// 平滑时钟关联的播放与歌词上下文；任意字段变化均触发立即归正。
    public struct Context: Equatable, Sendable {
        public let isPlaying: Bool
        public let trackEpoch: Int
        public let trackKey: String
        public let documentId: UUID
        public let userDelayMs: Int64

        public init(
            isPlaying: Bool,
            trackEpoch: Int,
            trackKey: String,
            documentId: UUID,
            userDelayMs: Int64
        ) {
            self.isPlaying = isPlaying
            self.trackEpoch = trackEpoch
            self.trackKey = trackKey
            self.documentId = documentId
            self.userDelayMs = userDelayMs
        }
    }

    /// 单帧步进上限（毫秒），防止前后台切换或掉帧后产生大步推进。
    public static let maxFrameDeltaMs: Int64 = 100
    /// 瞬时归正阈值（毫秒）：超过该偏差视为 seek 等大跳变，立即对齐目标位置。
    public static let snapThresholdMs: Double = 260
    /// 视觉超前上限（毫秒）：推进后绝不越过 `target + maxLeadMs`（超前过多时原地等待，不倒退）。
    public static let maxLeadMs: Double = 140
    /// 锁相死区（毫秒）：整数毫秒采样取整误差不触发任何速率修正。
    public static let lockDeadbandMs: Double = 6
    /// 温和锁相时间常数（毫秒）：偏差按 `(|err| - deadband) / 800` 折算速率修正。
    public static let gentleDivisorMs: Double = 800
    /// 温和锁相速率修正上限（±6%）：覆盖典型 400ms 采样相位抖动，扫词速度变化不可察觉。
    public static let gentleMaxRateDelta: Double = 0.06
    /// 温和锁相偏差上界（毫秒）：超过后速率修正随偏差线性加大，至 `snapThresholdMs` 达到 `correctionMaxRateDelta`。
    public static let gentleBandMs: Double = 120
    /// 中等偏差最大速率修正（±25%）。
    public static let correctionMaxRateDelta: Double = 0.25

    /// 连续平滑视觉位置（双精度毫秒，保留亚毫秒连续性供 60/120Hz 丝滑扫词与波浪包络）。
    public private(set) var visualPositionMs: Double?
    private var lastFrameMonotonicMs: Double?
    private var lastContext: Context?
    private var lastWasStale = false

    public init() {}

    /// 清空平滑状态与帧记忆；下一次 `step` 将以权威估计重新锚定。
    public mutating func reset() {
        visualPositionMs = nil
        lastFrameMonotonicMs = nil
        lastContext = nil
        lastWasStale = false
    }

    /// 兼容整数毫秒单调时钟入口，直接转发至亚毫秒双精度 `step(estimate:preciseNowMonotonicMs:context:)`。
    @discardableResult
    public mutating func step(
        estimate: PlaybackEstimate,
        nowMonotonicMs: Int64,
        context: Context
    ) -> Double? {
        step(
            estimate: estimate,
            preciseNowMonotonicMs: Double(nowMonotonicMs),
            context: context
        )
    }

    /// 输入当前帧亚毫秒双精度单调时钟与 `InterpolatedPlaybackClock.estimate(nowMonotonicMs:)`，返回平滑后的视觉位置（毫秒）。
    /// - 无位置 / `!preciseNowMonotonicMs.isFinite` / `estimate.isStale` / `estimate.isHoldingOutputLatency` /
    ///   `!context.isPlaying` / 上下文变化时立即归正并冻结；
    /// - 连续播放中按亚毫秒帧间隔 `dt = clamp(preciseNowMonotonicMs - lastFrameMs, 0...100)` 推进：
    ///   - `target = Double(estimate.positionMs)`，`predicted = current + dt`，`err = target - predicted`；
    ///   - 大跳变 `abs(err) > 260`（如 seek 落地）：瞬时归正至 `target`；
    ///   - 其余偏差按 `rateMultiplier(forError:)` 连续锁相：死区内 `1.0`，`|err| <= 120` 时至多 ±6%，
    ///     更大偏差线性加大至 ±25%；
    ///   - 推进后绝不越过 `target + 140`，且绝不小于当前视觉位置（严格单调不倒退）。
    @discardableResult
    public mutating func step(
        estimate: PlaybackEstimate,
        preciseNowMonotonicMs: Double,
        context: Context
    ) -> Double? {
        guard let targetMs = estimate.positionMs else {
            visualPositionMs = nil
            lastFrameMonotonicMs = nil
            lastContext = context
            lastWasStale = estimate.isStale
            return nil
        }

        let target = Double(targetMs)
        let isFiniteNow = preciseNowMonotonicMs.isFinite
        let maxDeltaMs = Double(Self.maxFrameDeltaMs)
        let staleGapExceeded = isFiniteNow
            && lastWasStale
            && !estimate.isStale
            && lastFrameMonotonicMs.map { preciseNowMonotonicMs - $0 > maxDeltaMs } == true
        let shouldSnapAndFreeze = !isFiniteNow
            || !context.isPlaying
            || estimate.isStale
            || estimate.isHoldingOutputLatency
            || staleGapExceeded
            || lastContext != context
            || visualPositionMs == nil
            || lastFrameMonotonicMs == nil

        guard !shouldSnapAndFreeze,
              let current = visualPositionMs,
              let lastFrameMs = lastFrameMonotonicMs,
              lastFrameMs.isFinite else {
            visualPositionMs = target
            lastFrameMonotonicMs = isFiniteNow ? preciseNowMonotonicMs : nil
            lastContext = context
            lastWasStale = estimate.isStale
            return target
        }

        let dt = min(max(preciseNowMonotonicMs - lastFrameMs, 0.0), maxDeltaMs)
        let predicted = current + dt
        let err = target - predicted

        let next: Double
        if abs(err) > Self.snapThresholdMs {
            next = target
        } else {
            let advanced = current + dt * Self.rateMultiplier(forError: err)
            next = max(current, min(advanced, target + Self.maxLeadMs))
        }

        visualPositionMs = next
        lastFrameMonotonicMs = preciseNowMonotonicMs
        lastContext = context
        lastWasStale = false
        return next
    }

    /// 连续锁相速率倍率：`|err|` 在死区内为 `1.0`；`(deadband, 120]` 内按 `(|err| - deadband) / 800` 至多 ±6%；
    /// `(120, 260]` 内从 ±6% 线性加大至 ±25%。倍率对偏差连续，避免速度在阈值处突变。
    public static func rateMultiplier(forError err: Double) -> Double {
        guard err.isFinite else { return 1.0 }
        let magnitude = abs(err)
        guard magnitude > lockDeadbandMs else { return 1.0 }
        let delta: Double
        if magnitude <= gentleBandMs {
            delta = min(gentleMaxRateDelta, (magnitude - lockDeadbandMs) / gentleDivisorMs)
        } else {
            let span = max(1, snapThresholdMs - gentleBandMs)
            let fraction = min(1, (magnitude - gentleBandMs) / span)
            delta = gentleMaxRateDelta + (correctionMaxRateDelta - gentleMaxRateDelta) * fraction
        }
        return err > 0 ? 1.0 + delta : 1.0 - delta
    }
}
