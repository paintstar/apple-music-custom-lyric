import AppKit

/// `KaraokeSweepGeometry` 的绘制实现：同位移快路径字形合并、物理行统一 `scaleAnchorY` 微膨胀、水平防挤补偿与前沿追光。
@MainActor
extension KaraokeSweepGeometry {
    /// 合并相邻、同位移且无强调缩放的字形片，使静止或已回舒词段维持单次 `drawGlyphs` 快路径。
    static func drawGroups(_ pieces: [KaraokeGlyphPiece]) -> [[KaraokeGlyphPiece]] {
        var groups: [[KaraokeGlyphPiece]] = []
        for piece in pieces {
            if let last = groups.last?.last,
               last.emphasisGlyphs.isEmpty, piece.emphasisGlyphs.isEmpty,
               NSMaxRange(last.glyphRange) == piece.glyphRange.location,
               abs(last.liftY - piece.liftY) < 0.005 {
                groups[groups.count - 1].append(piece)
            } else {
                groups.append([piece])
            }
        }
        return groups
    }

    static func drawGroup(
        _ group: [KaraokeGlyphPiece],
        scaleAnchorY: CGFloat,
        in context: CGContext,
        options: KaraokeDrawOptions,
        draw: (NSRange) -> Void
    ) {
        guard let first = group.first, let last = group.last else { return }
        if group.count == 1, !first.emphasisGlyphs.isEmpty {
            drawEmphasis(first, scaleAnchorY: scaleAnchorY, in: context, options: options, draw: draw)
            return
        }
        let glyphs = NSRange(
            location: first.glyphRange.location,
            length: NSMaxRange(last.glyphRange) - first.glyphRange.location
        )
        guard abs(first.liftY) > 0.001 else {
            draw(glyphs)
            return
        }
        context.saveGState()
        context.translateBy(x: 0, y: first.liftY)
        draw(glyphs)
        context.restoreGState()
    }

    /// 强调长音字符绘制：同一物理行内 100% 共享恒定 `scaleAnchorY` 垂直基准线，杜绝高低字母基线错位，
    /// 并按字符局部 `glow` 施加清透的前沿波峰追光（已唱过远端字符无阴影，保持锐利纯白）。
    static func drawEmphasis(
        _ piece: KaraokeGlyphPiece,
        scaleAnchorY: CGFloat,
        in context: CGContext,
        options: KaraokeDrawOptions,
        draw: (NSRange) -> Void
    ) {
        let hasGlow = options.includeGlow && piece.glow > KaraokeWaveEnvelope.minimumVisibleGlow
        let viewAnchorY = options.origin.y + scaleAnchorY
        context.saveGState()
        if hasGlow {
            let shadowAlpha = min(1, KaraokeWaveEnvelope.glowShadowAlphaFactor * piece.glow)
            context.setShadow(
                offset: .zero,
                blur: KaraokeWaveEnvelope.glowBlur(
                    fontSize: options.fontSize,
                    glow: piece.glow,
                    isBackground: options.isBackground
                ),
                color: NSColor.white.withAlphaComponent(shadowAlpha).cgColor
            )
        }
        for glyph in piece.emphasisGlyphs {
            let viewRect = glyph.rect.offsetBy(dx: options.origin.x, dy: options.origin.y)
            let pivotX = clampedScalePivotX(
                for: viewRect,
                scale: glyph.scale,
                safeHorizontalBounds: options.safeHorizontalBounds
            )
            let offsetX = clampedHorizontalOffset(
                glyph.offsetX,
                for: viewRect,
                pivotX: pivotX,
                scale: glyph.scale,
                safeHorizontalBounds: options.safeHorizontalBounds
            )
            context.saveGState()
            context.translateBy(x: pivotX + offsetX, y: viewAnchorY + piece.liftY)
            context.scaleBy(x: glyph.scale, y: glyph.scale)
            context.translateBy(x: -pivotX, y: -viewAnchorY)
            draw(glyph.glyphRange)
            context.restoreGState()
        }
        context.restoreGState()
    }

    static func drawMaskedBand(
        _ pieces: [KaraokeGlyphPiece],
        plan: KaraokeLinePlan,
        in context: CGContext,
        options: KaraokeDrawOptions,
        draw: (NSRange) -> Void
    ) {
        guard let gradient = featherMaskGradient else { return }
        var bounds = CGRect.null
        var maxGlow: CGFloat = 0
        var maxLift: CGFloat = 0
        for piece in pieces {
            bounds = bounds.union(piece.rect)
            maxGlow = max(maxGlow, options.includeGlow ? piece.glow : 0)
            maxLift = max(maxLift, abs(piece.liftY))
        }
        guard !bounds.isNull else { return }
        let blur = maxGlow > KaraokeWaveEnvelope.minimumVisibleGlow
            ? KaraokeWaveEnvelope.glowBlur(fontSize: options.fontSize, glow: maxGlow, isBackground: options.isBackground)
            : 0
        let horizontalExtra = options.fontSize * (
            KaraokeWaveEnvelope.emphasisMaxScaleDelta + KaraokeWaveEnvelope.emphasisMaxHorizontalShiftRatio
        )
        let pad = max(
            KaraokeWaveEnvelope.minimumTransparencyLayerPadding,
            ceil(maxLift + blur * 2 + horizontalExtra + 2)
        )
        let layerRect = bounds.offsetBy(dx: options.origin.x, dy: options.origin.y).insetBy(dx: -pad, dy: -pad)
        let center = plan.frontX + options.origin.x
        let half = max(0.5, plan.featherWidth / 2)

        context.saveGState()
        context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
        for group in drawGroups(pieces) {
            drawGroup(group, scaleAnchorY: plan.scaleAnchorY, in: context, options: options, draw: draw)
        }
        // 行级五次平滑宽柔边：所有前沿带字形共用同一条渐变遮罩，跨词跨字符零断裂。
        context.setBlendMode(.destinationIn)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: center - half, y: layerRect.midY),
            end: CGPoint(x: center + half, y: layerRect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        context.endTransparencyLayer()
        context.restoreGState()
    }

    /// 右对齐或贴边行放大时收紧水平缩放支点，避免字形越过文本容器安全边界。
    static func clampedScalePivotX(
        for viewRect: CGRect,
        scale: CGFloat,
        safeHorizontalBounds: ClosedRange<CGFloat>?
    ) -> CGFloat {
        guard let bounds = safeHorizontalBounds, scale > 1.0005, viewRect.width > 0 else { return viewRect.midX }
        let extraHalf = viewRect.width * 0.5 * (scale - 1.0)
        var pivotX = viewRect.midX
        if viewRect.minX - extraHalf < bounds.lowerBound {
            let maxPivot = (scale * viewRect.minX - bounds.lowerBound) / (scale - 1.0)
            pivotX = min(pivotX, max(viewRect.minX, maxPivot))
        }
        if viewRect.maxX + extraHalf > bounds.upperBound {
            let minPivot = (scale * viewRect.maxX - bounds.upperBound) / (scale - 1.0)
            pivotX = max(pivotX, min(viewRect.maxX, minPivot))
        }
        return min(max(pivotX, viewRect.minX), viewRect.maxX)
    }

    /// 在安全水平边界内约束字符微张水平呼吸位移 `dx`，绝不越界裁切。
    static func clampedHorizontalOffset(
        _ offsetX: CGFloat,
        for viewRect: CGRect,
        pivotX: CGFloat,
        scale: CGFloat,
        safeHorizontalBounds: ClosedRange<CGFloat>?
    ) -> CGFloat {
        guard abs(offsetX) > 0.0001 else { return 0 }
        guard let bounds = safeHorizontalBounds else { return offsetX }
        let scaledMinX = pivotX + scale * (viewRect.minX - pivotX)
        let scaledMaxX = pivotX + scale * (viewRect.maxX - pivotX)
        let availableWidth = bounds.upperBound - bounds.lowerBound
        guard availableWidth >= scaledMaxX - scaledMinX else { return 0 }
        return min(max(offsetX, bounds.lowerBound - scaledMinX), bounds.upperBound - scaledMaxX)
    }
}
