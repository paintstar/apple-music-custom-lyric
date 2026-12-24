import Foundation
import os
import ShinAppleKit

extension MusicScriptPlaybackController {
    private enum PostWriteWatchArmOutcome {
        case armed
        case joinExistingRecovery(Task<Void, Never>?)
        case aborted
    }

    private struct DetachedWaitState {
        var continuation: CheckedContinuation<Void, Never>?
        var done = false
    }

    /// 内部测试注入仅替换临时歌单执行器，不向测试发送真实 Music 事件。
    convenience init(
        executor: MusicScriptExecutor,
        playbackContext: MusicPlaybackContext,
        libraryReader: (any MusicLibraryScriptReading)? = nil
    ) {
        self.init(executor: executor, startsSampler: false)
        self.playbackContext = playbackContext
        if let libraryReader { self.libraryCache = MusicLibraryCache(reader: libraryReader) }
    }

    /// Fake 采样可用手动时钟；测试实例不启动后台采样。
    convenience init(executor: MusicScriptExecutor, sampleTime: @escaping @Sendable () -> Int64) {
        self.init(executor: executor, startsSampler: false)
        self.sampleTime = sampleTime
    }

    /// 歌词写入掉播恢复测试注入构造器：支持自定义时钟、恢复器、短等待时序与独立 OSA 门隔离。
    convenience init(
        executor: MusicScriptExecutor,
        playbackContext: MusicPlaybackContext = MusicPlaybackContext(),
        libraryReader: (any MusicLibraryScriptReading)? = nil,
        lyricsRecoverer: (any MusicLyricsPlaybackRecovering)? = nil,
        vocabularyReturnExecutor: any MusicVocabularyReturnExecuting = AppleScriptMusicVocabularyReturnExecutor(),
        sampleTime: (@Sendable () -> Int64)? = nil,
        lyricsRecoveryTiming: MusicLyricsRecoveryTiming = .default,
        executionGate: MusicScriptExecutionGate = MusicScriptExecutionGate()
    ) {
        self.init(executor: executor, startsSampler: false, vocabularyReturnExecutor: vocabularyReturnExecutor)
        self.executionGate = executionGate
        self.playbackCommandQueue = MusicPlaybackCommandQueue(gate: executionGate)
        self.playbackContext = playbackContext
        if let libraryReader { self.libraryCache = MusicLibraryCache(reader: libraryReader) }
        if let lyricsRecoverer { self.lyricsPlaybackRecoverer = lyricsRecoverer }
        if let sampleTime { self.sampleTime = sampleTime }
        self.lyricsRecoveryTiming = lyricsRecoveryTiming
    }

    /// 向「音乐」资料库指定曲目写入自定义纯文本歌词，并在写前/写后自动护航与恢复掉播。
    public func writeCustomLyrics(
        _ lyricsText: String,
        for trackRef: String,
        overwriteExisting: Bool
    ) async throws -> MusicLyricsWriteOutcome {
        try Task.checkCancellation()
        guard !isDisposed else { throw CancellationError() }
        // 参数预校验置于保护安装之前，避免非法请求污染在途保护状态。
        guard SongBinding.parsePersistentID(from: trackRef) != nil,
              MusicLyricsWriteScript.isValidLyricsText(lyricsText) else {
            throw MusicLibraryError.invalidRequest
        }

        let inFlightToken = UUID()
        let actionEpoch = installInFlightLyricsProtection(token: inFlightToken, startedAtMs: sampleTime())

        let execution: MusicLyricsWriteExecutionResult
        do {
            execution = try await libraryCache.writeCustomLyricsDetailed(
                lyricsText,
                for: trackRef,
                overwriteExisting: overwriteExisting
            )
        } catch let failure as MusicScriptFailure {
            clearInFlightLyricsProtection(token: inFlightToken)
            throw MusicScriptMapping.playbackError(for: failure)
        } catch {
            clearInFlightLyricsProtection(token: inFlightToken)
            throw error
        }

        await handlePostLyricsWritePreservation(
            execution.playbackPreservation,
            inFlightToken: inFlightToken,
            expectedActionEpoch: actionEpoch
        )
        return execution.outcome
    }

    /// 用户主动触发播放控制命令时立即失效歌词写入保护并取消在途与收尾恢复任务，绝不反抢用户操作。
    func invalidateLyricsPlaybackProtection() {
        let tasksToCancel: [Task<Void, Never>] = state.withLock { s in
            s.userPlaybackActionEpoch += 1
            s.lyricsWriteReadback = nil
            let tasks = [s.lyricsRecoveryTask, s.finalizingLyricsRecoveryTask].compactMap { $0 }
            s.lyricsRecoveryTask = nil
            s.lyricsRecoveryTaskID = nil
            s.finalizingLyricsRecoveryTask = nil
            s.finalizingLyricsRecoveryTaskID = nil
            return tasks
        }
        tasksToCancel.forEach { $0.cancel() }
    }

    /// 在专用 GCD 采样队列上异步执行一次快照刷新，避免阻塞 Swift 协作线程池。
    @discardableResult
    func sampleOnceAsync() async -> Bool {
        await withCheckedContinuation { continuation in
            samplingQueue.async { [self] in
                continuation.resume(returning: sampleOnce())
            }
        }
    }

    /// 在状态锁内评估歌词写入保护状态机；返回 true 表示抑制该瞬态快照。
    /// 若命中写后异步掉播，在同一个状态锁内原子升级并登记统一恢复任务，消除观察窗口与任务登记竞态。
    func evaluateLyricsReadbackLocked(_ snapshot: PlaybackSnapshot, state: inout State) -> Bool {
        guard var readback = state.lyricsWriteReadback else { return false }
        let decision = readback.evaluate(
            snapshot: snapshot,
            after: state.snapshot,
            currentActionEpoch: state.userPlaybackActionEpoch
        )
        switch decision {
        case .passThrough(let keepGuard):
            state.lyricsWriteReadback = keepGuard ? readback : nil
            return false
        case .hold(let triggerRecovery):
            state.lyricsWriteReadback = readback
            if let preservation = triggerRecovery {
                _ = startOrJoinLyricsRecoveryLocked(
                    preservation: preservation,
                    startedAtMs: snapshot.sampledAtMonotonicMs,
                    expectedActionEpoch: state.userPlaybackActionEpoch,
                    state: &state
                )
            }
            return true
        }
    }

    /// 供测试等待在途与收尾中的掉播恢复任务全部完成，避免固定睡眠。
    func waitForActiveLyricsRecovery() async {
        var waitedIDs = Set<UUID>()
        while true {
            let excluded = waitedIDs
            let next: (id: UUID, task: Task<Void, Never>)? = state.withLock { s in
                if let id = s.lyricsRecoveryTaskID, let task = s.lyricsRecoveryTask, !excluded.contains(id) {
                    return (id, task)
                }
                if let id = s.finalizingLyricsRecoveryTaskID, let task = s.finalizingLyricsRecoveryTask, !excluded.contains(id) {
                    return (id, task)
                }
                return nil
            }
            guard let next else { break }
            waitedIDs.insert(next.id)
            await next.task.value
        }
    }

    /// 供测试观测用户主动操作代序号变化，替代固定时间睡眠。
    var currentUserPlaybackActionEpoch: Int {
        state.withLock { $0.userPlaybackActionEpoch }
    }

    /// 供测试检查当前歌词写入保护模式。
    var currentLyricsWriteReadback: MusicLyricsWriteReadback? {
        state.withLock { $0.lyricsWriteReadback }
    }

    func isLyricsProtectionValid(expectedActionEpoch: Int) -> Bool {
        state.withLock { !$0.disposed && $0.userPlaybackActionEpoch == expectedActionEpoch }
    }

    /// 统一的恢复任务创建与复用入口（须在 `state` 锁内调用）。
    /// 任务在锁内原子登记，仅受 `dispose()` 与 `userPlaybackActionEpoch` 变更取消，绝不被调用方取消截断。
    @discardableResult
    private func startOrJoinLyricsRecoveryLocked(
        preservation: MusicLyricsPlaybackPreservation,
        startedAtMs: Int64,
        expectedActionEpoch: Int,
        state: inout State
    ) -> Task<Void, Never>? {
        guard !state.disposed, state.userPlaybackActionEpoch == expectedActionEpoch else {
            return nil
        }
        if let existingTask = state.lyricsRecoveryTask {
            return existingTask
        }
        state.lyricsWriteReadback = .recovering(
            protectedTrackRef: preservation.activeTrackRef,
            startedAtMs: startedAtMs,
            actionEpoch: expectedActionEpoch
        )
        let taskID = UUID()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.recoverPlaybackAfterLyricsWrite(
                preservation,
                expectedActionEpoch: expectedActionEpoch,
                recoveryTaskID: taskID
            )
        }
        state.lyricsRecoveryTask = task
        state.lyricsRecoveryTaskID = taskID
        return task
    }

    private func installInFlightLyricsProtection(token: UUID, startedAtMs: Int64) -> Int {
        state.withLock { s in
            let epoch = s.userPlaybackActionEpoch
            if case .inFlight(var tokens, let trackRef, let existingStartedAtMs, let existingEpoch) =
                s.lyricsWriteReadback?.mode,
               existingEpoch == epoch {
                tokens.insert(token)
                s.lyricsWriteReadback = .inFlight(
                    tokens: tokens,
                    protectedTrackRef: trackRef,
                    startedAtMs: max(existingStartedAtMs, startedAtMs),
                    actionEpoch: epoch
                )
                return epoch
            }
            // 已有同代 `.watchingPostWrite` 或 `.recovering` 保护时绝不覆盖。
            if let existing = s.lyricsWriteReadback, existing.actionEpoch == epoch {
                return epoch
            }
            guard let trackRef = s.snapshot.trackRef,
                  s.snapshot.status == .playing || s.snapshot.status == .paused else {
                return epoch
            }
            s.lyricsWriteReadback = .inFlight(
                token: token,
                protectedTrackRef: trackRef,
                startedAtMs: startedAtMs,
                actionEpoch: epoch
            )
            return epoch
        }
    }

    private func clearInFlightLyricsProtection(token: UUID) {
        state.withLock { s in
            removeInFlightTokenLocked(token, state: &s)
        }
    }

    private func clearInFlightAndSameTrackWatchProtection(token: UUID, trackRef: String) {
        state.withLock { s in
            removeInFlightTokenLocked(token, state: &s)
            if case .watchingPostWrite(let existing, _, _, _) = s.lyricsWriteReadback?.mode,
               MusicLyricsWriteReadback.isSameTrackRef(existing.activeTrackRef, trackRef) {
                s.lyricsWriteReadback = nil
            }
        }
    }

    private func removeInFlightTokenLocked(_ token: UUID, state: inout State) {
        guard case .inFlight(var tokens, let trackRef, let startedAtMs, let epoch) = state.lyricsWriteReadback?.mode,
              tokens.remove(token) != nil else {
            return
        }
        state.lyricsWriteReadback = tokens.isEmpty
            ? nil
            : .inFlight(
                tokens: tokens,
                protectedTrackRef: trackRef,
                startedAtMs: startedAtMs,
                actionEpoch: epoch
            )
    }

    private func handlePostLyricsWritePreservation(
        _ preservation: MusicLyricsPlaybackPreservation?,
        inFlightToken: UUID,
        expectedActionEpoch: Int
    ) async {
        guard let preservation else {
            clearInFlightLyricsProtection(token: inFlightToken)
            return
        }
        if preservation.isLikelyNaturalEnd {
            clearInFlightAndSameTrackWatchProtection(
                token: inFlightToken,
                trackRef: preservation.activeTrackRef
            )
            return
        }
        switch preservation.action {
        case .dropped:
            if let recoveryTask = startOrJoinImmediateLyricsRecovery(
                preservation,
                inFlightToken: inFlightToken,
                expectedActionEpoch: expectedActionEpoch
            ) {
                await awaitRecoveryAllowingCallerCancel(recoveryTask)
            }
        case .resumed, .intact:
            await observePostWriteWindow(
                preservation: preservation,
                inFlightToken: inFlightToken,
                expectedActionEpoch: expectedActionEpoch
            )
        case .none, .changed:
            clearInFlightLyricsProtection(token: inFlightToken)
        }
    }

    private func observePostWriteWindow(
        preservation: MusicLyricsPlaybackPreservation,
        inFlightToken: UUID,
        expectedActionEpoch: Int
    ) async {
        switch armPostWriteWatch(
            preservation,
            inFlightToken: inFlightToken,
            expectedActionEpoch: expectedActionEpoch
        ) {
        case .aborted:
            return
        case .joinExistingRecovery(let existingTask):
            if let existingTask { await awaitRecoveryAllowingCallerCancel(existingTask) }
            return
        case .armed:
            break
        }
        guard preservation.isTargetActiveTrack else { return }
        if lyricsRecoveryTiming.postWriteObservationDelayNs > 0 {
            try? await Task.sleep(nanoseconds: lyricsRecoveryTiming.postWriteObservationDelayNs)
        }
        guard !Task.isCancelled,
              isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else {
            return
        }
        _ = await sampleOnceAsync()
        if let pending = activeLyricsRecoveryTask(expectedActionEpoch: expectedActionEpoch) {
            await awaitRecoveryAllowingCallerCancel(pending)
            return
        }
        await retrySilentlySwallowedPlayIfNeeded(
            preservation: preservation,
            expectedActionEpoch: expectedActionEpoch
        )
    }

    private func retrySilentlySwallowedPlayIfNeeded(
        preservation: MusicLyricsPlaybackPreservation,
        expectedActionEpoch: Int
    ) async {
        guard preservation.action == .resumed,
              preservation.priorState == .playing,
              isLyricsProtectionValid(expectedActionEpoch: expectedActionEpoch) else {
            return
        }
        let current = snapshot()
        guard current.status == .paused,
              MusicLyricsWriteReadback.isSameTrackRef(current.trackRef, preservation.activeTrackRef) else {
            return
        }
        await retrySilentlySwallowedPlay(
            activePID: preservation.activePersistentID,
            expectedActionEpoch: expectedActionEpoch
        )
    }

    private func startOrJoinImmediateLyricsRecovery(
        _ preservation: MusicLyricsPlaybackPreservation,
        inFlightToken: UUID,
        expectedActionEpoch: Int
    ) -> Task<Void, Never>? {
        let nowMs = sampleTime()
        return state.withLock { s -> Task<Void, Never>? in
            guard !s.disposed, s.userPlaybackActionEpoch == expectedActionEpoch else {
                removeInFlightTokenLocked(inFlightToken, state: &s)
                return nil
            }
            if s.lyricsWriteReadback?.isRecovering == true || s.lyricsRecoveryTask != nil {
                return s.lyricsRecoveryTask
            }
            return startOrJoinLyricsRecoveryLocked(
                preservation: preservation,
                startedAtMs: nowMs,
                expectedActionEpoch: expectedActionEpoch,
                state: &s
            )
        }
    }

    private func armPostWriteWatch(
        _ preservation: MusicLyricsPlaybackPreservation,
        inFlightToken: UUID,
        expectedActionEpoch: Int
    ) -> PostWriteWatchArmOutcome {
        let nowMs = sampleTime()
        return state.withLock { s -> PostWriteWatchArmOutcome in
            guard !s.disposed, s.userPlaybackActionEpoch == expectedActionEpoch else {
                removeInFlightTokenLocked(inFlightToken, state: &s)
                return .aborted
            }
            if s.lyricsWriteReadback?.isRecovering == true || s.lyricsRecoveryTask != nil {
                return .joinExistingRecovery(s.lyricsRecoveryTask)
            }
            let defaultWindowMs = preservation.isTargetActiveTrack
                ? MusicLyricsWriteReadback.activeTrackWatchWindowMs
                : MusicLyricsWriteReadback.otherTrackWatchWindowMs
            var mergedWindowMs = defaultWindowMs
            if case .watchingPostWrite(let existing, let existingArmedAtMs, let existingWindowMs, let existingEpoch) =
                s.lyricsWriteReadback?.mode,
               existingEpoch == expectedActionEpoch,
               MusicLyricsWriteReadback.isSameTrackRef(existing.activeTrackRef, preservation.activeTrackRef) {
                let existingDeadlineMs = existingArmedAtMs + existingWindowMs
                let newDeadlineMs = nowMs + defaultWindowMs
                mergedWindowMs = max(max(existingDeadlineMs, newDeadlineMs) - nowMs, 0)
            }
            s.lyricsWriteReadback = .watchingPostWrite(
                preservation: preservation,
                armedAtMs: nowMs,
                windowMs: mergedWindowMs,
                actionEpoch: expectedActionEpoch
            )
            return .armed
        }
    }

    private func activeLyricsRecoveryTask(expectedActionEpoch: Int) -> Task<Void, Never>? {
        state.withLock { s in
            guard !s.disposed, s.userPlaybackActionEpoch == expectedActionEpoch else { return nil }
            return s.lyricsRecoveryTask
        }
    }

    /// 等待统一恢复任务完成；若调用方（如批量同步）取消，仅提前停止等待，绝不取消后台恢复收尾。
    private func awaitRecoveryAllowingCallerCancel(_ recoveryTask: Task<Void, Never>) async {
        guard !Task.isCancelled else { return }
        let waitState = OSAllocatedUnfairLock(initialState: DetachedWaitState())
        let resumeOnce: @Sendable () -> Void = {
            let continuation = waitState.withLock { s -> CheckedContinuation<Void, Never>? in
                guard !s.done else { return nil }
                s.done = true
                let current = s.continuation
                s.continuation = nil
                return current
            }
            continuation?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = waitState.withLock { s -> Bool in
                    if s.done || Task.isCancelled {
                        s.done = true
                        return true
                    }
                    s.continuation = continuation
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                    return
                }
                Task.detached(priority: .userInitiated) {
                    await recoveryTask.value
                    resumeOnce()
                }
            }
        } onCancel: {
            resumeOnce()
        }
    }
}
