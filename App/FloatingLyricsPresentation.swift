import Foundation
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

/// 悬浮歌词只投影已确认的同步结果，不建立新索引、时钟或资料库查询。
enum FloatingLyricsPresentation: Equatable {
    struct Line: Identifiable, Equatable {
        let id: UUID
        let startMs: Int64?
        let endMs: Int64?
        let text: String
        let pronunciation: String?
        let pronunciationNeedsReview: Bool
        let translation: String?
        let translationNeedsReview: Bool
        let wordProgresses: [LyricsWordProgress]?
        let visualPositionMs: Double?
        let hasWordSpans: Bool
        let isBackground: Bool
        let parentLineId: UUID?

        init(
            id: UUID,
            startMs: Int64? = nil,
            endMs: Int64? = nil,
            text: String,
            pronunciation: String? = nil,
            pronunciationNeedsReview: Bool = false,
            translation: String? = nil,
            translationNeedsReview: Bool = false,
            wordProgresses: [LyricsWordProgress]? = nil,
            visualPositionMs: Double? = nil,
            hasWordSpans: Bool = false,
            isBackground: Bool = false,
            parentLineId: UUID? = nil
        ) {
            self.id = id
            self.startMs = startMs
            self.endMs = endMs
            self.text = text
            self.pronunciation = pronunciation
            self.pronunciationNeedsReview = pronunciationNeedsReview
            self.translation = translation
            self.translationNeedsReview = translationNeedsReview
            self.wordProgresses = wordProgresses
            self.visualPositionMs = visualPositionMs
            self.hasWordSpans = hasWordSpans
            self.isBackground = isBackground
            self.parentLineId = parentLineId
        }

        var contentLineKey: ContentLineKey {
            ContentLineKey(
                id: id,
                startMs: startMs,
                endMs: endMs,
                text: text,
                pronunciation: pronunciation,
                pronunciationNeedsReview: pronunciationNeedsReview,
                translation: translation,
                translationNeedsReview: translationNeedsReview,
                hasWordSpans: hasWordSpans,
                isBackground: isBackground,
                parentLineId: parentLineId
            )
        }
    }

    struct ContentLineKey: Equatable, Hashable {
        let id: UUID
        let startMs: Int64?
        let endMs: Int64?
        let text: String
        let pronunciation: String?
        let pronunciationNeedsReview: Bool
        let translation: String?
        let translationNeedsReview: Bool
        let hasWordSpans: Bool
        let isBackground: Bool
        let parentLineId: UUID?
    }

    /// 忽略 `wordProgresses` 与 `visualPositionMs` 的内容标识，避免 60/120Hz 逐字刷新反复触发外层 ScrollView 回顶。
    enum ContentKey: Equatable {
        case current([ContentLineKey])
        case waiting(LyricsWaitingInterval)
        case message(String)
    }

    case current(lines: [Line])
    case waiting(interval: LyricsWaitingInterval)
    case message(String)

    var contentKey: ContentKey {
        switch self {
        case let .current(lines):
            return .current(lines.map(\.contentLineKey))
        case let .waiting(interval):
            return .waiting(interval)
        case let .message(text):
            return .message(text)
        }
    }

    private struct ReadyOptions {
        let showsTranslations: Bool
        let showsPronunciations: Bool
        let playbackPositionMs: Int64?
        let wordProgressesByLine: [UUID: [LyricsWordProgress]]
        let visualPositionMs: Double?
    }

    @MainActor
    static func resolve(
        snapshot: PlaybackSnapshot, panel: LyricsPanelModel?,
        display: PlaybackLyricsDisplay, showsTranslations: Bool,
        showsPronunciations: Bool = true,
        playbackPositionMs: Int64? = nil,
        wordProgressesByLine: [UUID: [LyricsWordProgress]] = [:],
        visualPositionMs: Double? = nil
    ) -> FloatingLyricsPresentation {
        if let environment = environmentMessage(snapshot) { return .message(environment) }
        guard let panel else { return .message("歌词服务初始化中……") }
        switch panel.state {
        case .ready(let document):
            guard panel.displayedTrackKey == snapshot.trackKey,
                  panel.displayedTrackEpoch == snapshot.trackEpoch else {
                return .message("正在载入当前歌词……")
            }
            let options = ReadyOptions(
                showsTranslations: showsTranslations,
                showsPronunciations: showsPronunciations,
                playbackPositionMs: playbackPositionMs,
                wordProgressesByLine: wordProgressesByLine,
                visualPositionMs: visualPositionMs
            )
            return resolveReady(document: document, snapshot: snapshot, display: display, options: options)
        case .loading, .transitioning:
            return .message("正在载入当前歌词……")
        case .noTrack:
            return .message("当前没有播放歌曲")
        case .unbound:
            return .message("当前曲目没有本地歌词")
        case .untimedOnly:
            return .message("歌词尚未添加时间轴")
        case .unavailable:
            return .message("本地歌词暂不可用，请在主窗口重试")
        }
    }

    private static func environmentMessage(_ snapshot: PlaybackSnapshot) -> String? {
        switch snapshot.status {
        case .notRunning: return "「音乐」App 未运行"
        case .noTrack, .idle: return "当前没有播放歌曲"
        case .error: return "暂时无法读取播放状态"
        case .loading: return "正在读取播放状态……"
        default:
            return snapshot.trackKey == nil ? "当前没有播放歌曲" : nil
        }
    }

    private static func resolveReady(
        document: LyricDocument, snapshot: PlaybackSnapshot, display: PlaybackLyricsDisplay,
        options: ReadyOptions
    ) -> FloatingLyricsPresentation {
        guard let position = options.playbackPositionMs ?? snapshot.positionMs, position >= 0 else {
            return .message("暂时无法读取播放位置")
        }
        switch display.content {
        case .current(let ids):
            guard !ids.isEmpty, Set(ids).count == ids.count else { return .message("暂无当前歌词") }
            var lines: [Line] = []
            for id in ids {
                guard let line = document.lines.first(where: { $0.id == id }),
                      line.startMs != nil, !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .message("暂无当前歌词")
                }
                let pronunciation = options.showsPronunciations ? line.pronunciation : nil
                let pronunciationText = pronunciation?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? pronunciation?.text : nil
                let translation = LyricsDisplayTranslationFilter.visibleTranslation(
                    for: line, showsTranslations: options.showsTranslations
                )
                let translationText = translation?.text
                let hasWordSpans = line.wordSpans?.isEmpty == false
                let progresses = hasWordSpans ? options.wordProgressesByLine[id] : nil
                lines.append(Line(
                    id: id,
                    startMs: line.startMs,
                    endMs: line.endMs,
                    text: line.text,
                    pronunciation: pronunciationText,
                    pronunciationNeedsReview: pronunciationText != nil && pronunciation?.needsReview == true,
                    translation: translationText,
                    translationNeedsReview: translationText != nil && translation?.needsReview == true,
                    wordProgresses: progresses,
                    visualPositionMs: progresses != nil ? options.visualPositionMs : nil,
                    hasWordSpans: hasWordSpans,
                    isBackground: line.isBackground == true,
                    parentLineId: line.parentLineId
                ))
            }
            return .current(lines: lines)
        case .noCurrentLine, .cleared:
            if let interval = display.waitingInterval,
               interval.startMs >= 0, interval.endMs > interval.startMs,
               position >= interval.startMs, position < interval.endMs,
               snapshot.durationMs.map({ interval.endMs < $0 }) ?? true,
               document.lines.contains(where: {
                   $0.id == interval.nextLineId && $0.startMs != nil
                       && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
               }) {
                return interval.shouldShowIndicator ? .waiting(interval: interval) : .message("")
            }
            if case let .cleared(startMs) = display.content, position >= startMs { return .message("") }
            return .message("暂无当前歌词")
        case .idle:
            return .message("正在载入当前歌词……")
        }
    }
}

/// 主面板与桌面悬浮歌词共享的展示层平滑时钟宿主（底层接入 `ShinAppServices.KaraokeSmoothClock`）：
/// - 连续播放中以小偏差 ±6%、中等偏差至多 ±25% 的锁相速度追平 400ms 采样相位抖动，输出单调连续的 `Double` 视觉位置；
/// - 播放中遇短暂 `estimate.isStale` 且曲目/文档/偏移上下文未变时，冻结在最后有效视觉位置不闪白/闪暗；
/// - 暂停、切歌、换文档、调偏移或无有效样本时立即复位/归正。
@MainActor
final class FloatingKaraokeCursorGuard {
    /// 悬浮窗切句前瞻窗口（毫秒）：大于 400ms 采样周期，确保扫词静止停帧后不错过即将切入的下一句。
    static let nextLineLookaheadMs: Int64 = 500

    private var smoothClock = KaraokeSmoothClock()
    private var lastContext: KaraokeSmoothClock.Context?
    private(set) var lastValidVisualPositionMs: Double?
    private var wasFrozenByStale = false
    private var activeDrivers: Set<UUID> = []

    var activeDriverCount: Int { activeDrivers.count }

    func reset() {
        activeDrivers.removeAll()
        resetClockState()
    }

    /// 登记或注销一个高刷帧驱动宿主（主歌词面板 / 悬浮歌词窗）。
    /// 当全部驱动方均进入停帧（`activeDrivers` 为空）且非短暂 `isStale` 冻结时自动复位底层平滑时钟，
    /// 避免停帧 >100ms 后下次唤醒触发 `KaraokeSmoothClock` 掉帧钳位滞后；只要仍有另一窗口在持续驱动，绝不误复位。
    func setDriverActive(_ driverId: UUID, active: Bool, allowStaleFreeze: Bool = false) {
        if active {
            activeDrivers.insert(driverId)
            return
        }
        activeDrivers.remove(driverId)
        if activeDrivers.isEmpty, !allowStaleFreeze {
            resetClockState()
        }
    }

    private func resetClockState() {
        smoothClock.reset()
        lastContext = nil
        lastValidVisualPositionMs = nil
        wasFrozenByStale = false
    }

    func step(
        estimate: PlaybackEstimate,
        nowMonotonicMs: Int64,
        context: KaraokeSmoothClock.Context,
        allowStaleFreeze: Bool = true
    ) -> Double? {
        step(
            estimate: estimate,
            preciseNowMonotonicMs: Double(nowMonotonicMs),
            context: context,
            allowStaleFreeze: allowStaleFreeze
        )
    }

    func step(
        estimate: PlaybackEstimate,
        preciseNowMonotonicMs: Double,
        context: KaraokeSmoothClock.Context,
        allowStaleFreeze: Bool = true
    ) -> Double? {
        if allowStaleFreeze, estimate.isStale, matchesTrackIdentity(context), let frozen = lastValidVisualPositionMs {
            if !wasFrozenByStale {
                _ = smoothClock.step(
                    estimate: PlaybackEstimate(
                        positionMs: Int64(frozen.rounded()),
                        isExtrapolated: false,
                        isStale: true
                    ),
                    preciseNowMonotonicMs: preciseNowMonotonicMs,
                    context: context
                )
                wasFrozenByStale = true
            }
            return frozen
        }

        wasFrozenByStale = false
        let next = smoothClock.step(
            estimate: estimate,
            preciseNowMonotonicMs: preciseNowMonotonicMs,
            context: context
        )
        if let next {
            lastContext = context
            lastValidVisualPositionMs = next
        } else {
            lastContext = nil
            lastValidVisualPositionMs = nil
        }
        return next
    }

    /// 无副作用预览视觉位置（供 `shouldAnimate` 帧驱动判定）：
    /// 仅在曲目/文档/偏移身份一致且与当前估计偏差 `<= KaraokeSmoothClock.snapThresholdMs` 时沿用平滑位置，
    /// 切歌、换文档、调偏移或大跳变（seek / AB 回跳）立即回退 `Double(estimateMs)`，避免误判停帧。
    func previewVisualPositionMs(
        forEstimateMs estimateMs: Int64,
        context: KaraokeSmoothClock.Context
    ) -> Double {
        let candidate = Double(estimateMs)
        guard let lastValid = lastValidVisualPositionMs,
              matchesTrackIdentity(context),
              abs(candidate - lastValid) <= KaraokeSmoothClock.snapThresholdMs else {
            return candidate
        }
        return lastValid
    }

    private func matchesTrackIdentity(_ context: KaraokeSmoothClock.Context) -> Bool {
        guard let lastContext else { return false }
        return lastContext.trackEpoch == context.trackEpoch
            && lastContext.trackKey == context.trackKey
            && lastContext.documentId == context.documentId
            && lastContext.userDelayMs == context.userDelayMs
    }

    /// 按与侧边主歌词面板一致的短换气切句语义查询展示状态（`scrollLookaheadMs: 0`，`advanceShortGapToNext: true`），
    /// 同时返回底层 `LyricsScrollPresentation` 供精确边界唤醒调度使用。
    static func synchronizedDisplay(
        coordinator: PlaybackLyricsCoordinator,
        atPlaybackMs playbackMs: Int64?,
        durationMs: Int64?
    ) -> (display: PlaybackLyricsDisplay, presentation: LyricsScrollPresentation?) {
        let fallback = coordinator.currentDisplay()
        guard let presentation = coordinator.scrollPresentation(
            atPlaybackMs: playbackMs,
            durationMs: durationMs,
            scrollLookaheadMs: 0,
            advanceShortGapToNext: true
        ) else {
            return (fallback, nil)
        }
        let content: PlaybackLyricsDisplay.Content
        switch presentation.query {
        case .noCurrentLine:
            content = .noCurrentLine
        case let .cleared(boundary):
            content = .cleared(startMs: boundary.startMs)
        case let .current(lines):
            content = .current(lineIds: lines.map(\.id))
        }
        let display = PlaybackLyricsDisplay(
            content: content,
            userDelayMs: fallback.userDelayMs,
            waitingInterval: presentation.waitingInterval
        )
        return (display, presentation)
    }

    /// 查询当前悬浮窗是否仍需保持高刷帧驱动（存在活跃/即将起扫词，或 500ms 前瞻内即将切句）。
    static func needsWaveFrames(
        coordinator: PlaybackLyricsCoordinator,
        playbackMs: Int64,
        visualPositionMs: Double,
        durationMs: Int64?
    ) -> Bool {
        let (display, _) = synchronizedDisplay(
            coordinator: coordinator,
            atPlaybackMs: playbackMs,
            durationMs: durationMs
        )
        let progressesByLine = wordProgresses(
            coordinator: coordinator,
            lineIds: display.currentLineIds,
            playbackMs: playbackMs
        )
        return needsWaveFrames(
            coordinator: coordinator,
            display: display,
            progressesByLine: progressesByLine,
            visualPositionMs: visualPositionMs,
            durationMs: durationMs
        )
    }

    static func needsWaveFrames(
        coordinator: PlaybackLyricsCoordinator,
        display: PlaybackLyricsDisplay,
        progressesByLine: [UUID: [LyricsWordProgress]],
        visualPositionMs: Double,
        durationMs: Int64?
    ) -> Bool {
        guard visualPositionMs.isFinite else { return false }
        let hasActiveOrUpcomingWord = progressesByLine.values.contains { progresses in
            KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: progresses, atVisualMs: visualPositionMs)
        }
        if hasActiveOrUpcomingWord { return true }
        let queryMs = Int64(visualPositionMs.rounded())
        let lookaheadMs = queryMs <= Int64.max - nextLineLookaheadMs
            ? queryMs + nextLineLookaheadMs
            : Int64.max
        let (lookahead, _) = synchronizedDisplay(
            coordinator: coordinator,
            atPlaybackMs: lookaheadMs,
            durationMs: durationMs
        )
        return lookahead.currentLineIds != display.currentLineIds
    }

    static func wordProgresses(
        coordinator: PlaybackLyricsCoordinator,
        lineIds: [UUID]?,
        playbackMs: Int64?
    ) -> [UUID: [LyricsWordProgress]] {
        guard let lineIds, let playbackMs else { return [:] }
        var result: [UUID: [LyricsWordProgress]] = [:]
        for lineId in lineIds where coordinator.hasWordSpans(forLineId: lineId) {
            if let progresses = coordinator.wordProgresses(forLineId: lineId, atPlaybackMs: playbackMs) {
                result[lineId] = progresses
            }
        }
        return result
    }
}
