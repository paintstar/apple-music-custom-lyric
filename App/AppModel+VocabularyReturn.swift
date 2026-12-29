import Foundation
import ShinAppleKit
import ShinAppServices

/// 原声例句返程书签恢复、清除与播完自动暂停调度。
@MainActor
extension AppModel {
    func restoreVocabularyReturnContext() {
        guard !isTerminating, !isRestoringVocabularyReturn, !isChangingTrack,
              let context = vocabularyReturnContext else { return }
        disarmVocabularyAutoPause()
        didAutoPauseVocabularyExample = false
        vocabularyReturnMessage = nil
        isRestoringVocabularyReturn = true
        let generation = vocabularyReturnGeneration
        vocabularyReturnRestoreTask?.cancel()
        vocabularyReturnRestoreTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.vocabularyReturnGeneration == generation {
                    self.isRestoringVocabularyReturn = false
                    self.vocabularyReturnRestoreTask = nil
                }
            }
            await self.performRestoreVocabularyReturnContext(context, generation: generation)
        }
    }

    func dismissVocabularyReturnContext() {
        clearVocabularyReturnContext()
    }

    func clearVocabularyReturnContext() {
        vocabularyReturnGeneration += 1
        disarmVocabularyAutoPause()
        vocabularyReturnRestoreTask?.cancel()
        vocabularyReturnRestoreTask = nil
        isRestoringVocabularyReturn = false
        vocabularyReturnContext = nil
        didAutoPauseVocabularyExample = false
        vocabularyReturnMessage = nil
        controller.setPinnedManagedPlaylistID(nil)
    }

    func disarmVocabularyAutoPause() {
        vocabularyAutoPauseGeneration += 1
        vocabularyAutoPause.disarm()
        vocabularyAutoPauseTask?.cancel()
        vocabularyAutoPauseTask = nil
        vocabularyAutoPauseActionTask?.cancel()
        vocabularyAutoPauseActionTask = nil
    }

    func armVocabularyAutoPause(
        _ target: VocabularyAutoPauseEvaluator.Target,
        for snapshot: PlaybackSnapshot
    ) {
        vocabularyAutoPauseGeneration += 1
        vocabularyAutoPauseTask?.cancel()
        vocabularyAutoPauseTask = nil
        vocabularyAutoPauseActionTask?.cancel()
        vocabularyAutoPauseActionTask = nil
        vocabularyAutoPause.arm(target)
        evaluateVocabularyAutoPauseIfNeeded(for: snapshot)
    }

    func evaluateVocabularyAutoPauseIfNeeded(for snapshot: PlaybackSnapshot) {
        guard !isTerminating, pendingSeek == nil, !isChangingTrack else { return }
        let nowMs = Self.monotonicNowMs()
        let syncedSnapshot = lyricsSynchronizedSnapshot(for: snapshot)
        let estimate = lyricsEstimatedPositionMs(nowMonotonicMs: nowMs)
        let action = vocabularyAutoPause.evaluate(
            snapshot: syncedSnapshot,
            estimatedPositionMs: estimate.positionMs,
            isStale: estimate.isStale,
            nowMonotonicMs: nowMs
        )
        switch action {
        case .none:
            break
        case .hold, .disarm:
            vocabularyAutoPauseTask?.cancel()
            vocabularyAutoPauseTask = nil
        case .pauseNow:
            vocabularyAutoPauseTask?.cancel()
            vocabularyAutoPauseTask = nil
            performVocabularyAutoPause(expected: snapshot, generation: vocabularyAutoPauseGeneration)
        case .scheduleCheck(let afterMs):
            scheduleVocabularyAutoPauseCheck(afterMs: afterMs, generation: vocabularyAutoPauseGeneration)
        }
    }

    private func performRestoreVocabularyReturnContext(
        _ context: VocabularyPlaybackReturnContext,
        generation: Int
    ) async {
        do {
            let restored = try await controller.restoreVocabularyReturnContext(context)
            guard !Task.isCancelled, !isTerminating,
                  vocabularyReturnGeneration == generation,
                  vocabularyReturnContext == context else { return }
            if restored {
                vocabularyReturnContext = nil
                vocabularyReturnMessage = nil
                didAutoPauseVocabularyExample = false
                controller.setPinnedManagedPlaylistID(nil)
                applySnapshot(controller.snapshot(), restartingClock: true)
                playbackOptions.refreshAfterPlayback()
            } else {
                vocabularyReturnMessage = "原播放来源或曲目已不可用，请重试或忽略。"
            }
        } catch is CancellationError {
        } catch let error as PlaybackError {
            guard !isTerminating, vocabularyReturnGeneration == generation,
                  vocabularyReturnContext == context else { return }
            vocabularyReturnMessage = restoreFailureMessage(for: error)
        } catch {
            guard !isTerminating, vocabularyReturnGeneration == generation,
                  vocabularyReturnContext == context else { return }
            vocabularyReturnMessage = "返回原播放失败：\(ErrorText.describe(error))"
        }
    }

    private func scheduleVocabularyAutoPauseCheck(afterMs: Int64, generation: Int) {
        vocabularyAutoPauseTask?.cancel()
        let delayMs = max(1, afterMs)
        vocabularyAutoPauseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delayMs))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.isTerminating,
                  self.vocabularyAutoPauseGeneration == generation else { return }
            self.vocabularyAutoPauseTask = nil
            self.evaluateVocabularyAutoPauseIfNeeded(for: self.controller.snapshot())
        }
    }

    private func performVocabularyAutoPause(expected: PlaybackSnapshot, generation: Int) {
        vocabularyAutoPauseActionTask?.cancel()
        vocabularyAutoPauseActionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.vocabularyAutoPauseGeneration == generation {
                    self.vocabularyAutoPauseActionTask = nil
                }
            }
            guard self.canExecuteAutoPause(expected: expected, generation: generation),
                  self.controller.snapshot().status == .playing else { return }
            do {
                guard let confirmed = try await self.confirmOrRetryAutoPause(
                    expected: expected, generation: generation
                ) else { return }
                self.applySnapshot(confirmed)
                if confirmed.status == .paused || confirmed.status == .idle {
                    self.didAutoPauseVocabularyExample = true
                }
            } catch is CancellationError {
            } catch {
                // 播完自动暂停为最佳努力，不打断当前收听体验。
            }
        }
    }

    private func confirmOrRetryAutoPause(
        expected: PlaybackSnapshot, generation: Int
    ) async throws -> PlaybackSnapshot? {
        try await controller.pause()
        guard canExecuteAutoPause(expected: expected, generation: generation) else { return nil }
        let first = controller.snapshot()
        guard first.status == .playing else { return first }
        try await Task.sleep(for: .milliseconds(120))
        guard canExecuteAutoPause(expected: expected, generation: generation) else { return nil }
        let afterWait = controller.snapshot()
        guard afterWait.status == .playing else { return afterWait }
        try await controller.pause()
        guard canExecuteAutoPause(expected: expected, generation: generation) else { return nil }
        return controller.snapshot()
    }

    private func canExecuteAutoPause(expected: PlaybackSnapshot, generation: Int) -> Bool {
        !Task.isCancelled && !isTerminating
            && vocabularyAutoPauseGeneration == generation
            && isCurrentTrack(expected)
    }

    private func restoreFailureMessage(for error: PlaybackError) -> String {
        switch error {
        case .unauthorized:
            handlePlaybackError(.unauthorized)
            return "尚未授予「音乐」App 自动化访问权限，请授权后重试。"
        case .musicNotRunning:
            return "「音乐」App 未运行，请打开后重试返回。"
        case .trackUnavailable:
            return "原曲目已不在本机资料库中，无法恢复播放。"
        case .network:
            return "网络失败，无法恢复原播放。"
        case .configurationMissing:
            return "应用配置不可用，无法恢复原播放。"
        case .userCancelled:
            return "返回播放已取消。"
        case .initializationFailed(let reason):
            return "播放器初始化失败：\(reason)"
        case .unknown(let raw):
            return "返回原播放失败：\(raw)"
        }
    }
}
