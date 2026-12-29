import Foundation
import ShinAppleKit

// MARK: - 音频输出延迟提供方

/// 音频输出链路延迟读取契约（毫秒，纯查询抽象，不绑定底层音频框架）。
public protocol AudioOutputLatencyProviding: Sendable {
    var currentOutputLatencyMs: Int64 { get }
    func stop()
}

public extension AudioOutputLatencyProviding {
    func stop() {}
}

/// 默认零延迟提供方（离线、Mock 或未启用音频延迟检测时使用）。
public struct ZeroAudioOutputLatencyProvider: AudioOutputLatencyProviding {
    public init() {}
    public var currentOutputLatencyMs: Int64 { 0 }
}

// MARK: - 歌词音频输出延迟补偿内核

/// 歌词播放位置音频输出延迟补偿器（纯逻辑值类型；不依赖 CoreAudio 或 UI）。
///
/// 职责：
/// - 在连续播放状态下将播放位置按输出设备延迟回退 `outputLatencyMs`，对齐人耳实际听到的声音；
/// - 维护动态下界 `floorPositionMs`，防止曲首、恢复播放、显式跳转或外部拖动后出现位置倒退；
/// - 当扣减延迟后的位置低于下界时，在 `PlaybackEstimate` 中输出剩余等待毫秒数 `outputLatencyHoldMs`，
///   供展示层平滑时钟锁定在起始锚点直至输出缓冲区填满。
public struct LyricsAudioLatencyCompensator: Equatable, Sendable {

    /// 输出延迟合法上限（毫秒）：覆盖高延迟蓝牙/无线音频链路，拦截异常设备上报。
    public static let maxOutputLatencyMs: Int64 = 2_000
    /// 外部反向跳变检测阈值（毫秒）：样本位置倒退超过该阈值时刷新下界。
    public static let backwardSeekDetectionThresholdMs: Int64 = 150
    /// 外部大幅前跳判定额外余量（毫秒）：位置增量超过「经过时间 + 余量」视为外部前跳。
    public static let forwardJumpExtraAllowanceMs: Int64 = 1_200
    /// 显式跳转目标确认容差（毫秒）：新样本落入 `targetMs ± 容差` 视为跳转生效。
    public static let explicitSeekMatchToleranceMs: Int64 = 800
    /// 显式跳转待确认期间允许的最大失配播放样本数，达到后自动放弃避免卡死。
    public static let maxPendingSeekMismatchedSamples: Int = 3

    private struct PendingExplicitSeek: Equatable, Sendable {
        var targetMs: Int64
        var trackKey: String?
        var trackEpoch: Int
        var sessionEpoch: Int
        var mismatchedSamples: Int = 0
    }

    /// 补偿结果的动态下界（毫秒），确保起播/恢复/跳转后不倒退。
    public private(set) var floorPositionMs: Int64 = 0

    private var lastSessionEpoch: Int?
    private var lastTrackKey: String?
    private var lastTrackEpoch: Int?
    private var lastRawPositionMs: Int64?
    private var lastSampledAtMonotonicMs: Int64?
    private var wasPlaying = false
    private var pendingExplicitSeek: PendingExplicitSeek?

    public init() {}

    /// 将原始延迟毫秒数钳位至 `0...maxOutputLatencyMs`。
    public static func clampedLatencyMs(_ rawMs: Int64) -> Int64 {
        min(max(rawMs, 0), maxOutputLatencyMs)
    }

    /// 由音频设备帧参数计算输出延迟（整数毫秒），异常输入返回 `0`，超大结果钳位至 `maxOutputLatencyMs`。
    public static func computeOutputLatencyMs(
        sampleRate: Double,
        deviceLatencyFrames: UInt32,
        safetyOffsetFrames: UInt32,
        bufferFrameSize: UInt32,
        streamLatencyFrames: UInt32
    ) -> Int64 {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        let totalFrames = UInt64(deviceLatencyFrames)
            + UInt64(safetyOffsetFrames)
            + UInt64(bufferFrameSize)
            + UInt64(streamLatencyFrames)
        if totalFrames == 0 { return 0 }
        let rawMs = ((Double(totalFrames) / sampleRate) * 1_000.0).rounded()
        if rawMs.isNaN || rawMs <= 0 { return 0 }
        if !rawMs.isFinite || rawMs >= Double(maxOutputLatencyMs) {
            return maxOutputLatencyMs
        }
        return Int64(rawMs)
    }

    /// 清空全部内部状态。
    public mutating func reset() {
        floorPositionMs = 0
        lastSessionEpoch = nil
        lastTrackKey = nil
        lastTrackEpoch = nil
        lastRawPositionMs = nil
        lastSampledAtMonotonicMs = nil
        wasPlaying = false
        pendingExplicitSeek = nil
    }

    /// 记录用户或业务发起的显式跳转目标，提前锚定下界并等待后续快照确认。
    public mutating func recordExplicitSeek(
        toMs targetMs: Int64,
        trackKey: String?,
        trackEpoch: Int,
        sessionEpoch: Int
    ) {
        let clamped = max(0, targetMs)
        floorPositionMs = clamped
        pendingExplicitSeek = PendingExplicitSeek(
            targetMs: clamped,
            trackKey: trackKey,
            trackEpoch: trackEpoch,
            sessionEpoch: sessionEpoch,
            mismatchedSamples: 0
        )
    }

    /// 清除待确认显式跳转；若跳转失败残留高位下界，回退至当前位置扣除延迟后的有效位置。
    public mutating func clearPendingExplicitSeek(
        currentRawPositionMs: Int64?,
        outputLatencyMs: Int64
    ) {
        let hadPending = pendingExplicitSeek != nil
        pendingExplicitSeek = nil
        guard let rawPos = currentRawPositionMs else {
            floorPositionMs = 0
            return
        }
        let compensated = max(0, rawPos - Self.clampedLatencyMs(outputLatencyMs))
        if floorPositionMs > rawPos || (hadPending && floorPositionMs > compensated) {
            floorPositionMs = compensated
        }
    }

    /// 观测最新权威播放快照，按切歌、显式跳转、暂停恢复及外部拖动维护下界。
    public mutating func observe(snapshot: PlaybackSnapshot) {
        let isTrackOrSessionChange = snapshot.sessionEpoch != lastSessionEpoch
            || snapshot.trackKey != lastTrackKey
            || snapshot.trackEpoch != lastTrackEpoch

        if isTrackOrSessionChange {
            handleTrackOrSessionChange(snapshot: snapshot)
            return
        }

        let isPlaying = snapshot.status == .playing
        if let pending = pendingExplicitSeek {
            handlePendingSeekInSameTrack(pending: pending, snapshot: snapshot, isPlaying: isPlaying)
        } else if let pos = snapshot.positionMs {
            updateFloorForNormalTransition(pos: pos, snapshot: snapshot, isPlaying: isPlaying)
        }

        if let pos = snapshot.positionMs {
            lastRawPositionMs = pos
            lastSampledAtMonotonicMs = snapshot.sampledAtMonotonicMs
        }
        wasPlaying = isPlaying
    }

    /// 对权威播放快照应用音频输出延迟补偿（仅在播放中且延迟大于 0 时回退位置）。
    public func compensate(
        snapshot: PlaybackSnapshot,
        outputLatencyMs: Int64
    ) -> PlaybackSnapshot {
        let latency = Self.clampedLatencyMs(outputLatencyMs)
        guard latency > 0,
              snapshot.status == .playing,
              let rawPos = snapshot.positionMs else {
            return snapshot
        }
        var adjusted = snapshot
        adjusted.positionMs = max(max(0, floorPositionMs), max(0, rawPos - latency))
        return adjusted
    }

    /// 对展示层播放估计应用音频输出延迟补偿；缓冲等待期内输出 `outputLatencyHoldMs`。
    public func compensate(
        estimate rawEstimate: PlaybackEstimate,
        isPlaying: Bool,
        outputLatencyMs: Int64
    ) -> PlaybackEstimate {
        let latency = Self.clampedLatencyMs(outputLatencyMs)
        guard latency > 0, isPlaying, let rawPos = rawEstimate.positionMs else {
            return rawEstimate
        }
        let floor = max(0, floorPositionMs)
        let shifted = rawPos - latency
        if rawEstimate.isStale {
            return PlaybackEstimate(
                positionMs: max(floor, max(0, shifted)),
                isExtrapolated: false,
                isStale: true,
                outputLatencyHoldMs: 0
            )
        }
        if shifted < floor {
            return PlaybackEstimate(
                positionMs: floor,
                isExtrapolated: false,
                isStale: false,
                outputLatencyHoldMs: floor - shifted
            )
        }
        return PlaybackEstimate(
            positionMs: max(0, shifted),
            isExtrapolated: rawEstimate.isExtrapolated,
            isStale: false,
            outputLatencyHoldMs: 0
        )
    }

    // MARK: - 私有状态流转辅助

    private mutating func handleTrackOrSessionChange(snapshot: PlaybackSnapshot) {
        if let pending = pendingExplicitSeek, matchesTrackChange(pending, snapshot: snapshot) {
            floorPositionMs = pending.targetMs
            if let pos = snapshot.positionMs,
               abs(pos - pending.targetMs) <= Self.explicitSeekMatchToleranceMs {
                pendingExplicitSeek = nil
            }
        } else {
            floorPositionMs = 0
            pendingExplicitSeek = nil
        }

        lastSessionEpoch = snapshot.sessionEpoch
        lastTrackKey = snapshot.trackKey
        lastTrackEpoch = snapshot.trackEpoch
        lastRawPositionMs = snapshot.positionMs
        lastSampledAtMonotonicMs = snapshot.sampledAtMonotonicMs
        wasPlaying = snapshot.status == .playing
    }

    private func matchesTrackChange(
        _ pending: PendingExplicitSeek,
        snapshot: PlaybackSnapshot
    ) -> Bool {
        guard pending.sessionEpoch == snapshot.sessionEpoch else { return false }
        if let pendingKey = pending.trackKey, let snapshotKey = snapshot.trackKey {
            return pendingKey == snapshotKey
        }
        return pending.trackKey == nil
            && snapshot.trackKey == nil
            && pending.trackEpoch == snapshot.trackEpoch
    }

    private mutating func handlePendingSeekInSameTrack(
        pending: PendingExplicitSeek,
        snapshot: PlaybackSnapshot,
        isPlaying: Bool
    ) {
        if let pos = snapshot.positionMs {
            if abs(pos - pending.targetMs) <= Self.explicitSeekMatchToleranceMs {
                floorPositionMs = pending.targetMs
                pendingExplicitSeek = nil
            } else if !isPlaying {
                floorPositionMs = max(0, pos)
                pendingExplicitSeek = nil
            } else {
                var updated = pending
                updated.mismatchedSamples += 1
                if updated.mismatchedSamples >= Self.maxPendingSeekMismatchedSamples {
                    pendingExplicitSeek = nil
                    floorPositionMs = max(0, pos)
                } else {
                    pendingExplicitSeek = updated
                }
            }
        } else if !isPlaying {
            pendingExplicitSeek = nil
        }
    }

    private mutating func updateFloorForNormalTransition(
        pos: Int64,
        snapshot: PlaybackSnapshot,
        isPlaying: Bool
    ) {
        if !wasPlaying && isPlaying {
            floorPositionMs = max(0, pos)
        } else if isPlaying, let prevPos = lastRawPositionMs {
            if pos < prevPos - Self.backwardSeekDetectionThresholdMs {
                floorPositionMs = max(0, pos)
            } else if let prevTime = lastSampledAtMonotonicMs,
                      prevTime > 0,
                      snapshot.sampledAtMonotonicMs >= prevTime {
                let elapsed = snapshot.sampledAtMonotonicMs - prevTime
                if pos - prevPos > elapsed + Self.forwardJumpExtraAllowanceMs {
                    floorPositionMs = max(0, pos)
                }
            }
        }
    }
}
