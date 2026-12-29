import SwiftUI
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

// 同步歌词视图组件：歌词面板与播放器页面共用同一套同步渲染。
// - 歌词菜单组件见 LyricsMenuActions.swift；
// - SyncLyricsArea：FOLLOW/MANUAL 滚动区 + Apple Music 歌词页排版
//   （固定行字号消除切行抖动，当前行以亮度强调，原生文本准确定位；
//   窄窗口缩 15%，当前行锚定视口上 1/3，减少动态效果时直接定位）。

/// 歌词注音显示字号偏好：主歌词面板与悬浮歌词共享同一配置。
enum LyricsPronunciationDisplaySettings {
    static let fontSizePreferenceKey = "lyrics.pronunciationFontSize"
    /// 默认 16pt（窄栏缩 15% 后为 13.6pt），兼顾清晰度与行间留白。
    static let defaultFontSize = 16.0
    static let fontSizeRange: ClosedRange<Double> = 12...32
    static let fontSizeStep = 1.0

    static func normalizedFontSize(_ value: Double) -> Double {
        value.isFinite ? min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound) : defaultFontSize
    }
}

/// 非当前歌词模糊程度偏好：作用于主歌词面板与播放器同步歌词区。
enum LyricsFocusBlurSettings {
    static let radiusPreferenceKey = "lyrics.inactiveBlurRadius"
    /// 默认 3.0 点（与既有柔化强度一致）；0 表示关闭模糊、全部清晰。
    static let defaultRadius = 3.0
    static let radiusRange: ClosedRange<Double> = 0...6
    static let radiusStep = 0.5

    static func normalizedRadius(_ value: Double) -> Double {
        guard value.isFinite else { return defaultRadius }
        let clamped = min(max(value, radiusRange.lowerBound), radiusRange.upperBound)
        return (clamped / radiusStep).rounded() * radiusStep
    }
}

/// 非当前歌词模糊档位预设（同时用于设置页下拉框与歌词选项子菜单）。
enum LyricsFocusBlurLevel: String, CaseIterable, Identifiable {
    case off, subtle, standard, strong, intense

    var id: String { rawValue }

    var radius: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 1.5
        case .standard: return 3.0
        case .strong: return 4.5
        case .intense: return 6.0
        }
    }

    var title: String {
        switch self {
        case .off: return "关闭（全部清晰）"
        case .subtle: return "轻柔"
        case .standard: return "标准（默认）"
        case .strong: return "较强"
        case .intense: return "浓郁"
        }
    }

    static func nearest(to radius: Double) -> Self {
        let normalized = LyricsFocusBlurSettings.normalizedRadius(radius)
        return allCases.min { abs($0.radius - normalized) < abs($1.radius - normalized) } ?? .standard
    }
}

/// 歌词行排版档位（对标 Apple Music 歌词页）：
/// 数值为项目默认排版参数，随用户文字大小设置缩放
/// （@ScaledMetric），mini 窗口再整体缩 15%。
struct LyricsTypography {
    /// 固定原文字号：切换高亮不会改变行高。
    let lineSize: CGFloat
    /// 注音行：默认 16pt（可在设置中调整）。
    let pronunciationSize: CGFloat
    /// 译文行：15pt。
    let translationSize: CGFloat
    /// 行内多行时的紧凑行距系数（~1.1）。
    static let lineSpacingFactor: CGFloat = 0.12
    /// 大字歌词组间留白；强调变化不改动间距。
    static let groupSpacing: CGFloat = 30
    /// 背景和声紧贴所属主句时的段后间距（严格 > 6pt 最大模糊半径 + 2pt 局部脏矩形外扩，防止 60fps 误触相邻模糊行 vImage 卷积）。
    static let backgroundAttachmentSpacing: CGFloat = 12
    /// 背景和声层级微缩进（左对齐设首行/悬挂缩进，右对齐设负尾缩进）。
    static let backgroundIndent: CGFloat = 10
    /// 背景和声字号缩放比例（原文 0.74x，注音与译文 0.88x）。
    static let backgroundLineScale: CGFloat = 0.74
    static let backgroundAnnotationScale: CGFloat = 0.88
    /// 原文与注音的间距。
    static let pronunciationSpacing: CGFloat = 3
    /// 原文/注音与译文的间距（紧贴原文或注音行下 4~6pt）。
    static let translationSpacing: CGFloat = 4

    var backgroundLineSize: CGFloat { max(13, (lineSize * Self.backgroundLineScale).rounded()) }
    var backgroundPronunciationSize: CGFloat { max(10, (pronunciationSize * Self.backgroundAnnotationScale).rounded()) }
    var backgroundTranslationSize: CGFloat { max(11, (translationSize * Self.backgroundAnnotationScale).rounded()) }
    /// 非当前行透明度分层：相邻 0.65，线性衰减到 0.35 封底。
    static func opacity(distance: Int) -> Double {
        guard distance > 0 else { return 1.0 }
        return max(0.35, 0.65 - 0.075 * Double(distance - 1))
    }

    /// 按可用宽度生成的实际档位：窄窗口（mini 形态）整体缩 15%。
    static func resolved(
        line: CGFloat,
        pronunciation: CGFloat = CGFloat(LyricsPronunciationDisplaySettings.defaultFontSize),
        translation: CGFloat,
        width: CGFloat
    ) -> LyricsTypography {
        let factor: CGFloat = width < 520 ? 0.85 : 1.0
        return LyricsTypography(
            lineSize: line * factor,
            pronunciationSize: pronunciation * factor,
            translationSize: translation * factor
        )
    }
}

/// 同步歌词区常量（泛型视图不能有 static 存储属性，集中放这里）。
enum LyricsSyncConstants {
    /// 等待槽只容纳三点，独立于大字歌词字号，避免空行叠出大块留白。
    static let waitingSlotHeight: CGFloat = 24
    /// 译文语言（v1 固定简体中文；与编辑器一致）。
    static let translationLanguage = "zh-Hans"
    /// 边缘渐隐的高度上限，顶部还需避开当前句。
    static let edgeFadeHeight: CGFloat = 80
}

/// 宿主决定当前歌词在视口内的位置；完整播放器沿用上方三分之一。
struct LyricsViewportAnchorKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0 / 3.0

    static func clamped(_ fraction: CGFloat) -> CGFloat {
        fraction.isFinite ? min(max(fraction, 0.05), 0.5) : defaultValue
    }
}

extension EnvironmentValues {
    var lyricsViewportAnchorFraction: CGFloat {
        get { self[LyricsViewportAnchorKey.self] }
        set { self[LyricsViewportAnchorKey.self] = LyricsViewportAnchorKey.clamped(newValue) }
    }
}

/// 确认期间固定曲目和文档，切歌后不能解除新曲目的关联。
@MainActor
struct LyricsUnlinkRequest {
    let trackKey: String
    let trackEpoch: Int
    let documentId: UUID
    let revision: Int
    private let panelIdentity: ObjectIdentifier

    init?(model: AppModel) {
        guard let trackKey = model.currentTrackKey, let panel = model.lyricsPanel,
              panel.displayedTrackKey == trackKey, panel.displayedTrackEpoch == model.snapshot.trackEpoch,
              let document = panel.currentDocument, !model.isSwitchingStorage else { return nil }
        self.trackKey = trackKey
        trackEpoch = model.snapshot.trackEpoch
        documentId = document.id
        revision = document.revision
        panelIdentity = ObjectIdentifier(panel)
    }

    func matches(_ model: AppModel) -> Bool {
        guard let panel = model.lyricsPanel else { return false }
        return !model.isSwitchingStorage && ObjectIdentifier(panel) == panelIdentity
            && model.currentTrackKey == trackKey && model.snapshot.trackEpoch == trackEpoch
            && panel.displayedTrackKey == trackKey && panel.displayedTrackEpoch == trackEpoch
            && panel.currentDocumentId == documentId && panel.currentDocument?.revision == revision
    }
}

/// 侧栏和播放器顶栏沿用同一破坏性确认，说明共享文档的保留条件。
struct LyricsUnlinkConfirmation: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Binding var request: LyricsUnlinkRequest?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "解除当前曲目的歌词关联？",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
            titleVisibility: .visible, presenting: request
        ) { target in
            Button("解除关联并清理歌词", role: .destructive) {
                if target.matches(model) { model.unlinkCurrentLyrics(target) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("解除后该曲目将没有本地歌词。若没有其他歌曲使用这份歌词，将同时删除歌词和人工译文，且无法恢复；仍被其他歌曲使用时只解除当前关联。")
        }
    }
}

/// 标准播放器与紧凑播放器共用的歌词区。
struct SyncLyricsArea<MenuContent: View>: View {
    @Environment(\.lyricsViewportAnchorFraction) private var viewportAnchorFraction
    @Environment(\.colorSchemeContrast) private var contrast
    let document: LyricDocument
    @ObservedObject var panel: LyricsPanelModel
    let showTranslations: Bool
    var showPronunciations = true
    var isClozeMode = false
    let reduceMotion: Bool
    let onTapLine: (UUID) -> Void
    var canSeek = false
    var interactionIdentity = ""
    var waitingPosition: (() -> Int64?)?
    var isPlaying = false
    var karaokeHighlightEnabled = FloatingLyricsSettings.defaultKaraokeHighlightEnabled
    var karaokePosition: (() -> Int64?)?
    var karaokeEstimate: (() -> PlaybackEstimate)?
    var wordProgressesForLine: ((UUID, Int64) -> [LyricsWordProgress]?)?
    var karaokeIsPlaying = false
    var trackEpoch = 0
    var studyModel: LyricsStudyModel?
    var onToggleSingleLineLoop: ((UUID) -> Void)?
    var onSetABLoopAnchor: ((UUID) -> Void)?
    var onCompleteABLoop: ((UUID) -> Void)?
    @ViewBuilder let menu: () -> MenuContent
    @State private var areaId = UUID()
    @State private var isDraggingLyrics = false
    @State private var isStudyPopoverOpen = false
    @State private var clearSelectionToken = 0
    @AppStorage(LyricsPronunciationDisplaySettings.fontSizePreferenceKey)
    private var pronunciationFontSize = LyricsPronunciationDisplaySettings.defaultFontSize
    @AppStorage(LyricsFocusBlurSettings.radiusPreferenceKey)
    private var inactiveBlurRadius = LyricsFocusBlurSettings.defaultRadius
    @ScaledMetric(relativeTo: .largeTitle) private var lineSize: CGFloat = 30
    @ScaledMetric(relativeTo: .subheadline)
    private var pronunciationScaleBase: CGFloat = CGFloat(LyricsPronunciationDisplaySettings.defaultFontSize)
    @ScaledMetric(relativeTo: .subheadline) private var translationLineSize: CGFloat = 15

    var body: some View {
        GeometryReader { geometry in
            let pronunciationScale = pronunciationScaleBase
                / CGFloat(LyricsPronunciationDisplaySettings.defaultFontSize)
            let resolvedPronunciationSize =
                CGFloat(LyricsPronunciationDisplaySettings.normalizedFontSize(pronunciationFontSize))
                * pronunciationScale
            let resolvedBlurRadius = CGFloat(LyricsFocusBlurSettings.normalizedRadius(inactiveBlurRadius))
            let typography = LyricsTypography.resolved(
                line: lineSize,
                pronunciation: resolvedPronunciationSize,
                translation: translationLineSize,
                width: geometry.size.width
            )
            NativeLyricsScrollView(
                document: document,
                typography: typography,
                showTranslations: showTranslations,
                showPronunciations: showPronunciations,
                currentLineIds: Set(panel.effectiveCurrentLineIds),
                request: panel.scrollRequest,
                followsPlayback: panel.browseMode == .follow && !panel.isAutoScrollSuspended && !panel.isTransitioning,
                reduceMotion: reduceMotion,
                onInteraction: { panel.enterManualBrowsing() },
                onDragStateChange: { active in
                    guard isDraggingLyrics != active else { return }
                    isDraggingLyrics = active
                    panel.setManualInteractionActive(active || isStudyPopoverOpen, in: areaId)
                },
                onTapLine: onTapLine,
                canSeek: canSeek,
                interactionIdentity: interactionIdentity,
                canonicalTrackKey: panel.displayedTrackKey ?? "",
                viewportAnchorFraction: viewportAnchorFraction,
                waitingInterval: panel.effectiveWaitingInterval,
                waitingPosition: waitingPosition,
                waitingIsPlaying: isPlaying,
                focusesPlayback: isPlaying && contrast != .increased && !isStudyPopoverOpen && resolvedBlurRadius > 0,
                focusBlurRadius: resolvedBlurRadius,
                userDelayMs: panel.syncDisplay.userDelayMs,
                trackEpoch: trackEpoch,
                karaokeHighlightEnabled: karaokeHighlightEnabled,
                karaokeCursorGuard: panel.karaokeCursorGuard,
                karaokePosition: karaokePosition,
                karaokeEstimate: karaokeEstimate,
                wordProgressesForLine: wordProgressesForLine,
                karaokeIsPlaying: karaokeIsPlaying,
                karaokeWakeCount: panel.karaokeWakeCount,
                vocabularyOccurrences: panel.documentOccurrences,
                isClozeMode: isClozeMode,
                onWordSelection: { selection in studyModel?.updateSelection(selection) },
                onRequestWordStudy: { selection in studyModel?.openWordStudy(from: selection) },
                onRequestLineStudy: { lineId, rect in
                    studyModel?.openLineStudy(document: document, lineId: lineId, anchorRect: rect)
                },
                onRequestLineEdit: { lineId, rect in
                    studyModel?.openLineQuickEdit(document: document, lineId: lineId, anchorRect: rect)
                },
                resolveLineLoopMenuState: { lineId in panel.lineLoopMenuState(for: lineId) },
                onToggleSingleLineLoop: onToggleSingleLineLoop,
                onSetABLoopAnchor: onSetABLoopAnchor,
                onCompleteABLoop: onCompleteABLoop,
                clearSelectionToken: clearSelectionToken
            )
            .mask {
                let edgeHeight = min(LyricsSyncConstants.edgeFadeHeight, geometry.size.height / 6)
                // 窄栏锚点靠近顶部，给演唱中上浮的字形留出完整亮度。
                let lift = KaraokeWaveEnvelope.peakLiftAmplitude(
                    fontSize: typography.lineSize, emphasized: true, isBackground: false
                )
                let topFade = min(edgeHeight, max(0, geometry.size.height * viewportAnchorFraction - lift))
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                        .frame(height: topFade)
                    Rectangle().fill(.white)
                    LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: edgeHeight)
                }
            }
            .overlay {
                if let studyModel {
                    LyricsStudyOverlayLayer(
                        studyModel: studyModel,
                        document: document,
                        containerSize: geometry.size,
                        onStudyPopoverPresentedChange: { open in
                            guard isStudyPopoverOpen != open else { return }
                            isStudyPopoverOpen = open
                            panel.setManualInteractionActive(isDraggingLyrics || open, in: areaId)
                        },
                        lineLoopMenuState: { lineId in panel.lineLoopMenuState(for: lineId) },
                        onToggleSingleLineLoop: onToggleSingleLineLoop,
                        onClearTextSelection: { clearSelectionToken += 1 }
                    )
                }
            }
            .overlay(alignment: .topTrailing) {
                menu().padding(.trailing, 10).padding(.top, 6)
            }
            .onAppear {
                panel.setReduceMotion(reduceMotion)
                panel.lyricsAreaAppeared(areaId)
            }
            .onChange(of: reduceMotion) { _, newValue in
                panel.setReduceMotion(newValue)
            }
            .onDisappear { panel.lyricsAreaDisappeared(areaId) }
        }
        .frame(minHeight: 100)
    }
}

struct ABLoopStatusBanner: View {
    @ObservedObject var panel: LyricsPanelModel

    var body: some View {
        if let loop = panel.activeABLoop {
            let isSingle = loop.startLineId == loop.endLineId
            let summary = isSingle
                ? "🔁 单句循环中：\(Self.snippet(loop.startLineText)) · 点击退出"
                : "🔁 AB 复读中：\(Self.snippet(loop.startLineText)) → \(Self.snippet(loop.endLineText)) · 点击退出"
            pillButton(text: summary, tint: Color.appleMusicPink.opacity(0.84), help: "点击退出单句或 AB 循环复读")
        } else if panel.pendingLoopAnchorLineId != nil {
            pillButton(
                text: "📍 已设起点 A · 请右键目标行设终点 B（点击取消）",
                tint: Color.orange.opacity(0.78),
                help: "点击取消待定的 AB 复读起点 A"
            )
        }
    }

    private func pillButton(text: String, tint: Color, help: String) -> some View {
        Button {
            panel.clearABLoop()
        } label: {
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(tint, in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(text)
    }

    private static func snippet(_ text: String) -> String {
        let singleLine = text
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !singleLine.isEmpty else { return "当前句" }
        return singleLine.count <= 14 ? singleLine : String(singleLine.prefix(14)) + "…"
    }
}

/// 无时间轴歌词顶部的轻量行动引导条：支持直达空格打轴与补全译文 / 注音。
struct UntimedLyricsActionBanner: View {
    let document: LyricDocument
    let canTapSync: Bool
    let canAIStudy: Bool
    let onTapSync: () -> Void
    let onAIStudy: (AIStudyPreviewModel.TaskOption) -> Void

    private var hasMissingTranslations: Bool {
        !AIStudyWorkflowService.missingLineIDs(
            for: document,
            task: .translation(targetLanguage: LyricsSyncConstants.translationLanguage)
        ).isEmpty
    }

    private var hasMissingPronunciations: Bool {
        !AIStudyWorkflowService.missingLineIDs(for: document, task: .pronunciation(.romaji)).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前歌词暂无时间轴（共 \(document.lines.count) 行），无法随播放滚动高亮")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("空格打轴") {
                    onTapSync()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canTapSync)
                if hasMissingTranslations {
                    Button("AI 生成译文") {
                        onAIStudy(.translation)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canAIStudy)
                } else if hasMissingPronunciations {
                    Button("AI 生成注音") {
                        onAIStudy(.pronunciation)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canAIStudy)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
