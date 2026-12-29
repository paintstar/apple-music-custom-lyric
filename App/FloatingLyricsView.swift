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
    @AppStorage(FloatingLyricsSettings.backdropOpacityPreferenceKey)
    private var backdropOpacity = FloatingLyricsSettings.defaultBackdropOpacity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled
    @State private var isHovered = false
    @State private var toolbarFrame = CGRect.zero
    @State private var showsSettings = false
    private static let coordinateSpace = "floating-lyrics-window"

    private var reservesToolbarSpace: Bool { !isLocked && (voiceOverEnabled || switchControlEnabled) }
    private var showsToolbar: Bool { !isLocked && (isHovered || showsSettings || voiceOverEnabled || switchControlEnabled) }
    private var normalizedBackdropOpacity: Double { FloatingLyricsSettings.normalizedBackdropOpacity(backdropOpacity) }
    private var effectiveBackdropOpacity: Double { max(normalizedBackdropOpacity, showsToolbar ? 0.20 : 0) }
    private var effectiveBorderOpacity: Double { showsToolbar ? 0.20 : (normalizedBackdropOpacity > 0 ? 0.12 : 0) }

    var body: some View {
        GeometryReader { geometry in
            lyricsContent(availableSize: geometry.size)
        }
        .background { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.black.opacity(effectiveBackdropOpacity)) }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(effectiveBorderOpacity), lineWidth: 0.75).allowsHitTesting(false)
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
                .opacity(showsToolbar ? 1 : 0).allowsHitTesting(showsToolbar).accessibilityHidden(!showsToolbar)
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onPreferenceChange(FloatingLyricsToolbarFramePreference.self) { toolbarFrame = $0 }
        .contentShape(Rectangle())
        .onChange(of: isLocked) { _, locked in if locked { isHovered = false; showsSettings = false } }
        .animation(reduceMotion || isLocked ? nil : .easeOut(duration: 0.15), value: showsToolbar)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain).accessibilityLabel("悬浮歌词")
    }

    @ViewBuilder
    private func lyricsContent(availableSize: CGSize) -> some View {
        if let panel = model.lyricsPanel {
            ObservedFloatingLyricsContent(model: model, panel: panel, showsTranslations: showsTranslations,
                                          showsPronunciations: showsPronunciations, isScreenSleeping: isScreenSleeping,
                                          reservesToolbarSpace: reservesToolbarSpace, availableSize: availableSize)
                .id(ObjectIdentifier(panel))
        } else {
            FloatingLyricsStage(presentation: FloatingLyricsPresentation.resolve(
                snapshot: model.snapshot, panel: nil, display: model.lyricsCoordinator?.currentDisplay() ?? .empty,
                showsTranslations: showsTranslations, showsPronunciations: showsPronunciations
            ), availableSize: availableSize, reservesToolbarSpace: reservesToolbarSpace, isSeeking: model.pendingSeek != nil,
               slotMemory: FloatingLyricsSlotMemory(), trackDocumentIdentity: "",
               playbackPositionMs: model.lyricsSynchronizedSnapshot(for: model.snapshot).positionMs)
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
            Button { showsSettings.toggle() } label: { Image(systemName: "gearshape").frame(width: 28, height: 28) }
                .buttonStyle(PlaybackButtonStyle(isSelected: showsSettings))
                .foregroundStyle(.white.opacity(0.82))
                .accessibilityLabel("悬浮歌词设置").help("悬浮歌词设置")
                .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                    FloatingLyricsSettingsPopover(
                        model: model,
                        onFetch: { showsSettings = false; FloatingLyricsActions.fetch(model, presentMainWindow: onPresentMainWindow) },
                        onImport: {
                            showsSettings = false
                            FloatingLyricsActions.importLyrics(model, presentMainWindow: onPresentMainWindow)
                        },
                        onContinue: { showsSettings = false; onPresentMainWindow() }
                    )
                }
            Button(action: onLock) { Image(systemName: "lock").frame(width: 28, height: 28) }
                .buttonStyle(PlaybackButtonStyle()).foregroundStyle(.white.opacity(0.82))
                .accessibilityLabel("锁定悬浮歌词")
                .help("锁定后鼠标穿透；将鼠标停在歌词上，等待锁标志出现后点击解锁")
            Button(action: onClose) { Image(systemName: "xmark").frame(width: 28, height: 28) }
                .buttonStyle(PlaybackButtonStyle()).foregroundStyle(.white.opacity(0.82))
                .accessibilityLabel("关闭悬浮歌词").help("关闭悬浮歌词")
        }
        .font(.system(size: 14, weight: .medium)).padding(.horizontal, 3).padding(.vertical, 1)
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
    let showsTranslations, showsPronunciations, isScreenSleeping, reservesToolbarSpace: Bool
    let availableSize: CGSize
    @AppStorage(FloatingLyricsSettings.karaokeHighlightEnabledKey)
    private var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var syncDriver = FloatingLyricsSyncDriver()
    @State private var driverId = UUID()
    @State private var slotMemory = FloatingLyricsSlotMemory()
    @State private var clockReportedStale = false

    private var cursorGuard: FloatingKaraokeCursorGuard { panel.karaokeCursorGuard }

    private var trackDocumentIdentity: String {
        let docPart = panel.currentDocument.map { "\($0.id.uuidString):\($0.revision)" } ?? ""
        return "\(model.snapshot.trackEpoch):\(model.snapshot.trackKey ?? ""):\(docPart)"
    }

    private func shouldAnimate(wakeToken _: UInt64) -> Bool {
        syncDriver.shouldAnimate(FloatingLyricsSyncDriver.AnimationCheckInput(
            snapshot: model.snapshot,
            isPendingSeek: model.pendingSeek != nil,
            panel: panel,
            coordinator: model.lyricsCoordinator,
            estimate: model.lyricsEstimatedPositionMs(nowMonotonicMs: AppModel.monotonicNowMs()),
            karaokeHighlightEnabled: karaokeHighlightEnabled,
            reduceMotion: reduceMotion,
            isScreenSleeping: isScreenSleeping,
            clockReportedStale: clockReportedStale
        ))
    }

    var body: some View {
        let wakeToken = syncDriver.boundaryWakeToken
        let animate = shouldAnimate(wakeToken: wakeToken)
        TimelineView(.animation(paused: !animate)) { _ in
            let frame = resolvePresentation(isAnimatingTimeline: animate, wakeToken: wakeToken)
            FloatingLyricsStage(presentation: frame.presentation, availableSize: availableSize,
                                reservesToolbarSpace: reservesToolbarSpace, isSeeking: model.pendingSeek != nil,
                                slotMemory: slotMemory, trackDocumentIdentity: trackDocumentIdentity,
                                playbackPositionMs: frame.playbackMs)
        }
        .onChange(of: trackDocumentIdentity) { _, _ in
            syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
            slotMemory.reset()
            syncDriver.reset()
        }
        .onChange(of: model.snapshot) { _, _ in
            if clockReportedStale { clockReportedStale = false }
            syncDriver.clearWaveSettled()
        }
        .onChange(of: panel.syncDisplay) { _, _ in syncDriver.clearWaveSettled() }
        .onChange(of: model.pendingSeek != nil) { _, pending in
            if pending {
                syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
                slotMemory.reset()
                syncDriver.reset()
            } else {
                syncDriver.clearWaveSettled()
            }
        }
        .onChange(of: isScreenSleeping) { _, sleeping in
            if sleeping {
                syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
                syncDriver.cancelWakeTask()
            } else {
                syncDriver.clearWaveSettled()
            }
        }
        .onChange(of: karaokeHighlightEnabled) { _, enabled in
            if !enabled { syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false) }
            syncDriver.clearWaveSettled()
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false) }
            syncDriver.clearWaveSettled()
        }
        .onDisappear {
            syncDriver.setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
            syncDriver.reset()
        }
    }

    private func resolvePresentation(
        isAnimatingTimeline: Bool,
        wakeToken _: UInt64
    ) -> FloatingLyricsSyncDriver.FrameOutput {
        let preciseNowMs = AppModel.preciseMonotonicNowMs()
        let rawEstimate = model.lyricsEstimatedPositionMs(nowMonotonicMs: Int64(preciseNowMs))
        let output = syncDriver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: model.snapshot,
                isPendingSeek: model.pendingSeek != nil,
                panel: panel,
                coordinator: model.lyricsCoordinator,
                rawEstimate: rawEstimate,
                preciseNowMs: preciseNowMs,
                showsTranslations: showsTranslations,
                showsPronunciations: showsPronunciations,
                karaokeHighlightEnabled: karaokeHighlightEnabled,
                reduceMotion: reduceMotion,
                isScreenSleeping: isScreenSleeping,
                isAnimatingTimeline: isAnimatingTimeline,
                clockReportedStale: clockReportedStale
            ),
            driverId: driverId
        )
        if output.shouldReportStale {
            DispatchQueue.main.async { if !clockReportedStale { clockReportedStale = true } }
        } else if output.shouldClearStale {
            DispatchQueue.main.async { if clockReportedStale { clockReportedStale = false } }
        }
        return output
    }
}

private struct FloatingLyricsStage: View {
    let presentation: FloatingLyricsPresentation
    let availableSize: CGSize
    let reservesToolbarSpace, isSeeking: Bool
    let slotMemory: FloatingLyricsSlotMemory
    let trackDocumentIdentity: String
    let playbackPositionMs: Int64?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var originalSize = CGFloat(FloatingLyricsSettings.defaultFontSize)
    @ScaledMetric(relativeTo: .body) private var pronunciationSize = CGFloat(FloatingLyricsSettings.defaultPronunciationFontSize)
    private let appearanceStorage = FloatingLyricsAppearanceStorage()
    @AppStorage(FloatingLyricsSettings.fontSizePreferenceKey) private var fontSize = FloatingLyricsSettings.defaultFontSize
    @AppStorage(LyricsPronunciationDisplaySettings.fontSizePreferenceKey)
    private var pronunciationFontSize = LyricsPronunciationDisplaySettings.defaultFontSize
    @AppStorage(FloatingLyricsSettings.characterSpacingPreferenceKey)
    private var characterSpacing = FloatingLyricsSettings.defaultCharacterSpacing
    @AppStorage(FloatingLyricsSettings.karaokeHighlightEnabledKey)
    private var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    @AppStorage(FloatingLyricsSettings.overlapModePreferenceKey)
    private var overlapModeRawValue = FloatingLyricsSettings.defaultOverlapMode.rawValue
    private var appearance: FloatingLyricsAppearance { appearanceStorage.resolved }
    private var normalizedFontSize: CGFloat { CGFloat(FloatingLyricsSettings.normalizedFontSize(fontSize)) }
    private var fontScale: CGFloat { normalizedFontSize / CGFloat(FloatingLyricsSettings.defaultFontSize) }
    private var effectiveTranslationSize: CGFloat { originalSize * fontScale * CGFloat(appearance.translationScale) }
    private var normalizedPronunciationSize: CGFloat {
        let configured = CGFloat(LyricsPronunciationDisplaySettings.normalizedFontSize(pronunciationFontSize))
        return pronunciationSize * (configured / CGFloat(FloatingLyricsSettings.defaultPronunciationFontSize)) * fontScale
    }
    private var normalizedCharacterSpacing: CGFloat { CGFloat(FloatingLyricsSettings.normalizedCharacterSpacing(characterSpacing)) }
    private var normalizedOverlapMode: FloatingLyricsOverlapMode { FloatingLyricsSettings.normalizedOverlapMode(overlapModeRawValue) }
    private var scrollLayoutKey: String {
        "\(normalizedFontSize):\(normalizedCharacterSpacing):\(pronunciationFontSize):\(overlapModeRawValue)"
            + ":\(appearance.fontWeight.rawValue):\(appearance.translationScale)"
    }
    private var layoutMetrics: FloatingLyricsLayoutPolicy.Metrics {
        FloatingLyricsLayoutPolicy.Metrics(
            availableSize: availableSize, originalFontSize: originalSize * fontScale,
            pronunciationFontSize: normalizedPronunciationSize, translationFontSize: effectiveTranslationSize,
            characterSpacing: normalizedCharacterSpacing, wrappedLineSpacing: Self.wrappedLineSpacing,
            translationSpacing: Self.translationSpacing, horizontalPadding: Self.contentHorizontalPadding,
            overlapMode: normalizedOverlapMode, karaokeHighlightEnabled: karaokeHighlightEnabled,
            reservesToolbarSpace: reservesToolbarSpace, defaultGroupSpacing: Self.lyricGroupSpacing,
            fontWeight: appearance.fontWeight, shadowStyle: appearance.shadowStyle
        )
    }
    private static let lyricsAnchor = "floating-current-lyrics"
    private static let wrappedLineSpacing: CGFloat = 3, translationSpacing: CGFloat = 4
    private static let lyricGroupSpacing: CGFloat = 12, contentHorizontalPadding: CGFloat = 24

    var body: some View {
        let (resolved, mainKey) = resolveStage()
        let cornerOverlayItem = normalizedOverlapMode == .cornerCompanion ? resolved?.cornerLine : nil
        ScrollViewReader { proxy in
            let scrollTop = { proxy.scrollTo(Self.lyricsAnchor, anchor: .top) }
            ScrollView(.vertical) {
                mainStageContent(resolved: resolved)
                    .padding(.horizontal, Self.contentHorizontalPadding)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(Self.wrappedLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .transaction { $0.animation = nil }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: max(0, availableSize.height))
                    .id(Self.lyricsAnchor)
            }
            .scrollIndicators(.hidden)
            .onAppear(perform: scrollTop)
            .onChange(of: mainKey) { _, _ in scrollTop() }
            .onChange(of: scrollLayoutKey) { _, _ in scrollTop() }
        }
        .overlay(alignment: .bottomTrailing) {
            ZStack(alignment: .bottomTrailing) {
                if let corner = cornerOverlayItem {
                    FloatingLyricsCornerOverlay(
                        item: corner, originalFontSize: originalSize * fontScale, translationFontSize: effectiveTranslationSize,
                        characterSpacing: normalizedCharacterSpacing, karaokeHighlightEnabled: karaokeHighlightEnabled,
                        maxWidth: min(availableSize.width * 0.48, 360), reduceMotion: reduceMotion, appearance: appearance
                    )
                    .id(corner.id).padding(.trailing, 18).padding(.bottom, 10).transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: cornerOverlayItem?.id)
            .allowsHitTesting(false)
        }
    }

    private func resolveStage() -> (FloatingLyricsResolvedLayout?, FloatingLyricsPresentation.ContentKey) {
        switch presentation {
        case let .current(lines):
            let slotState = slotMemory.step(lines: lines, mode: normalizedOverlapMode, identity: trackDocumentIdentity,
                                            playbackMs: playbackPositionMs, isSeeking: isSeeking)
            let resolved = FloatingLyricsLayoutPolicy.resolve(lines: lines, slotState: slotState, metrics: layoutMetrics)
            return (resolved, .current(resolved.mainLines.map(\.line.contentLineKey)))
        case let .waiting(interval):
            slotMemory.reset()
            return (nil, .waiting(interval))
        case let .message(text):
            slotMemory.reset()
            return (nil, .message(text))
        }
    }

    @ViewBuilder
    private func mainStageContent(resolved: FloatingLyricsResolvedLayout?) -> some View {
        switch presentation {
        case .current:
            if let resolved {
                currentLyricsView(resolved).padding(.top, resolved.topPadding).padding(.bottom, resolved.bottomPadding)
            }
        case let .waiting(interval):
            message(interval.kind == .prelude ? "前奏中，等待歌词…" : "间奏中，等待下一句…")
                .padding(.top, reservesToolbarSpace ? 36 : 24).padding(.bottom, 24)
        case let .message(text):
            message(text).padding(.top, reservesToolbarSpace ? 36 : 24).padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private func currentLyricsView(_ resolved: FloatingLyricsResolvedLayout) -> some View {
        if case let .fixedSplit(leftWidth, rightWidth, columnGap) = resolved.arrangement {
            HStack(alignment: .center, spacing: columnGap) {
                VStack(alignment: .leading, spacing: resolved.groupSpacing) {
                    ForEach(resolved.mainLines) { lyricLineView($0, contentScale: resolved.contentScale, alignment: .leading) }
                }.frame(width: leftWidth, alignment: .leading)
                Group {
                    if let corner = resolved.cornerLine {
                        lyricLineView(corner, contentScale: resolved.contentScale, alignment: .trailing)
                    } else { Color.clear.frame(height: 1) }
                }.frame(width: rightWidth, alignment: .trailing)
            }
        } else {
            VStack(spacing: resolved.groupSpacing) {
                ForEach(resolved.mainLines) { lyricLineView($0, contentScale: resolved.contentScale, alignment: .center) }
            }
        }
    }

    @ViewBuilder
    private func lyricLineView(
        _ item: FloatingLyricsResolvedLayout.DisplayedLine, contentScale: CGFloat, alignment: HorizontalAlignment
    ) -> some View {
        let line = item.line, isBg = item.isVisualBackground, styleSet = appearance
        let lineFontSize = originalSize * fontScale * item.fontScaleMultiplier * contentScale
        let subScale = contentScale * (item.isCompactSecondary ? FloatingLyricsLayoutPolicy.secondaryAnnotationScale : 1.0)
        let textAlign: TextAlignment = alignment == .leading ? .leading : (alignment == .trailing ? .trailing : .center)
        let nsAlign: NSTextAlignment = alignment == .leading ? .left : (alignment == .trailing ? .right : .center)
        VStack(alignment: alignment, spacing: Self.translationSpacing) {
            if karaokeHighlightEnabled, line.hasWordSpans, let progresses = line.wordProgresses {
                let style = KaraokeLineStyle.floatingLyrics(
                    fontSize: lineFontSize, weight: styleSet.nsWeight(isBackground: isBg),
                    characterSpacing: normalizedCharacterSpacing, lineSpacing: Self.wrappedLineSpacing,
                    isBackground: isBg, alignment: nsAlign, unplayedOpacity: styleSet.unplayedOpacity,
                    shadows: styleSet.shadowStyle.karaokeShadows
                )
                KaraokeLineView(text: line.text, style: style, wordProgresses: progresses,
                                visualPositionMs: line.visualPositionMs, reduceMotion: reduceMotion)
                    .padding(.horizontal, -style.shadowPadding).padding(.vertical, -style.shadowPadding)
            } else {
                Text(line.text).tracking(normalizedCharacterSpacing)
                    .font(.system(size: lineFontSize, weight: styleSet.swiftUIWeight(isBackground: isBg)))
                    .foregroundStyle(.white.opacity(isBg ? 0.86 : 1.0))
                    .modifier(FloatingLyricsTextShadow(style: styleSet.shadowStyle))
            }
            if let pronunciation = line.pronunciation {
                annotationView(pronunciation, size: normalizedPronunciationSize * subScale, opacity: styleSet.pronunciationOpacity,
                               reviewLabel: line.pronunciationNeedsReview ? "注音待复核" : nil)
            }
            if let translation = line.translation {
                annotationView(translation, size: effectiveTranslationSize * subScale, opacity: styleSet.translationOpacity,
                               reviewLabel: line.translationNeedsReview ? "译文待复核" : nil)
            }
        }
        .multilineTextAlignment(textAlign)
    }

    @ViewBuilder
    private func annotationView(_ text: String, size: CGFloat, opacity: Double, reviewLabel: String?) -> some View {
        let shadow = FloatingLyricsTextShadow(style: appearance.shadowStyle)
        Text(text).tracking(normalizedCharacterSpacing)
            .font(.system(size: size, weight: appearance.fontWeight.annotationSwiftUIWeight))
            .foregroundStyle(.white.opacity(opacity)).modifier(shadow)
        if let reviewLabel { Text(reviewLabel).font(.caption2).foregroundStyle(.orange).modifier(shadow) }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 16, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            .modifier(FloatingLyricsTextShadow(style: appearance.shadowStyle))
    }
}
