import AppKit

/// `KaraokeSweepGeometry` 的单通道绘制与物理行字形片组装：
/// - `drawGroups` 相对首片 `first.liftY`（`< 0.002`）合并相邻无缩放片，消除链式漂移；
/// - `.band` 透明层内先单次绘制纯白字形建立单通道抗锯齿 alpha，再用 `.sourceIn` 线性渐变着色，彻底杜绝双倍边缘发胖；
/// - 强调长音在主面板 `.band` 阶段先以 `.destinationOut` 绘制纯外部柔白光晕，再叠加单通道渐变字形，零重影零染灰。
@MainActor
extension KaraokeSweepGeometry {
    private struct BandLayerGeometry {
        let rect: CGRect
        let center: CGFloat
        let half: CGFloat
    }

    private struct GapGlyphSpan {
        let chars: NSRange
        let glyphs: NSRange
        let rect: CGRect
    }

    /// 合并相邻、与首片同位移（`< 0.002`）且无强调缩放的字形片，消除多词链式漂移并维持单次 `drawGlyphs` 快路径。
    static func drawGroups(_ pieces: [KaraokeGlyphPiece]) -> [[KaraokeGlyphPiece]] {
        var groups: [[KaraokeGlyphPiece]] = []
        for piece in pieces {
            if let group = groups.last, let first = group.first, let last = group.last,
               last.emphasisGlyphs.isEmpty, piece.emphasisGlyphs.isEmpty,
               NSMaxRange(last.glyphRange) == piece.glyphRange.location,
               abs(first.liftY - piece.liftY) < 0.002 {
                groups[groups.count - 1].append(piece)
            } else {
                groups.append([piece])
            }
        }
        return groups
    }

    /// 将 `.band` 字形片按相连且 `(sweepFrontX, sweepFeatherWidth)` 一致分组，常规仅 1 组（单透明层）。
    static func bandRuns(_ pieces: [KaraokeGlyphPiece]) -> [[KaraokeGlyphPiece]] {
        var runs: [[KaraokeGlyphPiece]] = []
        for piece in pieces {
            if let last = runs.last?.last,
               abs(last.sweepFrontX - piece.sweepFrontX) < 0.05,
               abs(last.sweepFeatherWidth - piece.sweepFeatherWidth) < 0.05 {
                runs[runs.count - 1].append(piece)
            } else {
                runs.append([piece])
            }
        }
        return runs
    }

    /// 在 sRGB 色彩空间下线性插值两个颜色（供退场态单次绘制与 `.band` 颜色渐变共用）。
    static func blendedColor(from start: NSColor, to end: NSColor, fraction: CGFloat) -> NSColor {
        let t = min(max(fraction, 0), 1)
        if t <= 0.001 { return start }
        if t >= 0.999 { return end }
        let s = start.usingColorSpace(.sRGB) ?? start
        let e = end.usingColorSpace(.sRGB) ?? end
        return NSColor(
            srgbRed: s.redComponent + (e.redComponent - s.redComponent) * t,
            green: s.greenComponent + (e.greenComponent - s.greenComponent) * t,
            blue: s.blueComponent + (e.blueComponent - s.blueComponent) * t,
            alpha: s.alphaComponent + (e.alphaComponent - s.alphaComponent) * t
        )
    }

    private static func bandColorGradient(played: NSColor, unplayed: NSColor) -> CGGradient? {
        let space = CGColorSpaceCreateDeviceRGB()
        let p = played.usingColorSpace(.sRGB) ?? played
        let u = unplayed.usingColorSpace(.sRGB) ?? unplayed
        let stops = KaraokeWaveEnvelope.featherStops()
        let colors = stops.map { stop -> CGColor in
            let w = stop.alpha
            return CGColor(colorSpace: space, components: [
                u.redComponent + (p.redComponent - u.redComponent) * w,
                u.greenComponent + (p.greenComponent - u.greenComponent) * w,
                u.blueComponent + (p.blueComponent - u.blueComponent) * w,
                u.alphaComponent + (p.alphaComponent - u.alphaComponent) * w
            ])!
        } as CFArray
        return CGGradient(colorsSpace: space, colors: colors, locations: stops.map(\.location))
    }

    static func drawGroup(
        _ group: [KaraokeGlyphPiece], scaleAnchorY: CGFloat,
        in context: CGContext, options: KaraokeDrawOptions, draw: (NSRange) -> Void
    ) {
        guard let first = group.first, let last = group.last else { return }
        if group.count == 1, !first.emphasisGlyphs.isEmpty {
            drawEmphasis(first, scaleAnchorY: scaleAnchorY, in: context, options: options, draw: draw)
            return
        }
        let glyphs = NSRange(location: first.glyphRange.location, length: NSMaxRange(last.glyphRange) - first.glyphRange.location)
        guard abs(first.liftY) > 0.0001 else { draw(glyphs); return }
        context.saveGState()
        context.translateBy(x: 0, y: first.liftY)
        draw(glyphs)
        context.restoreGState()
    }

    /// 强调长音字符绘制：同一物理行内 100% 共享恒定 `scaleAnchorY` 垂直基准线，按局部 `glow` 施加清透柔白光晕。
    static func drawEmphasis(
        _ piece: KaraokeGlyphPiece, scaleAnchorY: CGFloat,
        in context: CGContext, options: KaraokeDrawOptions, draw: (NSRange) -> Void
    ) {
        let hasGlow = options.includeGlow && piece.glow > KaraokeWaveEnvelope.minimumVisibleGlow
        let viewAnchorY = options.origin.y + scaleAnchorY
        context.saveGState()
        if hasGlow {
            let shadowAlpha = min(1, KaraokeWaveEnvelope.glowShadowAlphaFactor * piece.glow)
            context.setShadow(
                offset: .zero,
                blur: KaraokeWaveEnvelope.glowBlur(fontSize: options.fontSize, glow: piece.glow, isBackground: options.isBackground),
                color: NSColor.white.withAlphaComponent(shadowAlpha).cgColor
            )
        }
        for glyph in piece.emphasisGlyphs {
            let viewRect = glyph.rect.offsetBy(dx: options.origin.x, dy: options.origin.y)
            let pivotX = clampedScalePivotX(for: viewRect, scale: glyph.scale, safeHorizontalBounds: options.safeHorizontalBounds)
            let offsetX = clampedHorizontalOffset(
                glyph.offsetX, for: viewRect, pivotX: pivotX, scale: glyph.scale, safeHorizontalBounds: options.safeHorizontalBounds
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

    /// 单通道 `.band` 绘制：必要时先绘纯外部柔白光晕，再在单透明层内以纯白绘字形并 `.sourceIn` 填充五次平滑颜色渐变。
    static func drawSinglePassBand(
        _ pieces: [KaraokeGlyphPiece], plan: KaraokeLinePlan,
        in context: CGContext, options: KaraokeDrawOptions, hooks: KaraokeDrawHooks
    ) {
        if options.includeGlow {
            let glowing = pieces.filter { !$0.emphasisGlyphs.isEmpty && $0.glow > KaraokeWaveEnvelope.minimumVisibleGlow }
            if !glowing.isEmpty {
                hooks.beginColor(.white)
                for run in bandRuns(glowing) {
                    let req = BandLayerRequest(run: run, plan: plan, mode: .pureExternalGlow)
                    drawBandLayer(req, in: context, options: options) { hooks.drawPlayed($0, true) }
                }
                hooks.endColor()
            }
        }
        hooks.beginColor(.white)
        let maskOptions = options.withGlow(false)
        for run in bandRuns(pieces) {
            let req = BandLayerRequest(run: run, plan: plan, mode: .sourceInColor)
            drawBandLayer(req, in: context, options: maskOptions) { hooks.drawPlayed($0, true) }
        }
        hooks.endColor()
    }

    /// 供悬浮窗 `drawGlowOverlay` 在黑投影外叠加柔边裁剪白光。
    static func drawMaskedBand(
        _ pieces: [KaraokeGlyphPiece], plan: KaraokeLinePlan,
        in context: CGContext, options: KaraokeDrawOptions, draw: (NSRange) -> Void
    ) {
        for run in bandRuns(pieces) {
            let req = BandLayerRequest(run: run, plan: plan, mode: .destinationInAlpha)
            drawBandLayer(req, in: context, options: options, draw: draw)
        }
    }

    private enum BandLayerMode { case sourceInColor, pureExternalGlow, destinationInAlpha }
    private struct BandLayerRequest { let run: [KaraokeGlyphPiece]; let plan: KaraokeLinePlan; let mode: BandLayerMode }

    private static func drawBandLayer(
        _ req: BandLayerRequest, in context: CGContext, options: KaraokeDrawOptions, draw: (NSRange) -> Void
    ) {
        let run = req.run, plan = req.plan, mode = req.mode
        let includeGlowPad = mode == .pureExternalGlow || (mode == .destinationInAlpha && options.includeGlow)
        guard let geo = bandLayerGeometry(for: run, plan: plan, options: options, includeGlowPadding: includeGlowPad) else { return }
        let gradient: CGGradient?
        switch mode {
        case .sourceInColor: gradient = bandColorGradient(played: options.playedColor, unplayed: options.unplayedColor)
        case .pureExternalGlow, .destinationInAlpha: gradient = featherMaskGradient
        }
        guard let gradient else { return }

        context.saveGState()
        context.beginTransparencyLayer(in: geo.rect, auxiliaryInfo: nil)
        configureSubpixelTextRendering(in: context)
        if mode == .pureExternalGlow {
            for piece in run {
                drawEmphasis(piece, scaleAnchorY: plan.scaleAnchorY, in: context, options: options.withGlow(true), draw: draw)
            }
            context.setBlendMode(.destinationOut)
            for piece in run {
                drawEmphasis(piece, scaleAnchorY: plan.scaleAnchorY, in: context, options: options.withGlow(false), draw: draw)
            }
            context.setBlendMode(.destinationIn)
        } else {
            for group in drawGroups(run) {
                drawGroup(group, scaleAnchorY: plan.scaleAnchorY, in: context, options: options, draw: draw)
            }
            context.setBlendMode(mode == .sourceInColor ? .sourceIn : .destinationIn)
        }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: geo.center - geo.half, y: geo.rect.midY),
            end: CGPoint(x: geo.center + geo.half, y: geo.rect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func bandLayerGeometry(
        for run: [KaraokeGlyphPiece], plan: KaraokeLinePlan,
        options: KaraokeDrawOptions, includeGlowPadding: Bool
    ) -> BandLayerGeometry? {
        guard let first = run.first else { return nil }
        var bounds = CGRect.null
        var maxGlow: CGFloat = 0
        var maxLift: CGFloat = 0
        for piece in run {
            bounds = bounds.union(piece.rect)
            maxGlow = max(maxGlow, includeGlowPadding ? piece.glow : 0)
            maxLift = max(maxLift, abs(piece.liftY))
        }
        guard !bounds.isNull else { return nil }
        let blur = maxGlow > KaraokeWaveEnvelope.minimumVisibleGlow
            ? KaraokeWaveEnvelope.glowBlur(fontSize: options.fontSize, glow: maxGlow, isBackground: options.isBackground) : 0
        let horizontalExtra = options.fontSize * (
            KaraokeWaveEnvelope.emphasisMaxScaleDelta + KaraokeWaveEnvelope.emphasisMaxHorizontalShiftRatio
        )
        let pad = max(KaraokeWaveEnvelope.minimumTransparencyLayerPadding, ceil(maxLift + blur * 2 + horizontalExtra + 2))
        let layerRect = bounds.offsetBy(dx: options.origin.x, dy: options.origin.y).insetBy(dx: -pad, dy: -pad)
        let usesPieceFront = first.sweepFeatherWidth > 0.01
        let center = (usesPieceFront ? first.sweepFrontX : plan.frontX) + options.origin.x
        let half = max(0.5, (usesPieceFront ? first.sweepFeatherWidth : plan.featherWidth) / 2)
        return BandLayerGeometry(rect: layerRect, center: center, half: half)
    }

    static func clampedScalePivotX(
        for viewRect: CGRect, scale: CGFloat, safeHorizontalBounds: ClosedRange<CGFloat>?
    ) -> CGFloat {
        guard let bounds = safeHorizontalBounds, scale > 1.0005, viewRect.width > 0 else { return viewRect.midX }
        let extraHalf = viewRect.width * 0.5 * (scale - 1.0)
        var pivotX = viewRect.midX
        if viewRect.minX - extraHalf < bounds.lowerBound {
            pivotX = min(pivotX, max(viewRect.minX, (scale * viewRect.minX - bounds.lowerBound) / (scale - 1.0)))
        }
        if viewRect.maxX + extraHalf > bounds.upperBound {
            pivotX = max(pivotX, min(viewRect.maxX, (scale * viewRect.maxX - bounds.upperBound) / (scale - 1.0)))
        }
        return min(max(pivotX, viewRect.minX), viewRect.maxX)
    }

    static func clampedHorizontalOffset(
        _ offsetX: CGFloat, for viewRect: CGRect, pivotX: CGFloat,
        scale: CGFloat, safeHorizontalBounds: ClosedRange<CGFloat>?
    ) -> CGFloat {
        guard abs(offsetX) > 0.0001 else { return 0 }
        guard let bounds = safeHorizontalBounds else { return offsetX }
        let scaledMinX = pivotX + scale * (viewRect.minX - pivotX)
        let scaledMaxX = pivotX + scale * (viewRect.maxX - pivotX)
        guard bounds.upperBound - bounds.lowerBound >= scaledMaxX - scaledMinX else { return 0 }
        return min(max(offsetX, bounds.lowerBound - scaledMinX), bounds.upperBound - scaledMaxX)
    }
}

// MARK: - 物理折行字形片组装、间隙标点衔接与词内覆盖单调保护

@MainActor
extension KaraokeSweepGeometry {
    static func linePieces(wordStates: [WordState], env: LinePieceEnvironment) -> [KaraokeGlyphPiece] {
        var glyphCursor = env.line.glyphRange.location
        var pieces: [KaraokeGlyphPiece] = []
        for segment in segments(in: env.line, wordStates: wordStates) {
            if let wordIndex = segment.wordIndex {
                let state = wordStates[wordIndex]
                var wordPieces: [KaraokeGlyphPiece] = []
                for (subRange, isHidden) in splitHidden(segment.characterRange, hidden: env.hidden) {
                    if !isHidden, !state.characterSlices.isEmpty {
                        appendCharacterWavePieces(
                            in: subRange, state: state, env: env, glyphCursor: &glyphCursor, into: &wordPieces
                        )
                    } else if let piece = makeSingleWordPiece(
                        in: subRange, isHidden: isHidden, state: state, env: env, cursor: &glyphCursor
                    ) {
                        wordPieces.append(piece)
                    }
                }
                if state.phase == .sweeping, wordPieces.count > 1 { enforceMonotonicCoverage(within: &wordPieces) }
                pieces.append(contentsOf: wordPieces)
            } else {
                appendGapPieces(segment: segment, wordStates: wordStates, env: env, glyphCursor: &glyphCursor, into: &pieces)
            }
        }
        let lineGlyphEnd = NSMaxRange(env.line.glyphRange)
        if glyphCursor < lineGlyphEnd {
            let remaining = NSRange(location: glyphCursor, length: lineGlyphEnd - glyphCursor)
            let chars = env.context.layoutManager.characterRange(forGlyphRange: remaining, actualGlyphRange: nil)
            let rect = env.context.layoutManager.boundingRect(forGlyphRange: remaining, in: env.context.textContainer)
            pieces.append(KaraokeGlyphPiece(
                characterRange: NSIntersectionRange(chars, env.line.characterRange), glyphRange: remaining, rect: rect,
                liftY: pieces.last?.liftY ?? 0, coverage: pieces.last?.coverage == .lit ? .lit : .unlit,
                isHidden: false, glow: 0, emphasisGlyphs: [],
                sweepFrontX: pieces.last?.sweepFrontX ?? 0, sweepFeatherWidth: pieces.last?.sweepFeatherWidth ?? 0
            ))
        }
        return pieces
    }

    private static func appendCharacterWavePieces(
        in visibleRange: NSRange, state: WordState, env: LinePieceEnvironment,
        glyphCursor: inout Int, into pieces: inout [KaraokeGlyphPiece]
    ) {
        let wordFront = state.front(onLine: env.lineIndex, axis: env.axis)
        let allowShift = state.metrics.coreCharacterCount > 1
        for slice in state.characterSlices {
            let overlap = NSIntersectionRange(slice.characterRange, visibleRange)
            guard overlap.length > 0 else { continue }
            let rawGlyphs = env.context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil)
            let glyphs = clippedGlyphs(rawGlyphs, within: env.line.glyphRange, cursor: &glyphCursor)
            guard glyphs.length > 0 else { continue }
            let rect = env.context.layoutManager.boundingRect(forGlyphRange: glyphs, in: env.context.textContainer)
            if slice.isTrailingPunctuation {
                let cov = wordCoverage(for: rect, phase: state.phase, front: wordFront)
                pieces.append(KaraokeGlyphPiece(
                    characterRange: overlap, glyphRange: glyphs, rect: rect, liftY: slice.liftY, coverage: cov,
                    isHidden: false, glow: 0, emphasisGlyphs: [], sweepFrontX: wordFront.x, sweepFeatherWidth: wordFront.feather
                ))
                continue
            }
            let spatial = spatialWeight(for: rect, phase: state.phase, front: wordFront)
            let effectiveScale = 1 + (slice.scale - 1) * spatial
            let effectiveGlow = slice.glow * spatial
            let wordMidX = state.wordMidXByLine[env.lineIndex] ?? rect.midX
            let offsetX = allowShift
                ? KaraokeWaveEnvelope.emphasisHorizontalOffset(
                    characterMidX: rect.midX, wordMidX: wordMidX, scale: effectiveScale, fontSize: env.context.fontSize
                ) : 0
            let cov = wordCoverage(
                for: rect, phase: state.phase, front: wordFront,
                glyphTransform: effectiveScale > 1.0005 ? (effectiveScale, offsetX) : nil
            )
            let showEmphasis = cov != .unlit
                && (effectiveScale > 1.0005 || effectiveGlow > KaraokeWaveEnvelope.minimumVisibleGlow)
            let emphasis = showEmphasis
                ? [KaraokeEmphasisGlyph(glyphRange: glyphs, rect: rect, scale: effectiveScale, offsetX: offsetX)] : []
            pieces.append(KaraokeGlyphPiece(
                characterRange: overlap, glyphRange: glyphs, rect: rect, liftY: slice.liftY, coverage: cov,
                isHidden: false, glow: cov == .unlit ? 0 : effectiveGlow, emphasisGlyphs: emphasis,
                sweepFrontX: wordFront.x, sweepFeatherWidth: wordFront.feather
            ))
        }
    }

    private static func makeSingleWordPiece(
        in range: NSRange, isHidden: Bool, state: WordState, env: LinePieceEnvironment, cursor: inout Int
    ) -> KaraokeGlyphPiece? {
        let rawGlyphs = env.context.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let glyphs = clippedGlyphs(rawGlyphs, within: env.line.glyphRange, cursor: &cursor)
        guard glyphs.length > 0 else { return nil }
        let rect = env.context.layoutManager.boundingRect(forGlyphRange: glyphs, in: env.context.textContainer)
        guard !isHidden else { return hiddenPiece(chars: range, glyphs: glyphs, rect: rect) }
        let wordFront = state.front(onLine: env.lineIndex, axis: env.axis)
        guard let sample = state.singleEmphasis else {
            let cov = wordCoverage(for: rect, phase: state.phase, front: wordFront)
            return KaraokeGlyphPiece(
                characterRange: range, glyphRange: glyphs, rect: rect, liftY: state.uniformLiftY, coverage: cov,
                isHidden: false, glow: 0, emphasisGlyphs: [], sweepFrontX: wordFront.x, sweepFeatherWidth: wordFront.feather
            )
        }
        let spatial = spatialWeight(for: rect, phase: state.phase, front: wordFront)
        let effectiveScale = 1 + (sample.scale - 1) * state.release * spatial
        let effectiveGlow = sample.glow * state.release * spatial
        let cov = wordCoverage(
            for: rect, phase: state.phase, front: wordFront,
            glyphTransform: effectiveScale > 1.0005 ? (effectiveScale, 0) : nil
        )
        let showEmphasis = cov != .unlit
            && (effectiveScale > 1.0005 || effectiveGlow > KaraokeWaveEnvelope.minimumVisibleGlow)
        let emphasis = showEmphasis
            ? [KaraokeEmphasisGlyph(glyphRange: glyphs, rect: rect, scale: effectiveScale, offsetX: 0)] : []
        return KaraokeGlyphPiece(
            characterRange: range, glyphRange: glyphs, rect: rect, liftY: state.uniformLiftY, coverage: cov,
            isHidden: false, glow: cov == .unlit ? 0 : effectiveGlow, emphasisGlyphs: emphasis,
            sweepFrontX: wordFront.x, sweepFeatherWidth: wordFront.feather
        )
    }

    private static func appendGapPieces(
        segment: Segment, wordStates: [WordState], env: LinePieceEnvironment,
        glyphCursor: inout Int, into pieces: inout [KaraokeGlyphPiece]
    ) {
        let gapRange = segment.characterRange
        let prevState = wordStates.last { NSMaxRange($0.range) <= gapRange.location }
        let nextState = wordStates.first { $0.range.location >= NSMaxRange(gapRange) }
        for subsegment in splitGapSubsegments(gapRange, prevState: prevState, nextState: nextState, string: env.storageString) {
            for (subRange, isHidden) in splitHidden(subsegment.range, hidden: env.hidden) {
                let rawGlyphs = env.context.layoutManager.glyphRange(forCharacterRange: subRange, actualCharacterRange: nil)
                let glyphs = clippedGlyphs(rawGlyphs, within: env.line.glyphRange, cursor: &glyphCursor)
                guard glyphs.length > 0 else { continue }
                let rect = env.context.layoutManager.boundingRect(forGlyphRange: glyphs, in: env.context.textContainer)
                if isHidden { pieces.append(hiddenPiece(chars: subRange, glyphs: glyphs, rect: rect)); continue }
                pieces.append(makeGapVisiblePiece(
                    subsegment: subsegment, glyphSpan: GapGlyphSpan(chars: subRange, glyphs: glyphs, rect: rect),
                    prevNext: (prevState, nextState), env: env
                ))
            }
        }
    }

    private static func hiddenPiece(chars: NSRange, glyphs: NSRange, rect: CGRect) -> KaraokeGlyphPiece {
        KaraokeGlyphPiece(
            characterRange: chars, glyphRange: glyphs, rect: rect,
            liftY: 0, coverage: .unlit, isHidden: true, glow: 0, emphasisGlyphs: []
        )
    }

    private static func makeGapVisiblePiece(
        subsegment: GapSubsegment, glyphSpan: GapGlyphSpan,
        prevNext: (prev: WordState?, next: WordState?), env: LinePieceEnvironment
    ) -> KaraokeGlyphPiece {
        switch subsegment {
        case .attachedToPrevious(_, let state):
            let front = state.front(onLine: env.lineIndex, axis: env.axis)
            return KaraokeGlyphPiece(
                characterRange: glyphSpan.chars, glyphRange: glyphSpan.glyphs, rect: glyphSpan.rect,
                liftY: state.lastCharacterLiftY, coverage: wordCoverage(for: glyphSpan.rect, phase: state.phase, front: front),
                isHidden: false, glow: 0, emphasisGlyphs: [], sweepFrontX: front.x, sweepFeatherWidth: front.feather
            )
        case .attachedToNext(_, let state):
            let front = state.front(onLine: env.lineIndex, axis: env.axis)
            return KaraokeGlyphPiece(
                characterRange: glyphSpan.chars, glyphRange: glyphSpan.glyphs, rect: glyphSpan.rect,
                liftY: state.firstCharacterLiftY, coverage: wordCoverage(for: glyphSpan.rect, phase: state.phase, front: front),
                isHidden: false, glow: 0, emphasisGlyphs: [], sweepFrontX: front.x, sweepFeatherWidth: front.feather
            )
        case .whitespaceOrNeutral:
            let liftY = prevNext.prev?.lastCharacterLiftY ?? prevNext.next?.firstCharacterLiftY ?? 0
            let isLit = (prevNext.prev?.phase == .completed) && (prevNext.next == nil || prevNext.next?.phase != .beforeStart)
            return KaraokeGlyphPiece(
                characterRange: glyphSpan.chars, glyphRange: glyphSpan.glyphs, rect: glyphSpan.rect,
                liftY: liftY, coverage: isLit ? .lit : .unlit, isHidden: false, glow: 0, emphasisGlyphs: []
            )
        }
    }

    private static func enforceMonotonicCoverage(within pieces: inout [KaraokeGlyphPiece]) {
        var lastVisibleIndex: Int?
        for index in pieces.indices where !pieces[index].isHidden {
            if let prev = lastVisibleIndex, pieces[index].rect.minX >= pieces[prev].rect.minX - 0.5 {
                if pieces[prev].coverage == .band && pieces[index].coverage == .lit {
                    pieces[index] = withCoverage(pieces[index], .band)
                } else if pieces[prev].coverage == .unlit && pieces[index].coverage != .unlit {
                    pieces[prev] = withCoverage(pieces[prev], .band)
                }
            }
            lastVisibleIndex = index
        }
    }

    private static func withCoverage(_ piece: KaraokeGlyphPiece, _ newCoverage: KaraokeCoverage) -> KaraokeGlyphPiece {
        KaraokeGlyphPiece(
            characterRange: piece.characterRange, glyphRange: piece.glyphRange, rect: piece.rect, liftY: piece.liftY,
            coverage: newCoverage, isHidden: piece.isHidden, glow: newCoverage == .unlit ? 0 : piece.glow,
            emphasisGlyphs: piece.emphasisGlyphs, sweepFrontX: piece.sweepFrontX, sweepFeatherWidth: piece.sweepFeatherWidth
        )
    }

    private static func spatialWeight(for rect: CGRect, phase: WordTimePhase, front: SweepFront) -> CGFloat {
        switch phase {
        case .beforeStart: return 0
        case .completed: return 1
        case .sweeping: return KaraokeWaveEnvelope.spatialEmphasisWeight(glyphRect: rect, frontX: front.x, featherWidth: front.feather)
        }
    }

    private static func wordCoverage(
        for rect: CGRect, phase: WordTimePhase, front: SweepFront, glyphTransform: (scale: CGFloat, offsetX: CGFloat)? = nil
    ) -> KaraokeCoverage {
        switch phase {
        case .beforeStart: return .unlit
        case .completed: return .lit
        case .sweeping:
            return coverage(
                of: rect, front: front, scale: glyphTransform?.scale ?? 1,
                offsetX: glyphTransform?.offsetX ?? 0, emphasized: glyphTransform != nil
            )
        }
    }
}
