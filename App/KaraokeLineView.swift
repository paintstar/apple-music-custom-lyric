import AppKit
import SwiftUI
import ShinLyricsEngine

/// 承载 `KaraokeLineRenderer` 的无拦截 AppKit 视图：
/// - `hitTest -> nil`，不干扰悬浮窗拖动、缩放或锁定穿透；
/// - 仅在文本/样式/宽度变化时触发布局与 `invalidateIntrinsicContentSize()`，60/120Hz 逐字扫词仅重绘。
@MainActor
final class KaraokeLineNSView: NSView {
    private let renderer = KaraokeLineRenderer()
    private var text = ""
    private var style: KaraokeLineStyle = .floatingLyrics(
        fontSize: CGFloat(FloatingLyricsSettings.defaultFontSize),
        weight: .semibold,
        characterSpacing: 0,
        lineSpacing: 3,
        isBackground: false
    )
    private var wordProgresses: [LyricsWordProgress] = []
    private var visualPositionMs: Double?
    private var reduceMotion = false
    private var layoutContainerWidth: CGFloat = 400

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var shadowPadding: CGFloat { style.shadowPadding }

    override var intrinsicContentSize: NSSize {
        let pad = shadowPadding
        let textSize = renderer.measureSize(
            forText: text,
            style: style,
            containerWidth: max(1, layoutContainerWidth)
        )
        return NSSize(
            width: max(1, ceil(layoutContainerWidth) + pad * 2),
            height: max(1, ceil(textSize.height) + pad * 2)
        )
    }

    func update(
        text: String,
        style: KaraokeLineStyle,
        wordProgresses: [LyricsWordProgress],
        visualPositionMs: Double? = nil,
        reduceMotion: Bool
    ) {
        let textChanged = self.text != text
        let styleChanged = self.style != style
        let progressChanged = self.wordProgresses != wordProgresses
        let motionChanged = self.reduceMotion != reduceMotion
        let visualTimeChanged = self.visualPositionMs != visualPositionMs

        let hadActiveWave = self.visualPositionMs.map {
            KaraokeWaveEnvelope.isAnimating(wordProgresses: self.wordProgresses, atVisualMs: $0)
        } ?? false
        let hasActiveWave = visualPositionMs.map {
            KaraokeWaveEnvelope.isAnimating(wordProgresses: wordProgresses, atVisualMs: $0)
        } ?? false
        let effectiveVisualChange = visualTimeChanged && (!reduceMotion && (hadActiveWave || hasActiveWave))

        guard textChanged || styleChanged || progressChanged || motionChanged || effectiveVisualChange else {
            self.visualPositionMs = visualPositionMs
            return
        }

        self.text = text
        self.style = style
        self.wordProgresses = wordProgresses
        self.visualPositionMs = visualPositionMs
        self.reduceMotion = reduceMotion

        if textChanged {
            setAccessibilityLabel(text)
            setAccessibilityValue(text)
        }
        let widthForLayout = bounds.width > 0 ? max(1, bounds.width - style.shadowPadding * 2) : layoutContainerWidth
        let didRelayout = renderer.configure(text: text, style: style, containerWidth: widthForLayout)
        if didRelayout || textChanged || styleChanged {
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    func measuredViewSize(forAvailableWidth availableWidth: CGFloat) -> CGSize {
        let pad = style.shadowPadding
        let innerWidth = max(1, availableWidth - pad * 2)
        if abs(layoutContainerWidth - innerWidth) > 0.5 {
            layoutContainerWidth = innerWidth
        }
        let textSize = renderer.measureSize(forText: text, style: style, containerWidth: innerWidth)
        return CGSize(
            width: max(1, availableWidth),
            height: max(1, ceil(textSize.height) + pad * 2)
        )
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let innerWidth = max(1, newSize.width - style.shadowPadding * 2)
        if abs(layoutContainerWidth - innerWidth) > 0.5 {
            layoutContainerWidth = innerWidth
            renderer.configure(text: text, style: style, containerWidth: innerWidth)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let pad = style.shadowPadding
        let innerWidth = max(1, bounds.width - pad * 2)
        renderer.backingScaleFactor = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        renderer.configure(text: text, style: style, containerWidth: innerWidth)
        renderer.draw(
            in: context,
            origin: CGPoint(x: pad, y: pad),
            wordProgresses: wordProgresses,
            visualPositionMs: visualPositionMs,
            reduceMotion: reduceMotion
        )
    }
}

/// 逐字高亮单行的 SwiftUI 桥接封装（不破坏外层 `ScrollView` 长句测量、双层阴影与上浮/强调光晕溢出）。
struct KaraokeLineView: NSViewRepresentable {
    let text: String
    let style: KaraokeLineStyle
    let wordProgresses: [LyricsWordProgress]
    var visualPositionMs: Double?
    let reduceMotion: Bool

    func makeNSView(context: Context) -> KaraokeLineNSView {
        let view = KaraokeLineNSView(frame: .zero)
        view.update(
            text: text,
            style: style,
            wordProgresses: wordProgresses,
            visualPositionMs: visualPositionMs,
            reduceMotion: reduceMotion
        )
        return view
    }

    func updateNSView(_ nsView: KaraokeLineNSView, context: Context) {
        nsView.update(
            text: text,
            style: style,
            wordProgresses: wordProgresses,
            visualPositionMs: visualPositionMs,
            reduceMotion: reduceMotion
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: KaraokeLineNSView,
        context: Context
    ) -> CGSize? {
        nsView.update(
            text: text,
            style: style,
            wordProgresses: wordProgresses,
            visualPositionMs: visualPositionMs,
            reduceMotion: reduceMotion
        )
        let fallbackWidth = nsView.bounds.width > 0 ? nsView.bounds.width : 480
        let availableWidth = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? fallbackWidth
        return nsView.measuredViewSize(forAvailableWidth: availableWidth)
    }
}
