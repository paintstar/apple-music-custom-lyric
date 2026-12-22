import Accelerate
import AppKit
import ShinLyricsEngine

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

        func with(clozeHiddenRanges: [NSRange]? = nil, releaseFactor: CGFloat? = nil) -> KaraokeOverlay {
            KaraokeOverlay(
                originalRange: originalRange,
                wordProgresses: wordProgresses,
                playedColor: playedColor,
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
            if oldValue != focusedRanges { firstTextView?.needsDisplay = true }
        }
    }

    /// 活跃行逐字扫词叠加层（默认空数组）；无论是否开启非当前行模糊均可独立生效。
    var karaokeOverlays: [KaraokeOverlay] = []

    /// 标记正在绘制已唱色叠加层（前沿带或回落淡出），防止重复绘制生词下划线。
    var isDrawingKaraokeHighlightPass = false

    var hasActiveTextSelection: Bool {
        firstTextView?.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) == true
    }

    override func drawGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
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

    func drawBaseGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }

    private func drawManagedGlyphs(_ glyphs: NSRange, at origin: NSPoint) -> Bool {
        if blurRadius > 0, focusedRanges != nil, drawFocusedGlyphs(glyphs, at: origin) {
            return true
        }
        guard !karaokeOverlays.isEmpty,
              !hasActiveTextSelection,
              let context = NSGraphicsContext.current?.cgContext else {
            return false
        }
        drawGlyphsWithKaraoke(glyphs, at: origin, context: context)
        return true
    }

    private func drawFocusedGlyphs(_ glyphs: NSRange, at origin: NSPoint) -> Bool {
        guard blurRadius > 0, let focusedRanges, let textView = firstTextView,
              !hasActiveTextSelection,
              let container = textView.textContainer, let context = NSGraphicsContext.current?.cgContext else {
            return false
        }

        let visibleClip = context.boundingBoxOfClipPath.intersection(textView.visibleRect)
        guard !visibleClip.isEmpty, !visibleClip.isInfinite else { return false }
        let pad = ceil(blurRadius)
        let paddedClip = visibleClip.insetBy(dx: -pad, dy: -pad)
        let visibleGlyphs = glyphRange(
            forBoundingRectWithoutAdditionalLayout: paddedClip.offsetBy(dx: -origin.x, dy: -origin.y), in: container
        )
        guard visibleGlyphs.length > 0 else { return false }
        let visibleCharacters = characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        let focusedGlyphs: [(range: NSRange, sharpness: Double)] = focusedRanges.compactMap { focus in
            let overlapping = NSIntersectionRange(focus.characters, visibleCharacters)
            guard overlapping.length > 0 else { return nil }
            return (glyphRange(forCharacterRange: overlapping, actualCharacterRange: nil), focus.sharpness)
        }

        let softenedGlyphs = unfocusedGlyphs(in: visibleGlyphs, excluding: focusedGlyphs.map(\.range))
        let softenedClip = glyphClip(softenedGlyphs, at: origin, visible: visibleClip)
        guard softenedClip.isEmpty || drawSoftenedGlyphs(
            softenedGlyphs, at: origin, clip: softenedClip, sharpness: 0, context: context
        ) else {
            return false
        }
        for focus in focusedGlyphs {
            if focus.sharpness < 1 {
                let wavePad: CGFloat = karaokeOverlays.isEmpty ? 0 : 16
                let rowClip = glyphClip([focus.range], at: origin, visible: visibleClip, extraPad: wavePad)
                if rowClip.isEmpty || drawSoftenedGlyphs(
                    [focus.range], at: origin, clip: rowClip, sharpness: focus.sharpness,
                    context: context, extraPad: wavePad
                ) { continue }
            }
            let sharp = NSIntersectionRange(focus.range, glyphs)
            if sharp.length > 0 { drawGlyphsWithKaraoke(sharp, at: origin, context: context) }
        }
        return true
    }

    private func glyphClip(_ ranges: [NSRange], at origin: NSPoint, visible: CGRect, extraPad: CGFloat = 0) -> CGRect {
        // 为实际字形和柔化边缘分配位图，短句和未填满视口时省掉留白。
        var bounds = CGRect.null
        for range in ranges {
            enumerateLineFragments(forGlyphRange: range) { _, used, _, _, _ in
                bounds = bounds.union(used)
            }
        }
        let pad = ceil(blurRadius) + extraPad
        return bounds.offsetBy(dx: origin.x, dy: origin.y)
            .insetBy(dx: -pad, dy: -pad).intersection(visible)
    }

    private func unfocusedGlyphs(in visible: NSRange, excluding focused: [NSRange]) -> [NSRange] {
        var softened: [NSRange] = []
        var start = visible.location
        for range in focused {
            let clipped = NSIntersectionRange(range, visible)
            guard clipped.length > 0 else { continue }
            if clipped.location > start { softened.append(NSRange(location: start, length: clipped.location - start)) }
            start = max(start, NSMaxRange(clipped))
        }
        if start < NSMaxRange(visible) { softened.append(NSRange(location: start, length: NSMaxRange(visible) - start)) }
        return softened
    }

    private func drawSoftenedGlyphs(
        _ ranges: [NSRange], at origin: NSPoint, clip: CGRect, sharpness: Double,
        context: CGContext, extraPad: CGFloat = 0
    ) -> Bool {
        // 裁切边缘对齐到设备像素，过渡中的位图与最终原生字形使用相同的像素相位。
        let pad = ceil(blurRadius) + extraPad
        let deviceRect = context.convertToDeviceSpace(clip.insetBy(dx: -pad, dy: -pad)).integral
        guard !deviceRect.isEmpty, !deviceRect.isInfinite,
              let bitmap = makeBitmap(in: deviceRect), let softened = makeBitmap(in: deviceRect),
              let sourceData = bitmap.data, let destinationData = softened.data else { return false }
        let rect = context.convertToUserSpace(deviceRect)
        let scale = deviceRect.width / rect.width
        let scaledRadius = blurRadius * scale
        guard scaledRadius > 0.0001 else { return false }
        bitmap.translateBy(x: -rect.minX * scale, y: rect.maxY * scale)
        bitmap.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        for range in ranges { drawGlyphsWithKaraoke(range, at: origin, context: bitmap) }
        NSGraphicsContext.restoreGraphicsState()

        var source = vImage_Buffer(data: sourceData, height: vImagePixelCount(bitmap.height),
                                   width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
        var destination = vImage_Buffer(data: destinationData, height: vImagePixelCount(softened.height),
                                        width: vImagePixelCount(softened.width), rowBytes: softened.bytesPerRow)
        let result = soften(source: &source, destination: &destination, scaledRadius: scaledRadius, sharpness: Float(sharpness))
        guard result == kvImageNoError, let image = softened.makeImage() else { return false }
        context.saveGState()
        context.clip(to: clip)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
        return true
    }

    private func soften(
        source: inout vImage_Buffer, destination: inout vImage_Buffer, scaledRadius: CGFloat, sharpness: Float
    ) -> vImage_Error {
        guard scaledRadius > 0.0001 else { return kvImageInvalidParameter }
        let flags = vImage_Flags(kvImageEdgeExtend)
        let roundedRadius = Int(scaledRadius.rounded())
        if sharpness == 0, abs(scaledRadius - scaledRadius.rounded()) < 0.001, roundedRadius >= 1 {
            let size = UInt32(roundedRadius * 2 + 1)
            return vImageTentConvolve_ARGB8888(&source, &destination, nil, 0, 0, size, size, nil, flags)
        }
        // 在完整三角核与原像素之间连续调节权重，并兼容小数像素半径，每帧只有一个字形图像。
        let radius = max(1, Int(ceil(scaledRadius)))
        let size = UInt32(radius * 2 + 1)
        let span = Float(scaledRadius) + 1
        let raw = (-radius...radius).map { max(0 as Float, span - Float(abs($0))) }
        let sum = raw.reduce(0, +)
        guard sum > 0 else { return kvImageInvalidParameter }
        var kernel = raw.map { ($0 / sum) * (1 - sharpness) }
        kernel[radius] += sharpness
        return vImageSepConvolve_ARGB8888(&source, &destination, nil, 0, 0, kernel, size, kernel, size, 0, nil, flags)
    }

    private func makeBitmap(in pixels: CGRect) -> CGContext? {
        CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                  bytesPerRow: 0, space: Self.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
    }
}
