import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsEngine

// 歌词面板状态机：关联查询、空态与同步显示。
// - 关联查询只经 LyricsAssociationService：快照式刷新，序号防旧结果覆盖新状态；
// - 同步高亮数据来自 PlaybackLyricsCoordinator：只有当前组变化才推送，
//   本模型绝不因播放时间采样刷新全量状态（时间同步零数据库写入）；
// - 浏览模式 FOLLOW/MANUAL：每次交互按设置重置等待，停止浏览后恢复跟随；
//   编辑与视图消失会取消等待，旧任务不能影响新歌曲/新文档。
// - 查询失败进入 unavailable 静态错误态并保留中文说明；
//   用户可重试，宿主也可在本地库实际变更后刷新；不按播放采样循环重试。

@MainActor
final class LyricsPanelModel: ObservableObject {

    enum State: Equatable {
        /// 歌词库不可用（初始化失败或查询失败），附中文说明。
        case unavailable(String)
        /// 未在播放曲目（无可关联对象）。
        case noTrack
        /// 正在查询。
        case loading
        /// 当前曲目无本地歌词：显示提示与「导入歌词」入口。
        case unbound
        /// 有绑定但全部行未打轴：静态显示 + 说明。
        case untimedOnly(document: LyricDocument)
        /// 正常：至少一行已打轴，同步高亮与偏移控制可用。
        case ready(document: LyricDocument)
        /// 切歌过渡：上一曲目的内容保留展示
        /// （置灰 + 顶部「正在阅读非当前播放歌曲」提示条），新曲目的关联
        /// 结果到位后整体替换；期间编辑/偏移/解除关联等操作不可用。
        case transitioning(retained: LyricDocument, retainedUntimedOnly: Bool)
    }

    /// 歌词浏览模式：FOLLOW 自动跟随；MANUAL 在停止交互后延迟恢复。
    enum BrowseMode: Equatable {
        case follow
        case manual
    }

    /// 一次滚动定位请求。视图按 requestId 变化执行一次 scrollTo；
    /// 连续 seek/组变化产生新请求并取代旧动画（连续 seek 取消旧滚动）。
    struct ScrollAnchorRequest: Equatable {
        let requestId: UUID
        let lineId: UUID
        let prefersWaitingSlot: Bool

        init(requestId: UUID, lineId: UUID, prefersWaitingSlot: Bool = true) {
            self.requestId = requestId
            self.lineId = lineId
            self.prefersWaitingSlot = prefersWaitingSlot
        }
    }

    /// 偏移调整步长：0.1 秒。
    static let delayStepMs: Int64 = 100

    @Published private(set) var state: State = .loading
    /// 同步显示状态（当前组/无当前行/清屏/无内容 + 当前用户延迟）。
    /// 仅当前组变化时由协调器推送更新。
    @Published private(set) var syncDisplay: PlaybackLyricsDisplay = .empty
    @Published private(set) var displayedCurrentLineIds: [UUID]?
    @Published private(set) var displayedWaitingInterval: LyricsWaitingInterval?
    @Published private(set) var karaokeWakeCount: UInt64 = 0
    @Published private(set) var browseMode: BrowseMode = .follow
    @Published private(set) var scrollRequest: ScrollAnchorRequest?
    var livePlaybackState: (() -> LivePlaybackState)?
    var hasLivePresentationOverride = false
    var livePresentationTask: Task<Void, Never>?
    var livePresentationGeneration: UInt64 = 0
    var reduceMotionEnabled = false
    var lastAppliedScrollTarget: ScrollTarget?
    @Published var documentOccurrences: [VocabularyOccurrence] = []
    var abLoopEvaluator = LyricsABLoopEvaluator()
    @Published private(set) var activeABLoop: LyricsABLoopTarget?
    @Published private(set) var pendingLoopAnchorLineId: UUID?
    var onABLoopActivated: ((LyricsPlaybackSegment) -> Void)?
    /// 编辑器打开期间为 true：同步视图挂起自动定位，不与编辑器抢焦点
    private(set) var isAutoScrollSuspended = false
    /// 当前展示内容所属的曲目键（nil = 尚未展示任何曲目内容）。
    /// 过渡决策（LyricsPanelTransition）据此判断「同曲目刷新 / 换曲目」。
    private(set) var displayedTrackKey: String?
    /// 已应用关联结果的曲目生命周期；查询开始时不提前更新，避免旧文档被当作新结果。
    private(set) var displayedTrackEpoch: Int?

    let store: GRDBLyricsStore?
    /// 主歌词面板与桌面悬浮歌词共享的展示层平滑时钟宿主（消除双窗独立锁相产生的相位漂移）。
    let karaokeCursorGuard = FloatingKaraokeCursorGuard()
    private let service: LyricsAssociationService?
    /// 宿主（AppModel）持有的同步协调器；nil = 歌词库初始化失败。
    private(set) var coordinator: PlaybackLyricsCoordinator?
    /// 请求序号：切歌或重复刷新时，旧查询结果不得覆盖新状态。
    private var sequence = 0
    var marksSequence = 0
    var marksTask: Task<Void, Never>?
    private var requestedTrackEpoch: Int?
    var visibleAreas: Set<UUID> = []
    private var activeGestures: Set<UUID> = []
    private var manualResumeTask: Task<Void, Never>?
    private var manualResumeGeneration = 0
    var scrollableLineIds: Set<UUID> = []
    var backgroundLineIds: Set<UUID> = []
    private let defaults: UserDefaults
    private let manualResumeDelayOverride: Duration?
    private let monotonicTime: @MainActor () -> TimeInterval
    private var observedResumeDelay: TimeInterval
    private var lastReadingActivityAt: TimeInterval?
    private var readingSettingsObserver: NSObjectProtocol?


    init(store: GRDBLyricsStore?, manualResumeDelay: Duration? = nil, defaults: UserDefaults = .standard,
         monotonicTime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store
        self.defaults = defaults
        manualResumeDelayOverride = manualResumeDelay
        self.monotonicTime = monotonicTime
        observedResumeDelay = LyricsReadingSettings.resumeDelay(in: defaults)
        service = store.map(LyricsAssociationService.init)
        guard store != nil else {
            state = .unavailable("本地歌词库不可用，无法读写歌词。")
            return
        }
        readingSettingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.readingSettingsChanged() }
        }
    }

    /// 宿主在创建协调器后注入，并拉取一次当前显示状态对齐面板。
    func attach(coordinator: PlaybackLyricsCoordinator) {
        self.coordinator = coordinator
        apply(display: coordinator.currentDisplay())
        if livePlaybackState == nil {
            syncDisplayedFallbackFromSyncDisplay()
        }
    }

    // MARK: - 关联状态

    /// 刷新当前曲目的关联状态。trackKey 为 nil 表示无可关联的当前曲目。
    /// trackEpoch 用于把关联结果安全地交给同步协调器（过期结果被其丢弃）。
    /// 按命名空间化 trackKey 查询。
    /// 切歌过渡：换曲目且上一状态有可展示文档时进入过渡态
    /// （旧内容保留置灰显示，不闪空白/加载态）；同曲目刷新保留当前内容
    /// 直到结果到达。查询结果只在本序列有效（防旧覆盖新）。
    func refresh(trackKey: String?, trackEpoch: Int) async {
        sequence += 1
        let currentSequence = sequence
        cancelManualResume()
        if displayedTrackKey != trackKey || requestedTrackEpoch != trackEpoch {
            resetLivePresentation(clearOverride: false)
            lastReadingActivityAt = nil
            browseMode = isAutoScrollSuspended ? .manual : .follow
            scrollRequest = nil
            scrollableLineIds = []
            backgroundLineIds = []
            clearABLoop()
        }
        requestedTrackEpoch = trackEpoch
        let decision = LyricsPanelTransition.decide(
            previousTrackKey: displayedTrackKey,
            displayedContent: currentRetainedContent,
            newTrackKey: trackKey
        )
        guard let trackKey else {
            resetLivePresentation(clearOverride: true)
            state = .noTrack
            displayedTrackKey = nil
            displayedTrackEpoch = nil
            clearStudyMarks()
            clearABLoop()
            return
        }
        guard let service else {
            resetLivePresentation(clearOverride: true)
            state = .unavailable("本地歌词库不可用，无法读写歌词。")
            clearStudyMarks()
            clearABLoop()
            return
        }
        switch decision {
        case let .retainAndLoad(content):
            resetLivePresentation(clearOverride: false)
            state = .transitioning(
                retained: content.document,
                retainedUntimedOnly: content.isUntimedOnly
            )
            clearStudyMarks()
        case let .loadDirectly(keepCurrentWhileLoading):
            if !keepCurrentWhileLoading {
                resetLivePresentation(clearOverride: true)
                state = .loading
                clearStudyMarks()
            }
        }
        await coordinator?.waitForPendingDelayWrites()
        guard currentSequence == sequence, requestedTrackEpoch == trackEpoch, !Task.isCancelled else { return }
        let delaySequence = coordinator?.currentDelaySequence()
        do {
            let resolved = try await service.associationState(forTrackKey: trackKey)
            guard currentSequence == sequence, !Task.isCancelled else { return }
            applyAssociationResult(
                resolved, trackKey: trackKey, trackEpoch: trackEpoch,
                expectedDelaySequence: delaySequence
            )
        } catch {
            guard currentSequence == sequence, !Task.isCancelled else { return }
            state = .unavailable(ErrorText.describe(error))
            displayedTrackKey = trackKey
            clearStudyMarks()
            clearABLoop()
        }
    }

    /// 应用一条有效的关联查询结果（调用方已做过期校验）。
    private func applyAssociationResult(
        _ resolved: LyricsAssociationState,
        trackKey: String,
        trackEpoch: Int,
        expectedDelaySequence: UInt64?
    ) {
        let previousDocumentId = currentDocumentId
        let trackChanged = displayedTrackKey != trackKey || displayedTrackEpoch != trackEpoch
        displayedTrackEpoch = trackEpoch
        switch resolved {
        case .unbound:
            scrollableLineIds = []
            backgroundLineIds = []
            state = .unbound
            displayedTrackKey = trackKey
            clearStudyMarks()
            clearABLoop()
            coordinator?.applyLyrics(
                trackKey: trackKey, trackEpoch: trackEpoch, document: nil, userDelayMs: 0
            )
        case let .untimedOnly(document):
            scrollableLineIds = []
            backgroundLineIds = []
            state = .untimedOnly(document: document)
            displayedTrackKey = trackKey
            reloadStudyMarks()
            clearABLoop()
            // 全未打轴：协调器归一为「无同步内容」，面板负责静态展示。
            coordinator?.applyLyrics(
                trackKey: trackKey, trackEpoch: trackEpoch, document: document,
                userDelayMs: 0
            )
        case let .available(document, binding):
            scrollableLineIds = Set(document.lines.map(\.id))
            backgroundLineIds = Set(document.lines.filter { $0.isBackground == true }.map(\.id))
            state = .ready(document: document)
            displayedTrackKey = trackKey
            reloadStudyMarks()
            coordinator?.applyLyrics(
                trackKey: trackKey, trackEpoch: trackEpoch, document: document,
                userDelayMs: binding.userDelayMs, binding: binding,
                expectedDelaySequence: expectedDelaySequence
            )
            reconcileABLoopWithCurrentDocument(previousDocumentId: previousDocumentId)
        }
        // 关联结果与当前播放锚点在同一次 UI 更新中应用，首帧直接对齐当前句。
        let display = coordinator?.currentDisplay() ?? .empty
        if trackChanged || currentDocumentId != previousDocumentId, !isAutoScrollSuspended {
            browseMode = .follow
            if syncDisplay != display { syncDisplay = display }
            if livePlaybackState == nil { syncDisplayedFallbackFromSyncDisplay() }
            scrollRequest = nil
            lastAppliedScrollTarget = nil
            reanchorIfFollowing()
        } else {
            let previousSync = syncDisplay
            apply(display: display)
            if livePlaybackState != nil, display == previousSync {
                refreshLivePresentation()
            }
            if browseMode == .manual { scheduleManualResume() }
        }
    }

    /// 只解除已确认的关联；最后一个引用解除时一并删除歌词和译文。
    /// 事务重验文档版本，旧请求不能删除后来导入或编辑的内容。
    @discardableResult
    func unlink(trackKey: String, trackEpoch: Int, documentId: UUID, revision: Int) async -> Bool {
        guard displayedTrackKey == trackKey, displayedTrackEpoch == trackEpoch,
              currentDocumentId == documentId, currentDocument?.revision == revision,
              let service else { return false }
        sequence += 1
        let currentSequence = sequence
        do {
            try await service.deleteAssociation(
                forTrackKey: trackKey, expectedDocumentId: documentId, expectedRevision: revision
            )
        } catch {
            guard currentSequence == sequence else { return false }
            state = .unavailable(ErrorText.describe(error))
            return false
        }
        if currentSequence == sequence {
            await refresh(trackKey: trackKey, trackEpoch: trackEpoch)
        }
        return true
    }

    // MARK: - 同步显示

    /// 编辑/导入期间取消延时与定位；关闭后重新给予完整阅读等待时间。
    func setAutoScrollSuspended(_ suspended: Bool) {
        guard isAutoScrollSuspended != suspended else { return }
        isAutoScrollSuspended = suspended
        cancelManualResume()
        cancelLivePresentation()
        lastAppliedScrollTarget = nil
        scrollRequest = nil
        if suspended {
            browseMode = .manual
        } else if browseMode == .manual {
            lastReadingActivityAt = monotonicTime()
            scheduleManualResume()
        }
    }

    /// 每个实际歌词视图单独登记，切换紧凑布局时旧视图消失不会注销新视图。
    func lyricsAreaAppeared(_ id: UUID) {
        visibleAreas.insert(id)
        if browseMode == .manual { scheduleManualResume() }
        reanchorIfFollowing()
    }

    func lyricsAreaDisappeared(_ id: UUID) {
        visibleAreas.remove(id)
        activeGestures.remove(id)
        if visibleAreas.isEmpty {
            cancelManualResume()
            cancelLivePresentation()
            lastAppliedScrollTarget = nil
        } else if browseMode == .manual {
            scheduleManualResume()
        }
    }

    func setManualInteractionActive(_ active: Bool, in areaId: UUID) {
        if active { activeGestures.insert(areaId) } else { activeGestures.remove(areaId) }
        enterManualBrowsing()
    }

    // MARK: - 切歌过渡

    /// 当前状态可保留展示的内容（过渡决策输入；transitioning 保留其旧文档）。
    private var currentRetainedContent: LyricsPanelTransition.RetainedContent? {
        switch state {
        case let .ready(document):
            return .timed(document: document)
        case let .untimedOnly(document):
            return .untimed(document: document)
        case let .transitioning(retained, retainedUntimedOnly):
            return retainedUntimedOnly
                ? .untimed(document: retained)
                : .timed(document: retained)
        case .unavailable, .noTrack, .loading, .unbound:
            return nil
        }
    }

    /// 滚轮、惯性、滚动条拖动与文本选择都延长手动阅读时间。
    func enterManualBrowsing() {
        guard !isTransitioning, !isAutoScrollSuspended else { return }
        if browseMode != .manual { browseMode = .manual }
        resetLivePresentation(clearOverride: false)
        scrollRequest = nil
        lastReadingActivityAt = monotonicTime()
        scheduleManualResume()
    }

    func updateLiveDisplayedState(lineIds: [UUID]?, waitingInterval: LyricsWaitingInterval?, hasOverride: Bool) {
        hasLivePresentationOverride = hasOverride
        if displayedCurrentLineIds != lineIds { displayedCurrentLineIds = lineIds }
        if displayedWaitingInterval != waitingInterval { displayedWaitingInterval = waitingInterval }
    }

    func setSyncDisplay(_ display: PlaybackLyricsDisplay) { syncDisplay = display }
    func setBrowseMode(_ mode: BrowseMode) { browseMode = mode }
    func bumpKaraokeWakeCount() { karaokeWakeCount &+= 1 }
    func setScrollRequest(_ request: ScrollAnchorRequest?) { scrollRequest = request }

    func cancelManualResume() {
        manualResumeGeneration += 1
        manualResumeTask?.cancel()
        manualResumeTask = nil
    }

    private func scheduleManualResume() {
        cancelManualResume()
        guard !visibleAreas.isEmpty, activeGestures.isEmpty, !isAutoScrollSuspended, !isTransitioning,
              browseMode == .manual, currentDocumentId != nil else { return }
        let generation = manualResumeGeneration
        let now = monotonicTime()
        let lastActivity = lastReadingActivityAt ?? now
        lastReadingActivityAt = lastActivity
        let configuredDelay = manualResumeDelayOverride ?? .seconds(LyricsReadingSettings.resumeDelay(in: defaults))
        let elapsed = Duration.seconds(max(0, now - lastActivity))
        let delay = max(.zero, configuredDelay - elapsed)
        manualResumeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.manualResumeGeneration == generation,
                  !self.visibleAreas.isEmpty, self.activeGestures.isEmpty else { return }
            self.resumeFollowing()
        }
    }

    private func readingSettingsChanged() {
        guard manualResumeDelayOverride == nil else { return }
        let delay = LyricsReadingSettings.resumeDelay(in: defaults)
        guard delay != observedResumeDelay else { return }
        observedResumeDelay = delay
        // 设置变化不是阅读活动；新等待仍从最后一次真实滚动/选择/松手起算。
        if browseMode == .manual { scheduleManualResume() }
    }

    func syncABLoopPublishedState() {
        let target = abLoopEvaluator.activeTarget
        if activeABLoop != target { activeABLoop = target }
        let anchor = abLoopEvaluator.pendingAnchorLineId
        if pendingLoopAnchorLineId != anchor { pendingLoopAnchorLineId = anchor }
    }

    isolated deinit {
        manualResumeTask?.cancel()
        livePresentationTask?.cancel()
        marksTask?.cancel()
        if let readingSettingsObserver { NotificationCenter.default.removeObserver(readingSettingsObserver) }
    }
}
