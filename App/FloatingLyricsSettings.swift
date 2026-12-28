import SwiftUI
import ShinAppServices

enum FloatingLyricsSettings {
    static let fontSizePreferenceKey = "floatingLyrics.fontSize"
    // 保留原文 26 点、注音默认 16 点（与主歌词注音共享字号设置）、译文 17 点的默认视觉与比例。
    static let defaultFontSize = 26.0
    static let defaultPronunciationFontSize = LyricsPronunciationDisplaySettings.defaultFontSize
    static let defaultTranslationFontSize = 17.0
    static let fontSizeRange: ClosedRange<Double> = 16...56
    static let fontSizeStep = 1.0
    // 字距单独存储，避免把旧版纵向间距偏好误用为字距。
    static let characterSpacingPreferenceKey = "floatingLyrics.characterSpacing"
    static let defaultCharacterSpacing = 0.0
    static let characterSpacingRange: ClosedRange<Double> = 0...8
    static let characterSpacingStep = 0.5
    /// 逐字高亮总开关偏好键（仅存于本机 UserDefaults，不写入本地库与备份）。
    static let karaokeHighlightEnabledKey = "lyrics.karaokeHighlightEnabled"
    static let defaultKaraokeHighlightEnabled = true
    /// 重叠歌词展示模式偏好键（仅存于本机 UserDefaults，不写入本地库与备份）。
    static let overlapModePreferenceKey = "floatingLyrics.overlapMode"
    static let defaultOverlapMode = FloatingLyricsOverlapMode.cornerCompanion
    /// 悬浮歌词暗色底衬透明度偏好键（仅存于本机 UserDefaults，不写入本地库与备份）。
    static let backdropOpacityPreferenceKey = "floatingLyrics.backdropOpacity"
    static let defaultBackdropOpacity = 0.0
    static let backdropOpacityRange: ClosedRange<Double> = 0.0...0.65
    static let backdropOpacityStep = 0.05

    static func normalizedFontSize(_ value: Double) -> Double {
        value.isFinite ? min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound) : defaultFontSize
    }

    static func normalizedCharacterSpacing(_ value: Double) -> Double {
        value.isFinite
            ? min(max(value, characterSpacingRange.lowerBound), characterSpacingRange.upperBound)
            : defaultCharacterSpacing
    }

    static func normalizedOverlapMode(_ rawValue: String) -> FloatingLyricsOverlapMode {
        FloatingLyricsOverlapMode.normalized(rawValue)
    }

    static func normalizedBackdropOpacity(_ value: Double) -> Double {
        value.isFinite
            ? min(max(value, backdropOpacityRange.lowerBound), backdropOpacityRange.upperBound)
            : defaultBackdropOpacity
    }

    static func backdropOpacityLabel(_ value: Double) -> String {
        let percent = Int((normalizedBackdropOpacity(value) * 100).rounded())
        return percent == 0 ? "悬浮歌词背景底衬：0%（透明）" : "悬浮歌词背景底衬：\(percent)%"
    }
}

/// 悬浮歌词重叠显示与暗色底衬调节控件：主设置页与浮窗设置弹窗共用同一 `@AppStorage` 键保持双端同步。
struct FloatingLyricsReadabilityControls: View {
    @AppStorage(FloatingLyricsSettings.overlapModePreferenceKey)
    private var overlapModeRawValue = FloatingLyricsSettings.defaultOverlapMode.rawValue
    @AppStorage(FloatingLyricsSettings.backdropOpacityPreferenceKey)
    private var backdropOpacity = FloatingLyricsSettings.defaultBackdropOpacity

    private var overlapModeBinding: Binding<FloatingLyricsOverlapMode> {
        Binding(
            get: { FloatingLyricsSettings.normalizedOverlapMode(overlapModeRawValue) },
            set: { overlapModeRawValue = $0.rawValue }
        )
    }

    private var backdropOpacityBinding: Binding<Double> {
        Binding(
            get: { FloatingLyricsSettings.normalizedBackdropOpacity(backdropOpacity) },
            set: { backdropOpacity = FloatingLyricsSettings.normalizedBackdropOpacity($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("重叠歌词显示", selection: overlapModeBinding) {
                ForEach(FloatingLyricsOverlapMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("floating-lyrics-overlap-mode")
            Text(overlapModeBinding.wrappedValue.shortDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Stepper(
                value: backdropOpacityBinding,
                in: FloatingLyricsSettings.backdropOpacityRange,
                step: FloatingLyricsSettings.backdropOpacityStep
            ) {
                Text(FloatingLyricsSettings.backdropOpacityLabel(backdropOpacityBinding.wrappedValue))
            }
            .accessibilityIdentifier("floating-lyrics-backdrop-opacity")
            Text("调高后在浅色网页或亮色背景上更易阅读，锁定穿透时同样生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
enum FloatingLyricsActions {
    static func hasPresentedSheet(_ model: AppModel) -> Bool {
        model.isImportPresented
            || model.isLyricsFetchPresented
            || model.isLyricsEditorPresented
            || model.isLibraryPresented
            || model.isAIStudyPreviewPresented
            || model.isAIKeyPointsPresented
            || model.appleMusicLyricsSync.isBatchSheetPresented
            || model.appleMusicLyricsSync.pendingOverwrite != nil
    }

    static func fetch(_ model: AppModel, presentMainWindow: () -> Void) {
        presentMainWindow()
        guard !hasPresentedSheet(model), model.canBeginOnlineFetch else { return }
        model.beginOnlineFetch()
    }

    static func importLyrics(_ model: AppModel, presentMainWindow: () -> Void) {
        presentMainWindow()
        guard !hasPresentedSheet(model), model.canBeginImport else { return }
        model.beginImport()
    }
}

struct FloatingLyricsSettingsPopover: View {
    @ObservedObject var model: AppModel
    let onFetch: () -> Void
    let onImport: () -> Void
    var onContinue: () -> Void = {}
    @State private var showsPlaybackList = false
    @AppStorage(FloatingLyricsSettings.fontSizePreferenceKey)
    private var fontSize = FloatingLyricsSettings.defaultFontSize
    @AppStorage(FloatingLyricsSettings.characterSpacingPreferenceKey)
    private var characterSpacing = FloatingLyricsSettings.defaultCharacterSpacing
    @AppStorage(LyricsPanelView.pronunciationsSettingKey)
    private var showsPronunciations = true
    @AppStorage(FloatingLyricsSettings.karaokeHighlightEnabledKey)
    private var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled

    private var characterSpacingBinding: Binding<Double> {
        Binding(get: { FloatingLyricsSettings.normalizedCharacterSpacing(characterSpacing) },
                set: { characterSpacing = FloatingLyricsSettings.normalizedCharacterSpacing($0) })
    }

    private var fontSizeBinding: Binding<Double> {
        Binding(get: { FloatingLyricsSettings.normalizedFontSize(fontSize) },
                set: { fontSize = FloatingLyricsSettings.normalizedFontSize($0) })
    }

    // 限制菜单视口，新增控制不撑出屏幕；其余内容通过滚动访问。
    private static let contentWidth: CGFloat = 300
    private static let maximumContentHeight: CGFloat = 480

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("悬浮歌词设置").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    playbackControls
                    Divider()
                    if let panel = model.lyricsPanel {
                        FloatingLyricsDelayControls(model: model, panel: panel)
                    } else {
                        Text("歌词时间偏移：不可用").font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                    lyricsActions
                    Divider()
                    displaySettings
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.maximumContentHeight)
        }
        .padding(16)
        .frame(width: Self.contentWidth)
        // 用系统深色窗口底色覆盖整个弹窗（含原生箭头），不透出后方歌词或桌面。
        .background(Color(nsColor: .windowBackgroundColor))
        .presentationBackground(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
    }

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            PlaybackControlsView(layout: .transport).environmentObject(model)
                .frame(maxWidth: .infinity)
            HStack {
                Button { showsPlaybackList.toggle() } label: {
                    Label("当前播放列表", systemImage: "list.bullet").padding(.vertical, 6)
                }
                .buttonStyle(PlaybackButtonStyle(isSelected: showsPlaybackList))
                .accessibilityIdentifier("floating-lyrics-playback-list")
                .popover(isPresented: $showsPlaybackList) {
                    PlaybackListView(browser: model.musicLibraryBrowser).environmentObject(model)
                }
                Spacer(minLength: 0)
                PlaybackVolumeButton(model: model.playbackOptions, compact: true)
            }
            if let message = model.playbackMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var lyricsActions: some View {
        FloatingLyricsActionsSection(
            model: model,
            syncModel: model.appleMusicLyricsSync,
            onFetch: onFetch,
            onImport: onImport,
            onContinue: onContinue
        )
    }

    private var displaySettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Stepper(value: fontSizeBinding, in: FloatingLyricsSettings.fontSizeRange,
                    step: FloatingLyricsSettings.fontSizeStep) {
                Text("悬浮歌词字体大小：\(fontSizeBinding.wrappedValue.formatted(.number.precision(.fractionLength(0...1)))) 点")
            }
            .accessibilityIdentifier("floating-lyrics-font-size")
            Text("按当前译文比例同步缩放原文与译文，仅作用于悬浮歌词。")
                .font(.caption).foregroundStyle(.secondary)
            Stepper(value: characterSpacingBinding, in: FloatingLyricsSettings.characterSpacingRange,
                    step: FloatingLyricsSettings.characterSpacingStep) {
                Text("悬浮歌词字间距：\(characterSpacingBinding.wrappedValue.formatted(.number.precision(.fractionLength(0...1)))) 点")
            }
            .accessibilityIdentifier("floating-lyrics-spacing")
            Text("调整字与字之间的距离，仅作用于悬浮歌词。")
                .font(.caption).foregroundStyle(.secondary)
            FloatingLyricsAppearanceControls()
            FloatingLyricsReadabilityControls()
            Toggle("显示悬浮歌词注音", isOn: $showsPronunciations)
                .accessibilityIdentifier("floating-lyrics-show-pronunciations")
            Text("开启后，在悬浮歌词原文与译文之间显示注音。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("逐字高亮", isOn: $karaokeHighlightEnabled)
                .accessibilityIdentifier("floating-lyrics-karaoke-highlight")
            Text("同时作用于主歌词面板与悬浮歌词；含逐字时间轴时随播放平滑高亮当前字词，关闭后整行常亮显示。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// 独立观察同步状态模型，确保批量同步弹窗或覆盖确认框开关变化时悬浮窗按钮实时更新禁用态。
private struct FloatingLyricsActionsSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var syncModel: AppleMusicLyricsSyncModel
    let onFetch: () -> Void
    let onImport: () -> Void
    let onContinue: () -> Void

    var body: some View {
        let hasSheet = FloatingLyricsActions.hasPresentedSheet(model)
        VStack(alignment: .leading, spacing: 10) {
            Button("在线获取歌词…", action: onFetch)
                .disabled(!model.canBeginOnlineFetch || hasSheet)
                .accessibilityIdentifier("floating-lyrics-fetch")
            Button("手动导入歌词…", action: onImport)
                .disabled(!model.canBeginImport || hasSheet)
                .accessibilityIdentifier("floating-lyrics-import")
            if hasSheet {
                Button("继续当前歌词操作", action: onContinue)
                    .accessibilityIdentifier("floating-lyrics-resume")
            }
        }
    }
}

/// 独立观察当前面板；切歌过渡、文档切换或编辑挂起时不能修改旧歌词偏移。
private struct FloatingLyricsDelayControls: View {
    @ObservedObject var model: AppModel
    @ObservedObject var panel: LyricsPanelModel

    private var canAdjust: Bool {
        panel.canAdjustDelay && panel.currentDocumentId != nil && !panel.isAutoScrollSuspended
            && panel.displayedTrackKey == model.currentTrackKey
            && panel.displayedTrackEpoch == model.snapshot.trackEpoch
    }
    private var stepSeconds: String {
        (Double(LyricsPanelModel.delayStepMs) / 1_000).formatted(.number.precision(.fractionLength(0...1)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("歌词时间偏移：\(canAdjust ? panel.syncDisplay.delayDescription : "不可用")")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("提前 \(stepSeconds) 秒") {
                    if canAdjust { panel.adjustDelay(byMs: -LyricsPanelModel.delayStepMs) }
                }
                .disabled(!canAdjust)
                .accessibilityIdentifier("floating-lyrics-delay-earlier")
                Button("延后 \(stepSeconds) 秒") {
                    if canAdjust { panel.adjustDelay(byMs: LyricsPanelModel.delayStepMs) }
                }
                .disabled(!canAdjust)
                .accessibilityIdentifier("floating-lyrics-delay-later")
                Button("归零") {
                    if canAdjust { panel.resetDelay() }
                }
                .disabled(!canAdjust || panel.syncDisplay.userDelayMs == 0)
                .accessibilityIdentifier("floating-lyrics-delay-reset")
            }
            Text("正数延后，负数提前；保存到当前歌曲的歌词设置。")
                .font(.caption).foregroundStyle(.secondary)
        }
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
