import AppKit
import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider
import ShinMusicScript

/// 界面状态机：通过 Music 脚本适配器获取播放状态。
/// loading → ready；自动化权限被拒时进入 automationDenied，由快照 errorCode 驱动。
/// 首次访问「音乐」App 时由系统请求 TCC 授权，用户在系统设置恢复权限后可重试。
@MainActor
final class AppModel: ObservableObject {
    /// 稳定错误码（ShinMusicScript 执行器层约定）。
    static let permissionDeniedCode = "music:permissionDenied"
    static let pendingTrackChangeMessage = "「音乐」尚未返回切歌变化，请检查当前播放列表。"

    let isMock: Bool
    let drivesMockClock: Bool
    let controller: PlaybackController
    @Published private(set) var isTerminating = false
    /// 官方音乐资料库与本机歌词库独立；首次打开浏览页时再加载。
    var musicLibraryBrowser: MusicLibraryBrowserModel {
        didSet {
            libraryCacheStorage.attach(browser: musicLibraryBrowser)
            musicLibraryBrowser.onWillBeginPlayback = { [weak self] in self?.clearVocabularyReturnContext() }
        }
    }
    let libraryCacheStorage: LibraryCacheStorageModel
    lazy var playbackOptions: PlaybackOptionsModel = {
        let service: PlaybackOptionsControlling = (controller as? PlaybackOptionsControlling)
            ?? (isMock ? MockPlaybackOptionsController() : MusicScriptPlaybackOptionsService())
        return PlaybackOptionsModel(service: service)
    }()
    lazy var playbackMenuState = PlaybackMenuState(model: self)
    /// 仅 Mock 模式提供目录搜索，真实模式播放来自「音乐」App。
    private let searchService: CatalogSearchService?

    @Published private(set) var setup: SetupState = .loading
    @Published private(set) var snapshot: PlaybackSnapshot = PlaybackSnapshot()
    /// 松手后的展示目标；不写入权威快照或歌词时钟。
    @Published private(set) var pendingSeek: SeekPresentation?
    /// 展示层插值时钟：最近有效样本 + 单调差估计，
    /// 仅驱动进度条/时间标签的 TimelineView；权威时间仍是快照位置。
    /// 不需要 @Published：TimelineView 每个 tick 重新读取最新值。
    private(set) var playbackClock = InterpolatedPlaybackClock()
    /// 封面仓库：persistent ID 缓存 + 切歌后台取图；nil 走渐变占位。
    let artworkStore = ArtworkStore()
    @Published var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            scheduleSearch()
        }
    }
    @Published private(set) var results: [SongSummary] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchMessage: String?
    /// 最近一次成功搜索是否「零结果」（区别于搜索失败/尚未搜索；供列表空态区分文案）。
    @Published private(set) var lastSearchHadNoResults = false
    /// 用户明确选定、正在装载/播放的曲目（“点过什么”只是请求，快照才是结果）。
    @Published private(set) var selectedSong: SongSummary?
    /// 播放侧一次性状态消息。setter 为 internal：保存位置切换扩展
    /// 重建协调器时写入偏移保存失败的提示。
    @Published var playbackMessage: String?
    /// 切歌命令等待期间阻止重复提交，由按钮呈现操作状态。
    @Published var isChangingTrack = false

    // MARK: 歌词面板与导入/同步协调/编辑器

    /// 歌词面板状态；保存位置切换时重建，nil 表示尚未初始化。
    @Published var lyricsPanel: LyricsPanelModel?
    /// 导入流程（nil = 歌词库初始化失败，导入不可用）。
    @Published var importFlow: ImportFlowModel?
    /// 歌词编辑器（nil = 歌词库初始化失败，编辑不可用）。
    @Published var lyricsEditor: LyricsEditorModel?
    /// 本地歌词库管理（nil = 歌词库初始化失败，管理不可用）。
    @Published var library: LyricsLibraryModel?
    /// 歌单自动获取（nil = 歌词库初始化失败）。
    @Published var autoFetch: AutoFetchModel?
    @Published var playlistBatchLyrics: PlaylistBatchLyricsModel?
    /// 本地歌词库页呈现开关。
    @Published var isLibraryPresented = false
    /// 播放-歌词同步协调器（nil = 歌词库初始化失败）。宿主持有，面板弱关联。
    var lyricsCoordinator: PlaybackLyricsCoordinator?
    /// 当前歌词库连接与所在目录（保存位置切换的基准；nil = 初始化失败）。
    var lyricsStore: GRDBLyricsStore?
    var lyricsDatabaseDirectory: URL?
    /// 保存位置切换进行中（守卫：切换期间不接受再次切换）。
    @Published var isSwitchingStorage = false
    /// 最近一次保存位置切换的结果说明（设置页展示；nil = 无待展示结果）。
    @Published var storageSwitchMessage: String?
    /// 歌词库位置说明（或初始化失败信息），展示于歌词区底部。
    @Published var lyricsDatabaseNote = "歌词库初始化中……"
    /// 导入窗口呈现开关。
    @Published var isImportPresented = false {
        didSet {
            if isImportPresented {
                pendingPostImportTapSyncDocumentId = nil
            }
            updateLyricsScrollSuspension()
        }
    }
    /// 导入页选择「保存并开始打轴」时暂存文档 ID，待导入弹窗完全关闭后再衔接打开编辑器。
    var pendingPostImportTapSyncDocumentId: UUID?
    /// 歌词编辑器呈现开关。
    @Published var isLyricsEditorPresented = false {
        didSet { updateLyricsScrollSuspension() }
    }
    /// AI 学习预览弹窗开关与状态模型。
    @Published var isAIStudyPreviewPresented = false { didSet { updateLyricsScrollSuspension() } }
    @Published var aiStudyPreviewModel: AIStudyPreviewModel?
    @Published var isAIKeyPointsPresented = false { didSet { updateLyricsScrollSuspension() } }
    @Published var aiKeyPointsModel: AIKeyPointsModel?
    @Published var lyricsStudy: LyricsStudyModel?
    @Published var vocabularyReturnContext: VocabularyPlaybackReturnContext?
    @Published var isRestoringVocabularyReturn = false
    @Published var didAutoPauseVocabularyExample = false
    @Published var vocabularyReturnMessage: String?
    let appleMusicLyricsSync = AppleMusicLyricsSyncModel()
    let appUpdate: AppUpdateModel
    /// 上一次由播放快照触发歌词查询的曲目键与 epoch。
    private var lastLyricsTrackKey: String?
    private var lastLyricsEpoch: Int?

    /// 目录搜索是否可用（Mock 模式）；真实模式隐藏搜索区并给出指引。
    var isSearchAvailable: Bool { searchService != nil }

    private var subscription: PlaybackSubscriptionHandle?
    /// WindowGroup 共用模型：窗口重建/切换播放器布局不重复订阅或初始化。
    private var startupTask: Task<Void, Never>?
    /// 仅 `--mock` 演示模式按默认采样周期驱动 Mock 时钟，退出或释放时取消。
    var mockClockTask: Task<Void, Never>?
    private let makeLyricsDatabase: @MainActor () async throws -> LyricsDatabase.Database
    private var seekSequence = 0
    var transportSequence = 0
    var transportTask: Task<Void, Never>?
    var waitingForTransportChange: PlaybackSnapshot?
    private var searchTask: Task<Void, Never>?
    /// 请求序号：丢弃过期的搜索响应。
    private var searchSequence = 0
    private var debounceTask: Task<Void, Never>?
    var playbackTasks: [UUID: Task<Void, Never>] = [:]
    private var lyricsRefreshTask: Task<Void, Never>?
    /// 当前歌词库的文件变更订阅；换库扩展安装，退出或释放时取消。
    var lyricsStoreChangesTask: Task<Void, Never>?
    var importTask: Task<Void, Never>?
    var vocabularyAutoPause = VocabularyAutoPauseEvaluator()
    var vocabularyAutoPauseTask: Task<Void, Never>?
    var vocabularyAutoPauseActionTask: Task<Void, Never>?
    var vocabularyAutoPauseGeneration = 0
    var vocabularyReturnRestoreTask: Task<Void, Never>?
    var vocabularyReturnGeneration = 0
    let audioLinkImporter: any AudioLinkImporting
    let amllClient: AMLLTTMLClient

    // MARK: - 构造

    init(
        isMock: Bool,
        controller: PlaybackController,
        searchService: CatalogSearchService?,
        makeLyricsDatabase: (@MainActor () async throws -> LyricsDatabase.Database)? = nil,
        audioLinkImporter: (any AudioLinkImporting)? = nil,
        drivesMockClock: Bool = false,
        cacheLocation: MusicLibraryCacheLocation.ResolvedLocation? = nil
    ) {
        self.isMock = isMock
        self.drivesMockClock = drivesMockClock
        self.controller = controller
        self.searchService = searchService
        let cacheBundle = Self.makeLibraryCacheBundle(
            isMock: isMock, controller: controller, resolved: cacheLocation,
            isolatesDiskCacheForTest: cacheLocation == nil
        )
        self.musicLibraryBrowser = cacheBundle.browser
        self.libraryCacheStorage = cacheBundle.storage
        self.makeLyricsDatabase = makeLyricsDatabase ?? { try await LyricsDatabase.makeStore(isMock: isMock) }
        self.audioLinkImporter = audioLinkImporter
            ?? Self.makeDefaultAudioLinkImporter(isMock: isMock, controller: controller)
        self.appUpdate = Self.makeAppUpdateModel(isMock: isMock)
        self.amllClient = Self.makeAMLLClient(isMock: isMock)
        self.musicLibraryBrowser.onWillBeginPlayback = { [weak self] in self?.clearVocabularyReturnContext() }
    }

    deinit {
        subscription?.cancel(); startupTask?.cancel(); mockClockTask?.cancel(); mockClockTask = nil
        searchTask?.cancel(); debounceTask?.cancel(); transportTask?.cancel()
        playbackTasks.values.forEach { $0.cancel() }
        lyricsRefreshTask?.cancel(); lyricsStoreChangesTask?.cancel(); importTask?.cancel()
        vocabularyAutoPauseTask?.cancel(); vocabularyAutoPauseActionTask?.cancel(); vocabularyReturnRestoreTask?.cancel()
    }

    // MARK: - 启动与权限

    // 失败后显示静态说明；显式重试或本地库变更可重查，旧结果按各自生命周期丢弃。

    func start() async {
        guard !isTerminating else { return }
        if startupTask == nil {
            // 独立任务不随某个窗口的 .task 取消；其他窗口等待同一初始化结果。
            startupTask = Task { [weak self] in
                guard let self, !self.isTerminating, !Task.isCancelled else { return }
                self.subscription = self.controller.subscribe { [weak self] _ in
                    Task { @MainActor in
                        guard let self, !self.isTerminating else { return }
                        // 回调跨入主线程时读取最新权威状态，避免排队中的旧采样倒灌。
                        self.applySnapshot(self.controller.snapshot())
                    }
                }
                // subscribe 不承诺回放初值；已暂停的歌曲也必须立即显示。
                self.applySnapshot(self.controller.snapshot())
                self.startMockClockIfNeeded()
                await self.setupLyricsServices()
                guard !self.isTerminating, !Task.isCancelled else { return }
                if self.setup == .loading { self.setup = .ready }
                self.startAppUpdate()
                // 歌单自动获取：就绪后跑一轮快照 diff（未启用则无操作）。
                await self.autoFetch?.refreshNow()
            }
        }
        await startupTask?.value
    }

    func applySnapshot(_ snapshot: PlaybackSnapshot, restartingClock: Bool = false) {
        guard !isTerminating else { return }
        let sameSession = snapshot.sessionEpoch == self.snapshot.sessionEpoch
        let ordered = sameSession && snapshot.seq > 0
        guard !ordered || snapshot.seq >= self.snapshot.seq else { return }
        let alreadyApplied = ordered && snapshot == self.snapshot
        if restartingClock || !sameSession || snapshot.trackKey != self.snapshot.trackKey {
            playbackClock = InterpolatedPlaybackClock()
        }
        if restartingClock || !alreadyApplied { playbackClock.apply(sample: Self.playbackSample(snapshot)) }
        guard !alreadyApplied else { return }
        if let expected = waitingForTransportChange, Self.didConfirmTransportChange(from: expected, to: snapshot) {
            waitingForTransportChange = nil
            if playbackMessage == Self.pendingTrackChangeMessage { playbackMessage = nil }
        }
        if let pendingSeek, !pendingSeek.matches(snapshot) || !Self.canSeek(snapshot, isMock: isMock) {
            self.pendingSeek = nil
            seekSequence += 1
        }
        if !sameSession || snapshot.trackEpoch != self.snapshot.trackEpoch
            || snapshot.trackKey != self.snapshot.trackKey {
            lyricsStudy?.dismissLinePopover(clearSelection: false)
        }
        self.snapshot = snapshot
        musicLibraryBrowser.reconcilePlaybackSnapshot(snapshot)
        artworkStore.handleTrackChange(snapshot, controller: controller)
        applyAutomationState(snapshot: snapshot)
        lyricsCoordinator?.update(snapshot: snapshot)
        lyricsPanel?.refreshLivePresentation()
        handleLyricsTrackChange(snapshot)
        evaluateABLoopIfNeeded(for: snapshot)
        evaluateVocabularyAutoPauseIfNeeded(for: snapshot)
    }

    /// 快照驱动的自动化权限状态（仅真实模式）。
    /// 被拒 → automationDenied；恢复无错误快照（用户重新授权后）→ ready。
    private func applyAutomationState(snapshot: PlaybackSnapshot) {
        guard !isMock else { return }
        if snapshot.errorCode == Self.permissionDeniedCode {
            setup = .automationDenied
        } else if snapshot.errorCode == nil, case .automationDenied = setup {
            setup = .ready
        }
    }

    // MARK: - 搜索（防抖 + 序号防旧覆盖新；仅 Mock 模式）

    private func scheduleSearch() {
        guard !isTerminating, searchService != nil else { return }
        debounceTask?.cancel()
        let query = searchText
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchSequence += 1
            results = []
            searchMessage = nil
            lastSearchHadNoResults = false
            isSearching = false
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms 防抖
            guard !Task.isCancelled else { return }
            await self?.runSearch(query: query)
        }
    }

    private func runSearch(query: String) async {
        guard let searchService else { return }
        searchSequence += 1
        let sequence = searchSequence
        isSearching = true
        searchMessage = nil
        lastSearchHadNoResults = false
        defer {
            if sequence == searchSequence {
                isSearching = false
            }
        }
        do {
            let found = try await searchService.searchSongs(term: query, limit: 25)
            // 旧响应不得覆盖新结果。
            guard sequence == searchSequence, !Task.isCancelled else { return }
            results = found
            lastSearchHadNoResults = found.isEmpty
            if found.isEmpty {
                searchMessage = "没有找到相关歌曲。"
            }
        } catch let error as CatalogSearchError {
            guard sequence == searchSequence else { return }
            if case .emptyTerm = error {
                results = []
            } else {
                searchMessage = searchErrorText(error)
            }
        } catch is CancellationError {
        } catch {
            guard sequence == searchSequence else { return }
            searchMessage = "搜索失败：\(String(describing: error))"
        }
    }

    // MARK: - 播放控制

    /// 点击结果行（仅 Mock 模式）：装载队列并播放（同一份结果作为队列）。
    func play(_ summary: SongSummary) {
        guard !isTerminating, searchService != nil else { return }
        clearVocabularyReturnContext()
        selectedSong = summary
        playbackMessage = nil
        let identities = results.map(\.identity)
        launchPlaybackTask { [weak self] in
            guard let self else { return }
            do {
                try await self.controller.setQueue(identities, startAt: summary.identity)
            } catch let error as PlaybackError {
                self.handlePlaybackError(error)
            } catch {
                self.playbackMessage = "播放失败：\(String(describing: error))"
            }
        }
    }

    func seek(toMs ms: Int64, expectedSnapshot: PlaybackSnapshot? = nil) {
        let expected = expectedSnapshot ?? snapshot
        let current = controller.snapshot()
        guard !isTerminating, !isChangingTrack, isCurrentTrack(expected),
              Self.canSeek(current, isMock: isMock) else { return }
        disarmVocabularyAutoPause()
        didAutoPauseVocabularyExample = false
        seekSequence += 1
        let sequence = seekSequence
        let target = min(max(ms, 0), max(current.durationMs ?? ms, 0))
        pendingSeek = SeekPresentation(sequence: sequence, positionMs: target, expected: expected)
        lyricsPanel?.refreshLivePresentation()
        playbackMessage = nil
        launchPlaybackTask { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingSeek?.sequence == sequence { self.pendingSeek = nil; self.lyricsPanel?.refreshLivePresentation() }
            }
            guard !self.isChangingTrack, sequence == self.seekSequence, self.isCurrentTrack(expected),
                  Self.canSeek(self.controller.snapshot(), isMock: self.isMock) else { return }
            let beforeCommand = self.controller.snapshot()
            do {
                try await self.controller.seek(positionMs: target, expected: expected)
                guard sequence == self.seekSequence, self.isCurrentTrack(expected) else { return }
                let confirmed = self.controller.snapshot()
                guard confirmed.seq > beforeCommand.seq || (self.isMock && confirmed.seq == 0) else {
                    self.playbackMessage = "跳转后尚未读到新的播放位置。"
                    return
                }
                // 命令读回同一位置也需重新计时；订阅可能已处理过这条权威快照。
                self.applySnapshot(confirmed, restartingClock: true)
                self.resumeLyricsAfterSeek(confirmed)
            } catch let error as PlaybackError {
                guard sequence == self.seekSequence, self.isCurrentTrack(expected) else { return }
                self.handlePlaybackError(error)
            } catch {
                guard !(error is CancellationError), sequence == self.seekSequence, self.isCurrentTrack(expected) else { return }
                self.playbackMessage = "跳转失败：\(String(describing: error))"
            }
        }
    }

    // MARK: 在线歌词获取、手动导入与链接导入（编排在 AppModel+LyricsFetch.swift）

    /// 在线获取弹窗呈现开关。
    @Published var isLyricsFetchPresented = false
    /// 获取流程状态（nil = 未打开；目标在创建时固定）。
    /// setter 为 internal：获取扩展（AppModel+LyricsFetch.swift）装配弹窗时写入。
    @Published var lyricsFetchModel: NeteaseLyricsFetchModel?
    /// 链接导入音频流程状态。
    @Published var audioLinkImportModel: AudioLinkImportModel?
}

extension AppModel {
    // 会话过期处理（切歌/播放路径）：自动化权限被拒会把状态机拉回
    // automationDenied，由状态区呈现「打开自动化权限设置」按钮（用户显式
    // 触发）；绝不自动循环重新弹窗。曲目不可用与超时各自有区分文案。
    func handlePlaybackError(_ error: PlaybackError) {
        switch error {
        case .unauthorized: setup = .automationDenied
        case .configurationMissing: setup = .failed("应用配置不可用")
        case .userCancelled: break
        case .musicNotRunning: playbackMessage = "「音乐」App 未运行：请打开音乐并选歌播放。"
        case .network: playbackMessage = "网络失败，请检查连接。"
        case .trackUnavailable: playbackMessage = "该曲目当前不可播放（可能需要订阅、已下架，或不在本机音乐库）。"
        case .initializationFailed(let reason): playbackMessage = "播放器初始化失败：\(reason)"
        case .unknown(let raw): playbackMessage = "播放失败：\(raw)"
        }
    }

    // MARK: - 歌词面板与导入

    /// 构建（一次性）本地歌词库与歌词服务。失败不假成功：面板显示不可用空态。
    /// （async：打开入口先做 best-effort 的升级前备份，见 LyricsDatabase.makeStore。）
    /// 服务全家的构建与保存位置切换的重建见 AppModel+LyricsStorage.swift。
    private func setupLyricsServices() async {
        guard lyricsPanel == nil else { return }
        do {
            let database = try await makeLyricsDatabase()
            guard !isTerminating, !Task.isCancelled else { return }
            lyricsStore = database.store
            lyricsDatabaseDirectory = database.directory
            installLyricsServiceGraph(store: database.store, note: database.locationDescription)
        } catch {
            lyricsStore = nil
            lyricsDatabaseDirectory = nil
            lyricsDatabaseNote = "本地歌词库初始化失败：\(ErrorText.describe(error))"
            // 面板仍可用：显示不可用空态（不假造可用状态）；无协调器。
            lyricsPanel = LyricsPanelModel(store: nil)
        }
        refreshLyricsPanel()
    }

    /// 切歌或重新装载（曲目键或 epoch 变化）时才刷新歌词面板；
    /// 播放时间变化不触发任何查询（时间同步由协调器按快照整查完成）。
    private func handleLyricsTrackChange(_ snapshot: PlaybackSnapshot) {
        guard snapshot.trackKey == lastLyricsTrackKey, snapshot.trackEpoch == lastLyricsEpoch else {
            lastLyricsTrackKey = snapshot.trackKey
            lastLyricsEpoch = snapshot.trackEpoch
            refreshLyricsPanel()
            return
        }
    }

    /// 保存位置切换后清除曲目缓存，强制当前歌曲从新库重新装载。
    /// internal：供 AppModel+LyricsStorage.swift 调用。
    func resetLyricsTrackCache() {
        lastLyricsTrackKey = nil
        lastLyricsEpoch = nil
    }

    /// 按当前曲目与面板刷新，供本地库变更、切歌和手动重试使用。
    func refreshLyricsPanel() {
        guard !isTerminating, let panel = lyricsPanel else { return }
        let trackKey = currentTrackKey
        let epoch = snapshot.trackEpoch
        lyricsRefreshTask?.cancel()
        lyricsRefreshTask = Task { [weak self, weak panel] in
            guard let self, let panel, !self.isTerminating, !Task.isCancelled,
                  self.lyricsPanel === panel, self.currentTrackKey == trackKey,
                  self.snapshot.trackEpoch == epoch else { return }
            await panel.refresh(trackKey: trackKey, trackEpoch: epoch)
        }
    }

    /// 能否发起在线获取（与导入同门槛：有明确曲目键且导入服务可用）。
    var canBeginOnlineFetch: Bool { importFlow != nil && currentTrackKey != nil }

    /// 同步失效与取消先于清理，防止退出等待期间再发起播放或自动获取。
    func prepareForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        subscription?.cancel(); subscription = nil
        startupTask?.cancel(); mockClockTask?.cancel(); mockClockTask = nil
        searchSequence += 1; seekSequence += 1; transportSequence += 1
        searchTask?.cancel(); debounceTask?.cancel(); transportTask?.cancel()
        playbackTasks.values.forEach { $0.cancel() }; playbackTasks.removeAll()
        lyricsRefreshTask?.cancel(); lyricsStoreChangesTask?.cancel(); importTask?.cancel()
        clearVocabularyReturnContext()
        pendingPostImportTapSyncDocumentId = nil
        autoFetch?.invalidateCurrentRun(); playlistBatchLyrics?.invalidate()
        lyricsFetchModel?.cancel(); audioLinkImportModel?.cancelImport()
        aiStudyPreviewModel?.invalidate(); aiStudyPreviewModel = nil
        aiKeyPointsModel?.invalidate(); aiKeyPointsModel = nil
        lyricsStudy?.invalidate(); appleMusicLyricsSync.invalidate(); terminateAppUpdate()
        lyricsPanel?.setAutoScrollSuspended(true)
        artworkStore.handleTrackChange(PlaybackSnapshot(), controller: controller)
        musicLibraryBrowser.cancelForTermination(); playbackOptions.cancel()
        isChangingTrack = true; waitingForTransportChange = nil; pendingSeek = nil
        controller.dispose()
    }
}
