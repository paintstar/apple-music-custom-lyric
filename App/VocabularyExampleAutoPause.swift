import Foundation
import ShinAppleKit

/// 原声例句播完自动暂停评估器（纯值类型状态机）。
/// 严格以权威 `PlaybackSnapshot` 与有界单调时钟估算为依据，绝不靠盲目计时器冒充进度；
/// 具备启动稳定期与单次越界容错，避免寻道瞬态回读抖动误解除自动暂停；命中后一次性解除。
struct VocabularyAutoPauseEvaluator: Equatable, Sendable {
    struct Target: Equatable, Sendable {
        let trackKey: String
        let sessionEpoch: Int
        let trackEpoch: Int
        let startMs: Int64
        let pauseAtMs: Int64
        let armedAtMonotonicMs: Int64

        init(
            trackKey: String,
            sessionEpoch: Int,
            trackEpoch: Int,
            startMs: Int64,
            pauseAtMs: Int64,
            armedAtMonotonicMs: Int64 = 0
        ) {
            self.trackKey = trackKey
            self.sessionEpoch = sessionEpoch
            self.trackEpoch = trackEpoch
            self.startMs = startMs
            self.pauseAtMs = pauseAtMs
            self.armedAtMonotonicMs = armedAtMonotonicMs
        }
    }

    enum Action: Equatable, Sendable {
        case none
        /// 瞬态抖动或缓冲中：取消已排队的提前检查任务，但不解除武装。
        case hold
        case pauseNow
        case scheduleCheck(afterMs: Int64)
        case disarm
    }

    /// 句末自然尾音微留白（毫秒），避免紧卡时间点切掉尾音。
    static let naturalTailMarginMs: Int64 = 250
    static let durationEndGuardMs: Int64 = 200
    static let minimumAutoPauseSpanMs: Int64 = 300
    static let backwardSeekToleranceMs: Int64 = 2_000
    static let forwardSeekToleranceMs: Int64 = 4_000
    static let prePauseScheduleWindowMs: Int64 = 550
    /// 武装后首 1.5s 寻道稳定窗口：容忍瞬态 `.noTrack` 与短暂 `.paused` 抖动。
    static let startupGraceWindowMs: Int64 = 1_500
    /// 稳定窗口内若出现 `.paused`，持续达到 1s 才视为真实外部暂停。
    static let externalPauseConfirmMs: Int64 = 1_000
    /// 需连续 2 个越界位置样本才视为外部手动拖动，单次陈旧回读不误解除。
    static let requiredOutOfRangeSamples: Int = 2

    private(set) var target: Target?
    private var transientPauseAtMonotonicMs: Int64?
    private var consecutiveOutOfRangeSamples = 0

    /// 由例句起止区间与曲目总时长计算安全的自动暂停时间点；区间过短或紧贴曲末返回 nil。
    static func computedPauseAtMs(startMs: Int64, endMs: Int64, durationMs: Int64?) -> Int64? {
        guard endMs > startMs else { return nil }
        var pauseAt = endMs > Int64.max - naturalTailMarginMs ? endMs : endMs + naturalTailMarginMs
        if let durationMs, durationMs > 0 {
            pauseAt = min(pauseAt, durationMs - durationEndGuardMs)
        }
        guard pauseAt > startMs + minimumAutoPauseSpanMs else { return nil }
        return pauseAt
    }

    mutating func arm(_ newTarget: Target) {
        target = newTarget
        transientPauseAtMonotonicMs = nil
        consecutiveOutOfRangeSamples = 0
    }

    mutating func disarm() {
        reset()
    }

    mutating func evaluate(
        snapshot: PlaybackSnapshot,
        estimatedPositionMs: Int64?,
        isStale: Bool,
        nowMonotonicMs: Int64 = 0
    ) -> Action {
        guard let active = target else { return .none }
        guard snapshot.sessionEpoch == active.sessionEpoch,
              snapshot.trackEpoch == active.trackEpoch else {
            reset()
            return .disarm
        }
        if let trackKey = snapshot.trackKey, trackKey != active.trackKey {
            reset()
            return .disarm
        }
        let inGrace = isWithinStartupGrace(active, nowMonotonicMs: nowMonotonicMs)
        switch snapshot.status {
        case .noTrack:
            if inGrace { return .hold }
            reset()
            return .disarm
        case .ended, .error, .notRunning:
            reset()
            return .disarm
        case .loading, .buffering, .seeking:
            return .hold
        case .paused, .idle:
            return evaluatePausedStatus(inGrace: inGrace, nowMonotonicMs: nowMonotonicMs)
        case .playing:
            guard snapshot.trackKey == active.trackKey else {
                reset()
                return .disarm
            }
            return evaluatePlayingStatus(
                active: active,
                positionMs: snapshot.positionMs,
                estimatedPositionMs: estimatedPositionMs,
                isStale: isStale,
                nowMonotonicMs: nowMonotonicMs
            )
        }
    }

    private mutating func reset() {
        target = nil
        transientPauseAtMonotonicMs = nil
        consecutiveOutOfRangeSamples = 0
    }

    private func isWithinStartupGrace(_ active: Target, nowMonotonicMs: Int64) -> Bool {
        nowMonotonicMs > 0 && active.armedAtMonotonicMs > 0
            && nowMonotonicMs >= active.armedAtMonotonicMs
            && nowMonotonicMs - active.armedAtMonotonicMs < Self.startupGraceWindowMs
    }

    private mutating func evaluatePausedStatus(inGrace: Bool, nowMonotonicMs: Int64) -> Action {
        guard inGrace else {
            reset()
            return .disarm
        }
        if let pausedAt = transientPauseAtMonotonicMs {
            if nowMonotonicMs - pausedAt >= Self.externalPauseConfirmMs {
                reset()
                return .disarm
            }
        } else {
            transientPauseAtMonotonicMs = nowMonotonicMs
        }
        return .hold
    }

    private mutating func evaluatePlayingStatus(
        active: Target,
        positionMs: Int64?,
        estimatedPositionMs: Int64?,
        isStale: Bool,
        nowMonotonicMs: Int64
    ) -> Action {
        if let pausedAt = transientPauseAtMonotonicMs {
            if nowMonotonicMs > 0 && nowMonotonicMs - pausedAt >= Self.externalPauseConfirmMs {
                reset()
                return .disarm
            }
            transientPauseAtMonotonicMs = nil
        }
        if let positionMs {
            if positionMs < active.startMs - Self.backwardSeekToleranceMs
                || positionMs > active.pauseAtMs + Self.forwardSeekToleranceMs {
                consecutiveOutOfRangeSamples += 1
                if consecutiveOutOfRangeSamples >= Self.requiredOutOfRangeSamples {
                    reset()
                    return .disarm
                }
                return .hold
            }
            consecutiveOutOfRangeSamples = 0
            if positionMs >= active.pauseAtMs {
                reset()
                return .pauseNow
            }
        }
        guard !isStale, let estimated = estimatedPositionMs else { return .none }
        if estimated >= active.pauseAtMs {
            reset()
            return .pauseNow
        }
        let remaining = active.pauseAtMs - estimated
        if remaining >= 1 && remaining <= Self.prePauseScheduleWindowMs {
            return .scheduleCheck(afterMs: remaining)
        }
        return .none
    }
}

/// 返程书签时间格式化工具（`mm:ss`）。
enum VocabularyReturnContextFormatter {
    static func formatMs(_ ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1_000))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
