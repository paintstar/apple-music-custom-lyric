import AppKit
import ShinLyricsEngine

/// 单层 CoreGraphics 文本投影描述；`offset.height > 0` 表示视觉向下投影。
struct KaraokeShadowLayer: Equatable, Sendable {
    let color: NSColor
    let blurRadius: CGFloat
    let offset: CGSize
}

/// 逐字高亮折行渲染样式（纯 AppKit/CoreGraphics，供桌面悬浮窗与主面板共享参数）。
struct KaraokeLineStyle: Equatable {
    let font: NSFont
    let characterSpacing: CGFloat
    let lineSpacing: CGFloat
    let alignment: NSTextAlignment
    let unplayedColor: NSColor
    let playedColor: NSColor
    let shadows: [KaraokeShadowLayer]
    let featherWidth: CGFloat
    let isBackground: Bool

    init(
        font: NSFont,
        characterSpacing: CGFloat,
        lineSpacing: CGFloat,
        alignment: NSTextAlignment,
        unplayedColor: NSColor,
        playedColor: NSColor,
        shadows: [KaraokeShadowLayer],
        featherWidth: CGFloat,
        isBackground: Bool = false
    ) {
        self.font = font
        self.characterSpacing = characterSpacing
        self.lineSpacing = lineSpacing
        self.alignment = alignment
        self.unplayedColor = unplayedColor
        self.playedColor = playedColor
        self.shadows = shadows
        self.featherWidth = featherWidth
        self.isBackground = isBackground
    }

    /// 悬浮歌词默认双层投影（与 SwiftUI 侧两层 `.shadow` 视觉对齐）。
    static let floatingShadows: [KaraokeShadowLayer] = [
        KaraokeShadowLayer(
            color: NSColor.black.withAlphaComponent(0.86),
            blurRadius: 5,
            offset: CGSize(width: 0, height: 1)
        ),
        KaraokeShadowLayer(
            color: NSColor.black.withAlphaComponent(0.98),
            blurRadius: 1.5,
            offset: .zero
        )
    ]

    /// 供外围视图预留未裁剪绘制边缘（单边点数）：完整容纳双层黑阴影、`0.156em` 长音拱形波峰、`1.072x` 微膨胀、水平微张与柔白光晕。
    var shadowPadding: CGFloat {
        let shadowExtent = shadows.map { layer in
            ceil(layer.blurRadius * 2 + max(abs(layer.offset.width), abs(layer.offset.height)))
        }.max() ?? 0
        let motionExtent = KaraokeWaveEnvelope.maximumMotionExtent(fontSize: font.pointSize, isBackground: isBackground)
        return min(max(max(shadowExtent, motionExtent), 16), 34)
    }

    static func floatingLyrics(
        fontSize: CGFloat,
        weight: NSFont.Weight,
        characterSpacing: CGFloat,
        lineSpacing: CGFloat,
        isBackground: Bool,
        alignment: NSTextAlignment = .center,
        unplayedOpacity: Double = FloatingLyricsSettings.defaultUnplayedOpacity,
        shadows: [KaraokeShadowLayer] = FloatingLyricsSettings.defaultShadowStyle.karaokeShadows
    ) -> KaraokeLineStyle {
        let clampedUnplayed = FloatingLyricsSettings.normalizedUnplayedOpacity(unplayedOpacity)
        let effectiveUnplayed = isBackground ? max(0.20, clampedUnplayed * 0.84) : clampedUnplayed
        return KaraokeLineStyle(
            font: NSFont.systemFont(ofSize: fontSize, weight: weight),
            characterSpacing: characterSpacing,
            lineSpacing: lineSpacing,
            alignment: alignment,
            unplayedColor: NSColor.white.withAlphaComponent(effectiveUnplayed),
            playedColor: NSColor.white.withAlphaComponent(isBackground ? 0.90 : 1.0),
            shadows: shadows,
            featherWidth: KaraokeWaveEnvelope.featherWidth(fontSize: fontSize),
            isBackground: isBackground
        )
    }

    /// 计算应用 `.kern` 的安全前缀范围（排除末尾组合字符，消除 TextKit 1 尾随字距导致的右对齐错位）。
    static func kernRange(in text: String) -> NSRange? {
        let nsText = text as NSString
        guard nsText.length > 0 else { return nil }
        let lastClusterLocation = nsText.rangeOfComposedCharacterSequence(at: nsText.length - 1).location
        return lastClusterLocation > 0 ? NSRange(location: 0, length: lastClusterLocation) : nil
    }
}

/// 基于 TextKit `NSLayoutManager` 与 CoreGraphics 的逐字扫词渲染内核（60/120Hz 零重排），与主歌词面板共用
/// `KaraokeSweepGeometry` / `KaraokeWaveEnvelope`：
/// - 缓存文本排版与物理折行片段，逐帧仅重绘连续扫词前沿、逐词上浮与强调长音光晕；
/// - 底色与已唱色在相同的逐词上浮坐标系下绘制，前沿带每个物理行至多一个透明层，严格零重影；
/// - 悬浮窗双层黑投影只作用于清晰字形层，强调光晕绘制在黑影外层避免被黑影污染；
/// - `reduceMotion == true` 退化为静止离散词段高亮，无上浮、无放大、无光晕、无连续扫词。
@MainActor
final class KaraokeLineRenderer {
    private struct LayoutSignature: Equatable {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let characterSpacing: CGFloat
        let lineSpacing: CGFloat
        let alignment: NSTextAlignment
        let containerWidth: CGFloat
    }


    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: .zero)
    private var layoutSignature: LayoutSignature?
    private var style: KaraokeLineStyle?
    private var physicalLines: [KaraokePhysicalLine] = []
    private(set) var measuredTextSize: NSSize = .zero
    /// 目标屏幕像素密度（用于整设备像素稳态上浮对齐，默认 `2.0`；由 `KaraokeLineNSView` 动态同步窗口缩放因子）。
    var backingScaleFactor: CGFloat = 2.0

    init() {
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
    }

    /// 配置正文、样式与文本容器宽度；返回是否触发了重新排版。
    @discardableResult
    func configure(text: String, style: KaraokeLineStyle, containerWidth: CGFloat) -> Bool {
        let clampedWidth = max(1, containerWidth.isFinite ? containerWidth : 1)
        let signature = LayoutSignature(
            text: text,
            fontName: style.font.fontName,
            fontSize: style.font.pointSize,
            characterSpacing: style.characterSpacing,
            lineSpacing: style.lineSpacing,
            alignment: style.alignment,
            containerWidth: clampedWidth
        )
        self.style = style
        guard signature != layoutSignature else { return false }
        layoutSignature = signature
        rebuildLayout(text: text, style: style, width: clampedWidth)
        return true
    }

    /// 在指定容器宽度下测量正文所需的排版尺寸（不含外部画布边距）。
    func measureSize(forText text: String, style: KaraokeLineStyle, containerWidth: CGFloat) -> NSSize {
        configure(text: text, style: style, containerWidth: containerWidth)
        return measuredTextSize
    }

    /// 在 flipped CoreGraphics 上下文中绘制当前歌词行与连续逐字扫词进度。
    func draw(
        in context: CGContext,
        origin: CGPoint,
        wordProgresses: [LyricsWordProgress],
        visualPositionMs: Double? = nil,
        reduceMotion: Bool
    ) {
        guard let style, !physicalLines.isEmpty, storage.length > 0 else { return }
        defer { clearTemporaryForegroundColors() }

        if wordProgresses.isEmpty {
            drawWithShadows(in: context, shadows: ArraySlice(style.shadows)) {
                drawUniformLine(color: style.playedColor, at: origin)
            }
            return
        }
        if reduceMotion {
            drawWithShadows(in: context, shadows: ArraySlice(style.shadows)) {
                drawDiscreteWords(
                    style: style,
                    wordProgresses: wordProgresses,
                    visualPositionMs: visualPositionMs,
                    at: origin
                )
            }
            return
        }

        let waveContext = KaraokeWaveContext(
            layoutManager: layoutManager,
            textContainer: textContainer,
            physicalLines: physicalLines,
            baseRange: NSRange(location: 0, length: storage.length),
            visualPositionMs: visualPositionMs,
            fontSize: style.font.pointSize,
            isBackground: style.isBackground,
            featherWidth: style.featherWidth,
            backingScaleFactor: backingScaleFactor
        )
        let plans = KaraokeSweepGeometry.framePlan(wordProgresses: wordProgresses, context: waveContext)
        let lineBounds = plans.reduce(CGRect.null) { partial, plan in
            partial.union(plan.line.lineFragmentRect.union(plan.line.usedRect))
        }
        guard !lineBounds.isNull, !lineBounds.isEmpty else { return }
        let pad = style.shadowPadding
        let userBounds = lineBounds.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -pad, dy: -pad)
        let horizontalBounds = 0...(origin.x * 2 + textContainer.containerSize.width)

        KaraokeSweepGeometry.drawInSubpixelBitmapIfNeeded(
            userBounds: userBounds, clipPadding: pad, in: context
        ) { targetContext in
            if style.shadows.isEmpty {
                let options = KaraokeDrawOptions(
                    origin: origin, fontSize: style.font.pointSize, isBackground: style.isBackground,
                    safeHorizontalBounds: horizontalBounds, releaseFactor: 1, includeGlow: true,
                    unplayedColor: style.unplayedColor, playedColor: style.playedColor,
                    backingScaleFactor: backingScaleFactor
                )
                drawSweepPlans(plans, in: targetContext, options: options, style: style)
            } else {
                // Pass A：在双层黑投影内单次绘制清晰扫词字形，确保亮色壁纸下高可读性且不把白光染黑、不双倍加黑阴影。
                let baseOptions = KaraokeDrawOptions(
                    origin: origin, fontSize: style.font.pointSize, isBackground: style.isBackground,
                    safeHorizontalBounds: horizontalBounds, releaseFactor: 1, includeGlow: false,
                    unplayedColor: style.unplayedColor, playedColor: style.playedColor,
                    backingScaleFactor: backingScaleFactor
                )
                drawWithShadows(in: targetContext, shadows: ArraySlice(style.shadows)) {
                    drawSweepPlans(plans, in: targetContext, options: baseOptions, style: style)
                }
                // Pass B：仅强调长音在黑投影外层以相同变换与行级遮罩叠加柔白光晕；普通词无光晕。
                drawGlowPass(plans, in: targetContext, options: baseOptions, style: style)
            }
        }
    }

    // MARK: - 排版与测量

    private func rebuildLayout(text: String, style: KaraokeLineStyle, width: CGFloat) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = style.alignment
        paragraph.lineSpacing = style.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let attributes: [NSAttributedString.Key: Any] = [
            .font: style.font,
            .foregroundColor: style.unplayedColor,
            .paragraphStyle: paragraph
        ]
        let attributed = NSMutableAttributedString(string: text, attributes: attributes)
        if abs(style.characterSpacing) > 0.001, let kernRange = KaraokeLineStyle.kernRange(in: text) {
            attributed.addAttribute(.kern, value: style.characterSpacing, range: kernRange)
        }

        storage.setAttributedString(attributed)
        textContainer.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)

        physicalLines = KaraokeSweepGeometry.physicalLines(
            in: layoutManager,
            characterRange: NSRange(location: 0, length: storage.length)
        )
        let used = layoutManager.usedRect(for: textContainer)
        let minimumHeight = layoutManager.defaultLineHeight(for: style.font)
        measuredTextSize = NSSize(width: ceil(used.width), height: ceil(max(used.height, minimumHeight)))
    }

    // MARK: - 阴影与扫词绘制通道

    private func drawWithShadows(
        in context: CGContext,
        shadows: ArraySlice<KaraokeShadowLayer>,
        content: () -> Void
    ) {
        guard let layer = shadows.first else {
            content()
            return
        }
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: layer.offset.width, height: -layer.offset.height),
            blur: layer.blurRadius * 2,
            color: layer.color.cgColor
        )
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        drawWithShadows(in: context, shadows: shadows.dropFirst(), content: content)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func drawUniformLine(color: NSColor, at origin: CGPoint) {
        let fullCharRange = NSRange(location: 0, length: storage.length)
        let fullGlyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: fullCharRange)
        layoutManager.drawGlyphs(forGlyphRange: fullGlyphRange, at: origin)
    }

    private func drawDiscreteWords(
        style: KaraokeLineStyle,
        wordProgresses: [LyricsWordProgress],
        visualPositionMs: Double?,
        at origin: CGPoint
    ) {
        let fullCharRange = NSRange(location: 0, length: storage.length)
        layoutManager.addTemporaryAttribute(.foregroundColor, value: style.unplayedColor, forCharacterRange: fullCharRange)
        for playedRange in KaraokeSweepGeometry.discretePlayedRanges(
            in: fullCharRange,
            wordProgresses: wordProgresses,
            visualPositionMs: visualPositionMs
        ) {
            layoutManager.addTemporaryAttribute(.foregroundColor, value: style.playedColor, forCharacterRange: playedRange)
        }
        let fullGlyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawGlyphs(forGlyphRange: fullGlyphRange, at: origin)
    }

    private func drawSweepPlans(
        _ plans: [KaraokeLinePlan],
        in context: CGContext,
        options: KaraokeDrawOptions,
        style: KaraokeLineStyle
    ) {
        let fullCharRange = NSRange(location: 0, length: storage.length)
        let origin = options.origin
        let hooks = KaraokeDrawHooks(
            drawBase: { [layoutManager] glyphs in layoutManager.drawGlyphs(forGlyphRange: glyphs, at: origin) },
            drawPlayed: { [layoutManager] glyphs, _ in layoutManager.drawGlyphs(forGlyphRange: glyphs, at: origin) },
            beginColor: { [layoutManager] color in
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: fullCharRange)
            },
            endColor: { [layoutManager] in
                layoutManager.addTemporaryAttribute(.foregroundColor, value: style.unplayedColor, forCharacterRange: fullCharRange)
            }
        )
        layoutManager.addTemporaryAttribute(.foregroundColor, value: style.unplayedColor, forCharacterRange: fullCharRange)
        for plan in plans {
            KaraokeSweepGeometry.draw(plan, in: context, options: options, hooks: hooks)
        }
    }

    private func drawGlowPass(
        _ plans: [KaraokeLinePlan],
        in context: CGContext,
        options: KaraokeDrawOptions,
        style: KaraokeLineStyle
    ) {
        let fullCharRange = NSRange(location: 0, length: storage.length)
        layoutManager.addTemporaryAttribute(.foregroundColor, value: style.playedColor, forCharacterRange: fullCharRange)
        for plan in plans {
            KaraokeSweepGeometry.drawGlowOverlay(plan, in: context, options: options) { glyphs in
                layoutManager.drawGlyphs(forGlyphRange: glyphs, at: options.origin)
            }
        }
    }

    private func clearTemporaryForegroundColors() {
        guard storage.length > 0 else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
    }
}
