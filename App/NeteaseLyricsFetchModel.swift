import Foundation
import ShinAIProvider
import ShinAppServices
import ShinLyricsProvider

// 在线歌词获取状态机，负责手动获取流程（歌词库搜索 + DeepSeek 网页搜索）。
// - 只负责「搜索 → 候选展示 → 取词 → 交付导入预览」；解析/校验/确认
//   一律交回既有导入流程（用户看到熟悉的预览再决定是否写库）；
// - 世代号（generation / webSearchGeneration）分别丢弃被取消或被取代的旧结果；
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
    @Published var searchScope: LyricsSearchScope = .all
    @Published private(set) var phase: Phase = .idle
    /// 搜索词（预填去除末尾括号附注的当前曲目标题，可改）。
    @Published var queryTitle = ""
    @Published var queryArtist = ""
    /// 可恢复错误说明（中文）；nil = 无错误。
    @Published var alertMessage: String?
    /// 自动回退或单源未命中时的轻量说明；nil = 未触发。
    @Published private(set) var searchFallbackNote: String?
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
    private var generation = 0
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

    // MARK: - 歌词库搜索

    func search() async {
        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = queryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            alertMessage = OnlineLyricsError.emptyQuery.userMessage
            return
        }
        generation += 1
        let currentGeneration = generation
        let selectedSources = searchScope.sources
        phase = .searching
        alertMessage = nil
        searchFallbackNote = nil

        let query = LyricsMatchQuery(
            title: title,
            artist: artist.isEmpty ? nil : artist,
            durationMs: matchQuery.durationMs
        )
        let outcome = await searchWithFallback(
            title: title,
            artist: artist,
            query: query,
            sources: selectedSources,
            generation: currentGeneration
        )
        guard currentGeneration == generation else { return }

        searchFallbackNote = outcome.fallbackNote
        if let terminalError = outcome.terminalError, outcome.ranked.isEmpty {
            phase = .idle
            alertMessage = terminalError
        } else if outcome.ranked.isEmpty {
            phase = .idle
            alertMessage = OnlineLyricsError.noResults.userMessage
        } else {
            phase = .candidates(outcome.ranked)
        }
    }

    /// 填入建议关键词并立刻搜索。
    func applySuggestionAndSearch(
        title: String,
        artist: String? = nil,
        replaceArtist: Bool = false
    ) async {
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
        queryArtist = ""
        await search()
    }

    // MARK: - 取词交付

    /// 用户选定歌词库候选：取词 → 构造统一交付载荷 → 交回导入流程。
    func deliver(_ ranked: RankedOnlineCandidate) async {
        guard case let .candidates(candidates) = phase else { return }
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
                originalLRC: payload.originalLRC,
                translatedLRC: payload.translatedLRC,
                provenance: provenance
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
        generation += 1
        webSearchGeneration += 1
        webSearchTask?.cancel()
        webSearchTask = nil
        phase = .delivered
        onDelivered?(delivery)
    }

    /// 关闭/取消：丢弃一切进行中的结果（歌词库、AI 建议与网页搜索一并清理）。
    func cancel() {
        generation += 1
        aiSuggestionGeneration += 1
        aiSuggestionTask?.cancel()
        aiSuggestionTask = nil
        isSuggestingWithAI = false
        aiSuggestionError = nil
        aiSuggestionNeedsSettings = false
        cancelWebSearch()
        phase = .idle
        alertMessage = nil
        searchFallbackNote = nil
    }
}

private extension NeteaseLyricsFetchModel {
    struct SearchOutcome {
        let ranked: [RankedOnlineCandidate]
        let fallbackNote: String?
        let terminalError: String?
    }

    struct FallbackQuery {
        let query: String
        let title: String
        let artist: String?
    }

    struct FallbackSearchContext {
        let title: String
        let artist: String
        let primaryKeyword: String
        let query: LyricsMatchQuery
        let sources: [LyricsProviderSource]
        let generation: Int
    }

    struct CandidateAccumulator {
        var merged: [OnlineLyricsCandidate] = []
        var seenIds: Set<String> = []
        var ranked: [RankedOnlineCandidate] = []

        @discardableResult
        mutating func append(_ incoming: [OnlineLyricsCandidate]) -> Bool {
            var added = false
            for candidate in incoming where seenIds.insert(candidate.id).inserted {
                merged.append(candidate)
                added = true
            }
            return added
        }

        mutating func rerank(query: LyricsMatchQuery) {
            ranked = LyricsMatchRanker.rankOnline(candidates: merged, query: query)
        }
    }

    static let cancelledOutcome = SearchOutcome(ranked: [], fallbackNote: nil, terminalError: nil)

    func searchWithFallback(
        title: String,
        artist: String,
        query: LyricsMatchQuery,
        sources: [LyricsProviderSource],
        generation currentGeneration: Int
    ) async -> SearchOutcome {
        let keyword = artist.isEmpty ? title : "\(title) \(artist)"
        let batches = await LyricsMultiSourceHelper.fetchBatches(
            service: service,
            sources: sources,
            query: keyword,
            title: title,
            artist: artist.isEmpty ? nil : artist
        )
        guard currentGeneration == generation else { return Self.cancelledOutcome }

        var accumulator = CandidateAccumulator()
        for batch in batches {
            accumulator.append(batch.candidates)
        }
        accumulator.rerank(query: query)

        let fatalSources = Set(batches.compactMap { batch -> LyricsProviderSource? in
            guard let error = batch.error, !LyricsMultiSourceHelper.isNoResultsError(error) else { return nil }
            return batch.source
        })
        let fallbackSources = sources.filter { !fatalSources.contains($0) }
        var notes: [String] = []

        if !fallbackSources.isEmpty {
            let context = FallbackSearchContext(
                title: title,
                artist: artist,
                primaryKeyword: keyword,
                query: query,
                sources: fallbackSources,
                generation: currentGeneration
            )
            if let kanaNote = await runKanaFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(kanaNote)
            }
            guard currentGeneration == generation else { return Self.cancelledOutcome }

            if let titleOnlyNote = await runTitleOnlyFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(titleOnlyNote)
            }
            guard currentGeneration == generation else { return Self.cancelledOutcome }
        }

        if let partialNote = LyricsMultiSourceHelper.partialFailureNote(
            batches: batches,
            merged: accumulator.merged
        ) {
            notes.append(partialNote)
        }

        let terminalError = accumulator.merged.isEmpty
            ? LyricsMultiSourceHelper.terminalErrorMessage(from: batches) : nil
        let combinedNote = notes.isEmpty ? nil : notes.joined(separator: "；")
        return SearchOutcome(
            ranked: accumulator.ranked,
            fallbackNote: combinedNote,
            terminalError: terminalError
        )
    }

    func runKanaFallbackIfNeeded(
        context: FallbackSearchContext,
        accumulator: inout CandidateAccumulator
    ) async -> String? {
        guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }),
              let kana = JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji(context.title) else {
            return nil
        }
        var note: String?
        let kanaQueries = Self.kanaFallbackQueries(
            kana: kana,
            artist: context.artist,
            primaryKeyword: context.primaryKeyword
        )
        for fallback in kanaQueries {
            guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) else { break }
            let batches = await LyricsMultiSourceHelper.fetchBatches(
                service: service,
                sources: context.sources,
                query: fallback.query,
                title: fallback.title,
                artist: fallback.artist
            )
            guard context.generation == generation else { return nil }
            var added = false
            for batch in batches where accumulator.append(batch.candidates) {
                added = true
            }
            if added {
                note = "已自动补充搜索假名「\(fallback.query)」的候选"
                accumulator.rerank(query: context.query)
            }
        }
        return note
    }

    func runTitleOnlyFallbackIfNeeded(
        context: FallbackSearchContext,
        accumulator: inout CandidateAccumulator
    ) async -> String? {
        guard !Self.hasTitleHit(accumulator.ranked),
              !context.artist.isEmpty,
              !accumulator.ranked.contains(where: {
                  $0.score.artistExact || $0.score.artistTransliterationMatch
              }) else {
            return nil
        }
        let batches = await LyricsMultiSourceHelper.fetchBatches(
            service: service,
            sources: context.sources,
            query: context.title,
            title: context.title,
            artist: nil
        )
        guard context.generation == generation else { return nil }
        var added = false
        for batch in batches where accumulator.append(batch.candidates) {
            added = true
        }
        if added {
            accumulator.rerank(query: context.query)
            return "已自动补充仅按歌名搜索的候选"
        }
        return nil
    }

    static func kanaFallbackQueries(
        kana: String,
        artist: String,
        primaryKeyword: String
    ) -> [FallbackQuery] {
        var queries: [FallbackQuery] = []
        if !artist.isEmpty {
            let kanaWithArtist = "\(kana) \(artist)"
            if kanaWithArtist != primaryKeyword {
                queries.append(FallbackQuery(query: kanaWithArtist, title: kana, artist: artist))
            }
        }
        if kana != primaryKeyword {
            queries.append(FallbackQuery(query: kana, title: kana, artist: nil))
        }
        return queries
    }

    static func hasTitleHit(_ ranked: [RankedOnlineCandidate]) -> Bool {
        ranked.contains { item in
            item.score.titleExact
                || item.score.titleContains
                || item.score.titleTransliterationMatch
                || item.score.titleAliasMatch
        }
    }
}
