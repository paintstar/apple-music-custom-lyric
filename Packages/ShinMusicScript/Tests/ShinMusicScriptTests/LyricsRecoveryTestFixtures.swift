import Foundation
import os
import ShinAppleKit
@testable import ShinMusicScript

/// 可控状态机的假播放器执行器：精确模拟写歌词掉播、起播就绪、seek 回弹归零、暂停与用户切歌/停播。
final class StatefulLyricsRecoveryExecutor: MusicScriptExecutor, @unchecked Sendable {
    struct State: Sendable {
        var outcome: MusicSnapshotOutcome
        var commands: [String] = []
        var seekTargets: [Double] = []
        var bounceZeroRemaining: Int = 0
        var failSeekError: (any Error)?
        var unpauseOnSeekFailure: Bool = false
        var onCommand: (@Sendable (String) -> Void)?
        var onReadSnapshot: (@Sendable () -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        initial: MusicSnapshotOutcome,
        bounceZeroOnce: Bool = false,
        failSeekError: (any Error)? = nil,
        unpauseOnSeekFailure: Bool = false,
        onCommand: (@Sendable (String) -> Void)? = nil,
        onReadSnapshot: (@Sendable () -> Void)? = nil
    ) {
        state = OSAllocatedUnfairLock(initialState: State(
            outcome: initial,
            bounceZeroRemaining: bounceZeroOnce ? 1 : 0,
            failSeekError: failSeekError,
            unpauseOnSeekFailure: unpauseOnSeekFailure,
            onCommand: onCommand,
            onReadSnapshot: onReadSnapshot
        ))
    }

    func setOnReadSnapshot(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onReadSnapshot = handler }
    }

    var recordedCommands: [String] { state.withLock { $0.commands } }
    var recordedSeekTargets: [Double] { state.withLock { $0.seekTargets } }

    func setOutcome(_ outcome: MusicSnapshotOutcome) {
        state.withLock { $0.outcome = outcome }
    }

    func startPlaying(pid: String, position: Double = 0, duration: Double = 200) {
        setOutcome(Fixtures.snapshot(
            state: MusicScriptPlayerState.playing, position: position, pid: pid, duration: duration
        ))
    }

    func dropToNoTrack() {
        setOutcome(.noCurrentTrack(stateCode: MusicScriptPlayerState.stopped))
    }

    func readSnapshot() -> MusicSnapshotOutcome {
        let hook = state.withLock { $0.onReadSnapshot }
        hook?()
        return state.withLock { $0.outcome }
    }

    func play() throws {
        let hook = state.withLock { s -> (@Sendable (String) -> Void)? in
            s.commands.append("play")
            if case .snapshot(var raw) = s.outcome {
                raw.playerStateCode = MusicScriptPlayerState.playing
                s.outcome = .snapshot(raw)
            }
            return s.onCommand
        }
        hook?("play")
    }

    func pause() throws {
        let hook = state.withLock { s -> (@Sendable (String) -> Void)? in
            s.commands.append("pause")
            if case .snapshot(var raw) = s.outcome {
                raw.playerStateCode = MusicScriptPlayerState.paused
                s.outcome = .snapshot(raw)
            }
            return s.onCommand
        }
        hook?("pause")
    }

    func stop() throws {
        state.withLock { s in
            s.commands.append("stop")
            s.outcome = .noCurrentTrack(stateCode: MusicScriptPlayerState.stopped)
        }
    }

    func nextTrack() throws {
        state.withLock { s in
            s.commands.append("nextTrack")
            s.outcome = Fixtures.snapshot(
                state: MusicScriptPlayerState.playing, position: 0, pid: Fixtures.pidB, title: "测试曲目乙", duration: 190
            )
        }
    }

    func previousTrack() throws {
        state.withLock { $0.commands.append("previousTrack") }
    }

    func seek(toSeconds seconds: Double) throws {
        let (seekError, hook) = state.withLock { s -> ((any Error)?, (@Sendable (String) -> Void)?) in
            s.commands.append("seek")
            s.seekTargets.append(seconds)
            if let failure = s.failSeekError {
                if s.unpauseOnSeekFailure, case .snapshot(var raw) = s.outcome {
                    raw.playerStateCode = MusicScriptPlayerState.playing
                    s.outcome = .snapshot(raw)
                }
                return (failure, s.onCommand)
            }
            if case .snapshot(var raw) = s.outcome {
                if s.bounceZeroRemaining > 0 {
                    s.bounceZeroRemaining -= 1
                    raw.positionSeconds = 0.1
                } else {
                    raw.positionSeconds = seconds
                }
                s.outcome = .snapshot(raw)
            }
            return (nil, s.onCommand)
        }
        hook?("seek")
        if let seekError { throw seekError }
    }

    func seek(toSeconds seconds: Double, expectedPersistentID: String) throws {
        let matched = state.withLock { s -> Bool in
            guard case .snapshot(let raw) = s.outcome,
                  raw.persistentID?.caseInsensitiveCompare(expectedPersistentID) == .orderedSame else {
                return false
            }
            return true
        }
        guard matched else { throw CancellationError() }
        try seek(toSeconds: seconds)
    }

    func playPersistentID(_ persistentID: String) throws {
        throw MusicScriptFailure.commandUnsupported("playPersistentID")
    }
}

/// 可观测恢复动作的假恢复器（零 Music 事件）。
final class FakeLyricsPlaybackRecoverer: MusicLyricsPlaybackRecovering, @unchecked Sendable {
    struct RestartCall: Sendable {
        var pid: String
        var source: MusicLibrarySource
        var priorShuffle: Bool?
    }

    typealias RestartHandler = @Sendable (
        String, MusicLibrarySource, Bool?, () throws -> Void
    ) throws -> MusicLyricsFirstTrackRestartResult

    typealias FallbackHandler = @Sendable (String, MusicLibrarySource?, () throws -> Void) throws -> Void

    private struct Records: Sendable {
        var restartCalls: [RestartCall] = []
        var fallbackCalls: [(pid: String, source: MusicLibrarySource?)] = []
        var restoredShuffles: [Bool] = []
    }

    private let records = OSAllocatedUnfairLock(initialState: Records())
    private let restartHandler: RestartHandler
    private let fallbackHandler: FallbackHandler
    private let restoreShuffleHandler: (@Sendable (Bool) -> Void)?

    init(
        restartHandler: @escaping RestartHandler,
        fallbackHandler: @escaping FallbackHandler = { _, _, _ in },
        restoreShuffleHandler: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.restartHandler = restartHandler
        self.fallbackHandler = fallbackHandler
        self.restoreShuffleHandler = restoreShuffleHandler
    }

    var restartCallCount: Int { records.withLock { $0.restartCalls.count } }
    var fallbackCallCount: Int { records.withLock { $0.fallbackCalls.count } }
    var restoredShuffles: [Bool] { records.withLock { $0.restoredShuffles } }

    func restartIfFirstTrack(
        activePID: String, in source: MusicLibrarySource, priorShuffle: Bool?,
        checkCancellation: () throws -> Void
    ) throws -> MusicLyricsFirstTrackRestartResult {
        try checkCancellation()
        records.withLock { $0.restartCalls.append(RestartCall(pid: activePID, source: source, priorShuffle: priorShuffle)) }
        return try restartHandler(activePID, source, priorShuffle, checkCancellation)
    }

    func playTrackFallback(
        activePID: String, in source: MusicLibrarySource?, checkCancellation: () throws -> Void
    ) throws {
        try checkCancellation()
        records.withLock { $0.fallbackCalls.append((activePID, source)) }
        try fallbackHandler(activePID, source, checkCancellation)
    }

    func restoreShuffle(_ enabled: Bool, checkCancellation: () throws -> Void) throws {
        try checkCancellation()
        records.withLock { $0.restoredShuffles.append(enabled) }
        restoreShuffleHandler?(enabled)
    }
}

/// 支持返回详细播放保护结果与自定义单列歌单 ID 的假资料库读取器。
final class DetailedLyricsWriteReaderFixture: MusicLibraryScriptReading, @unchecked Sendable {
    private let resultProvider: @Sendable (String, String, Bool) throws -> MusicLyricsWriteExecutionResult
    private let playlistIDs: [String]
    private let tracksHandler: (@Sendable (MusicLibrarySource) throws -> [MusicLibraryTrack])?
    private let readIDsCount = OSAllocatedUnfairLock(initialState: 0)

    init(
        playlistIDs: [String] = [],
        tracksHandler: (@Sendable (MusicLibrarySource) throws -> [MusicLibraryTrack])? = nil,
        resultProvider: @escaping @Sendable (String, String, Bool) throws -> MusicLyricsWriteExecutionResult
    ) {
        self.playlistIDs = playlistIDs
        self.tracksHandler = tracksHandler
        self.resultProvider = resultProvider
    }

    var recordedReadIDsCount: Int { readIDsCount.withLock { $0 } }

    func readPlaylists(cancellation: MusicLibraryCancellation) throws -> [MusicLibraryPlaylist] { [] }
    func readTracks(in source: MusicLibrarySource, cancellation: MusicLibraryCancellation) throws -> [MusicLibraryTrack] {
        try cancellation.check()
        return try tracksHandler?(source) ?? []
    }

    func readTrackPersistentIDs(
        in source: MusicLibrarySource,
        cancellation: MusicLibraryCancellation
    ) throws -> [String] {
        try cancellation.check()
        readIDsCount.withLock { $0 += 1 }
        return playlistIDs
    }

    func writeCustomLyrics(
        _ lyricsText: String, persistentID: String, overwriteExisting: Bool, cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteOutcome {
        try writeCustomLyricsDetailed(
            lyricsText, persistentID: persistentID, overwriteExisting: overwriteExisting, cancellation: cancellation
        ).outcome
    }

    func writeCustomLyricsDetailed(
        _ lyricsText: String, persistentID: String, overwriteExisting: Bool, cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteExecutionResult {
        try cancellation.check()
        return try resultProvider(persistentID, lyricsText, overwriteExisting)
    }
}

/// 专用于验证 Tier 2 通过 `MusicPlaybackContext.play` 恢复完整歌单上下文的假上下文执行器。
final class FakeTier2ContextExecutor: MusicPlaybackContextExecuting, @unchecked Sendable {
    struct ContextPlayCall: Sendable {
        var ids: [String]
        var startID: String
        var shuffle: Bool?
    }

    private let state = OSAllocatedUnfairLock(initialState: [ContextPlayCall]())
    private let onPlay: @Sendable (String) -> Void

    init(onPlay: @escaping @Sendable (String) -> Void) {
        self.onPlay = onPlay
    }

    var playCalls: [ContextPlayCall] { state.withLock { $0 } }

    func create(token: UUID, checkCancellation: () throws -> Void) throws -> String { "1122334455667788" }
    func append(_ ids: [String], to ownership: MusicPlaybackContextOwnership, from source: MusicLibrarySource,
                checkCancellation: () throws -> Void) throws -> [String] { ids }
    func start(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws {
        state.withLock { $0.append(ContextPlayCall(ids: ownership.trackIDs, startID: persistentID, shuffle: shuffleEnabled)) }
        onPlay(persistentID)
    }
    func reuse(_ ownership: MusicPlaybackContextOwnership, at persistentID: String, shuffleEnabled: Bool?,
               checkCancellation: () throws -> Void) throws -> Bool { false }
    func playSource(_ ids: [String], at persistentID: String, in source: MusicLibrarySource, shuffleEnabled: Bool?,
                    checkCancellation: () throws -> Void) throws -> Bool {
        state.withLock { $0.append(ContextPlayCall(ids: ids, startID: persistentID, shuffle: shuffleEnabled)) }
        onPlay(persistentID)
        return true
    }
    func shuffleSource(_ ids: [String], in source: MusicLibrarySource, checkCancellation: () throws -> Void) throws -> Bool { false }
    func shuffleManaged(_ ownership: MusicPlaybackContextOwnership, checkCancellation: () throws -> Void) throws -> Bool { false }
    func remove(_ ownership: MusicPlaybackContextOwnership) throws -> Bool { true }
    func stopForCleanup(checkCancellation: () throws -> Void) throws -> Bool { true }
    func remove(_ ownership: MusicPlaybackContextOwnership, allowStoppedCurrent: Bool,
                checkCancellation: () throws -> Void) throws -> Bool { true }
}

extension MusicLyricsRecoveryTiming {
    static let fastTest = MusicLyricsRecoveryTiming(
        postWriteObservationDelayNs: 10_000_000,
        readinessTimeout: .milliseconds(300),
        readinessPollInterval: 0.005,
        seekConfirmTimeout: .milliseconds(200),
        seekConfirmPollInterval: 0.005
    )
}
