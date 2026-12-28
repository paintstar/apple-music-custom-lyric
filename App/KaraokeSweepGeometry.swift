import AppKit
import ShinLyricsEngine

/// 逐词扫词渲染所需的排版、屏幕像素密度与连续视觉时钟上下文。
@MainActor
struct KaraokeWaveContext {
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let physicalLines: [KaraokePhysicalLine]
    let baseRange: NSRange
    let visualPositionMs: Double?
    let fontSize: CGFloat
    let isBackground: Bool
    /// 柔边基准上限（点）；`nil` 时按字号自适应，并由各逻辑词按词宽进一步收窄。
    var featherWidth: CGFloat?
    /// 绝不点亮、上浮或发光的隐藏区间（Cloze 盲听挖空）。
    var hiddenRanges: [NSRange] = []
    /// 整句回落系数（`1` 为完全附着）。
    var releaseFactor: CGFloat = 1
    /// 当前目标屏幕像素密度（用于稳态高度对齐整设备像素，消除 1x 屏永久半像素发虚）。
    var backingScaleFactor: CGFloat = 2.0
}

/// 字形片相对所属逻辑词扫光前沿的覆盖状态。
enum KaraokeCoverage: Equatable {
    case unlit
    case band
    case lit
}

/// 强调长音内单个字符的行基线锁定微膨胀与水平防挤补偿。
struct KaraokeEmphasisGlyph: Equatable {
    let glyphRange: NSRange; let rect: CGRect; let scale: CGFloat; let offsetX: CGFloat

    init(glyphRange: NSRange, rect: CGRect, scale: CGFloat, offsetX: CGFloat = 0) {
        self.glyphRange = glyphRange; self.rect = rect; self.scale = scale; self.offsetX = offsetX
    }
}

/// 物理折行内互不重叠的字形片（普通整词片、长音逐字母波浪片或间隙片，已按隐藏区间拆分）。
struct KaraokeGlyphPiece: Equatable {
    let characterRange: NSRange; let glyphRange: NSRange; let rect: CGRect; let liftY: CGFloat
    let coverage: KaraokeCoverage; let isHidden: Bool; let glow: CGFloat
    let emphasisGlyphs: [KaraokeEmphasisGlyph]; let sweepFrontX: CGFloat; let sweepFeatherWidth: CGFloat

    init(
        characterRange: NSRange, glyphRange: NSRange, rect: CGRect, liftY: CGFloat,
        coverage: KaraokeCoverage, isHidden: Bool, glow: CGFloat,
        emphasisGlyphs: [KaraokeEmphasisGlyph], sweepFrontX: CGFloat = 0, sweepFeatherWidth: CGFloat = 0
    ) {
        self.characterRange = characterRange; self.glyphRange = glyphRange; self.rect = rect
        self.liftY = liftY; self.coverage = coverage; self.isHidden = isHidden
        self.glow = glow; self.emphasisGlyphs = emphasisGlyphs
        self.sweepFrontX = sweepFrontX; self.sweepFeatherWidth = sweepFeatherWidth
    }
}

/// 单个物理折行在当前帧的渲染计划。
struct KaraokeLinePlan {
    let line: KaraokePhysicalLine; let frontX: CGFloat; let featherWidth: CGFloat
    let scaleAnchorY: CGFloat; let pieces: [KaraokeGlyphPiece]
}

/// 宿主（主歌词面板 `LyricsFocusLayoutManager` / 悬浮歌词 `KaraokeLineRenderer`）提供的单次绘制钩子。
@MainActor
struct KaraokeDrawHooks {
    let drawBase: (NSRange) -> Void
    let drawPlayed: (NSRange, Bool) -> Void
    let beginColor: (NSColor) -> Void
    let endColor: () -> Void
    let drawBandUnderlines: ((NSRange) -> Void)?

    init(
        drawBase: @escaping (NSRange) -> Void,
        drawPlayed: @escaping (NSRange, Bool) -> Void,
        beginColor: @escaping (NSColor) -> Void,
        endColor: @escaping () -> Void,
        drawBandUnderlines: ((NSRange) -> Void)? = nil
    ) {
        self.drawBase = drawBase; self.drawPlayed = drawPlayed
        self.beginColor = beginColor; self.endColor = endColor
        self.drawBandUnderlines = drawBandUnderlines
    }
}

/// 绘制选项（携带实时未唱/已唱颜色用于全状态严格单次绘制，消除 `.band -> .lit` 与退场态双重绘制发胖）。
struct KaraokeDrawOptions {
    let origin: CGPoint; let fontSize: CGFloat; let isBackground: Bool
    let safeHorizontalBounds: ClosedRange<CGFloat>?; let releaseFactor: CGFloat; let includeGlow: Bool
    let unplayedColor: NSColor; let playedColor: NSColor; let backingScaleFactor: CGFloat

    init(
        origin: CGPoint, fontSize: CGFloat, isBackground: Bool,
        safeHorizontalBounds: ClosedRange<CGFloat>?, releaseFactor: CGFloat, includeGlow: Bool,
        unplayedColor: NSColor = NSColor.white.withAlphaComponent(0.42),
        playedColor: NSColor = .white, backingScaleFactor: CGFloat = 2.0
    ) {
        self.origin = origin; self.fontSize = fontSize; self.isBackground = isBackground
        self.safeHorizontalBounds = safeHorizontalBounds; self.releaseFactor = releaseFactor
        self.includeGlow = includeGlow; self.unplayedColor = unplayedColor
        self.playedColor = playedColor; self.backingScaleFactor = backingScaleFactor
    }

    func withGlow(_ enabled: Bool) -> KaraokeDrawOptions {
        KaraokeDrawOptions(
            origin: origin, fontSize: fontSize, isBackground: isBackground,
            safeHorizontalBounds: safeHorizontalBounds, releaseFactor: releaseFactor, includeGlow: enabled,
            unplayedColor: unplayedColor, playedColor: playedColor, backingScaleFactor: backingScaleFactor
        )
    }

    func withPlayedColor(_ color: NSColor) -> KaraokeDrawOptions {
        KaraokeDrawOptions(
            origin: origin, fontSize: fontSize, isBackground: isBackground,
            safeHorizontalBounds: safeHorizontalBounds, releaseFactor: releaseFactor, includeGlow: includeGlow,
            unplayedColor: unplayedColor, playedColor: color, backingScaleFactor: backingScaleFactor
        )
    }
}

/// 桌面悬浮歌词与主歌词面板共享的逐词扫光内核（全状态严格单次绘制、亚像素定位且关闭字体加粗平滑）。
@MainActor
enum KaraokeSweepGeometry {
    static let featherMaskGradient: CGGradient? = {
        let space = CGColorSpaceCreateDeviceRGB()
        let stops = KaraokeWaveEnvelope.featherStops()
        let colors = stops.map { CGColor(colorSpace: space, components: [0, 0, 0, $0.alpha])! } as CFArray
        let locations = stops.map(\.location)
        return CGGradient(colorsSpace: space, colors: colors, locations: locations)
    }()

    /// 将指定原文字符范围切分为物理折行片段，并由排版行基线锁定该行恒定垂直缩放锚点 `scaleAnchorY`。
    static func physicalLines(
        in layoutManager: NSLayoutManager,
        characterRange baseRange: NSRange
    ) -> [KaraokePhysicalLine] {
        guard baseRange.location != NSNotFound, baseRange.length > 0 else { return [] }
        let fullGlyphRange = layoutManager.glyphRange(forCharacterRange: baseRange, actualCharacterRange: nil)
        guard fullGlyphRange.length > 0 else { return [] }
        var fragments: [KaraokePhysicalLine] = []
        layoutManager.enumerateLineFragments(forGlyphRange: fullGlyphRange) { rect, usedRect, _, glyphRange, _ in
            let clippedGlyphs = NSIntersectionRange(glyphRange, fullGlyphRange)
            guard clippedGlyphs.length > 0 else { return }
            let rawChars = layoutManager.characterRange(forGlyphRange: clippedGlyphs, actualGlyphRange: nil)
            let clippedChars = NSIntersectionRange(rawChars, baseRange)
            guard clippedChars.length > 0 else { return }
            let anchorY = resolvedLineScaleAnchorY(
                in: layoutManager, firstGlyph: clippedGlyphs.location,
                firstChar: clippedChars.location, lineFragmentRect: rect, usedRect: usedRect
            )
            fragments.append(KaraokePhysicalLine(
                glyphRange: clippedGlyphs, characterRange: clippedChars,
                lineFragmentRect: rect, usedRect: usedRect, scaleAnchorY: anchorY
            ))
        }
        return fragments
    }

    private static func resolvedLineScaleAnchorY(
        in layoutManager: NSLayoutManager,
        firstGlyph: Int,
        firstChar: Int,
        lineFragmentRect: CGRect,
        usedRect: CGRect
    ) -> CGFloat {
        let baselineOffset = layoutManager.location(forGlyphAt: firstGlyph).y
        guard baselineOffset.isFinite, baselineOffset > 0 else { return usedRect.midY }
        let storage = layoutManager.textStorage
        let fontSize: CGFloat
        if let storage, firstChar < storage.length,
           let font = storage.attribute(.font, at: firstChar, effectiveRange: nil) as? NSFont {
            fontSize = max(1, font.pointSize)
        } else {
            fontSize = max(1, usedRect.height * 0.72)
        }
        return lineFragmentRect.minY + baselineOffset - fontSize * 0.38
    }

    // MARK: - 帧计划

    /// 计算整句在当前视觉时刻的逐物理行渲染计划。
    static func framePlan(
        wordProgresses: [LyricsWordProgress],
        context: KaraokeWaveContext
    ) -> [KaraokeLinePlan] {
        let lines = context.physicalLines
        guard !lines.isEmpty else { return [] }
        let visualMs = context.visualPositionMs ?? KaraokeWaveEnvelope.equivalentVisualMs(for: wordProgresses)
        let baseFeather = context.featherWidth ?? KaraokeWaveEnvelope.featherWidth(fontSize: context.fontSize)
        let axis = lineAxis(for: lines, context: context)
        let groups = buildLogicalWordGroups(wordProgresses: wordProgresses, context: context)
        let release = min(max(context.releaseFactor, 0), 1)
        let frame = FramePlanContext(
            axis: axis, lines: lines, baseFeather: baseFeather,
            visualMs: visualMs, release: release, context: context
        )
        let wordStates = groups.map { buildWordState(group: $0, frame: frame) }
        let hidden = context.hiddenRanges
            .map { NSIntersectionRange($0, context.baseRange) }
            .filter { $0.length > 0 }
            .sorted { $0.location < $1.location }
        let storageString = context.layoutManager.textStorage?.string as NSString?

        return lines.indices.map { index in
            let line = lines[index]
            let env = LinePieceEnvironment(
                lineIndex: index, line: line, axis: axis,
                hidden: hidden, storageString: storageString, context: context
            )
            let pieces = linePieces(wordStates: wordStates, env: env)
            let summaryFront = summaryLineFront(
                pieces: pieces, wordStates: wordStates, fallbackFeather: baseFeather, env: env
            )
            return KaraokeLinePlan(
                line: line, frontX: summaryFront.x, featherWidth: summaryFront.feather,
                scaleAnchorY: line.scaleAnchorY, pieces: pieces
            )
        }
    }

    // MARK: - 全状态严格单次绘制

    /// 启用真正垂直亚像素字形定位并关闭量化与 LCD/Stroke 加粗平滑，彻底消除 1x/2x 屏跳格与字重闪烁。
    static func configureSubpixelTextRendering(in context: CGContext) {
        context.setAllowsFontSubpixelPositioning(true)
        context.setShouldSubpixelPositionFonts(true)
        context.setAllowsFontSubpixelQuantization(false)
        context.setShouldSubpixelQuantizeFonts(false)
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
    }

    /// 按计划单次绘制单个物理行：`.unlit`/`.hidden` → `.lit`（单次 `effectivePlayed`）→ `.band`（单通道 `.sourceIn` 柔边渐变）。
    static func draw(
        _ plan: KaraokeLinePlan,
        in context: CGContext,
        options: KaraokeDrawOptions,
        hooks: KaraokeDrawHooks
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        configureSubpixelTextRendering(in: context)

        let release = min(max(options.releaseFactor, 0), 1)
        let anchorY = plan.scaleAnchorY
        // Pass 1：只画 .unlit 与 .hidden（彻底杜绝与 .band / .lit 双重绘制导致抗锯齿边沿发胖与反向跳动）。
        let basePieces = plan.pieces.filter { $0.isHidden || $0.coverage == .unlit }
        for group in drawGroups(basePieces) {
            drawGroup(group, scaleAnchorY: anchorY, in: context, options: options.withGlow(false), draw: hooks.drawBase)
        }

        let litPieces = plan.pieces.filter { !$0.isHidden && $0.coverage == .lit }
        let bandPieces = plan.pieces.filter { !$0.isHidden && $0.coverage == .band }
        guard !litPieces.isEmpty || !bandPieces.isEmpty else { return }

        if release <= 0.001 {
            let remaining = plan.pieces.filter { !$0.isHidden && $0.coverage != .unlit }
            for group in drawGroups(remaining) {
                drawGroup(group, scaleAnchorY: anchorY, in: context, options: options.withGlow(false), draw: hooks.drawBase)
            }
            return
        }

        let effectivePlayed = blendedColor(from: options.unplayedColor, to: options.playedColor, fraction: release)
        let effectiveOptions = options.withPlayedColor(effectivePlayed)

        if !litPieces.isEmpty {
            hooks.beginColor(effectivePlayed)
            for group in drawGroups(litPieces) {
                drawGroup(group, scaleAnchorY: anchorY, in: context, options: effectiveOptions) { glyphs in
                    hooks.drawPlayed(glyphs, false)
                }
            }
            hooks.endColor()
        }
        if !bandPieces.isEmpty {
            if let drawUnderlines = hooks.drawBandUnderlines {
                for group in drawGroups(bandPieces) {
                    drawGroup(group, scaleAnchorY: anchorY, in: context, options: options.withGlow(false), draw: drawUnderlines)
                }
            }
            drawSinglePassBand(bandPieces, plan: plan, in: context, options: effectiveOptions, hooks: hooks)
        }
    }

    /// 仅绘制强调长音的清透柔白光晕（悬浮窗黑投影之外的独立光晕通道）。
    static func drawGlowOverlay(
        _ plan: KaraokeLinePlan,
        in context: CGContext,
        options: KaraokeDrawOptions,
        drawPlayed: (NSRange) -> Void
    ) {
        let glowing = plan.pieces.filter {
            !$0.isHidden && $0.coverage != .unlit && !$0.emphasisGlyphs.isEmpty
                && $0.glow > KaraokeWaveEnvelope.minimumVisibleGlow
        }
        guard !glowing.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        configureSubpixelTextRendering(in: context)

        let glowOptions = options.withGlow(true)
        let litGlowing = glowing.filter { $0.coverage == .lit }
        let bandGlowing = glowing.filter { $0.coverage == .band }
        for piece in litGlowing {
            drawEmphasis(piece, scaleAnchorY: plan.scaleAnchorY, in: context, options: glowOptions, draw: drawPlayed)
        }
        if !bandGlowing.isEmpty {
            drawMaskedBand(bandGlowing, plan: plan, in: context, options: glowOptions, draw: drawPlayed)
        }
    }

    // MARK: - 区间工具

    /// 减少动态效果模式：收集所有已唱或进行中（`progress > 0`）词段及已完唱间隙对应的绝对字符范围。
    static func discretePlayedRanges(
        in baseRange: NSRange,
        wordProgresses: [LyricsWordProgress],
        visualPositionMs: Double? = nil
    ) -> [NSRange] {
        guard baseRange.length > 0 else { return [] }
        let baseEnd = NSMaxRange(baseRange)
        var played: [NSRange] = []
        var lastCompletedEnd: Int?
        for word in wordProgresses {
            let clamped = clampedRange(relativeLocation: word.utf16Location, length: word.utf16Length, in: baseRange)
            guard clamped.length > 0 else { continue }
            let progress = effectiveProgress(for: word, visualPositionMs: visualPositionMs)
            if progress > 0 {
                if let previousEnd = lastCompletedEnd, previousEnd < clamped.location {
                    played.append(NSRange(location: previousEnd, length: clamped.location - previousEnd))
                }
                played.append(clamped)
                lastCompletedEnd = progress >= 1.0 ? NSMaxRange(clamped) : nil
            } else {
                lastCompletedEnd = nil
            }
        }
        if let previousEnd = lastCompletedEnd, previousEnd < baseEnd {
            played.append(NSRange(location: previousEnd, length: baseEnd - previousEnd))
        }
        return played
    }

    static func subtractRanges(_ excluded: [NSRange], from ranges: [NSRange]) -> [NSRange] {
        let validRanges = ranges.filter { $0.location != NSNotFound && $0.length > 0 }
        guard !validRanges.isEmpty else { return [] }
        let sortedExcluded = excluded.filter { $0.location != NSNotFound && $0.length > 0 }.sorted { $0.location < $1.location }
        guard !sortedExcluded.isEmpty else { return validRanges }
        return validRanges.flatMap { excludingRanges(in: $0, excluding: sortedExcluded) }
    }

    static func excludingRanges(in fullRange: NSRange, excluding sortedExclusions: [NSRange]) -> [NSRange] {
        guard fullRange.location != NSNotFound, fullRange.length > 0 else { return [] }
        var remaining: [NSRange] = []
        var cursor = fullRange.location
        let end = NSMaxRange(fullRange)
        for excluded in sortedExclusions {
            let clipped = NSIntersectionRange(excluded, fullRange)
            guard clipped.length > 0 else { continue }
            if clipped.location > cursor { remaining.append(NSRange(location: cursor, length: clipped.location - cursor)) }
            cursor = max(cursor, NSMaxRange(clipped))
        }
        if cursor < end { remaining.append(NSRange(location: cursor, length: end - cursor)) }
        return remaining
    }

    static func clampedRange(relativeLocation: Int, length: Int, in baseRange: NSRange) -> NSRange {
        guard baseRange.length > 0, length > 0, relativeLocation < baseRange.length else {
            return NSRange(location: baseRange.location, length: 0)
        }
        let start = max(0, relativeLocation)
        let end = min(baseRange.length, relativeLocation + length)
        return end > start ? NSRange(location: baseRange.location + start, length: end - start)
            : NSRange(location: baseRange.location, length: 0)
    }
}

// MARK: - 文本切分、隐藏区间裁剪与覆盖判定辅助

@MainActor
extension KaraokeSweepGeometry {
    static func splitHidden(_ range: NSRange, hidden: [NSRange]) -> [(NSRange, Bool)] {
        guard !hidden.isEmpty else { return [(range, false)] }
        var result: [(NSRange, Bool)] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        for excluded in hidden {
            let clipped = NSIntersectionRange(excluded, range)
            guard clipped.length > 0, NSMaxRange(clipped) > cursor else { continue }
            let hiddenStart = max(clipped.location, cursor)
            if hiddenStart > cursor { result.append((NSRange(location: cursor, length: hiddenStart - cursor), false)) }
            result.append((NSRange(location: hiddenStart, length: NSMaxRange(clipped) - hiddenStart), true))
            cursor = NSMaxRange(clipped)
        }
        if cursor < end { result.append((NSRange(location: cursor, length: end - cursor), false)) }
        return result
    }

    static func clippedGlyphs(_ rawGlyphs: NSRange, within lineGlyphRange: NSRange, cursor: inout Int) -> NSRange {
        let withinLine = NSIntersectionRange(rawGlyphs, lineGlyphRange)
        guard withinLine.length > 0 else { return NSRange(location: cursor, length: 0) }
        let start = max(withinLine.location, cursor)
        let end = NSMaxRange(withinLine)
        guard end > start else { return NSRange(location: cursor, length: 0) }
        cursor = end
        return NSRange(location: start, length: end - start)
    }

    static func coverage(
        of rect: CGRect, front: SweepFront, scale: CGFloat = 1, offsetX: CGFloat = 0, emphasized: Bool
    ) -> KaraokeCoverage {
        let extraHalf = emphasized ? rect.width * 0.5 * max(0, scale - 1) : 0
        let inset = emphasized ? 0 : min(0.5, rect.width * 0.25)
        let effectiveMinX = emphasized ? rect.minX - extraHalf + min(0, offsetX) : rect.minX + inset
        let effectiveMaxX = emphasized ? rect.maxX + extraHalf + max(0, offsetX) : rect.maxX - inset
        if effectiveMaxX <= front.x - front.feather / 2 { return .lit }
        if effectiveMinX >= front.x + front.feather / 2 { return .unlit }
        return .band
    }

    static func composedCharacterRanges(in range: NSRange, string: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            let clipped = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: cursor), range)
            let length = max(1, NSMaxRange(clipped) - cursor)
            result.append(NSRange(location: cursor, length: length))
            cursor += length
        }
        return result
    }

    static func coreCharacterEndIndex(in composedChars: [NSRange], string: NSString?) -> Int {
        guard let string else { return composedChars.count }
        var endIndex = composedChars.count
        while endIndex > 0 {
            if let char = string.substring(with: composedChars[endIndex - 1]).first,
               KaraokeWaveEnvelope.isCoreWordCharacter(char) { break }
            endIndex -= 1
        }
        return endIndex
    }

    static func trimWhitespace(_ range: NSRange, in string: NSString) -> NSRange {
        guard range.length > 0, NSMaxRange(range) <= string.length else {
            return NSRange(location: range.location, length: 0)
        }
        var start = range.location
        var end = NSMaxRange(range)
        while start < end {
            let remaining = NSRange(location: start, length: end - start)
            let clipped = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: start), remaining)
            guard clipped.length > 0, isWhitespaceRange(clipped, in: string) else { break }
            start = NSMaxRange(clipped)
        }
        while end > start {
            let remaining = NSRange(location: start, length: end - start)
            let clipped = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: end - 1), remaining)
            guard clipped.length > 0, isWhitespaceRange(clipped, in: string) else { break }
            end = clipped.location
        }
        return NSRange(location: start, length: end - start)
    }

    static func isWhitespaceRange(_ range: NSRange, in string: NSString) -> Bool {
        string.substring(with: range).unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    static func effectiveProgress(for word: LyricsWordProgress, visualPositionMs: Double?) -> Double {
        if let visualMs = visualPositionMs { return KaraokeWaveEnvelope.smoothProgress(for: word, atVisualMs: visualMs) }
        return word.progress.isFinite ? min(max(word.progress, 0), 1) : 0
    }
}
