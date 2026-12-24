import Foundation
import ShinAppleData
import ShinAppleKit
import ShinAppServices

/// 模拟不可恢复来源（如电台/流媒体）：`captureVocabularyReturnContext()` 返回 nil，跨曲点播返回 `.queueProtected`。
private final class UnrecoverableSourceWrapper: PlaybackController, @unchecked Sendable {
    private let base: MockPlaybackController

    init(_ base: MockPlaybackController) {
        self.base = base
    }

    func snapshot() -> PlaybackSnapshot { base.snapshot() }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        base.subscribe(handler)
    }
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {
        try await base.setQueue(items, startAt: startAt)
    }
    func play() async throws { try await base.play() }
    func pause() async throws { try await base.pause() }
    func stop() async throws { try await base.stop() }
    func seek(positionMs: Int64) async throws { try await base.seek(positionMs: positionMs) }
    func next() async throws { try await base.next() }
    func previous() async throws { try await base.previous() }
    func dispose() { base.dispose() }
    func playVocabularyExample(trackKey: String, positionMs: Int64?) async throws -> VocabularyPlaybackResult {
        try await base.playVocabularyExample(trackKey: trackKey, positionMs: positionMs)
    }
    func playVocabularyExample(
        trackKey: String, positionMs: Int64?, replacingQueueFor expected: PlaybackSnapshot
    ) async throws -> VocabularyPlaybackResult {
        try await base.playVocabularyExample(trackKey: trackKey, positionMs: positionMs, replacingQueueFor: expected)
    }
    func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext? { nil }
    func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool { false }
}

/// 可编程控制 pause 挂起/首调忽略与 `.targetNotReady` 的控制器包装，用于多连点竞态与兜底回归。
private final class FaultInjectingPlaybackController: PlaybackController, @unchecked Sendable {
    let base: MockPlaybackController
    private let lock = NSLock()
    private var suspendNextPause = false
    private var ignoreFirstPause = false
    private var returnTargetNotReadyNext = false
    private var pausedContinuation: CheckedContinuation<Void, Error>?
    private var pauseCallCount = 0

    init(_ base: MockPlaybackController) { self.base = base }

    func setSuspendNextPause(_ value: Bool) { lock.withLock { suspendNextPause = value } }
    func setIgnoreFirstPause(_ value: Bool) { lock.withLock { ignoreFirstPause = value } }
    func setReturnTargetNotReadyNext(_ value: Bool) { lock.withLock { returnTargetNotReadyNext = value } }
    var totalPauseCalls: Int { lock.withLock { pauseCallCount } }
    var isPauseSuspended: Bool { lock.withLock { pausedContinuation != nil } }

    func releaseSuspendedPause() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let current = pausedContinuation
            pausedContinuation = nil
            return current
        }
        cont?.resume()
    }

    func snapshot() -> PlaybackSnapshot { base.snapshot() }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        base.subscribe(handler)
    }
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {
        try await base.setQueue(items, startAt: startAt)
    }
    func play() async throws { try await base.play() }
    func stop() async throws { try await base.stop() }
    func seek(positionMs: Int64) async throws { try await base.seek(positionMs: positionMs) }
    func next() async throws { try await base.next() }
    func previous() async throws { try await base.previous() }
    func dispose() { base.dispose() }
    func setPinnedManagedPlaylistID(_ playlistID: String?) { base.setPinnedManagedPlaylistID(playlistID) }
    func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext? {
        try await base.captureVocabularyReturnContext()
    }
    func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool {
        try await base.restoreVocabularyReturnContext(context)
    }

    func pause() async throws {
        let mode: (suspend: Bool, ignore: Bool) = lock.withLock {
            pauseCallCount += 1
            let shouldSuspend = suspendNextPause
            suspendNextPause = false
            let shouldIgnore = ignoreFirstPause
            ignoreFirstPause = false
            return (shouldSuspend, shouldIgnore)
        }
        if mode.suspend {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock { pausedContinuation = cont }
            }
            try Task.checkCancellation()
        }
        if mode.ignore { return }
        try await base.pause()
    }

    func playVocabularyExample(trackKey: String, positionMs: Int64?) async throws -> VocabularyPlaybackResult {
        try await handleVocabPlay(trackKey: trackKey, positionMs: positionMs, expected: nil)
    }

    func playVocabularyExample(
        trackKey: String, positionMs: Int64?, replacingQueueFor expected: PlaybackSnapshot
    ) async throws -> VocabularyPlaybackResult {
        try await handleVocabPlay(trackKey: trackKey, positionMs: positionMs, expected: expected)
    }

    private func handleVocabPlay(
        trackKey: String, positionMs: Int64?, expected: PlaybackSnapshot?
    ) async throws -> VocabularyPlaybackResult {
        let forceTimeout = lock.withLock { () -> Bool in
            let current = returnTargetNotReadyNext
            returnTargetNotReadyNext = false
            return current
        }
        let result: VocabularyPlaybackResult
        if let expected {
            result = try await base.playVocabularyExample(trackKey: trackKey, positionMs: positionMs, replacingQueueFor: expected)
        } else {
            result = try await base.playVocabularyExample(trackKey: trackKey, positionMs: positionMs)
        }
        if forceTimeout && result == .played { return .targetNotReady }
        return result
    }
}

private struct VocabularyReturnFixture {
    let trackA = MockMusicLibrary.tracks[0]
    let trackB = MockMusicLibrary.tracks[1]
    let trackC = MockMusicLibrary.tracks[2]
    let trackD = MockMusicLibrary.tracks[3]

    let docB: LyricDocument
    let docC: LyricDocument
    let occB: VocabularyOccurrence
    let occC: VocabularyOccurrence

    init() {
        let lineB1 = LyricLine(startMs: 10_000, text: "Lantern floats across the river", endMs: 14_000)
        let lineB2 = LyricLine(startMs: 15_000, text: "Quiet harbor wakes before dawn", endMs: 19_000)
        docB = LyricDocument(sourceLanguage: "en", lines: [lineB1, lineB2])

        let lineC1 = LyricLine(startMs: 20_000, text: "Paper boat drifts past the bridge", endMs: 24_000)
        let lineC2 = LyricLine(startMs: 25_000, text: "Evening wind rings every chime", endMs: 29_000)
        docC = LyricDocument(sourceLanguage: "en", lines: [lineC1, lineC2])

        let entryId = UUID()
        occB = VocabularyOccurrence(
            entryId: entryId,
            lyricDocumentId: docB.id,
            lineId: lineB1.id,
            utf16Location: 0,
            utf16Length: 7,
            surfaceInLine: "Lantern",
            lineTextSnapshot: lineB1.text,
            startMsSnapshot: 10_000,
            trackKeyHint: trackB.trackRef,
            trackTitleHint: trackB.title
        )
        occC = VocabularyOccurrence(
            entryId: entryId,
            lyricDocumentId: docC.id,
            lineId: lineC1.id,
            utf16Location: 0,
            utf16Length: 5,
            surfaceInLine: "Paper",
            lineTextSnapshot: lineC1.text,
            startMsSnapshot: 20_000,
            trackKeyHint: trackC.trackRef,
            trackTitleHint: trackC.title
        )
    }

    func seed(into store: GRDBLyricsStore) async throws {
        try await store.save(
            document: docB,
            binding: SongBinding(persistentID: trackB.persistentID, lyricDocumentId: docB.id, titleHint: trackB.title)
        )
        try await store.save(
            document: docC,
            binding: SongBinding(persistentID: trackC.persistentID, lyricDocumentId: docC.id, titleHint: trackC.title)
        )
        let entry = VocabularyEntry(id: occB.entryId, surface: "Lantern", lemma: "lantern", language: "en")
        _ = try await store.saveVocabulary(entry: entry, occurrence: occB)
        _ = try await store.saveVocabulary(entry: entry, occurrence: occC)
    }
}

@main
private struct VocabularyReturnCheck {
    @MainActor static func main() async {
        do {
            try await runAll()
            fflush(nil)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("FAIL: 原声例句返程与自动暂停检查失败：\(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func eventually(_ message: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure(message)
    }

    @MainActor private static func runAll() async throws {
        checkAutoPauseEvaluatorUnit()
        try await checkPlaylistReturnAndAutoPauseEndToEnd()
        try await checkManagedPlaylistPinningAndPausedRestore()
        try await checkUnrecoverableFallbackConfirmation()
        try await checkUserActionsClearOrPreserveContext()
        try await checkRepeatedSameTrackAndInFlightPauseRace()
        try await checkUnloadedTrackLastLineDurationEndMs()
        try await checkReplacedDocumentAndTargetNotReadyFallback()
        try await checkSidebarEntrySwitchKeepsInFlightArming()
    }

    private static func checkAutoPauseEvaluatorUnit() {
        precondition(VocabularyReturnContextFormatter.formatMs(0) == "00:00")
        precondition(VocabularyReturnContextFormatter.formatMs(-500) == "00:00")
        precondition(VocabularyReturnContextFormatter.formatMs(5_400) == "00:05")
        precondition(VocabularyReturnContextFormatter.formatMs(65_000) == "01:05")
        precondition(VocabularyReturnContextFormatter.formatMs(3_661_000) == "61:01")

        precondition(VocabularyAutoPauseEvaluator.computedPauseAtMs(startMs: 10_000, endMs: 13_000, durationMs: 180_000) == 13_250)
        precondition(VocabularyAutoPauseEvaluator.computedPauseAtMs(startMs: 179_000, endMs: 179_900, durationMs: 180_000) == 179_800)
        precondition(VocabularyAutoPauseEvaluator.computedPauseAtMs(startMs: 10_000, endMs: 10_040, durationMs: 180_000) == nil)
        precondition(VocabularyAutoPauseEvaluator.computedPauseAtMs(startMs: 10_000, endMs: 10_000, durationMs: 180_000) == nil)
        precondition(VocabularyAutoPauseEvaluator.computedPauseAtMs(startMs: 179_600, endMs: 180_000, durationMs: 180_000) == nil)

        let key = SongBinding.trackKey(persistentID: "A000000000000002")
        let target = VocabularyAutoPauseEvaluator.Target(
            trackKey: key, sessionEpoch: 1, trackEpoch: 2, startMs: 10_000, pauseAtMs: 14_250
        )
        func snap(
            pos: Int64? = 12_000, status: PlayerStatus = .playing, trackKey: String = key,
            sessionEpoch: Int = 1, trackEpoch: Int = 2
        ) -> PlaybackSnapshot {
            PlaybackSnapshot(
                trackEpoch: trackEpoch, positionMs: pos, durationMs: 180_000,
                status: status, seq: 1, sessionEpoch: sessionEpoch, trackRef: trackKey
            )
        }

        // 1. 权威到达 pauseAtMs 一次性触发 .pauseNow 并自动解除
        var eval = VocabularyAutoPauseEvaluator()
        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 9_300), estimatedPositionMs: 9_300, isStale: false) == .none,
                     "AAC 关键帧轻微提前落点（2s 容差内）不得误解除")
        precondition(eval.evaluate(snapshot: snap(pos: 13_900), estimatedPositionMs: 13_950, isStale: false)
                     == .scheduleCheck(afterMs: 300), "接近句末 550ms 内应返回 scheduleCheck")
        precondition(eval.target == target)
        precondition(eval.evaluate(snapshot: snap(pos: 13_900), estimatedPositionMs: 14_300, isStale: true) == .none,
                     "时钟陈旧时不得依据过期估算误暂停")
        precondition(eval.evaluate(snapshot: snap(pos: 14_250), estimatedPositionMs: 14_250, isStale: false) == .pauseNow)
        precondition(eval.target == nil && eval.evaluate(snapshot: snap(pos: 14_400), estimatedPositionMs: 14_400, isStale: false) == .none,
                     "自动暂停命中后应一次性清空 target，复播不再二次暂停")

        // 2. 新鲜插值时钟命中句末 -> .pauseNow
        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 14_000), estimatedPositionMs: 14_260, isStale: false) == .pauseNow)
        precondition(eval.target == nil)

        // 3. 手动暂停 / 切歌 / 换 epoch / 连续两次越界 -> .disarm；瞬时 buffering、单次越界与稳定期瞬态抖动 -> .hold
        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000, status: .buffering), estimatedPositionMs: nil, isStale: false) == .hold)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000, status: .paused), estimatedPositionMs: 12_000, isStale: false) == .disarm)
        precondition(eval.target == nil)

        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000, trackEpoch: 3), estimatedPositionMs: 12_000, isStale: false) == .disarm)
        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000, sessionEpoch: 2), estimatedPositionMs: 12_000, isStale: false) == .disarm)

        // 单次越界样本（含陈旧高位置 > pauseAtMs）返回 .hold 不误解除，后续正常样本清零计数后仍可自动暂停
        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 40_000), estimatedPositionMs: 40_000, isStale: false) == .hold,
                     "单次陈旧高位置样本不得误触发暂停或误解除武装")
        precondition(eval.target == target)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000), estimatedPositionMs: 12_000, isStale: false) == .none)
        precondition(eval.evaluate(snapshot: snap(pos: 7_500), estimatedPositionMs: 7_500, isStale: false) == .hold,
                     "重新归零后的单次向后越界应返回 .hold")
        precondition(eval.evaluate(snapshot: snap(pos: 7_200), estimatedPositionMs: 7_200, isStale: false) == .disarm,
                     "连续 2 次向后越界超出 2s 容差应解除自动暂停")

        eval.arm(target)
        precondition(eval.evaluate(snapshot: snap(pos: 19_000), estimatedPositionMs: 19_000, isStale: false) == .hold)
        precondition(eval.evaluate(snapshot: snap(pos: 19_400), estimatedPositionMs: 19_400, isStale: false) == .disarm,
                     "连续 2 次向前越界超出 4s 容差应解除自动暂停")

        // 4. 启动稳定窗口（1.5s）内瞬态 .noTrack / 短暂 .paused 容错；持续 >=1s 外部暂停或超窗解除
        let graceTarget = VocabularyAutoPauseEvaluator.Target(
            trackKey: key, sessionEpoch: 1, trackEpoch: 2,
            startMs: 10_000, pauseAtMs: 14_250, armedAtMonotonicMs: 50_000
        )
        let noTrackSnap = PlaybackSnapshot(
            trackEpoch: 2, positionMs: nil, durationMs: nil, status: .noTrack, seq: 1, sessionEpoch: 1, trackRef: nil
        )
        eval.arm(graceTarget)
        precondition(eval.evaluate(snapshot: noTrackSnap, estimatedPositionMs: nil, isStale: false, nowMonotonicMs: 50_400) == .hold,
                     "稳定窗口内瞬态 .noTrack 应返回 .hold 保持武装")
        precondition(eval.evaluate(snapshot: snap(pos: 10_200, status: .paused), estimatedPositionMs: 10_200,
                                   isStale: false, nowMonotonicMs: 50_600) == .hold,
                     "稳定窗口内首次瞬态 .paused 应返回 .hold")
        precondition(eval.evaluate(snapshot: snap(pos: 10_400, status: .playing), estimatedPositionMs: 10_400,
                                   isStale: false, nowMonotonicMs: 51_100) == .none,
                     "短于 1s 恢复 .playing 应视为寻道瞬态抖动并继续监控")
        precondition(eval.evaluate(snapshot: snap(pos: 14_250, status: .playing), estimatedPositionMs: 14_250,
                                   isStale: false, nowMonotonicMs: 54_500) == .pauseNow)

        // 稳定窗口内持续外部暂停 >= 1s -> 解除
        eval.arm(graceTarget)
        precondition(eval.evaluate(snapshot: snap(pos: 10_200, status: .paused), estimatedPositionMs: 10_200,
                                   isStale: false, nowMonotonicMs: 50_200) == .hold)
        precondition(eval.evaluate(snapshot: snap(pos: 10_200, status: .paused), estimatedPositionMs: 10_200,
                                   isStale: false, nowMonotonicMs: 51_250) == .disarm,
                     "外部暂停持续 >= 1s 应视为真实外部暂停并解除")

        // 超出稳定窗口后的 .noTrack / .paused 立即解除
        eval.arm(graceTarget)
        precondition(eval.evaluate(snapshot: noTrackSnap, estimatedPositionMs: nil, isStale: false, nowMonotonicMs: 51_600) == .disarm)
        eval.arm(graceTarget)
        precondition(eval.evaluate(snapshot: snap(pos: 12_000, status: .paused), estimatedPositionMs: 12_000,
                                   isStale: false, nowMonotonicMs: 51_600) == .disarm)
        print("PASS VocabularyAutoPauseEvaluator 纯状态机、瞬态容错与时间格式化检查")
    }

    @MainActor private static func makeTempModel(
        controller: PlaybackController
    ) async throws -> (model: AppModel, store: GRDBLyricsStore, fixture: VocabularyReturnFixture, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shin-vocab-ret-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try GRDBLyricsStore(path: dir.appendingPathComponent("lyrics.sqlite").path)
        let fixture = VocabularyReturnFixture()
        try await fixture.seed(into: store)
        let model = AppModel(isMock: true, controller: controller, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "返程书签检查库", directory: dir)
        })
        await model.start()
        return (model, store, fixture, { try? FileManager.default.removeItem(at: dir) })
    }

    @MainActor private static func checkPlaylistReturnAndAutoPauseEndToEnd() async throws {
        let controller = MockPlaybackController(defaultDurationMs: 180_000)
        let playlistSource = MusicLibrarySource.playlist(id: "B000000000000002")
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, fixture) = (env.model, env.fixture)

        try await controller.playTrack(fixture.trackA.trackRef, in: playlistSource)
        try await controller.seek(positionMs: 42_000)
        _ = try await controller.setShuffleEnabled(true)
        _ = try await controller.setRepeatMode(.all)
        try await eventually("原曲目 A 应在歌单中就绪于 42s") {
            model.snapshot.trackKey == fixture.trackA.trackRef && model.snapshot.positionMs == 42_000
                && model.snapshot.status == .playing
        }

        // 点播歌曲 B 例句 -> 免确认弹窗直接播放，生成歌曲 A 返程书签
        let outB = await model.playVocabularyOccurrence(fixture.occB)
        precondition(outB == .played, "可恢复来源跨曲点播应免确认弹窗直接播放，实际：\(outB)")
        precondition(model.snapshot.trackKey == fixture.trackB.trackRef && model.snapshot.positionMs == 10_000)
        let ctx = model.vocabularyReturnContext
        precondition(ctx?.trackKey == fixture.trackA.trackRef
                     && ctx?.source == playlistSource
                     && ctx?.positionMs == 42_000
                     && ctx?.priorStatus == .playing
                     && ctx?.shuffleEnabled == true
                     && ctx?.repeatMode == .all,
                     "应准确捕获歌曲 A 歌单、位置、播放态与选项返程书签")
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 14_250)

        // 连续点播歌曲 C 例句 -> 免弹窗，仍保留最初歌曲 A 书签，自动暂停切换至歌曲 C 句末
        let outC = await model.playVocabularyOccurrence(fixture.occC)
        precondition(outC == .played, "连续试听第二条例句应免弹窗播放")
        precondition(model.snapshot.trackKey == fixture.trackC.trackRef && model.snapshot.positionMs == 20_000)
        precondition(model.vocabularyReturnContext == ctx, "连续试听多条例句必须保留最初歌曲 A 的返程书签")
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 24_250)

        // 推进播放到句中不暂停，推进到句末 +250ms 触发一次性自动暂停
        controller.advanceTime(byMs: 2_000)
        try await eventually("歌曲 C 应推进至 22s") { model.snapshot.positionMs == 22_000 }
        precondition(model.snapshot.status == .playing && !model.didAutoPauseVocabularyExample)

        controller.advanceTime(byMs: 2_300)
        try await eventually("到达句末 pauseAtMs 应自动暂停并标记 didAutoPauseVocabularyExample") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }
        precondition(model.vocabularyAutoPause.target == nil)

        // 复播后不再二次自动暂停，且仍保留返程书签
        model.togglePlayPause()
        try await eventually("手动复播应恢复 playing") { model.snapshot.status == .playing }
        precondition(!model.didAutoPauseVocabularyExample && model.vocabularyReturnContext == ctx)
        controller.advanceTime(byMs: 1_000)
        try await Task.sleep(for: .milliseconds(30))
        precondition(model.snapshot.status == .playing, "一次性自动暂停复播后不得再次误停")

        // 一键返回原播放 -> 精准恢复歌曲 A、歌单、42s、播放态、随机/循环并清空书签
        model.restoreVocabularyReturnContext()
        try await eventually("一键返回应恢复原播放并清空返程书签") {
            !model.isRestoringVocabularyReturn && model.vocabularyReturnContext == nil
        }
        let restoredSnap = controller.snapshot()
        let restoredSource = try await controller.currentPlaybackSource()
        let restoredOpts = try await controller.readOptions()
        precondition(restoredSnap.trackKey == fixture.trackA.trackRef && restoredSnap.status == .playing)
        precondition(abs((restoredSnap.positionMs ?? 0) - 42_000) < 500)
        precondition(restoredSource == playlistSource)
        precondition(restoredOpts.shuffleEnabled == true && restoredOpts.repeatMode == .all)
        print("PASS 普通歌单跨曲例句免弹窗、连续试听保原书签、句末一次性自动暂停与一键精准返程")
    }

    @MainActor private static func checkManagedPlaylistPinningAndPausedRestore() async throws {
        let controller = MockPlaybackController(defaultDurationMs: 180_000)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, fixture) = (env.model, env.fixture)

        try await controller.playTracks(
            [fixture.trackA.trackRef, fixture.trackD.trackRef],
            startingAt: fixture.trackA.trackRef, in: .library, shuffleEnabled: false
        )
        try await controller.seek(positionMs: 65_000)
        try await controller.pause()
        try await eventually("托管清单曲目 A 应暂停于 65s") {
            model.snapshot.trackKey == fixture.trackA.trackRef
                && model.snapshot.status == .paused && model.snapshot.positionMs == 65_000
        }

        let outB = await model.playVocabularyOccurrence(fixture.occB)
        precondition(outB == .played)
        precondition(model.vocabularyReturnContext?.isManagedSource == true
                     && model.vocabularyReturnContext?.priorStatus == .paused)

        // 返程等待期间托管清单应被锁定，防止清理任务误删
        let cleanupWhilePinned = try await controller.clearManagedPlaybackPlaylists()
        precondition(cleanupWhilePinned.removedCount == 0 && cleanupWhilePinned.skippedPlayingCount == 1,
                     "待返程的托管清单必须被 pinned 保护，不得被清理任务删除")

        // 恢复后原托管清单曲目 A 保持暂停态与 65s
        model.restoreVocabularyReturnContext()
        try await eventually("托管清单返程恢复应完成") {
            !model.isRestoringVocabularyReturn && model.vocabularyReturnContext == nil
        }
        let restoredSnap = controller.snapshot()
        precondition(restoredSnap.trackKey == fixture.trackA.trackRef
                     && restoredSnap.status == .paused
                     && restoredSnap.positionMs == 65_000,
                     "暂停态返程书签恢复后必须保持暂停态与原秒数")
        print("PASS 托管清单返程锁定防误删、暂停态精准还原与恢复后解除锁定")
    }

    @MainActor private static func checkUnrecoverableFallbackConfirmation() async throws {
        let base = MockPlaybackController(defaultDurationMs: 180_000)
        let wrapped = UnrecoverableSourceWrapper(base)
        let env = try await makeTempModel(controller: wrapped)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, fixture) = (env.model, env.fixture)

        try await base.playTrack(fixture.trackA.trackRef, in: .library)
        try await eventually("不可恢复包装器下曲目 A 应就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        let outcome = await model.playVocabularyOccurrence(fixture.occB)
        guard case let .requiresQueueConfirmation(confirmation) = outcome else {
            preconditionFailure("capture 返回 nil 时必须回退队列保护确认弹窗，实际：\(outcome)")
        }
        precondition(model.vocabularyReturnContext == nil && model.snapshot.trackKey == fixture.trackA.trackRef)

        let confirmed = await model.confirmVocabularyPlayback(confirmation)
        precondition(confirmed == .played && model.snapshot.trackKey == fixture.trackB.trackRef)
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 14_250, "用户确认替换播放后同样应启用句末自动暂停")
        print("PASS 不可恢复来源安全回退队列确认弹窗与确认后句末自动暂停")
    }

    @MainActor private static func checkUserActionsClearOrPreserveContext() async throws {
        let controller = MockPlaybackController(defaultDurationMs: 180_000)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, fixture) = (env.model, env.fixture)

        try await controller.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await controller.seek(positionMs: 30_000)
        try await eventually("曲目 A 应就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        let playOutcome1 = await model.playVocabularyOccurrence(fixture.occB)
        precondition(playOutcome1 == .played)
        precondition(model.vocabularyReturnContext != nil && model.vocabularyAutoPause.target != nil)

        // 手动拖进度条：解除自动暂停，但保留返程书签
        model.seek(toMs: 11_000)
        try await eventually("seek 应完成") { model.snapshot.positionMs == 11_000 && model.pendingSeek == nil }
        precondition(model.vocabularyAutoPause.target == nil && model.vocabularyReturnContext != nil,
                     "手动 seek 试听例句应解除自动暂停但保留返程书签")

        // 主动切歌：清除返程书签
        model.playNext()
        precondition(model.vocabularyReturnContext == nil, "主动切歌应清除返程书签")

        // 重新点播例句后点「忽略」清除返程书签并解除托管锁定
        try await controller.playTracks(
            [fixture.trackA.trackRef, fixture.trackD.trackRef],
            startingAt: fixture.trackA.trackRef, in: .library, shuffleEnabled: false
        )
        try await eventually("托管清单曲目 A 应就绪") {
            model.snapshot.trackKey == fixture.trackA.trackRef && !model.isChangingTrack
        }
        let playOutcome2 = await model.playVocabularyOccurrence(fixture.occB)
        precondition(playOutcome2 == .played)
        precondition(model.vocabularyReturnContext?.isManagedSource == true)
        model.dismissVocabularyReturnContext()
        precondition(model.vocabularyReturnContext == nil && model.vocabularyAutoPause.target == nil)
        let cleanupAfterDismiss = try await controller.clearManagedPlaybackPlaylists()
        precondition(cleanupAfterDismiss.removedCount == 1, "忽略返程书签后应立即解除托管清单锁定")
        print("PASS seek 保留书签/解除自动暂停、切歌清空书签与忽略后解除托管锁定")
    }

    @MainActor private static func checkRepeatedSameTrackAndInFlightPauseRace() async throws {
        let base = MockPlaybackController(defaultDurationMs: 180_000)
        let controller = FaultInjectingPlaybackController(base)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, store, fixture) = (env.model, env.store, env.fixture)

        // 同曲多行：10..14s / 20..24s / 30..34s
        let l1 = LyricLine(startMs: 10_000, text: "First lantern glows by the pier", endMs: 14_000)
        let l2 = LyricLine(startMs: 20_000, text: "Second lantern drifts down the river", endMs: 24_000)
        let l3 = LyricLine(startMs: 30_000, text: "Third lantern reaches the stone arch", endMs: 34_000)
        let multiDoc = LyricDocument(sourceLanguage: "en", lines: [l1, l2, l3])
        try await store.save(
            document: multiDoc,
            binding: SongBinding(persistentID: fixture.trackB.persistentID, lyricDocumentId: multiDoc.id, titleHint: fixture.trackB.title)
        )
        let entryId = UUID()
        func makeOcc(_ line: LyricLine, word: String) -> VocabularyOccurrence {
            VocabularyOccurrence(
                entryId: entryId, lyricDocumentId: multiDoc.id, lineId: line.id,
                utf16Location: 0, utf16Length: word.utf16.count, surfaceInLine: word,
                lineTextSnapshot: line.text, startMsSnapshot: line.startMs,
                trackKeyHint: fixture.trackB.trackRef, trackTitleHint: fixture.trackB.title
            )
        }
        let occ1 = makeOcc(l1, word: "First")
        let occ2 = makeOcc(l2, word: "Second")
        let occ3 = makeOcc(l3, word: "Third")
        let entry = VocabularyEntry(id: entryId, surface: "First", lemma: "first", language: "en")
        _ = try await store.saveVocabulary(entry: entry, occurrence: occ1)
        _ = try await store.saveVocabulary(entry: entry, occurrence: occ2)
        _ = try await store.saveVocabulary(entry: entry, occurrence: occ3)

        try await base.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await eventually("曲目 A 就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        // 第 1 条：播完自动暂停（同时验证首调 pause 未生效时 120ms 补发一次成功暂停）
        controller.setIgnoreFirstPause(true)
        let o1 = await model.playVocabularyOccurrence(occ1)
        precondition(o1 == .played && model.vocabularyAutoPause.target?.pauseAtMs == 14_250)
        base.advanceTime(byMs: 4_300)
        try await eventually("首调 pause 未即时生效时应在 120ms 后补发暂停并成功暂停") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }
        precondition(controller.totalPauseCalls >= 2, "应触发一次补发 pause 确认")

        // 从暂停态连点第 2 条（向后跳）-> 播到一半连点第 3 条（向后跳）-> 立刻连点回第 1 条（向前跳）-> 仍稳定自动暂停
        let o2 = await model.playVocabularyOccurrence(occ2)
        precondition(o2 == .played && model.snapshot.positionMs == 20_000 && model.vocabularyAutoPause.target?.pauseAtMs == 24_250)
        base.advanceTime(byMs: 2_000)
        let o3 = await model.playVocabularyOccurrence(occ3)
        precondition(o3 == .played && model.snapshot.positionMs == 30_000 && model.vocabularyAutoPause.target?.pauseAtMs == 34_250)
        let o1Again = await model.playVocabularyOccurrence(occ1)
        precondition(o1Again == .played && model.snapshot.positionMs == 10_000 && model.vocabularyAutoPause.target?.pauseAtMs == 14_250)

        // 竞态验证：第 1 条触发在途 pause 挂起时立刻点第 2 条，释放旧 pause 绝不误停第 2 条，且第 2 条到点仍正常自动暂停
        controller.setSuspendNextPause(true)
        base.advanceTime(byMs: 4_300)
        try await eventually("第 1 条在途 pause 应进入挂起") { controller.isPauseSuspended }
        let o2Race = await model.playVocabularyOccurrence(occ2)
        precondition(o2Race == .played && model.snapshot.positionMs == 20_000 && model.snapshot.status == .playing)
        controller.releaseSuspendedPause()
        try await Task.sleep(for: .milliseconds(40))
        precondition(model.snapshot.status == .playing && !model.didAutoPauseVocabularyExample,
                     "已取消的旧代在途 pause 绝不得误停新例句或污染自动暂停标记")
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 24_250)
        base.advanceTime(byMs: 4_300)
        try await eventually("新例句第 2 条到句末必须稳定自动暂停") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }
        print("PASS 同曲多轮连点（暂停后跳/播中前后跳）、120ms 暂停补发与旧代在途 pause 隔离")
    }

    @MainActor private static func checkUnloadedTrackLastLineDurationEndMs() async throws {
        let controller = MockPlaybackController(defaultDurationMs: 165_000)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, store, fixture) = (env.model, env.store, env.fixture)

        // 未加载曲目 D（durationMs=165_000）的 LRC 末行无显式 endMs
        let firstLine = LyricLine(startMs: 10_000, text: "Harbor mist rises gently")
        let lastLine = LyricLine(startMs: 158_000, text: "Final chorus before harbor fades")
        let docD = LyricDocument(sourceLanguage: "en", lines: [firstLine, lastLine])
        try await store.save(
            document: docD,
            binding: SongBinding(persistentID: fixture.trackD.persistentID, lyricDocumentId: docD.id, titleHint: fixture.trackD.title)
        )
        let entryId = UUID()
        let occD = VocabularyOccurrence(
            entryId: entryId, lyricDocumentId: docD.id, lineId: lastLine.id,
            utf16Location: 0, utf16Length: 5, surfaceInLine: "Final",
            lineTextSnapshot: lastLine.text, startMsSnapshot: 158_000,
            trackKeyHint: fixture.trackD.trackRef, trackTitleHint: fixture.trackD.title
        )
        _ = try await store.saveVocabulary(
            entry: VocabularyEntry(id: entryId, surface: "Final", lemma: "final", language: "en"),
            occurrence: occD
        )

        // 当前在曲目 A，曲目 D 未装载入歌词面板
        try await controller.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await eventually("曲目 A 就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        let outD = await model.playVocabularyOccurrence(occD)
        precondition(outD == .played && model.snapshot.trackKey == fixture.trackD.trackRef)
        // endMs 由 current.durationMs (165_000) 补齐，夹紧到 durationMs - 200 = 164_800
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 164_800,
                     "未加载曲目末行 LRC 切曲获知 durationMs 后应补全 endMs 并武装至 164_800")
        controller.advanceTime(byMs: 6_900)
        try await eventually("未加载曲目末行 LRC 到句末应自动暂停") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }
        print("PASS 未加载曲目末行 LRC 切曲补全 durationMs 边界并自动暂停")
    }

    @MainActor private static func checkReplacedDocumentAndTargetNotReadyFallback() async throws {
        let base = MockPlaybackController(defaultDurationMs: 180_000)
        let controller = FaultInjectingPlaybackController(base)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, store, fixture) = (env.model, env.store, env.fixture)

        // 1. 替换歌曲 B 歌词为新文档（含两处同名行，验证选离 startMsSnapshot=10_000 最近的 10_200..14_200）
        let dup1 = LyricLine(startMs: 10_200, text: "  Lantern floats across the river  ", endMs: 14_200)
        let dup2 = LyricLine(startMs: 90_000, text: "Lantern floats across the river", endMs: 94_000)
        let replacedB = LyricDocument(sourceLanguage: "en", lines: [dup1, dup2])
        try await store.save(
            document: replacedB,
            binding: SongBinding(persistentID: fixture.trackB.persistentID, lyricDocumentId: replacedB.id, titleHint: fixture.trackB.title)
        )

        // 2. 替换歌曲 C 歌词为新文档且文本被编辑，验证按 startMs 距离 <= 1_500ms 匹配 20_800..24_600
        let editedC = LyricLine(startMs: 20_800, text: "Small paper boat passes stone bridge", endMs: 24_600)
        let laterC = LyricLine(startMs: 40_000, text: "Later bridge verse", endMs: 44_000)
        let replacedC = LyricDocument(sourceLanguage: "en", lines: [editedC, laterC])
        try await store.save(
            document: replacedC,
            binding: SongBinding(persistentID: fixture.trackC.persistentID, lyricDocumentId: replacedC.id, titleHint: fixture.trackC.title)
        )

        try await base.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await eventually("曲目 A 就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        let outB = await model.playVocabularyOccurrence(fixture.occB)
        precondition(outB == .played && model.snapshot.positionMs == 10_200)
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 14_450,
                     "替换文档后按归一化文本+最近时间匹配应解析出新行 endMs=14_200 -> pauseAt=14_450")
        base.advanceTime(byMs: 4_300)
        try await eventually("替换文档后旧例句 B 到点应自动暂停") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }

        let outC = await model.playVocabularyOccurrence(fixture.occC)
        precondition(outC == .played && model.snapshot.positionMs == 20_800)
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 24_850,
                     "替换文档且文本被编辑后按 1500ms 容差匹配应解析出新行 endMs=24_600 -> pauseAt=24_850")

        // 3. 验证 .targetNotReady 但已实际切到目标曲目时：保留返程书签、武装自动暂停并如实返回 warning
        model.dismissVocabularyReturnContext()
        try await base.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await eventually("曲目 A 恢复就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }
        controller.setReturnTargetNotReadyNext(true)
        let timeoutOutcome = await model.playVocabularyOccurrence(fixture.occB)
        guard case .warning = timeoutOutcome else {
            preconditionFailure(".targetNotReady 应继续返回 warning 提示，实际：\(timeoutOutcome)")
        }
        precondition(model.vocabularyReturnContext?.trackKey == fixture.trackA.trackRef,
                     ".targetNotReady 但播放器已切到目标曲目时必须保留提交返程书签")
        precondition(model.vocabularyAutoPause.target?.pauseAtMs == 14_450,
                     ".targetNotReady 但播放器已在目标例句区间播放时应兜底武装自动暂停")
        base.advanceTime(byMs: 4_300)
        try await eventually(".targetNotReady 兜底武装到句末仍应自动暂停") {
            model.snapshot.status == .paused && model.didAutoPauseVocabularyExample
        }
        print("PASS 替换歌词文档（同名最近匹配/文本编辑时间匹配）与 .targetNotReady 兜底书签及自动暂停")
    }

    @MainActor private static func checkSidebarEntrySwitchKeepsInFlightArming() async throws {
        let controller = MockPlaybackController(defaultDurationMs: 180_000)
        let env = try await makeTempModel(controller: controller)
        defer { env.model.prepareForTermination(); env.cleanup() }
        let (model, store, fixture) = (env.model, env.store, env.fixture)

        try await controller.playTrack(fixture.trackA.trackRef, in: .playlist(id: "B000000000000002"))
        try await eventually("曲目 A 就绪") { model.snapshot.trackKey == fixture.trackA.trackRef }

        let otherEntry = VocabularyEntry(surface: "Harbor", lemma: "harbor", language: "en")
        _ = try await store.saveVocabulary(entry: otherEntry, occurrence: nil)

        var releasePlay: CheckedContinuation<Void, Never>?
        var didEnterPlay = false
        let book = VocabularyBookModel(
            store: store,
            onPlayOccurrence: { occurrence in
                didEnterPlay = true
                await withCheckedContinuation { cont in releasePlay = cont }
                return await model.playVocabularyOccurrence(occurrence)
            }
        )
        await book.reload()
        book.selectedEntryId = fixture.occB.entryId

        // 发起点播，在途挂起时切选左侧另一个词条并调用 cancelOccurrencePlaybackOutsideEntry
        book.playOccurrence(fixture.occB, source: .book)
        try await eventually("点播请求应进入在途状态") { didEnterPlay && releasePlay != nil }
        book.selectedEntryId = otherEntry.id
        book.cancelOccurrencePlaybackOutsideEntry(otherEntry.id, source: .book)
        precondition(book.playingOccurrenceId == fixture.occB.id,
                     "切选左侧词条不得取消正在执行中的例句定位与武装任务")

        releasePlay?.resume()
        try await eventually("在途例句应顺利完成播放与自动暂停武装") {
            book.playingOccurrenceId == nil
                && model.snapshot.trackKey == fixture.trackB.trackRef
                && model.vocabularyAutoPause.target?.pauseAtMs == 14_250
        }
        book.invalidate()
        print("PASS 切选左侧词条不腰斩在途例句定位与自动暂停武装")
    }
}
