import AppKit
import ShinAppServices
import ShinLyricsEngine

/// `LyricsScrollView` 的主歌词逐字扫词驱动、展示层平滑时钟（`KaraokeSmoothClock`）、
/// 短暂陈旧冻结、局部重绘与选区保护扩展。
@MainActor
extension LyricsScrollView {
    func bindKaraokeCursorGuard(_ sharedGuard: FloatingKaraokeCursorGuard?) {
        let nextGuard = sharedGuard ?? fallbackKaraokeCursorGuard
        if let previous = boundKaraokeCursorGuard, previous !== nextGuard {
            previous.setDriverActive(karaokeDriverId, active: false)
        }
        boundKaraokeCursorGuard = nextGuard
    }

    func releaseAllKaraokeCursorGuards() {
        let current = karaokeCursorGuard
        current.setDriverActive(karaokeDriverId, active: false)
        if let bound = boundKaraokeCursorGuard, bound !== current {
            bound.setDriverActive(karaokeDriverId, active: false)
        }
        fallbackKaraokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
        boundKaraokeCursorGuard = nil
    }

    /// 复用 `CADisplayLink`（60/120Hz）与 `KaraokeSmoothClock` 刷新逐字扫词叠加层；
    /// 仅对受影响行做局部 `setNeedsDisplay(dirtyRect)`，扫词、上浮、强调与整句回落全部静止后自动停帧省电。
    func updateKaraokeHighlights() {
        guard let value = configuration,
              value.karaokeHighlightEnabled,
              !textLayout.textView.hasTextSelection else {
            karaokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
            clearKaraokeOverlaysAndInvalidate()
            karaokeNeedsFrames = false
            stopDisplayLinkIfIdle()
            return
        }

        let activeWordLineIds = textLayout.activeWordTimedLineIds
        // 无活跃逐字行但仍有退场行在回落时继续驱动，保证句末清屏或接无逐字行时也平滑收回。
        guard !activeWordLineIds.isEmpty || textLayout.hasPendingKaraokeReleases else {
            karaokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
            clearKaraokeOverlaysAndInvalidate()
            karaokeNeedsFrames = false
            stopDisplayLinkIfIdle()
            return
        }

        let preciseNowMs = AppModel.preciseMonotonicNowMs()
        let nowMs = Int64(preciseNowMs)
        let isContinuousPlaying = value.karaokeIsPlaying && !value.reduceMotion
        let (estimate, isTransientStale) = resolveKaraokeEstimate(
            for: value,
            isContinuousPlaying: isContinuousPlaying
        )
        let resolvedTrackKey = value.canonicalTrackKey.isEmpty ? value.interactionIdentity : value.canonicalTrackKey
        let smoothContext = KaraokeSmoothClock.Context(
            isPlaying: isContinuousPlaying,
            trackEpoch: value.trackEpoch,
            trackKey: resolvedTrackKey,
            documentId: value.document.id,
            userDelayMs: value.userDelayMs
        )

        // 播放期间短暂 estimate.isStale 时冻结在最后有效视觉位置，不清空闪白/闪暗。
        let visualPositionMs = karaokeCursorGuard.step(
            estimate: estimate,
            preciseNowMonotonicMs: preciseNowMs,
            context: smoothContext,
            allowStaleFreeze: value.karaokeIsPlaying
        )

        guard let visualPositionMs else {
            clearKaraokeOverlaysAndInvalidate()
            karaokeNeedsFrames = false
            karaokeCursorGuard.setDriverActive(karaokeDriverId, active: false, allowStaleFreeze: isTransientStale)
            stopDisplayLinkIfIdle(resetClockIfStopped: !isTransientStale)
            return
        }

        if let dirtyRect = textLayout.updateKaraokeOverlays(
            enabled: true,
            visualPositionMs: visualPositionMs,
            reduceMotion: value.reduceMotion,
            nowMonotonicMs: nowMs,
            wordProgressesForLine: value.wordProgressesForLine
        ) {
            textLayout.textView.setNeedsDisplay(dirtyRect)
        }

        let isWindowVisible = window?.isVisible == true && window?.occlusionState.contains(.visible) == true
        let hasWaveWork = isContinuousPlaying
            && !isTransientStale
            && textLayout.hasKaraokeProgressData
            && textLayout.hasActiveOrUpcomingKaraokeWave(atVisualMs: visualPositionMs)
        // 整句回落按单调时钟推进，暂停或无逐字活跃行时也须把回落播完。
        karaokeNeedsFrames = isWindowVisible && (hasWaveWork || textLayout.hasPendingKaraokeReleases)
        karaokeCursorGuard.setDriverActive(
            karaokeDriverId,
            active: isWindowVisible && hasWaveWork,
            allowStaleFreeze: isTransientStale
        )
        if !karaokeNeedsFrames {
            stopDisplayLinkIfIdle(resetClockIfStopped: !isTransientStale)
        }
    }

    /// 拖选文字立刻恢复均匀全亮并暂停逐字扫词；取消选区立刻恢复逐字高亮与按需帧驱动。
    func handleTextSelectionPresenceChanged() {
        guard !isConfiguring, !needsTextLayout else { return }
        if textLayout.textView.hasTextSelection {
            clearRowCascade()
        }
        if let configuration {
            _ = applyFocusAndHighlight(configuration, didRebuild: false, interactionChanged: false)
        }
        updateKaraokeHighlights()
        textLayout.refreshEmphasisForSelectionChange()
        ensureDisplayLink()
    }

    func rebuildDocumentIfNeeded(_ value: NativeLyricsScrollView) -> Bool {
        let key = "\(value.document.id):\(value.document.revision):\(value.showTranslations):\(value.showPronunciations)"
            + ":\(value.typography.lineSize):\(value.typography.pronunciationSize)"
            + ":\(value.typography.translationSize):\(value.userDelayMs)"
        guard key != contentKey else { return false }
        cancelAnimation()
        karaokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
        contentKey = key
        textLayout.textView.clearInteraction()
        clearActiveSelectionOnRebuild()
        accessibilityRows.removeAll()
        textLayout.rebuild(
            document: value.document,
            typography: value.typography,
            showTranslations: value.showTranslations,
            showPronunciations: value.showPronunciations,
            userDelayMs: value.userDelayMs
        )
        needsTextLayout = true
        targetLineId = nil
        targetPrefersWaitingSlot = true
        lastRequestId = nil
        return true
    }

    func clearSelectionIfRequested(token: Int) -> Bool {
        guard token != lastClearSelectionToken else { return false }
        lastClearSelectionToken = token
        let hadSelection = textLayout.textView.hasTextSelection
        textLayout.textView.setSelectedRange(NSRange(location: 0, length: 0))
        hasActiveWordSelection = false
        return hadSelection
    }

    func applyFocusAndHighlight(
        _ value: NativeLyricsScrollView,
        didRebuild: Bool,
        interactionChanged: Bool
    ) -> Bool {
        textLayout.karaokeHighlightEnabled = value.karaokeHighlightEnabled
        textLayout.manager.blurRadius = value.focusBlurRadius
        let focusesPlayback = value.focusesPlayback && textLayout.manager.blurRadius > 0
            && value.followsPlayback && value.waitingInterval?.shouldShowIndicator != true
        let animatesFocus = textLayout.focusesPlayback && focusesPlayback && !value.reduceMotion
            && !didRebuild && !interactionChanged && jump?.positioned != false
            && window?.occlusionState.contains(.visible) == true && !textLayout.textView.hasTextSelection
        textLayout.focusesPlayback = focusesPlayback
        let focusDistance = animatesFocus ? contentSize.height * LyricsMotionStyle.jumpViewportFraction : nil
        // 预滚和实际起唱可能相隔数百毫秒。即使关闭模糊，也要让下一句提前进入未唱底色。
        let followsKaraoke = value.followsPlayback && value.karaokeIsPlaying && value.karaokeHighlightEnabled
            && !value.reduceMotion && !textLayout.textView.hasTextSelection
        return textLayout.highlight(
            lineIds: value.currentLineIds, focusDistance: focusDistance,
            karaokeScrollAnchor: followsKaraoke ? value.request?.lineId : nil
        )
    }

    private func resolveKaraokeEstimate(
        for value: NativeLyricsScrollView,
        isContinuousPlaying: Bool
    ) -> (PlaybackEstimate, Bool) {
        if let estimateProvider = value.karaokeEstimate {
            let estimate = estimateProvider()
            return (estimate, estimate.isStale && value.karaokeIsPlaying)
        }
        let rawPositionMs = value.karaokePosition?()
        let isTransientStale = rawPositionMs == nil && value.karaokeIsPlaying
        if let rawPositionMs {
            return (
                PlaybackEstimate(positionMs: rawPositionMs, isExtrapolated: isContinuousPlaying, isStale: false),
                false
            )
        }
        if isTransientStale {
            return (PlaybackEstimate(positionMs: nil, isExtrapolated: false, isStale: true), true)
        }
        return (.none, false)
    }

    private func clearKaraokeOverlaysAndInvalidate() {
        if let dirtyRect = textLayout.clearKaraokeOverlays() {
            textLayout.textView.setNeedsDisplay(dirtyRect)
        }
    }

    private func stopDisplayLinkIfIdle(resetClockIfStopped: Bool = true) {
        guard !isScrollAnimating, !textLayout.hasActiveEmphasis,
              !waitingNeedsFrames, !karaokeNeedsFrames else { return }
        let wasRunning = hasActiveDisplayLink
        stopDisplayLink()
        // 空闲真正停帧后释放本窗驱动计数：当全部窗口均停帧且非短暂 isStale 冻结时自动清空平滑时钟锚点，
        // 避免停帧 >100ms 触发截断滞后；另一窗口仍在驱动时绝不误复位。
        if wasRunning {
            karaokeCursorGuard.setDriverActive(
                karaokeDriverId,
                active: false,
                allowStaleFreeze: !resetClockIfStopped
            )
        }
    }
}
