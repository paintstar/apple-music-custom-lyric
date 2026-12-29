import AppKit
import SwiftUI
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine
import QuartzCore

/// 精确文本坐标 + 原生裁剪区滚动，避免 LazyVStack 远距离 seek 的行高估算误差。
struct NativeLyricsScrollView: NSViewRepresentable {
    let document: LyricDocument
    let typography: LyricsTypography
    let showTranslations: Bool
    var showPronunciations = true
    let currentLineIds: Set<UUID>
    let request: LyricsPanelModel.ScrollAnchorRequest?
    let followsPlayback: Bool
    let reduceMotion: Bool
    let onInteraction: () -> Void
    let onDragStateChange: (Bool) -> Void
    let onTapLine: (UUID) -> Void
    var canSeek = false
    var interactionIdentity = ""
    var canonicalTrackKey = ""
    var viewportAnchorFraction = LyricsViewportAnchorKey.defaultValue
    var waitingInterval: LyricsWaitingInterval?
    /// 只读既有受限播放时钟；nil 表示未知、过期或 seek 中，保持静态。
    var waitingPosition: (() -> Int64?)?
    var waitingIsPlaying = false
    var focusesPlayback = false
    var focusBlurRadius: CGFloat = CGFloat(LyricsFocusBlurSettings.defaultRadius)
    var userDelayMs: Int64 = 0
    var trackEpoch = 0
    var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    var karaokeCursorGuard: FloatingKaraokeCursorGuard?
    var karaokePosition: (() -> Int64?)?
    var karaokeEstimate: (() -> PlaybackEstimate)?
    var wordProgressesForLine: ((UUID, Int64) -> [LyricsWordProgress]?)?
    var karaokeIsPlaying = false
    var karaokeWakeCount: UInt64 = 0
    var vocabularyOccurrences: [VocabularyOccurrence] = []
    var isClozeMode = false
    var onWordSelection: ((LyricsWordSelection?) -> Void)?
    var onRequestWordStudy: ((LyricsWordSelection) -> Void)?
    var onRequestLineStudy: ((UUID, CGRect) -> Void)?
    var onRequestLineEdit: ((UUID, CGRect) -> Void)?
    var resolveLineLoopMenuState: ((UUID) -> LyricsLineLoopMenuState?)?
    var onToggleSingleLineLoop: ((UUID) -> Void)?
    var onSetABLoopAnchor: ((UUID) -> Void)?
    var onCompleteABLoop: ((UUID) -> Void)?
    var clearSelectionToken = 0

    var resolvedViewportAnchorFraction: CGFloat { LyricsViewportAnchorKey.clamped(viewportAnchorFraction) }

    func makeNSView(context: Context) -> LyricsScrollView {
        LyricsScrollView()
    }

    func updateNSView(_ view: LyricsScrollView, context: Context) {
        view.onTapLine = onTapLine
        view.catcher.onInteraction = { [weak view] in
            view?.beginUserInteraction()
            onInteraction()
        }
        view.catcher.onDragStateChange = { [weak view] active in
            view?.cancelAnimation()
            if active { view?.beginUserInteraction() }
            onDragStateChange(active)
        }
        view.configure(self)
    }

    static func dismantleNSView(_ view: LyricsScrollView, coordinator: ()) {
        view.prepareForRemoval()
    }
}

@MainActor
final class LyricsScrollView: NSScrollView {
    let textLayout = LyricsTextLayout()
    let catcher = ScrollWheelCatcher()
    let lyricsScroller = LyricsOverlayScroller()
    var onTapLine: ((UUID) -> Void)?
    let canvas: NSView = LyricsDocumentCanvas()
    let waitingIndicator = InterludeDotsView()
    let displayLinkTarget = LyricsDisplayLinkTarget()
    nonisolated(unsafe) var frameLink: CADisplayLink?
    var lastFrameTime: TimeInterval?
    var scrollMotion: LyricsScrollMotion?
    var jump: LyricsJumpTransition?
    var rowCascade = LyricsRowCascadeMotion()
    var waitingNeedsFrames = false
    var karaokeNeedsFrames = false
    let fallbackKaraokeCursorGuard = FloatingKaraokeCursorGuard()
    let karaokeDriverId = UUID()
    weak var boundKaraokeCursorGuard: FloatingKaraokeCursorGuard?
    var karaokeCursorGuard: FloatingKaraokeCursorGuard { configuration?.karaokeCursorGuard ?? fallbackKaraokeCursorGuard }
    var isConfiguring = false
    var hasActiveDisplayLink: Bool { frameLink != nil }
    var isScrollAnimating: Bool { scrollMotion != nil || jump != nil || hasActiveRowCascade }
    var hasActiveRowCascade: Bool { !rowCascade.isIdle }
    var contentKey: String?
    private var measuredSize: NSSize = .zero
    private var measuredDocumentSize: NSSize = .zero
    var needsTextLayout = true
    private var isLayingOutText = false
    var appliedStudyMarksKey: StudyMarksKey?
    var hasActiveWordSelection = false
    var lastClearSelectionToken = 0
    /// 嵌套配置、重排和动画定位都不能被误认为用户浏览。
    private var programmaticScrollDepth = 0
    var accessibilityRows: [UUID: LyricRowAccessibilityElement] = [:]
    var lastRequestId: UUID?
    var configuration: NativeLyricsScrollView?
    var targetLineId: UUID?
    var targetPrefersWaitingSlot = true
    var textTopInset: CGFloat = 0
    private var viewportAnchorOffset: CGFloat {
        contentSize.height * (configuration?.resolvedViewportAnchorFraction ?? LyricsViewportAnchorKey.defaultValue)
    }
    nonisolated(unsafe) private var geometryTimer: Timer?
    private var isGeometrySettled = false
    /// AppKit 的窗口动画会在 SwiftUI 布局返回后继续校正 bounds；仅延后无事件滚动兜底。
    private let geometrySettleInterval: TimeInterval = 0.2
    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        scrollerStyle = .overlay
        autohidesScrollers = true
        verticalScroller = lyricsScroller
        lyricsScroller.onPointerEnter = { [weak self] in self?.flashScrollers() }
        borderType = .noBorder
        let clip = LyricsClipView()
        clip.drawsBackground = false
        clip.onBoundsChange = { [weak self] in self?.clipBoundsDidChange() }
        contentView = clip
        documentView = canvas
        canvas.addSubview(textLayout.textView)
        canvas.addSubview(waitingIndicator)
        displayLinkTarget.owner = self
        textLayout.onNeedsAnimation = { [weak self] in self?.ensureDisplayLink() }
        textLayout.textView.lineAtPoint = { [weak self] point in self?.replayableRow(at: point)?.id }
        textLayout.textView.hoverLineAtPoint = { [weak self] point in self?.hoverableRow(at: point)?.id }
        textLayout.textView.onHoverLine = { [weak self] id in self?.textLayout.hover(lineId: id) }
        textLayout.textView.replayCursorRects = { [weak self] in
            self?.visibleReplayRows().map(\.interactionFrame) ?? []
        }
        textLayout.textView.onHasTextSelectionChanged = { [weak self] _ in
            self?.handleTextSelectionPresenceChanged()
        }
        installStudyCallbacks()
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        catcher.install(in: self)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if window == nil {
            textLayout.textView.clearInteraction()
            lyricsScroller.endPointerHover()
            stopAllFrames()
            geometryTimer?.invalidate()
            geometryTimer = nil
            isGeometrySettled = false
        } else {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowVisibilityChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: window
            )
            waitForStableGeometry()
            updateKaraokeHighlights()
            ensureDisplayLink()
        }
    }

    @objc private func windowResignedKey() {
        textLayout.textView.clearInteraction()
        lyricsScroller.endPointerHover()
    }

    @objc private func windowVisibilityChanged() {
        guard window?.occlusionState.contains(.visible) == true else {
            stopAllFrames()
            return
        }
        updateWaitingIndicator()
        updateKaraokeHighlights()
        if configuration?.followsPlayback == true, let targetLineId,
           let target = offset(for: targetLineId, prefersWaitingSlot: targetPrefersWaitingSlot) {
            cancelAnimation()
            setScrollOffset(target)
        }
        ensureDisplayLink()
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { waitForStableGeometry() }
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        super.setFrameSize(newSize)
    }

    override func tile() {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        super.tile()
    }

    override func layout() {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        super.layout()
        layoutTextIfNeeded()
    }

    func configure(_ value: NativeLyricsScrollView) {
        isConfiguring = true
        programmaticScrollDepth += 1
        defer {
            // 配置可能取消错峰或直接定位，等最终坐标确定后只刷新一次。
            updateAccessibilityRows()
            programmaticScrollDepth -= 1
            isConfiguring = false
        }
        textLayout.animatesEmphasis = !value.reduceMotion
        if value.reduceMotion {
            textLayout.finishEmphasis()
            cancelAnimation()
        }
        let interactionChanged = configuration?.interactionIdentity != value.interactionIdentity
            || configuration?.canSeek != value.canSeek
        bindKaraokeCursorGuard(value.karaokeCursorGuard)
        configuration = value
        lyricsScroller.followsPlayback = value.followsPlayback
        onTapLine = value.onTapLine
        textLayout.textView.onReplayLine = value.onTapLine
        if interactionChanged {
            textLayout.textView.clearInteraction()
            accessibilityRows.removeAll()
        }
        let didRebuild = rebuildDocumentIfNeeded(value)
        let selectionClearedByToken = clearSelectionIfRequested(token: value.clearSelectionToken)
        syncStudyMarksIfNeeded(
            document: value.document,
            occurrences: value.vocabularyOccurrences,
            isClozeMode: value.isClozeMode,
            didRebuild: didRebuild
        )
        let transfersFocus = applyFocusAndHighlight(
            value,
            didRebuild: didRebuild,
            interactionChanged: interactionChanged
        )
        layoutTextIfNeeded()
        updateWaitingIndicator()
        updateKaraokeHighlights()
        if selectionClearedByToken {
            textLayout.refreshEmphasisForSelectionChange()
        }
        ensureDisplayLink()
        if !value.followsPlayback { cancelAnimation() }
        if value.reduceMotion, value.followsPlayback, let targetLineId,
           let target = offset(for: targetLineId, prefersWaitingSlot: targetPrefersWaitingSlot) {
            // 开关减少动态效果时请求 ID 可能不变，仍须完成被中断的当前定位。
            setScrollOffset(target)
        }
        guard value.followsPlayback, let request = value.request,
              request.requestId != lastRequestId, textLayout.rowIndices[request.lineId] != nil else { return }
        let animate = lastRequestId != nil && !value.reduceMotion
        lastRequestId = request.requestId
        let previousLineId = targetLineId
        targetLineId = request.lineId
        targetPrefersWaitingSlot = request.prefersWaitingSlot
        scroll(
            to: request.lineId,
            animated: animate,
            previousLineId: previousLineId,
            transfersFocus: transfersFocus,
            prefersWaitingSlot: request.prefersWaitingSlot
        )
    }

    private func layoutTextIfNeeded() {
        guard !isLayingOutText, contentSize.width > 0, contentSize.height > 0 else { return }
        let viewport = contentSize
        let anchorOffset = viewportAnchorOffset
        guard needsTextLayout || measuredSize != viewport || textTopInset != anchorOffset else { return }
        isLayingOutText = true
        defer { isLayingOutText = false }
        cancelAnimation()
        textLayout.textView.clearInteraction()
        let oldInset = textTopInset
        let oldOffset = contentView.bounds.minY
        // 留白与滚动目标共用宿主锚点，首句和末句也能停在同一视口位置。
        textTopInset = anchorOffset
        let widthChanged = measuredSize.width != viewport.width
        let textHeight: CGFloat
        if needsTextLayout || widthChanged {
            textHeight = textLayout.layout(width: viewport.width)
        } else {
            textHeight = measuredDocumentSize.height - measuredSize.height
        }
        canvas.frame = NSRect(x: 0, y: 0, width: viewport.width, height: max(viewport.height, textHeight + viewport.height))
        // 首句回滚、末句跟进时允许字形进入画布两端已有的留白。让容器原点仍在本地 (0, 0)，
        // 排版与交互坐标不变，也不增加可滚动距离。
        let textView = textLayout.textView
        textView.frame = canvas.bounds
        textView.setBoundsOrigin(NSPoint(x: 0, y: -textTopInset))
        textView.textContainerInset = NSSize(width: 0, height: textTopInset)
        textView.invalidateTextContainerOrigin()
        measuredSize = viewport
        measuredDocumentSize = canvas.frame.size
        needsTextLayout = false
        if configuration?.followsPlayback == true,
           let targetLineId, let target = offset(for: targetLineId, prefersWaitingSlot: targetPrefersWaitingSlot) {
            setScrollOffset(target)
        } else {
            setScrollOffset(oldOffset + textTopInset - oldInset, alignsToBacking: false)
        }
        updateWaitingIndicator()
        updateKaraokeHighlights()
        if !isConfiguring { updateAccessibilityRows() }
        waitForStableGeometry()
    }

    func offset(for lineId: UUID, prefersWaitingSlot: Bool = true) -> CGFloat? {
        guard let index = textLayout.rowIndices[lineId] else { return nil }
        let rowY: CGFloat
        if prefersWaitingSlot,
           let interval = configuration?.waitingInterval, interval.shouldShowIndicator,
           (interval.anchorLineId ?? interval.nextLineId) == lineId,
           let slotFrame = textLayout.waitingSlotFrame(for: interval) {
            rowY = slotFrame.minY
        } else {
            rowY = textLayout.rows[index].frame.minY
        }
        return clampedOffset(rowY + textTopInset - viewportAnchorOffset, alignsToBacking: true)
    }

    private func clampedOffset(_ proposed: CGFloat, alignsToBacking: Bool) -> CGFloat {
        let limit = max(0, canvas.frame.height - contentSize.height)
        let offset = min(max(0, proposed), limit)
        guard alignsToBacking, let window else { return offset }
        // 一次移动整设备像素，原文、注音和译文保持同一栅格位移。
        let scale = window.backingScaleFactor
        return min((offset * scale).rounded(), (limit * scale).rounded(.down)) / scale
    }

    func setScrollOffset(_ value: CGFloat, alignsToBacking: Bool = true) {
        programmaticScrollDepth += 1
        defer { programmaticScrollDepth -= 1 }
        let destination = NSPoint(x: 0, y: clampedOffset(value, alignsToBacking: alignsToBacking))
        guard contentView.bounds.origin != destination else { return }
        contentView.scroll(to: destination)
        reflectScrolledClipView(contentView)
    }

    func beginUserInteraction() {
        cancelAnimation()
        lyricsScroller.followsPlayback = false
        textLayout.focusesPlayback = false
    }

    private func waitForStableGeometry() {
        isGeometrySettled = false
        geometryTimer?.invalidate()
        let timer = Timer(timeInterval: geometrySettleInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isGeometrySettled = true
                self?.geometryTimer = nil
            }
        }
        geometryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func prepareForRemoval() {
        stopAllFrames()
        releaseAllKaraokeCursorGuards()
        textLayout.focusesPlayback = false
        geometryTimer?.invalidate()
        geometryTimer = nil
        isGeometrySettled = false
        configuration = nil
        waitingNeedsFrames = false
        karaokeNeedsFrames = false
        _ = textLayout.clearKaraokeOverlays()
        waitingIndicator.configure(interval: nil, positionMs: nil, reduceMotion: true)
        textLayout.onNeedsAnimation = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        textLayout.textView.clearInteraction()
        textLayout.textView.onReplayLine = nil
        textLayout.textView.onHasTextSelectionChanged = nil
        clearStudyCallbacks()
        lyricsScroller.endPointerHover()
        lyricsScroller.onPointerEnter = nil
        accessibilityRows.removeAll()
        canvas.setAccessibilityChildren([textLayout.textView])
        catcher.onInteraction = nil
        catcher.onDragStateChange = nil
        catcher.remove()
    }

    private func clipBoundsDidChange() {
        textLayout.textView.clearInteraction()
        // 逐行偏移在视口变更后才计算，等同一帧绘制坐标就绪后统一更新。
        if !isConfiguring, !isLayingOutText, !hasActiveRowCascade { updateAccessibilityRows() }
        refreshSelectionBarIfActive()
        guard isGeometrySettled, programmaticScrollDepth == 0, !isLayingOutText,
              !needsTextLayout, contentSize == measuredSize,
              canvas.frame.size == measuredDocumentSize else { return }
        // 缩小窗口时 AppKit 可能先约束旧 bounds、稍后才重排；视口与文档尺寸都要稳定。
        // 辅助功能、键盘与选中文字后的滚动可能没有 NSEvent，仍采用同一浏览语义。
        beginUserInteraction()
        configuration?.onInteraction()
    }

    func refreshCascadePresentation() {
        textLayout.textView.needsDisplay = true
        if !isConfiguring, !isLayingOutText { updateAccessibilityRows() }
    }

    isolated deinit {
        frameLink?.invalidate()
        geometryTimer?.invalidate()
        boundKaraokeCursorGuard?.setDriverActive(karaokeDriverId, active: false)
        fallbackKaraokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
    }
}

private extension LyricsScrollView {
    func replayableRow(at point: NSPoint) -> LyricsTextLayout.Row? {
        guard configuration?.canSeek == true, let row = textLayout.row(at: point), row.timed, !row.isBlank else { return nil }
        return row
    }

    func hoverableRow(at point: NSPoint) -> LyricsTextLayout.Row? {
        if let replayable = replayableRow(at: point) { return replayable }
        guard textLayout.clozeEnabled || textLayout.focusesPlayback else { return nil }
        return textLayout.nonBlankRow(at: point)
    }

    func visibleReplayRows() -> [LyricsTextLayout.Row] {
        guard !needsTextLayout, configuration?.canSeek == true else { return [] }
        let visible = contentView.bounds.offsetBy(dx: 0, dy: -textTopInset).insetBy(dx: 0, dy: -40)
        return textLayout.presentedRows(in: visible).filter { $0.timed && !$0.isBlank }
    }

    func updateAccessibilityRows() {
        let rows = visibleReplayRows()
        let visibleIds = Set(rows.map(\.id))
        for id in Set(accessibilityRows.keys).subtracting(visibleIds) { accessibilityRows.removeValue(forKey: id) }
        for row in rows {
            let element: LyricRowAccessibilityElement
            if let existing = accessibilityRows[row.id] { element = existing } else {
                let expectedContent = contentKey
                let expectedIdentity = configuration?.interactionIdentity
                element = LyricRowAccessibilityElement(lineId: row.id) { [weak self] id in
                    guard let self, self.configuration?.canSeek == true,
                          self.contentKey == expectedContent,
                          self.configuration?.interactionIdentity == expectedIdentity else { return false }
                    self.onTapLine?(id)
                    return true
                }
                let originalText = textLayout.storage.attributedSubstring(from: row.originalRange).string
                element.setAccessibilityLabel("重听这句：" + originalText)
                element.setAccessibilityParent(canvas)
                accessibilityRows[row.id] = element
            }
            element.setAccessibilityValue(configuration?.currentLineIds.contains(row.id) == true ? "当前歌词" : "")
            element.setAccessibilityFrameInParentSpace(row.interactionFrame.offsetBy(dx: 0, dy: textTopInset))
        }
        let waitingChildren: [NSView] = waitingIndicator.isHidden ? [] : [waitingIndicator]
        canvas.setAccessibilityChildren([textLayout.textView] + waitingChildren + rows.compactMap { accessibilityRows[$0.id] })
        window?.invalidateCursorRects(for: textLayout.textView)
    }
}
