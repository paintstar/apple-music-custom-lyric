import SwiftUI
import ShinAppleKit

// 歌词动作菜单：顶栏导航菜单与独立歌词侧栏共用同一份菜单项与启用状态计算。

/// 顶栏与独立侧栏共用歌词动作，状态变化后重新计算启用状态。
@MainActor
enum LyricsMenuActions {
    static let appleMusicSyncHelpText =
        "将当前本地歌词以纯文本写入原版「音乐」App 的自定义歌词字段。"
        + "若曲目原本自带 Apple Music 官方同步歌词，强制覆盖会替换官方歌词；"
        + "推荐仅对原版无歌词或本地导入曲目使用。"

    static func focusBlurMenuItem(
        inactiveBlurRadius: Binding<Double>,
        isEnabled: Bool = true
    ) -> PlaybackMenu.Item {
        let current = LyricsFocusBlurLevel.nearest(to: inactiveBlurRadius.wrappedValue)
        let children = LyricsFocusBlurLevel.allCases.map { level in
            PlaybackMenu.Item(
                title: level.title,
                isEnabled: isEnabled,
                isChecked: level == current,
                action: { inactiveBlurRadius.wrappedValue = level.radius }
            )
        }
        return PlaybackMenu.Item(
            title: "非当前歌词模糊",
            symbol: "camera.aperture",
            isEnabled: isEnabled,
            submenu: children
        )
    }

    static func items(
        panel: LyricsPanelModel?,
        showTranslations: Binding<Bool>,
        showPronunciations: Binding<Bool> = .constant(true),
        karaokeHighlightEnabled: Binding<Bool> = .constant(FloatingLyricsSettings.defaultKaraokeHighlightEnabled),
        isClozeMode: Binding<Bool> = .constant(false),
        inactiveBlurRadius: Binding<Double> = .constant(LyricsFocusBlurSettings.defaultRadius),
        onToggleCurrentLineLoop: (() -> Void)? = nil,
        onAIStudy: (() -> Void)? = nil,
        onAIKeyPoints: (() -> Void)? = nil,
        canSyncToAppleMusic: Bool = true,
        onSyncToAppleMusic: (() -> Void)? = nil,
        canOnlineFetch: Bool = true,
        onOnlineFetch: (() -> Void)? = nil,
        canImportLyrics: Bool = true,
        onImportLyrics: (() -> Void)? = nil,
        onUnlink: @escaping () -> Void,
        onEdit: @escaping () -> Void
    ) -> [PlaybackMenu.Item] {
        let hasDocument = panel?.currentDocumentId != nil && panel?.isAutoScrollSuspended != true
        let canReturnToCurrentLine = hasDocument && panel?.canReturnToCurrentLine == true
        let canAdjust = panel?.canAdjustDelay == true && hasDocument
        let delay = canAdjust ? panel?.syncDisplay.delayDescription ?? "不可用" : "不可用"
        var result: [PlaybackMenu.Item] = [
            .init(title: "回到当前歌词", symbol: "scope", isEnabled: canReturnToCurrentLine,
                  action: { panel?.resumeFollowing() }),
            .separator,
            .init(title: "偏移：\(delay)", isSectionHeader: true),
            .init(title: "延后 0.1 秒", symbol: "goforward.plus", isEnabled: canAdjust,
                  action: { panel?.adjustDelay(byMs: LyricsPanelModel.delayStepMs) }),
            .init(title: "提前 0.1 秒", symbol: "gobackward.minus", isEnabled: canAdjust,
                  action: { panel?.adjustDelay(byMs: -LyricsPanelModel.delayStepMs) }),
            .init(title: "归零", symbol: "arrow.counterclockwise",
                  isEnabled: canAdjust && panel?.syncDisplay.userDelayMs != 0,
                  action: { panel?.resetDelay() }),
            .separator,
            .init(title: "显示译文", symbol: "text.bubble", isEnabled: hasDocument,
                  isChecked: showTranslations.wrappedValue, action: { showTranslations.wrappedValue.toggle() }),
            .init(title: "显示注音", symbol: "captions.bubble", isEnabled: hasDocument,
                  isChecked: showPronunciations.wrappedValue, action: { showPronunciations.wrappedValue.toggle() }),
            .init(title: "逐字高亮", symbol: "highlighter", isEnabled: hasDocument,
                  isChecked: karaokeHighlightEnabled.wrappedValue, action: { karaokeHighlightEnabled.wrappedValue.toggle() }),
            .init(title: "盲听生词挖空", symbol: "eye.slash", isEnabled: hasDocument,
                  isChecked: isClozeMode.wrappedValue, action: { isClozeMode.wrappedValue.toggle() }),
            focusBlurMenuItem(inactiveBlurRadius: inactiveBlurRadius, isEnabled: hasDocument),
            .separator
        ]
        result.append(contentsOf: loopItems(
            panel: panel,
            hasDocument: hasDocument,
            onToggleCurrentLineLoop: onToggleCurrentLineLoop
        ))
        result.append(.separator)
        let aiSectionItems = aiItems(
            hasDocument: hasDocument,
            onAIStudy: onAIStudy,
            onAIKeyPoints: onAIKeyPoints
        )
        if !aiSectionItems.isEmpty {
            result.append(contentsOf: aiSectionItems)
            result.append(.separator)
        }
        result.append(contentsOf: documentActionItems(DocumentActionConfig(
            hasDocument: hasDocument,
            canSyncToAppleMusic: canSyncToAppleMusic,
            onSyncToAppleMusic: onSyncToAppleMusic,
            canOnlineFetch: canOnlineFetch,
            onOnlineFetch: onOnlineFetch,
            canImportLyrics: canImportLyrics,
            onImportLyrics: onImportLyrics,
            onUnlink: onUnlink,
            onEdit: onEdit
        )))
        return result
    }

    private struct DocumentActionConfig {
        let hasDocument: Bool
        let canSyncToAppleMusic: Bool
        let onSyncToAppleMusic: (() -> Void)?
        let canOnlineFetch: Bool
        let onOnlineFetch: (() -> Void)?
        let canImportLyrics: Bool
        let onImportLyrics: (() -> Void)?
        let onUnlink: () -> Void
        let onEdit: () -> Void
    }

    private static func documentActionItems(_ config: DocumentActionConfig) -> [PlaybackMenu.Item] {
        var items: [PlaybackMenu.Item] = []
        if let onSyncToAppleMusic = config.onSyncToAppleMusic {
            items.append(.init(
                title: "写入「音乐」自定义歌词",
                symbol: "arrow.up.doc",
                isEnabled: config.hasDocument && config.canSyncToAppleMusic,
                action: onSyncToAppleMusic,
                helpSymbol: "questionmark.circle",
                toolTip: Self.appleMusicSyncHelpText
            ))
        }
        if let onOnlineFetch = config.onOnlineFetch {
            items.append(.init(
                title: "在线获取歌词…",
                symbol: "magnifyingglass",
                isEnabled: config.canOnlineFetch,
                action: onOnlineFetch
            ))
        }
        if let onImportLyrics = config.onImportLyrics {
            items.append(.init(
                title: "手动导入歌词…",
                symbol: "square.and.arrow.down",
                isEnabled: config.canImportLyrics,
                action: onImportLyrics
            ))
        }
        items.append(contentsOf: [
            .init(title: "编辑歌词", symbol: "square.and.pencil", isEnabled: config.hasDocument, action: config.onEdit),
            .init(title: "解除关联", symbol: "xmark.circle", isEnabled: config.hasDocument, action: config.onUnlink)
        ])
        return items
    }

    private static func loopItems(
        panel: LyricsPanelModel?,
        hasDocument: Bool,
        onToggleCurrentLineLoop: (() -> Void)?
    ) -> [PlaybackMenu.Item] {
        let currentLineId = panel?.primaryCurrentLineId
        let canLoopCurrent = hasDocument
            && currentLineId.map { panel?.canToggleSingleLineLoop(lineId: $0) == true } == true
            && onToggleCurrentLineLoop != nil
        let isLoopingCurrent = currentLineId.map { panel?.isSingleLineLooping(lineId: $0) == true } == true
        let hasLoop = hasDocument && (panel?.activeABLoop != nil || panel?.pendingLoopAnchorLineId != nil)
        return [
            .init(
                title: "循环当前句",
                symbol: "repeat.1",
                isEnabled: canLoopCurrent,
                isChecked: isLoopingCurrent,
                action: { onToggleCurrentLineLoop?() }
            ),
            .init(
                title: "退出 AB 循环",
                symbol: "stop.circle",
                isEnabled: hasLoop,
                action: { panel?.clearABLoop() }
            )
        ]
    }

    private static func aiItems(
        hasDocument: Bool,
        onAIStudy: (() -> Void)?,
        onAIKeyPoints: (() -> Void)?
    ) -> [PlaybackMenu.Item] {
        var items: [PlaybackMenu.Item] = []
        if let onAIStudy {
            items.append(.init(
                title: "AI 生成注音 / 译文…",
                symbol: "sparkles",
                isEnabled: hasDocument,
                action: onAIStudy
            ))
        }
        if let onAIKeyPoints {
            items.append(.init(
                title: "提炼本曲重点词汇…",
                symbol: "book.closed",
                isEnabled: hasDocument,
                action: onAIKeyPoints
            ))
        }
        return items
    }
}

/// 同一菜单可独立展示，或将歌词动作并入播放器顶栏的导航菜单。
struct SyncLyricsMenu: View {
    @ObservedObject var panel: LyricsPanelModel
    @Binding var showTranslations: Bool
    @Binding var showPronunciations: Bool
    @Binding var karaokeHighlightEnabled: Bool
    @Binding var isClozeMode: Bool
    @Binding var inactiveBlurRadius: Double
    var onToggleCurrentLineLoop: (() -> Void)?
    var onAIStudy: (() -> Void)?
    var onAIKeyPoints: (() -> Void)?
    var canSyncToAppleMusic = true
    var onSyncToAppleMusic: (() -> Void)?
    var canOnlineFetch = true
    var onOnlineFetch: (() -> Void)?
    var canImportLyrics = true
    var onImportLyrics: (() -> Void)?
    let onUnlink: () -> Void
    let onEdit: () -> Void
    var leadingItems: [PlaybackMenu.Item] = []
    var trailingItems: [PlaybackMenu.Item] = []
    var compact = false
    var accessibilityLabel = "歌词选项"
    var help = "回到当前歌词、偏移调整、显示译文、显示注音、逐字高亮、盲听挖空、非当前歌词模糊、AB 循环、AI 学习、写入「音乐」歌词、在线获取歌词、手动导入歌词、编辑与解除关联"

    var body: some View {
        PlaybackMenu(items: leadingItems + LyricsMenuActions.items(
            panel: panel,
            showTranslations: $showTranslations,
            showPronunciations: $showPronunciations,
            karaokeHighlightEnabled: $karaokeHighlightEnabled,
            isClozeMode: $isClozeMode,
            inactiveBlurRadius: $inactiveBlurRadius,
            onToggleCurrentLineLoop: onToggleCurrentLineLoop,
            onAIStudy: onAIStudy,
            onAIKeyPoints: onAIKeyPoints,
            canSyncToAppleMusic: canSyncToAppleMusic,
            onSyncToAppleMusic: onSyncToAppleMusic,
            canOnlineFetch: canOnlineFetch,
            onOnlineFetch: onOnlineFetch,
            canImportLyrics: canImportLyrics,
            onImportLyrics: onImportLyrics,
            onUnlink: onUnlink,
            onEdit: onEdit
        ) + trailingItems, iconSize: compact ? 14 : PlaybackControlSizing.iconSize,
                     width: compact ? 28 : PlaybackControlSizing.optionSide,
                     height: compact ? 30 : PlaybackControlSizing.optionSide,
                     accessibilityLabel: accessibilityLabel, help: help)
    }
}
