import Foundation
import ShinAppleKit

// MARK: - 歌词写入后掉播的三层无缝恢复编排

extension MusicScriptPlaybackController {
    private enum FirstPassRecoveryOutcome: Sendable {
        case finished
        case fetchPlaylistIDsForTier2(MusicLibrarySource)
    }

    /// 歌词写入掉播后的三层恢复流程（在 playbackCommandQueue 上串行执行，绝不递增 userPlaybackActionEpoch）。
    func recoverPlaybackAfterLyricsWrite(
        _ preservation: MusicLyricsPlaybackPreservation,
        expectedActionEpoch: Int,
        recoveryTaskID: UUID
    ) async {
        if isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) {
            do {
                try await executeLyricsRecoveryPasses(
                    preservation: preservation,
                    expectedActionEpoch: expectedActionEpoch
                )
            } catch {
                // 恢复失败绝不掩盖已成功写入的结果，由下方统一清理保护并异步刷新权威快照。
            }
        }
        await finishLyricsRecoveryAndRefresh(
            expectedActionEpoch: expectedActionEpoch,
            recoveryTaskID: recoveryTaskID
        )
    }

    /// 针对写前暂停后 `play` 被 Music 静默吞掉的场景，经内部队列确认仍在原曲暂停态后补播一次。
    func retrySilentlySwallowedPlay(
        activePID: String,
        expectedActionEpoch: Int
    ) async {
        do {
            let sentPlay = try await runOnPlaybackQueue(expectedActionEpoch: expectedActionEpoch) { [self] checkValid in
                try checkValid()
                return try executionGate.withCancellableLock {
                    try executorLock.withLock {
                        try checkValid()
                        guard case .snapshot(let raw) = executor.readSnapshot(),
                              Self.isSamePersistentID(raw.persistentID, activePID),
                              raw.playerStateCode == MusicScriptPlayerState.paused else {
                            return false
                        }
                        try executor.play()
                        return true
                    }
                }
            }
            if sentPlay, isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) {
                _ = await sampleOnceAsync()
            }
        } catch {
            // 补播失败绝不掩盖已成功写入的歌词结果。
        }
    }

    private func executeLyricsRecoveryPasses(
        preservation: MusicLyricsPlaybackPreservation,
        expectedActionEpoch: Int
    ) async throws {
        let firstPass = try await runFirstPassLyricsRecovery(
            preservation: preservation,
            expectedActionEpoch: expectedActionEpoch
        )
        guard case let .fetchPlaylistIDsForTier2(source) = firstPass else { return }
        guard isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else { return }
        // 在播放命令队列外异步读取单列 persistent ID，避免占用 playback 预留导致后台 OSA 门互锁。
        let playlistIDs = try? await libraryCache.trackPersistentIDs(in: source)
        guard isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else { return }
        try await runSecondPassLyricsRecovery(
            preservation: preservation,
            source: source,
            playlistIDs: playlistIDs,
            expectedActionEpoch: expectedActionEpoch
        )
    }

    private func runFirstPassLyricsRecovery(
        preservation: MusicLyricsPlaybackPreservation,
        expectedActionEpoch: Int
    ) async throws -> FirstPassRecoveryOutcome {
        try await runOnPlaybackQueue(expectedActionEpoch: expectedActionEpoch) { [self] checkValid in
            try checkValid()
            guard try inspectBeforeLyricsRecovery(
                activePID: preservation.activePersistentID,
                checkValid: checkValid
            ) == .needsRecovery else {
                return .finished
            }
            if let source = preservation.priorPlaylist {
                do {
                    let result = try lyricsPlaybackRecoverer.restartIfFirstTrack(
                        activePID: preservation.activePersistentID,
                        in: source,
                        priorShuffle: preservation.priorShuffleEnabled,
                        checkCancellation: checkValid
                    )
                    switch result {
                    case .started(let previousShuffle):
                        try completePostStartRecovery(
                            preservation: preservation,
                            tier1DisabledShuffle: previousShuffle == true,
                            expectedActionEpoch: expectedActionEpoch,
                            checkValid: checkValid
                        )
                        return .finished
                    case .notFirst:
                        if case .playlist = source { return .fetchPlaylistIDsForTier2(source) }
                    }
                } catch {
                    if Self.isFatalLyricsRecoveryError(error) { throw error }
                    if case .playlist = source { return .fetchPlaylistIDsForTier2(source) }
                }
            }
            try performTier3AndComplete(
                preservation: preservation,
                expectedActionEpoch: expectedActionEpoch,
                checkValid: checkValid
            )
            return .finished
        }
    }

    private func runSecondPassLyricsRecovery(
        preservation: MusicLyricsPlaybackPreservation,
        source: MusicLibrarySource,
        playlistIDs: [String]?,
        expectedActionEpoch: Int
    ) async throws {
        try await runOnPlaybackQueue(expectedActionEpoch: expectedActionEpoch) { [self] checkValid in
            try checkValid()
            guard try inspectBeforeLyricsRecovery(
                activePID: preservation.activePersistentID,
                checkValid: checkValid
            ) == .needsRecovery else {
                return
            }
            if try performTier2ContextIfEligible(
                playlistIDs: playlistIDs,
                preservation: preservation,
                source: source,
                checkValid: checkValid
            ) {
                try completePostStartRecovery(
                    preservation: preservation,
                    tier1DisabledShuffle: false,
                    expectedActionEpoch: expectedActionEpoch,
                    checkValid: checkValid
                )
            } else {
                try performTier3AndComplete(
                    preservation: preservation,
                    expectedActionEpoch: expectedActionEpoch,
                    checkValid: checkValid
                )
            }
        }
    }

    private func performTier2ContextIfEligible(
        playlistIDs: [String]?,
        preservation: MusicLyricsPlaybackPreservation,
        source: MusicLibrarySource,
        checkValid: () throws -> Void
    ) throws -> Bool {
        guard let playlistIDs,
              let resolved = Self.dedupedPlaylistIDsForTier2(
                  playlistIDs,
                  activePID: preservation.activePersistentID
              ) else {
            return false
        }
        do {
            try playbackContext.play(
                resolved.ids,
                startingAt: resolved.matchedActiveID,
                in: source,
                shuffleEnabled: preservation.priorShuffleEnabled,
                checkCancellation: checkValid
            )
            return true
        } catch {
            if Self.isFatalLyricsRecoveryError(error) { throw error }
            return false
        }
    }

    private func performTier3AndComplete(
        preservation: MusicLyricsPlaybackPreservation,
        expectedActionEpoch: Int,
        checkValid: () throws -> Void
    ) throws {
        try checkValid()
        try lyricsPlaybackRecoverer.playTrackFallback(
            activePID: preservation.activePersistentID,
            in: preservation.priorPlaylist,
            checkCancellation: checkValid
        )
        try completePostStartRecovery(
            preservation: preservation,
            tier1DisabledShuffle: false,
            expectedActionEpoch: expectedActionEpoch,
            checkValid: checkValid
        )
    }

    private func completePostStartRecovery(
        preservation: MusicLyricsPlaybackPreservation,
        tier1DisabledShuffle: Bool,
        expectedActionEpoch: Int,
        checkValid: () throws -> Void
    ) throws {
        var encounteredFatalError = false
        var shuffleRestored = false
        var confirmedFinalPaused = false
        defer {
            if !encounteredFatalError {
                compensatePostStartRecovery(
                    preservation: preservation,
                    needsShuffleRestore: tier1DisabledShuffle && !shuffleRestored,
                    needsPausedRestore: preservation.priorState == .paused && !confirmedFinalPaused,
                    expectedActionEpoch: expectedActionEpoch
                )
            }
        }
        do {
            let ready = try waitForLyricsRecoveryTrackReady(
                activePID: preservation.activePersistentID,
                checkValid: checkValid
            )
            // 原暂停曲目一就绪先止声再恢复 shuffle，减少一次 AppleScript 往返期间的外放窗口。
            if ready, preservation.priorState == .paused {
                try restorePausedStateAfterLyricsRecovery(
                    activePID: preservation.activePersistentID,
                    checkValid: checkValid
                )
            }
            if tier1DisabledShuffle {
                try checkValid()
                try? lyricsPlaybackRecoverer.restoreShuffle(true, checkCancellation: checkValid)
                shuffleRestored = true
            }
            guard ready else { return }
            if let targetSeconds = preservation.targetPositionSeconds {
                let stillOnTrack = try restorePositionAfterLyricsRecovery(
                    targetSeconds: targetSeconds,
                    activePID: preservation.activePersistentID,
                    checkValid: checkValid
                )
                guard stillOnTrack else { return }
            }
            if preservation.priorState == .paused {
                try restorePausedStateAfterLyricsRecovery(
                    activePID: preservation.activePersistentID,
                    checkValid: checkValid
                )
                confirmedFinalPaused = true
            }
        } catch {
            encounteredFatalError = Self.isUnrecoverableMusicError(error)
            throw error
        }
    }

    private func compensatePostStartRecovery(
        preservation: MusicLyricsPlaybackPreservation,
        needsShuffleRestore: Bool,
        needsPausedRestore: Bool,
        expectedActionEpoch: Int
    ) {
        guard needsShuffleRestore || needsPausedRestore,
              isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else {
            return
        }
        let guardCheck: () throws -> Void = { [self] in
            guard isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else {
                throw CancellationError()
            }
        }
        if needsShuffleRestore {
            try? lyricsPlaybackRecoverer.restoreShuffle(true, checkCancellation: guardCheck)
        }
        if needsPausedRestore {
            try? restorePausedStateAfterLyricsRecovery(
                activePID: preservation.activePersistentID,
                checkValid: guardCheck
            )
        }
    }

    private func finishLyricsRecoveryAndRefresh(
        expectedActionEpoch: Int,
        recoveryTaskID: UUID
    ) async {
        let shouldRefresh = state.withLock { s -> Bool in
            guard !s.disposed, s.userPlaybackActionEpoch == expectedActionEpoch else {
                if s.lyricsRecoveryTaskID == recoveryTaskID {
                    s.lyricsRecoveryTask = nil; s.lyricsRecoveryTaskID = nil
                }
                if s.finalizingLyricsRecoveryTaskID == recoveryTaskID {
                    s.finalizingLyricsRecoveryTask = nil; s.finalizingLyricsRecoveryTaskID = nil
                }
                return false
            }
            if s.lyricsWriteReadback?.isRecovering == true {
                s.lyricsWriteReadback = nil
            }
            // 将仅剩收尾采样的任务移入不可 join 槽位，避免新掉播写入误 join 旧任务。
            if s.lyricsRecoveryTaskID == recoveryTaskID {
                s.finalizingLyricsRecoveryTask = s.lyricsRecoveryTask
                s.finalizingLyricsRecoveryTaskID = recoveryTaskID
                s.lyricsRecoveryTask = nil
                s.lyricsRecoveryTaskID = nil
            }
            return true
        }
        if shouldRefresh {
            _ = await sampleOnceAsync()
        }
        state.withLock { s in
            if s.finalizingLyricsRecoveryTaskID == recoveryTaskID {
                s.finalizingLyricsRecoveryTask = nil
                s.finalizingLyricsRecoveryTaskID = nil
            }
        }
    }

    private func runOnPlaybackQueue<Value: Sendable>(
        expectedActionEpoch: Int,
        _ body: @escaping @Sendable (() throws -> Void) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let cancellation = MusicLibraryCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                playbackCommandQueue.async(cancellation: cancellation) { [self] in
                    let checkValid = { [self] in
                        try cancellation.check()
                        guard isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else {
                            throw CancellationError()
                        }
                    }
                    do {
                        try checkValid()
                        let value = try body(checkValid)
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func dedupedPlaylistIDsForTier2(
        _ rawIDs: [String],
        activePID: String,
        maxCount: Int = 256
    ) -> (ids: [String], matchedActiveID: String)? {
        var seen = Set<String>()
        var result: [String] = []
        var matchedActiveID: String?
        for id in rawIDs where SongBinding.isValidPersistentID(id) {
            let key = id.uppercased()
            guard seen.insert(key).inserted else { continue }
            result.append(id)
            if result.count > maxCount { return nil }
            if matchedActiveID == nil, isSamePersistentID(id, activePID) {
                matchedActiveID = id
            }
        }
        guard let matchedActiveID, !result.isEmpty else { return nil }
        return (result, matchedActiveID)
    }

    static func isSamePersistentID(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    static func isFatalLyricsRecoveryError(_ error: Error) -> Bool {
        error is CancellationError || isUnrecoverableMusicError(error)
    }

    private static func isUnrecoverableMusicError(_ error: Error) -> Bool {
        guard let failure = error as? MusicScriptFailure else { return false }
        return failure == .musicNotRunning || failure == .permissionDenied
    }
}
