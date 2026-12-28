import Foundation
import ShinAIProvider
import ShinAppServices
import ShinLyricsProvider

// 在线歌词获取状态机，负责手动获取流程（统一歌词库：AMLL 逐字库 + 网易云 + LRCLIB，以及 DeepSeek 网页搜索）。
// - 只负责「搜索 → 候选展示 → 取词 → 交付导入预览」；解析/校验/确认
//   一律交回既有导入流程（用户看到熟悉的预览再决定是否写库）；
// - 世代号（generation / amllRefreshGeneration / webSearchGeneration）与显式任务取消共同丢弃被取代的旧结果；
// - 真实模式默认在「歌词库 / 全部来源」中优先推送 AMLL 逐字候选并并发搜索网易云，双空时自动回退 LRCLIB；Mock 模式零网络。

@MainActor
final class NeteaseLyricsFetchModel: ObservableObject {

    enum SheetMode: String, CaseIterable, Identifiable, Equatable, Sendable {
        case library
        case webSearch

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .library: return "歌词库"
            case .webSearch: return "DeepSeek 网页搜索"
            }
        }
    }

    enum Phase: Equatable {
        case idle
        case searching
        case candidates([RankedOnlineCandidate])
        case fetching(OnlineLyricsCandidate)
        /// 取词完成（已交回导入流程），本 sheet 应关闭。
        case delivered
    }

    enum WebLyricsSearchPhase: Equatable {
        case idle
        case searching
        case results([AIWebLyricsSearchResult])
        case fetching(AIWebLyricsSearchResult)
    }

    @Published var activeMode: SheetMode = .library {
        didSet {
            if activeMode == .webSearch {
                cancelCandidateProbing()
            }
        }
    }
    @Published private(set) var searchScope: LyricsSearchScope = .all
    @Published private(set) var phase: Phase = .idle
    /// 搜索词（预填去除末尾括号附注的当前曲目标题，可改）。
    @Published var queryTitle = ""
    @Published var queryArtist = ""
    /// 可恢复错误说明（中文）；nil = 无错误。
    @Published var alertMessage: String?
    /// 自动查询改写或网易云异常回退时的轻量说明；nil = 未触发。
    @Published private(set) var searchFallbackNote: String?
    /// 是否已实际发起过非空歌名的歌词库查询（区分空词校验提示与真实搜词失败）。
    @Published private(set) var hasAttemptedLibrarySearch = false
    /// AI 推测的原曲搜索建议列表（仅用户主动点击触发；扩展写入）。
    @Published var aiSuggestions: [AISearchQuerySuggestion] = []
    @Published var isSuggestingWithAI = false
    @Published var aiSuggestionError: String?
    @Published var aiSuggestionNeedsSettings = false
    /// DeepSeek 网页搜索状态（由 NeteaseLyricsFetchModel+WebSearch.swift 驱动）。
    @Published var webSearchPhase: WebLyricsSearchPhase = .idle
    @Published var webSearchError: String?
    @Published var webSearchNeedsSettings = false
    /// AMLL 索引缓存状态与刷新进度（由 NeteaseLyricsFetchModel+AMLL.swift 与搜索流程协同维护）。
    @Published var amllIndexStatus: AMLLIndexStatus?
    @Published var amllUsedOfflineFallback = false
    @Published var isRefreshingAMLLIndex = false
    @Published var preferredNeteaseSongId: Int64?
    /// 候选打轴质量核验结果缓存（同弹窗会话切源复用，关闭/取消时清空）。
    @Published private(set) var candidateQualities: [String: CandidateTimingQuality] = [:]
    /// 是否正在后台渐进核验前列网易云候选的打轴质量。
    @Published private(set) var isProbingCandidateQuality = false
    /// 目标歌曲的本地信息（打分基准；打开时固定，不随播放变化）。
    let matchQuery: LyricsMatchQuery
    /// 导入目标（固定；取词完成后交给 ImportFlowModel 开会话）。
    let target: ImportSessionTarget
    let isMock: Bool
    let albumHint: String?
    let preferredNeteaseSongIdResolver: (@Sendable () async -> Int64?)?
    var hasResolvedPreferredNeteaseSongId = false
    /// 取词完成回调：统一载荷（原文/译文/来源注记）→ 宿主转入导入预览。
    var onDelivered: ((FetchedLyricsDelivery) -> Void)?

    /// 离线日语罗马音转假名搜索建议（纯本地计算，零网络）。
    var offlineKanaSuggestions: [String] {
        JapaneseRomajiTransliterator.suggestedKanaQueries(for: queryTitle)
    }

    /// 网页搜索是否正处于搜索或提取阶段。
    var isWebSearchBusy: Bool {
        switch webSearchPhase {
        case .searching, .fetching: return true
        case .idle, .results: return false
        }
    }

    /// 是否正在从任意通道获取歌词正文（含歌词库或网页提取）。
    var isFetchingAnyLyrics: Bool {
        if case .fetching = phase { return true }
        if case .fetching = webSearchPhase { return true }
        return false
    }

    let service: any LyricsFetchServicing
    let aiClient: (any AIStudyProviding)?
    let webLyricsClient: (any AIWebLyricsProviding)?
    let settingsStore: AIServiceSettingsStore
    let credentialStore: any AICredentialStoring
    private(set) var generation = 0
    private var activeSearchTask: Task<Void, Never>?
    var aiSuggestionGeneration = 0
    var aiSuggestionTask: Task<Void, Never>?
    var webSearchGeneration = 0
    var webSearchTask: Task<Void, Never>?
    var amllRefreshGeneration = 0
    var amllRefreshTask: Task<Void, Never>?
    var prefetchedPayloads: [String: OnlineLyricsPayload] = [:]
    var probeTask: Task<Void, Never>?
    var probeGeneration = 0
    var lastQueryForRanking: LyricsMatchQuery?
    let maxNeteaseQualityProbeCount: Int

    init(
        service: any LyricsFetchServicing,
        matchQuery: LyricsMatchQuery,
        target: ImportSessionTarget,
        isMock: Bool = false,
        preferredNeteaseSongId: Int64? = nil,
        albumHint: String? = nil,
        preferredNeteaseSongIdResolver: (@Sendable () async -> Int64?)? = nil,
        aiClient: (any AIStudyProviding)? = nil,
        webLyricsClient: (any AIWebLyricsProviding)? = nil,
        settingsStore: AIServiceSettingsStore = AIServiceSettingsStore(),
        credentialStore: (any AICredentialStoring)? = nil,
        maxNeteaseQualityProbeCount: Int = 0
    ) {
        self.service = service
        self.matchQuery = matchQuery
        self.target = target
        self.isMock = isMock
        self.preferredNeteaseSongId = preferredNeteaseSongId
        self.albumHint = albumHint
        self.preferredNeteaseSongIdResolver = preferredNeteaseSongIdResolver
        self.hasResolvedPreferredNeteaseSongId = preferredNeteaseSongId != nil || preferredNeteaseSongIdResolver == nil
        self.aiClient = aiClient
        self.webLyricsClient = webLyricsClient
        self.settingsStore = settingsStore
        self.credentialStore = credentialStore
            ?? (isMock ? InMemoryAICredentialStore() : SystemKeychainCredentialStore())
        self.maxNeteaseQualityProbeCount = maxNeteaseQualityProbeCount
        queryTitle = Self.prefilledTitle(matchQuery.title)
        queryArtist = matchQuery.artist ?? ""
    }

    private var canStartLibrarySearch: Bool {
        guard phase != .delivered else { return false }
        if case .fetching = phase { return false }
        return true
    }

    // MARK: - 歌词库搜索

    /// 首次打开弹窗时自动按当前默认来源发起一次歌词库搜索（多次调用幂等）。
    func startInitialSearchIfNeeded() {
        guard activeMode == .library,
              phase == .idle,
              !hasAttemptedLibrarySearch,
              !queryTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        _ = startLibrarySearch()
    }

    /// 在主线程同步启动歌词库搜索（首帧即切入 `.searching`）。
    @discardableResult
    func startLibrarySearch(forceRefreshAMLLIndex: Bool = false) -> Task<Void, Never>? {
        guard canStartLibrarySearch else { return nil }
        cancelCandidateProbing()

        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            activeSearchTask?.cancel()
            activeSearchTask = nil
            generation += 1
            isRefreshingAMLLIndex = false
            phase = .idle
            searchFallbackNote = nil
            hasAttemptedLibrarySearch = false
            alertMessage = OnlineLyricsError.emptyQuery.userMessage
            return nil
        }

        cancelAMLLRefresh()
        activeSearchTask?.cancel()
        generation += 1
        let currentGeneration = generation
        let selectedScope = searchScope
        hasAttemptedLibrarySearch = true
        phase = .searching
        alertMessage = nil
        searchFallbackNote = nil
        amllUsedOfflineFallback = false
        isRefreshingAMLLIndex = forceRefreshAMLLIndex

        let query = LyricsMatchQuery(
            title: title, artist: artist.isEmpty ? nil : artist, durationMs: matchQuery.durationMs
        )
        let searchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if currentGeneration == self.generation {
                    self.activeSearchTask = nil
                    self.isRefreshingAMLLIndex = false
                }
            }
            let outcome = await self.searchWithFallback(
                title: title,
                artist: artist,
                query: query,
                scope: selectedScope,
                forceRefreshAMLLIndex: forceRefreshAMLLIndex,
                generation: currentGeneration
            )
            guard currentGeneration == self.generation, !Task.isCancelled else { return }

            self.searchFallbackNote = outcome.fallbackNote
            if let terminalError = outcome.terminalError, outcome.ranked.isEmpty {
                self.phase = .idle
                self.alertMessage = terminalError
            } else if outcome.ranked.isEmpty {
                self.phase = .idle
                self.alertMessage = OnlineLyricsError.noResults.userMessage
            } else {
                self.lastQueryForRanking = query
                self.populatePrefetchedQualities(for: outcome.ranked)
                let sorted = self.rerankCandidatesWithQuality(outcome.ranked, query: query)
                self.phase = .candidates(sorted)
                self.scheduleCandidateQualityProbe(
                    for: sorted,
                    baseRanked: outcome.ranked,
                    searchGeneration: currentGeneration,
                    query: query
                )
            }
        }
        activeSearchTask = searchTask
        return searchTask
    }

    func search(forceRefreshAMLLIndex: Bool = false) async {
        guard let searchTask = startLibrarySearch(forceRefreshAMLLIndex: forceRefreshAMLLIndex) else { return }
        await withTaskCancellationHandler {
            await searchTask.value
        } onCancel: {
            searchTask.cancel()
        }
    }

    // MARK: - 取词交付

    /// 用户选定歌词库候选（AMLL 逐字库 / 网易云 / LRCLIB）：取词 → 构造统一交付载荷 → 交回导入流程。
    func deliver(_ ranked: RankedOnlineCandidate) async {
        guard case let .candidates(candidates) = phase else { return }
        cancelCandidateProbing()
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        let currentGeneration = generation

        if candidateQualities[ranked.candidate.id]?.hasNoLyrics == true {
            alertMessage = OnlineLyricsError.noLyrics.userMessage
            return
        }
        if let cachedPayload = prefetchedPayloads[ranked.candidate.id] {
            alertMessage = nil
            markDelivered(makeDelivery(from: cachedPayload, candidate: ranked.candidate))
            return
        }

        phase = .fetching(ranked.candidate)
        alertMessage = nil
        do {
            let payload = try await service.fetchOnlineLyrics(for: ranked.candidate)
            guard currentGeneration == generation else { return }
            markDelivered(makeDelivery(from: payload, candidate: ranked.candidate))
        } catch {
            guard currentGeneration == generation else { return }
            if Self.isNoLyricsError(error) {
                candidateQualities[ranked.candidate.id] = .noLyrics
                let updated = lastQueryForRanking.map { rerankCandidatesWithQuality(candidates, query: $0) } ?? candidates
                phase = .candidates(updated)
            } else {
                // 失败回到候选列表（会话内容还在，可直接换候选重试）。
                phase = .candidates(candidates)
            }
            alertMessage = LyricsMultiSourceHelper.describeError(error, action: "获取歌词失败")
        }
    }

    /// 供歌词库与 DeepSeek 网页搜索共用的交付出口（防重入并立即收口进行中的任务）。
    func markDelivered(_ delivery: FetchedLyricsDelivery) {
        guard phase != .delivered else { return }
        cancelCandidateProbing()
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        cancelAMLLRefresh()
        webSearchGeneration += 1
        webSearchTask?.cancel()
        webSearchTask = nil
        phase = .delivered
        onDelivered?(delivery)
    }

    /// 关闭/取消：丢弃一切进行中的结果（歌词库、候选核验、AMLL 索引刷新、AI 建议与网页搜索一并清理）。
    func cancel() {
        cancelCandidateProbing()
        candidateQualities = [:]
        prefetchedPayloads = [:]
        lastQueryForRanking = nil
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        aiSuggestionGeneration += 1
        aiSuggestionTask?.cancel()
        aiSuggestionTask = nil
        isSuggestingWithAI = false
        aiSuggestionError = nil
        aiSuggestionNeedsSettings = false
        cancelAMLLRefresh()
        amllUsedOfflineFallback = false
        cancelWebSearch()
        hasAttemptedLibrarySearch = false
        phase = .idle
        alertMessage = nil
        searchFallbackNote = nil
    }

    func setCandidateQuality(_ quality: CandidateTimingQuality, for candidateId: String) {
        candidateQualities[candidateId] = quality
    }

    func setProbingCandidateQuality(_ probing: Bool) {
        if isProbingCandidateQuality != probing {
            isProbingCandidateQuality = probing
        }
    }

    func applyProbedCandidates(_ resorted: [RankedOnlineCandidate], expectedSearchGeneration: Int) {
        guard expectedSearchGeneration == generation, case let .candidates(current) = phase else { return }
        if resorted != current {
            phase = .candidates(resorted)
        }
    }
}

extension NeteaseLyricsFetchModel {
    /// 填入建议关键词并立刻搜索。
    func applySuggestionAndSearch(
        title: String,
        artist: String? = nil,
        replaceArtist: Bool = false
    ) async {
        guard canStartLibrarySearch else { return }
        queryTitle = title
        if let artist {
            let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty || replaceArtist {
                queryArtist = trimmed
            }
        } else if replaceArtist {
            queryArtist = ""
        }
        await search()
    }

    /// 清空歌手字段，仅按当前歌名重新搜索。
    func searchTitleOnly() async {
        guard canStartLibrarySearch else { return }
        queryArtist = ""
        await search()
    }

    /// 切换歌词库来源；仅在已搜索过或正处于搜索/候选态时按新来源重搜，取词与交付态不允许切换。
    func selectSearchScope(_ scope: LyricsSearchScope) async {
        guard scope != searchScope else { return }
        let shouldRerun: Bool
        switch phase {
        case .delivered, .fetching:
            return
        case .searching, .candidates:
            shouldRerun = true
        case .idle:
            shouldRerun = hasAttemptedLibrarySearch
        }
        searchScope = scope
        if scope == .amllTtmlDb {
            loadAMLLIndexStatusIfNeeded()
        }
        guard shouldRerun else { return }
        await search()
    }

    /// 切换至「全部来源」并按当前关键词搜索；已在全部来源搜索中时幂等返回。
    func switchToAllSourcesAndSearch() async {
        switch phase {
        case .delivered, .fetching:
            return
        case .searching:
            guard searchScope != .all else { return }
        case .idle, .candidates:
            break
        }
        searchScope = .all
        await search()
    }

    /// 一键切换至 LRCLIB 并按当前关键词搜索；已在 LRCLIB 搜索中时幂等返回。
    func switchToLRCLibAndSearch() async {
        switch phase {
        case .delivered, .fetching:
            return
        case .searching:
            guard searchScope != .lrclib else { return }
        case .idle, .candidates:
            break
        }
        searchScope = .lrclib
        await search()
    }

    /// 清理标题末尾括号附注（如 `(Live)`、`[Remaster]`）；纯括号标题保留原样。
    static func prefilledTitle(_ title: String) -> String {
        let original = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = original
        while let annotationStart = trailingAnnotationStart(in: result) {
            result = String(result[..<annotationStart]).trimmingCharacters(in: .whitespacesAndNewlines)
            // 只有括号的标题仍可由用户直接搜索，不能回填成空白。
            if result.isEmpty { return original }
        }
        return result
    }
}

private extension NeteaseLyricsFetchModel {
    func makeDelivery(
        from payload: OnlineLyricsPayload,
        candidate: OnlineLyricsCandidate
    ) -> FetchedLyricsDelivery {
        let trimmedTitle = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let provenance = FetchProvenance(
            provider: candidate.source.rawValue,
            externalRef: candidate.externalRef,
            matchKind: .userConfirmed,
            queryTitle: trimmedTitle.isEmpty ? matchQuery.title : trimmedTitle,
            queryArtist: trimmedArtist.isEmpty ? nil : trimmedArtist
        )
        return FetchedLyricsDelivery(
            originalLRC: payload.originalLRC,
            translatedLRC: payload.translatedLRC,
            provenance: provenance,
            format: payload.format,
            romanizedLRC: payload.romanizedLRC,
            fallbackLRC: payload.fallbackLRC,
            fallbackTranslatedLRC: payload.fallbackTranslatedLRC
        )
    }

    // 标题附注的标点配对规则，不依赖歌名或版本关键词。
    static let annotationBrackets: [Character: Character] = [")": "(", "]": "[", "）": "（", "］": "［"]

    static func trailingAnnotationStart(in title: String) -> String.Index? {
        guard let last = title.last, annotationBrackets[last] != nil else { return nil }
        var expectedOpenings: [Character] = []
        for index in title.indices.reversed() {
            let character = title[index]
            if let opening = annotationBrackets[character] {
                expectedOpenings.append(opening)
            } else if annotationBrackets.values.contains(character) {
                guard expectedOpenings.popLast() == character else { return nil }
                if expectedOpenings.isEmpty { return index }
            }
        }
        return nil
    }
}
