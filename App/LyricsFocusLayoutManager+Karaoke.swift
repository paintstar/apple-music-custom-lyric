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
        let backingScale = firstTextView?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let unplayedColor = resolvedUnplayedColor(
            in: baseRange, excluding: clozeRanges, storage: storage, isBackground: overlay.isBackground
        )
        let waveContext = KaraokeWaveContext(
            layoutManager: self,
            textContainer: container,
            physicalLines: physicalLines,
            baseRange: baseRange,
            visualPositionMs: overlay.visualPositionMs,
            fontSize: fontSize,
            isBackground: overlay.isBackground,
            hiddenRanges: clozeRanges,
            releaseFactor: overlay.releaseFactor,
            backingScaleFactor: backingScale
        )
        let options = KaraokeDrawOptions(
            origin: origin,
            fontSize: fontSize,
            isBackground: overlay.isBackground,
            safeHorizontalBounds: 0...(origin.x + container.containerSize.width),
            releaseFactor: overlay.releaseFactor,
            includeGlow: true,
            unplayedColor: unplayedColor,
            playedColor: overlay.playedColor,
            backingScaleFactor: backingScale
        )
        let plans = KaraokeSweepGeometry.framePlan(wordProgresses: overlay.wordProgresses, context: waveContext)
        var lineBounds = CGRect.null
        for plan in plans where NSIntersectionRange(plan.line.glyphRange, clippedGlyphs).length > 0 {
            lineBounds = lineBounds.union(plan.line.lineFragmentRect.union(plan.line.usedRect))
        }
        guard !lineBounds.isNull, !lineBounds.isEmpty else { return }
        let motionPad = ceil(KaraokeWaveEnvelope.maximumMotionExtent(fontSize: fontSize, isBackground: overlay.isBackground)) + 4
        let userBounds = lineBounds.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -motionPad, dy: -motionPad)
        KaraokeSweepGeometry.drawInSubpixelBitmapIfNeeded(
            userBounds: userBounds, clipPadding: motionPad, in: context
        ) { targetContext in
            for plan in plans {
                let lineDrawGlyphs = NSIntersectionRange(plan.line.glyphRange, clippedGlyphs)
                guard lineDrawGlyphs.length > 0 else { continue }
                let hooks = makeKaraokeDrawHooks(
                    plan: plan,
                    drawSpec: KaraokeHookSpec(
                        lineDrawGlyphs: lineDrawGlyphs, baseRange: baseRange,
                        clozeRanges: clozeRanges, savedColors: savedColors, origin: origin
                    )
                )
                KaraokeSweepGeometry.draw(plan, in: targetContext, options: options, hooks: hooks)
            }
        }
    }

    private struct KaraokeHookSpec {
        let lineDrawGlyphs: NSRange
        let baseRange: NSRange
        let clozeRanges: [NSRange]
        let savedColors: [(range: NSRange, value: Any?)]
        let origin: NSPoint
    }

    private func makeKaraokeDrawHooks(plan: KaraokeLinePlan, drawSpec: KaraokeHookSpec) -> KaraokeDrawHooks {
        let lineDrawGlyphs = drawSpec.lineDrawGlyphs
        let baseRange = drawSpec.baseRange
        let clozeRanges = drawSpec.clozeRanges
        let savedColors = drawSpec.savedColors
        let origin = drawSpec.origin
        return KaraokeDrawHooks(
            drawBase: { [unowned self] glyphs in
                let clipped = NSIntersectionRange(glyphs, lineDrawGlyphs)
                guard clipped.length > 0 else { return }
                enforceClozeClear(clozeRanges)
                drawBaseGlyphs(forGlyphRange: clipped, at: origin)
            },
            drawPlayed: { [unowned self] glyphs, isOverlay in
                let clipped = NSIntersectionRange(glyphs, lineDrawGlyphs)
                guard clipped.length > 0 else { return }
                // 叠加/遮罩通道跳过生词下划线，避免重复绘制；.lit 单次绘制保留下划线。
                isDrawingKaraokeHighlightPass = isOverlay
                defer { isDrawingKaraokeHighlightPass = false }
                drawBaseGlyphs(forGlyphRange: clipped, at: origin)
            },
            beginColor: { [unowned self] color in
                applyPlayedColor(color, to: [plan.line.characterRange], excluding: clozeRanges)
            },
            endColor: { [unowned self] in
                restoreTemporaryForegroundColors(savedColors)
            },
            drawBandUnderlines: { [unowned self] glyphs in
                let clipped = NSIntersectionRange(glyphs, lineDrawGlyphs)
                guard clipped.length > 0 else { return }
                let chars = characterRange(forGlyphRange: clipped, actualGlyphRange: nil)
                let bounded = NSIntersectionRange(chars, baseRange)
                guard bounded.length > 0, hasUnderlineAttribute(in: bounded) else { return }
                addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: bounded)
                drawBaseGlyphs(forGlyphRange: clipped, at: origin)
                restoreTemporaryForegroundColors(savedColors)
            }
        )
    }

    private func resolvedUnplayedColor(
        in baseRange: NSRange,
        excluding clozeRanges: [NSRange],
        storage: NSTextStorage,
        isBackground: Bool
    ) -> NSColor {
        let visibleRanges = KaraokeSweepGeometry.subtractRanges(clozeRanges, from: [baseRange])
        if let location = visibleRanges.first?.location, location < storage.length {
            if let tempColor = temporaryAttribute(.foregroundColor, atCharacterIndex: location, effectiveRange: nil) as? NSColor,
               tempColor.alphaComponent > 0.01 {
                return tempColor
            }
            if let baseColor = storage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor,
               baseColor.alphaComponent > 0.01 {
                return baseColor
            }
        }
        return NSColor.white.withAlphaComponent(LyricsTextLayout.karaokeUnplayedOpacity(isBackground: isBackground))
    }

    private func hasUnderlineAttribute(in range: NSRange) -> Bool {
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            var effective = NSRange(location: 0, length: 0)
            if let value = temporaryAttribute(
                .underlineStyle, atCharacterIndex: cursor, longestEffectiveRange: &effective, in: range
            ) as? Int, value != 0 {
                return true
            }
            let next = max(cursor + 1, NSMaxRange(effective))
            cursor = min(end, next)
        }
        return false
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
