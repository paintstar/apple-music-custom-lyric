import AppKit
import ShinLyricsEngine

/// `LyricsTextLayout` 的主歌词逐字扫词叠加计算、整句回落、活跃帧判定与局部脏矩形外扩扩展。
@MainActor
extension LyricsTextLayout {
    /// 离开活跃集合后正在平滑回落的逐字行：冻结退场时刻的词段进度与视觉位置，
    /// 回落起点在下一次叠加层计算时按注入的单调时钟落定（便于离屏检查确定性复现）。
    struct KaraokeRelease {
        let overlay: LyricsFocusLayoutManager.KaraokeOverlay
        let fadesDuringScroll: Bool
        var startMonotonicMs: Int64?
    }

    static func karaokeUnplayedOpacity(isBackground: Bool) -> Double {
        isBackground ? 0.40 : 0.50
    }

    /// 邻行不亮于未唱字，避免和声或主唱换句时先暗再亮。
    static func karaokeInactiveOpacity(distance: Int) -> Double {
        if distance <= 0 { return karaokeUnplayedOpacity(isBackground: false) }
        return max(0.26, 0.40 - 0.04 * Double(distance - 1))
    }

    static func karaokePlayedColor(isBackground: Bool) -> NSColor {
        NSColor.white.withAlphaComponent(isBackground ? 0.86 : 1.0)
    }

    /// 换句起步时先淡去亮色，字形仍按原来的较长包络缓慢落回，避免屏幕上同时亮着两句。
    private static func scrollReleaseColor(_ color: NSColor, elapsedMs: Double) -> NSColor {
        let fadeDurationMs = 100.0
        let progress = KaraokeWaveEnvelope.easeOutCubic(elapsedMs / fadeDurationMs)
        let resting = karaokeInactiveOpacity(distance: 1)
        return color.withAlphaComponent(color.alphaComponent + (resting - color.alphaComponent) * progress)
    }

    /// 当前活跃且含逐字时间轴的非空行 ID（按文档行序稳定排列）。
    var activeWordTimedLineIds: [UUID] {
        activeIds
            .compactMap { rowIndices[$0] }
            .sorted()
            .compactMap { index in
                let row = rows[index]
                guard !row.isBlank, row.hasWordSpans, row.originalRange.length > 0 else { return nil }
                return row.id
            }
    }

    /// 是否仍有离开活跃集合的逐字行在回落。
    var hasPendingKaraokeReleases: Bool { !karaokeReleases.isEmpty }

    func activeClozeHiddenRanges(for row: Row) -> [NSRange] {
        guard clozeEnabled, row.id != hoveredId, let ranges = clozeRangesByLine[row.id] else {
            return []
        }
        return ranges.filter { NSMaxRange($0) <= storage.length }
    }

    /// 判断当前叠加层在 `visualMs` 时刻是否仍有扫词、上浮、强调起落或整句回落需要高刷帧。
    /// 全部词唱完、上浮到位、强调回落且无退场行时返回 `false`，允许立即停止 `CADisplayLink` 省电。
    func hasActiveOrUpcomingKaraokeWave(atVisualMs visualMs: Double) -> Bool {
        if hasPendingKaraokeReleases { return true }
        return manager.karaokeOverlays.contains { overlay in
            !overlay.reduceMotion
                && KaraokeWaveEnvelope.needsFrameDriver(
                    wordProgresses: overlay.wordProgresses,
                    atVisualMs: visualMs
                )
        }
    }

    /// 计算最新逐字叠加层；仅当视觉结果变化时更新 `manager.karaokeOverlays` 并返回受影响行外扩局部脏矩形。
    @discardableResult
    func updateKaraokeOverlays(
        enabled: Bool,
        visualPositionMs: Double?,
        reduceMotion: Bool,
        nowMonotonicMs: Int64 = AppModel.monotonicNowMs(),
        wordProgressesForLine: ((UUID, Int64) -> [LyricsWordProgress]?)?
    ) -> CGRect? {
        let newOverlays = buildKaraokeOverlays(
            enabled: enabled,
            visualPositionMs: visualPositionMs,
            reduceMotion: reduceMotion,
            nowMonotonicMs: nowMonotonicMs,
            wordProgressesForLine: wordProgressesForLine
        )
        hasKaraokeProgressData = newOverlays.contains { $0.releaseFactor >= 1 }
        let previous = manager.karaokeOverlays
        let dirty = dirtyRect(from: previous, to: newOverlays)
        manager.karaokeOverlays = newOverlays
        return dirty
    }

    @discardableResult
    func clearKaraokeOverlays() -> CGRect? {
        updateKaraokeOverlays(
            enabled: false,
            visualPositionMs: nil,
            reduceMotion: false,
            wordProgressesForLine: nil
        )
    }

    /// 悬停行变化导致 Cloze 揭晓/遮盖切换时，同步刷新逐字叠加层的隐藏区间。
    func refreshKaraokeClozeOverlays() {
        guard !manager.karaokeOverlays.isEmpty else { return }
        let previous = manager.karaokeOverlays
        let updated = previous.map { overlay -> LyricsFocusLayoutManager.KaraokeOverlay in
            guard let row = rowForOriginalRange(overlay.originalRange) else { return overlay }
            let clozeHidden = activeClozeHiddenRanges(for: row)
            guard clozeHidden != overlay.clozeHiddenRanges else { return overlay }
            return overlay.with(clozeHiddenRanges: clozeHidden)
        }
        guard updated != previous else { return }
        manager.karaokeOverlays = updated
        if let dirty = dirtyRect(from: previous, to: updated) {
            textView.setNeedsDisplay(dirty)
        }
    }

    /// 逐字行离开当前组时：完唱行以完唱亮度起算底色淡出，并冻结叠加层进入整句回落，
    /// 上浮、已唱色与光晕在 `KaraokeWaveEnvelope.releaseDurationMs` 内平滑收回，不瞬间跳回。
    func seedExitingKaraokeMotions(for exitingIds: Set<UUID>, fadesDuringScroll: Bool) {
        guard !exitingIds.isEmpty, !manager.karaokeOverlays.isEmpty else { return }
        var overlayByRange: [NSRange: LyricsFocusLayoutManager.KaraokeOverlay] = [:]
        for overlay in manager.karaokeOverlays { overlayByRange[overlay.originalRange] = overlay }
        for id in exitingIds {
            guard let index = rowIndices[id] else { continue }
            let row = rows[index]
            guard row.hasWordSpans, let overlay = overlayByRange[row.originalRange] else { continue }
            var createdRelease = false
            if !overlay.reduceMotion, overlay.releaseFactor >= 1, Self.hasVisibleKaraokeState(overlay) {
                karaokeReleases[row.originalRange] = KaraokeRelease(
                    overlay: overlay, fadesDuringScroll: fadesDuringScroll, startMonotonicMs: nil
                )
                createdRelease = true
            }
            // 已创建单通道 karaokeRelease 时由其按词区分已唱/未唱回落，不覆盖底色以免未唱尾词闪白。
            guard !createdRelease,
                  let lastWord = overlay.wordProgresses.last,
                  var motion = emphasisMotions[index] else { continue }
            let lastProgress = overlay.visualPositionMs.map {
                KaraokeWaveEnvelope.smoothProgress(for: lastWord, atVisualMs: $0)
            } ?? lastWord.progress
            guard lastProgress >= 0.5 else { continue }
            let visualPlayed = row.isBackground ? 0.86 : 1.0
            if motion.original.position < visualPlayed {
                motion.original = LyricsScalarMotion(position: visualPlayed)
                emphasisMotions[index] = motion
            }
        }
    }

    private static func hasVisibleKaraokeState(_ overlay: LyricsFocusLayoutManager.KaraokeOverlay) -> Bool {
        let visualMs = overlay.visualPositionMs ?? KaraokeWaveEnvelope.equivalentVisualMs(for: overlay.wordProgresses)
        return overlay.wordProgresses.contains { word in
            visualMs >= Double(word.effectiveStartMs) - KaraokeWaveEnvelope.liftLeadMs
        }
    }

    private func buildKaraokeOverlays(
        enabled: Bool,
        visualPositionMs: Double?,
        reduceMotion: Bool,
        nowMonotonicMs: Int64,
        wordProgressesForLine: ((UUID, Int64) -> [LyricsWordProgress]?)?
    ) -> [LyricsFocusLayoutManager.KaraokeOverlay] {
        guard enabled,
              !textView.hasTextSelection,
              let visualPositionMs, visualPositionMs.isFinite,
              let wordProgressesForLine,
              storage.length > 0 else {
            karaokeReleases = [:]
            return []
        }
        let queryPositionMs = Int64(visualPositionMs.rounded())
        let sortedIndices = activeIds.compactMap { rowIndices[$0] }.sorted()
        if karaokePreviewId != nil, karaokePreviewStartMs == nil { karaokePreviewStartMs = nowMonotonicMs }
        var overlays: [LyricsFocusLayoutManager.KaraokeOverlay] = []
        for index in sortedIndices {
            let row = rows[index]
            guard !row.isBlank,
                  row.hasWordSpans,
                  row.originalRange.length > 0,
                  NSMaxRange(row.originalRange) <= storage.length,
                  let progresses = wordProgressesForLine(row.id, queryPositionMs),
                  !progresses.isEmpty else {
                continue
            }
            karaokeReleases[row.originalRange] = nil
            var playedColor = Self.karaokePlayedColor(isBackground: row.isBackground)
            // 预滚可能早于尾音结束。两个条件都满足后才淡出，仍在唱的主句与和声保持原扫词。
            if let previewStart = karaokePreviewStartMs, !row.isBackground,
               let end = progresses.lazy.map(\.effectiveEndMs).max(), visualPositionMs >= Double(end) {
                let elapsed = min(Double(nowMonotonicMs - previewStart), visualPositionMs - Double(end))
                playedColor = Self.scrollReleaseColor(playedColor, elapsedMs: elapsed)
            }
            overlays.append(LyricsFocusLayoutManager.KaraokeOverlay(
                originalRange: row.originalRange,
                wordProgresses: progresses,
                playedColor: playedColor,
                clozeHiddenRanges: activeClozeHiddenRanges(for: row),
                reduceMotion: reduceMotion,
                visualPositionMs: visualPositionMs,
                isBackground: row.isBackground
            ))
        }
        overlays.append(contentsOf: releasingOverlays(reduceMotion: reduceMotion, nowMonotonicMs: nowMonotonicMs))
        return overlays
    }

    /// 推进整句回落：回落起点在首次计算时落定，系数收敛到 0 后移除，恢复为原生底色绘制。
    private func releasingOverlays(reduceMotion: Bool, nowMonotonicMs: Int64) -> [LyricsFocusLayoutManager.KaraokeOverlay] {
        guard !reduceMotion else {
            karaokeReleases = [:]
            return []
        }
        var result: [LyricsFocusLayoutManager.KaraokeOverlay] = []
        for range in karaokeReleases.keys.sorted(by: { $0.location < $1.location }) {
            guard var release = karaokeReleases[range],
                  let row = rowForOriginalRange(range), !activeIds.contains(row.id),
                  NSMaxRange(range) <= storage.length else {
                karaokeReleases[range] = nil
                continue
            }
            let start = release.startMonotonicMs ?? nowMonotonicMs
            release.startMonotonicMs = start
            let elapsedMs = Double(max(0, nowMonotonicMs - start))
            let factor = KaraokeWaveEnvelope.releaseFactor(elapsedMs: elapsedMs)
            guard factor > 0.001 else {
                karaokeReleases[range] = nil
                continue
            }
            karaokeReleases[range] = release
            result.append(release.overlay.with(
                clozeHiddenRanges: activeClozeHiddenRanges(for: row),
                releaseFactor: factor,
                playedColor: release.fadesDuringScroll
                    ? Self.scrollReleaseColor(release.overlay.playedColor, elapsedMs: elapsedMs) : nil
            ))
        }
        return result
    }

    /// 计算单条原文逐字行在 `textView` 坐标系下的非对称安全脏矩形：
    /// 向上与水平充分容纳长音拱形波峰、微膨胀、水平微张与柔白光晕，并在开启景深模糊时避开上下相邻非活跃模糊行卷积带。
    func karaokeDirtyRect(forOriginalRange range: NSRange) -> CGRect? {
        guard let frame = frameForOriginalRange(range), !frame.isEmpty else { return nil }
        let rowIndex = rowIndexForOriginalRange(range)
        let isBackground = rowIndex.map { rows[$0].isBackground } ?? false
        let fontSize = resolvedFontSize(for: range)
        let motionExtent = ceil(KaraokeWaveEnvelope.maximumMotionExtent(fontSize: fontSize, isBackground: isBackground))
        let padX = min(34, max(24, motionExtent + 2))
        let padTop = min(32, max(16, motionExtent))
        let glowBlur = KaraokeWaveEnvelope.glowBlur(
            fontSize: fontSize, glow: KaraokeWaveEnvelope.emphasisMaxGlow, isBackground: isBackground
        )
        let padBottom = min(14, max(8, ceil(fontSize * 0.04 + glowBlur * 1.1)))

        var minY = frame.minY - padTop
        var maxY = frame.maxY + padBottom
        if focusesPlayback, manager.blurRadius > 0, let index = rowIndex {
            let nearBlurPad = ceil(manager.blurRadius * CGFloat(LyricsFocusDepthStyle.nearBlurScale))
            let row = rows[index]
            if row.pronunciationRange == nil, row.translationRange == nil,
               let nextIndex = adjacentNonBlankRowIndex(from: index, step: 1),
               isInactiveBlurredRow(rows[nextIndex]) {
                let nextBlurTop = rows[nextIndex].frame.minY - nearBlurPad - 1
                maxY = max(frame.maxY + 4, min(maxY, nextBlurTop))
            }
            if let prevIndex = adjacentNonBlankRowIndex(from: index, step: -1),
               isInactiveBlurredRow(rows[prevIndex]) {
                let prevRow = rows[prevIndex]
                let prevBottom = prevRow.interactionFrame.isEmpty ? prevRow.frame.maxY : prevRow.interactionFrame.maxY
                let prevBlurBottom = prevBottom + nearBlurPad + 1
                let minRequiredTop = frame.minY - ceil(
                    KaraokeWaveEnvelope.peakLiftAmplitude(fontSize: fontSize, emphasized: true, isBackground: isBackground) + 4
                )
                minY = min(minRequiredTop, max(minY, prevBlurBottom))
            }
        }
        let localRect = CGRect(
            x: frame.minX - padX,
            y: minY,
            width: frame.width + padX * 2,
            height: max(0, maxY - minY)
        )
        let origin = textView.textContainerOrigin
        return localRect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func dirtyRect(
        from previous: [LyricsFocusLayoutManager.KaraokeOverlay],
        to next: [LyricsFocusLayoutManager.KaraokeOverlay]
    ) -> CGRect? {
        var previousByRange: [NSRange: LyricsFocusLayoutManager.KaraokeOverlay] = [:]
        for overlay in previous { previousByRange[overlay.originalRange] = overlay }
        var nextByRange: [NSRange: LyricsFocusLayoutManager.KaraokeOverlay] = [:]
        for overlay in next { nextByRange[overlay.originalRange] = overlay }

        let allRanges = Set(previousByRange.keys).union(nextByRange.keys)
        var dirty = CGRect.null
        for range in allRanges where !Self.overlaysVisuallyEqual(previousByRange[range], nextByRange[range]) {
            if let rowDirty = karaokeDirtyRect(forOriginalRange: range), !rowDirty.isEmpty {
                dirty = dirty.union(rowDirty)
            }
        }
        guard !dirty.isNull, !dirty.isEmpty else { return nil }
        return dirty
    }

    private static func overlaysVisuallyEqual(
        _ lhs: LyricsFocusLayoutManager.KaraokeOverlay?,
        _ rhs: LyricsFocusLayoutManager.KaraokeOverlay?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            guard left.originalRange == right.originalRange,
                  left.wordProgresses == right.wordProgresses,
                  left.playedColor == right.playedColor,
                  left.clozeHiddenRanges == right.clozeHiddenRanges,
                  left.reduceMotion == right.reduceMotion,
                  left.releaseFactor == right.releaseFactor,
                  left.isBackground == right.isBackground else {
                return false
            }
            if left.visualPositionMs == right.visualPositionMs || left.reduceMotion {
                return true
            }
            let leftActive = left.visualPositionMs.map {
                KaraokeWaveEnvelope.isAnimating(wordProgresses: left.wordProgresses, atVisualMs: $0)
            } ?? false
            let rightActive = right.visualPositionMs.map {
                KaraokeWaveEnvelope.isAnimating(wordProgresses: right.wordProgresses, atVisualMs: $0)
            } ?? false
            return !leftActive && !rightActive
        default:
            return false
        }
    }

    private func isInactiveBlurredRow(_ row: Row) -> Bool {
        !row.isBlank && row.originalRange.length > 0
            && !activeIds.contains(row.id)
            && karaokeReleases[row.originalRange] == nil
    }

    private func adjacentNonBlankRowIndex(from index: Int, step: Int) -> Int? {
        var cursor = index + step
        while cursor >= 0, cursor < rows.count {
            let candidate = rows[cursor]
            if !candidate.isBlank, candidate.originalRange.length > 0 {
                return cursor
            }
            cursor += step
        }
        return nil
    }

    private func resolvedFontSize(for range: NSRange) -> CGFloat {
        guard range.location != NSNotFound, range.location < storage.length,
              let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else {
            return 30
        }
        return max(1, font.pointSize)
    }

    private func rowIndexForOriginalRange(_ range: NSRange) -> Int? {
        guard range.length > 0, !rows.isEmpty else { return nil }
        var lower = 0
        var upper = rows.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if rows[middle].originalRange.location < range.location {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        while lower < rows.count, rows[lower].originalRange.location == range.location {
            if rows[lower].originalRange == range { return lower }
            lower += 1
        }
        return nil
    }

    private func rowForOriginalRange(_ range: NSRange) -> Row? {
        rowIndexForOriginalRange(range).map { rows[$0] }
    }

    private func frameForOriginalRange(_ range: NSRange) -> NSRect? {
        if let row = rowForOriginalRange(range) {
            return row.frame
        }
        guard range.length > 0, NSMaxRange(range) <= storage.length else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        return manager.boundingRect(forGlyphRange: glyphs, in: container)
    }
}
