import AppKit
import SwiftUI
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

/// 仅展示当前权威歌词组；不登记主歌词区的浏览状态或创建新的播放监听。
struct FloatingLyricsView: View {
    @ObservedObject var model: AppModel
    let isLocked: Bool
    var isScreenSleeping = false
    let onLock: () -> Void
    let onClose: () -> Void
    var onPresentMainWindow: () -> Void = {}
    @AppStorage(LyricsPanelView.translationsSettingKey) private var showsTranslations = true
    @AppStorage(LyricsPanelView.pronunciationsSettingKey) private var showsPronunciations = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @State private var isHovered = false
    @State private var toolbarFrame = CGRect.zero
    @State private var showsSettings = false
    private static let toolbarHeight: CGFloat = 34
    private static let bottomInset: CGFloat = 16
    /// 为上下行逐字上浮与强调光晕向内让渡 `>= 24pt` 未裁剪画布空间。
    private static let scrollTopBleed: CGFloat = 20
    private static let scrollBottomBleed: CGFloat = 16
    private static let lyricsAnchor = "floating-current-lyrics"
    private static let coordinateSpace = "floating-lyrics-window"

    private var showsToolbar: Bool { !isLocked && (isHovered || showsSettings || voiceOverEnabled || switchControlEnabled) }

    var body: some View {
        GeometryReader { geometry in
            let scrollTop = max(0, Self.toolbarHeight - Self.scrollTopBleed)
            let scrollBottom = max(0, Self.bottomInset - Self.scrollBottomBleed)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    lyricsContent(onContentChange: { proxy.scrollTo(Self.lyricsAnchor, anchor: .top) })
                        .transaction { $0.animation = nil }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: max(0, geometry.size.height - scrollTop - scrollBottom))
                        .id(Self.lyricsAnchor)
                }
                .scrollIndicators(.hidden)
                .padding(.top, scrollTop)
                .padding(.bottom, scrollBottom)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black.opacity(showsToolbar ? 0.20 : 0))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(showsToolbar ? 0.20 : 0), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .overlay {
            FloatingLyricsDragRegion(isEnabled: !isLocked, excludedRect: showsToolbar ? toolbarFrame : .zero,
                                     onHover: { isHovered = !isLocked && $0 })
        }
        .overlay(alignment: .topLeading) {
            Capsule().fill(.white.opacity(0.35)).frame(width: 28, height: 3)
                .padding(.leading, 16).padding(.top, 16).opacity(showsToolbar ? 1 : 0)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .overlay { FloatingLyricsResizeRegion(isEnabled: !isLocked) }
        .overlay(alignment: .topTrailing) {
            toolbar.padding(.trailing, 8).padding(.top, 3)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: FloatingLyricsToolbarFramePreference.self,
                                               value: geometry.frame(in: .named(Self.coordinateSpace)))
                    }
                }
                .opacity(showsToolbar ? 1 : 0)
                .allowsHitTesting(showsToolbar)
                .accessibilityHidden(!showsToolbar)
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onPreferenceChange(FloatingLyricsToolbarFramePreference.self) { toolbarFrame = $0 }
        .contentShape(Rectangle())
        .onChange(of: isLocked) { _, locked in if locked { isHovered = false; showsSettings = false } }
        .animation(reduceMotion || isLocked ? nil : .easeOut(duration: 0.15), value: showsToolbar)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("悬浮歌词")
    }

    @ViewBuilder
    private func lyricsContent(onContentChange: @escaping () -> Void) -> some View {
        if let panel = model.lyricsPanel {
            ObservedFloatingLyricsContent(model: model, panel: panel, showsTranslations: showsTranslations,
                                          showsPronunciations: showsPronunciations,
                                          isScreenSleeping: isScreenSleeping,
                                          onContentChange: onContentChange)
        } else {
            FloatingLyricsText(presentation: FloatingLyricsPresentation.resolve(
                snapshot: model.snapshot, panel: nil,
                display: model.lyricsCoordinator?.currentDisplay() ?? .empty,
                showsTranslations: showsTranslations,
                showsPronunciations: showsPronunciations
            ), onContentChange: onContentChange)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button { showsTranslations.toggle() } label: {
                Image(systemName: showsTranslations ? "character.bubble.fill" : "character.bubble")
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(PlaybackButtonStyle(isSelected: showsTranslations))
            .foregroundStyle(showsTranslations ? Color.appleMusicPink : .white.opacity(0.82))
            .accessibilityLabel(showsTranslations ? "隐藏悬浮歌词译文" : "显示悬浮歌词译文")
            .help(showsTranslations ? "隐藏译文" : "显示译文")
            Button { showsSettings.toggle() } label: {
                Image(systemName: "gearshape").frame(width: 28, height: 28)
            }
            .buttonStyle(PlaybackButtonStyle(isSelected: showsSettings))
            .foregroundStyle(.white.opacity(0.82))
            .accessibilityLabel("悬浮歌词设置")
            .help("悬浮歌词设置")
            .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                FloatingLyricsSettingsPopover(model: model, onFetch: {
                    showsSettings = false
                    FloatingLyricsActions.fetch(model, presentMainWindow: onPresentMainWindow)
                }, onImport: {
                    showsSettings = false
                    FloatingLyricsActions.importLyrics(model, presentMainWindow: onPresentMainWindow)
                }, onContinue: {
                    showsSettings = false
                    onPresentMainWindow()
                })
            }
            Button(action: onLock) { Image(systemName: "lock").frame(width: 28, height: 28) }
                .buttonStyle(PlaybackButtonStyle())
                .foregroundStyle(.white.opacity(0.82))
                .accessibilityLabel("锁定悬浮歌词")
                .help("锁定后鼠标穿透；将鼠标停在歌词上，等待锁标志出现后点击解锁")
            Button(action: onClose) { Image(systemName: "xmark").frame(width: 28, height: 28) }
                .buttonStyle(PlaybackButtonStyle())
                .foregroundStyle(.white.opacity(0.82))
                .accessibilityLabel("关闭悬浮歌词")
                .help("关闭悬浮歌词")
        }
        .font(.system(size: 14, weight: .medium))
        .padding(.horizontal, 3)
        .padding(.vertical, 1)
        .background(.black.opacity(0.32), in: Capsule())
    }
}

private struct FloatingLyricsToolbarFramePreference: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let frame = nextValue()
        // 设置弹窗等子树会传播默认空值，不能覆盖工具条实际测得的位置。
        if !frame.isEmpty { value = frame }
    }
}

/// 面板在暂停时仍能异步加载；直接观察当前实例，存储切换后由外层替换。
private struct ObservedFloatingLyricsContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject var panel: LyricsPanelModel
    let showsTranslations: Bool
    let showsPronunciations: Bool
    let isScreenSleeping: Bool
    let onContentChange: () -> Void
    @AppStorage(FloatingLyricsSettings.karaokeHighlightEnabledKey)
    private var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cursorGuard = FloatingKaraokeCursorGuard()
    @State private var clockReportedStale = false
    @State private var waveSettled = false

    private var isReadyForCurrentTrack: Bool {
        guard case .ready = panel.state,
              panel.displayedTrackKey == model.snapshot.trackKey,
              panel.displayedTrackEpoch == model.snapshot.trackEpoch else { return false }
        return true
    }

    private var hasWordTimedLyrics: Bool {
        isReadyForCurrentTrack && (model.lyricsCoordinator?.hasAnyWordSpans() == true)
    }

    private var trackDocumentIdentity: String {
        "\(model.snapshot.trackEpoch):\(model.snapshot.trackKey ?? ""):\(panel.currentDocumentId?.uuidString ?? "")"
    }

    private var shouldAnimate: Bool {
        guard karaokeHighlightEnabled, model.snapshot.status == .playing,
              model.snapshot.positionMs != nil, !clockReportedStale, !waveSettled,
              model.pendingSeek == nil, !isScreenSleeping, !reduceMotion,
              hasWordTimedLyrics, let coordinator = model.lyricsCoordinator,
              let documentId = panel.currentDocumentId else { return false }
        let estimate = model.estimatedPositionMs(nowMonotonicMs: AppModel.monotonicNowMs())
        guard !estimate.isStale, let positionMs = estimate.positionMs else { return false }
        let context = smoothClockContext(coordinator: coordinator, documentId: documentId, isPlaying: true)
        let visualMs = cursorGuard.previewVisualPositionMs(forEstimateMs: positionMs, context: context)
        return FloatingKaraokeCursorGuard.needsWaveFrames(
            coordinator: coordinator, playbackMs: positionMs,
            visualPositionMs: visualMs, durationMs: model.snapshot.durationMs
        )
    }

    var body: some View {
        TimelineView(.animation(paused: !shouldAnimate)) { _ in
            FloatingLyricsText(presentation: resolvePresentation(), onContentChange: onContentChange)
        }
        .onChange(of: trackDocumentIdentity) { _, _ in cursorGuard.reset(); if waveSettled { waveSettled = false } }
        .onChange(of: model.snapshot) { _, _ in
            if clockReportedStale { clockReportedStale = false }
            if waveSettled { waveSettled = false }
        }
        .onChange(of: panel.syncDisplay) { _, _ in if waveSettled { waveSettled = false } }
        .onChange(of: model.pendingSeek != nil) { _, pending in
            if pending { cursorGuard.reset(); if waveSettled { waveSettled = false } }
        }
        .onChange(of: isScreenSleeping) { _, sleeping in
            if sleeping { cursorGuard.reset() } else if waveSettled { waveSettled = false }
        }
        .onChange(of: karaokeHighlightEnabled) { _, enabled in
            if !enabled { cursorGuard.reset() }; if waveSettled { waveSettled = false }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { cursorGuard.reset() }; if waveSettled { waveSettled = false }
        }
    }

    private func resolvePresentation() -> FloatingLyricsPresentation {
        let snapshot = model.snapshot
        guard let coordinator = model.lyricsCoordinator else {
            cursorGuard.reset()
            return FloatingLyricsPresentation.resolve(
                snapshot: snapshot, panel: panel, display: .empty,
                showsTranslations: showsTranslations, showsPronunciations: showsPronunciations
            )
        }

        let nowMs = AppModel.monotonicNowMs()
        let rawEstimate = model.estimatedPositionMs(nowMonotonicMs: nowMs)
        reportStaleClockIfNeeded(isPlaying: snapshot.status == .playing, isStale: rawEstimate.isStale)

        let isPlayingTrack = snapshot.status == .playing && model.pendingSeek == nil && isReadyForCurrentTrack
        let isContinuousPlaying = isPlayingTrack && !rawEstimate.isStale && !reduceMotion
        let visualMs = stepVisualClock(
            coordinator: coordinator, rawEstimate: rawEstimate, nowMs: nowMs,
            isPlayingTrack: isPlayingTrack, isContinuousPlaying: isContinuousPlaying
        )
        let usesVisualQuery = karaokeHighlightEnabled
            && (isContinuousPlaying || (isPlayingTrack && rawEstimate.isStale))
            && isReadyForCurrentTrack && coordinator.hasAnyWordSpans()
        let (queryPlaybackMs, display) = resolveQueryDisplay(
            coordinator: coordinator, snapshot: snapshot, visualMs: visualMs, usesVisualQuery: usesVisualQuery
        )
        let progressesByLine = karaokeHighlightEnabled
            ? FloatingKaraokeCursorGuard.wordProgresses(
                coordinator: coordinator, lineIds: display.currentLineIds, playbackMs: queryPlaybackMs
            )
            : [:]

        if isContinuousPlaying, let visualMs {
            let needsMoreFrames = FloatingKaraokeCursorGuard.needsWaveFrames(
                coordinator: coordinator, display: display, progressesByLine: progressesByLine,
                visualPositionMs: visualMs, durationMs: snapshot.durationMs
            )
            if !needsMoreFrames, !waveSettled {
                DispatchQueue.main.async { if !waveSettled { waveSettled = true } }
            }
        }

        return FloatingLyricsPresentation.resolve(
            snapshot: snapshot, panel: panel, display: display,
            showsTranslations: showsTranslations, showsPronunciations: showsPronunciations,
            playbackPositionMs: queryPlaybackMs, wordProgressesByLine: progressesByLine,
            visualPositionMs: visualMs
        )
    }

    private func reportStaleClockIfNeeded(isPlaying: Bool, isStale: Bool) {
        if isPlaying, isStale, !clockReportedStale {
            DispatchQueue.main.async { if !clockReportedStale { clockReportedStale = true } }
        }
    }

    private func smoothClockContext(
        coordinator: PlaybackLyricsCoordinator, documentId: UUID, isPlaying: Bool
    ) -> KaraokeSmoothClock.Context {
        KaraokeSmoothClock.Context(
            isPlaying: isPlaying, trackEpoch: model.snapshot.trackEpoch,
            trackKey: model.snapshot.trackKey ?? "", documentId: documentId,
            userDelayMs: coordinator.currentDisplay().userDelayMs
        )
    }

    private func stepVisualClock(
        coordinator: PlaybackLyricsCoordinator, rawEstimate: PlaybackEstimate,
        nowMs: Int64, isPlayingTrack: Bool, isContinuousPlaying: Bool
    ) -> Double? {
        guard karaokeHighlightEnabled, isReadyForCurrentTrack, let documentId = panel.currentDocumentId else {
            cursorGuard.reset(); return nil
        }
        let effectiveEstimate: PlaybackEstimate = (rawEstimate.positionMs != nil || rawEstimate.isStale)
            ? rawEstimate
            : model.snapshot.positionMs.map { PlaybackEstimate(positionMs: $0, isExtrapolated: false, isStale: false) } ?? .none
        let context = smoothClockContext(coordinator: coordinator, documentId: documentId, isPlaying: isContinuousPlaying)
        // 播放中遇短暂陈旧样本时冻结在最后有效视觉位置，不回跳也不清空闪屏。
        return cursorGuard.step(
            estimate: effectiveEstimate, nowMonotonicMs: nowMs, context: context, allowStaleFreeze: isPlayingTrack
        )
    }

    private func resolveQueryDisplay(
        coordinator: PlaybackLyricsCoordinator, snapshot: PlaybackSnapshot,
        visualMs: Double?, usesVisualQuery: Bool
    ) -> (Int64?, PlaybackLyricsDisplay) {
        if usesVisualQuery, let visualMs {
            let roundedMs = Int64(visualMs.rounded())
            return (roundedMs, coordinator.display(atPlaybackMs: roundedMs, durationMs: snapshot.durationMs))
        }
        return (visualMs.map { Int64($0.rounded()) } ?? snapshot.positionMs, coordinator.currentDisplay())
    }
}

private struct FloatingLyricsText: View {
    let presentation: FloatingLyricsPresentation
    let onContentChange: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var originalSize = CGFloat(FloatingLyricsSettings.defaultFontSize)
    @ScaledMetric(relativeTo: .body) private var pronunciationSize = CGFloat(FloatingLyricsSettings.defaultPronunciationFontSize)
    @ScaledMetric(relativeTo: .body) private var translationSize = CGFloat(FloatingLyricsSettings.defaultTranslationFontSize)
    @AppStorage(FloatingLyricsSettings.fontSizePreferenceKey)
    private var fontSize = FloatingLyricsSettings.defaultFontSize
    @AppStorage(LyricsPronunciationDisplaySettings.fontSizePreferenceKey)
    private var pronunciationFontSize = LyricsPronunciationDisplaySettings.defaultFontSize
    @AppStorage(FloatingLyricsSettings.characterSpacingPreferenceKey)
    private var characterSpacing = FloatingLyricsSettings.defaultCharacterSpacing
    @AppStorage(FloatingLyricsSettings.karaokeHighlightEnabledKey)
    private var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    private var normalizedFontSize: CGFloat { CGFloat(FloatingLyricsSettings.normalizedFontSize(fontSize)) }
    private var fontScale: CGFloat { normalizedFontSize / CGFloat(FloatingLyricsSettings.defaultFontSize) }
    private var normalizedPronunciationSize: CGFloat {
        let configured = CGFloat(LyricsPronunciationDisplaySettings.normalizedFontSize(pronunciationFontSize))
        return pronunciationSize * (configured / CGFloat(FloatingLyricsSettings.defaultPronunciationFontSize)) * fontScale
    }
    private var normalizedCharacterSpacing: CGFloat { CGFloat(FloatingLyricsSettings.normalizedCharacterSpacing(characterSpacing)) }
    private static let wrappedLineSpacing: CGFloat = 3
    private static let translationSpacing: CGFloat = 4
    private static let lyricGroupSpacing: CGFloat = 12
    private static let backgroundVocalScale: CGFloat = 0.84
    private static let contentHorizontalPadding: CGFloat = 24
    private static let currentTopPadding: CGFloat = 24
    private static let currentBottomPadding: CGFloat = 24

    var body: some View {
        Group {
            switch presentation {
            case let .current(lines):
                VStack(spacing: Self.lyricGroupSpacing) {
                    ForEach(lines) { line in lyricLineView(line) }
                }
                .padding(.top, Self.currentTopPadding)
                .padding(.bottom, Self.currentBottomPadding)
            case let .waiting(interval):
                message(interval.kind == .prelude ? "前奏中，等待歌词…" : "间奏中，等待下一句…")
            case let .message(text):
                message(text)
            }
        }
        .padding(.horizontal, Self.contentHorizontalPadding)
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .lineSpacing(Self.wrappedLineSpacing)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .onAppear(perform: onContentChange)
        .onChange(of: presentation.contentKey) { _, _ in onContentChange() }
        .onChange(of: normalizedCharacterSpacing) { _, _ in onContentChange() }
        .onChange(of: normalizedFontSize) { _, _ in onContentChange() }
        .onChange(of: pronunciationFontSize) { _, _ in onContentChange() }
    }

    @ViewBuilder
    private func lyricLineView(_ line: FloatingLyricsPresentation.Line) -> some View {
        let lineFontSize = originalSize * fontScale * (line.isBackground ? Self.backgroundVocalScale : 1.0)
        VStack(spacing: Self.translationSpacing) {
            if karaokeHighlightEnabled, line.hasWordSpans, let progresses = line.wordProgresses {
                let style = KaraokeLineStyle.floatingLyrics(
                    fontSize: lineFontSize, weight: line.isBackground ? .medium : .semibold,
                    characterSpacing: normalizedCharacterSpacing, lineSpacing: Self.wrappedLineSpacing,
                    isBackground: line.isBackground
                )
                KaraokeLineView(
                    text: line.text, style: style, wordProgresses: progresses,
                    visualPositionMs: line.visualPositionMs, reduceMotion: reduceMotion
                )
                .padding(.horizontal, -style.shadowPadding)
                .padding(.vertical, -style.shadowPadding)
            } else {
                Text(line.text)
                    .tracking(normalizedCharacterSpacing)
                    .font(.system(size: lineFontSize, weight: line.isBackground ? .medium : .semibold))
                    .foregroundStyle(.white.opacity(line.isBackground ? 0.84 : 1.0))
                    .modifier(FloatingLyricsTextShadow())
            }
            if let pronunciation = line.pronunciation {
                Text(pronunciation).tracking(normalizedCharacterSpacing)
                    .font(.system(size: normalizedPronunciationSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .modifier(FloatingLyricsTextShadow())
                if line.pronunciationNeedsReview {
                    Text("注音待复核").font(.caption2).foregroundStyle(.orange)
                        .modifier(FloatingLyricsTextShadow())
                }
            }
            if let translation = line.translation {
                Text(translation).tracking(normalizedCharacterSpacing)
                    .font(.system(size: translationSize * fontScale, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                    .modifier(FloatingLyricsTextShadow())
                if line.translationNeedsReview {
                    Text("译文待复核").font(.caption2).foregroundStyle(.orange)
                        .modifier(FloatingLyricsTextShadow())
                }
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.white.opacity(0.85))
            .modifier(FloatingLyricsTextShadow())
    }
}

private struct FloatingLyricsTextShadow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(0.96), radius: 1)
            .shadow(color: .black.opacity(0.88), radius: 4, x: 0, y: 1)
    }
}

struct FloatingLyricsToggleButton: View {
    @ObservedObject var controller: FloatingLyricsWindowController
    let model: AppModel

    private var isPresentedAndLocked: Bool { controller.isPresented && controller.isLocked }
    private var label: String {
        if isPresentedAndLocked { return "解锁悬浮歌词" }
        return controller.isPresented ? "关闭悬浮歌词" : "显示悬浮歌词"
    }
    private var symbol: String {
        if isPresentedAndLocked { return "lock.fill" }
        return controller.isPresented ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle"
    }

    var body: some View {
        Button(action: toggleFloatingLyrics) {
            Image(systemName: symbol)
                .font(.system(size: PlaybackControlSizing.iconSize, weight: .medium))
                .foregroundStyle(controller.isPresented ? Color.appleMusicPink : .secondary)
                .frame(width: PlaybackControlSizing.optionSide, height: PlaybackControlSizing.optionSide)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlaybackButtonStyle(isSelected: controller.isPresented))
        .accessibilityLabel(label)
        .help(isPresentedAndLocked ? "解锁悬浮歌词并保持显示" : label)
        .contextMenu {
            if controller.isPresented {
                Button(controller.isLocked ? "解锁悬浮歌词" : "锁定悬浮歌词") { controller.toggleLock() }
                Button("关闭悬浮歌词") { controller.close() }
            } else {
                Button("显示悬浮歌词") { controller.show(model: model) }
            }
        }
    }

    private func toggleFloatingLyrics() {
        if isPresentedAndLocked { controller.setLocked(false) } else { controller.toggle(model: model) }
    }
}
