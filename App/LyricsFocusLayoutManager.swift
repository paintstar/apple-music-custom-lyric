import Accelerate
import AppKit
import ShinLyricsEngine

/// Apple Music 风格按行距渐进景深模糊参数：近邻轻柔易读、中景标准柔焦、远端渐进加深。
enum LyricsFocusDepthStyle {
    static let nearBlurScale = 0.72
    static let midBlurScale = 1.00
    static let farBlurScale = 1.30
    /// 逐字歌词已有明暗分层，标准档下将近邻压到约 0.6pt，让小号译注仍可辨认。
    static let karaokeBlurScale: CGFloat = 0.28
    static let maxEffectiveRadius: CGFloat = 8.0
    static let farSettlementTolerance = 0.0005

    static func targetBlurScale(forDistance distance: Int) -> Double {
        switch distance {
        case ..<2: return nearBlurScale
        case 2: return midBlurScale
        default: return farBlurScale
        }
    }
}

/// 只柔化视口内的字形并叠加活跃行逐字高亮，保留 TextKit 原生排版、选区和文字交互。
@MainActor
final class LyricsFocusLayoutManager: NSLayoutManager {
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// 三角核的半宽以点计，与设备像素密度无关；0 表示关闭柔化、全部清晰。
    var blurRadius: CGFloat = CGFloat(LyricsFocusBlurSettings.defaultRadius) {
        didSet {
            let clamped = CGFloat(LyricsFocusBlurSettings.normalizedRadius(Double(blurRadius)))
            if blurRadius != clamped {
                blurRadius = clamped
                return
            }
            if oldValue != blurRadius, focusedRanges != nil {
                firstTextView?.needsDisplay = true
            }
        }
    }

    struct FocusedRange: Equatable {
        let characters: NSRange
        let sharpness: Double
        let blurScale: Double

        init(characters: NSRange, sharpness: Double, blurScale: Double = LyricsFocusDepthStyle.midBlurScale) {
            self.characters = characters
            self.sharpness = sharpness
            self.blurScale = blurScale
        }
    }

    /// 近邻或正在切换行距的非焦点柔焦带；已收敛到远景倍率的行归入统一远端背景卷积。
    struct DistanceBlurBand: Equatable {
        let characters: NSRange
        let blurScale: Double
    }

    /// 换句波浪滚动期间的逐行错峰视觉偏移（零排版重算，按完整图文块整体平移）。
    struct RowCascadeOffset: Equatable {
        let characters: NSRange
        let offsetY: CGFloat
    }

    /// 活跃行逐字高亮绘制配置；更新时由调用方只做局部 `setNeedsDisplay(dirtyRect)`，不在此触发整视图重绘。
    struct KaraokeOverlay: Equatable {
        let originalRange: NSRange
        let wordProgresses: [LyricsWordProgress]
        let playedColor: NSColor
        let clozeHiddenRanges: [NSRange]
        let reduceMotion: Bool
        let visualPositionMs: Double?
        let isBackground: Bool
        /// 整句回落系数：`1` 为活跃行完全附着；离开活跃集合后由宿主按单调时钟递减至 `0`。
        let releaseFactor: CGFloat

        init(
            originalRange: NSRange,
            wordProgresses: [LyricsWordProgress],
            playedColor: NSColor,
            clozeHiddenRanges: [NSRange] = [],
            reduceMotion: Bool = false,
            visualPositionMs: Double? = nil,
            isBackground: Bool = false,
            releaseFactor: CGFloat = 1
        ) {
            self.originalRange = originalRange
            self.wordProgresses = wordProgresses
            self.playedColor = playedColor
            self.clozeHiddenRanges = clozeHiddenRanges
            self.reduceMotion = reduceMotion
            self.visualPositionMs = visualPositionMs
            self.isBackground = isBackground
            self.releaseFactor = releaseFactor
        }

        func with(
            clozeHiddenRanges: [NSRange]? = nil, releaseFactor: CGFloat? = nil, playedColor: NSColor? = nil
        ) -> KaraokeOverlay {
            KaraokeOverlay(
                originalRange: originalRange,
                wordProgresses: wordProgresses,
                playedColor: playedColor ?? self.playedColor,
                clozeHiddenRanges: clozeHiddenRanges ?? self.clozeHiddenRanges,
                reduceMotion: reduceMotion,
                visualPositionMs: visualPositionMs,
                isBackground: isBackground,
                releaseFactor: releaseFactor ?? self.releaseFactor
            )
        }
    }

    /// nil 表示全部清晰。其余情况只列出当前、悬停和仍在过渡的行。
    var focusedRanges: [FocusedRange]? {
        didSet {
            if focusedRanges == nil { distanceBlurBands = nil }
            if oldValue != focusedRanges { firstTextView?.needsDisplay = true }
        }
    }

    /// nil 表示独立 LayoutManager 默认单层倍率（1.0x）；非 nil 时按行距分层柔化，其余远景行采用 `farBlurScale`。
    var distanceBlurBands: [DistanceBlurBand]? {
        didSet {
            if oldValue != distanceBlurBands, focusedRanges != nil, blurRadius > 0 {
                firstTextView?.needsDisplay = true
            }
        }
    }

    /// 各歌词行的连续景深半径倍率运动状态（由 `LyricsTextLayout` 统一推进与收敛）。
    var distanceBlurMotions: [Int: LyricsScalarMotion] = [:]
    var usesKaraokePalette = false

    /// 活跃行逐字扫词叠加层（默认空数组）；无论是否开启非当前行模糊均可独立生效。
    var karaokeOverlays: [KaraokeOverlay] = []

    /// 当前逐行错峰偏移列表（为空时完全走原有快速绘制路径）。
    var rowCascadeOffsets: [RowCascadeOffset] = []

    /// 标记正在绘制已唱色叠加层（前沿带或回落淡出），防止重复绘制生词下划线。
    var isDrawingKaraokeHighlightPass = false

    var hasActiveTextSelection: Bool {
        firstTextView?.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) == true
    }

    override func drawGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        if let context { Self.applyConsistentTextRendering(to: context) }
        defer { context?.restoreGState() }
        if Thread.isMainThread {
            // TextKit 允许后台绘制；焦点与逐字高亮需要访问主线程上的 NSTextView 状态。
            nonisolated(unsafe) let layout = self
            if MainActor.assumeIsolated({ layout.drawManagedGlyphs(glyphs, at: origin) }) { return }
        }
        super.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }

    override func drawUnderline(
        forGlyphRange glyphRange: NSRange,
        underlineType underlineVal: NSUnderlineStyle,
        baselineOffset: CGFloat,
        lineFragmentRect lineRect: NSRect,
        lineFragmentGlyphRange lineGlyphRange: NSRange,
        containerOrigin: NSPoint
    ) {
        if Thread.isMainThread {
            nonisolated(unsafe) let layout = self
            if MainActor.assumeIsolated({ layout.isDrawingKaraokeHighlightPass }) { return }
        }
        super.drawUnderline(
            forGlyphRange: glyphRange,
            underlineType: underlineVal,
            baselineOffset: baselineOffset,
            lineFragmentRect: lineRect,
            lineFragmentGlyphRange: lineGlyphRange,
            containerOrigin: containerOrigin
        )
    }

    func drawRawSuperGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }

    func drawBaseGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        drawSubpixelBaseGlyphs(glyphs, at: origin)
    }

    private func drawManagedGlyphs(_ glyphs: NSRange, at origin: NSPoint) -> Bool {
        if blurRadius > 0, focusedRanges != nil, drawFocusedGlyphs(glyphs, at: origin) {
            return true
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        if !hasActiveTextSelection {
            if !rowCascadeOffsets.isEmpty {
                drawGlyphsWithCascade(glyphs, at: origin, context: context)
                return true
            }
            if !karaokeOverlays.isEmpty {
                drawGlyphsWithKaraoke(glyphs, at: origin, context: context)
                return true
            }
        }
        guard context.data == nil else { return false }
        drawSubpixelBaseGlyphs(glyphs, at: origin)
        return true
    }
}

extension LyricsFocusLayoutManager {
    struct FocusedDrawItem {
        let range: NSRange
        let exclusion: NSRange
        let sharpness: Double
        let blurScale: Double
    }

    struct NearBandDrawItem {
        let glyphRanges: [NSRange]
        let exclusionRanges: [NSRange]
        let radius: CGFloat
        let extraPad: CGFloat
    }

    struct SoftenPassSpec {
        let ranges: [NSRange]
        let clip: CGRect
        let radius: CGFloat
        let sharpness: Double
        var extraPad: CGFloat = 0
        var verticalOffset: CGFloat = 0
    }

    func effectiveBlurRadius(scale: Double) -> CGFloat {
        let factor = scale.isFinite ? max(0, scale) : LyricsFocusDepthStyle.midBlurScale
        // 标准档以上保留用户额外增加的半径，关闭时完全清晰。
        let standard = min(blurRadius, CGFloat(LyricsFocusBlurSettings.defaultRadius))
        let reduction = usesKaraokePalette ? standard * (1 - LyricsFocusDepthStyle.karaokeBlurScale) : 0
        return min(LyricsFocusDepthStyle.maxEffectiveRadius, (blurRadius - reduction) * CGFloat(factor))
    }

    func maxEffectiveBlurRadius(backgroundScale: Double, focusedRanges: [FocusedRange]) -> CGFloat {
        var maxScale = backgroundScale
        if let distanceBlurBands {
            for band in distanceBlurBands { maxScale = max(maxScale, band.blurScale) }
        }
        for focus in focusedRanges where focus.sharpness < 1 {
            maxScale = max(maxScale, focus.blurScale)
        }
        return effectiveBlurRadius(scale: maxScale)
    }

    func rangeIncludingTrailingNewline(_ range: NSRange) -> NSRange {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) < storage.length,
              (storage.string as NSString).character(at: NSMaxRange(range)) == 0x0A else {
            return range
        }
        return NSRange(location: range.location, length: range.length + 1)
    }

    func extraKaraokePad(for characterRange: NSRange) -> CGFloat {
        guard !karaokeOverlays.isEmpty else { return 0 }
        return karaokeOverlays.contains { NSIntersectionRange($0.originalRange, characterRange).length > 0 } ? 24 : 0
    }

    func resolvedFocusedItems(
        from focusedRanges: [FocusedRange],
        visibleCharacters: NSRange
    ) -> [FocusedDrawItem] {
        focusedRanges.compactMap { focus in
            let overlapping = NSIntersectionRange(focus.characters, visibleCharacters)
            guard overlapping.length > 0 else { return nil }
            let extended = NSIntersectionRange(rangeIncludingTrailingNewline(focus.characters), visibleCharacters)
            return FocusedDrawItem(
                range: glyphRange(forCharacterRange: overlapping, actualCharacterRange: nil),
                exclusion: glyphRange(forCharacterRange: extended, actualCharacterRange: nil),
                sharpness: focus.sharpness,
                blurScale: focus.blurScale
            )
        }
    }

    func resolvedNearBands(
        visibleCharacters: NSRange,
        excluding focusedGlyphRanges: [NSRange]
    ) -> [NearBandDrawItem] {
        guard let distanceBlurBands else { return [] }
        return distanceBlurBands.compactMap { band in
            let overlapping = NSIntersectionRange(band.characters, visibleCharacters)
            guard overlapping.length > 0 else { return nil }
            let rawGlyphs = glyphRange(forCharacterRange: overlapping, actualCharacterRange: nil)
            let clippedRanges = unfocusedGlyphs(in: rawGlyphs, excluding: focusedGlyphRanges)
            guard !clippedRanges.isEmpty else { return nil }
            let extended = NSIntersectionRange(rangeIncludingTrailingNewline(band.characters), visibleCharacters)
            let exclusionGlyphs = glyphRange(forCharacterRange: extended, actualCharacterRange: nil)
            return NearBandDrawItem(
                glyphRanges: clippedRanges,
                exclusionRanges: [exclusionGlyphs],
                radius: effectiveBlurRadius(scale: band.blurScale),
                extraPad: extraKaraokePad(for: band.characters)
            )
        }
    }

    func drawFocusedGlyphs(_ glyphs: NSRange, at origin: NSPoint) -> Bool {
        guard blurRadius > 0, let focusedRanges, let textView = firstTextView,
              !hasActiveTextSelection,
              let container = textView.textContainer, let context = NSGraphicsContext.current?.cgContext else {
            return false
        }

        let visibleClip = context.boundingBoxOfClipPath.intersection(textView.visibleRect)
        guard !visibleClip.isEmpty, !visibleClip.isInfinite else { return false }
        let backgroundScale = distanceBlurBands == nil
            ? LyricsFocusDepthStyle.midBlurScale
            : LyricsFocusDepthStyle.farBlurScale
        let maxPad = ceil(maxEffectiveBlurRadius(backgroundScale: backgroundScale, focusedRanges: focusedRanges))
        let maxCascadePad = maxCascadeVerticalPadding()
        let paddedClip = visibleClip.insetBy(dx: -maxPad, dy: -(maxPad + maxCascadePad))
        let visibleGlyphs = glyphRange(
            forBoundingRectWithoutAdditionalLayout: paddedClip.offsetBy(dx: -origin.x, dy: -origin.y), in: container
        )
        guard visibleGlyphs.length > 0 else { return false }
        let visibleCharacters = characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)

        let focusedGlyphs = resolvedFocusedItems(from: focusedRanges, visibleCharacters: visibleCharacters)
        let nearBands = resolvedNearBands(visibleCharacters: visibleCharacters, excluding: focusedGlyphs.map(\.range))
        let excludedFromBackground = focusedGlyphs.map(\.exclusion) + nearBands.flatMap(\.exclusionRanges)
        let backgroundRadius = effectiveBlurRadius(scale: backgroundScale)
        let farSoftenedGlyphs = unfocusedGlyphs(in: visibleGlyphs, excluding: excludedFromBackground)
        let cascadeSlices = rowCascadeOffsets.isEmpty ? [] : resolvedCascadeSlices(within: visibleCharacters)
        if !cascadeSlices.isEmpty {
            let layers = FocusedCascadeLayers(
                farSoftenedGlyphs: farSoftenedGlyphs, backgroundRadius: backgroundRadius,
                nearBands: nearBands, focusedGlyphs: focusedGlyphs
            )
            let render = FocusedCascadeRenderContext(
                requestedGlyphs: glyphs, slices: cascadeSlices,
                origin: origin, visibleClip: visibleClip, cgContext: context
            )
            return drawFocusedLayersWithCascade(layers, render: render)
        }
        let farClip = glyphClip(farSoftenedGlyphs, at: origin, visible: visibleClip, radius: backgroundRadius)
        guard farClip.isEmpty || drawSoftenedGlyphs(
            SoftenPassSpec(ranges: farSoftenedGlyphs, clip: farClip, radius: backgroundRadius, sharpness: 0),
            at: origin, context: context
        ) else {
            return false
        }
        guard drawNearBands(nearBands, at: origin, visibleClip: visibleClip, context: context) else {
            return false
        }
        drawFocusedItems(focusedGlyphs, requestedGlyphs: glyphs, at: origin, visibleClip: visibleClip, context: context)
        return true
    }

    func glyphClip(
        _ ranges: [NSRange], at origin: NSPoint, visible: CGRect,
        radius: CGFloat, extraPad: CGFloat = 0, verticalOffset: CGFloat = 0
    ) -> CGRect {
        // 为实际字形和柔化边缘分配位图，短句和未填满视口时省掉留白。
        var bounds = CGRect.null
        for range in ranges {
            enumerateLineFragments(forGlyphRange: range) { _, used, _, _, _ in
                bounds = bounds.union(used)
            }
        }
        guard !bounds.isNull else { return .null }
        let pad = ceil(radius) + extraPad
        return bounds.offsetBy(dx: origin.x, dy: origin.y + verticalOffset)
            .insetBy(dx: -pad, dy: -pad).intersection(visible)
    }

    func unfocusedGlyphs(in visible: NSRange, excluding excluded: [NSRange]) -> [NSRange] {
        let sortedExcluded = excluded.sorted { $0.location < $1.location }
        var softened: [NSRange] = []
        var start = visible.location
        for range in sortedExcluded {
            let clipped = NSIntersectionRange(range, visible)
            guard clipped.length > 0 else { continue }
            if clipped.location > start { softened.append(NSRange(location: start, length: clipped.location - start)) }
            start = max(start, NSMaxRange(clipped))
        }
        if start < NSMaxRange(visible) { softened.append(NSRange(location: start, length: NSMaxRange(visible) - start)) }
        return softened
    }

    func drawSoftenedGlyphs(_ spec: SoftenPassSpec, at origin: NSPoint, context: CGContext) -> Bool {
        // 裁切边缘对齐到设备像素，过渡中的位图与最终原生字形使用相同的像素相位。
        let pad = ceil(spec.radius) + spec.extraPad
        let deviceRect = context.convertToDeviceSpace(spec.clip.insetBy(dx: -pad, dy: -pad)).integral
        guard !deviceRect.isEmpty, !deviceRect.isInfinite,
              let bitmap = makeBitmap(in: deviceRect), let softened = makeBitmap(in: deviceRect),
              let sourceData = bitmap.data, let destinationData = softened.data else { return false }
        let rect = context.convertToUserSpace(deviceRect)
        let scale = deviceRect.width / rect.width
        let scaledRadius = spec.radius * scale
        guard scaledRadius > 0.0001 else { return false }
        bitmap.translateBy(x: -rect.minX * scale, y: rect.maxY * scale)
        bitmap.scaleBy(x: scale, y: -scale)
        Self.applyConsistentTextRendering(to: bitmap)
        if spec.verticalOffset != 0 {
            bitmap.translateBy(x: 0, y: spec.verticalOffset)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        for range in spec.ranges { drawGlyphsWithKaraoke(range, at: origin, context: bitmap) }
        NSGraphicsContext.restoreGraphicsState()

        var source = vImage_Buffer(data: sourceData, height: vImagePixelCount(bitmap.height),
                                   width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
        var destination = vImage_Buffer(data: destinationData, height: vImagePixelCount(softened.height),
                                        width: vImagePixelCount(softened.width), rowBytes: softened.bytesPerRow)
        let result = soften(
            source: &source, destination: &destination, scaledRadius: scaledRadius, sharpness: Float(spec.sharpness)
        )
        guard result == kvImageNoError, let image = softened.makeImage() else { return false }
        context.saveGState()
        context.clip(to: spec.clip)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
        return true
    }

    func soften(
        source: inout vImage_Buffer, destination: inout vImage_Buffer, scaledRadius: CGFloat, sharpness: Float
    ) -> vImage_Error {
        guard scaledRadius > 0.0001 else { return kvImageInvalidParameter }
        let clampedSharpness = max(0 as Float, min(1 as Float, sharpness))
        let effectiveRadius = scaledRadius * CGFloat(1 - clampedSharpness)
        if effectiveRadius <= 0.02 {
            // 光学变焦半径收缩到亚像素极值以下时零失真原样输出，消除末段突跳并确保与原生字形比特一致。
            return copyBuffer(from: &source, to: &destination)
        }
        let flags = vImage_Flags(kvImageEdgeExtend)
        let roundedRadius = Int(effectiveRadius.rounded())
        if clampedSharpness == 0, abs(effectiveRadius - effectiveRadius.rounded()) < 0.001, roundedRadius >= 1 {
            let size = UInt32(roundedRadius * 2 + 1)
            return vImageTentConvolve_ARGB8888(&source, &destination, nil, 0, 0, size, size, nil, flags)
        }
        // 以连续收缩的光学半径构造可分离三角核，杜绝中心冲激与三角核交叉产生的十字鬼影。
        let radius = max(1, Int(ceil(effectiveRadius)))
        let size = UInt32(radius * 2 + 1)
        let span = Float(effectiveRadius) + 1
        let raw = (-radius...radius).map { max(0 as Float, span - Float(abs($0))) }
        let sum = raw.reduce(0, +)
        guard sum > 0 else { return kvImageInvalidParameter }
        let kernel = raw.map { $0 / sum }
        return vImageSepConvolve_ARGB8888(&source, &destination, nil, 0, 0, kernel, size, kernel, size, 0, nil, flags)
    }

    private func copyBuffer(from source: inout vImage_Buffer, to destination: inout vImage_Buffer) -> vImage_Error {
        guard source.width == destination.width, source.height == destination.height else { return kvImageInvalidParameter }
        let rows = Int(source.height)
        if source.rowBytes == destination.rowBytes {
            memcpy(destination.data, source.data, source.rowBytes * rows)
        } else {
            let bytesPerRow = min(source.rowBytes, destination.rowBytes)
            for row in 0..<rows {
                memcpy(destination.data.advanced(by: row * destination.rowBytes),
                       source.data.advanced(by: row * source.rowBytes), bytesPerRow)
            }
        }
        return kvImageNoError
    }

    private func makeBitmap(in pixels: CGRect) -> CGContext? {
        CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                  bytesPerRow: 0, space: Self.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
    }
}
