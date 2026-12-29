import Foundation
import ShinAppServices
import ShinLyricsEngine

/// 主歌词面板的实时前瞻呈现与精确边界调度扩展。
/// 只复用宿主既有 `InterpolatedPlaybackClock`（1 秒外推上限，新样本立即校正），
/// 绝不伪造播放进度；未注入 `livePlaybackState` 时（如独立单测）完全回退原有 `syncDisplay` 路径。
@MainActor
extension LyricsPanelModel {
    /// 宿主实时播放时钟快照（只读投影，不持有任何播放控制引用）。
    struct LivePlaybackState: Equatable {
        let trackKey: String?
        let trackEpoch: Int
        let authoritativePositionMs: Int64?
        let durationMs: Int64?
        let isPlaying: Bool
        let isPendingSeek: Bool
        let estimate: PlaybackEstimate
    }

    /// 去重用的物理滚动目标键（行 ID + 是否优先停靠三点等待槽）。
    struct ScrollTarget: Equatable {
        let lineId: UUID
        let prefersWaitingSlot: Bool
    }

    /// 首词预热起波前提前唤醒 `CADisplayLink` 的安全余量（> 70ms 预抬窗口）。
    private static let karaokePreWakeLeadMs: Int64 = 150
    private static let minimumLiveScheduleDelayMs: Int64 = 8
    private static let maximumLiveScheduleDelayMs: Int64 = 1_000

    /// 视图实际渲染使用的活跃行 ID（无实时呈现覆盖时等同 `syncDisplay.currentLineIds`）。
    var effectiveCurrentLineIds: [UUID] {
        hasLivePresentationOverride
            ? (displayedCurrentLineIds ?? [])
            : (syncDisplay.currentLineIds ?? [])
    }

    /// 视图实际渲染使用的等待区间（无实时呈现覆盖时等同 `syncDisplay.waitingInterval`）。
    var effectiveWaitingInterval: LyricsWaitingInterval? {
        hasLivePresentationOverride
            ? displayedWaitingInterval
            : syncDisplay.waitingInterval
    }

    /// 当前可回到歌词的锚点行（对齐当前实时或权威呈现状态）。
    var currentReturnAnchorLineId: UUID? {
        if let waiting = effectiveWaitingInterval, waiting.shouldShowIndicator {
            return waiting.anchorLineId ?? waiting.nextLineId
        }
        if let ids = displayedCurrentLineIds, !ids.isEmpty {
            return preferredPrimaryLineId(in: ids)
        }
        return preferredPrimaryLineId(in: syncDisplay.currentLineIds)
    }

    /// 从活跃行列表中优先挑选主唱行（`isBackground != true`）；无主唱行时退回首行。
    func preferredPrimaryLineId(in lineIds: [UUID]?) -> UUID? {
        guard let lineIds, !lineIds.isEmpty else { return nil }
        return lineIds.first { !backgroundLineIds.contains($0) } ?? lineIds.first
    }

    /// 当前活跃组中的主唱优先目标行（供单句循环与菜单状态共用）。
    var primaryCurrentLineId: UUID? {
        if let ids = displayedCurrentLineIds, !ids.isEmpty {
            return preferredPrimaryLineId(in: ids)
        }
        return preferredPrimaryLineId(in: syncDisplay.currentLineIds)
    }

    /// 当前是否具备可跳转的播放锚点行（当前句或间奏等待锚点）。
    var canReturnToCurrentLine: Bool {
        guard currentDocumentId != nil, !isAutoScrollSuspended, !isTransitioning,
              let anchor = currentReturnAnchorLineId else { return false }
        return scrollableLineIds.contains(anchor)
    }

    /// 恢复跟随并立即定位当前组；编辑期间不抢焦点。
    func resumeFollowing() {
        guard !isAutoScrollSuspended, !isTransitioning else { return }
        let wasManual = browseMode == .manual
        cancelManualResume()
        setBrowseMode(.follow)
        if livePlaybackState != nil {
            refreshLivePresentation(
                allowLookahead: false,
                forceReanchor: true,
                useAuthoritativePosition: wasManual
            )
        } else {
            reanchorIfFollowing()
        }
    }

    /// 窗口尺寸变化：仅在 FOLLOW 下重新定位；MANUAL 不打扰阅读。
    func reanchorIfFollowing() {
        guard browseMode == .follow else { return }
        if livePlaybackState != nil {
            refreshLivePresentation(allowLookahead: false, forceReanchor: true)
            return
        }
        if let anchor = scrollAnchor(for: syncDisplay) {
            requestScroll(to: anchor)
        }
    }

    /// 协调器的显示状态变化回调入口（AppModel 桥接主线程后调用）。
    /// 仅当前组变化时才产生新的滚动定位请求；编辑器打开期间全部挂起。
    /// 过渡期间显示的是旧曲目文档，不按新曲目的当前组滚动。
    func apply(display: PlaybackLyricsDisplay) {
        guard !isTransitioning, display != syncDisplay else { return }
        // 曲目切换先清空协调器，关联刷新随后进入过渡态。旧正文继续使用原有偏移和位置。
        if case .ready = state, case .idle = display.content { return }
        let previous = syncDisplay
        setSyncDisplay(display)
        if livePlaybackState != nil {
            refreshLivePresentation(forceReanchor: display.userDelayMs != previous.userDelayMs)
            return
        }
        syncDisplayedFallbackFromSyncDisplay()
        guard !isAutoScrollSuspended else { return }
        let previousAnchor = scrollAnchor(for: previous)
        if let anchor = scrollAnchor(for: display),
           anchor != previousAnchor || display.waitingInterval != previous.waitingInterval {
            requestScroll(to: anchor)
        } else if scrollAnchor(for: display) == nil, previousAnchor != nil {
            // 短清屏没有展示锚点；清掉旧请求，偏移重排时也不能滚向已收起的空白行。
            setScrollRequest(nil)
        }
    }

    @discardableResult
    func requestScroll(to lineId: UUID, prefersWaitingSlot: Bool = true) -> Bool {
        guard browseMode == .follow, !isAutoScrollSuspended, !isTransitioning,
              scrollableLineIds.contains(lineId) else { return false }
        setScrollRequest(ScrollAnchorRequest(
            requestId: UUID(),
            lineId: lineId,
            prefersWaitingSlot: prefersWaitingSlot
        ))
        return true
    }

    func scrollAnchor(for display: PlaybackLyricsDisplay) -> UUID? {
        if let waiting = display.waitingInterval, waiting.shouldShowIndicator {
            return waiting.anchorLineId ?? waiting.nextLineId
        }
        return preferredPrimaryLineId(in: display.currentLineIds)
    }

    func resetLivePresentation(clearOverride: Bool) {
        cancelLivePresentation()
        lastAppliedScrollTarget = nil
        if clearOverride { clearLivePresentationOverride() }
    }

    /// 同步系统「减少动态效果」设置；开启时关闭提前预滚（`scrollLookaheadMs = 0`），
    /// 仍保留精确边界切行与唱完后短换气推进。
    func setReduceMotion(_ reduceMotion: Bool) {
        guard reduceMotionEnabled != reduceMotion else { return }
        reduceMotionEnabled = reduceMotion
        if livePlaybackState != nil {
            refreshLivePresentation()
        }
    }

    func syncDisplayedFallbackFromSyncDisplay() {
        updateLiveDisplayedState(
            lineIds: syncDisplay.currentLineIds,
            waitingInterval: syncDisplay.waitingInterval,
            hasOverride: false
        )
    }

    func clearLivePresentationOverride() {
        syncDisplayedFallbackFromSyncDisplay()
    }

    func cancelLivePresentation() {
        livePresentationGeneration &+= 1
        livePresentationTask?.cancel()
        livePresentationTask = nil
    }

    /// 刷新主歌词面板的实时呈现状态，并在需要时挂起单个精确边界调度任务。
    func refreshLivePresentation(
        allowLookahead: Bool = true,
        forceReanchor: Bool = false,
        useAuthoritativePosition: Bool = false
    ) {
        guard let livePlaybackState else { return }
        cancelLivePresentation()
        guard !isTransitioning else {
            lastAppliedScrollTarget = nil
            return
        }
        guard case .ready = state, let coordinator else {
            clearLivePresentationOverride()
            lastAppliedScrollTarget = nil
            return
        }

        let live = livePlaybackState()
        guard live.trackKey == displayedTrackKey, live.trackEpoch == displayedTrackEpoch else {
            clearLivePresentationOverride()
            lastAppliedScrollTarget = nil
            return
        }

        let canUseInterpolated = !useAuthoritativePosition
            && live.isPlaying
            && !live.isPendingSeek
            && !live.estimate.isStale
            && live.estimate.positionMs != nil
        let playbackMs: Int64? = canUseInterpolated
            ? live.estimate.positionMs
            : live.authoritativePositionMs
        let lookaheadMs: Int64 = (
            canUseInterpolated
            && allowLookahead
            && !reduceMotionEnabled
            && browseMode == .follow
            && !isAutoScrollSuspended
        ) ? LyricsTimelineIndex.defaultScrollLookaheadMs : 0

        guard let presentation = coordinator.scrollPresentation(
            atPlaybackMs: playbackMs,
            durationMs: live.durationMs,
            scrollLookaheadMs: lookaheadMs,
            advanceShortGapToNext: true
        ) else {
            clearLivePresentationOverride()
            lastAppliedScrollTarget = nil
            return
        }

        let nextLineIds: [UUID]?
        if case let .current(lines) = presentation.query {
            nextLineIds = lines.map(\.id)
        } else {
            nextLineIds = nil
        }
        updateLiveDisplayedState(
            lineIds: nextLineIds,
            waitingInterval: presentation.waitingInterval,
            hasOverride: true
        )
        applyLiveScrollTarget(from: presentation, forceReanchor: forceReanchor)
        scheduleNextLiveBoundaryIfNeeded(
            presentation: presentation,
            live: live,
            queryPositionMs: playbackMs
        )
    }

    private func applyLiveScrollTarget(
        from presentation: LyricsScrollPresentation,
        forceReanchor: Bool
    ) {
        guard browseMode == .follow, !isAutoScrollSuspended else { return }
        let target = presentation.scrollAnchorLineId.map {
            ScrollTarget(lineId: $0, prefersWaitingSlot: presentation.prefersWaitingSlot)
        }
        if let target {
            guard forceReanchor || target != lastAppliedScrollTarget else { return }
            if requestScroll(to: target.lineId, prefersWaitingSlot: target.prefersWaitingSlot) {
                lastAppliedScrollTarget = target
            }
        } else if forceReanchor || lastAppliedScrollTarget != nil || scrollRequest != nil {
            lastAppliedScrollTarget = nil
            setScrollRequest(nil)
        }
    }

    private func scheduleNextLiveBoundaryIfNeeded(
        presentation: LyricsScrollPresentation,
        live: LivePlaybackState,
        queryPositionMs: Int64?
    ) {
        guard live.isPlaying,
              !live.isPendingSeek,
              !live.estimate.isStale,
              !visibleAreas.isEmpty,
              !isAutoScrollSuspended,
              browseMode == .follow,
              let currentClockMs = queryPositionMs else {
            return
        }

        let wakeTarget: (ms: Int64, isKaraokePreWake: Bool)?
        if let upcomingStartMs = presentation.upcomingActiveStartMs,
           upcomingStartMs - currentClockMs > Self.karaokePreWakeLeadMs {
            wakeTarget = (upcomingStartMs - Self.karaokePreWakeLeadMs, true)
        } else if let nextTransitionMs = presentation.nextTransitionMs {
            wakeTarget = (nextTransitionMs, false)
        } else {
            wakeTarget = nil
        }
        guard let wakeTarget else { return }

        let rawWaitMs = (wakeTarget.ms - currentClockMs) + max(0, live.estimate.outputLatencyHoldMs)
        let clampedWaitMs = min(
            max(rawWaitMs, Self.minimumLiveScheduleDelayMs),
            Self.maximumLiveScheduleDelayMs
        )
        let shouldWakeKaraoke = wakeTarget.isKaraokePreWake && rawWaitMs <= Self.maximumLiveScheduleDelayMs
        livePresentationGeneration &+= 1
        let generation = livePresentationGeneration
        livePresentationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(clampedWaitMs))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.livePresentationGeneration == generation else { return }
            if shouldWakeKaraoke {
                self.bumpKaraokeWakeCount()
            }
            self.refreshLivePresentation()
        }
    }
}
