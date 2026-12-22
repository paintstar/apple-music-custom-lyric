import AppKit
import ShinLyricsEngine

/// `LyricsFocusLayoutManager` 的逐字扫词渲染扩展：
/// - 统一服务于 `blurRadius == 0`、`focusedRanges == nil`、焦点锐利行与 `sharpness < 1` 过渡离屏位图；
/// - 底色与已唱色在相同的逐词上浮坐标系下绘制，前沿带每个物理行至多一个透明层，严格零重影；
/// - 严格保护 Cloze 盲听隐藏词段为 `.clear`（无底色、无高亮、无光晕、无上浮），绘制后完整恢复临时 `.foregroundColor`；
/// - 绝不改动 `NSTextStorage` 内容或破坏生词青色下划线与选区。
@MainActor
extension LyricsFocusLayoutManager {
    private struct OverlayGlyphMatch {
        let overlay: KaraokeOverlay
        let baseRange: NSRange
        let clippedGlyphs: NSRange
    }

    func drawGlyphsWithKaraoke(_ glyphs: NSRange, at origin: NSPoint, context: CGContext) {
        guard glyphs.length > 0 else { return }
        guard !karaokeOverlays.isEmpty,
              !hasActiveTextSelection,
              let storage = textStorage, storage.length > 0,
              let container = firstTextView?.textContainer ?? textContainers.first else {
            drawBaseGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }

        let storageBounds = NSRange(location: 0, length: storage.length)
        var matches: [OverlayGlyphMatch] = []
        for overlay in karaokeOverlays {
            let baseRange = NSIntersectionRange(overlay.originalRange, storageBounds)
            guard baseRange.length > 0, !overlay.wordProgresses.isEmpty else { continue }
            let overlayGlyphs = glyphRange(forCharacterRange: baseRange, actualCharacterRange: nil)
            let clipped = NSIntersectionRange(overlayGlyphs, glyphs)
            guard clipped.length > 0 else { continue }
            matches.append(OverlayGlyphMatch(overlay: overlay, baseRange: baseRange, clippedGlyphs: clipped))
        }

        guard !matches.isEmpty else {
            drawBaseGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }

        matches.sort { $0.clippedGlyphs.location < $1.clippedGlyphs.location }
        let nonOverlayRanges = KaraokeSweepGeometry.excludingRanges(
            in: glyphs,
            excluding: matches.map(\.clippedGlyphs)
        )
        for range in nonOverlayRanges where range.length > 0 {
            drawBaseGlyphs(forGlyphRange: range, at: origin)
        }
        for match in matches {
            drawKaraokeOverlay(match, at: origin, in: context, container: container, storage: storage)
        }
    }

    private func drawKaraokeOverlay(
        _ match: OverlayGlyphMatch,
        at origin: NSPoint,
        in context: CGContext,
        container: NSTextContainer,
        storage: NSTextStorage
    ) {
        let overlay = match.overlay
        let baseRange = match.baseRange
        let clippedGlyphs = match.clippedGlyphs
        let savedColors = snapshotTemporaryForegroundColors(in: baseRange)
        defer { restoreTemporaryForegroundColors(savedColors) }

        let clozeRanges = clampedClozeRanges(overlay.clozeHiddenRanges, within: baseRange)
        if overlay.reduceMotion {
            let playedRanges = KaraokeSweepGeometry.discretePlayedRanges(
                in: baseRange,
                wordProgresses: overlay.wordProgresses,
                visualPositionMs: overlay.visualPositionMs
            )
            applyPlayedColor(overlay.playedColor, to: playedRanges, excluding: clozeRanges)
            drawBaseGlyphs(forGlyphRange: clippedGlyphs, at: origin)
            return
        }

        let physicalLines = KaraokeSweepGeometry.physicalLines(in: self, characterRange: baseRange)
        guard !physicalLines.isEmpty else {
            drawBaseGlyphs(forGlyphRange: clippedGlyphs, at: origin)
            return
        }

        let fontSize = resolvedFontSize(in: baseRange, storage: storage)
        let waveContext = KaraokeWaveContext(
            layoutManager: self,
            textContainer: container,
            physicalLines: physicalLines,
            baseRange: baseRange,
            visualPositionMs: overlay.visualPositionMs,
            fontSize: fontSize,
            isBackground: overlay.isBackground,
            hiddenRanges: clozeRanges,
            releaseFactor: overlay.releaseFactor
        )
        let options = KaraokeDrawOptions(
            origin: origin,
            fontSize: fontSize,
            isBackground: overlay.isBackground,
            safeHorizontalBounds: 0...(origin.x + container.containerSize.width),
            releaseFactor: overlay.releaseFactor,
            includeGlow: true
        )
        let plans = KaraokeSweepGeometry.framePlan(wordProgresses: overlay.wordProgresses, context: waveContext)
        for plan in plans {
            let lineDrawGlyphs = NSIntersectionRange(plan.line.glyphRange, clippedGlyphs)
            guard lineDrawGlyphs.length > 0 else { continue }
            let hooks = KaraokeDrawHooks(
                drawBase: { [unowned self] glyphs in
                    let clipped = NSIntersectionRange(glyphs, lineDrawGlyphs)
                    guard clipped.length > 0 else { return }
                    enforceClozeClear(clozeRanges)
                    drawBaseGlyphs(forGlyphRange: clipped, at: origin)
                },
                drawPlayed: { [unowned self] glyphs, isOverlay in
                    let clipped = NSIntersectionRange(glyphs, lineDrawGlyphs)
                    guard clipped.length > 0 else { return }
                    // 叠加层跳过生词下划线，避免与底色通道重复绘制。
                    isDrawingKaraokeHighlightPass = isOverlay
                    defer { isDrawingKaraokeHighlightPass = false }
                    drawBaseGlyphs(forGlyphRange: clipped, at: origin)
                },
                beginPlayed: { [unowned self] in
                    applyPlayedColor(overlay.playedColor, to: [plan.line.characterRange], excluding: clozeRanges)
                },
                endPlayed: { [unowned self] in
                    restoreTemporaryForegroundColors(savedColors)
                }
            )
            KaraokeSweepGeometry.draw(plan, in: context, options: options, hooks: hooks)
        }
    }

    private func resolvedFontSize(in baseRange: NSRange, storage: NSTextStorage) -> CGFloat {
        guard baseRange.location < storage.length,
              let font = storage.attribute(.font, at: baseRange.location, effectiveRange: nil) as? NSFont else {
            return 30
        }
        return font.pointSize
    }

    private func enforceClozeClear(_ clozeRanges: [NSRange]) {
        for hidden in clozeRanges where hidden.length > 0 {
            addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: hidden)
        }
    }

    private func applyPlayedColor(
        _ playedColor: NSColor,
        to targetRanges: [NSRange],
        excluding clozeRanges: [NSRange]
    ) {
        let visibleRanges = KaraokeSweepGeometry.subtractRanges(clozeRanges, from: targetRanges)
        for range in visibleRanges where range.length > 0 {
            addTemporaryAttribute(.foregroundColor, value: playedColor, forCharacterRange: range)
        }
        // 双重保险：确保 Cloze 隐藏词段始终维持 .clear，绝不在扫词或发光时泄词。
        enforceClozeClear(clozeRanges)
    }

    private func clampedClozeRanges(_ ranges: [NSRange], within baseRange: NSRange) -> [NSRange] {
        ranges.compactMap { range in
            let intersection = NSIntersectionRange(range, baseRange)
            return intersection.length > 0 ? intersection : nil
        }
    }

    private func snapshotTemporaryForegroundColors(in range: NSRange) -> [(range: NSRange, value: Any?)] {
        var saved: [(range: NSRange, value: Any?)] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            var effective = NSRange(location: 0, length: 0)
            let value = temporaryAttribute(
                .foregroundColor,
                atCharacterIndex: cursor,
                longestEffectiveRange: &effective,
                in: range
            )
            let runStart = max(cursor, effective.location)
            let runEnd = min(end, NSMaxRange(effective))
            let runLength = max(1, runEnd - runStart)
            saved.append((NSRange(location: runStart, length: runLength), value))
            cursor = runStart + runLength
        }
        return saved
    }

    private func restoreTemporaryForegroundColors(_ snapshot: [(range: NSRange, value: Any?)]) {
        for item in snapshot {
            if let value = item.value {
                addTemporaryAttribute(.foregroundColor, value: value, forCharacterRange: item.range)
            } else {
                removeTemporaryAttribute(.foregroundColor, forCharacterRange: item.range)
            }
        }
    }
}
