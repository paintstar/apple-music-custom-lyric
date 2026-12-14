import Foundation
import ShinAppleKit

// MARK: - 歌词写入恢复的同步读写步骤（在 playbackCommandQueue 上调用）

extension MusicScriptPlaybackController {
    enum PreRecoveryInspection {
        case abort
        case alreadyActive
        case needsRecovery
    }

    func inspectBeforeLyricsRecovery(
        activePID: String,
        checkValid: () throws -> Void
    ) throws -> PreRecoveryInspection {
        for attempt in 0..<2 {
            try checkValid()
            let outcome = try readSnapshotForLyricsRecovery(checkValid: checkValid)
            switch outcome {
            case .musicNotRunning, .failed:
                return .abort
            case .identityChangedDuringRead:
                if attempt == 1 { return .abort }
                continue
            case .noCurrentTrack:
                return .needsRecovery
            case .snapshot(let raw):
                guard let pid = raw.persistentID else {
                    return raw.playerStateCode == MusicScriptPlayerState.stopped ? .needsRecovery : .abort
                }
                guard Self.isSamePersistentID(pid, activePID) else { return .abort }
                if raw.playerStateCode == MusicScriptPlayerState.stopped {
                    return .needsRecovery
                }
                if raw.playerStateCode == MusicScriptPlayerState.playing
                    || raw.playerStateCode == MusicScriptPlayerState.paused {
                    return .alreadyActive
                }
                return .abort
            }
        }
        return .abort
    }

    func waitForLyricsRecoveryTrackReady(
        activePID: String,
        checkValid: () throws -> Void
    ) throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: lyricsRecoveryTiming.readinessTimeout)
        while true {
            try checkValid()
            let outcome = try readSnapshotForLyricsRecovery(checkValid: checkValid)
            switch outcome {
            case .snapshot(let raw):
                if let pid = raw.persistentID {
                    guard Self.isSamePersistentID(pid, activePID) else { return false }
                    if raw.playerStateCode == MusicScriptPlayerState.playing
                        || raw.playerStateCode == MusicScriptPlayerState.paused {
                        return true
                    }
                }
            case .musicNotRunning, .failed:
                return false
            case .noCurrentTrack, .identityChangedDuringRead:
                break
            }
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: lyricsRecoveryTiming.readinessPollInterval)
        }
    }

    func restorePositionAfterLyricsRecovery(
        targetSeconds: Double,
        activePID: String,
        checkValid: () throws -> Void
    ) throws -> Bool {
        try performExpectedSeekForLyricsRecovery(
            targetSeconds: targetSeconds,
            activePID: activePID,
            checkValid: checkValid
        )
        let deadline = ContinuousClock.now.advanced(by: lyricsRecoveryTiming.seekConfirmTimeout)
        let bounceThreshold = min(0.45, targetSeconds * 0.5)
        let minAcceptedPos = max(bounceThreshold, targetSeconds - 1.5)
        var retriedZeroBounce = false
        while true {
            try checkValid()
            let outcome = try readSnapshotForLyricsRecovery(checkValid: checkValid)
            switch outcome {
            case .snapshot(let raw):
                guard Self.isSamePersistentID(raw.persistentID, activePID) else { return false }
                if let pos = raw.positionSeconds, pos.isFinite {
                    if !retriedZeroBounce, pos < bounceThreshold {
                        retriedZeroBounce = true
                        try performExpectedSeekForLyricsRecovery(
                            targetSeconds: targetSeconds,
                            activePID: activePID,
                            checkValid: checkValid
                        )
                    } else if pos >= minAcceptedPos && pos <= targetSeconds + 3.0 {
                        return true
                    }
                }
            case .musicNotRunning, .failed:
                return false
            case .noCurrentTrack, .identityChangedDuringRead:
                break
            }
            guard ContinuousClock.now < deadline else { return true }
            Thread.sleep(forTimeInterval: lyricsRecoveryTiming.seekConfirmPollInterval)
        }
    }

    func performExpectedSeekForLyricsRecovery(
        targetSeconds: Double,
        activePID: String,
        checkValid: () throws -> Void
    ) throws {
        try checkValid()
        try executionGate.withCancellableLock {
            try executorLock.withLock {
                try checkValid()
                try executor.seek(toSeconds: targetSeconds, expectedPersistentID: activePID)
            }
        }
    }

    func restorePausedStateAfterLyricsRecovery(
        activePID: String,
        checkValid: () throws -> Void
    ) throws {
        try checkValid()
        try executionGate.withCancellableLock {
            try executorLock.withLock {
                try checkValid()
                guard case .snapshot(let raw) = executor.readSnapshot(),
                      Self.isSamePersistentID(raw.persistentID, activePID) else {
                    return
                }
                if raw.playerStateCode != MusicScriptPlayerState.paused {
                    try executor.pause()
                }
            }
        }
    }

    func readSnapshotForLyricsRecovery(
        checkValid: () throws -> Void
    ) throws -> MusicSnapshotOutcome {
        try executionGate.withCancellableLock {
            try executorLock.withLock {
                try checkValid()
                return executor.readSnapshot()
            }
        }
    }
}
