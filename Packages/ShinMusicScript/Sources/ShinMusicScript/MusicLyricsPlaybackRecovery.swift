import CoreServices
import Foundation
import ShinAppleKit

/// 自定义歌词写入的详细执行结果：携带写入结局与写前/写后播放状态保护上下文。
struct MusicLyricsWriteExecutionResult: Equatable, Sendable {
    var outcome: MusicLyricsWriteOutcome
    var playbackPreservation: MusicLyricsPlaybackPreservation?
}

/// 歌词写入前后的「音乐」播放上下文快照，用于判断是否掉播及无损恢复。
struct MusicLyricsPlaybackPreservation: Equatable, Sendable {
    /// 写后在静态脚本内观测/执行到的播放动作。
    enum Action: String, Equatable, Sendable {
        case none
        case intact
        case resumed
        case dropped
        case changed
    }

    /// 写入前处于活跃状态的播放器状态（仅播放或暂停需要护航）。
    enum PriorState: String, Equatable, Sendable {
        case playing
        case paused
    }

    /// 接近曲末阈值（秒）：余量不超过该值时视为自然播完，不强行重播。
    static let naturalEndThresholdSeconds: Double = 1.2
    /// 恢复定位的最小有效位置及曲末安全边距（秒）。
    static let minimumSeekPositionSeconds: Double = 0.5

    var action: Action
    var targetPersistentID: String
    var activePersistentID: String
    var priorState: PriorState
    var priorPositionSeconds: Double?
    var priorDurationSeconds: Double?
    var priorPlaylist: MusicLibrarySource?
    var priorShuffleEnabled: Bool?

    /// 活跃曲目的规范 `trackRef`。
    var activeTrackRef: String {
        SongBinding.trackKey(persistentID: activePersistentID)
    }

    /// 被写入曲目是否就是写入前正在播放/暂停的当前曲目（persistent ID 忽略大小写）。
    var isTargetActiveTrack: Bool {
        activePersistentID.caseInsensitiveCompare(targetPersistentID) == .orderedSame
    }

    /// 写入前是否已接近自然播完，避免曲末结束后被误判为掉播而强行重播。
    var isLikelyNaturalEnd: Bool {
        guard priorState == .playing,
              let position = priorPositionSeconds,
              let duration = priorDurationSeconds,
              position.isFinite, duration.isFinite, duration > 0 else {
            return false
        }
        return duration - position <= Self.naturalEndThresholdSeconds
    }

    /// 恢复时应跳转的目标秒数；不足 0.5 秒则从头播放，且安全夹紧在曲末 0.5 秒之前。
    var targetPositionSeconds: Double? {
        guard let position = priorPositionSeconds,
              position.isFinite,
              position >= Self.minimumSeekPositionSeconds else {
            return nil
        }
        if let duration = priorDurationSeconds, duration.isFinite, duration > 0 {
            let clamped = min(position, max(duration - Self.minimumSeekPositionSeconds, 0))
            return clamped >= Self.minimumSeekPositionSeconds ? clamped : nil
        }
        return position
    }

    /// 解析静态写入脚本返回的第 4 个 8 元列表描述符。
    /// 结构不合法时抛出 `lyrics:unexpectedResult`；无有效活跃曲目或非法白名单字段时返回 `nil`。
    static func parse(
        _ descriptor: NSAppleEventDescriptor,
        targetPersistentID: String
    ) throws -> MusicLyricsPlaybackPreservation? {
        guard descriptor.descriptorType == typeAEList,
              let items = try? MusicLibraryDescriptorParser.list(descriptor),
              items.count == 8 else {
            throw MusicScriptFailure.unknown("lyrics:unexpectedResult")
        }
        guard let actionToken = MusicLibraryDescriptorParser.text(items[0]),
              let action = Action(rawValue: actionToken),
              let activePID = MusicLibraryDescriptorParser.text(items[1]),
              SongBinding.isValidPersistentID(activePID),
              let priorStateToken = MusicLibraryDescriptorParser.text(items[2]),
              let priorState = PriorState(rawValue: priorStateToken) else {
            return nil
        }
        let position = validNonNegativeNumber(items[3])
        let duration = validNonNegativeNumber(items[4])
        let playlist = parsePlaylist(kindDescriptor: items[5], idDescriptor: items[6])
        let shuffle = parseShuffle(items[7])
        return MusicLyricsPlaybackPreservation(
            action: action,
            targetPersistentID: targetPersistentID,
            activePersistentID: activePID,
            priorState: priorState,
            priorPositionSeconds: position,
            priorDurationSeconds: duration,
            priorPlaylist: playlist,
            priorShuffleEnabled: shuffle
        )
    }

    private static func validNonNegativeNumber(_ descriptor: NSAppleEventDescriptor) -> Double? {
        guard let value = MusicLibraryDescriptorParser.number(descriptor),
              value.isFinite,
              value >= 0 else {
            return nil
        }
        return value
    }

    private static func parsePlaylist(
        kindDescriptor: NSAppleEventDescriptor,
        idDescriptor: NSAppleEventDescriptor
    ) -> MusicLibrarySource? {
        guard let kind = MusicLibraryDescriptorParser.text(kindDescriptor) else { return nil }
        switch kind {
        case "library":
            return .library
        case "user":
            guard let id = MusicLibraryDescriptorParser.text(idDescriptor),
                  SongBinding.isValidPersistentID(id) else {
                return nil
            }
            return .playlist(id: id)
        default:
            return nil
        }
    }

    private static func parseShuffle(_ descriptor: NSAppleEventDescriptor) -> Bool? {
        switch MusicLibraryDescriptorParser.text(descriptor) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }
}

/// 歌词写入期间与写后短窗口内的掉播抑制与一次性异步恢复触发状态机（纯逻辑、无副作用）。
struct MusicLyricsWriteReadback: Equatable, Sendable {
    static let inFlightMaxDurationMs: Int64 = 15_000
    static let activeTrackWatchWindowMs: Int64 = 2_500
    static let otherTrackWatchWindowMs: Int64 = 1_500
    static let recoveringMaxDurationMs: Int64 = 10_000

    enum Mode: Equatable, Sendable {
        case inFlight(tokens: Set<UUID>, protectedTrackRef: String, startedAtMs: Int64, actionEpoch: Int)
        case watchingPostWrite(
            preservation: MusicLyricsPlaybackPreservation,
            armedAtMs: Int64,
            windowMs: Int64,
            actionEpoch: Int
        )
        case recovering(protectedTrackRef: String, startedAtMs: Int64, actionEpoch: Int)
    }

    enum Decision: Equatable, Sendable {
        case passThrough(keepGuard: Bool)
        case hold(triggerRecovery: MusicLyricsPlaybackPreservation?)
    }

    var mode: Mode

    var protectedTrackRef: String {
        switch mode {
        case .inFlight(_, let trackRef, _, _): return trackRef
        case .watchingPostWrite(let preservation, _, _, _): return preservation.activeTrackRef
        case .recovering(let trackRef, _, _): return trackRef
        }
    }

    var actionEpoch: Int {
        switch mode {
        case .inFlight(_, _, _, let epoch),
             .watchingPostWrite(_, _, _, let epoch),
             .recovering(_, _, let epoch):
            return epoch
        }
    }

    var inFlightTokens: Set<UUID> {
        guard case .inFlight(let tokens, _, _, _) = mode else { return [] }
        return tokens
    }

    var isInFlight: Bool {
        if case .inFlight = mode { return true }
        return false
    }

    var isRecovering: Bool {
        if case .recovering = mode { return true }
        return false
    }

    static func inFlight(
        token: UUID,
        protectedTrackRef: String,
        startedAtMs: Int64,
        actionEpoch: Int
    ) -> Self {
        inFlight(
            tokens: [token],
            protectedTrackRef: protectedTrackRef,
            startedAtMs: startedAtMs,
            actionEpoch: actionEpoch
        )
    }

    static func inFlight(
        tokens: Set<UUID>,
        protectedTrackRef: String,
        startedAtMs: Int64,
        actionEpoch: Int
    ) -> Self {
        Self(mode: .inFlight(
            tokens: tokens,
            protectedTrackRef: protectedTrackRef,
            startedAtMs: startedAtMs,
            actionEpoch: actionEpoch
        ))
    }

    static func watchingPostWrite(
        preservation: MusicLyricsPlaybackPreservation,
        armedAtMs: Int64,
        windowMs: Int64? = nil,
        actionEpoch: Int
    ) -> Self {
        let resolvedWindow = windowMs ?? (
            preservation.isTargetActiveTrack ? activeTrackWatchWindowMs : otherTrackWatchWindowMs
        )
        return Self(mode: .watchingPostWrite(
            preservation: preservation,
            armedAtMs: armedAtMs,
            windowMs: resolvedWindow,
            actionEpoch: actionEpoch
        ))
    }

    static func recovering(
        protectedTrackRef: String,
        startedAtMs: Int64,
        actionEpoch: Int
    ) -> Self {
        Self(mode: .recovering(
            protectedTrackRef: protectedTrackRef,
            startedAtMs: startedAtMs,
            actionEpoch: actionEpoch
        ))
    }

    mutating func evaluate(
        snapshot: PlaybackSnapshot,
        after previous: PlaybackSnapshot,
        currentActionEpoch: Int
    ) -> Decision {
        guard currentActionEpoch == actionEpoch,
              !isExpired(at: snapshot.sampledAtMonotonicMs) else {
            return .passThrough(keepGuard: false)
        }
        guard !Self.shouldBypassGuard(snapshot: snapshot, protectedTrackRef: protectedTrackRef) else {
            return .passThrough(keepGuard: false)
        }
        // 恢复进行期间（含刚起播 @ 0:00、未定位或未重暂停的过渡态），统一抑制同曲瞬态快照直到恢复收尾。
        if case .recovering = mode {
            return .hold(triggerRecovery: nil)
        }
        guard Self.isDroppedTransient(snapshot: snapshot, protectedTrackRef: protectedTrackRef) else {
            return .passThrough(keepGuard: true)
        }
        if case .watchingPostWrite(let preservation, let armedAtMs, _, let epoch) = mode {
            if Self.isLikelyNaturalEndDuringWatch(
                preservation: preservation,
                armedAtMs: armedAtMs,
                nowMs: snapshot.sampledAtMonotonicMs,
                previous: previous
            ) {
                return .passThrough(keepGuard: false)
            }
            mode = .recovering(
                protectedTrackRef: preservation.activeTrackRef,
                startedAtMs: snapshot.sampledAtMonotonicMs,
                actionEpoch: epoch
            )
            return .hold(triggerRecovery: preservation)
        }
        return .hold(triggerRecovery: nil)
    }

    private static func shouldBypassGuard(snapshot: PlaybackSnapshot, protectedTrackRef: String) -> Bool {
        if snapshot.status == .notRunning || snapshot.status == .error || snapshot.errorCode != nil {
            return true
        }
        if let trackRef = snapshot.trackRef, !isSameTrackRef(trackRef, protectedTrackRef) {
            return true
        }
        return false
    }

    private static func isDroppedTransient(snapshot: PlaybackSnapshot, protectedTrackRef: String) -> Bool {
        switch snapshot.status {
        case .noTrack:
            return true
        case .idle:
            return snapshot.trackRef == nil || isSameTrackRef(snapshot.trackRef, protectedTrackRef)
        default:
            return false
        }
    }

    private static func isLikelyNaturalEndDuringWatch(
        preservation: MusicLyricsPlaybackPreservation,
        armedAtMs: Int64,
        nowMs: Int64,
        previous: PlaybackSnapshot
    ) -> Bool {
        guard preservation.priorState == .playing else { return false }
        let duration: Double
        if let priorDuration = preservation.priorDurationSeconds, priorDuration.isFinite, priorDuration > 0 {
            duration = priorDuration
        } else if isSameTrackRef(previous.trackRef, preservation.activeTrackRef),
                  let prevDurationMs = previous.durationMs, prevDurationMs > 0 {
            duration = Double(prevDurationMs) / 1_000.0
        } else {
            return false
        }
        var estimatedPos: Double?
        if isSameTrackRef(previous.trackRef, preservation.activeTrackRef),
           previous.status == .playing,
           let prevPosMs = previous.positionMs {
            let prevSeconds = Double(prevPosMs) / 1_000.0
            let elapsedSincePrev = Double(max(nowMs - previous.sampledAtMonotonicMs, 0)) / 1_000.0
            estimatedPos = prevSeconds + elapsedSincePrev
        }
        if let priorPos = preservation.priorPositionSeconds, priorPos.isFinite {
            let elapsedSinceArm = Double(max(nowMs - armedAtMs, 0)) / 1_000.0
            let extrapolated = priorPos + elapsedSinceArm
            estimatedPos = estimatedPos.map { max($0, extrapolated) } ?? extrapolated
        }
        guard let estimatedPos, estimatedPos.isFinite else { return false }
        return duration - estimatedPos <= MusicLyricsPlaybackPreservation.naturalEndThresholdSeconds
    }

    private func isExpired(at nowMs: Int64) -> Bool {
        switch mode {
        case .inFlight(_, _, let startedAtMs, _):
            return nowMs - startedAtMs >= Self.inFlightMaxDurationMs
        case .watchingPostWrite(_, let armedAtMs, let windowMs, _):
            return nowMs - armedAtMs >= windowMs
        case .recovering(_, let startedAtMs, _):
            return nowMs - startedAtMs >= Self.recoveringMaxDurationMs
        }
    }

    static func isSameTrackRef(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }
}

/// 歌词写入后掉播观察与恢复的时序参数（生产使用默认值，单测可注入短间隔以加速验证）。
struct MusicLyricsRecoveryTiming: Sendable {
    var postWriteObservationDelayNs: UInt64
    var readinessTimeout: Duration
    var readinessPollInterval: TimeInterval
    var seekConfirmTimeout: Duration
    var seekConfirmPollInterval: TimeInterval

    static let `default` = MusicLyricsRecoveryTiming(
        postWriteObservationDelayNs: 150_000_000,
        readinessTimeout: .milliseconds(800),
        readinessPollInterval: 0.05,
        seekConfirmTimeout: .milliseconds(400),
        seekConfirmPollInterval: 0.05
    )
}
