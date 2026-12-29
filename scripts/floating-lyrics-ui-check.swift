import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsEngine

private final class FloatingCheckSubscription: PlaybackSubscriptionHandle, @unchecked Sendable {
    let cancelHandler: @Sendable () -> Void
    init(_ cancelHandler: @escaping @Sendable () -> Void) { self.cancelHandler = cancelHandler }
    func cancel() { cancelHandler() }
}

/// 命令不控制系统播放器；快照只由检查程序明确发布。
private final class FloatingCheckController: PlaybackController, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PlaybackSnapshot
    private var handlers: [UUID: @Sendable (PlaybackSnapshot) -> Void] = [:]
    private var seekHandler: (@Sendable (Int64) -> Void)?
    init(_ current: PlaybackSnapshot) { self.current = current }
    var subscriberCount: Int { lock.withLock { handlers.count } }
    func setSeekHandler(_ handler: (@Sendable (Int64) -> Void)?) { lock.withLock { seekHandler = handler } }
    func snapshot() -> PlaybackSnapshot { lock.withLock { current } }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        let id = UUID()
        lock.withLock { handlers[id] = handler }
        return FloatingCheckSubscription { [weak self] in
            _ = self?.lock.withLock { self?.handlers.removeValue(forKey: id) }
        }
    }
    func publish(_ snapshot: PlaybackSnapshot) {
        let callbacks = lock.withLock { current = snapshot; return Array(handlers.values) }
        callbacks.forEach { $0(snapshot) }
    }
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {}
    func play() async throws {}
    func pause() async throws {}
    func next() async throws {}
    func previous() async throws {}
    func seek(positionMs: Int64) async throws {
        let handler = lock.withLock { seekHandler }
        handler?(positionMs)
    }
    func dispose() { lock.withLock { handlers.removeAll(); seekHandler = nil } }
}

private final class MutableOutputLatencyProvider: AudioOutputLatencyProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var latencyMs: Int64
    init(_ initialMs: Int64) { self.latencyMs = initialMs }
    var currentOutputLatencyMs: Int64 { lock.withLock { latencyMs } }
    func setLatencyMs(_ newMs: Int64) { lock.withLock { latencyMs = newMs } }
}

private struct FloatingFixture {
    let first = LyricDocument(sourceLanguage: "en", sourceOffsetMs: 100, lines: [
        LyricLine(startMs: 1_000,
                  text: "A paper lantern follows the river, carrying our quiet wishes past the garden and toward a new morning.",
                  translations: ["zh-Hans": Translation(text: "纸灯沿着河流漂远，带着安静的心愿经过花园，迎向新的清晨。")]),
        LyricLine(startMs: 1_000, text: "We fold another little boat.",
                  translations: ["zh-Hans": Translation(text: "我们再折一只小纸船。", needsReview: true)]),
        LyricLine(startMs: 5_000, text: ""),
        LyricLine(startMs: 10_000,
                  text: "The garden wakes with gentle rain. We leave another paper boat beside the gate, then walk along the river while the lanterns paint quiet circles on the water and the morning opens every small window in the village.",
                  translations: ["zh-Hans": Translation(text: "花园在细雨中醒来。我们把另一只纸船放在门边，沿河慢慢行走。灯光在水面画出安静的圆，清晨推开村里每一扇小窗。")])
    ])
    let second = LyricDocument(lines: [LyricLine(startMs: 0, text: "另一张纸船写着新的故事")])
    let firstKey = SongBinding.trackKey(persistentID: "A000000000000091")
    let secondKey = SongBinding.trackKey(persistentID: "A000000000000092")

    func save(to store: GRDBLyricsStore) async throws {
        try await store.save(document: first,
                             binding: SongBinding(persistentID: "A000000000000091", lyricDocumentId: first.id,
                                                  userDelayMs: 200))
        try await store.save(document: second,
                             binding: SongBinding(persistentID: "A000000000000092", lyricDocumentId: second.id))
    }

    func snapshot(position: Int64? = 1_500, status: PlayerStatus = .playing, second: Bool = false,
                  epoch: Int = 1, seq: Int = 1) -> PlaybackSnapshot {
        PlaybackSnapshot(trackEpoch: epoch, title: second ? "原创纸船二" : "原创纸灯一",
                         positionMs: position, durationMs: 30_000, status: status, seq: seq,
                         sessionEpoch: 1, trackRef: second ? secondKey : firstKey)
    }
}

private struct FloatingToggleFramePreference: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

@MainActor private final class FloatingToggleFrameProbe {
    var frame = CGRect.zero
}

@MainActor private final class FloatingHoverProbe {
    var point = NSPoint(x: -90_000, y: -90_000)
    var time: TimeInterval = 100
}

@MainActor private final class FloatingClockProbe {
    var nowMs: Int64
    init(_ nowMs: Int64) { self.nowMs = nowMs }
}

@MainActor private final class FloatingScreensProbe {
    var frames: [NSRect]
    init(_ frames: [NSRect]) { self.frames = frames }
}

@main
private struct FloatingLyricsUICheck {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await runChecks()
                fflush(nil)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FAIL: 悬浮歌词检查失败：\(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func runChecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shin-floating-data-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "ShinApple.FloatingCheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // 旧版的纵向间距 4 点不得迁移为新字距。
        defaults.set(4.0, forKey: "floatingLyrics.spacing")
        let store = try GRDBLyricsStore(path: directory.appendingPathComponent("lyrics.sqlite").path)
        let fixture = FloatingFixture()
        try await fixture.save(to: store)
        let typographyOnly = ProcessInfo.processInfo.environment["SHIN_FLOATING_TYPOGRAPHY_CHECK_ONLY"] == "1"
            || ProcessInfo.processInfo.environment["SHIN_FLOATING_SETTINGS_SYNC_INTERACTIVE"] == "1"
        if !typographyOnly {
            try await checkProjection(store: store, fixture: fixture)
            checkSettingsNormalizationAndParentheses()
            checkOverlapLayoutPolicy()
            checkSlotStickinessEdgeCases()
            try await checkDisplayTranslationFilter(store: store)
            checkGeometry()
            checkResizeGeometry()
            checkUnlockHover()
            try await checkDualWindowSyncAndBoundaryWake(store: store, directory: directory)
            try await checkAudioOutputLatencyCompensation(store: store, directory: directory)
        }
        try await checkWindowAndLifecycle(store: store, directory: directory, fixture: fixture,
                                          defaults: defaults, typographyOnly: typographyOnly)
        if !typographyOnly {
            try await checkCornerCompanionKaraokeAndLockedBackdrop(store: store, directory: directory)
        }
    }

    @MainActor private static func eventually(_ message: @autoclosure () -> String, _ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fflush(nil)
        preconditionFailure(message())
    }

    @MainActor private static func presentation(
        _ panel: LyricsPanelModel, _ coordinator: PlaybackLyricsCoordinator,
        _ snapshot: PlaybackSnapshot, translations: Bool = true
    ) -> FloatingLyricsPresentation {
        FloatingLyricsPresentation.resolve(snapshot: snapshot, panel: panel,
                                           display: coordinator.currentDisplay(), showsTranslations: translations)
    }

    @MainActor private static func checkProjection(store: GRDBLyricsStore, fixture: FloatingFixture) async throws {
        let panel = LyricsPanelModel(store: store)
        let coordinator = PlaybackLyricsCoordinator(onDisplayChange: { _ in })
        var snapshot = fixture.snapshot()
        coordinator.update(snapshot: snapshot)
        panel.attach(coordinator: coordinator)
        await panel.refresh(trackKey: snapshot.trackKey, trackEpoch: snapshot.trackEpoch)
        let initial = presentation(panel, coordinator, snapshot)
        guard case let .current(lines) = initial else { preconditionFailure("当前同组歌词应显示") }
        precondition(lines.map(\.id) == Array(fixture.first.lines.prefix(2)).map(\.id))
        precondition(lines[0].text == fixture.first.lines[0].text && lines[0].translation != nil)
        precondition(lines[1].translationNeedsReview, "人工译文待复核标记不能丢失")
        guard case let .current(hidden) = presentation(panel, coordinator, snapshot, translations: false) else {
            preconditionFailure("关闭译文不能影响原文")
        }
        precondition(hidden.allSatisfy { $0.translation == nil && !$0.translationNeedsReview })
        panel.enterManualBrowsing()
        panel.setAutoScrollSuspended(true)
        snapshot = fixture.snapshot(position: 11_000, seq: 2)
        coordinator.update(snapshot: snapshot)
        panel.apply(display: coordinator.currentDisplay())
        guard case let .current(followed) = presentation(panel, coordinator, snapshot) else {
            preconditionFailure("主窗手动浏览与编辑不能挂起浮窗同步")
        }
        precondition(followed.map(\.id) == [fixture.first.lines[3].id])
        snapshot.status = .paused
        coordinator.update(snapshot: snapshot)
        let paused = presentation(panel, coordinator, snapshot)
        try await Task.sleep(for: .milliseconds(30))
        precondition(presentation(panel, coordinator, snapshot) == paused, "暂停应冻结并保留当前句")
        checkWaitingAndUnknown(panel: panel, coordinator: coordinator, fixture: fixture)
        try await checkTrackChanges(panel: panel, coordinator: coordinator, fixture: fixture)
        print("PASS 当前多行、原文译文、待复核、主窗手动/编辑隔离、暂停、等待、未知位置与切歌")
    }

    @MainActor private static func checkWaitingAndUnknown(
        panel: LyricsPanelModel, coordinator: PlaybackLyricsCoordinator, fixture: FloatingFixture
    ) {
        for position: Int64 in [300, 7_000] {
            let snapshot = fixture.snapshot(position: position)
            coordinator.update(snapshot: snapshot)
            if position < 1_000 {
                guard presentation(panel, coordinator, snapshot) == .message("") else {
                    preconditionFailure("不足 3 秒的短前奏不显示等待提示")
                }
                continue
            }
            guard case let .waiting(interval) = presentation(panel, coordinator, snapshot) else {
                preconditionFailure("明确长空白段应复用等待区间")
            }
            precondition(interval.nextLineId == fixture.first.lines[position < 1_000 ? 0 : 3].id)
            precondition(position >= interval.startMs && position < interval.endMs)
        }
        let valid = coordinator.currentDisplay()
        for position: Int64? in [nil, -1] {
            let result = FloatingLyricsPresentation.resolve(snapshot: fixture.snapshot(position: position), panel: panel,
                                                           display: valid, showsTranslations: true)
            guard case .message = result else { preconditionFailure("未知或负位置不能冒充 0") }
        }
        let ended = fixture.snapshot(position: 30_000, status: .ended)
        coordinator.update(snapshot: ended)
        guard case .message = presentation(panel, coordinator, ended) else { preconditionFailure("曲末不能假倒计时") }
        let cleared = PlaybackLyricsDisplay(content: .cleared(startMs: 5_100), userDelayMs: 200)
        let unknownIDs = PlaybackLyricsDisplay(content: .current(lineIds: [UUID()]), userDelayMs: 200)
        for display in [cleared, unknownIDs] {
            guard case .message = FloatingLyricsPresentation.resolve(snapshot: fixture.snapshot(position: 7_000),
                                                                    panel: panel, display: display,
                                                                    showsTranslations: true) else {
                preconditionFailure("无下一句清屏和不属于文档的行不能展示旧内容")
            }
        }
    }

    @MainActor private static func checkTrackChanges(
        panel: LyricsPanelModel, coordinator: PlaybackLyricsCoordinator, fixture: FloatingFixture
    ) async throws {
        let oldDisplay = PlaybackLyricsDisplay(content: .current(lineIds: [fixture.first.lines[0].id]), userDelayMs: 200)
        let next = fixture.snapshot(position: 400, second: true, epoch: 2, seq: 5)
        guard case .message = FloatingLyricsPresentation.resolve(snapshot: next, panel: panel, display: oldDisplay,
                                                                showsTranslations: true) else {
            preconditionFailure("切歌查询未返回前必须清除旧句")
        }
        coordinator.update(snapshot: next)
        await panel.refresh(trackKey: next.trackKey, trackEpoch: next.trackEpoch)
        let confirmed = presentation(panel, coordinator, next)
        coordinator.applyLyrics(trackKey: fixture.firstKey, trackEpoch: 1, document: fixture.first, userDelayMs: 200)
        precondition(presentation(panel, coordinator, next) == confirmed, "迟到的上一曲结果不能倒灌")
        guard case let .current(lines) = confirmed else { preconditionFailure("新曲目应完成装载") }
        precondition(lines.map(\.id) == fixture.second.lines.map(\.id))
        var replay = next
        replay.trackEpoch += 1
        guard case .message = presentation(panel, coordinator, replay) else {
            preconditionFailure("同曲目新生命周期不能使用旧epoch文档")
        }
        coordinator.update(snapshot: replay)
        await panel.refresh(trackKey: replay.trackKey, trackEpoch: replay.trackEpoch)
        precondition(panel.displayedTrackEpoch == replay.trackEpoch)
        let unavailable = LyricsPanelModel(store: nil)
        guard case .message = FloatingLyricsPresentation.resolve(snapshot: replay, panel: unavailable,
                                                                display: .empty, showsTranslations: true) else {
            preconditionFailure("不可用歌词库需要明确提示")
        }
    }

    @MainActor private static func checkSettingsNormalizationAndParentheses() {
        precondition(FloatingLyricsSettings.defaultOverlapMode == .cornerCompanion)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("") == .cornerCompanion)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("invalid") == .cornerCompanion)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("adaptive") == .cornerCompanion,
                     "旧偏好 adaptive 应平滑迁移到 cornerCompanion")
        precondition(FloatingLyricsSettings.normalizedOverlapMode("sideBySide") == .fixedSplit,
                     "旧偏好 sideBySide 应平滑迁移到 fixedSplit")
        precondition(FloatingLyricsSettings.normalizedOverlapMode("cornerCompanion") == .cornerCompanion)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("fixedSplit") == .fixedSplit)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("singleLine") == .singleLine)
        precondition(FloatingLyricsSettings.normalizedOverlapMode("compactMultiLine") == .compactMultiLine)

        precondition(FloatingLyricsSettings.defaultBackdropOpacity == 0)
        precondition(FloatingLyricsSettings.normalizedBackdropOpacity(.nan) == 0)
        precondition(FloatingLyricsSettings.normalizedBackdropOpacity(.infinity) == 0)
        precondition(FloatingLyricsSettings.normalizedBackdropOpacity(-0.3) == 0)
        precondition(FloatingLyricsSettings.normalizedBackdropOpacity(0.95) == 0.65)
        precondition(abs(FloatingLyricsSettings.normalizedBackdropOpacity(0.35) - 0.35) < 0.0001)
        precondition(FloatingLyricsSettings.backdropOpacityLabel(0) == "悬浮歌词背景底衬：0%（透明）")
        precondition(FloatingLyricsSettings.backdropOpacityLabel(0.25) == "悬浮歌词背景底衬：25%")

        for enclosed in ["(soft echo)", "（轻轻和声）", "((nested echo))", " ( spaced ) ", "(10 20 30%)"] {
            precondition(FloatingLyricsLayoutPolicy.isFullyEnclosedInParentheses(enclosed),
                         "合法整行括号和声应识别：\(enclosed)")
        }
        for rejected in [
            "(a) (b)", "(oh) yeah", "()", "（）", "（   ）", "(())", "(( ))", "（（））",
            "(unclosed", "plain line", "(a))", "a (b)"
        ] {
            precondition(!FloatingLyricsLayoutPolicy.isFullyEnclosedInParentheses(rejected),
                         "非整行单一括号文本应拒绝：\(rejected)")
        }
        precondition(KaraokeLineStyle.kernRange(in: "") == nil && KaraokeLineStyle.kernRange(in: "A") == nil)
        precondition(KaraokeLineStyle.kernRange(in: "echo") == NSRange(location: 0, length: 3),
                     "尾随 .kern 应只施加在末尾组合字符之前")

        // 5 项悬浮歌词外观偏好默认值、归一化边界与派生属性校验。
        precondition(FloatingLyricsSettings.defaultFontWeight == .bold)
        precondition(FloatingLyricsSettings.normalizedFontWeight("") == .bold)
        precondition(FloatingLyricsSettings.normalizedFontWeight("unknown") == .bold)
        for weight in FloatingLyricsFontWeight.allCases {
            precondition(FloatingLyricsSettings.normalizedFontWeight(weight.rawValue) == weight)
        }
        precondition(FloatingLyricsSettings.defaultShadowStyle == .soft)
        precondition(FloatingLyricsSettings.normalizedShadowStyle("") == .soft)
        precondition(FloatingLyricsSettings.normalizedShadowStyle("invalid") == .soft)
        for style in FloatingLyricsShadowStyle.allCases {
            precondition(FloatingLyricsSettings.normalizedShadowStyle(style.rawValue) == style)
        }
        precondition(FloatingLyricsShadowStyle.none.karaokeShadows.isEmpty)
        precondition(FloatingLyricsShadowStyle.soft.karaokeShadows.count == 2)
        precondition(FloatingLyricsShadowStyle.standard.karaokeShadows.count == 2)
        precondition(FloatingLyricsShadowStyle.strong.karaokeShadows == KaraokeLineStyle.floatingShadows)

        precondition(abs(FloatingLyricsSettings.defaultUnplayedOpacity - 0.50) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedUnplayedOpacity(.nan) - 0.50) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedUnplayedOpacity(.infinity) - 0.50) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedUnplayedOpacity(0.10) - 0.25) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedUnplayedOpacity(0.95) - 0.85) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedUnplayedOpacity(0.65) - 0.65) < 0.0001)

        precondition(abs(FloatingLyricsSettings.defaultTranslationOpacity - 0.65) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationOpacity(.nan) - 0.65) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationOpacity(-.infinity) - 0.65) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationOpacity(0.10) - 0.35) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationOpacity(1.40) - 1.00) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationOpacity(0.80) - 0.80) < 0.0001)

        precondition(abs(FloatingLyricsSettings.defaultTranslationScale - 0.60) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationScale(.nan) - 0.60) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationScale(.infinity) - 0.60) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationScale(0.20) - 0.45) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationScale(0.95) - 0.80) < 0.0001)
        precondition(abs(FloatingLyricsSettings.normalizedTranslationScale(0.70) - 0.70) < 0.0001)

        let defaultAppearance = FloatingLyricsAppearance.default
        precondition(defaultAppearance.isDefault)
        precondition(abs(defaultAppearance.backgroundUnplayedOpacity - 0.42) < 0.0001)
        precondition(abs(defaultAppearance.pronunciationOpacity - 0.71) < 0.0001)
        precondition(abs(defaultAppearance.cornerTranslationOpacity - 0.65) < 0.0001)
        let customAppearance = FloatingLyricsAppearance(
            fontWeight: .heavy, shadowStyle: .strong,
            unplayedOpacity: 0.70, translationOpacity: 0.85, translationScale: 0.75
        )
        precondition(!customAppearance.isDefault)

        // KaraokeLineStyle.floatingLyrics 响应自定义字重、未唱亮度与阴影（含 .none 保留 >= 16pt 动效安全边距）。
        let noShadowStyle = KaraokeLineStyle.floatingLyrics(
            fontSize: 26, weight: FloatingLyricsFontWeight.medium.primaryNSWeight,
            characterSpacing: 0, lineSpacing: 3, isBackground: false,
            unplayedOpacity: 0.35, shadows: FloatingLyricsShadowStyle.none.karaokeShadows
        )
        precondition(noShadowStyle.shadows.isEmpty && noShadowStyle.shadowPadding >= 16,
                     "关闭阴影时 shadows 为空但仍保留 >= 16pt 动效绘制外扩")
        precondition(abs(noShadowStyle.unplayedColor.alphaComponent - 0.35) < 0.001,
                     "主唱未唱亮度应精确应用归一化后的自定义值")
        let bgStrongStyle = KaraokeLineStyle.floatingLyrics(
            fontSize: 24, weight: FloatingLyricsFontWeight.heavy.backgroundNSWeight,
            characterSpacing: 0, lineSpacing: 3, isBackground: true,
            unplayedOpacity: 0.60, shadows: FloatingLyricsShadowStyle.strong.karaokeShadows
        )
        precondition(bgStrongStyle.shadows == KaraokeLineStyle.floatingShadows)
        precondition(abs(bgStrongStyle.unplayedColor.alphaComponent - 0.504) < 0.001,
                     "伴唱未唱亮度按主唱 0.84 衰减且不低于 0.20")
        print("PASS 悬浮设置重叠模式/底衬/外观 5 项归一化边界、自定义逐字样式、嵌套空括号拒绝与尾随字距范围")
    }

    @MainActor private static func checkOverlapLayoutPolicy() {
        let shortMain = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 10_000, endMs: 16_000,
            text: "Walk beside the quiet river tonight",
            translation: "今晚沿着安静的河流慢慢前行",
            hasWordSpans: true, isBackground: false
        )
        let longMain = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 10_000, endMs: 16_000,
            text: "Walk beside the quiet river where paper lanterns drift across the evening breeze",
            translation: "沿着安静的河流前行，纸灯在晚风里缓缓漂远",
            hasWordSpans: true, isBackground: false
        )
        let parenEcho = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 12_000, endMs: 17_500,
            text: "(echo 20 45%)",
            hasWordSpans: false, isBackground: false
        )
        let nextMain = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 18_000, endMs: 22_000,
            text: "Morning bells wake every window along the harbor lane",
            translation: "晨钟唤醒港湾小巷里的每一扇窗",
            hasWordSpans: false, isBackground: false
        )
        let nestedInsert = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 12_000, endMs: 14_000,
            text: "Quiet harbor bell",
            hasWordSpans: false, isBackground: false
        )
        let handoverMain = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 14_000, endMs: 18_000,
            text: "New morning light across the bridge",
            hasWordSpans: false, isBackground: false
        )
        let sameStart1 = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 1_000,
            text: "First simultaneous main lyric across the quiet lantern harbor",
            translation: "第一句同时出现的原创主歌词",
            isBackground: false
        )
        let sameStart2 = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 1_000,
            text: "Second simultaneous main lyric beside the stone bridge",
            translation: "第二句同时出现的原创主歌词",
            isBackground: false
        )

        func metrics(
            width: CGFloat = 600, height: CGFloat = 180, mode: FloatingLyricsOverlapMode = .cornerCompanion
        ) -> FloatingLyricsLayoutPolicy.Metrics {
            FloatingLyricsLayoutPolicy.Metrics(
                availableSize: CGSize(width: width, height: height),
                originalFontSize: 26, pronunciationFontSize: 16, translationFontSize: 17,
                characterSpacing: 0, overlapMode: mode, karaokeHighlightEnabled: true
            )
        }

        // 1. 完整 4 帧零闪烁时序：[Main] -> [Main, "(echo)"] -> ["(echo)"] -> [NextMain]
        let memory = FloatingLyricsSlotMemory()
        let s1 = memory.step(lines: [shortMain], mode: .cornerCompanion)
        let f1 = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain], slotState: s1, metrics: metrics(height: 120))
        precondition(f1.arrangement == .stacked && f1.contentScale == 1.0
                     && f1.mainLines.map(\.id) == [shortMain.id] && f1.cornerLine == nil,
                     "帧 1：单主句应在主舞台 1.0x 居中，角落为空")

        let s2 = memory.step(lines: [shortMain, parenEcho], mode: .cornerCompanion)
        let f2 = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain, parenEcho], slotState: s2, metrics: metrics(height: 120))
        precondition(f2.arrangement == .stacked && f2.contentScale == 1.0
                     && f2.mainLines.map(\.id) == [shortMain.id] && f2.cornerLine?.id == parenEcho.id,
                     "帧 2：伴唱重叠进入时主舞台保持 1.0x 不变，伴唱进入右下角")
        precondition(f2.topPadding == f1.topPadding && f2.bottomPadding == f1.bottomPadding,
                     "伴唱进入不得改动主舞台留白引发跳动")

        // 60/120Hz 幂等快路径
        let s2Repeat = memory.step(lines: [shortMain, parenEcho], mode: .cornerCompanion)
        precondition(s2Repeat == s2, "同活跃行集合与同模式必须走 60/120Hz 幂等快路径")

        // 帧 3：主句结束仅剩伴唱 -> 伴唱原地留在角落唱完，绝不弹回居中
        let s3 = memory.step(lines: [parenEcho], mode: .cornerCompanion)
        let f3 = FloatingLyricsLayoutPolicy.resolve(lines: [parenEcho], slotState: s3, metrics: metrics(height: 120))
        precondition(f3.mainLines.isEmpty && f3.cornerLine?.id == parenEcho.id,
                     "帧 3：主句结束后角落伴唱必须原地粘性唱完，绝不弹回正中")

        // 帧 4：新主句进入 -> 主舞台显示新主句，角落清空
        let s4 = memory.step(lines: [nextMain], mode: .cornerCompanion)
        let f4 = FloatingLyricsLayoutPolicy.resolve(lines: [nextMain], slotState: s4, metrics: metrics(height: 120))
        precondition(f4.mainLines.map(\.id) == [nextMain.id] && f4.cornerLine == nil,
                     "帧 4：新主句进入后主舞台切为新主句，角落清空")

        // 2. 嵌套主句插话：MainA(10..16) + Insert(12..14) -> Insert 进角落，MainA 稳居主舞台
        memory.reset()
        _ = memory.step(lines: [shortMain], mode: .cornerCompanion)
        let nestedState = memory.step(lines: [shortMain, nestedInsert], mode: .cornerCompanion)
        precondition(nestedState.mainLineIds == [shortMain.id] && nestedState.cornerLineId == nestedInsert.id,
                     "严格嵌套在主句时段内的插话副句应路由进角落槽，保持主句不动")
        let afterNested = memory.step(lines: [shortMain], mode: .cornerCompanion)
        precondition(afterNested.mainLineIds == [shortMain.id] && afterNested.cornerLineId == nil)

        // 3. 错峰接棒主句：MainA(10..16) + MainB(14..18) -> MainB 接棒主舞台，不踢 MainA 进角落
        memory.reset()
        _ = memory.step(lines: [shortMain], mode: .cornerCompanion)
        let handoverState = memory.step(lines: [shortMain, handoverMain], mode: .cornerCompanion)
        precondition(handoverState.mainLineIds == [handoverMain.id] && handoverState.cornerLineId == nil,
                     "错峰接棒主句应由新主句接替主舞台，绝不把已在主舞台的旧主句踢进角落")

        // 4. 独立括号句：无重叠时居中 0.84x；新主句进来后自然退场不跳角落
        memory.reset()
        let soloBg = FloatingLyricsPresentation.Line(id: UUID(), startMs: 5_000, text: "(solo lantern echo)")
        let soloBgState = memory.step(lines: [soloBg], mode: .cornerCompanion)
        let soloBgLayout = FloatingLyricsLayoutPolicy.resolve(lines: [soloBg], slotState: soloBgState, metrics: metrics(height: 180))
        precondition(soloBgLayout.mainLines.map(\.id) == [soloBg.id]
                     && soloBgLayout.cornerLine == nil
                     && soloBgLayout.mainLines[0].isVisualBackground
                     && soloBgLayout.mainLines[0].fontScaleMultiplier == FloatingLyricsLayoutPolicy.backgroundVocalScale,
                     "无重叠独立括号句应居中 0.84x 展示，不强塞角落")
        let soloBgReplaced = memory.step(lines: [soloBg, shortMain], mode: .cornerCompanion)
        precondition(soloBgReplaced.mainLineIds == [shortMain.id] && soloBgReplaced.cornerLineId == nil,
                     "曾在主舞台的独立括号句遇到新主句时应自然退场，绝不跳去角落")

        // 5. 同起多主句块 + 背景和声 & 1 主 2 和声 parentLineId 优先
        let duetEcho = FloatingLyricsPresentation.Line(id: UUID(), startMs: 1_500, text: "(soft duet echo)")
        let trioState = FloatingLyricsLayoutPolicy.stepSlotState(
            previous: .empty, lines: [sameStart1, sameStart2, duetEcho], mode: .cornerCompanion
        )
        precondition(trioState.mainLineIds == [sameStart1.id, sameStart2.id] && trioState.cornerLineId == duetEcho.id,
                     "同起双主句应完整留在主舞台，背景和声进角落槽")

        let unrelatedEcho = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 11_800, text: "(unrelated later echo)", isBackground: true, parentLineId: UUID()
        )
        let childEcho = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 10_500, text: "(linked child echo)", isBackground: true, parentLineId: shortMain.id
        )
        let parentState = FloatingLyricsLayoutPolicy.stepSlotState(
            previous: .empty, lines: [shortMain, unrelatedEcho, childEcho], mode: .cornerCompanion
        )
        precondition(parentState.mainLineIds == [shortMain.id] && parentState.cornerLineId == childEcho.id,
                     "一主两和声应优先命中 parentLineId == main.id")

        // 6. fixedSplit 全程固定双槽（单句、双句、粘性收尾均恒定列宽与 1.0x，不跳回居中）
        let splitMem = FloatingLyricsSlotMemory()
        let sp1 = FloatingLyricsLayoutPolicy.resolve(
            lines: [shortMain], slotState: splitMem.step(lines: [shortMain], mode: .fixedSplit),
            metrics: metrics(width: 680, height: 150, mode: .fixedSplit)
        )
        let sp2 = FloatingLyricsLayoutPolicy.resolve(
            lines: [shortMain, parenEcho], slotState: splitMem.step(lines: [shortMain, parenEcho], mode: .fixedSplit),
            metrics: metrics(width: 680, height: 150, mode: .fixedSplit)
        )
        let sp3 = FloatingLyricsLayoutPolicy.resolve(
            lines: [parenEcho], slotState: splitMem.step(lines: [parenEcho], mode: .fixedSplit),
            metrics: metrics(width: 680, height: 150, mode: .fixedSplit)
        )
        guard case let .fixedSplit(l1, r1W, g1) = sp1.arrangement else { preconditionFailure("fixedSplit 单句也必须保持双槽框架") }
        precondition(sp2.arrangement == .fixedSplit(leftWidth: l1, rightWidth: r1W, columnGap: g1)
                     && sp3.arrangement == .fixedSplit(leftWidth: l1, rightWidth: r1W, columnGap: g1),
                     "fixedSplit 单句/双句/粘性收尾列宽必须全程恒定不变")
        precondition(sp1.contentScale == 1.0 && sp2.contentScale == 1.0 && sp3.contentScale == 1.0)
        precondition(sp1.mainLines.map(\.id) == [shortMain.id] && sp1.cornerLine == nil)
        precondition(sp2.mainLines.map(\.id) == [shortMain.id] && sp2.cornerLine?.id == parenEcho.id)
        precondition(sp3.mainLines.isEmpty && sp3.cornerLine?.id == parenEcho.id,
                     "fixedSplit 右槽伴唱主句结束后应留在右槽唱完")
        let splitNarrow = FloatingLyricsLayoutPolicy.resolve(
            lines: [shortMain, parenEcho], metrics: metrics(width: 320, height: 150, mode: .fixedSplit)
        )
        precondition(splitNarrow.arrangement == .stacked && splitNarrow.cornerLine == nil,
                     "fixedSplit 极窄窗口（< 360pt）应平滑回退单列")

        // 7. singleLine 与 compactMultiLine 模式
        let singleRes = FloatingLyricsLayoutPolicy.resolve(
            lines: [shortMain, parenEcho], metrics: metrics(width: 720, height: 260, mode: .singleLine)
        )
        precondition(singleRes.arrangement == .stacked && singleRes.mainLines.map(\.id) == [shortMain.id]
                     && singleRes.cornerLine == nil && singleRes.contentScale == 1.0)

        let compactTight = FloatingLyricsLayoutPolicy.resolve(
            lines: [longMain, parenEcho], metrics: metrics(width: 600, height: 120, mode: .compactMultiLine)
        )
        precondition(compactTight.arrangement == .stacked && compactTight.mainLines.map(\.id) == [longMain.id, parenEcho.id]
                     && compactTight.contentScale < 1.0
                     && compactTight.contentScale >= FloatingLyricsLayoutPolicy.minimumCompactContentScale,
                     "compactMultiLine 紧凑高度应保留上下双行并合法微缩")
        let compactTall = FloatingLyricsLayoutPolicy.resolve(
            lines: [longMain, parenEcho], metrics: metrics(width: 600, height: 260, mode: .compactMultiLine)
        )
        precondition(compactTall.arrangement == .stacked && compactTall.mainLines.map(\.id) == [longMain.id, parenEcho.id]
                     && compactTall.contentScale == 1.0)

        // 8. 工具条避让（常规 180pt >= 34、辅助功能常驻 >= 36、紧凑溢出 >= 34）、CacheKey/floor 与动态帧缓存穿透
        precondition(soloBgLayout.topPadding >= 34, "常规 180pt 窗顶距应 >= 34pt 避开悬停工具条")
        var a11yMetrics = metrics(width: 600, height: 120, mode: .cornerCompanion)
        a11yMetrics.reservesToolbarSpace = true
        precondition(FloatingLyricsLayoutPolicy.resolve(lines: [shortMain], metrics: a11yMetrics).topPadding >= 36,
                     "辅助功能常驻工具条在紧凑窗也须保证 topPadding >= 36pt")
        precondition(FloatingLyricsLayoutPolicy.resolve(lines: [longMain], metrics: metrics(width: 300, height: 120)).topPadding >= 34,
                     "紧凑窗内容溢出时顶距应补足 >= 34pt 避开悬停工具条")

        let karaokeStyle = KaraokeLineStyle.floatingLyrics(
            fontSize: 26, weight: .semibold, characterSpacing: 0, lineSpacing: 3, isBackground: false, alignment: .left
        )
        precondition(karaokeStyle.alignment == .left && f1.topPadding >= karaokeStyle.shadowPadding
                     && f1.bottomPadding >= karaokeStyle.shadowPadding)

        // 不同 fontWeight 与 shadowStyle 在布局策略下安全留白不裁切且 CacheKey 正确隔离。
        var appearanceMetrics = metrics(width: 420, height: 118, mode: .compactMultiLine)
        appearanceMetrics.fontWeight = .medium
        appearanceMetrics.shadowStyle = .none
        let mediumNoneLayout = FloatingLyricsLayoutPolicy.resolve(
            lines: [longMain, parenEcho], metrics: appearanceMetrics
        )
        appearanceMetrics.fontWeight = .heavy
        appearanceMetrics.shadowStyle = .strong
        let heavyStrongLayout = FloatingLyricsLayoutPolicy.resolve(
            lines: [longMain, parenEcho], metrics: appearanceMetrics
        )
        let heavyStrongStyle = KaraokeLineStyle.floatingLyrics(
            fontSize: 26 * heavyStrongLayout.contentScale,
            weight: FloatingLyricsFontWeight.heavy.primaryNSWeight,
            characterSpacing: 0, lineSpacing: 3, isBackground: false,
            shadows: FloatingLyricsShadowStyle.strong.karaokeShadows
        )
        precondition(heavyStrongLayout.topPadding >= heavyStrongStyle.shadowPadding
                     && heavyStrongLayout.bottomPadding >= heavyStrongStyle.shadowPadding,
                     "特粗+浓郁阴影下留白必须完整容纳 shadowPadding 不裁切")
        precondition(heavyStrongLayout.contentScale <= mediumNoneLayout.contentScale + 0.0001,
                     "CacheKey 须隔离 fontWeight/shadowStyle，特粗+浓郁阴影不得复用纤细+无阴影缓存")
        var paddingShadowMetrics = metrics(width: 600, height: 120, mode: .cornerCompanion)
        paddingShadowMetrics.originalFontSize = 18
        paddingShadowMetrics.shadowStyle = .none
        let noShadowResolved = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain], metrics: paddingShadowMetrics)
        paddingShadowMetrics.shadowStyle = .strong
        let strongShadowResolved = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain], metrics: paddingShadowMetrics)
        precondition(strongShadowResolved.bottomPadding >= noShadowResolved.bottomPadding,
                     "切换 shadowStyle 后布局留白应实时响应且不被旧缓存污染")

        var cacheMetrics = metrics(width: 600.4, height: 180.6, mode: .fixedSplit)
        let resolvedFrac = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain, parenEcho], metrics: cacheMetrics)
        guard case let .fixedSplit(fracL, fracR, fracGap) = resolvedFrac.arrangement else {
            preconditionFailure("小数宽度 fixedSplit 应正常分栏")
        }
        precondition(fracL + fracR + fracGap <= floor(cacheMetrics.availableSize.width) - cacheMetrics.horizontalPadding * 2 + 0.01,
                     "floor 量化后的列宽之和绝不得超过容器可用宽度")
        cacheMetrics.horizontalPadding = 40
        let resolvedPad = FloatingLyricsLayoutPolicy.resolve(lines: [shortMain, parenEcho], metrics: cacheMetrics)
        guard case let .fixedSplit(padL, padR, padGap) = resolvedPad.arrangement else { preconditionFailure("修改 padding 应正常分栏") }
        precondition(padL + padR + padGap < fracL + fracR + fracGap - 20, "CacheKey 必须区分 horizontalPadding")

        var spacingMetrics = metrics(width: 600, height: 260, mode: .cornerCompanion)
        spacingMetrics.defaultGroupSpacing = 20
        precondition(FloatingLyricsLayoutPolicy.resolve(lines: [sameStart1, sameStart2], metrics: spacingMetrics).groupSpacing == 20,
                     "CacheKey 必须区分 defaultGroupSpacing")

        let frame1Line = FloatingLyricsPresentation.Line(
            id: longMain.id, startMs: longMain.startMs, text: longMain.text, translation: longMain.translation,
            wordProgresses: [LyricsWordProgress(utf16Location: 0, utf16Length: 4,
                                                effectiveStartMs: 10_000, effectiveEndMs: 10_500, progress: 0.2)],
            visualPositionMs: 10_100, hasWordSpans: true, isBackground: false
        )
        let frame2Line = FloatingLyricsPresentation.Line(
            id: longMain.id, startMs: longMain.startMs, text: longMain.text, translation: longMain.translation,
            wordProgresses: [LyricsWordProgress(utf16Location: 0, utf16Length: 4,
                                                effectiveStartMs: 10_000, effectiveEndMs: 10_500, progress: 0.9)],
            visualPositionMs: 10_450, hasWordSpans: true, isBackground: false
        )
        let r1 = FloatingLyricsLayoutPolicy.resolve(lines: [frame1Line], metrics: metrics(height: 180))
        let r2 = FloatingLyricsLayoutPolicy.resolve(lines: [frame2Line], metrics: metrics(height: 180))
        precondition(r1.mainLines[0].line.visualPositionMs == 10_100
                     && r2.mainLines[0].line.visualPositionMs == 10_450
                     && r2.mainLines[0].line.wordProgresses?.first?.progress == 0.9,
                     "命中排版缓存不得冻结逐帧 wordProgresses 与 visualPositionMs")
        print("PASS 零闪烁四帧时序粘性、嵌套/接棒/独立括号句、固定双槽、四档模式、工具条避让与动态帧穿透")
    }

    @MainActor private static func checkSlotStickinessEdgeCases() {
        let mainA = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 10_000, endMs: 16_000, text: "First staggered verse along the stream"
        )
        let mainB = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 14_000, endMs: 18_000, text: "Second staggered verse across the hill"
        )
        let echoA = FloatingLyricsPresentation.Line(
            id: UUID(), startMs: 12_000, endMs: 17_500, text: "(soft stream echo)"
        )

        // 1. 外部回跳/前跳/身份切换/显式 seek 触发 FloatingLyricsSlotMemory 复位 + 回跳不误踢 MainA 进角落
        let mem = FloatingLyricsSlotMemory()
        _ = mem.step(lines: [mainA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 10_500)
        let overlapped = mem.step(lines: [mainA, echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 12_500)
        precondition(overlapped.cornerLineId == echoA.id)
        let afterBackJump = mem.step(lines: [echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 11_000)
        precondition(afterBackJump.mainLineIds == [echoA.id] && afterBackJump.cornerLineId == nil,
                     "外部反向跳变（< prev - 500ms）应同步复位槽位记忆")

        mem.reset()
        _ = mem.step(lines: [mainA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 10_500)
        _ = mem.step(lines: [mainA, echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 12_500)
        let afterFwdJump = mem.step(lines: [echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 17_000)
        precondition(afterFwdJump.mainLineIds == [echoA.id] && afterFwdJump.cornerLineId == nil,
                     "外部前向大跳变（> prev + 4000ms）应同步复位槽位记忆")

        mem.reset()
        _ = mem.step(lines: [mainA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 10_500)
        _ = mem.step(lines: [mainA, echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 12_500)
        let afterIdentityChange = mem.step(lines: [echoA], mode: .cornerCompanion, identity: "t1:2", playbackMs: 12_800)
        precondition(afterIdentityChange.mainLineIds == [echoA.id] && afterIdentityChange.cornerLineId == nil,
                     "曲目或文档 revision 身份变化应同步复位槽位记忆")

        mem.reset()
        _ = mem.step(lines: [mainA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 10_500)
        _ = mem.step(lines: [mainA, echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 12_500)
        let afterSeeking = mem.step(lines: [echoA], mode: .cornerCompanion, identity: "t1:1", playbackMs: 12_800, isSeeking: true)
        precondition(afterSeeking.mainLineIds == [echoA.id] && afterSeeking.cornerLineId == nil,
                     "显式 isSeeking 应同步复位槽位记忆")

        let priorMainB = FloatingLyricsSlotState(
            activeLineIds: [mainB.id], mainLineIds: [mainB.id], cornerLineId: nil, mode: .cornerCompanion
        )
        let rewindOverlap = FloatingLyricsLayoutPolicy.stepSlotState(
            previous: priorMainB, lines: [mainA, mainB], mode: .cornerCompanion
        )
        precondition(rewindOverlap.mainLineIds == [mainB.id] && rewindOverlap.cornerLineId == nil,
                     "priorMainIds={MainB} 回跳重叠时绝不得把更早起唱的 MainA 误判为嵌套踢进角落")

        // 2. 连续切句（priorMainIds 非空）同帧入场 OuterMain + NestedInsert
        let prevMain = FloatingLyricsPresentation.Line(id: UUID(), startMs: 4_000, endMs: 9_800, text: "Previous harbor line")
        let outerMain = FloatingLyricsPresentation.Line(id: UUID(), startMs: 10_000, endMs: 16_000, text: "Outer melody line")
        let earlyInsert = FloatingLyricsPresentation.Line(id: UUID(), startMs: 10_150, endMs: 13_000, text: "Quick inner chime")
        let prevState = FloatingLyricsLayoutPolicy.stepSlotState(previous: .empty, lines: [prevMain], mode: .cornerCompanion)
        let continuousNested = FloatingLyricsLayoutPolicy.stepSlotState(
            previous: prevState, lines: [outerMain, earlyInsert], mode: .cornerCompanion
        )
        precondition(continuousNested.mainLineIds == [outerMain.id] && continuousNested.cornerLineId == earlyInsert.id,
                     "连续切句同帧入场 OuterMain + NestedInsert 应识别包络并将插话路由进角落")

        // 3. 长独立括号句 retiredBgIds：被主句取代后既不闪进角落，也不在主句先结束时残尾复活
        let longSoloBg = FloatingLyricsPresentation.Line(id: UUID(), startMs: 10_000, endMs: 18_000, text: "(long valley wind)")
        let main1 = FloatingLyricsPresentation.Line(id: UUID(), startMs: 12_000, endMs: 16_000, text: "First valley melody")
        let main2 = FloatingLyricsPresentation.Line(id: UUID(), startMs: 14_000, endMs: 17_000, text: "Second valley melody")
        let bg1 = FloatingLyricsLayoutPolicy.stepSlotState(previous: .empty, lines: [longSoloBg], mode: .cornerCompanion)
        precondition(bg1.mainLineIds == [longSoloBg.id] && bg1.retiredBgIds.isEmpty)
        let bg2 = FloatingLyricsLayoutPolicy.stepSlotState(previous: bg1, lines: [longSoloBg, main1], mode: .cornerCompanion)
        precondition(bg2.mainLineIds == [main1.id] && bg2.cornerLineId == nil && bg2.retiredBgIds == [longSoloBg.id],
                     "被主句取代的独立括号句应登记入 retiredBgIds")
        let bg3Switch = FloatingLyricsLayoutPolicy.stepSlotState(previous: bg2, lines: [longSoloBg, main2], mode: .cornerCompanion)
        precondition(bg3Switch.mainLineIds == [main2.id] && bg3Switch.cornerLineId == nil && bg3Switch.retiredBgIds == [longSoloBg.id],
                     "切到 Main2 时已退场括号句绝不得闪进角落")
        let bg3Residue = FloatingLyricsLayoutPolicy.stepSlotState(previous: bg2, lines: [longSoloBg], mode: .cornerCompanion)
        precondition(bg3Residue.mainLineIds.isEmpty && bg3Residue.cornerLineId == nil && bg3Residue.retiredBgIds == [longSoloBg.id],
                     "Main1 先结束仅剩已退场括号句残尾时，不得复活回主舞台")

        // 4. OldMain 重叠同起双主句 Duet1/Duet2 整组保留 + 双主句中途嵌套插话不踢出 Duet1
        let oldMain = FloatingLyricsPresentation.Line(id: UUID(), startMs: 6_000, endMs: 11_000, text: "Closing verse before duet")
        let duet1 = FloatingLyricsPresentation.Line(id: UUID(), startMs: 10_000, endMs: 16_000, text: "First simultaneous duet")
        let duet2 = FloatingLyricsPresentation.Line(id: UUID(), startMs: 10_000, endMs: 16_000, text: "Second simultaneous duet")
        let duetInsert = FloatingLyricsPresentation.Line(id: UUID(), startMs: 12_000, endMs: 14_000, text: "Spoken duet aside")
        let d1 = FloatingLyricsLayoutPolicy.stepSlotState(previous: .empty, lines: [oldMain], mode: .cornerCompanion)
        let d2 = FloatingLyricsLayoutPolicy.stepSlotState(previous: d1, lines: [oldMain, duet1, duet2], mode: .cornerCompanion)
        precondition(d2.mainLineIds == [duet1.id, duet2.id] && d2.cornerLineId == nil,
                     "旧主句尾音重叠同起双主句时应整组保留 [Duet1, Duet2]")
        let d3 = FloatingLyricsLayoutPolicy.stepSlotState(previous: d2, lines: [duet1, duet2, duetInsert], mode: .cornerCompanion)
        precondition(d3.mainLineIds == [duet1.id, duet2.id] && d3.cornerLineId == duetInsert.id,
                     "同起双主句中途出现严格嵌套插话时应整组留在主舞台、插话进角落")

        // 5. measureSingleLineWidth 有界缓存一致性与淘汰安全
        let wA = FloatingLyricsLayoutPolicy.measureSingleLineWidth("(soft echo)", fontSize: 18, weight: .medium, characterSpacing: 0)
        let wB = FloatingLyricsLayoutPolicy.measureSingleLineWidth("(soft echo)", fontSize: 18, weight: .medium, characterSpacing: 0)
        let wWider = FloatingLyricsLayoutPolicy.measureSingleLineWidth("(soft echo)", fontSize: 22, weight: .medium, characterSpacing: 2)
        precondition(wA > 10 && wA == wB && wWider > wA, "单行自然宽缓存应命中一致并区分字号/字距")
        for idx in 0..<40 {
            _ = FloatingLyricsLayoutPolicy.measureSingleLineWidth("(echo \(idx))", fontSize: 18, weight: .medium, characterSpacing: 0)
        }
        print("PASS 槽位记忆外部跳变复位、连续切句包络、已退场括号句防复活、同起双主句整组保留与单行宽缓存")
    }

    @MainActor private static func checkDisplayTranslationFilter(store: GRDBLyricsStore) async throws {
        let identicalImported = LyricLine(
            startMs: 2_000,
            text: "(lantern breeze)",
            translations: ["zh-Hans": Translation(text: "（lantern breeze）", source: .imported)]
        )
        let identicalManual = LyricLine(
            startMs: 2_000,
            text: "quiet river",
            translations: ["zh-Hans": Translation(text: "quiet river", source: .manual)]
        )
        let normalImported = LyricLine(
            startMs: 2_000,
            text: "warm wind",
            translations: ["zh-Hans": Translation(text: "暖风轻拂", source: .imported)]
        )
        precondition(LyricsDisplayTranslationFilter.visibleTranslation(for: identicalImported, showsTranslations: true) == nil,
                     "与原文实质相同的导入译文应隐藏")
        precondition(LyricsDisplayTranslationFilter.visibleTranslation(for: identicalManual, showsTranslations: true)?.text == "quiet river",
                     "与原文相同的人工译文应保留")
        precondition(LyricsDisplayTranslationFilter.visibleTranslation(for: normalImported, showsTranslations: true)?.text == "暖风轻拂",
                     "正常导入译文应保留")
        precondition(LyricsDisplayTranslationFilter.visibleTranslation(for: normalImported, showsTranslations: false) == nil,
                     "关闭译文时应隐藏全部译文")

        let doc = LyricDocument(sourceLanguage: "en", lines: [identicalImported, identicalManual, normalImported])
        let trackKey = SongBinding.trackKey(persistentID: "A000000000000099")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A000000000000099", lyricDocumentId: doc.id))

        let panel = LyricsPanelModel(store: store)
        let coordinator = PlaybackLyricsCoordinator(onDisplayChange: { _ in })
        let snapshot = PlaybackSnapshot(
            trackEpoch: 11, title: "原创过滤测试", positionMs: 2_200, durationMs: 20_000,
            status: .playing, seq: 1, sessionEpoch: 1, trackRef: trackKey
        )
        coordinator.update(snapshot: snapshot)
        panel.attach(coordinator: coordinator)
        await panel.refresh(trackKey: trackKey, trackEpoch: snapshot.trackEpoch)
        guard case let .current(lines) = FloatingLyricsPresentation.resolve(
            snapshot: snapshot, panel: panel, display: coordinator.currentDisplay(), showsTranslations: true
        ) else {
            preconditionFailure("译文过滤检查应解析出三行当前歌词")
        }
        precondition(lines.count == 3 && lines[0].startMs == 2_000)
        precondition(lines[0].translation == nil, "浮窗投影应隐藏与原文相同的导入译文")
        precondition(lines[1].translation == "quiet river", "浮窗投影应保留人工译文")
        precondition(lines[2].translation == "暖风轻拂", "浮窗投影应保留正常导入译文")

        let layout = LyricsTextLayout()
        layout.rebuild(document: doc, typography: LyricsTypography(lineSize: 26, pronunciationSize: 16, translationSize: 15),
                       showTranslations: true)
        precondition(layout.rows.count == 3)
        precondition(layout.rows[0].translationRange == nil, "主歌词区排版应隐藏与原文相同的导入译文")
        precondition(layout.rows[1].translationRange != nil, "主歌词区排版应保留人工译文")
        precondition(layout.rows[2].translationRange != nil, "主歌词区排版应保留正常导入译文")

        // 携带纯空白导入译文的已打轴空行不得阻断背景和声紧贴间距（12pt）
        let parentMain = LyricLine(startMs: 1_000, text: "Lantern floats along the river")
        let blankWhitespaceTrans = LyricLine(
            startMs: 1_500, text: "",
            translations: ["zh-Hans": Translation(text: "   ", source: .imported)]
        )
        let attachedBg = LyricLine(startMs: 2_000, text: "(soft water echo)", isBackground: true, parentLineId: parentMain.id)
        let trailing = LyricsTextLayout.trailingGroupSpacing(
            at: 0, in: [parentMain, blankWhitespaceTrans, attachedBg],
            waitingSlotLineIds: [], syntheticSlotNextLineIds: [], showTranslations: true
        )
        precondition(trailing == LyricsTypography.backgroundAttachmentSpacing,
                     "纯空白导入译文的已打轴空行不应阻断背景和声紧贴间距")
        print("PASS 展示层冗余导入译文过滤（浮窗投影、主歌词排版与背景和声紧贴间距一致）")
    }

    @MainActor private static func findKaraokeViews(_ view: NSView?) -> [KaraokeLineNSView] {
        guard let view else { return [] }
        var found: [KaraokeLineNSView] = []
        if let karaoke = view as? KaraokeLineNSView { found.append(karaoke) }
        for child in view.subviews { found.append(contentsOf: findKaraokeViews(child)) }
        return found
    }

    @MainActor private static func checkCornerCompanionKaraokeAndLockedBackdrop(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        let suite = "ShinApple.FloatingCheck.CornerCompanion.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suite)!
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(FloatingLyricsOverlapMode.cornerCompanion.rawValue,
                             forKey: FloatingLyricsSettings.overlapModePreferenceKey)
        isolatedDefaults.set(true, forKey: FloatingLyricsSettings.karaokeHighlightEnabledKey)
        isolatedDefaults.set(0.0, forKey: FloatingLyricsSettings.backdropOpacityPreferenceKey)

        let mainLine = LyricLine(
            startMs: 1_000, text: "Lantern glow", endMs: 4_200,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 1_000, endMs: 2_600),
                LyricWordSpan(utf16Location: 8, utf16Length: 4, startMs: 2_600, endMs: 4_100)
            ]
        )
        let echoLine = LyricLine(
            startMs: 3_000, text: "(soft echo)", endMs: 5_500,
            wordSpans: [
                LyricWordSpan(utf16Location: 1, utf16Length: 4, startMs: 3_000, endMs: 4_200),
                LyricWordSpan(utf16Location: 6, utf16Length: 4, startMs: 4_200, endMs: 5_400)
            ]
        )
        let doc = LyricDocument(sourceLanguage: "en", lines: [mainLine, echoLine])
        let trackKey = SongBinding.trackKey(persistentID: "A000000000000098")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A000000000000098", lyricDocumentId: doc.id))

        let soloSnap = PlaybackSnapshot(
            trackEpoch: 21, title: "原创角落伴唱", positionMs: 2_000, durationMs: 15_000,
            status: .paused, seq: 1, sessionEpoch: 1, trackRef: trackKey
        )
        let player = FloatingCheckController(soloSnap)
        let model = AppModel(isMock: true, controller: player, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "角落伴唱检查库", directory: directory)
        })
        await model.start()
        try await eventually("角落伴唱文档应加载就绪") { model.lyricsPanel?.currentDocumentId == doc.id }

        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_280, height: 800)
        let controller = FloatingLyricsWindowController(defaults: isolatedDefaults, visibleFrames: { [visible] })
        defer {
            isolatedDefaults.set(0.0, forKey: FloatingLyricsSettings.backdropOpacityPreferenceKey)
            controller.close()
        }
        controller.show(model: model)
        guard let panel = controller.window else { preconditionFailure("角落伴唱检查缺少浮窗") }
        var frame = panel.frame
        frame.size = NSSize(width: 680, height: 180)
        panel.setFrame(frame, display: true)

        func contentRect(of view: KaraokeLineNSView) -> NSRect {
            let full = view.convert(view.bounds, to: nil)
            return full.insetBy(dx: view.shadowPadding, dy: view.shadowPadding)
        }

        // 阶段 1（2_000ms）：仅主句激活，记录主句在窗口坐标系下的水平中心 midX
        var soloViews: [KaraokeLineNSView] = []
        try await eventually("单主句应挂载一个有效 KaraokeLineNSView") {
            panel.contentView?.layoutSubtreeIfNeeded()
            soloViews = findKaraokeViews(panel.contentView)
            return soloViews.count == 1 && soloViews[0].bounds.width > 10 && soloViews[0].bounds.height > 10
        }
        let soloMidX = contentRect(of: soloViews[0]).midX

        // 阶段 2（3_500ms）：主句与括号伴唱重叠 -> 双 KaraokeLineNSView，主句零位移，胶囊紧凑不撑满 maxWidth 且不遮挡主句下缘
        player.publish(PlaybackSnapshot(
            trackEpoch: 21, title: "原创角落伴唱", positionMs: 3_500, durationMs: 15_000,
            status: .paused, seq: 2, sessionEpoch: 1, trackRef: trackKey
        ))
        var mountedViews: [KaraokeLineNSView] = []
        try await eventually("角落伴唱重叠应挂载两个有效非零尺寸的 KaraokeLineNSView") {
            panel.contentView?.layoutSubtreeIfNeeded()
            mountedViews = findKaraokeViews(panel.contentView)
            return mountedViews.count == 2
                && mountedViews.allSatisfy { $0.bounds.width > 10 && $0.bounds.height > 10 }
        }
        let viewBoxes = mountedViews.map { (view: $0, content: contentRect(of: $0)) }.sorted { $0.content.minY > $1.content.minY }
        let mainBox = viewBoxes[0].content
        let cornerBox = viewBoxes[1].content
        let stage2CornerMidX = cornerBox.midX
        precondition(abs(mainBox.midX - soloMidX) < 1.0,
                     "角落伴唱淡入前后主句水平中心必须保持零位移（before=\(soloMidX), after=\(mainBox.midX)）")
        precondition(cornerBox.midX > mainBox.midX && cornerBox.maxY < mainBox.minY,
                     "伴唱胶囊应位于右下角且顶边低于主句下缘")
        precondition(!mainBox.intersects(cornerBox), "主句与右下角伴唱内容区不得发生重叠")

        // 实测渲染位图验证紧凑胶囊真实像素宽远小于 maxWidth（杜绝 360pt 撑满黑框回归）
        guard let contentView = panel.contentView else { preconditionFailure("缺少浮窗内容视图") }
        let maxOverlayWidth = min(panel.frame.width * 0.48, 360)
        var measuredCapsuleWidth: Double = 0
        var measuredLeftOuterAlpha: Double = 1
        try await eventually("角落伴唱胶囊应完成淡入且保持紧凑包裹文本宽度") {
            contentView.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            contentView.displayIfNeeded()
            guard let bitmap = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else { return false }
            bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
            contentView.cacheDisplay(in: contentView.bounds, to: bitmap)
            let scaleX = Double(bitmap.pixelsWide) / Double(contentView.bounds.width)
            let scaleY = Double(bitmap.pixelsHigh) / Double(contentView.bounds.height)
            let rowY = min(bitmap.pixelsHigh - 1, max(0, Int(round((Double(panel.frame.height) - Double(cornerBox.midY)) * scaleY))))
            let innerProbeX = min(bitmap.pixelsWide - 1, max(0, Int(round((Double(cornerBox.minX) - 6) * scaleX))))
            let innerAlpha = Double(bitmap.colorAt(x: innerProbeX, y: rowY)?.alphaComponent ?? 0)
            guard innerAlpha >= 0.35 else { return false }
            let leftSearchStart = max(0, Int(round((Double(panel.frame.width) - 18 - Double(maxOverlayWidth)) * scaleX)))
            let rightSearchEnd = min(bitmap.pixelsWide - 1, Int(round((Double(panel.frame.width) - 14) * scaleX)))
            var firstDarkX: Int?
            var lastDarkX: Int?
            for px in leftSearchStart...rightSearchEnd {
                if Double(bitmap.colorAt(x: px, y: rowY)?.alphaComponent ?? 0) >= 0.32 {
                    if firstDarkX == nil { firstDarkX = px }
                    lastDarkX = px
                }
            }
            guard let firstX = firstDarkX, let lastX = lastDarkX else { return false }
            measuredCapsuleWidth = Double(lastX - firstX + 1) / scaleX
            let outerProbeX = max(0, Int(round((Double(panel.frame.width) - 18 - 220) * scaleX)))
            measuredLeftOuterAlpha = Double(bitmap.colorAt(x: outerProbeX, y: rowY)?.alphaComponent ?? 0)
            return true
        }
        precondition(measuredCapsuleWidth > Double(cornerBox.width) + 12
                     && measuredCapsuleWidth < Double(maxOverlayWidth) - 80,
                     "角落胶囊实测宽度（\(measuredCapsuleWidth)pt）应紧凑贴合文本且远小于上限 \(maxOverlayWidth)pt")
        precondition(measuredLeftOuterAlpha < 0.25,
                     "胶囊左侧空白区不得被拉宽的黑底占满（alpha=\(measuredLeftOuterAlpha)）")

        // 阶段 3（4_600ms）：主句结束后仅剩 echoLine -> 必须粘性留在右下角原位唱完，绝不弹回正中 soloMidX
        player.publish(PlaybackSnapshot(
            trackEpoch: 21, title: "原创角落伴唱", positionMs: 4_600, durationMs: 15_000,
            status: .paused, seq: 3, sessionEpoch: 1, trackRef: trackKey
        ))
        var tailViews: [KaraokeLineNSView] = []
        try await eventually("主句结束后应仅剩伴唱 KaraokeLineNSView 留在角落") {
            panel.contentView?.layoutSubtreeIfNeeded()
            tailViews = findKaraokeViews(panel.contentView)
            return tailViews.count == 1 && tailViews[0].bounds.width > 10 && tailViews[0].bounds.height > 10
        }
        let stage3CornerMidX = contentRect(of: tailViews[0]).midX
        precondition(abs(stage3CornerMidX - stage2CornerMidX) < 2.0
                     && abs(stage3CornerMidX - soloMidX) > 40.0,
                     "主句结束后伴唱必须留在右下角原位（stage2=\(stage2CornerMidX), stage3=\(stage3CornerMidX), solo=\(soloMidX)）")

        // 阶段 4：开启暗色底衬 35% 并锁定浮窗，确认仍整窗鼠标穿透且底层窗口背景透明
        isolatedDefaults.set(0.35, forKey: FloatingLyricsSettings.backdropOpacityPreferenceKey)
        controller.setLocked(true)
        precondition(controller.isLocked && panel.ignoresMouseEvents && panel.backgroundColor.alphaComponent == 0,
                     "非零底衬锁态仍须保持整窗 ignoresMouseEvents 与透明 NSWindow 底色")
        try await eventually("非零底衬锁态仍应保持 WindowServer 鼠标穿透") {
            let midPoint = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            return NSWindow.windowNumber(at: midPoint, belowWindowWithWindowNumber: 0) != panel.windowNumber
        }
        isolatedDefaults.set(0.0, forKey: FloatingLyricsSettings.backdropOpacityPreferenceKey)
        print("PASS 真实浮窗角落伴唱主句零位移、紧凑胶囊实测无撑满、主句结束后粘性留角与非零底衬锁态穿透")
    }

    @MainActor private static func checkDualWindowSyncAndBoundaryWake(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        try await checkShortGapDualWindowParity(store: store, directory: directory)
        checkSharedCursorGuardMultiDriverLifecycle()
        try await checkActiveKaraokeFloatingCloseCleanup(store: store, directory: directory)
        try await checkPlainLRCSyncDriverAndRealFloatingWake(store: store, directory: directory)
        print("PASS 双窗同步回归：<3s 短间隙同步切句、共享平滑时钟多驱动零相位差与关闭/停帧复位、普通 LRC 插值精确边界切行及主窗隔离")
    }

    @MainActor private static func checkAudioOutputLatencyCompensation(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        let ttml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body>
            <div>
              <p begin="00:01.000" end="00:03.200"><span begin="00:01.000" end="00:01.600">Paper</span> <span begin="00:01.600" end="00:02.400">lantern</span> <span begin="00:02.400" end="00:03.200">glows</span></p>
              <p begin="00:04.000" end="00:06.400"><span begin="00:04.000" end="00:04.800">River</span> <span begin="00:04.800" end="00:05.600">morning</span> <span begin="00:05.600" end="00:06.400">chime</span></p>
            </div>
          </body>
        </tt>
        """
        let doc = try LyricsParser.parse(Data(ttml.utf8), filename: "original-latency.ttml").document
        precondition(doc.lines.count == 2, "原创 TTML 回归夹具应解析出 2 句逐字歌词")
        let line1 = doc.lines[0]
        let line2 = doc.lines[1]
        precondition(line1.wordSpans?.first?.startMs == 1_000 && line2.wordSpans?.first?.startMs == 4_000,
                     "原创 TTML 逐字起点应分别为 1_000ms 与 4_000ms")

        let trackKey = SongBinding.trackKey(persistentID: "A00000000000009D")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A00000000000009D", lyricDocumentId: doc.id))

        let latencyProvider = MutableOutputLatencyProvider(445)
        let t0 = AppModel.monotonicNowMs()
        let initialSnap = PlaybackSnapshot(
            trackEpoch: 61, title: "原创音频输出延迟补偿", positionMs: 0, durationMs: 20_000,
            status: .playing, seq: 1, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: t0
        )
        let player = FloatingCheckController(initialSnap)
        player.setSeekHandler { [weak player] targetMs in
            guard let player else { return }
            var next = player.snapshot()
            next.positionMs = targetMs
            next.seq += 1
            next.sampledAtMonotonicMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
            player.publish(next)
        }
        let model = AppModel(
            isMock: true, controller: player, searchService: nil,
            makeLyricsDatabase: {
                LyricsDatabase.Database(store: store, locationDescription: "输出延迟补偿检查库", directory: directory)
            },
            audioOutputLatencyProvider: latencyProvider
        )
        await model.start()
        try await eventually("输出延迟回归文档应加载就绪") { model.lyricsPanel?.currentDocumentId == doc.id }
        guard let panel = model.lyricsPanel, let coordinator = model.lyricsCoordinator else {
            preconditionFailure("输出延迟回归缺少面板或协调器")
        }

        let clockProbe = FloatingClockProbe(t0)
        let driver = FloatingLyricsSyncDriver(
            monotonicNowMs: { clockProbe.nowMs },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        defer { driver.reset(); panel.karaokeCursorGuard.reset() }
        let floatingDriverId = UUID()

        // 1. 注入 445ms 延迟：raw=1_200ms（听感 755ms < 首词 1_000ms），双窗均不得提前扫亮
        let t1200 = AppModel.monotonicNowMs()
        clockProbe.nowMs = t1200
        player.publish(PlaybackSnapshot(
            trackEpoch: 61, title: "原创音频输出延迟补偿", positionMs: 1_200, durationMs: 20_000,
            status: .playing, seq: 2, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: t1200
        ))
        try await eventually("1_200ms 快照应同步至模型") { model.snapshot.seq == 2 }
        precondition(model.snapshot.positionMs == 1_200, "原始快照位置必须保持 Music.app 权威时间 1_200ms")
        precondition(model.lyricsSynchronizedSnapshot(for: model.snapshot).positionMs == 755,
                     "歌词同步快照应按 445ms 补偿为 755ms")
        let est1200 = model.lyricsEstimatedPositionMs(nowMonotonicMs: t1200)
        precondition(est1200 == PlaybackEstimate(positionMs: 755, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 0))
        panel.refreshLivePresentation()
        precondition(panel.effectiveCurrentLineIds.isEmpty, "听感 755ms 尚未抵达首句 1_000ms，主面板不得提前亮句")
        precondition(coordinator.wordProgresses(forLineId: line1.id, atPlaybackMs: 755)?.allSatisfy { $0.progress == 0 } == true)
        let floatFrame1200 = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: est1200, preciseNowMs: Double(t1200), showsTranslations: true,
                showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                isScreenSleeping: false, isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        if case .current = floatFrame1200.presentation {
            preconditionFailure("听感 755ms 尚未抵达首句 1_000ms，悬浮窗不得提前展示或扫亮首句")
        }
        precondition(floatFrame1200.playbackMs == 755)

        // 推进至 raw=1_550ms（听感 1_105ms）：沿 60Hz 帧连续推进，双窗按 1_105ms 同步扫词
        for stepOffset: Int64 in stride(from: 16, to: 350, by: 16) {
            let stepNow = t1200 + stepOffset
            let stepEst = model.lyricsEstimatedPositionMs(nowMonotonicMs: stepNow)
            _ = driver.resolveFrame(
                FloatingLyricsSyncDriver.FrameInput(
                    snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                    rawEstimate: stepEst, preciseNowMs: Double(stepNow), showsTranslations: true,
                    showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                    isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
                ),
                driverId: floatingDriverId
            )
        }
        let t1550 = t1200 + 350
        clockProbe.nowMs = t1550
        player.publish(PlaybackSnapshot(
            trackEpoch: 61, title: "原创音频输出延迟补偿", positionMs: 1_550, durationMs: 20_000,
            status: .playing, seq: 3, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: t1550
        ))
        try await eventually("1_550ms 快照应同步至模型") { model.snapshot.seq == 3 }
        let est1550 = model.lyricsEstimatedPositionMs(nowMonotonicMs: t1550)
        precondition(est1550 == PlaybackEstimate(positionMs: 1_105, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 0))
        panel.refreshLivePresentation()
        precondition(panel.effectiveCurrentLineIds == [line1.id], "听感 1_105ms 时主面板应激活首句")
        let mainWord1105 = coordinator.wordProgresses(forLineId: line1.id, atPlaybackMs: 1_105)?.first?.progress ?? -1
        precondition(abs(mainWord1105 - (105.0 / 600.0)) < 0.001, "主面板首词进度应对应 1_105ms")
        let floatFrame1550 = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: est1550, preciseNowMs: Double(t1550), showsTranslations: true,
                showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .current(lines1550) = floatFrame1550.presentation,
              lines1550.map(\.id) == [line1.id],
              let floatWord1105 = lines1550[0].wordProgresses?.first?.progress else {
            preconditionFailure("听感 1_105ms 时悬浮窗应同步展示首句逐字进度")
        }
        precondition(abs(Int64(floatFrame1550.playbackMs ?? 0) - 1_105) <= 2
                     && abs(floatWord1105 - mainWord1105) < 0.01,
                     "听感 1_105ms 时双窗逐字扫词进度必须一致（main=\(mainWord1105), float=\(floatWord1105)）")

        // 2. 显式 seek 至第 2 句起点 4_000ms：在 445ms 缓冲等待期（raw=4_120ms, hold=325ms）稳锁 4_000ms 未唱态不回闪
        model.seek(toMs: 4_000)
        try await eventually("显式 seek 到 4_000ms 应完成确认") {
            model.pendingSeek == nil && model.snapshot.positionMs == 4_000
        }
        let tSeekHold = AppModel.monotonicNowMs()
        clockProbe.nowMs = tSeekHold
        let holdSeq = model.snapshot.seq + 1
        player.publish(PlaybackSnapshot(
            trackEpoch: 61, title: "原创音频输出延迟补偿", positionMs: 4_120, durationMs: 20_000,
            status: .playing, seq: holdSeq, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: tSeekHold
        ))
        try await eventually("4_120ms 缓冲等待快照应同步至模型") { model.snapshot.seq == holdSeq }
        let estHold0 = model.lyricsEstimatedPositionMs(nowMonotonicMs: tSeekHold)
        precondition(estHold0 == PlaybackEstimate(positionMs: 4_000, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 325),
                     "seek 后 4_120ms 应锁定 4_000ms 且 outputLatencyHoldMs == 325")
        panel.refreshLivePresentation()
        precondition(panel.effectiveCurrentLineIds == [line2.id], "缓冲等待期内主面板应稳定锚定第 2 句，绝不回闪第 1 句")

        for offsetMs: Int64 in [0, 16, 120, 324] {
            let sampleNow = tSeekHold + offsetMs
            let estHold = model.lyricsEstimatedPositionMs(nowMonotonicMs: sampleNow)
            precondition(estHold.positionMs == 4_000 && estHold.outputLatencyHoldMs == 325 - offsetMs,
                         "缓冲等待期倒计数应精确递减（offset=\(offsetMs), hold=\(estHold.outputLatencyHoldMs)）")
            let holdFrame = driver.resolveFrame(
                FloatingLyricsSyncDriver.FrameInput(
                    snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                    rawEstimate: estHold, preciseNowMs: Double(sampleNow), showsTranslations: true,
                    showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                    isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
                ),
                driverId: floatingDriverId
            )
            guard case let .current(holdLines) = holdFrame.presentation,
                  holdLines.map(\.id) == [line2.id] else {
                preconditionFailure("缓冲等待期内悬浮窗必须稳定锚定第 2 句且不回闪上一句")
            }
            precondition(holdFrame.playbackMs == 4_000
                         && holdLines[0].visualPositionMs == 4_000.0
                         && holdLines[0].wordProgresses?.first?.progress == 0.0,
                         "缓冲等待期内 KaraokeSmoothClock 必须稳锁 4_000ms 未唱态不提前起扫")
        }

        // 越过 4_445ms 推进至 raw=4_600ms（听感 4_155ms）：按 4_155ms 准时扫词
        let tAfterHold = tSeekHold + 480
        clockProbe.nowMs = tAfterHold
        let afterHoldSeq = model.snapshot.seq + 1
        player.publish(PlaybackSnapshot(
            trackEpoch: 61, title: "原创音频输出延迟补偿", positionMs: 4_600, durationMs: 20_000,
            status: .playing, seq: afterHoldSeq, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: tAfterHold
        ))
        try await eventually("4_600ms 快照应同步至模型") { model.snapshot.seq == afterHoldSeq }
        let est4600 = model.lyricsEstimatedPositionMs(nowMonotonicMs: tAfterHold)
        precondition(est4600 == PlaybackEstimate(positionMs: 4_155, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 0),
                     "越过缓冲等待后 raw=4_600ms 应精确补偿为 4_155ms")
        panel.refreshLivePresentation()
        precondition(panel.effectiveCurrentLineIds == [line2.id])
        // 模拟 60Hz 帧跨过缓冲等待终点（325ms）推进到 480ms，确认平滑时钟无缝起步并在 4_155ms 扫词
        for stepOffset: Int64 in stride(from: 325, through: 480, by: 16) {
            let stepNow = tSeekHold + stepOffset
            let stepEst = PlaybackEstimate(
                positionMs: 4_000 + (stepOffset - 325), isExtrapolated: true, isStale: false, outputLatencyHoldMs: 0
            )
            _ = driver.resolveFrame(
                FloatingLyricsSyncDriver.FrameInput(
                    snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                    rawEstimate: stepEst, preciseNowMs: Double(stepNow), showsTranslations: true,
                    showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                    isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
                ),
                driverId: floatingDriverId
            )
        }
        let floatFrame4600 = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: est4600, preciseNowMs: Double(tAfterHold), showsTranslations: true,
                showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .current(lines4600) = floatFrame4600.presentation,
              lines4600.map(\.id) == [line2.id],
              let floatWord4155 = lines4600[0].wordProgresses?.first?.progress else {
            preconditionFailure("越过缓冲等待后悬浮窗应按 4_155ms 准时扫词")
        }
        let mainWord4155 = coordinator.wordProgresses(forLineId: line2.id, atPlaybackMs: 4_155)?.first?.progress ?? -1
        precondition(abs(Int64(floatFrame4600.playbackMs ?? 0) - 4_155) <= 2
                     && abs(floatWord4155 - mainWord4155) < 0.01,
                     "越过 4_445ms 后双窗应按 4_155ms 同步扫词（main=\(mainWord4155), float=\(floatWord4155)）")

        // 3. 运行期延迟从 445ms 切换至 17ms 并通知宿主：双窗即时重对齐至 4_583ms
        latencyProvider.setLatencyMs(17)
        model.handleAudioOutputLatencyChanged()
        precondition(model.currentAudioOutputLatencyMs == 17
                     && model.rawSnapshotDescription.contains("outputLatency=17ms"),
                     "运行期切换输出设备延迟后应实时反映在模型与调试快照中")
        precondition(model.lyricsSynchronizedSnapshot(for: model.snapshot).positionMs == 4_583)
        let estSwitched = model.lyricsEstimatedPositionMs(nowMonotonicMs: tAfterHold)
        precondition(estSwitched == PlaybackEstimate(positionMs: 4_583, isExtrapolated: false, isStale: false, outputLatencyHoldMs: 0))
        let floatFrameSwitched = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: model.snapshot, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: estSwitched, preciseNowMs: Double(tAfterHold + 16), showsTranslations: true,
                showsPronunciations: true, karaokeHighlightEnabled: true, reduceMotion: false,
                isScreenSleeping: false, isAnimatingTimeline: true, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .current(switchedLines) = floatFrameSwitched.presentation,
              switchedLines.map(\.id) == [line2.id],
              let switchedWord = switchedLines[0].wordProgresses?.first?.progress else {
            preconditionFailure("延迟切至 17ms 后悬浮窗应即时重对齐至 4_583ms")
        }
        let mainWord4583 = coordinator.wordProgresses(forLineId: line2.id, atPlaybackMs: 4_583)?.first?.progress ?? -1
        precondition(floatFrameSwitched.playbackMs == 4_583 && abs(switchedWord - mainWord4583) < 0.001,
                     "延迟切换至 17ms 后双窗应即时对齐 4_583ms（main=\(mainWord4583), float=\(switchedWord)）")
        print("PASS 音频输出延迟补偿双窗回归：445ms 抑制抢跑、seek 缓冲等待稳锁不回闪与切至 17ms 即时重对齐")
    }

    @MainActor private static func checkShortGapDualWindowParity(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        let line1 = LyricLine(
            startMs: 1_000, text: "Lantern river", endMs: 4_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 1_000, endMs: 1_500),
                LyricWordSpan(utf16Location: 8, utf16Length: 5, startMs: 1_600, endMs: 2_200)
            ]
        )
        let line2 = LyricLine(
            startMs: 6_000, text: "Harbor morning", endMs: 9_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 6_000, endMs: 6_800),
                LyricWordSpan(utf16Location: 7, utf16Length: 7, startMs: 6_900, endMs: 7_600)
            ]
        )
        let line3 = LyricLine(
            startMs: 13_000, text: "Paper chime", endMs: 16_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 13_000, endMs: 13_600),
                LyricWordSpan(utf16Location: 6, utf16Length: 5, startMs: 13_700, endMs: 14_300)
            ]
        )
        let doc = LyricDocument(sourceLanguage: "en", lines: [line1, line2, line3])
        let trackKey = SongBinding.trackKey(persistentID: "A000000000000099")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A000000000000099", lyricDocumentId: doc.id))

        let snapAtGap = PlaybackSnapshot(
            trackEpoch: 31, title: "原创短换气双窗同步", positionMs: 4_200, durationMs: 20_000,
            status: .paused, seq: 1, sessionEpoch: 1, trackRef: trackKey
        )
        let player = FloatingCheckController(snapAtGap)
        let model = AppModel(isMock: true, controller: player, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "短换气同步检查库", directory: directory)
        })
        await model.start()
        try await eventually("短换气文档应加载就绪") { model.lyricsPanel?.currentDocumentId == doc.id }
        guard let panel = model.lyricsPanel, let coordinator = model.lyricsCoordinator else {
            preconditionFailure("短换气同步检查缺少面板或协调器")
        }

        // 1. 句尾 500ms 前瞻内（3_700ms，距离 4_000ms 切入短间隙 300ms）须保活高刷帧平滑跨边界
        precondition(
            FloatingKaraokeCursorGuard.needsWaveFrames(
                coordinator: coordinator, playbackMs: 3_700, visualPositionMs: 3_700, durationMs: 20_000
            ),
            "句尾 500ms 前瞻内即将跨入 <3s 短间隙切句时，needsWaveFrames 必须保持 true 不漏帧"
        )

        // 2. <3s 短换气间隙（4_200ms）：侧边与悬浮同步提前切到 line2（暂停与播放态一致）
        panel.refreshLivePresentation()
        precondition(panel.effectiveCurrentLineIds == [line2.id], "侧边在 <3s 短换气间隙应提前切出下一句")
        let clockProbe = FloatingClockProbe(10_000)
        let driver = FloatingLyricsSyncDriver(
            monotonicNowMs: { clockProbe.nowMs },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        defer { driver.reset(); panel.karaokeCursorGuard.reset() }
        let floatingDriverId = UUID()

        let pausedGapFrame = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: snapAtGap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 4_200, isExtrapolated: false, isStale: false),
                preciseNowMs: 10_000, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: true, reduceMotion: false, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .current(pausedLines) = pausedGapFrame.presentation,
              pausedLines.map(\.id) == [line2.id] else {
            preconditionFailure("暂停在 <3s 短换气间隙时悬浮歌词必须与侧边同步展示 line2")
        }

        let playingGapSnap = PlaybackSnapshot(
            trackEpoch: 31, title: "原创短换气双窗同步", positionMs: 4_200, durationMs: 20_000,
            status: .playing, seq: 2, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: 10_000
        )
        let playingGapFrame = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: playingGapSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 4_200, isExtrapolated: false, isStale: false),
                preciseNowMs: 10_000, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: true, reduceMotion: false, isScreenSleeping: false,
                isAnimatingTimeline: true, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .current(playingLines) = playingGapFrame.presentation,
              playingLines.map(\.id) == [line2.id] else {
            preconditionFailure("播放在 <3s 短换气间隙时悬浮歌词必须与侧边同步提前切出 line2")
        }
        precondition(
            !FloatingKaraokeCursorGuard.needsWaveFrames(
                coordinator: coordinator, playbackMs: 4_200, visualPositionMs: 4_200, durationMs: 20_000
            ),
            "切出短间隙下一句后若距起唱 >600ms，needsWaveFrames 应返回 false 进入静止等待"
        )
        precondition(panel.karaokeCursorGuard.activeDriverCount == 0
                     && panel.karaokeCursorGuard.lastValidVisualPositionMs == nil,
                     "悬浮进入短间隙停帧且侧边未驱动时，共享平滑时钟必须立即复位防后续 >100ms 滞后")
        precondition(driver.hasScheduledWake && driver.scheduledTargetPlaybackMs == 5_850,
                     "逐字模式短换气间隙应挂起提前 150ms（5_850ms）预唤醒定时器")

        // 验证 makeWakePlan 钳位与 150ms 预唤醒边界，以及进入 5_850ms 后恢复高刷帧驱动
        let (_, gapPresentation) = FloatingKaraokeCursorGuard.synchronizedDisplay(
            coordinator: coordinator, atPlaybackMs: 5_200, durationMs: 20_000
        )
        let preWakePlan = FloatingLyricsSyncDriver.makeWakePlan(
            presentation: gapPresentation, currentClockMs: 5_200, canPreWakeKaraoke: true
        )
        precondition(preWakePlan == FloatingLyricsSyncDriver.WakePlan(
            targetPlaybackMs: 5_850, waitMs: 650, isKaraokePreWake: true
        ), "逐字短换气唤醒计划应为 6_000 - 150 = 5_850ms（wait=650ms）")
        let nonKaraokePlan = FloatingLyricsSyncDriver.makeWakePlan(
            presentation: gapPresentation, currentClockMs: 5_200, canPreWakeKaraoke: false
        )
        precondition(nonKaraokePlan == FloatingLyricsSyncDriver.WakePlan(
            targetPlaybackMs: 6_000, waitMs: 800, isKaraokePreWake: false
        ), "关闭逐字时无需提前 150ms，直接按 nextTransitionMs=6_000ms 调度")
        precondition(
            FloatingKaraokeCursorGuard.needsWaveFrames(
                coordinator: coordinator, playbackMs: 5_850, visualPositionMs: 5_850, durationMs: 20_000
            ),
            "预唤醒抵达 5_850ms 后应立即满足 needsWaveFrames 启动逐字扫词"
        )

        // 3. >=3s 长间奏（10_500ms）仍正常展示等待态，不提前跳出 line3
        let interludeSnap = PlaybackSnapshot(
            trackEpoch: 31, title: "原创短换气双窗同步", positionMs: 10_500, durationMs: 20_000,
            status: .paused, seq: 3, sessionEpoch: 1, trackRef: trackKey
        )
        clockProbe.nowMs = 12_000
        let interludeFrame = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: interludeSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 10_500, isExtrapolated: false, isStale: false),
                preciseNowMs: 12_000, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: true, reduceMotion: false, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: floatingDriverId
        )
        guard case let .waiting(interval) = interludeFrame.presentation,
              interval.nextLineId == line3.id else {
            preconditionFailure(">=3s 长间奏应继续展示等待指示而非提前切出下一句")
        }
    }

    @MainActor private static func checkSharedCursorGuardMultiDriverLifecycle() {
        let sharedGuard = FloatingKaraokeCursorGuard()
        let sidebarId = UUID()
        let floatingId = UUID()
        let docId = UUID()
        let canonicalKey = SongBinding.trackKey(persistentID: "A00000000000009A")
        let ctx = KaraokeSmoothClock.Context(
            isPlaying: true, trackEpoch: 7, trackKey: canonicalKey, documentId: docId, userDelayMs: 100
        )

        // 1. 双窗同 Context 交替推进（模拟 60Hz 侧边 + 悬浮异相帧），含 +40ms 采样抖动仍零重置、零相位差
        sharedGuard.setDriverActive(sidebarId, active: true)
        sharedGuard.setDriverActive(floatingId, active: true)
        precondition(sharedGuard.activeDriverCount == 2)
        var interp = InterpolatedPlaybackClock()
        interp.apply(sample: PlaybackSample(positionMs: 10_000, sampledAtMonotonicMs: 0, isPlaying: true, trackEpoch: 7))

        var lastVisual = 0.0
        for stepIndex in 0..<40 {
            let now = Double(stepIndex) * 8.0
            let intNow = Int64(now)
            if stepIndex == 25 {
                interp.apply(sample: PlaybackSample(
                    positionMs: 10_240, sampledAtMonotonicMs: intNow, isPlaying: true, trackEpoch: 7
                ))
            }
            let estimate = interp.estimate(nowMonotonicMs: intNow)
            let visual = sharedGuard.step(estimate: estimate, preciseNowMonotonicMs: now, context: ctx)
            guard let visual else { preconditionFailure("共享时钟连续推进不得返回 nil") }
            if stepIndex > 0 {
                precondition(visual > lastVisual, "双窗交替推进必须严格单调，绝不因 Context 不一致反复重置")
                precondition(visual - lastVisual <= 8.0 * (1.0 + KaraokeSmoothClock.gentleMaxRateDelta) + 1e-6,
                             "双窗交替推进应平滑锁相而非重置跳变（Δ=\(visual - lastVisual)）")
            }
            lastVisual = visual
        }

        // 2. 单窗停帧（floating 停帧）不得误复位仍在驱动的 sidebar
        sharedGuard.setDriverActive(floatingId, active: false)
        precondition(sharedGuard.activeDriverCount == 1 && sharedGuard.lastValidVisualPositionMs == lastVisual,
                     "单窗停帧时另一窗仍在驱动，共享时钟绝不得被误复位")
        let nextSidebar = sharedGuard.step(
            estimate: interp.estimate(nowMonotonicMs: 320), preciseNowMonotonicMs: 320.0, context: ctx
        )
        guard let nextSidebar, nextSidebar > lastVisual, nextSidebar - lastVisual < 10.0 else {
            preconditionFailure("单窗停帧后另一窗应无缝续接平滑轨迹")
        }

        // 3. 短暂 isStale 冻结停帧：保留最后有效视觉位置防闪白
        sharedGuard.setDriverActive(sidebarId, active: false, allowStaleFreeze: true)
        precondition(sharedGuard.activeDriverCount == 0 && sharedGuard.lastValidVisualPositionMs == nextSidebar,
                     "短暂 isStale 冻结释放驱动不得清空 lastValidVisualPositionMs")
        let frozen = sharedGuard.step(
            estimate: PlaybackEstimate(positionMs: nil, isExtrapolated: false, isStale: true),
            preciseNowMonotonicMs: 350.0, context: ctx, allowStaleFreeze: true
        )
        precondition(frozen == nextSidebar, "短暂 isStale 应原位冻结在最后有效视觉位置")

        // 4. 双窗全部正常停帧后自动复位，200ms 后唤醒（>100ms 钳位窗口、<=260ms 归正阈值）零截断滞后
        sharedGuard.setDriverActive(sidebarId, active: false, allowStaleFreeze: false)
        precondition(sharedGuard.activeDriverCount == 0 && sharedGuard.lastValidVisualPositionMs == nil,
                     "全部驱动正常停帧后必须自动复位平滑时钟")
        let woken = sharedGuard.step(
            estimate: PlaybackEstimate(positionMs: 10_560, isExtrapolated: true, isStale: false),
            preciseNowMonotonicMs: 520.0, context: ctx
        )
        precondition(woken == 10_560.0, "停帧复位后 200ms 唤醒应瞬时锚定 10_560.0，零截断滞后（实际 \(String(describing: woken))）")

        // 5. LyricsScrollView 绑定共享 guard 后卸载（prepareForRemoval）不得泄漏 driverId
        let scrollView = LyricsScrollView()
        let dummyDoc = LyricDocument(lines: [
            LyricLine(startMs: 1_000, text: "Test line", endMs: 2_000,
                      wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 1_000, endMs: 2_000)])
        ])
        scrollView.configure(NativeLyricsScrollView(
            document: dummyDoc,
            typography: LyricsTypography.resolved(line: 30, translation: 15, width: 420),
            showTranslations: false, currentLineIds: [dummyDoc.lines[0].id], request: nil,
            followsPlayback: true, reduceMotion: false,
            onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in },
            interactionIdentity: "1:7:\(canonicalKey)", canonicalTrackKey: canonicalKey,
            trackEpoch: 7, karaokeHighlightEnabled: true, karaokeCursorGuard: sharedGuard,
            karaokePosition: { 1_200 }, karaokeIsPlaying: true
        ))
        sharedGuard.setDriverActive(scrollView.karaokeDriverId, active: true)
        precondition(sharedGuard.activeDriverCount == 1)
        scrollView.prepareForRemoval()
        precondition(sharedGuard.activeDriverCount == 0, "LyricsScrollView.prepareForRemoval 必须释放共享时钟驱动计数")

        // 6. FloatingLyricsSyncDriver 未走 onDisappear/reset 直接析构时，isolated deinit 必须兜底释放驱动并复位时钟
        do {
            var ephemeralDriver: FloatingLyricsSyncDriver? = FloatingLyricsSyncDriver()
            let ephemeralId = UUID()
            _ = sharedGuard.step(
                estimate: PlaybackEstimate(positionMs: 11_000, isExtrapolated: true, isStale: false),
                preciseNowMonotonicMs: 700.0, context: ctx
            )
            ephemeralDriver?.setCursorDriverActive(sharedGuard, driverId: ephemeralId, active: true)
            precondition(sharedGuard.activeDriverCount == 1 && sharedGuard.lastValidVisualPositionMs == 11_000.0)
            ephemeralDriver = nil
            precondition(sharedGuard.activeDriverCount == 0 && sharedGuard.lastValidVisualPositionMs == nil,
                         "FloatingLyricsSyncDriver.deinit 必须兜底注销活跃驱动并复位共享平滑时钟")
        }
    }

    @MainActor private static func checkActiveKaraokeFloatingCloseCleanup(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        let activeLine = LyricLine(
            startMs: 1_000, text: "Lantern river morning starlight", endMs: 8_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 7, startMs: 1_000, endMs: 2_600),
                LyricWordSpan(utf16Location: 8, utf16Length: 5, startMs: 2_600, endMs: 4_200),
                LyricWordSpan(utf16Location: 14, utf16Length: 7, startMs: 4_200, endMs: 6_000),
                LyricWordSpan(utf16Location: 22, utf16Length: 9, startMs: 6_000, endMs: 7_800)
            ]
        )
        let doc = LyricDocument(sourceLanguage: "en", lines: [activeLine])
        let trackKey = SongBinding.trackKey(persistentID: "A00000000000009C")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A00000000000009C", lyricDocumentId: doc.id))

        let playingSnap = PlaybackSnapshot(
            trackEpoch: 51, title: "原创逐字活跃态关闭清理", positionMs: 1_200, durationMs: 20_000,
            status: .playing, seq: 1, sessionEpoch: 1, trackRef: trackKey,
            sampledAtMonotonicMs: AppModel.monotonicNowMs()
        )
        let player = FloatingCheckController(playingSnap)
        let model = AppModel(isMock: true, controller: player, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "逐字活跃关闭检查库", directory: directory)
        })
        await model.start()
        try await eventually("逐字活跃关闭检查文档应加载就绪") { model.lyricsPanel?.currentDocumentId == doc.id }
        guard let panel = model.lyricsPanel, let coordinator = model.lyricsCoordinator else {
            preconditionFailure("逐字活跃关闭检查缺少面板或协调器")
        }

        // 顺带校验 shouldAnimate 在 estimate == .none 但 snapshot.positionMs 非空时与 resolveAnimatedKaraokePositions 兜底一致
        let fallbackProbe = FloatingLyricsSyncDriver()
        let shouldAnimWithFallback = fallbackProbe.shouldAnimate(FloatingLyricsSyncDriver.AnimationCheckInput(
            snapshot: playingSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
            estimate: .none, karaokeHighlightEnabled: true, reduceMotion: false,
            isScreenSleeping: false, clockReportedStale: false
        ))
        precondition(shouldAnimWithFallback, "estimate == .none 且 snapshot.positionMs 有效时 shouldAnimate 应使用同一兜底位置")

        let suite = "ShinApple.FloatingCheck.ActiveKaraokeClose.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suite)!
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(true, forKey: FloatingLyricsSettings.karaokeHighlightEnabledKey)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_280, height: 800)
        let controller = FloatingLyricsWindowController(defaults: isolatedDefaults, visibleFrames: { [visible] })
        defer { controller.close() }
        controller.show(model: model)

        // 刷新一条最新单调时钟 playing 快照确保未过期，等待浮窗真正进入逐字激活态
        player.publish(PlaybackSnapshot(
            trackEpoch: 51, title: "原创逐字活跃态关闭清理", positionMs: 1_400, durationMs: 20_000,
            status: .playing, seq: 2, sessionEpoch: 1, trackRef: trackKey,
            sampledAtMonotonicMs: AppModel.monotonicNowMs()
        ))
        try await eventually("逐字歌词播放激活态下共享平滑时钟应登记活跃悬浮驱动") {
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            return panel.karaokeCursorGuard.activeDriverCount >= 1
                && panel.karaokeCursorGuard.lastValidVisualPositionMs != nil
        }

        // 直接关闭浮窗（先 orderOut 再 contentView = nil），断言驱动计数归零且共享平滑时钟已安全复位
        controller.close()
        try await eventually("逐字激活态直接 close 浮窗后必须释放活跃驱动并复位共享平滑时钟") {
            panel.karaokeCursorGuard.activeDriverCount == 0
                && panel.karaokeCursorGuard.lastValidVisualPositionMs == nil
        }
    }

    @MainActor private static func checkPlainLRCSyncDriverAndRealFloatingWake(
        store: GRDBLyricsStore, directory: URL
    ) async throws {
        let shortLine = LyricLine(startMs: 1_000, text: "Short lantern")
        let longLine = LyricLine(
            startMs: 1_260,
            text: "Morning lanterns drift across the quiet river while paper boats follow the silver water "
                + "past every stone bridge and warm window along the waking harbor lane."
        )
        let thirdLine = LyricLine(startMs: 5_000, text: "Harbor dawn")
        let doc = LyricDocument(sourceLanguage: "en", lines: [shortLine, longLine, thirdLine])
        let trackKey = SongBinding.trackKey(persistentID: "A00000000000009B")
        try await store.save(document: doc, binding: SongBinding(persistentID: "A00000000000009B", lyricDocumentId: doc.id))

        let pausedSnap = PlaybackSnapshot(
            trackEpoch: 41, title: "原创普通行级LRC精确切行", positionMs: 1_000, durationMs: 20_000,
            status: .paused, seq: 1, sessionEpoch: 1, trackRef: trackKey
        )
        let player = FloatingCheckController(pausedSnap)
        let model = AppModel(isMock: true, controller: player, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "普通LRC精确切行库", directory: directory)
        })
        await model.start()
        try await eventually("普通 LRC 文档应加载就绪") { model.lyricsPanel?.currentDocumentId == doc.id }
        guard let panel = model.lyricsPanel, let coordinator = model.lyricsCoordinator else {
            preconditionFailure("普通 LRC 检查缺少面板或协调器")
        }

        // 1. 确定性校验：普通 LRC 播放态走 rawEstimate 即时切行、短暂 isStale 冻结不回跳、暂停/息屏取消调度
        let clockProbe = FloatingClockProbe(50_000)
        let driver = FloatingLyricsSyncDriver(
            monotonicNowMs: { clockProbe.nowMs },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        defer { driver.reset() }
        let driverId = UUID()
        let playingSnap = PlaybackSnapshot(
            trackEpoch: 41, title: "原创普通行级LRC精确切行", positionMs: 1_000, durationMs: 20_000,
            status: .playing, seq: 2, sessionEpoch: 1, trackRef: trackKey, sampledAtMonotonicMs: 50_000
        )
        let frameAt1000 = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: playingSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 1_000, isExtrapolated: false, isStale: false),
                preciseNowMs: 50_000, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: true, reduceMotion: false, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: driverId
        )
        guard case let .current(lines1) = frameAt1000.presentation, lines1.map(\.id) == [shortLine.id] else {
            preconditionFailure("1_000ms 应显示第一行")
        }
        precondition(driver.hasScheduledWake && driver.scheduledTargetPlaybackMs == 1_260,
                     "普通 LRC 播放态必须挂起精确边界唤醒定时器（target=1_260ms）")

        clockProbe.nowMs = 50_260
        let frameAt1260 = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: playingSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 1_260, isExtrapolated: true, isStale: false),
                preciseNowMs: 50_260, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: false, reduceMotion: true, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: driverId
        )
        guard case let .current(lines2) = frameAt1260.presentation, lines2.map(\.id) == [longLine.id] else {
            preconditionFailure("普通 LRC / 关闭逐字 / 减少动态效果下，插值抵达 1_260ms 必须即时切行（无需等待新快照）")
        }

        // 短暂 isStale 时冻结在最近有效展示位置 1_260（longLine），绝不回跳到 snapshot.positionMs=1_000（shortLine）
        clockProbe.nowMs = 51_100
        let staleFrame = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: playingSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 2_000, isExtrapolated: false, isStale: true),
                preciseNowMs: 51_100, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: false, reduceMotion: true, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: driverId
        )
        guard case let .current(staleLines) = staleFrame.presentation,
              staleLines.map(\.id) == [longLine.id], staleFrame.playbackMs == 1_260 else {
            preconditionFailure("普通 LRC 短暂 isStale 必须冻结在最近有效展示位置 1_260，不得回跳旧句")
        }
        precondition(!driver.hasScheduledWake, "陈旧样本冻结期间应取消边界唤醒等待新快照")

        // 暂停态回退权威 snapshot.positionMs 并取消调度
        let pausedFrame = driver.resolveFrame(
            FloatingLyricsSyncDriver.FrameInput(
                snapshot: pausedSnap, isPendingSeek: false, panel: panel, coordinator: coordinator,
                rawEstimate: PlaybackEstimate(positionMs: 1_000, isExtrapolated: false, isStale: false),
                preciseNowMs: 51_200, showsTranslations: true, showsPronunciations: true,
                karaokeHighlightEnabled: false, reduceMotion: false, isScreenSleeping: false,
                isAnimatingTimeline: false, clockReportedStale: false
            ),
            driverId: driverId
        )
        guard case let .current(pausedLines) = pausedFrame.presentation,
              pausedLines.map(\.id) == [shortLine.id], !driver.hasScheduledWake else {
            preconditionFailure("暂停态应使用权威 snapshot.positionMs 并取消边界调度")
        }

        // 2. 真实悬浮窗端到端验证：主窗无可见歌词区 + 手动浏览 + 编辑挂起时，仅发 1 条 playing 快照无后续轮询仍准时切行
        precondition(panel.visibleAreas.isEmpty, "主窗歌词区未挂载（模拟主窗关闭/最小化）")
        panel.enterManualBrowsing()
        panel.setAutoScrollSuspended(true)
        precondition(panel.browseMode == .manual && panel.isAutoScrollSuspended)

        let suite = "ShinApple.FloatingCheck.PlainLRCWake.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suite)!
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(26.0, forKey: FloatingLyricsSettings.fontSizePreferenceKey)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_280, height: 800)
        let controller = FloatingLyricsWindowController(defaults: isolatedDefaults, visibleFrames: { [visible] })
        defer { controller.close() }
        controller.show(model: model)
        guard let window = controller.window else { preconditionFailure("普通 LRC 端到端检查缺少悬浮窗") }
        var frame = window.frame
        frame.size = NSSize(width: 420, height: 180)
        window.setFrame(frame, display: true)

        var shortHeight: CGFloat = 0
        try await eventually("普通 LRC 初始短句应完成布局") {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let scroll = findScrollView(window.contentView), let docView = scroll.documentView,
                  docView.frame.height >= 170 else { return false }
            shortHeight = docView.frame.height
            return true
        }

        // 仅发布一条 1_000ms 的 playing 快照，之后绝不再发任何快照：260ms 后悬浮窗须由边界定时器主动切到长句
        player.publish(PlaybackSnapshot(
            trackEpoch: 41, title: "原创普通行级LRC精确切行", positionMs: 1_000, durationMs: 20_000,
            status: .playing, seq: 3, sessionEpoch: 1, trackRef: trackKey,
            sampledAtMonotonicMs: AppModel.monotonicNowMs()
        ))
        try await eventually("无后续 400ms 快照轮询且主窗关闭/手动/编辑挂起时，悬浮窗仍应由边界调度器在 1_260ms 即时切到长句") {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let scroll = findScrollView(window.contentView), let docView = scroll.documentView else { return false }
            return docView.frame.height > shortHeight + 40
        }
        controller.close()
        try await eventually("关闭悬浮窗后共享时钟不得泄漏驱动计数") {
            panel.karaokeCursorGuard.activeDriverCount == 0
        }
    }

    @MainActor private static func checkGeometry() {
        let screens = [NSRect(x: 0, y: 0, width: 1_280, height: 800),
                       NSRect(x: 1_280, y: -100, width: 1_920, height: 1_080)]
        let second = NSRect(x: 1_440, y: 150, width: 640, height: 200)
        precondition(FloatingLyricsWindowGeometry.constrained(second, visibleFrames: screens) == second,
                     "有效的副屏位置应保留")
        for invalid in [NSRect(x: 90_000, y: 90_000, width: 900, height: 220),
                        NSRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: -20),
                        NSRect(x: -600, y: -500, width: 8_000, height: 8_000)] {
            let fixed = FloatingLyricsWindowGeometry.constrained(invalid, visibleFrames: screens)
            precondition(fixed.minX.isFinite && fixed.minY.isFinite && fixed.width.isFinite && fixed.height.isFinite)
            precondition(screens.contains { $0.contains(fixed) }, "无效/断开显示器位置应修正到完整可见")
        }
        let missing = FloatingLyricsWindowGeometry.initialFrame(visibleFrames: [])
        precondition(missing.width > 0 && missing.height > 0 && missing.minX.isFinite && missing.minY.isFinite)
        print("PASS 副屏位置保留、断屏/无效矩形修正与无显示器回退")
    }

    @MainActor private static func checkWindowAndLifecycle(
        store: GRDBLyricsStore, directory: URL, fixture: FloatingFixture, defaults: UserDefaults,
        typographyOnly: Bool
    ) async throws {
        let player = FloatingCheckController(fixture.snapshot(status: .paused))
        let model = AppModel(isMock: true, controller: player, searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "隔离的原创检查资料", directory: directory)
        })
        await model.start()
        try await eventually("暂停时关联结果也应更新浮窗") { model.lyricsPanel?.currentDocumentId == fixture.first.id }
        if ProcessInfo.processInfo.environment["SHIN_FLOATING_SETTINGS_SYNC_INTERACTIVE"] == "1" {
            try await showSettingsSynchronizationFixture(model: model, defaults: defaults)
            return
        }
        if !typographyOnly {
            try checkScreenSleepWakeRestoration(model: model, defaults: defaults)
        }
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_280, height: 800)
        defaults.set(NSStringFromRect(NSRect(x: 90_000, y: 90_000, width: 900, height: 200)),
                     forKey: FloatingLyricsWindowController.framePreferenceKey)
        let hoverProbe = FloatingHoverProbe()
        let floating = FloatingLyricsWindowController(defaults: defaults, visibleFrames: { [visible] },
                                                      mouseLocation: { hoverProbe.point },
                                                      monotonicTime: { hoverProbe.time })
        defer { floating.close() }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let wasActive = NSApplication.shared.isActive
        let keyWindow = NSApplication.shared.keyWindow
        floating.show(model: model)
        try await eventually("浮窗应显示") { floating.isPresented && floating.window?.isVisible == true }
        guard let panel = floating.window else { preconditionFailure("浮窗必须使用独立panel") }
        if typographyOnly {
            try await checkIndependentScrolling(panel, model: model, player: player, fixture: fixture, defaults: defaults)
            return
        }
        precondition(panel.level == .floating && panel.styleMask.contains(.nonactivatingPanel))
        precondition(panel.collectionBehavior.contains(.fullScreenNone)
                     && !panel.collectionBehavior.contains(.fullScreenAuxiliary), "悬浮窗不参与全屏")
        panel.toggleFullScreen(nil)
        precondition(!panel.styleMask.contains(.fullScreen), "悬浮窗不能进入原生全屏")
        precondition(visible.contains(panel.frame), "离屏偏好必须修正")
        precondition(NSApplication.shared.isActive == wasActive && NSApplication.shared.keyWindow === keyWindow,
                     "展示浮窗不得抢应用激活状态或键盘焦点")
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost,
                     "后台展示浮窗不得切换前台应用")
        for _ in 0..<4 {
            floating.toggle(model: model)
            precondition(!floating.isPresented && !panel.isVisible)
            floating.toggle(model: model)
            precondition(floating.isPresented && floating.window === panel && panel.isVisible)
        }
        var initialFrame = panel.frame
        initialFrame.size = FloatingLyricsWindowGeometry.defaultSize
        panel.setFrame(initialFrame, display: true)
        try await checkTrackingAndFocus(panel)
        checkDetachedTrackingCleanup()
        try await saveScreenshot(panel, name: "floating-lyrics-initial-original.png")
        // 保留本检查自己的 key 窗，避免 accessory App 在关闭最后一扇主窗后异步失去激活。
        let bottomWindow = try await checkBottomToggle(floating, model: model, player: player, fixture: fixture,
                                                       visible: visible, defaults: defaults)
        defer { bottomWindow.close() }
        try await checkLockedHoverWindow(floating, model: model, probe: hoverProbe, defaults: defaults)
        await model.start()
        precondition(player.subscriberCount == 1, "浮窗反复开关不能增建采样订阅")
        try await checkIndependentScrolling(panel, model: model, player: player, fixture: fixture, defaults: defaults)
        try await checkNativeResize(panel)
        try await checkNativeDrag(floating, model: model)
        try await checkTrackingAfterResizeAndUnlock(floating)
        try await checkFloatingSettings(floating, model: model)
        let main = NSWindow(contentRect: NSRect(x: visible.minX + 20, y: visible.minY + 20, width: 420, height: 240),
                            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        main.isReleasedWhenClosed = false
        main.contentView = NSHostingView(rootView: Text("原创检查主窗口").defaultAppStorage(defaults))
        // 本项显式准备可成为 key 的模拟主窗；此前的后台浮窗检查均已完成。
        NSApplication.shared.activate(ignoringOtherApps: true)
        main.makeKeyAndOrderFront(nil)
        try await eventually("主窗准备超时：key=\(main.isKeyWindow)，visible=\(main.isVisible)，appActive=\(NSApplication.shared.isActive)") {
            if !main.isKeyWindow {
                NSApplication.shared.activate(ignoringOtherApps: true)
                main.makeKeyAndOrderFront(nil)
            }
            return main.isKeyWindow && main.isVisible
        }
        bottomWindow.close()
        try await eventually("焦点已交给模拟主窗后，底栏夹具应关闭且主窗保持 key") {
            !bottomWindow.isVisible && main.isKeyWindow
        }
        main.miniaturize(nil)
        player.publish(fixture.snapshot(position: 11_000, seq: 9))
        try await eventually("主窗最小化检查超时：minimized=\(main.isMiniaturized)，floatingVisible=\(panel.isVisible)，"
                             + "expectedLyrics=\(currentIDs(model) == [fixture.first.lines[3].id])") {
            main.isMiniaturized && panel.isVisible && currentIDs(model) == [fixture.first.lines[3].id]
        }
        main.contentView = nil
        main.close()
        model.lyricsPanel?.enterManualBrowsing()
        model.isLyricsEditorPresented = true
        player.publish(fixture.snapshot(position: 1_600, status: .paused, seq: 10))
        try await eventually("主窗销毁、手动浏览和编辑挂起后浮窗仍应更新") {
            currentIDs(model) == Array(fixture.first.lines.prefix(2)).map(\.id)
        }
        var screenshotFrame = panel.frame
        screenshotFrame.size = FloatingLyricsWindowGeometry.defaultSize
        panel.setFrame(screenshotFrame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        try await saveScreenshot(panel)
        let rememberedFrame = panel.frame
        // 无标题栏panel的关闭出口经控制器；原生close同样必须经delegate同步按钮状态。
        panel.close()
        try await eventually("窗口关闭需同步开关状态") { !floating.isPresented && !panel.isVisible }
        floating.close()
        floating.close()
        precondition(!floating.isPresented)
        let stored = defaults.string(forKey: FloatingLyricsWindowController.framePreferenceKey) ?? ""
        precondition(NSRectFromString(stored) == rememberedFrame, "关闭应记住实际窗口位置与尺寸")
        let restored = FloatingLyricsWindowController(defaults: defaults, visibleFrames: { [visible] })
        restored.show(model: model)
        precondition(restored.window?.frame == rememberedFrame, "新控制器应从隔离偏好恢复窗口位置")
        restored.close()
        print("PASS 独立唯一窗口、开关/关闭同步、背景焦点、暂停初始化、主窗最小化/销毁及长句双语")
    }

    @MainActor private static func checkScreenSleepWakeRestoration(model: AppModel, defaults _: UserDefaults) throws {
        let suite = "ShinApple.FloatingCheck.SleepWake.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suite)!
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }

        let activeScreens = FloatingScreensProbe([NSRect(x: 0, y: 0, width: 2_560, height: 1_440)])
        let workspaceCenter = NotificationCenter()
        let controller = FloatingLyricsWindowController(
            defaults: isolatedDefaults,
            workspaceNotificationCenter: workspaceCenter,
            visibleFrames: { activeScreens.frames }
        )
        defer { controller.close() }

        controller.show(model: model)
        guard let panel = controller.window else { preconditionFailure("熄屏恢复检查缺少悬浮窗") }
        let topRight = NSRect(x: 1_960, y: 1_235, width: 600, height: 180)
        (panel as? FloatingLyricsPanel)?.performUserGeometryChange {
            panel.setFrame(topRight, display: true)
        }
        precondition(panel.frame == topRight, "用户移动到右上角后窗口位置应保留")
        let storedPreference: () -> NSRect? = {
            isolatedDefaults.string(forKey: FloatingLyricsWindowController.framePreferenceKey).map(NSRectFromString)
        }
        precondition(storedPreference() == topRight, "用户移动后应保存右上角偏好")

        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        activeScreens.frames = []
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)

        workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        activeScreens.frames = [NSRect(x: 0, y: 0, width: 1_024, height: 768)]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        precondition(panel.frame == NSRect(x: 424, y: 588, width: 600, height: 180),
                     "过渡小分辨率下应临时约束窗口到可见区")
        precondition(storedPreference() == topRight, "熄屏唤醒过渡小分辨率不得覆盖用户位置偏好")

        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))
        precondition(storedPreference() == topRight, "非用户交互移动回调不得覆盖用户位置偏好")

        activeScreens.frames = [NSRect(x: 0, y: 0, width: 2_560, height: 1_440)]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        precondition(panel.frame == topRight, "屏幕分辨率恢复后应自动还原到用户右上角位置")
        precondition(storedPreference() == topRight, "屏幕恢复后应保留用户右上角偏好")

        controller.close()
        print("PASS 熄屏/唤醒过渡分辨率临时约束不覆盖偏好与原分辨率自动还原")
    }

    /// 供外部 GUI 工具操作原有 Stepper；不复制绑定实现，也不直接写入字号或字距。
    @MainActor private static func showSettingsSynchronizationFixture(model: AppModel, defaults: UserDefaults) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 720),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "原创夹具：悬浮歌词设置双向同步"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            Text("左侧改为 27 点 / 0.5 点并核对右侧；右侧改为 28 点 / 1 点并核对左侧；最后恢复 26 点 / 0 点，核对两侧后关闭窗口。")
                .font(.callout).padding(12)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                SettingsPageView(initialCategory: .display, bottomContentInset: 0).environmentObject(model)
                Divider()
                FloatingLyricsSettingsPopover(model: model, onFetch: {}, onImport: {})
            }
        }.defaultAppStorage(defaults))
        window.center()
        defer { window.close() }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
        print("INFO 双向同步交互夹具已就绪：真实主设置与浮窗设置共用隔离偏好；请通过控件与两侧标签核对，关闭窗口结束。")
        fflush(nil)
        while window.isVisible { try await Task.sleep(for: .milliseconds(250)) }
        print("INFO 交互夹具已关闭；双向同步是否通过应由外部 GUI 的真实控件与标签核对结果确认。")
    }

    private static func checkUnlockHover() {
        var hover = FloatingLyricsUnlockHover()
        precondition(!hover.shouldShow(isInside: true, time: 10, delay: 3))
        precondition(!hover.shouldShow(isInside: true, time: 12.99, delay: 3))
        precondition(hover.shouldShow(isInside: true, time: 13, delay: 3), "持续悬浮默认 3 秒显示锁标志")
        precondition(!hover.shouldShow(isInside: false, time: 14, delay: 3))
        precondition(!hover.shouldShow(isInside: true, time: 14.1, delay: 3), "移出后重新计时")
        precondition(hover.shouldShow(isInside: true, time: 14.7, delay: 0.5), "设置降低立即使用已有持续悬浮时间")
        precondition(!hover.shouldShow(isInside: true, time: 14.7, delay: 10), "增加等待时长立即生效")
        hover.reset()
        precondition(!hover.shouldShow(isInside: true, time: 20, delay: 0.5), "解锁或关闭不能保留旧计时")
        precondition(!hover.shouldShow(isInside: true, time: 19, delay: 0.5), "无效的时钟倒退重新计时")
        precondition(FloatingLyricsUnlockSettings.normalized(.nan) == 3)
        precondition(FloatingLyricsUnlockSettings.normalized(-1) == FloatingLyricsUnlockSettings.delayRange.lowerBound)
        print("PASS 连续悬浮 3 秒、移出复位、动态等待、生命周期复位与无效偏好")
    }

    @MainActor private static func checkLockedHoverWindow(
        _ controller: FloatingLyricsWindowController, model: AppModel,
        probe: FloatingHoverProbe, defaults: UserDefaults
    ) async throws {
        guard let panel = controller.window else { preconditionFailure("悬浮解锁检查需要歌词窗") }
        let appWasActive = NSApplication.shared.isActive
        let keyWindow = NSApplication.shared.keyWindow
        probe.point = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        controller.setLocked(true)
        probe.time = 102.9
        try await Task.sleep(for: .milliseconds(150))
        precondition(controller.unlockWindow?.isVisible != true, "未满 3 秒不能显示锁标志")
        probe.time = 103
        try await eventually("悬浮满 3 秒应显示解锁标志") { controller.unlockWindow?.isVisible == true }
        guard let button = controller.unlockWindow else { preconditionFailure("解锁标志需要独立小窗") }
        precondition(panel.frame.contains(button.frame) && button.frame.width <= 40 && button.frame.height <= 40,
                     "只有锁标志区域接收鼠标，不遮挡整块歌词")
        precondition(panel.ignoresMouseEvents && !panel.isMovable && !panel.isMovableByWindowBackground)
        precondition(!button.ignoresMouseEvents && !button.canBecomeKey && !button.canBecomeMain)
        precondition(NSApplication.shared.isActive == appWasActive && NSApplication.shared.keyWindow === keyWindow,
                     "出现锁标志不能激活 App 或切换键盘焦点；beforeActive=\(appWasActive), "
                     + "afterActive=\(NSApplication.shared.isActive), keyBefore=\(keyWindow?.windowNumber ?? -1), "
                     + "keyAfter=\(NSApplication.shared.keyWindow?.windowNumber ?? -1)")
        probe.point = NSPoint(x: panel.frame.maxX + 100, y: panel.frame.maxY + 100)
        try await eventually("移出应隐藏锁标志") { !button.isVisible }
        probe.point = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        probe.time = 200
        try await Task.sleep(for: .milliseconds(150))
        probe.time = 201
        defaults.set(0.5, forKey: FloatingLyricsUnlockSettings.delayPreferenceKey)
        try await eventually("降低设置无需重锁，应立即显示锁标志") { button.isVisible }
        guard let host = button.contentView else { preconditionFailure("锁标志必须可实际点击") }
        host.layoutSubtreeIfNeeded()
        try await clickButton(frame: host.bounds, host: host, window: button)
        try await eventually("锁标志实际点击应解锁并保持歌词窗") {
            !controller.isLocked && !panel.ignoresMouseEvents && controller.isPresented && panel.isVisible
                && controller.unlockWindow == nil
        }
        controller.setLocked(true)
        controller.close()
        probe.time = 1_000
        try await Task.sleep(for: .milliseconds(150))
        precondition(controller.unlockWindow == nil && !controller.isPresented,
                     "关闭必须清理待显示锁标志与采样计时器")
        controller.show(model: model)
        precondition(!controller.isLocked && controller.unlockWindow == nil)
        defaults.removeObject(forKey: FloatingLyricsUnlockSettings.delayPreferenceKey)
        probe.point = NSPoint(x: panel.frame.maxX + 100, y: panel.frame.maxY + 100)
        print("PASS 小区域解锁标志、鼠标穿透/焦点保持、移出隐藏、设置即时生效、实际点击与关闭清理")
    }

    @MainActor private static func checkBottomToggle(
        _ controller: FloatingLyricsWindowController, model: AppModel, player: FloatingCheckController,
        fixture: FloatingFixture, visible: NSRect, defaults: UserDefaults
    ) async throws -> NSWindow {
        let probe = FloatingToggleFrameProbe()
        let control = FloatingLyricsToggleButton(controller: controller, model: model)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: FloatingToggleFramePreference.self,
                                           value: geometry.frame(in: .named("floating-check-bar")))
                }
            }
        let host = NSHostingView(rootView: PlayerBarView(
            artworkStore: model.artworkStore, availableWidth: PlayerBarView.maximumWidth,
            floatingLyricsControl: AnyView(control)
        ).environmentObject(model).defaultAppStorage(defaults).environment(\.colorScheme, .dark).padding(20)
            .coordinateSpace(name: "floating-check-bar")
            .onPreferenceChange(FloatingToggleFramePreference.self) { frame in
                Task { @MainActor in probe.frame = frame }
            })
        let window = NSWindow(contentRect: NSRect(x: visible.minX + 20, y: visible.maxY - 160,
                                                width: 760, height: 140),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        func ensureKeyWindow() {
            guard !window.isKeyWindow else { return }
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        try await saveScreenshot(window, name: "floating-lyrics-bottom-bar-original.png")
        try await eventually("底栏按钮应完成实际布局并能接收点击") {
            ensureKeyWindow()
            host.layoutSubtreeIfNeeded()
            return window.isKeyWindow && probe.frame.width > 0 && probe.frame.height > 0
        }
        ensureKeyWindow()
        try await clickButton(frame: probe.frame, host: host, window: window)
        try await eventually("底栏实际点击应关闭浮窗") { !controller.isPresented && controller.window?.isVisible == false }
        ensureKeyWindow()
        try await clickButton(frame: probe.frame, host: host, window: window)
        try await eventually("底栏实际点击应重新开启浮窗") { controller.isPresented && controller.window?.isVisible == true }
        guard let panel = controller.window else { preconditionFailure("锁定检查需要已显示浮窗") }
        controller.setLocked(true)
        precondition(controller.isLocked && panel.ignoresMouseEvents, "锁定必须使用系统整窗鼠标穿透")
        try await eventually("锁定恢复透明背景且系统 mouseDown 命中穿过歌词窗") {
            let point = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            return panel.backgroundColor.alphaComponent == 0
                && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) != panel.windowNumber
        }
        player.publish(fixture.snapshot(position: 11_000, status: .paused, seq: 4))
        try await eventually("锁定后歌词仍应随已有播放快照更新") {
            currentIDs(model) == [fixture.first.lines[3].id]
        }
        let lockedBitmap = try await visibleTextBitmap(panel)
        precondition(hasClearToolbar(lockedBitmap), "锁态不得留下悬浮工具或背景遮挡")
        try await saveScreenshot(panel, name: "floating-lyrics-locked-original.png")
        ensureKeyWindow()
        try await clickButton(frame: probe.frame, host: host, window: window)
        try await eventually("底栏首击只解锁并保持浮窗显示") {
            !controller.isLocked && !panel.ignoresMouseEvents && controller.isPresented && panel.isVisible
        }
        controller.setLocked(true)
        controller.close()
        precondition(!controller.isLocked, "关闭锁态浮窗应重置锁定")
        controller.show(model: model)
        precondition(!controller.isLocked && !panel.ignoresMouseEvents && panel.isVisible,
                     "关闭重开必须恢复鼠标操作")
        player.publish(fixture.snapshot(position: 1_500, status: .paused, seq: 5))
        try await eventually("恢复第一组供后续检查") {
            currentIDs(model) == Array(fixture.first.lines.prefix(2)).map(\.id)
        }
        try await saveScreenshot(window, name: "floating-lyrics-bottom-bar-original.png")
        print("PASS 实际底栏开关、整窗鼠标穿透、锁态同步/无遮挡、首击解锁与关闭恢复")
        return window
    }

    @MainActor private static func clickButton(frame: CGRect, host: NSView, window: NSWindow) async throws {
        let point = NSPoint(x: frame.midX, y: host.isFlipped ? frame.midY : host.bounds.height - frame.midY)
        precondition(host.bounds.contains(point), "测试按钮位置应来自实际host布局")
        let event: @MainActor @Sendable (NSEvent.EventType) -> NSEvent = { type in
            let value = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
            precondition(value.window === window, "鼠标事件必须只属于本次检查窗口")
            return value
        }
        let release = Timer(timeInterval: 0.04, repeats: false) { _ in
            MainActor.assumeIsolated { NSApplication.shared.postEvent(event(.leftMouseUp), atStart: false) }
        }
        RunLoop.main.add(release, forMode: .common)
        RunLoop.main.add(release, forMode: .eventTracking)
        // 已知所属窗口的 down 直接走生产分发链，避免排队期间恢复 frame 改变系统坐标换算。
        // up 保留在事件队列，支持 AppKit 按钮内部的鼠标跟踪循环。
        window.sendEvent(event(.leftMouseDown))
        try await Task.sleep(for: .milliseconds(100))
    }

    @MainActor private static func checkIndependentScrolling(
        _ window: NSWindow, model: AppModel, player: FloatingCheckController,
        fixture: FloatingFixture, defaults: UserDefaults
    ) async throws {
        precondition(FloatingLyricsSettings.defaultCharacterSpacing == 0
                     && FloatingLyricsSettings.normalizedCharacterSpacing(.nan) == 0
                     && FloatingLyricsSettings.normalizedCharacterSpacing(-1) == 0
                     && FloatingLyricsSettings.normalizedCharacterSpacing(9) == 8,
                     "字距默认 0 点，无效值回退并限制在 0–8 点")
        precondition(FloatingLyricsSettings.normalizedFontSize(.infinity) == 26
                     && FloatingLyricsSettings.normalizedFontSize(10) == 16
                     && FloatingLyricsSettings.normalizedFontSize(60) == 56,
                     "字号无效值回退并限制在 16–56 点")
        var frame = window.frame
        frame.size = NSSize(width: 420, height: 180)
        window.setFrame(frame, display: true)
        defaults.set(true, forKey: LyricsPanelView.translationsSettingKey)
        try await eventually("双语长句应可独立滚动") {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let scroll = findScrollView(window.contentView), let document = scroll.documentView else { return false }
            return document.frame.height > scroll.contentView.bounds.height + 30
        }
        guard let scroll = findScrollView(window.contentView), let document = scroll.documentView else {
            preconditionFailure("悬浮长句需要实际滚动视图")
        }
        let originalMode = model.lyricsPanel?.browseMode
        let translatedHeight = document.frame.height
        defaults.set(FloatingLyricsSettings.characterSpacingRange.upperBound,
                     forKey: FloatingLyricsSettings.characterSpacingPreferenceKey)
        try await eventually("仅浮窗字距偏好应立即增加长句换行高度") {
            window.contentView?.layoutSubtreeIfNeeded()
            return document.frame.height > translatedHeight + 20
        }
        defaults.set(FloatingLyricsSettings.defaultCharacterSpacing,
                     forKey: FloatingLyricsSettings.characterSpacingPreferenceKey)
        try await eventually("浮窗字距恢复 0 应恢复原视觉高度，旧纵向间距不得成为默认字距") {
            window.contentView?.layoutSubtreeIfNeeded()
            return abs(document.frame.height - translatedHeight) < 1
        }
        defaults.set(FloatingLyricsSettings.fontSizeRange.upperBound, forKey: FloatingLyricsSettings.fontSizePreferenceKey)
        try await eventually("仅浮窗字号偏好应立即增加长句可滚动高度") {
            window.contentView?.layoutSubtreeIfNeeded()
            return document.frame.height > translatedHeight + 30
        }
        defaults.set(FloatingLyricsSettings.defaultFontSize, forKey: FloatingLyricsSettings.fontSizePreferenceKey)
        try await eventually("浮窗字号恢复默认应恢复原视觉高度") {
            window.contentView?.layoutSubtreeIfNeeded()
            return abs(document.frame.height - translatedHeight) < 1
        }
        defaults.set(false, forKey: LyricsPanelView.translationsSettingKey)
        try await eventually("注入的翻译偏好应只影响测试浮窗") {
            window.contentView?.layoutSubtreeIfNeeded()
            return document.frame.height < translatedHeight - 10
        }
        defaults.set(true, forKey: LyricsPanelView.translationsSettingKey)
        try await eventually("恢复译文后应保持长句可滚动") {
            window.contentView?.layoutSubtreeIfNeeded()
            return document.frame.height >= translatedHeight - 1
        }
        let before = scroll.contentView.bounds.origin
        scroll.contentView.scroll(to: NSPoint(x: before.x, y: before.y + 50))
        scroll.reflectScrolledClipView(scroll.contentView)
        precondition(scroll.contentView.bounds.minY > before.y + 20, "用户应能滚动阅读长句")
        precondition(model.lyricsPanel?.browseMode == originalMode, "浮窗滚动不得修改主窗浏览模式")
        player.publish(fixture.snapshot(position: 11_000, status: .paused, seq: 7))
        try await eventually("换到下一组长句应复位到首行") {
            window.contentView?.layoutSubtreeIfNeeded()
            guard currentIDs(model) == [fixture.first.lines[3].id] else { return false }
            return abs(scroll.contentView.bounds.minY - before.y) < 1
        }
        precondition(document.frame.height > scroll.contentView.bounds.height + 30,
                     "下一组也应足够长，不能只依赖短内容收缩把滚动夹回顶部")
        player.publish(fixture.snapshot(position: 1_500, status: .paused, seq: 8))
        try await eventually("恢复第一组供窗口生命周期检查") {
            currentIDs(model) == Array(fixture.first.lines.prefix(2)).map(\.id)
        }
        print("PASS 字距与字号即时重排、默认恢复、长句独立滚动、测试域译文开关及换组复位")
    }

    @MainActor private static func findScrollView(_ view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap(findScrollView).first
    }

    @MainActor private static func checkResizeGeometry() {
        typealias Geometry = FloatingLyricsResizeGeometry
        let bounds = NSRect(x: 0, y: 0, width: 600, height: 180)
        let initial = NSRect(x: 300, y: 250, width: 400, height: 200)
        let screen = NSRect(x: 0, y: 0, width: 1_200, height: 800)
        let minimum = FloatingLyricsWindowGeometry.minimumSize
        let limits = Geometry.Limits(minimumSize: minimum, maximumSize: NSSize(width: 650, height: 400),
                                     visibleFrame: screen)
        precondition(Geometry.handle(at: NSPoint(x: bounds.midX, y: bounds.midY), in: bounds) == nil,
                     "歌词中心不能成为缩放命中区")
        for edge in Geometry.Edge.allCases {
            let region = Geometry.region(for: edge, in: bounds)
            precondition(Geometry.handle(at: NSPoint(x: region.midX, y: region.midY), in: bounds) == edge,
                         "四边角的宽命中带必须可抓取")
            let dx: CGFloat
            let dy: CGFloat
            switch edge {
            case .left: (dx, dy) = (-1, 0)
            case .right: (dx, dy) = (1, 0)
            case .top: (dx, dy) = (0, 1)
            case .bottom: (dx, dy) = (0, -1)
            case .topLeft: (dx, dy) = (-1, 1)
            case .topRight: (dx, dy) = (1, 1)
            case .bottomLeft: (dx, dy) = (-1, -1)
            case .bottomRight: (dx, dy) = (1, -1)
            }
            for scale: CGFloat in [30, -10_000, 10_000] {
                let changed = Geometry.resizedFrame(initial: initial, delta: NSSize(width: dx * scale, height: dy * scale),
                                                    edge: edge, limits: limits)
                precondition(screen.contains(changed) && changed.width >= minimum.width && changed.height >= minimum.height)
                precondition(changed.width <= limits.maximumSize.width && changed.height <= limits.maximumSize.height)
                if dx < 0 { precondition(changed.maxX == initial.maxX, "左侧缩放必须固定右侧") }
                if dx > 0 { precondition(changed.minX == initial.minX, "右侧缩放必须固定左侧") }
                if dy < 0 { precondition(changed.maxY == initial.maxY, "下侧缩放必须固定上侧") }
                if dy > 0 { precondition(changed.minY == initial.minY, "上侧缩放必须固定下侧") }
                if scale < 0 {
                    if dx != 0 { precondition(changed.width == minimum.width) }
                    if dy != 0 { precondition(changed.height == minimum.height) }
                }
            }
        }
        print("PASS 四边角宽带命中、中心放行、对侧锚点及最小/最大/屏幕缩放约束")
    }

    @MainActor private static func checkNativeResize(_ window: NSWindow) async throws {
        try await eventually("原生缩放区应挂载") {
            window.contentView?.layoutSubtreeIfNeeded()
            return findResizeView(window.contentView)?.bounds.size == window.contentLayoutRect.size
        }
        guard let view = findResizeView(window.contentView) else { preconditionFailure("缺少原生缩放区") }
        let initial = window.frame
        let band = FloatingLyricsResizeGeometry.hitWidth / 2
        let point = NSPoint(x: view.bounds.maxX - band, y: view.bounds.midY)
        precondition(view.hitTest(view.convert(point, to: view.superview)) === view, "宽边中心应命中原生缩放区")
        precondition(view.hitTest(view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: view.superview)) == nil,
                     "中心须保留歌词滚动和点击")
        view.isEnabled = false
        precondition(view.hitTest(view.convert(point, to: view.superview)) == nil, "禁用后缩放区不可拦截")
        view.isEnabled = true
        let start = window.convertPoint(toScreen: view.convert(point, to: nil))
        let end = NSPoint(x: start.x + 40, y: start.y)
        let event: @MainActor (NSEvent.EventType, NSPoint) -> NSEvent = { type, location in
            let value = NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: location),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
            precondition(value.window === window, "缩放事件必须只属于本次浮窗")
            return value
        }
        window.sendEvent(event(.leftMouseDown, start))
        precondition(view.activeEdge == .right, "合成按下事件应选择右侧缩放动作")
        window.sendEvent(event(.leftMouseDragged, end))
        window.sendEvent(event(.leftMouseUp, end))
        precondition(abs(window.frame.width - initial.width - 40) < 1 && window.frame.minX == initial.minX,
                     "合成缩放事件应增宽且保持对侧锚点")
        window.setFrame(initial, display: true)
        let northwest = FloatingLyricsResizeCursor.fallbackCursor(for: .topLeft)
        let northeast = FloatingLyricsResizeCursor.fallbackCursor(for: .topRight)
        precondition(northwest !== NSCursor.crosshair && northeast !== NSCursor.crosshair && northwest !== northeast,
                     "macOS 14 两组对角方向应映射到不同光标对象，不能使用crosshair对象")
        precondition(northwest === FloatingLyricsResizeCursor.fallbackCursor(for: .bottomRight)
                     && northeast === FloatingLyricsResizeCursor.fallbackCursor(for: .bottomLeft))
        print("PASS 原生缩放view合成事件的几何、宽边命中、禁用放行与对角光标对象映射")
    }

    @MainActor private static func checkNativeDrag(
        _ controller: FloatingLyricsWindowController, model: AppModel
    ) async throws {
        guard let window = controller.window, let host = window.contentView as? NSHostingView<AnyView> else {
            preconditionFailure("正文拖动检查需要实际悬浮歌词host")
        }
        let originalFrame = window.frame
        let visibleFrames = NSScreen.screens.map(\.visibleFrame)
        guard let screen = FloatingLyricsWindowGeometry.visibleFrame(for: originalFrame, visibleFrames: visibleFrames) else {
            preconditionFailure("实际正文拖动检查需要可用显示器")
        }
        // 离屏恢复检查可能将窗放在屏幕顶部；本项先留出实际拖动余量，再恢复夹具位置。
        window.setFrame(NSRect(x: screen.midX - originalFrame.width / 2, y: screen.midY - originalFrame.height / 2,
                               width: originalFrame.width, height: originalFrame.height), display: true)
        defer { window.setFrame(originalFrame, display: true) }
        try await eventually("正文拖动层应挂载") {
            host.layoutSubtreeIfNeeded()
            guard let drag = findDragView(host) else { return false }
            return drag.bounds.size == window.contentLayoutRect.size && host.bounds.size == drag.bounds.size
        }
        guard let drag = findDragView(host), let scroll = findScrollView(host) else {
            preconditionFailure("拖动层与长句滚动视图必须同时存在")
        }
        // 显式准备按钮检查的工具条状态；这不是系统鼠标悬浮或屏幕光标验收。
        drag.reportHover(true)
        try await eventually("按钮夹具的工具条排除位置应就绪") {
            host.layoutSubtreeIfNeeded()
            return toolbarLayoutIsCurrent(window, drag: drag)
        }
        let center = NSPoint(x: drag.bounds.midX, y: drag.bounds.midY)
        precondition(host.hitTest(drag.convert(center, to: host.superview)) === drag,
                     "正文实际命中拖动层，不能被歌词文本或ScrollView吞掉")
        let toolbar = drag.excludedRect
        let lockFrame = NSRect(x: toolbar.minX + 67, y: toolbar.minY + 4, width: 28, height: 28)
        let lockPoint = NSPoint(x: lockFrame.midX, y: lockFrame.midY)
        precondition(drag.hitTest(drag.convert(lockPoint, to: drag.superview)) == nil,
                     "工具按钮真实位置不能被拖动层覆盖")
        let corner = NSPoint(x: drag.bounds.maxX - 6, y: drag.bounds.maxY - 6)
        precondition(drag.hitTest(drag.convert(corner, to: drag.superview)) == nil,
                     "边角缩放优先于正文拖动")
        let initial = window.frame
        let appWasActive = NSApplication.shared.isActive
        let keyWindow = NSApplication.shared.keyWindow
        let start = window.convertPoint(toScreen: drag.convert(center, to: nil))
        let end = NSPoint(x: start.x + 36, y: start.y + 28)
        let event: @MainActor (NSEvent.EventType, NSPoint) -> NSEvent = { type, point in
            NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [],
                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }
        let downEvent = event(.leftMouseDown, start)
        window.sendEvent(downEvent)
        let draggingAfterDown = drag.isDragging
        precondition(drag.isDragging, "正文合成按下应开始拖动动作")
        host.layoutSubtreeIfNeeded()
        window.resetCursorRects()
        precondition(drag.isDragging, "布局与光标区域重建不能取消拖动动作")
        let draggedEvent = event(.leftMouseDragged, end)
        window.sendEvent(draggedEvent)
        let upEvent = event(.leftMouseUp, end)
        window.sendEvent(upEvent)
        let screens = NSScreen.screens.map(\.visibleFrame)
        let downHit = host.hitTest(drag.convert(center, to: host.superview)).map { String(describing: type(of: $0)) } ?? "nil"
        let dragDiagnostic = "initial=\(initial), current=\(window.frame), desiredDelta=(36,28), screens=\(screens), "
            + "draggingAfterDown=\(draggingAfterDown), draggingNow=\(drag.isDragging), downHit=\(downHit), "
            + "eventWindow=\(downEvent.windowNumber)/\(window.windowNumber), down=\(downEvent.locationInWindow), "
            + "drag=\(draggedEvent.locationInWindow), up=\(upEvent.locationInWindow), locked=\(controller.isLocked), "
            + "movable=\(window.isMovable), ignoresMouse=\(window.ignoresMouseEvents)"
        precondition(abs(window.frame.minX - initial.minX - 36) < 1 && abs(window.frame.minY - initial.minY - 28) < 1
                     && window.frame.size == initial.size, "正文合成拖动事件应移动窗口且不改变尺寸；\(dragDiagnostic)")
        precondition(!drag.isDragging, "合成松开事件应结束拖动动作")
        precondition(NSApplication.shared.isActive == appWasActive && NSApplication.shared.keyWindow === keyWindow,
                     "正文拖动不得切换 App 激活状态或键盘焦点")
        window.setFrame(initial, display: true)
        let originalMode = model.lyricsPanel?.browseMode
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        let before = scroll.contentView.bounds.minY
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -45, wheel2: 0, wheel3: 0)!
        wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        drag.scrollWheel(with: NSEvent(cgEvent: wheel)!)
        try await eventually("正文拖动层仍应转交实际滚轮事件，长句可以阅读") {
            scroll.contentView.bounds.minY > before + 10
        }
        precondition(model.lyricsPanel?.browseMode == originalMode, "浮窗滚轮不改变主窗歌词浏览模式")
        drag.reportHover(true)
        try await eventually("锁按钮夹具的工具条应重新就绪") {
            host.layoutSubtreeIfNeeded()
            return toolbarLayoutIsCurrent(window, drag: drag)
        }
        try await clickButton(frame: lockFrame, host: host, window: window)
        try await eventually("浮窗工具锁按钮首击必须生效，不能被正文拖动抢走") {
            controller.isLocked && window.ignoresMouseEvents
        }
        try await eventually("锁态拖动层不可命中") {
            host.layoutSubtreeIfNeeded()
            guard let lockedDrag = findDragView(host) else { return false }
            return !lockedDrag.isEnabled && lockedDrag.hitTest(lockedDrag.convert(center, to: lockedDrag.superview)) == nil
        }
        controller.setLocked(false)
        print("PASS 正文合成事件拖窗几何、布局不取消拖动、焦点保持、滚轮转交、工具首击与锁态禁用")
    }

    /// 内部注册、命中与焦点检查；不移动系统指针，不断言屏幕实际显示哪一种光标。
    @MainActor private static func checkTrackingAndFocus(_ window: NSWindow) async throws {
        try await eventually("悬浮窗应准备原生交互层") {
            window.contentView?.layoutSubtreeIfNeeded()
            return findDragView(window.contentView)?.bounds.size == window.contentLayoutRect.size
                && findResizeView(window.contentView)?.bounds.size == window.contentLayoutRect.size
        }
        guard let drag = findDragView(window.contentView), let resize = findResizeView(window.contentView),
              window is FloatingLyricsPanel else { preconditionFailure("缺少真实浮窗原生交互层") }
        let wasActive = NSApplication.shared.isActive
        let keyWindow = NSApplication.shared.keyWindow
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        precondition(!window.isKeyWindow && !window.canBecomeKey && window.areCursorRectsEnabled)
        let clickPoints = [NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), NSPoint(x: 2, y: 2),
                           NSPoint(x: drag.bounds.maxX - 2, y: drag.bounds.maxY - 2)]
        try await eventually("正文和边缘应成为实际窗口命中目标") {
            clickPoints.allSatisfy { point in
                let screenPoint = window.convertPoint(toScreen: drag.convert(point, to: nil))
                return NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber
            }
        }
        drag.updateTrackingAreas()
        resize.updateTrackingAreas()
        let dragAreas = interactionTrackingAreas(drag)
        let resizeAreas = interactionTrackingAreas(resize)
        precondition(dragAreas.count == 2 && resizeAreas.count == 1,
                     "正文应分开登记activeAlways鼠标tracking与合法cursorUpdate，边缘应登记合法cursorUpdate")
        precondition((dragAreas + resizeAreas).allSatisfy { $0.options.contains(.inVisibleRect) },
                     "交互tracking必须让AppKit自动同步可见区域")
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.resetCursorRects()
            drag.updateTrackingAreas()
            resize.updateTrackingAreas()
            precondition(sameTrackingAreas(interactionTrackingAreas(drag), as: dragAreas)
                         && sameTrackingAreas(interactionTrackingAreas(resize), as: resizeAreas),
                         "同一交互view的布局、光标区域重建与重复update不能替换inVisibleRect tracking对象")
        }
        let overlay = NSPanel(contentRect: NSRect(x: window.frame.maxX - 70, y: window.frame.minY, width: 70, height: 70),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.level = .popUpMenu
        overlay.contentView = NSHostingView(rootView: Text("原创设置浮层").frame(width: 70, height: 70).background(.black))
        overlay.orderFrontRegardless()
        defer { overlay.close() }
        let coveredPoint = NSPoint(x: window.frame.maxX - 6, y: window.frame.minY + 6)
        try await eventually("覆盖浮层应成为该位置的WindowServer命中目标") {
            NSWindow.windowNumber(at: coveredPoint, belowWindowWithWindowNumber: 0) == overlay.windowNumber
        }
        let activeAfter = NSApplication.shared.isActive
        let keyAfter = NSApplication.shared.keyWindow
        let frontmostAfter = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let focusDiagnostic = "appActiveBefore=\(wasActive), appActiveAfter=\(activeAfter), "
            + "keySame=\(keyAfter === keyWindow), floatingIsKey=\(window.isKeyWindow), overlayIsKey=\(overlay.isKeyWindow)"
        let externalSwitch = frontmostAfter != frontmost && frontmost != ownPID && frontmostAfter != ownPID
            && !wasActive && !activeAfter && keyAfter === keyWindow
        precondition(activeAfter == wasActive && keyAfter === keyWindow && (frontmostAfter == frontmost || externalSwitch),
                     "tracking与原生区域重建不能切换前台App或键盘焦点；\(focusDiagnostic)")
        print("PASS 原生tracking身份稳定、窗口/覆盖命中与非激活焦点")
        print("INFO 屏幕实际光标与真实鼠标进出另行人工验收；NSCursor.current和合成事件不作为该项通过证据")
    }

    @MainActor private static func interactionTrackingAreas(_ view: NSView) -> [NSTrackingArea] {
        view.trackingAreas.filter { area in
            (area.owner as? NSView) === view
                && (area.options.contains([.activeAlways, .mouseEnteredAndExited, .mouseMoved])
                    || area.options.contains([.activeInActiveApp, .cursorUpdate]))
        }
    }

    @MainActor private static func sameTrackingAreas(_ current: [NSTrackingArea], as original: [NSTrackingArea]) -> Bool {
        current.count == original.count && original.allSatisfy { old in current.contains { $0 === old } }
    }

    @MainActor private static func checkDetachedTrackingCleanup() {
        // 不展示此窗口，只验证同一对原生view脱离/重新加入窗口时的资源清理。
        let probe = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        probe.isReleasedWhenClosed = false
        defer { probe.contentView = nil; probe.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let drag = FloatingLyricsDragRegion.DragView(frame: content.bounds)
        let resize = FloatingLyricsResizeRegion.ResizeView(frame: content.bounds)
        content.addSubview(drag)
        content.addSubview(resize)
        probe.contentView = content
        drag.updateTrackingAreas()
        resize.updateTrackingAreas()
        precondition(interactionTrackingAreas(drag).count == 2 && interactionTrackingAreas(resize).count == 1)
        probe.contentView = nil
        precondition(drag.window == nil && resize.window == nil
                     && interactionTrackingAreas(drag).isEmpty && interactionTrackingAreas(resize).isEmpty,
                     "离窗必须清理正文与边缘的自有tracking")
        probe.contentView = content
        drag.updateTrackingAreas()
        resize.updateTrackingAreas()
        precondition(drag.window === probe && resize.window === probe
                     && interactionTrackingAreas(drag).count == 2 && interactionTrackingAreas(resize).count == 1,
                     "同一view重新挂载后应恢复有效tracking")
        print("PASS 同一原生交互view离窗清理与重新挂载恢复tracking")
    }

    @MainActor private static func checkTrackingAfterResizeAndUnlock(_ controller: FloatingLyricsWindowController) async throws {
        guard let window = controller.window else { preconditionFailure("缺少光标生命周期窗口") }
        for _ in 0..<3 {
            controller.setLocked(true)
            try await eventually("锁定取消拖动和缩放") {
                window.contentView?.layoutSubtreeIfNeeded()
                return findDragView(window.contentView)?.isEnabled == false
                    && findResizeView(window.contentView)?.isEnabled == false
            }
            guard let disabledDrag = findDragView(window.contentView), let disabledResize = findResizeView(window.contentView) else {
                preconditionFailure("锁定检查缺少原生交互层")
            }
            precondition(interactionTrackingAreas(disabledDrag).isEmpty && interactionTrackingAreas(disabledResize).isEmpty,
                         "禁用后必须移除正文与边缘自有tracking")
            controller.setLocked(false)
            try await eventually("解锁重新启用交互") {
                window.contentView?.layoutSubtreeIfNeeded()
                return findDragView(window.contentView)?.isEnabled == true
                    && findResizeView(window.contentView)?.isEnabled == true
            }
            try await checkTrackingAndFocus(window)
            try await checkNativeResize(window)
            try await checkTrackingAndFocus(window)
        }
        print("PASS 锁定禁用tracking、解锁恢复及合成缩放后的原生区域注册")
    }

    @MainActor private static func findDragView(_ view: NSView?) -> FloatingLyricsDragRegion.DragView? {
        guard let view else { return nil }
        if let drag = view as? FloatingLyricsDragRegion.DragView { return drag }
        return view.subviews.lazy.compactMap(findDragView).first
    }

    @MainActor private static func toolbarLayoutIsCurrent(_ window: NSWindow, drag: FloatingLyricsDragRegion.DragView) -> Bool {
        let toolbar = drag.excludedRect
        return drag.bounds.size == window.contentLayoutRect.size && toolbar.width > 0
            && abs(toolbar.maxX - drag.bounds.maxX) < 0.5 && drag.bounds.contains(toolbar)
    }

    @MainActor private static func checkFloatingSettings(_ controller: FloatingLyricsWindowController, model: AppModel) async throws {
        guard let window = controller.window, let host = window.contentView else { preconditionFailure("缺少设置浮窗") }
        var routeCount = 0
        let previousRoute = controller.presentMainWindow
        controller.presentMainWindow = {
            precondition(!model.isLyricsFetchPresented && !model.isImportPresented, "必须先展示主窗，再启动获取/导入")
            routeCount += 1
        }
        defer { controller.presentMainWindow = previousRoute }
        func clickGear() async throws {
            guard let drag = findDragView(host) else { preconditionFailure("设置工具条缺少交互层") }
            let gear = NSRect(x: drag.excludedRect.minX + 35, y: drag.excludedRect.minY + 4, width: 28, height: 28)
            try await clickButton(frame: gear, host: host, window: window)
        }
        func openGear() async throws -> NSWindow {
            guard let drag = findDragView(host) else { preconditionFailure("设置工具条缺少交互层") }
            // 前一覆盖夹具刚关闭，先让当前窗口与 WindowServer 命中准备就绪，不激活 App。
            window.orderFrontRegardless()
            try await eventually("设置浮窗当前布局和正文点击命中应就绪") {
                host.layoutSubtreeIfNeeded()
                let point = window.convertPoint(toScreen: drag.convert(NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), to: nil))
                return drag.bounds.size == window.contentLayoutRect.size
                    && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
            }
            // 只为设置按钮流程准备工具条，不将夹具状态当作真实鼠标hover通过。
            drag.reportHover(true)
            do {
                try await eventually("悬浮设置工具条应显示") {
                    host.layoutSubtreeIfNeeded()
                    return toolbarLayoutIsCurrent(window, drag: drag)
                }
            } catch {
                let point = window.convertPoint(toScreen: drag.convert(NSPoint(x: drag.bounds.midX, y: drag.bounds.midY), to: nil))
                print("GEAR toolbar=\(drag.excludedRect), dragBounds=\(drag.bounds), contentLayout=\(window.contentLayoutRect), "
                      + "pointHitsOwn=\(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber), "
                      + "frontmostOwn=\(NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier), "
                      + "routeCount=\(routeCount), presentedSheet=\(FloatingLyricsActions.hasPresentedSheet(model))")
                fflush(nil)
                throw error
            }
            let existing = Set(NSApplication.shared.windows.filter(\.isVisible).map(\.windowNumber))
            try await clickGear()
            var popup: NSWindow?
            try await eventually("gear 首击应打开实际可见的设置 popover") {
                popup = NSApplication.shared.windows.first { $0.isVisible && !existing.contains($0.windowNumber) && $0.contentView != nil }
                return popup != nil
            }
            guard let popup else { preconditionFailure("缺少实际设置 popover") }
            return popup
        }
        var reportedAXLimitation = false
        func perform(_ identifier: String, in popup: NSWindow, fallback: () -> Void) async throws {
            let result = pressAccessibleControl(identifier)
            if result.found {
                precondition(result.hasSpacing, "设置 popover 必须有悬浮歌词字间距控件")
                precondition(result.status == AXError.success.rawValue, "实际设置控件必须可操作")
            } else {
                // 独立 CLI 没有外部 AX 客户端时，整个 SwiftUI 树可能未构建。已有树但缺控件仍报错。
                precondition(result.status != AXError.success.rawValue || popup.contentView?.accessibilityChildren()?.isEmpty != false,
                             "已有 SwiftUI AX 节点时，设置控件不能缺失")
                if !reportedAXLimitation {
                    print("INFO 独立检查进程无法查询 SwiftUI AX 控件（公开 own-PID AX 状态：\(result.status)）；实际 gear/弹窗已验证，按钮操作需外部 AX 验证")
                    reportedAXLimitation = true
                }
                try await clickGear()
                try await eventually("再次点击 gear 应关闭实际设置 popover") { !popup.isVisible }
                fallback()
            }
        }
        precondition(model.canBeginOnlineFetch)
        let trackKey = model.currentTrackKey
        let fetchPopup = try await openGear()
        try await checkSettingsBackground(fetchPopup)
        try await perform("floating-lyrics-fetch", in: fetchPopup) {
            FloatingLyricsActions.fetch(model, presentMainWindow: { controller.presentMainWindow?() })
        }
        try await eventually("浮窗获取复用主模型并冻结当前目标") {
            routeCount == 1 && model.isLyricsFetchPresented && model.lyricsFetchModel?.target.trackKey == trackKey
        }
        model.isLyricsFetchPresented = false
        model.lyricsFetchModel = nil
        try await eventually("获取入口操作后设置 popover 应关闭") { !fetchPopup.isVisible }
        let importPopup = try await openGear()
        try await perform("floating-lyrics-import", in: importPopup) {
            FloatingLyricsActions.importLyrics(model, presentMainWindow: { controller.presentMainWindow?() })
        }
        try await eventually("浮窗导入复用原流程并冻结当前目标") {
            routeCount == 2 && model.isImportPresented && model.importFlow?.target?.trackKey == trackKey
        }
        guard let flow = model.importFlow else { preconditionFailure("已有导入草稿需要原会话") }
        flow.pastedText = "[00:00.00]纸船上的新注记"
        let generation = flow.operationGeneration
        var focusedExisting = 0
        controller.presentMainWindow = { focusedExisting += 1 }
        FloatingLyricsActions.fetch(model, presentMainWindow: { focusedExisting += 1 })
        FloatingLyricsActions.importLyrics(model, presentMainWindow: { focusedExisting += 1 })
        precondition(flow.operationGeneration == generation && flow.pastedText == "[00:00.00]纸船上的新注记"
                     && model.isImportPresented && !model.isLyricsFetchPresented, "已有导入草稿不能被重复获取/导入覆盖")
        try await eventually("导入入口操作后设置 popover 应关闭") { !importPopup.isVisible }
        let resumePopup = try await openGear()
        try await perform("floating-lyrics-resume", in: resumePopup) { controller.presentMainWindow?() }
        precondition(focusedExisting == 3 && flow.operationGeneration == generation
                     && flow.pastedText == "[00:00.00]纸船上的新注记", "继续操作只聚焦现有会话，保留人工草稿")
        model.isImportPresented = false
        try await eventually("导入入口操作后设置 popover 应关闭") { !resumePopup.isVisible }
        print("PASS gear 首击/弹窗开关、先展示主窗再获取/导入、目标固定及人工草稿防重入")
    }

    /// 缓存原生窗口 frame view，保存设置弹窗内容及两侧边缘截图。
    @MainActor private static func checkSettingsBackground(_ popup: NSWindow) async throws {
        guard let content = popup.contentView else { preconditionFailure("设置弹窗缺少内容视图") }
        let frameView = content.superview ?? content
        let backdrop = NSWindow(contentRect: popup.frame.insetBy(dx: -20, dy: -20),
                                styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        backdrop.isOpaque = true
        backdrop.backgroundColor = .white
        backdrop.level = popup.level
        backdrop.contentView = NSHostingView(rootView: HStack(spacing: 0) {
            Color.white
            Color.yellow
            Color.blue
            Color.red
        })
        backdrop.order(.below, relativeTo: popup.windowNumber)
        defer { backdrop.close() }
        try await Task.sleep(for: .milliseconds(250))
        _ = try await visibleTextBitmap(popup)
        popup.displayIfNeeded()
        frameView.layoutSubtreeIfNeeded()
        guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else {
            preconditionFailure("原生设置弹窗无法生成截图")
        }
        bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        if let output = ProcessInfo.processInfo.environment["FLOATING_LYRICS_CHECK_OUTPUT"], !output.isEmpty {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                preconditionFailure("原生设置弹窗截图无法编码")
            }
            try data.write(to: directory.appendingPathComponent("floating-lyrics-settings-original.png"))
        }
        // 取侧边留白内部，避开正文、圆角抗锯齿与阴影；透明玻璃或浅色外框都应失败。
        for x in [max(2, bitmap.pixelsWide / 50), bitmap.pixelsWide - max(3, bitmap.pixelsWide / 50)] {
            guard let color = bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB) else {
                preconditionFailure("设置弹窗侧边背景没有有效像素")
            }
            precondition(color.alphaComponent > 0.99
                         && max(color.redComponent, color.greenComponent, color.blueComponent) < 0.5,
                         "设置弹窗侧边必须是深色不透明背景")
        }
        print("PASS 原生设置弹窗两侧深色实底；保存内容及两侧边缘截图，使用原创纯色后景。")
    }

    @MainActor private static func pressAccessibleControl(_ identifier: String) -> (found: Bool, hasSpacing: Bool, status: Int32) {
        let pid = ProcessInfo.processInfo.processIdentifier
        // 自进程 AX 会直接执行 SwiftUI action，必须留在 MainActor；不使用私有属性或申请辅助权限。
        let application = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(application, 0.5)
        var rootChildren: CFTypeRef?
        let query = AXUIElementCopyAttributeValue(application, kAXChildrenAttribute as CFString, &rootChildren)
        guard query == .success else { return (false, false, query.rawValue) }
        var queue = [application]
        var visited: [AXUIElement] = []
        var control: AXUIElement?
        var hasSpacing = false
        while !queue.isEmpty {
            let element = queue.removeFirst()
            guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
            visited.append(element)
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { continue }
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &value) == .success {
                if value as? String == identifier { control = element }
                if value as? String == "floating-lyrics-spacing" { hasSpacing = true }
            }
            let attributes = CFEqual(element, application) ? [kAXChildrenAttribute, kAXWindowsAttribute] : [kAXChildrenAttribute]
            for attribute in attributes {
                value = nil
                if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                   let children = value as? [AXUIElement] { queue.append(contentsOf: children) }
            }
        }
        guard let control else { return (false, hasSpacing, query.rawValue) }
        return (true, hasSpacing, AXUIElementPerformAction(control, kAXPressAction as CFString).rawValue)
    }

    @MainActor private static func findResizeView(_ view: NSView?) -> FloatingLyricsResizeRegion.ResizeView? {
        guard let view else { return nil }
        if let resize = view as? FloatingLyricsResizeRegion.ResizeView { return resize }
        return view.subviews.lazy.compactMap(findResizeView).first
    }

    private static func hasClearToolbar(_ bitmap: NSBitmapImageRep) -> Bool {
        for y in 0..<max(1, bitmap.pixelsHigh / 10) {
            for x in (bitmap.pixelsWide / 10)..<(bitmap.pixelsWide * 9 / 10) {
                if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { return false }
            }
        }
        return true
    }

    @MainActor private static func currentIDs(_ model: AppModel) -> [UUID]? {
        let value = FloatingLyricsPresentation.resolve(snapshot: model.snapshot, panel: model.lyricsPanel,
                                                      display: model.lyricsCoordinator?.currentDisplay() ?? .empty,
                                                      showsTranslations: true)
        if case let .current(lines) = value { return lines.map(\.id) }
        return nil
    }

    @MainActor private static func saveScreenshot(
        _ window: NSWindow, name: String = "floating-lyrics-original.png"
    ) async throws {
        let bitmap = try await visibleTextBitmap(window)
        guard let output = ProcessInfo.processInfo.environment["FLOATING_LYRICS_CHECK_OUTPUT"], !output.isEmpty else { return }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            preconditionFailure("原创浮窗截图无法编码")
        }
        let path = directory.appendingPathComponent(name)
        try data.write(to: path)
        print("Mock 浮窗截图：\(path.path)")
    }

    /// SwiftUI图层可能晚于布局就绪；只在缓存里实际存在正文文字时接受截图。
    @MainActor private static func visibleTextBitmap(_ window: NSWindow) async throws -> NSBitmapImageRep {
        guard let view = window.contentView else { preconditionFailure("原创检查窗口没有内容视图") }
        for _ in 0..<200 {
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            view.displayIfNeeded()
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                // 未绘制图层不能被未初始化内存误判成有效像素。
                bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
                view.cacheDisplay(in: view.bounds, to: bitmap)
                if containsBodyText(bitmap) { return bitmap }
            }
            view.needsDisplay = true
            try await Task.sleep(for: .milliseconds(10))
        }
        fflush(nil)
        preconditionFailure("原创检查截图在时限内仍没有实际正文文字像素")
    }

    private static func containsBodyText(_ bitmap: NSBitmapImageRep) -> Bool {
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return false }
        var textPixels = 0
        // 忽略顶部工具区和四周边缘；100个高亮像素避免仅关闭图标也被当成正文。
        for y in (height / 5)..<(height * 19 / 20) {
            for x in (width / 20)..<(width * 19 / 20) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.alphaComponent > 0.4,
                      min(color.redComponent, color.greenComponent, color.blueComponent) > 0.7 else { continue }
                textPixels += 1
                if textPixels >= 100 { return true }
            }
        }
        return false
    }
}
