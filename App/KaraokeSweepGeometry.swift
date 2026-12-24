import AppKit
import ShinLyricsEngine

/// 逐字扫词渲染所需的排版与连续视觉时钟上下文。
@MainActor
struct KaraokeWaveContext {
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let physicalLines: [KaraokePhysicalLine]
    let baseRange: NSRange
    let visualPositionMs: Double?
    let fontSize: CGFloat
    let isBackground: Bool
    /// 柔边宽度（点）；`nil` 时按字号自适应。
    var featherWidth: CGFloat?
    /// 绝不点亮、上浮或发光的隐藏区间（Cloze 盲听挖空）。
    var hiddenRanges: [NSRange] = []
    /// 整句回落系数（`1` 为完全附着）。
    var releaseFactor: CGFloat = 1
}

/// 字形片相对扫词前沿的覆盖状态。
enum KaraokeCoverage: Equatable {
    /// 完全位于柔边右侧：只画未唱底色。
    case unlit
    /// 与柔边相交：底色之上叠加经行级渐变遮罩的已唱色。
    case band
    /// 完全位于柔边左侧：直接画已唱色。
    case lit
}

/// 强调音节内单个字符的行基线锁定微膨胀与水平防挤补偿。
struct KaraokeEmphasisGlyph: Equatable {
    let glyphRange: NSRange
    let rect: CGRect
    let scale: CGFloat
    let offsetX: CGFloat

    init(glyphRange: NSRange, rect: CGRect, scale: CGFloat, offsetX: CGFloat = 0) {
        self.glyphRange = glyphRange
        self.rect = rect
        self.scale = scale
        self.offsetX = offsetX
    }
}

/// 物理折行内互不重叠的字形片（整词快路径片、逐字符空间波浪片或间隙片，已按隐藏区间拆分）。
struct KaraokeGlyphPiece: Equatable {
    let characterRange: NSRange
    let glyphRange: NSRange
    let rect: CGRect
    let liftY: CGFloat
    let coverage: KaraokeCoverage
    let isHidden: Bool
    let glow: CGFloat
    /// 仅强调长音已达前沿字符在起落期间非空；普通词或未达前沿右侧字符为空且缩放严格为 `1`。
    let emphasisGlyphs: [KaraokeEmphasisGlyph]
}

/// 单个物理折行在当前帧的渲染计划。
struct KaraokeLinePlan {
    let line: KaraokePhysicalLine
    /// 扫词前沿中心（文本容器坐标）。
    let frontX: CGFloat
    let featherWidth: CGFloat
    /// 该物理行统一锁定的垂直缩放基准线（文本容器坐标），同一行所有字符缩放严格共享该锚点。
    let scaleAnchorY: CGFloat
    let pieces: [KaraokeGlyphPiece]
}

/// 宿主（主歌词面板 `LyricsFocusLayoutManager` / 悬浮歌词 `KaraokeLineRenderer`）提供的绘制钩子。
@MainActor
struct KaraokeDrawHooks {
    /// 以未唱底色绘制字形（含生词下划线；Cloze 隐藏段保持透明）。
    let drawBase: (NSRange) -> Void
    /// 以已唱色绘制字形；第二个参数为 `true` 时表示叠加层，宿主应跳过下划线避免重复绘制。
    let drawPlayed: (NSRange, Bool) -> Void
    /// 进入已唱色绘制前切换颜色属性。
    let beginPlayed: () -> Void
    /// 结束已唱色绘制后恢复颜色属性。
    let endPlayed: () -> Void
}

/// 绘制选项。
struct KaraokeDrawOptions {
    let origin: CGPoint
    let fontSize: CGFloat
    let isBackground: Bool
    let safeHorizontalBounds: ClosedRange<CGFloat>?
    let releaseFactor: CGFloat
    /// 是否在已唱通道内联绘制前沿追光（悬浮窗黑投影通道关闭，改由独立光晕通道绘制）。
    let includeGlow: Bool

    func withGlow(_ enabled: Bool) -> KaraokeDrawOptions {
        KaraokeDrawOptions(
            origin: origin, fontSize: fontSize, isBackground: isBackground,
            safeHorizontalBounds: safeHorizontalBounds, releaseFactor: releaseFactor, includeGlow: enabled
        )
    }
}

/// 桌面悬浮歌词与主歌词面板共享的逐字扫词内核：
/// - 整句按物理折行字形宽度拼成一维轴，用 `KaraokeSweepTrack` 求出保单调三次样条前沿；
/// - 活跃词段按组合字符拆出空间连续波浪，静止词段合并为整片快路径；
/// - 每个物理行至多一个透明层：底色与前沿带已唱色共享完全一致的几何变换，以一次行级五次柔边遮罩实现零重影；
/// - 强调长音绕物理行统一 `scaleAnchorY` 微膨胀，并以 `Frontier Bloom` 将白光聚焦于扫词前沿波峰处。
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
                in: layoutManager,
                firstGlyph: clippedGlyphs.location,
                firstChar: clippedChars.location,
                lineFragmentRect: rect,
                usedRect: usedRect
            )
            fragments.append(KaraokePhysicalLine(
                glyphRange: clippedGlyphs,
                characterRange: clippedChars,
                lineFragmentRect: rect,
                usedRect: usedRect,
                scaleAnchorY: anchorY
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
        let baselineY = lineFragmentRect.minY + baselineOffset
        return baselineY - fontSize * 0.38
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
        let feather = context.featherWidth ?? KaraokeWaveEnvelope.featherWidth(fontSize: context.fontSize)
        let axis = lineAxis(for: lines, context: context)
        let words = orderedWords(wordProgresses, baseRange: context.baseRange)
        let axisWords = words.compactMap { entry -> KaraokeAxisWord? in
            guard let span = axisSpan(of: entry.range, axis: axis, lines: lines, context: context) else { return nil }
            return KaraokeAxisWord(
                startMs: Double(entry.word.effectiveStartMs),
                endMs: Double(entry.word.effectiveEndMs),
                axisStart: span.lowerBound,
                axisEnd: span.upperBound
            )
        }
        let sweepAxis = KaraokeSweepTrack(words: axisWords, featherWidth: feather).position(atVisualMs: visualMs)
        let release = min(max(context.releaseFactor, 0), 1)
        let wordStates = words.map { entry in
            buildWordState(entry: entry, visualMs: visualMs, release: release, context: context)
        }
        let hidden = context.hiddenRanges
            .map { NSIntersectionRange($0, context.baseRange) }
            .filter { $0.length > 0 }
            .sorted { $0.location < $1.location }

        return lines.indices.map { index in
            let line = lines[index]
            let frontX = axis.minX[index] + (sweepAxis - axis.offsets[index])
            let pieces = linePieces(
                line: line,
                front: SweepFront(x: frontX, feather: feather),
                wordStates: wordStates,
                hidden: hidden,
                context: context
            )
            return KaraokeLinePlan(
                line: line,
                frontX: frontX,
                featherWidth: feather,
                scaleAnchorY: line.scaleAnchorY,
                pieces: pieces
            )
        }
    }

    // MARK: - 绘制

    /// 按计划绘制单个物理行：底色 → 完全已唱片 → 前沿带透明层（至多一个）。
    static func draw(
        _ plan: KaraokeLinePlan,
        in context: CGContext,
        options: KaraokeDrawOptions,
        hooks: KaraokeDrawHooks
    ) {
        let release = min(max(options.releaseFactor, 0), 1)
        let isReleasing = release < 0.999
        let anchorY = plan.scaleAnchorY
        // Pass 1：未唱底色（含隐藏段）；前沿带底色与已唱色保持完全相同的几何位移与行锚点缩放，100% 零重影。
        let basePieces = plan.pieces.filter { isReleasing || $0.isHidden || $0.coverage != .lit }
        for group in drawGroups(basePieces) {
            drawGroup(group, scaleAnchorY: anchorY, in: context, options: options.withGlow(false), draw: hooks.drawBase)
        }

        let litPieces = plan.pieces.filter { !$0.isHidden && $0.coverage == .lit }
        let bandPieces = plan.pieces.filter { !$0.isHidden && $0.coverage == .band }
        guard release > 0.001, !litPieces.isEmpty || !bandPieces.isEmpty else { return }

        context.saveGState()
        if isReleasing { context.setAlpha(release) }
        hooks.beginPlayed()
        for group in drawGroups(litPieces) {
            drawGroup(group, scaleAnchorY: anchorY, in: context, options: options) { glyphs in
                hooks.drawPlayed(glyphs, isReleasing)
            }
        }
        if !bandPieces.isEmpty {
            drawMaskedBand(bandPieces, plan: plan, in: context, options: options) { glyphs in
                hooks.drawPlayed(glyphs, true)
            }
        }
        hooks.endPlayed()
        context.restoreGState()
    }

    /// 仅绘制强调长音在扫词前沿附近的柔和追光（悬浮窗黑投影之外的独立光晕通道）。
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

    /// 从一组字符范围中扣除隐藏区间（如 Cloze 盲听遮罩范围）。
    static func subtractRanges(_ excluded: [NSRange], from ranges: [NSRange]) -> [NSRange] {
        let validRanges = ranges.filter { $0.location != NSNotFound && $0.length > 0 }
        guard !validRanges.isEmpty else { return [] }
        let sortedExcluded = excluded
            .filter { $0.location != NSNotFound && $0.length > 0 }
            .sorted { $0.location < $1.location }
        guard !sortedExcluded.isEmpty else { return validRanges }
        return validRanges.flatMap { excludingRanges(in: $0, excluding: sortedExcluded) }
    }

    /// 从完整区间中剔除已按起点升序排列的排除子区间，返回剩余连续片段。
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
