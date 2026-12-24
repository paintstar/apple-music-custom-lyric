import AppKit
import ShinLyricsEngine

/// `LyricsTextLayout` 的主歌词逐字扫词叠加计算、整句回落、活跃帧判定与局部脏矩形外扩扩展。
@MainActor
extension LyricsTextLayout {
    /// 离开活跃集合后正在平滑回落的逐字行：冻结退场时刻的词段进度与视觉位置，
    /// 回落起点在下一次叠加层计算时按注入的单调时钟落定（便于离屏检查确定性复现）。
    struct KaraokeRelease {
        let overlay: LyricsFocusLayoutManager.KaraokeOverlay
        var startMonotonicMs: Int64?
    }

    /// 主歌词逐字脏矩形水平/垂直外扩（点）：容纳 1.08em 宽柔边、约 0.088em 波峰上浮、1.038x 微膨胀与前沿追光；
    /// 垂直外扩小于背景和声段后间距减去最大模糊半径的余量，不触及相邻模糊行的 vImage 卷积。
    private static let karaokeDirtyInsetX: CGFloat = -24
    private static let karaokeDirtyInsetY: CGFloat = -16

    static func karaokeUnplayedOpacity(isBackground: Bool) -> Double {
        isBackground ? 0.30 : 0.36
    }

    static func karaokePlayedColor(isBackground: Bool) -> NSColor {
        NSColor.white.withAlphaComponent(isBackground ? 0.86 : 1.0)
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
        let hasData = newOverlays.contains { $0.releaseFactor >= 1 }
        if hasKaraokeProgressData != hasData {
            hasKaraokeProgressData = hasData
            if activeIds.contains(where: { id in rowIndices[id].map { rows[$0].hasWordSpans } == true }) {
                refreshEmphasis()
            }
        }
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
    func seedExitingKaraokeMotions(for exitingIds: Set<UUID>) {
        guard !exitingIds.isEmpty, !manager.karaokeOverlays.isEmpty else { return }
        var overlayByRange: [NSRange: LyricsFocusLayoutManager.KaraokeOverlay] = [:]
        for overlay in manager.karaokeOverlays { overlayByRange[overlay.originalRange] = overlay }
        for id in exitingIds {
            guard let index = rowIndices[id] else { continue }
            let row = rows[index]
            guard row.hasWordSpans, let overlay = overlayByRange[row.originalRange] else { continue }
            if !overlay.reduceMotion, overlay.releaseFactor >= 1, Self.hasVisibleKaraokeState(overlay) {
                karaokeReleases[row.originalRange] = KaraokeRelease(overlay: overlay, startMonotonicMs: nil)
            }
            guard let lastWord = overlay.wordProgresses.last,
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
            overlays.append(LyricsFocusLayoutManager.KaraokeOverlay(
                originalRange: row.originalRange,
                wordProgresses: progresses,
                playedColor: Self.karaokePlayedColor(isBackground: row.isBackground),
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
            let factor = KaraokeWaveEnvelope.releaseFactor(elapsedMs: Double(max(0, nowMonotonicMs - start)))
            guard factor > 0.001 else {
                karaokeReleases[range] = nil
                continue
            }
            karaokeReleases[range] = release
            result.append(release.overlay.with(
                clozeHiddenRanges: activeClozeHiddenRanges(for: row),
                releaseFactor: factor
            ))
        }
        return result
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
        let origin = textView.textContainerOrigin
        for range in allRanges where !Self.overlaysVisuallyEqual(previousByRange[range], nextByRange[range]) {
            if let frame = frameForOriginalRange(range), !frame.isEmpty {
                dirty = dirty.union(frame.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        guard !dirty.isNull, !dirty.isEmpty else { return nil }
        return dirty.insetBy(dx: Self.karaokeDirtyInsetX, dy: Self.karaokeDirtyInsetY)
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

    private func rowForOriginalRange(_ range: NSRange) -> Row? {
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
            if rows[lower].originalRange == range { return rows[lower] }
            lower += 1
        }
        return nil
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
