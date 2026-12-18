import Foundation
import ShinAIProvider
import ShinAppServices
import ShinLyricsProvider

// 在线歌词获取状态机，负责手动获取流程（歌词库搜索 + DeepSeek 网页搜索）。
// - 只负责「搜索 → 候选展示 → 取词 → 交付导入预览」；解析/校验/确认
//   一律交回既有导入流程（用户看到熟悉的预览再决定是否写库）；
// - 世代号（generation / webSearchGeneration）与显式任务取消共同丢弃被取代的旧结果；
// - 真实模式走网易云 + LRCLIB（以及可选 DeepSeek 网页搜索）；Mock 模式走原创虚构数据，零网络。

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

    @Published var activeMode: SheetMode = .library
    @Published private(set) var searchScope: LyricsSearchScope = .netease
    @Published private(set) var phase: Phase = .idle
    /// 搜索词（预填去除末尾括号附注的当前曲目标题，可改）。
    @Published var queryTitle = ""
    @Published var queryArtist = ""
    /// 可恢复错误说明（中文）；nil = 无错误。
    @Published var alertMessage: String?
    /// 自动回退或单源未命中时的轻量说明；nil = 未触发。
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
    /// 目标歌曲的本地信息（打分基准；打开时固定，不随播放变化）。
    let matchQuery: LyricsMatchQuery
    /// 导入目标（固定；取词完成后交给 ImportFlowModel 开会话）。
    let target: ImportSessionTarget
    let isMock: Bool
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

    /// 是否正在从任意通道获取歌词正文（含歌词库取词或网页提取）。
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

    init(
        service: any LyricsFetchServicing,
        matchQuery: LyricsMatchQuery,
        target: ImportSessionTarget,
        isMock: Bool = false,
        aiClient: (any AIStudyProviding)? = nil,
        webLyricsClient: (any AIWebLyricsProviding)? = nil,
        settingsStore: AIServiceSettingsStore = AIServiceSettingsStore(),
        credentialStore: (any AICredentialStoring)? = nil
    ) {
        self.service = service
        self.matchQuery = matchQuery
        self.target = target
        self.isMock = isMock
        self.aiClient = aiClient
        self.webLyricsClient = webLyricsClient
        self.settingsStore = settingsStore
        self.credentialStore = credentialStore
            ?? (isMock ? InMemoryAICredentialStore() : SystemKeychainCredentialStore())
        queryTitle = Self.prefilledTitle(matchQuery.title)
        queryArtist = matchQuery.artist ?? ""
    }

    /// 仅在打开弹窗时清理附注；原始目标及用户后续输入保持原样。
    private static func prefilledTitle(_ title: String) -> String {
        let original = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = original
        while let annotationStart = trailingAnnotationStart(in: result) {
            result = String(result[..<annotationStart]).trimmingCharacters(in: .whitespacesAndNewlines)
            // 只有括号的标题仍可由用户直接搜索，不能回填成空白。
            if result.isEmpty { return original }
        }
        return result
    }

    // 标题附注的标点配对规则，不依赖歌名或版本关键词。
    private static let annotationBrackets: [Character: Character] = [")": "(", "]": "[", "）": "（", "］": "［"]

    private static func trailingAnnotationStart(in title: String) -> String.Index? {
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

    private var canStartLibrarySearch: Bool {
        guard phase != .delivered else { return false }
        if case .fetching = phase { return false }
        return true
    }

    // MARK: - 歌词库搜索

    func search() async {
        guard canStartLibrarySearch else { return }

        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            activeSearchTask?.cancel()
            activeSearchTask = nil
            generation += 1
            phase = .idle
            searchFallbackNote = nil
            hasAttemptedLibrarySearch = false
            alertMessage = OnlineLyricsError.emptyQuery.userMessage
            return
        }

        activeSearchTask?.cancel()
        generation += 1
        let currentGeneration = generation
        let selectedSources = searchScope.sources
        hasAttemptedLibrarySearch = true
        phase = .searching
        alertMessage = nil
        searchFallbackNote = nil

        let query = LyricsMatchQuery(
            title: title, artist: artist.isEmpty ? nil : artist, durationMs: matchQuery.durationMs
        )
        let searchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if currentGeneration == self.generation {
                    self.activeSearchTask = nil
                }
            }
            let outcome = await self.searchWithFallback(
                title: title,
                artist: artist,
                query: query,
                sources: selectedSources,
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
                self.phase = .candidates(outcome.ranked)
            }
        }
        activeSearchTask = searchTask
        await withTaskCancellationHandler {
            await searchTask.value
        } onCancel: {
            searchTask.cancel()
        }
    }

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
        guard shouldRerun else { return }
        await search()
    }

    /// 一键切换至 LRCLIB 备选并按当前关键词搜索；已在 LRCLIB 搜索中时幂等返回。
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

    // MARK: - 取词交付

    /// 用户选定歌词库候选：取词 → 构造统一交付载荷 → 交回导入流程。
    func deliver(_ ranked: RankedOnlineCandidate) async {
        guard case let .candidates(candidates) = phase else { return }
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        let currentGeneration = generation
        phase = .fetching(ranked.candidate)
        alertMessage = nil
        do {
            let payload = try await service.fetchOnlineLyrics(for: ranked.candidate)
            guard currentGeneration == generation else { return }
            let trimmedArtist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            let provenance = FetchProvenance(
                provider: ranked.candidate.source.rawValue,
                externalRef: ranked.candidate.externalRef,
                matchKind: .userConfirmed,
                queryTitle: queryTitle,
                queryArtist: trimmedArtist.isEmpty ? nil : trimmedArtist
            )
            let delivery = FetchedLyricsDelivery(
                originalLRC: payload.originalLRC, translatedLRC: payload.translatedLRC, provenance: provenance
            )
            markDelivered(delivery)
        } catch {
            guard currentGeneration == generation else { return }
            // 失败回到候选列表（会话内容还在，可直接换候选重试）。
            phase = .candidates(candidates)
            alertMessage = LyricsMultiSourceHelper.describeError(error, action: "获取歌词失败")
        }
    }

    /// 供歌词库与 DeepSeek 网页搜索共用的交付出口（防重入并立即收口进行中的任务）。
    func markDelivered(_ delivery: FetchedLyricsDelivery) {
        guard phase != .delivered else { return }
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        webSearchGeneration += 1
        webSearchTask?.cancel()
        webSearchTask = nil
        phase = .delivered
        onDelivered?(delivery)
    }

    /// 关闭/取消：丢弃一切进行中的结果（歌词库、AI 建议与网页搜索一并清理）。
    func cancel() {
        activeSearchTask?.cancel()
        activeSearchTask = nil
        generation += 1
        aiSuggestionGeneration += 1
        aiSuggestionTask?.cancel()
        aiSuggestionTask = nil
        isSuggestingWithAI = false
        aiSuggestionError = nil
        aiSuggestionNeedsSettings = false
        cancelWebSearch()
        hasAttemptedLibrarySearch = false
        phase = .idle
        alertMessage = nil
        searchFallbackNote = nil
    }
}
