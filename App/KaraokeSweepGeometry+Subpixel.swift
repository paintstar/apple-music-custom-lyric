import AppKit

/// `KaraokeSweepGeometry` 的亚像素离屏位图桥接扩展：
/// - macOS 14+ / 26 的 layer-backed `NSView.draw(_:)` 收到的是 `NSViewBackingLayer` 的 `CGDisplayListContext`
///   （`context.data == nil`），CoreAnimation / Metal 在光栅化显示列表字形时会强制将垂直坐标量化为整设备像素，
///   完全忽略 `setShouldSubpixelQuantizeFonts(false)`，导致缓慢上浮或错峰滚动出现明显的整像素硬跳顿挫；
/// - 将目标绘制区域按设备像素对齐到紧致 `CGBitmapContext` 中完成真正的亚像素字形光栅化，再以
///   `interpolationQuality = .none` 1:1 回贴到原 `CGContext`，消除整像素跳格且与 `drawSoftenedGlyphs` 共享同一光栅器；
/// - 若当前 `context` 已是 `CGBitmapContext`（`context.data != nil`，如柔焦离屏位图、嵌套调用或 CPU 离屏测试），
///   零拷贝直通原上下文，避免重复开辟位图。
@MainActor
extension KaraokeSweepGeometry {
    private static let subpixelBitmapColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let maxSubpixelBitmapDimension = 8_192

    static func drawInSubpixelBitmapIfNeeded(
        userBounds: CGRect,
        clipPadding: CGFloat = 0,
        in context: CGContext,
        drawContent: (CGContext) -> Void
    ) {
        if context.data != nil {
            drawContent(context)
            return
        }

        var clippedBounds = userBounds
        let clipBox = context.boundingBoxOfClipPath
        if !clipBox.isNull, !clipBox.isInfinite, !clipBox.isEmpty {
            clippedBounds = userBounds.intersection(clipBox.insetBy(dx: -clipPadding, dy: -clipPadding))
        }
        guard !clippedBounds.isNull, !clippedBounds.isEmpty else { return }

        let deviceRect = context.convertToDeviceSpace(clippedBounds).integral
        guard !deviceRect.isNull, !deviceRect.isEmpty, !deviceRect.isInfinite else {
            drawContent(context)
            return
        }
        let pixelWidth = Int(deviceRect.width)
        let pixelHeight = Int(deviceRect.height)
        guard pixelWidth >= 1, pixelWidth <= maxSubpixelBitmapDimension,
              pixelHeight >= 1, pixelHeight <= maxSubpixelBitmapDimension else {
            drawContent(context)
            return
        }

        let userRect = context.convertToUserSpace(deviceRect)
        guard userRect.width > 0.001, userRect.height > 0.001 else {
            drawContent(context)
            return
        }
        let scaleX = deviceRect.width / userRect.width
        let scaleY = deviceRect.height / userRect.height
        guard let bitmap = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: subpixelBitmapColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            drawContent(context)
            return
        }

        bitmap.translateBy(x: -userRect.minX * scaleX, y: userRect.maxY * scaleY)
        bitmap.scaleBy(x: scaleX, y: -scaleY)
        configureSubpixelTextRendering(in: bitmap)

        do {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
            drawContent(bitmap)
        }

        guard let image = bitmap.makeImage() else { return }
        context.saveGState()
        context.translateBy(x: userRect.minX, y: userRect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: userRect.size))
        context.restoreGState()
    }
}
