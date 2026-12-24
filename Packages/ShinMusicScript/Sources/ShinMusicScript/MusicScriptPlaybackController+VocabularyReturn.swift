import Foundation
import ShinAppleKit

// MARK: - 原声例句返程书签：捕获、固定与三层一键恢复

extension MusicScriptPlaybackController {
    private enum FirstPassVocabularyReturnOutcome: Sendable {
        case finished(Bool)
        case fetchPlaylistIDs(MusicLibrarySource)
    }

    public func setPinnedManagedPlaylistID(_ playlistID: String?) { playbackContext.setPinnedPlaylistID(playlistID) }

    public func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext? {
        try Task.checkCancellation()
        guard !isDisposed else { throw CancellationError() }
        return try await runVocabularyReturnOnQueue(expectedActionEpoch: nil) { [self] checkValid in
            let ownedIDs = Set(playbackContext.ownedPlaylistNames().keys)
            return try vocabularyReturnExecutor.capture(ownedPlaylistIDs: ownedIDs, checkCancellation: checkValid)
        }
    }

    public func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool {
        try Task.checkCancellation()
        guard !isDisposed else { throw CancellationError() }
        guard let activePID = MusicScriptMapping.persistentID(fromTrackRef: context.trackKey) else { return false }
        invalidateLyricsPlaybackProtection()
        let expectedActionEpoch = state.withLock { s -> Int in s.vocabularyReadback = nil; return s.userPlaybackActionEpoch }
        let firstPass = try await runVocabularyReturnOnQueue(expectedActionEpoch: expectedActionEpoch) { [self] checkValid in
            try performFirstPassVocabularyReturn(context: context, activePID: activePID, checkValid: checkValid)
        }
        let restored: Bool
        switch firstPass {
        case .finished(let ok): restored = ok
        case .fetchPlaylistIDs(let source):
            try Task.checkCancellation()
            guard isVocabularyReturnValid(expectedActionEpoch: expectedActionEpoch) else { throw CancellationError() }
            // 在 playbackCommandQueue 之外读取歌单 ID，避免持播放预留与后台 OSA 门互锁。
            let playlistIDs = try? await libraryCache.trackPersistentIDs(in: source)
            try Task.checkCancellation()
            guard isVocabularyReturnValid(expectedActionEpoch: expectedActionEpoch) else { throw CancellationError() }
            restored = try await runVocabularyReturnOnQueue(expectedActionEpoch: expectedActionEpoch) { [self] checkValid in
                try performSecondPassVocabularyReturn(
                    context: context, activePID: activePID, source: source, playlistIDs: playlistIDs, checkValid: checkValid
                )
            }
        }
        if restored, isVocabularyReturnValid(expectedActionEpoch: expectedActionEpoch) { _ = await sampleOnceAsync() }
        return restored
    }

    private func performFirstPassVocabularyReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, checkValid: () throws -> Void
    ) throws -> FirstPassVocabularyReturnOutcome {
        try checkValid()
        switch try readSnapshotForLyricsRecovery(checkValid: checkValid) {
        case .musicNotRunning: throw MusicScriptFailure.musicNotRunning
        case .failed(let failure) where failure == .permissionDenied || failure == .musicNotRunning: throw failure
        case .snapshot(let raw)
            where Self.isSamePersistentID(raw.persistentID, activePID)
                && (raw.playerStateCode == MusicScriptPlayerState.playing || raw.playerStateCode == MusicScriptPlayerState.paused):
            // Fast Path 0：同曲未换队列，直接恢复循环、位置与播放/暂停态。
            return .finished(try performFastPath0VocabularyReturn(context: context, activePID: activePID, checkValid: checkValid))
        default: break
        }
        if context.isManagedSource, case let .playlist(managedID) = context.source,
           let ownership = playbackContext.ownership(forPlaylistID: managedID),
           let managedOutcome = try tryManagedPlaylistReturn(
               ownership: ownership, context: context, activePID: activePID, checkValid: checkValid
           ) {
            return .finished(managedOutcome)
        }
        if let tier1Outcome = try tryTier1FirstTrackReturn(context: context, activePID: activePID, checkValid: checkValid) {
            return .finished(tier1Outcome)
        }
        if context.shuffleEnabled == true {
            return .finished(try performTier3VocabularyReturn(
                context: context, activePID: activePID, shuffleToRestore: true, checkValid: checkValid
            ))
        }
        return .fetchPlaylistIDs(context.source)
    }

    private func performFastPath0VocabularyReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, checkValid: () throws -> Void
    ) throws -> Bool {
        if context.priorStatus == .paused { try restorePausedStateAfterLyricsRecovery(activePID: activePID, checkValid: checkValid) }
        try restoreRepeatIfPresent(context.repeatMode, checkValid: checkValid)
        let targetSeconds = Double(context.clampedRestorePositionMs) / 1_000.0
        guard try restorePositionAfterLyricsRecovery(targetSeconds: targetSeconds, activePID: activePID, checkValid: checkValid) else {
            return false
        }
        try ensureFinalStatusAfterVocabularyReturn(context.priorStatus, activePID: activePID, checkValid: checkValid)
        return true
    }

    private func tryManagedPlaylistReturn(
        ownership: MusicPlaybackContextOwnership, context: VocabularyPlaybackReturnContext,
        activePID: String, checkValid: () throws -> Void
    ) throws -> Bool? {
        if let firstID = ownership.trackIDs.first, Self.isSamePersistentID(firstID, activePID) {
            return try runNonFatalVocabularyReturn {
                guard try playbackContext.executor.reuse(
                    ownership, at: firstID, shuffleEnabled: context.shuffleEnabled, checkCancellation: checkValid
                ) else { return nil }
                return try completePostStartVocabularyReturn(
                    context: context, activePID: firstID, shuffleToRestore: nil, checkValid: checkValid
                )
            }
        }
        guard let matchedID = ownership.trackIDs.first(where: { Self.isSamePersistentID($0, activePID) }) else { return nil }
        return try runNonFatalVocabularyReturn {
            if context.shuffleEnabled == true {
                try lyricsPlaybackRecoverer.playTrackFallback(
                    activePID: matchedID, in: .playlist(id: ownership.playlistID), checkCancellation: checkValid
                )
                return try completePostStartVocabularyReturn(
                    context: context, activePID: matchedID, shuffleToRestore: true, checkValid: checkValid
                )
            }
            try playbackContext.play(
                ownership.trackIDs, startingAt: matchedID,
                in: .playlist(id: ownership.playlistID), shuffleEnabled: false, checkCancellation: checkValid
            )
            return try completePostStartVocabularyReturn(
                context: context, activePID: matchedID, shuffleToRestore: nil, checkValid: checkValid
            )
        }
    }

    private func tryTier1FirstTrackReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, checkValid: () throws -> Void
    ) throws -> Bool? {
        try runNonFatalVocabularyReturn {
            let result = try lyricsPlaybackRecoverer.restartIfFirstTrack(
                activePID: activePID, in: context.source, priorShuffle: context.shuffleEnabled, checkCancellation: checkValid
            )
            guard case .started(let previousShuffle) = result else { return nil }
            let shuffleToRestore: Bool? = (context.shuffleEnabled == true
                || (context.shuffleEnabled == nil && previousShuffle == true)) ? true : nil
            return try completePostStartVocabularyReturn(
                context: context, activePID: activePID, shuffleToRestore: shuffleToRestore, checkValid: checkValid
            )
        }
    }

    private func performSecondPassVocabularyReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, source: MusicLibrarySource,
        playlistIDs: [String]?, checkValid: () throws -> Void
    ) throws -> Bool {
        if let playlistIDs, let resolved = Self.dedupedPlaylistIDsForTier2(playlistIDs, activePID: activePID),
           let tier2Outcome = try runNonFatalVocabularyReturn({
               try playbackContext.play(
                   resolved.ids, startingAt: resolved.matchedActiveID,
                   in: source, shuffleEnabled: context.shuffleEnabled, checkCancellation: checkValid
               )
               return try completePostStartVocabularyReturn(
                   context: context, activePID: resolved.matchedActiveID, shuffleToRestore: nil, checkValid: checkValid
               )
           }) {
            return tier2Outcome
        }
        return try performTier3VocabularyReturn(
            context: context, activePID: activePID, shuffleToRestore: context.shuffleEnabled, checkValid: checkValid
        )
    }

    private func performTier3VocabularyReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, shuffleToRestore: Bool?, checkValid: () throws -> Void
    ) throws -> Bool {
        try runNonFatalVocabularyReturn {
            try lyricsPlaybackRecoverer.playTrackFallback(activePID: activePID, in: context.source, checkCancellation: checkValid)
            return try completePostStartVocabularyReturn(
                context: context, activePID: activePID, shuffleToRestore: shuffleToRestore, checkValid: checkValid
            )
        } ?? false
    }

    private func completePostStartVocabularyReturn(
        context: VocabularyPlaybackReturnContext, activePID: String, shuffleToRestore: Bool?, checkValid: () throws -> Void
    ) throws -> Bool {
        let ready = try waitForLyricsRecoveryTrackReady(activePID: activePID, checkValid: checkValid)
        if ready, context.priorStatus == .paused {
            try restorePausedStateAfterLyricsRecovery(activePID: activePID, checkValid: checkValid)
        }
        if let shuffleToRestore {
            try checkValid()
            _ = try runNonFatalVocabularyReturn {
                try lyricsPlaybackRecoverer.restoreShuffle(shuffleToRestore, checkCancellation: checkValid)
            }
        }
        try restoreRepeatIfPresent(context.repeatMode, checkValid: checkValid)
        guard ready else { return false }
        let targetMs = context.clampedRestorePositionMs
        if targetMs > 0 {
            let stillOnTrack = try restorePositionAfterLyricsRecovery(
                targetSeconds: Double(targetMs) / 1_000.0, activePID: activePID, checkValid: checkValid
            )
            guard stillOnTrack else { return false }
        }
        try ensureFinalStatusAfterVocabularyReturn(context.priorStatus, activePID: activePID, checkValid: checkValid)
        return true
    }

    private func restoreRepeatIfPresent(_ mode: PlaybackRepeatMode?, checkValid: () throws -> Void) throws {
        guard let mode else { return }
        try checkValid()
        _ = try runNonFatalVocabularyReturn { try vocabularyReturnExecutor.restoreRepeat(mode, checkCancellation: checkValid) }
    }

    private func ensureFinalStatusAfterVocabularyReturn(
        _ status: VocabularyPlaybackReturnContext.PriorStatus, activePID: String, checkValid: () throws -> Void
    ) throws {
        if status == .paused { try restorePausedStateAfterLyricsRecovery(activePID: activePID, checkValid: checkValid); return }
        try checkValid()
        try executionGate.withCancellableLock {
            try executorLock.withLock {
                try checkValid()
                guard case .snapshot(let raw) = executor.readSnapshot(),
                      Self.isSamePersistentID(raw.persistentID, activePID) else { return }
                if raw.playerStateCode != MusicScriptPlayerState.playing { try executor.play() }
            }
        }
    }

    private func runNonFatalVocabularyReturn<Value>(_ operation: () throws -> Value?) throws -> Value? {
        do { return try operation() } catch {
            if Self.isFatalVocabularyReturnError(error) { throw error }
            return nil
        }
    }

    private func runVocabularyReturnOnQueue<Value: Sendable>(
        expectedActionEpoch: Int?, _ body: @escaping @Sendable (() throws -> Void) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let cancellation = MusicLibraryCancellation()
        do {
            return try await withTaskCancellationHandler {
                let value = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                    playbackCommandQueue.async(cancellation: cancellation) { [self] in
                        let checkValid = { [self] in
                            try cancellation.check()
                            guard isVocabularyReturnValid(expectedActionEpoch: expectedActionEpoch) else { throw CancellationError() }
                        }
                        do { try checkValid(); continuation.resume(returning: try body(checkValid)) } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                try Task.checkCancellation()
                return value
            } onCancel: { cancellation.cancel() }
        } catch let failure as MusicScriptFailure {
            throw MusicScriptMapping.playbackError(for: failure)
        } catch let contextError as MusicPlaybackContextError where contextError.appleEventCode == -1743 {
            throw PlaybackError.unauthorized
        } catch let contextError as MusicPlaybackContextError where contextError.appleEventCode == -600 {
            throw PlaybackError.musicNotRunning
        }
    }

    private func isVocabularyReturnValid(expectedActionEpoch: Int?) -> Bool {
        state.withLock { !$0.disposed && (expectedActionEpoch == nil || $0.userPlaybackActionEpoch == expectedActionEpoch) }
    }

    private static func isFatalVocabularyReturnError(_ error: Error) -> Bool {
        if Self.isFatalLyricsRecoveryError(error) { return true }
        if let playbackError = error as? PlaybackError { return playbackError == .unauthorized || playbackError == .musicNotRunning }
        if let contextError = error as? MusicPlaybackContextError {
            return contextError.appleEventCode == -1743 || contextError.appleEventCode == -600
        }
        return false
    }
}
