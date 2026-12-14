import Foundation
import ShinAppleKit
import ShinAppServices

// MARK: - 打轴模式播放桥接与状态模型

/// 歌词编辑器打轴模式与宿主播放器的桥接协议值。
/// 所有播放时间必须来自宿主权威时钟的有上限插值（未知返回 nil，绝不伪造 0）。
@MainActor
struct LyricsTapSyncPlaybackBridge {
    /// 当前权威播放快照（供进度条进行切歌校验与安全跳转）。
    let currentSnapshot: @MainActor () -> PlaybackSnapshot
    /// 当前权威插值播放位置（整数毫秒）；未知或无有效样本时为 nil。
    let currentPositionMs: @MainActor () -> Int64?
    /// 当前活跃曲目总时长（整数毫秒）；无活跃曲目或未知时为 nil。
    let currentDurationMs: @MainActor () -> Int64?
    /// 当前进行中且匹配当前快照的跳转目标位置（毫秒）；用于松手后防回弹闪烁。
    let currentPendingSeekMs: @MainActor () -> Int64?
    /// 当前是否处于 playing 状态。
    let isPlaying: @MainActor () -> Bool
    /// 当前是否支持执行 seek。
    let canSeek: @MainActor () -> Bool
    /// 当前是否存在可控制的曲目（非 notRunning / noTrack / error）。
    let hasActiveTrack: @MainActor () -> Bool
    /// 当前播放曲目标题（用于非当前文档的温和提示）。
    let currentTrackTitle: @MainActor () -> String?
    /// 当前播放面板展示的歌词文档 id（过渡态为 nil）。
    let currentPanelDocumentId: @MainActor () -> UUID?
    /// 当前播放面板与编辑文档一致时的用户延迟（毫秒）；不一致时必须返回 0。
    let userDelayMsForDocument: @MainActor (UUID) -> Int64
    /// 播放 / 暂停切换。
    let togglePlayPause: @MainActor () -> Void
    /// 请求跳转到指定播放位置（毫秒）；可选携带期望快照防止切歌竞态。
    let seekToMs: @MainActor (Int64, PlaybackSnapshot?) -> Void
}

/// 空格打轴反应提前补偿预设（毫秒）。
enum TapSyncReactionPreset: Int64, CaseIterable, Identifiable, Sendable {
    case none = 0
    case fast = 100
    case medium = 150
    case relaxed = 200

    var id: Int64 { rawValue }

    var label: String {
        switch self {
        case .none: return "不提前"
        case .fast: return "提前 100ms（推荐）"
        case .medium: return "提前 150ms"
        case .relaxed: return "提前 200ms"
        }
    }
}

/// 打轴模式顶部上下文提示。
struct LyricsTapSyncNotice: Equatable {
    enum Tone: Equatable {
        case warning
        case info
    }

    let tone: Tone
    let message: String
}

/// 歌词编辑器打轴模式状态集合。
struct LyricsTapSyncState: Equatable {
    /// 是否处于显式打轴模式（false 时保持普通编辑行为 100% 不变）。
    var isActive = false
    /// 当前待打轴光标指向的行稳定 id。
    var cursorLineId: UUID?
    /// 反应提前补偿（毫秒；默认 100ms，把打下的时间戳往前挪以抵消人手延迟）。
    var reactionCompensationMs: Int64 = TapSyncReactionPreset.fast.rawValue
    /// 空格自动推进与光标上下移动时是否跳过空白行。
    var skipEmptyLines = true
    /// 单次交互后的轻量中文反馈（如无有效播放位置或已到末尾）。
    var feedbackMessage: String?
}

// MARK: - LyricsEditorModel 打轴能力扩展

@MainActor
extension LyricsEditorModel {

    /// 默认快退重听步长（3 秒）。
    static let tapSyncRewindStepMs: Int64 = 3_000

    var isTapSyncMode: Bool { tapSync.isActive }
    var tapSyncCursorLineId: UUID? { tapSync.cursorLineId }
    var isPlaybackPlaying: Bool { playbackBridge?.isPlaying() ?? false }
    var canSeekPlayback: Bool { playbackBridge?.canSeek() ?? false }

    /// 当前待打轴进度（已打轴行数 / 目标总行数）。
    var tapSyncProgress: (synced: Int, total: Int) {
        guard let lines = snapshot?.lines else { return (0, 0) }
        return LyricsTapSyncCalculator.syncProgress(in: lines, skipEmptyLines: tapSync.skipEmptyLines)
    }

    /// 草稿中是否存在尚未填写译文的非空歌词行（排除已识别的非歌词行）。
    var hasMissingTranslations: Bool {
        hasNonEmptyLineMatching {
            ($0.translations[Self.translationLanguage]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        }
    }

    /// 草稿中是否存在尚未填写注音的非空歌词行（排除已识别的非歌词行）。
    var hasMissingPronunciations: Bool {
        hasNonEmptyLineMatching {
            ($0.pronunciation?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        }
    }

    /// 能否跳转到当前光标选中行（该行已打轴且播放器支持 seek）。
    var canSeekSelectedTapSyncLine: Bool {
        guard canSeekPlayback, let lineId = tapSync.cursorLineId, let line = snapshot?.line(id: lineId) else {
            return false
        }
        return resolvedStartMs(for: line) != nil
    }

    /// 安装宿主播放桥接（在打开编辑器时由宿主调用）。
    func installPlaybackBridge(_ bridge: LyricsTapSyncPlaybackBridge) {
        playbackBridge = bridge
    }

    /// 读取当前权威播放快照（未连接桥接时返回默认空快照）。
    func currentPlaybackSnapshot() -> PlaybackSnapshot {
        playbackBridge?.currentSnapshot() ?? PlaybackSnapshot()
    }

    /// 读取当前权威插值播放时间（毫秒；无活跃曲目或位置未知时返回 nil，绝不伪造 0）。
    func currentPlaybackPositionMs() -> Int64? {
        guard let bridge = playbackBridge, bridge.hasActiveTrack() else { return nil }
        return bridge.currentPositionMs()
    }

    /// 读取当前曲目总时长（毫秒；无活跃曲目或未知时返回 nil）。
    func currentPlaybackDurationMs() -> Int64? {
        guard let bridge = playbackBridge, bridge.hasActiveTrack() else { return nil }
        return bridge.currentDurationMs()
    }

    /// 读取匹配当前快照的待确认跳转目标位置（毫秒）；用于松手防回弹。
    func currentPendingSeekPositionMs() -> Int64? {
        guard let bridge = playbackBridge, bridge.hasActiveTrack() else { return nil }
        return bridge.currentPendingSeekMs()
    }

    /// 结合尚未落回快照的排队写入，返回行当前最新起始时间（毫秒）。
    func resolvedStartMs(for line: LyricLine) -> Int64? {
        if let pending = pendingTapSyncStartMs[line.id] {
            return pending
        }
        return line.startMs
    }

    // MARK: - 模式切换与光标定位

    func toggleTapSyncMode() {
        if tapSync.isActive {
            exitTapSyncMode()
        } else {
            enterTapSyncMode()
        }
    }

    func enterTapSyncMode() {
        guard isEditing, let lines = snapshot?.lines, !lines.isEmpty else { return }
        tapSync.feedbackMessage = nil
        tapSync.cursorLineId = LyricsTapSyncCalculator.initialTargetLineId(in: lines, skipEmptyLines: tapSync.skipEmptyLines)
        tapSync.isActive = true
    }

    func exitTapSyncMode() {
        if tapSync.isActive { tapSync.isActive = false }
        tapSync.feedbackMessage = nil
    }

    func selectTapSyncLine(_ lineId: UUID) {
        guard let snapshot, snapshot.line(id: lineId) != nil else { return }
        tapSync.cursorLineId = lineId
        tapSync.feedbackMessage = nil
    }

    func moveTapSyncCursor(forward: Bool) {
        guard let lines = snapshot?.lines, !lines.isEmpty else { return }
        tapSync.feedbackMessage = nil
        guard let currentId = resolvedCursorLineId(in: lines) else { return }
        let targetId = forward
            ? LyricsTapSyncCalculator.nextLineId(after: currentId, in: lines, skipEmptyLines: tapSync.skipEmptyLines)
            : LyricsTapSyncCalculator.previousLineId(before: currentId, in: lines, skipEmptyLines: tapSync.skipEmptyLines)
        tapSync.cursorLineId = targetId ?? currentId
    }

    // MARK: - 敲空格打轴 / 清除回退 / 撤销重做

    /// 按下空格：以当前权威播放进度换算并写入当前行时间戳，随后自动推进光标到下一行。
    func tapStampCurrentLine() {
        guard isEditing, !isSaving, let lines = snapshot?.lines, !lines.isEmpty else { return }
        guard let targetLineId = resolvedCursorLineId(in: lines) else { return }
        guard let playbackMs = currentPlaybackPositionMs() else {
            tapSync.feedbackMessage = "当前没有有效播放位置，请先点击播放后再按空格打轴。"
            return
        }
        let startMs = LyricsTapSyncCalculator.lineStartMs(
            playbackPositionMs: playbackMs,
            sourceOffsetMs: documentSourceOffsetMs,
            userDelayMs: currentUserDelayMs(),
            reactionCompensationMs: tapSync.reactionCompensationMs
        )
        pendingTapSyncStartMs[targetLineId] = startMs

        let nextId = LyricsTapSyncCalculator.nextLineId(after: targetLineId, in: lines, skipEmptyLines: tapSync.skipEmptyLines)
        if let nextId {
            tapSync.cursorLineId = nextId
            tapSync.feedbackMessage = nil
        } else {
            tapSync.cursorLineId = targetLineId
            let hasOtherUnsynced = lines.contains { line in
                guard line.id != targetLineId else { return false }
                if tapSync.skipEmptyLines && line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
                return resolvedStartMs(for: line) == nil
            }
            tapSync.feedbackMessage = hasOtherUnsynced
                ? "已打轴到最后一行；上方还有未打轴歌词，可点选补齐或直接保存。"
                : nil
        }

        enqueueTapSyncMutation(clearingPendingLineId: targetLineId, expectedPendingValue: startMs) {
            try await self.service.setLineStartMs(lineId: targetLineId, startMs: startMs, coalesce: false)
        }
    }

    /// 按下退格：若当前行已有时间戳则清除；若本就未打轴则回退光标到上一行。
    func tapClearCurrentLineOrStepBack() {
        guard isEditing, !isSaving, let lines = snapshot?.lines, !lines.isEmpty else { return }
        guard let targetLineId = resolvedCursorLineId(in: lines),
              let currentLine = lines.first(where: { $0.id == targetLineId }) else { return }
        if resolvedStartMs(for: currentLine) != nil {
            pendingTapSyncStartMs[targetLineId] = nil as Int64?
            tapSync.feedbackMessage = nil
            enqueueTapSyncMutation(clearingPendingLineId: targetLineId, expectedPendingValue: nil) {
                try await self.service.setLineStartMs(lineId: targetLineId, startMs: nil, coalesce: false)
            }
        } else if let previousId = LyricsTapSyncCalculator.previousLineId(
            before: targetLineId, in: lines, skipEmptyLines: tapSync.skipEmptyLines
        ) {
            tapSync.cursorLineId = previousId
            tapSync.feedbackMessage = nil
        }
    }

    /// 打轴模式串行撤销：确保排在快速空格写入之后，并在仅一行时间变化时回移光标方便重打。
    func tapSyncUndo() {
        guard isEditing, !isSaving else { return }
        tapSync.feedbackMessage = nil
        enqueueTapSyncHistoryMutation { try await self.service.undo() }
    }

    /// 打轴模式串行重做。
    func tapSyncRedo() {
        guard isEditing, !isSaving else { return }
        tapSync.feedbackMessage = nil
        enqueueTapSyncHistoryMutation { try await self.service.redo() }
    }

    /// 响应打轴模式本地键盘动作。
    func handleTapSyncKeyAction(_ action: LyricsTapSyncKeyAction) {
        switch action {
        case .stamp: tapStampCurrentLine()
        case .moveUp: moveTapSyncCursor(forward: false)
        case .moveDown: moveTapSyncCursor(forward: true)
        case .clearOrStepBack: tapClearCurrentLineOrStepBack()
        case .rewind: rewindTapSync()
        case .fastForward: fastForwardTapSync()
        case .undo: tapSyncUndo()
        case .redo: tapSyncRedo()
        }
    }

    // MARK: - 播放与试听控制

    func toggleTapSyncPlayPause() {
        guard let bridge = playbackBridge else {
            tapSync.feedbackMessage = "播放控制尚未连接，请重新打开编辑器。"
            return
        }
        tapSync.feedbackMessage = nil
        bridge.togglePlayPause()
    }

    func seekTapSyncToBeginning() {
        guard let bridge = playbackBridge, bridge.canSeek() else {
            tapSync.feedbackMessage = "当前曲目暂不支持跳转播放位置。"
            return
        }
        tapSync.feedbackMessage = nil
        bridge.seekToMs(0, nil)
    }

    func rewindTapSync(byMs deltaMs: Int64 = LyricsEditorModel.tapSyncRewindStepMs) {
        guard let bridge = playbackBridge, bridge.canSeek() else {
            tapSync.feedbackMessage = "当前曲目暂不支持快退跳转。"
            return
        }
        guard let currentMs = currentPlaybackPositionMs() else {
            tapSync.feedbackMessage = "当前没有有效播放位置，无法快退。"
            return
        }
        tapSync.feedbackMessage = nil
        bridge.seekToMs(max(0, currentMs - max(0, deltaMs)), nil)
    }

    func fastForwardTapSync(byMs stepMs: Int64 = LyricsEditorModel.tapSyncRewindStepMs) {
        guard let bridge = playbackBridge, bridge.canSeek() else {
            tapSync.feedbackMessage = "当前曲目暂不支持快进跳转。"
            return
        }
        guard let currentMs = currentPlaybackPositionMs() else {
            tapSync.feedbackMessage = "当前没有有效播放位置，无法快进。"
            return
        }
        let rawTarget = currentMs + max(0, stepMs)
        let targetMs = currentPlaybackDurationMs().map { min(rawTarget, max(0, $0)) } ?? rawTarget
        tapSync.feedbackMessage = nil
        bridge.seekToMs(targetMs, nil)
    }

    func seekTapSync(toMs targetMs: Int64, expected: PlaybackSnapshot) {
        guard let bridge = playbackBridge, bridge.canSeek() else {
            tapSync.feedbackMessage = "当前曲目暂不支持跳转播放位置。"
            return
        }
        tapSync.feedbackMessage = nil
        bridge.seekToMs(max(0, targetMs), expected)
    }

    func seekToSelectedTapSyncLine() {
        guard let lineId = tapSync.cursorLineId else { return }
        seekToLine(lineId: lineId)
    }

    func seekToLine(lineId: UUID) {
        guard let bridge = playbackBridge, bridge.canSeek() else {
            tapSync.feedbackMessage = "当前曲目暂不支持跳转播放位置。"
            return
        }
        guard let line = snapshot?.line(id: lineId) else { return }
        guard let lineStartMs = resolvedStartMs(for: line) else {
            tapSync.feedbackMessage = "该行尚未打轴，无法跳转。"
            return
        }
        let targetMs = LyricsTapSyncCalculator.playbackTargetMs(
            lineStartMs: lineStartMs,
            sourceOffsetMs: documentSourceOffsetMs,
            userDelayMs: currentUserDelayMs()
        )
        tapSync.feedbackMessage = nil
        bridge.seekToMs(targetMs, nil)
    }

    /// 计算顶部打轴栏当前应展示的播放上下文温和提示。
    func tapSyncPlaybackNotice(positionMs: Int64?, isPlaying: Bool) -> LyricsTapSyncNotice? {
        guard let bridge = playbackBridge else {
            return LyricsTapSyncNotice(tone: .warning, message: "播放控制未连接，请重新打开编辑器。")
        }
        guard bridge.hasActiveTrack(), positionMs != nil else {
            return LyricsTapSyncNotice(
                tone: .warning,
                message: "当前未播放歌曲，点击上方「播放」后即可按空格逐句打轴。"
            )
        }
        let isDifferentDocument = documentId != nil && bridge.currentPanelDocumentId() != documentId
        if isDifferentDocument {
            let rawTitle = bridge.currentTrackTitle()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trackLabel = rawTitle.isEmpty ? "另一首歌曲" : "《\(rawTitle)》"
            let prefix = isPlaying ? "当前正在播放\(trackLabel)" : "当前已暂停于\(trackLabel)"
            return LyricsTapSyncNotice(
                tone: .warning,
                message: "\(prefix)，与正在编辑的歌词不是同一首歌；仍可按当前播放进度记录时间。"
            )
        }
        if !isPlaying {
            return LyricsTapSyncNotice(
                tone: .info,
                message: "当前已暂停，点击「播放」后按空格逐句打轴；暂停时也可直接记录当前位置。"
            )
        }
        return nil
    }

    // MARK: - 会话生命周期与内部辅助

    @discardableResult
    func resetTapSyncSession(exitMode: Bool) -> UInt64 {
        editSessionEpoch &+= 1
        tapSyncSerialTask?.cancel()
        tapSyncSerialTask = nil
        pendingTapSyncStartMs = [:]
        tapSync.feedbackMessage = nil
        if exitMode {
            tapSync.isActive = false
            tapSync.cursorLineId = nil
        }
        return editSessionEpoch
    }

    func waitForPendingTapSyncWork() async {
        await tapSyncSerialTask?.value
    }

    func reconcileTapSyncCursor() {
        guard let lines = snapshot?.lines, !lines.isEmpty else {
            tapSync.cursorLineId = nil
            return
        }
        if let currentId = tapSync.cursorLineId, lines.contains(where: { $0.id == currentId }) { return }
        tapSync.cursorLineId = tapSync.isActive
            ? LyricsTapSyncCalculator.initialTargetLineId(in: lines, skipEmptyLines: tapSync.skipEmptyLines)
            : nil
    }

    private func hasNonEmptyLineMatching(_ predicate: (LyricLine) -> Bool) -> Bool {
        guard let lines = snapshot?.lines else { return false }
        let skipped = LyricMetadataLineClassifier.classifyLines(in: LyricDocument(metadata: documentMetadata, lines: lines))
        return lines.contains { line in
            skipped[line.id] == nil
                && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && predicate(line)
        }
    }

    private func currentUserDelayMs() -> Int64 {
        guard let documentId, let bridge = playbackBridge else { return 0 }
        return bridge.userDelayMsForDocument(documentId)
    }

    private func resolvedCursorLineId(in lines: [LyricLine]) -> UUID? {
        if let existing = tapSync.cursorLineId, lines.contains(where: { $0.id == existing }) { return existing }
        let initial = LyricsTapSyncCalculator.initialTargetLineId(in: lines, skipEmptyLines: tapSync.skipEmptyLines)
        tapSync.cursorLineId = initial
        return initial
    }

    private func enqueueTapSyncMutation(
        clearingPendingLineId lineId: UUID,
        expectedPendingValue: Int64?,
        _ operation: @escaping @MainActor () async throws -> LyricsEditingSnapshot
    ) {
        let epoch = editSessionEpoch
        let previous = tapSyncSerialTask
        tapSyncSerialTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled, self.editSessionEpoch == epoch, self.isEditing else {
                return
            }
            defer {
                if self.editSessionEpoch == epoch,
                   let currentPending = self.pendingTapSyncStartMs[lineId],
                   currentPending == expectedPendingValue {
                    self.pendingTapSyncStartMs.removeValue(forKey: lineId)
                }
            }
            await self.perform(operation)
        }
    }

    private func enqueueTapSyncHistoryMutation(
        _ operation: @escaping @MainActor () async throws -> LyricsEditingSnapshot
    ) {
        let epoch = editSessionEpoch
        let previous = tapSyncSerialTask
        tapSyncSerialTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled, self.editSessionEpoch == epoch, self.isEditing else {
                return
            }
            self.pendingTapSyncStartMs = [:]
            let previousStartMsById = Dictionary(
                uniqueKeysWithValues: (self.snapshot?.lines ?? []).map { ($0.id, $0.startMs) }
            )
            await self.perform(operation)
            guard self.editSessionEpoch == epoch, self.isTapSyncMode, let updated = self.snapshot else {
                return
            }
            let changedLineIds = updated.lines.compactMap { line -> UUID? in
                previousStartMsById[line.id] != line.startMs ? line.id : nil
            }
            if changedLineIds.count == 1, let onlyChanged = changedLineIds.first {
                self.tapSync.cursorLineId = onlyChanged
            }
        }
    }
}
