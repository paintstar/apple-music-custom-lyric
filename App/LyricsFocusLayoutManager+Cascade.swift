import AppKit

/// `LyricsFocusLayoutManager` 的逐行错峰波浪绘制扩展：
/// - 仅在 `rowCascadeOffsets` 非空且无文本选区时接管绘制，空列表时零开销退回原路径；
/// - 同一句的原文、注音与译文共享同一个 `offsetY`，启用亚像素字体定位消除滚动跳格；
/// - 同时完整支持无模糊路径与按行距渐进景深模糊路径（含过渡行、近邻带与远景层）。
@MainActor
extension LyricsFocusLayoutManager {
    struct CascadeGlyphSlice {
        let glyphRange: NSRange
        let offsetY: CGFloat
    }

    struct CascadeGlyphBucket {
        let ranges: [NSRange]
        let offsetY: CGFloat
    }

    struct FocusedCascadeLayers {
        let farSoftenedGlyphs: [NSRange]
        let backgroundRadius: CGFloat
        let nearBands: [NearBandDrawItem]
        let focusedGlyphs: [FocusedDrawItem]
    }

    struct FocusedCascadeRenderContext {
        let requestedGlyphs: NSRange
        let slices: [CascadeGlyphSlice]
        let origin: NSPoint
        let visibleClip: CGRect
        let cgContext: CGContext
    }

    /// 统一关闭字体加粗平滑与网格量化并启用亚像素定位，确保清晰/模糊/错峰/静置路径字重与亮度 100% 一致。
    nonisolated static func applyConsistentTextRendering(to context: CGContext) {
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(false)
        context.setShouldSubpixelQuantizeFonts(false)
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
    }

    /// 在 `CGDisplayListContext`（`context.data == nil`）下将基础字形路由至设备像素对齐的 CPU 位图，
    /// 消除 1x 屏从柔焦/错峰/逐字位图切回显示列表瞬间触发的 CoreAnimation 基线整像素量化回跳。
    func drawSubpixelBaseGlyphs(_ glyphs: NSRange, at origin: NSPoint) {
        guard glyphs.length > 0 else { return }
        guard let context = NSGraphicsContext.current?.cgContext, context.data == nil else {
            drawRawSuperGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        var bounds = CGRect.null
        enumerateLineFragments(forGlyphRange: glyphs) { lineRect, usedRect, _, _, _ in
            bounds = bounds.union(lineRect.union(usedRect))
        }
        guard !bounds.isNull, !bounds.isEmpty else {
            drawRawSuperGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        let pad: CGFloat = 6
        var userBounds = bounds.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -pad, dy: -pad)
        if let textView = firstTextView, textView.window != nil, !textView.visibleRect.isEmpty {
            userBounds = userBounds.intersection(textView.visibleRect.insetBy(dx: -pad, dy: -pad))
            guard !userBounds.isNull, !userBounds.isEmpty else { return }
        }
        KaraokeSweepGeometry.drawInSubpixelBitmapIfNeeded(
            userBounds: userBounds, clipPadding: pad, in: context
        ) { _ in
            drawRawSuperGlyphs(forGlyphRange: glyphs, at: origin)
        }
    }

    /// 返回当前最大绝对错峰偏移（向上取整），供视口可见字形查询提前扩展上下余量。
    func maxCascadeVerticalPadding() -> CGFloat {
        guard !rowCascadeOffsets.isEmpty, !hasActiveTextSelection else { return 0 }
        var maxOffset: CGFloat = 0
        for item in rowCascadeOffsets {
            let magnitude = abs(item.offsetY)
            if magnitude > maxOffset { maxOffset = magnitude }
        }
        return ceil(maxOffset)
    }

    /// 路径 A（无模糊或未启用播放焦点）：拆分无偏移片段与带偏移行，分别绘制并保持逐字扫词同步。
    func drawGlyphsWithCascade(_ glyphs: NSRange, at origin: NSPoint, context: CGContext) {
        guard glyphs.length > 0 else { return }
        let expandedGlyphs = expandedGlyphsForCascade(glyphs, at: origin, context: context)
        let expandedCharacters = characterRange(forGlyphRange: expandedGlyphs, actualGlyphRange: nil)
        let slices = resolvedCascadeSlices(within: expandedCharacters)
        guard !slices.isEmpty else {
            drawGlyphsWithKaraoke(glyphs, at: origin, context: context)
            return
        }

        let sliceGlyphRanges = slices.map(\.glyphRange)
        // 无偏移片段仅绘制本次脏区请求的字形范围，避免多余重绘开销。
        let unshifted = unfocusedGlyphs(in: glyphs, excluding: sliceGlyphRanges)
        for range in unshifted where range.length > 0 {
            drawGlyphsWithKaraoke(range, at: origin, context: context)
        }
        // 带偏移行使用扩展后的可见字形范围，避免从脏区外移入的行边缘被截断。
        for slice in slices {
            let target = NSIntersectionRange(slice.glyphRange, expandedGlyphs)
            guard target.length > 0 else { continue }
            drawOffsetGlyphs([target], offsetY: slice.offsetY, at: origin, context: context)
        }
    }

    /// 路径 B（无错峰标准分支）：绘制近邻/中景柔焦带与焦点过渡行。
    func drawNearBands(
        _ nearBands: [NearBandDrawItem],
        at origin: NSPoint,
        visibleClip: CGRect,
        context: CGContext
    ) -> Bool {
        for band in nearBands where band.radius > 0 {
            let bandClip = glyphClip(
                band.glyphRanges, at: origin, visible: visibleClip, radius: band.radius, extraPad: band.extraPad
            )
            let spec = SoftenPassSpec(
                ranges: band.glyphRanges, clip: bandClip, radius: band.radius, sharpness: 0, extraPad: band.extraPad
            )
            guard bandClip.isEmpty || drawSoftenedGlyphs(spec, at: origin, context: context) else {
                return false
            }
        }
        return true
    }

    func drawFocusedItems(
        _ focusedGlyphs: [FocusedDrawItem],
        requestedGlyphs glyphs: NSRange,
        at origin: NSPoint,
        visibleClip: CGRect,
        context: CGContext
    ) {
        let wavePad: CGFloat = karaokeOverlays.isEmpty ? 0 : 24
        for focus in focusedGlyphs {
            if focus.sharpness < 1 {
                let focusRadius = effectiveBlurRadius(scale: focus.blurScale)
                let rowClip = glyphClip(
                    [focus.range], at: origin, visible: visibleClip, radius: focusRadius, extraPad: wavePad
                )
                let spec = SoftenPassSpec(
                    ranges: [focus.range], clip: rowClip, radius: focusRadius,
                    sharpness: focus.sharpness, extraPad: wavePad
                )
                if focusRadius > 0, rowClip.isEmpty || drawSoftenedGlyphs(spec, at: origin, context: context) {
                    continue
                }
            }
            let sharp = NSIntersectionRange(focus.range, glyphs)
            if sharp.length > 0 { drawGlyphsWithKaraoke(sharp, at: origin, context: context) }
        }
    }

    /// 路径 B（开启播放焦点景深模糊）：将远景、近邻柔焦带与焦点行按行错峰分桶绘制。
    func drawFocusedLayersWithCascade(
        _ layers: FocusedCascadeLayers,
        render: FocusedCascadeRenderContext
    ) -> Bool {
        for bucket in partitionGlyphRanges(layers.farSoftenedGlyphs, using: render.slices) {
            let clip = glyphClip(
                bucket.ranges, at: render.origin, visible: render.visibleClip,
                radius: layers.backgroundRadius, verticalOffset: bucket.offsetY
            )
            let spec = SoftenPassSpec(
                ranges: bucket.ranges, clip: clip, radius: layers.backgroundRadius,
                sharpness: 0, verticalOffset: bucket.offsetY
            )
            guard clip.isEmpty || drawSoftenedGlyphs(spec, at: render.origin, context: render.cgContext) else {
                return false
            }
        }

        for band in layers.nearBands where band.radius > 0 {
            for bucket in partitionGlyphRanges(band.glyphRanges, using: render.slices) {
                let clip = glyphClip(
                    bucket.ranges, at: render.origin, visible: render.visibleClip,
                    radius: band.radius, extraPad: band.extraPad, verticalOffset: bucket.offsetY
                )
                let spec = SoftenPassSpec(
                    ranges: bucket.ranges, clip: clip, radius: band.radius,
                    sharpness: 0, extraPad: band.extraPad, verticalOffset: bucket.offsetY
                )
                guard clip.isEmpty || drawSoftenedGlyphs(spec, at: render.origin, context: render.cgContext) else {
                    return false
                }
            }
        }

        drawFocusedItemsWithCascade(layers.focusedGlyphs, render: render)
        return true
    }

    func drawOffsetGlyphs(_ ranges: [NSRange], offsetY: CGFloat, at origin: NSPoint, context: CGContext) {
        var bounds = CGRect.null
        for range in ranges where range.length > 0 {
            enumerateLineFragments(forGlyphRange: range) { lineRect, usedRect, _, _, _ in
                bounds = bounds.union(lineRect.union(usedRect))
            }
        }
        guard !bounds.isNull, !bounds.isEmpty else { return }
        let pad: CGFloat = karaokeOverlays.isEmpty ? 4 : 28
        let userBounds = bounds.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -pad, dy: -pad)

        context.saveGState()
        Self.applyConsistentTextRendering(to: context)
        context.translateBy(x: 0, y: offsetY)
        KaraokeSweepGeometry.drawInSubpixelBitmapIfNeeded(
            userBounds: userBounds, clipPadding: pad, in: context
        ) { targetContext in
            for range in ranges where range.length > 0 {
                drawGlyphsWithKaraoke(range, at: origin, context: targetContext)
            }
        }
        context.restoreGState()
    }

    private func expandedGlyphsForCascade(_ glyphs: NSRange, at origin: NSPoint, context: CGContext) -> NSRange {
        let maxPad = maxCascadeVerticalPadding()
        guard maxPad > 0,
              let textView = firstTextView,
              let container = textView.textContainer else {
            return glyphs
        }
        let clip = context.boundingBoxOfClipPath.intersection(textView.visibleRect)
        guard !clip.isEmpty, !clip.isInfinite else { return glyphs }
        let expandedRect = clip.insetBy(dx: 0, dy: -maxPad).offsetBy(dx: -origin.x, dy: -origin.y)
        let expanded = glyphRange(forBoundingRectWithoutAdditionalLayout: expandedRect, in: container)
        guard expanded.length > 0 else { return glyphs }
        return NSUnionRange(glyphs, expanded)
    }

    func resolvedCascadeSlices(within visibleCharacters: NSRange) -> [CascadeGlyphSlice] {
        guard !rowCascadeOffsets.isEmpty,
              let storage = textStorage, storage.length > 0 else { return [] }
        let storageBounds = NSRange(location: 0, length: storage.length)
        let clampedVisible = NSIntersectionRange(visibleCharacters, storageBounds)
        guard clampedVisible.length > 0 else { return [] }

        var slices: [CascadeGlyphSlice] = []
        slices.reserveCapacity(rowCascadeOffsets.count)
        for item in rowCascadeOffsets {
            guard abs(item.offsetY) >= LyricsRowCascadeStyle.minimumVisibleOffset else { continue }
            let clampedRange = NSIntersectionRange(item.characters, storageBounds)
            guard clampedRange.length > 0 else { continue }
            // 连同行尾换行符一并归入该行错峰切片，避免在无偏移层遗留空行矩形。
            let extended = rangeIncludingTrailingNewline(clampedRange)
            let clippedChars = NSIntersectionRange(extended, clampedVisible)
            guard clippedChars.length > 0 else { continue }
            let glyphs = glyphRange(forCharacterRange: clippedChars, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            slices.append(CascadeGlyphSlice(glyphRange: glyphs, offsetY: item.offsetY))
        }
        slices.sort { $0.glyphRange.location < $1.glyphRange.location }
        return slices
    }

    private func partitionGlyphRanges(
        _ ranges: [NSRange],
        using slices: [CascadeGlyphSlice]
    ) -> [CascadeGlyphBucket] {
        guard !ranges.isEmpty else { return [] }
        guard !slices.isEmpty else { return [CascadeGlyphBucket(ranges: ranges, offsetY: 0)] }

        let sliceGlyphRanges = slices.map(\.glyphRange)
        var unshifted: [NSRange] = []
        for range in ranges where range.length > 0 {
            unshifted.append(contentsOf: unfocusedGlyphs(in: range, excluding: sliceGlyphRanges))
        }

        var offsetBuckets: [CascadeGlyphBucket] = []
        for slice in slices {
            var matched: [NSRange] = []
            for range in ranges where range.length > 0 {
                let intersection = NSIntersectionRange(range, slice.glyphRange)
                if intersection.length > 0 { matched.append(intersection) }
            }
            guard !matched.isEmpty else { continue }
            if let last = offsetBuckets.last,
               abs(last.offsetY - slice.offsetY) < LyricsRowCascadeStyle.minimumVisibleOffset {
                offsetBuckets[offsetBuckets.count - 1] = CascadeGlyphBucket(
                    ranges: last.ranges + matched,
                    offsetY: last.offsetY
                )
            } else {
                offsetBuckets.append(CascadeGlyphBucket(ranges: matched, offsetY: slice.offsetY))
            }
        }

        var result: [CascadeGlyphBucket] = []
        result.reserveCapacity(offsetBuckets.count + (unshifted.isEmpty ? 0 : 1))
        if !unshifted.isEmpty {
            result.append(CascadeGlyphBucket(ranges: unshifted, offsetY: 0))
        }
        result.append(contentsOf: offsetBuckets)
        return result
    }

    private func drawFocusedItemsWithCascade(
        _ focusedGlyphs: [FocusedDrawItem],
        render: FocusedCascadeRenderContext
    ) {
        let wavePad: CGFloat = karaokeOverlays.isEmpty ? 0 : 24
        for focus in focusedGlyphs {
            for bucket in partitionGlyphRanges([focus.range], using: render.slices) {
                if focus.sharpness < 1 {
                    let focusRadius = effectiveBlurRadius(scale: focus.blurScale)
                    let rowClip = glyphClip(
                        bucket.ranges, at: render.origin, visible: render.visibleClip,
                        radius: focusRadius, extraPad: wavePad, verticalOffset: bucket.offsetY
                    )
                    let spec = SoftenPassSpec(
                        ranges: bucket.ranges, clip: rowClip, radius: focusRadius,
                        sharpness: focus.sharpness, extraPad: wavePad, verticalOffset: bucket.offsetY
                    )
                    if focusRadius > 0,
                       rowClip.isEmpty || drawSoftenedGlyphs(spec, at: render.origin, context: render.cgContext) {
                        continue
                    }
                }
                if bucket.offsetY == 0 {
                    for range in bucket.ranges {
                        let sharp = NSIntersectionRange(range, render.requestedGlyphs)
                        if sharp.length > 0 {
                            drawGlyphsWithKaraoke(sharp, at: render.origin, context: render.cgContext)
                        }
                    }
                } else {
                    drawOffsetGlyphs(bucket.ranges, offsetY: bucket.offsetY, at: render.origin, context: render.cgContext)
                }
            }
        }
    }
}
