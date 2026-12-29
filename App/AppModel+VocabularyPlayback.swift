import Foundation
import ShinAppleData
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

enum VocabularyOccurrencePlaybackOutcome: Equatable {
    case played
    case requiresQueueConfirmation(VocabularyPlaybackConfirmation)
    case information(String)
    case warning(String)
    case cancelled
}

struct VocabularyPlaybackConfirmation: Equatable {
    let id = UUID()
    let trackTitle: String?
    fileprivate let occurrence: VocabularyOccurrence
    fileprivate let trackKey: String
    fileprivate let storeIdentity: ObjectIdentifier
    fileprivate let expected: PlaybackSnapshot
}

private struct VocabularyReturnCapturePlan {
    var expected: PlaybackSnapshot?
    var captured: VocabularyPlaybackReturnContext?
    var pinnedManagedPlaylist = false
}

private struct ResolvedVocabularySegment {
    var startMs: Int64?
    var endMs: Int64?
    var timelineIndex: LyricsTimelineIndex?
    var resolvedLineId: UUID?
}

private struct TimedLineCandidate {
    let id: UUID
    let text: String
    let startMs: Int64
}

/// 生词本原声例句定位与返程书签播前捕获。
@MainActor
extension AppModel {
    func playVocabularyOccurrence(_ occurrence: VocabularyOccurrence) async -> VocabularyOccurrencePlaybackOutcome {
        guard !isTerminating else { return .warning("应用正在退出，无法播放。") }
        guard !isSwitchingStorage, !Task.isCancelled else { return .cancelled }
        guard !isChangingTrack, pendingSeek == nil, !isRestoringVocabularyReturn else {
            return .information("请等当前播放操作完成后再试。")
        }

        disarmVocabularyAutoPause()
        didAutoPauseVocabularyExample = false
        vocabularyReturnMessage = nil

        let store = lyricsStore
        let returnGeneration = vocabularyReturnGeneration
        let trackKey = await resolveVocabularyTrackKey(
            for: occurrence, in: store, currentTrackKey: controller.snapshot().trackKey
        )
        guard isVocabularyPlaybackCurrent(store) else { return .cancelled }
        guard let trackKey else {
            return .warning("该例句缺少可定位的本机曲目身份，请在「音乐」中打开对应歌曲。")
        }

        let plan = await prepareVocabularyReturnPlan(in: store, returnGeneration: returnGeneration)
        guard isVocabularyPlaybackCurrent(store) else {
            rollbackPinnedManagedPlaylistIfNeeded(plan)
            return .cancelled
        }
        return await playResolvedVocabularyOccurrence(
            occurrence, trackKey: trackKey, in: store, plan: plan, returnGeneration: returnGeneration
        )
    }

    func confirmVocabularyPlayback(_ confirmation: VocabularyPlaybackConfirmation) async -> VocabularyOccurrencePlaybackOutcome {
        guard let store = lyricsStore, ObjectIdentifier(store) == confirmation.storeIdentity,
              isVocabularyPlaybackCurrent(store) else { return .cancelled }
        guard canReplaceVocabularyQueue(expected: confirmation.expected) else {
            return .information(Self.vocabularyQueueChangedMessage)
        }

        disarmVocabularyAutoPause()
        didAutoPauseVocabularyExample = false
        vocabularyReturnMessage = nil

        let original = confirmation.occurrence
        let returnGeneration = vocabularyReturnGeneration
        do {
            let occurrences = try await store.vocabularyOccurrences(forEntryId: original.entryId)
            guard isVocabularyPlaybackCurrent(store) else { return .cancelled }
            guard let occurrence = occurrences.first(where: { $0.id == original.id }),
                  occurrence.lyricDocumentId == original.lyricDocumentId,
                  occurrence.lineId == original.lineId,
                  await resolveVocabularyTrackKey(
                    for: occurrence, in: store, currentTrackKey: confirmation.expected.trackKey
                  ) == confirmation.trackKey else {
                return .information("例句出处已变化，请重新点播。")
            }
            let plan = VocabularyReturnCapturePlan(expected: confirmation.expected)
            return await playResolvedVocabularyOccurrence(
                occurrence, trackKey: confirmation.trackKey, in: store, plan: plan, returnGeneration: returnGeneration
            )
        } catch {
            guard !(error is CancellationError), isVocabularyPlaybackCurrent(store) else { return .cancelled }
            return .warning("读取例句出处失败：\(ErrorText.describe(error))")
        }
    }

    private static let vocabularyQueueChangedMessage = "当前播放已变化，请重新点播例句。"
    private static let replacementLineMatchToleranceMs: Int64 = 1_500

    private func canReplaceVocabularyQueue(expected: PlaybackSnapshot) -> Bool {
        !isChangingTrack && pendingSeek == nil && !isRestoringVocabularyReturn && isCurrentTrack(expected)
    }

    private func prepareVocabularyReturnPlan(
        in store: GRDBLyricsStore?,
        returnGeneration: Int
    ) async -> VocabularyReturnCapturePlan {
        if vocabularyReturnContext != nil {
            let current = controller.snapshot()
            let canReplace = current.status != .error && current.status != .notRunning
            return VocabularyReturnCapturePlan(expected: canReplace ? current : nil)
        }
        let prior = controller.snapshot()
        guard prior.status == .playing || prior.status == .paused, prior.trackKey != nil else {
            return VocabularyReturnCapturePlan()
        }
        guard let captured = try? await controller.captureVocabularyReturnContext(),
              isVocabularyPlaybackCurrent(store),
              vocabularyReturnGeneration == returnGeneration,
              vocabularyReturnContext == nil else {
            return VocabularyReturnCapturePlan()
        }
        let afterCapture = controller.snapshot()
        guard afterCapture.trackKey == captured.trackKey,
              afterCapture.sessionEpoch == prior.sessionEpoch,
              afterCapture.trackEpoch == prior.trackEpoch,
              afterCapture.status == .playing || afterCapture.status == .paused else {
            return VocabularyReturnCapturePlan()
        }
        var pinnedManaged = false
        if captured.isManagedSource, case let .playlist(playlistID) = captured.source {
            controller.setPinnedManagedPlaylistID(playlistID)
            pinnedManaged = true
        }
        return VocabularyReturnCapturePlan(
            expected: afterCapture,
            captured: captured,
            pinnedManagedPlaylist: pinnedManaged
        )
    }

    private func rollbackPinnedManagedPlaylistIfNeeded(_ plan: VocabularyReturnCapturePlan) {
        if plan.pinnedManagedPlaylist, vocabularyReturnContext == nil {
            controller.setPinnedManagedPlaylistID(nil)
        }
    }

    private func playResolvedVocabularyOccurrence(
        _ occurrence: VocabularyOccurrence,
        trackKey: String,
        in store: GRDBLyricsStore?,
        plan: VocabularyReturnCapturePlan,
        returnGeneration: Int
    ) async -> VocabularyOccurrencePlaybackOutcome {
        var committedReturn = false
        defer {
            if !committedReturn { rollbackPinnedManagedPlaylistIfNeeded(plan) }
        }
        let segment = await resolveVocabularySegment(for: occurrence, trackKey: trackKey, in: store)
        guard isVocabularyPlaybackCurrent(store) else { return .cancelled }
        if let expected = plan.expected, !canReplaceVocabularyQueue(expected: expected) {
            return .information(Self.vocabularyQueueChangedMessage)
        }
        guard !isChangingTrack, pendingSeek == nil, !isRestoringVocabularyReturn else {
            return .information("请等当前播放操作完成后再试。")
        }
        let mayChangeTrack = plan.expected != nil || controller.snapshot().trackKey != trackKey

        do {
            let result = try await sendVocabularyCommand(
                trackKey: trackKey, targetMs: segment.startMs, expected: plan.expected, mayChangeTrack: mayChangeTrack
            )
            guard isVocabularyPlaybackCurrent(store) else { return .cancelled }
            if result == .queueProtected, plan.expected == nil, let store {
                return await makeVocabularyPlaybackConfirmation(occurrence, trackKey: trackKey, in: store)
            }
            let (outcome, shouldCommitReturn) = handleVocabularyPlaybackResult(result, trackKey: trackKey, segment: segment)
            if shouldCommitReturn, let captured = plan.captured,
               vocabularyReturnGeneration == returnGeneration, vocabularyReturnContext == nil {
                vocabularyReturnContext = captured
                committedReturn = true
            }
            return outcome
        } catch {
            guard !(error is CancellationError), isVocabularyPlaybackCurrent(store) else { return .cancelled }
            if let error = error as? PlaybackError { return mapVocabularyPlaybackError(error) }
            return .warning("播放失败：\(ErrorText.describe(error))")
        }
    }

    private func sendVocabularyCommand(
        trackKey: String, targetMs: Int64?, expected: PlaybackSnapshot?, mayChangeTrack: Bool
    ) async throws -> VocabularyPlaybackResult {
        var transportRequest: Int?
        if mayChangeTrack {
            // 控制器确认新曲的位置前仍可能显示旧曲，应禁止旧曲的跳转入队。
            transportSequence += 1
            transportRequest = transportSequence
            isChangingTrack = true
        }
        defer {
            if let transportRequest, transportRequest == transportSequence { isChangingTrack = false }
        }
        if let expected {
            return try await controller.playVocabularyExample(trackKey: trackKey, positionMs: targetMs, replacingQueueFor: expected)
        }
        return try await controller.playVocabularyExample(trackKey: trackKey, positionMs: targetMs)
    }

    private func makeVocabularyPlaybackConfirmation(
        _ occurrence: VocabularyOccurrence, trackKey: String, in store: GRDBLyricsStore
    ) async -> VocabularyOccurrencePlaybackOutcome {
        let expected = controller.snapshot()
        guard expected.trackKey != trackKey else { return .information(Self.vocabularyQueueChangedMessage) }
        let hintedTrack = VocabularyBookModel.nonEmptyTrimmed(occurrence.trackKeyHint)
        let titleHint = VocabularyBookModel.nonEmptyTrimmed(occurrence.trackTitleHint)
        let title: String?
        if hintedTrack == trackKey, let titleHint {
            title = titleHint
        } else {
            let binding = try? await store.binding(forTrackKey: trackKey)
            title = VocabularyBookModel.nonEmptyTrimmed(binding?.titleHint) ?? (hintedTrack == nil ? titleHint : nil)
        }
        guard isVocabularyPlaybackCurrent(store) else { return .cancelled }
        guard canReplaceVocabularyQueue(expected: expected) else { return .information(Self.vocabularyQueueChangedMessage) }
        return .requiresQueueConfirmation(VocabularyPlaybackConfirmation(
            trackTitle: title, occurrence: occurrence, trackKey: trackKey,
            storeIdentity: ObjectIdentifier(store), expected: expected
        ))
    }

    private func isVocabularyPlaybackCurrent(_ store: GRDBLyricsStore?) -> Bool {
        !Task.isCancelled && !isTerminating && !isSwitchingStorage && lyricsStore === store
    }

    private func resolveVocabularyTrackKey(
        for occurrence: VocabularyOccurrence, in store: GRDBLyricsStore?, currentTrackKey: String?
    ) async -> String? {
        if let hint = occurrence.trackKeyHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           canPlayVocabularyTrack(hint) {
            return hint
        }
        guard let documentId = occurrence.lyricDocumentId, let store else { return nil }
        let bindings = (try? await store.bindings(referencing: documentId)) ?? []
        let playableKeys = bindings.map(\.trackKey).filter { canPlayVocabularyTrack($0) }
        return playableKeys.first { $0 == currentTrackKey } ?? playableKeys.first
    }

    private func canPlayVocabularyTrack(_ key: String) -> Bool {
        switch SongBinding.trackIdentity(fromTrackKey: key) {
        case .scriptPersistentID: return true
        case .catalog: return isMock
        case nil: return false
        }
    }

    private func resolveVocabularySegment(
        for occurrence: VocabularyOccurrence, trackKey: String, in store: GRDBLyricsStore?
    ) async -> ResolvedVocabularySegment {
        if let documentId = occurrence.lyricDocumentId, let lineId = occurrence.lineId,
           let loaded = resolveLoadedVocabularySegment(documentId: documentId, lineId: lineId, trackKey: trackKey) {
            return loaded
        }
        guard let store else { return ResolvedVocabularySegment(startMs: occurrence.startMsSnapshot) }
        if let bound = await resolveBoundVocabularySegment(for: occurrence, trackKey: trackKey, in: store) {
            return bound
        }
        if let documentId = occurrence.lyricDocumentId, let lineId = occurrence.lineId,
           let origDoc = try? await store.document(id: documentId),
           origDoc.lines.contains(where: { $0.id == lineId }) {
            let origIndex = LyricsTimelineIndex(document: origDoc, userDelayMs: 0)
            let origSegment = buildVocabularySegment(from: origIndex, lineId: lineId)
            if origSegment.startMs != nil || origSegment.endMs != nil {
                return origSegment
            }
        }
        return ResolvedVocabularySegment(startMs: occurrence.startMsSnapshot)
    }

    private func resolveLoadedVocabularySegment(
        documentId: UUID, lineId: UUID, trackKey: String
    ) -> ResolvedVocabularySegment? {
        let current = controller.snapshot()
        guard current.trackKey == trackKey,
              lyricsPanel?.displayedTrackKey == trackKey,
              lyricsPanel?.displayedTrackEpoch == current.trackEpoch,
              let document = lyricsPanel?.currentDocument,
              document.id == documentId,
              let line = document.lines.first(where: { $0.id == lineId }) else { return nil }
        guard line.startMs != nil else { return ResolvedVocabularySegment() }
        if let segment = lyricsCoordinator?.playbackSegment(fromLineId: lineId, toLineId: lineId) {
            return ResolvedVocabularySegment(startMs: segment.startMs, endMs: segment.endMs, resolvedLineId: lineId)
        }
        let userDelayMs = lyricsCoordinator?.currentDisplay().userDelayMs ?? 0
        let index = LyricsTimelineIndex(document: document, userDelayMs: userDelayMs)
        let startMs = lyricsCoordinator?.seekPositionMs(forLineId: lineId)
            ?? index.seekPositionMs(forLineId: lineId, durationMs: nil)
        return ResolvedVocabularySegment(startMs: startMs, endMs: nil, timelineIndex: index, resolvedLineId: lineId)
    }

    private func resolveBoundVocabularySegment(
        for occurrence: VocabularyOccurrence, trackKey: String, in store: GRDBLyricsStore
    ) async -> ResolvedVocabularySegment? {
        let association = try? await LyricsAssociationService(store: store).associationState(forTrackKey: trackKey)
        switch association {
        case .available(let document, let binding):
            let index = LyricsTimelineIndex(document: document, userDelayMs: binding.userDelayMs)
            if let docId = occurrence.lyricDocumentId, document.id == docId,
               let lineId = occurrence.lineId,
               let line = document.lines.first(where: { $0.id == lineId }) {
                guard line.startMs != nil else { return ResolvedVocabularySegment() }
                return buildVocabularySegment(from: index, lineId: lineId)
            }
            if let matchedId = matchReplacementLineId(for: occurrence, in: document, index: index) {
                return buildVocabularySegment(from: index, lineId: matchedId)
            }
            return nil
        case .untimedOnly(let document):
            if let docId = occurrence.lyricDocumentId, document.id == docId,
               let lineId = occurrence.lineId,
               document.lines.contains(where: { $0.id == lineId }) {
                return ResolvedVocabularySegment()
            }
            return nil
        default:
            return nil
        }
    }

    private func buildVocabularySegment(from index: LyricsTimelineIndex, lineId: UUID) -> ResolvedVocabularySegment {
        if let segment = index.playbackSegment(fromLineId: lineId, toLineId: lineId, durationMs: nil) {
            return ResolvedVocabularySegment(
                startMs: segment.startMs, endMs: segment.endMs, timelineIndex: index, resolvedLineId: lineId
            )
        }
        return ResolvedVocabularySegment(
            startMs: index.seekPositionMs(forLineId: lineId, durationMs: nil),
            endMs: nil, timelineIndex: index, resolvedLineId: lineId
        )
    }

    private func matchReplacementLineId(
        for occurrence: VocabularyOccurrence, in document: LyricDocument, index: LyricsTimelineIndex
    ) -> UUID? {
        let timed: [TimedLineCandidate] = document.lines.compactMap { line in
            guard let startMs = index.seekPositionMs(forLineId: line.id, durationMs: nil) else { return nil }
            return TimedLineCandidate(
                id: line.id, text: line.text.trimmingCharacters(in: .whitespacesAndNewlines), startMs: startMs
            )
        }
        guard !timed.isEmpty else { return nil }
        let targetText = occurrence.lineTextSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetText.isEmpty {
            let textMatches = timed.filter { $0.text == targetText }
            if !textMatches.isEmpty {
                guard let snapshotMs = occurrence.startMsSnapshot else { return textMatches[0].id }
                return textMatches.min { abs($0.startMs - snapshotMs) < abs($1.startMs - snapshotMs) }?.id
            }
        }
        guard let snapshotMs = occurrence.startMsSnapshot else { return nil }
        let nearby = timed.filter { abs($0.startMs - snapshotMs) <= Self.replacementLineMatchToleranceMs }
        return nearby.min { abs($0.startMs - snapshotMs) < abs($1.startMs - snapshotMs) }?.id
    }

    private func resolveEffectiveEndMs(for segment: ResolvedVocabularySegment, durationMs: Int64?) -> Int64? {
        if let endMs = segment.endMs { return endMs }
        guard let index = segment.timelineIndex, let lineId = segment.resolvedLineId, let durationMs else { return nil }
        return index.playbackSegment(fromLineId: lineId, toLineId: lineId, durationMs: durationMs)?.endMs
    }

    private func tryArmVocabularyAutoPause(
        trackKey: String,
        segment: ResolvedVocabularySegment,
        current: PlaybackSnapshot,
        requirePositionInWindow: Bool = false
    ) {
        guard let startMs = segment.startMs,
              let endMs = resolveEffectiveEndMs(for: segment, durationMs: current.durationMs),
              let pauseAtMs = VocabularyAutoPauseEvaluator.computedPauseAtMs(
                  startMs: startMs, endMs: endMs, durationMs: current.durationMs
              ) else { return }
        if requirePositionInWindow {
            guard current.status == .playing,
                  let pos = current.positionMs,
                  pos >= startMs - VocabularyAutoPauseEvaluator.backwardSeekToleranceMs,
                  pos < pauseAtMs else { return }
        }
        armVocabularyAutoPause(
            VocabularyAutoPauseEvaluator.Target(
                trackKey: trackKey,
                sessionEpoch: current.sessionEpoch,
                trackEpoch: current.trackEpoch,
                startMs: startMs,
                pauseAtMs: pauseAtMs,
                armedAtMonotonicMs: Self.monotonicNowMs()
            ),
            for: current
        )
    }

    private func handleVocabularyPlaybackResult(
        _ result: VocabularyPlaybackResult,
        trackKey: String,
        segment: ResolvedVocabularySegment
    ) -> (VocabularyOccurrencePlaybackOutcome, Bool) {
        switch result {
        case .queueProtected:
            return (.information(Self.vocabularyQueueChangedMessage), false)
        case .targetNotReady:
            let current = controller.snapshot()
            let switchedToTarget = current.trackKey == trackKey
            if switchedToTarget {
                if let startMs = segment.startMs {
                    lyricsLatencyCompensator.recordExplicitSeek(
                        toMs: startMs, trackKey: current.trackKey,
                        trackEpoch: current.trackEpoch, sessionEpoch: current.sessionEpoch
                    )
                }
                applySnapshot(current, restartingClock: segment.startMs != nil)
                tryArmVocabularyAutoPause(
                    trackKey: trackKey, segment: segment, current: current, requirePositionInWindow: true
                )
            }
            return (.warning("暂未确认例句的播放位置，请等「音乐」加载后重试。"), switchedToTarget)
        case .played:
            let current = controller.snapshot()
            guard current.trackKey == trackKey else {
                return (.warning("暂未读到对应歌曲的播放状态，请稍后重试。"), false)
            }
            if let startMs = segment.startMs {
                lyricsLatencyCompensator.recordExplicitSeek(
                    toMs: startMs, trackKey: current.trackKey,
                    trackEpoch: current.trackEpoch, sessionEpoch: current.sessionEpoch
                )
            }
            applySnapshot(current, restartingClock: segment.startMs != nil)
            // 跟随状态的滚动由协调器生成。手动浏览时才显式恢复跟随。
            if segment.startMs != nil, lyricsPanel?.browseMode == .manual {
                resumeLyricsAfterSeek(current)
            }
            tryArmVocabularyAutoPause(trackKey: trackKey, segment: segment, current: current)
            let outcome: VocabularyOccurrencePlaybackOutcome = segment.startMs == nil
                ? .information("该例句暂无时间标记，已播放对应歌曲。")
                : .played
            return (outcome, true)
        }
    }

    private func mapVocabularyPlaybackError(_ error: PlaybackError) -> VocabularyOccurrencePlaybackOutcome {
        switch error {
        case .unauthorized:
            handlePlaybackError(.unauthorized)
            return .warning("尚未授予「音乐」App 自动化访问权限，请在系统设置中开启后重试。")
        case .configurationMissing:
            return .warning("应用配置不可用，无法控制播放。")
        case .userCancelled:
            return .cancelled
        case .musicNotRunning:
            return .warning("「音乐」App 未运行，请打开音乐并选歌播放。")
        case .network:
            return .warning("网络失败，请检查连接。")
        case .trackUnavailable:
            return .warning("在本机音乐资料库中未找到该曲目，可能已被移除或需要手动播放。")
        case .initializationFailed(let reason):
            return .warning("播放器初始化失败：\(reason)")
        case .unknown(let raw):
            return .warning("播放失败：\(raw)")
        }
    }
}
