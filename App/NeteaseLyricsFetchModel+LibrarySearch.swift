import Foundation
import ShinLyricsProvider

// 在线歌词库统一搜索与分级回退（全部来源分级：AMLL + 网易云并发 → 双空回退 LRCLIB；
// 假名音译回退、仅按歌名回退与单源隔离）。
@MainActor
extension NeteaseLyricsFetchModel {
    struct LibrarySearchOutcome {
        let ranked: [RankedOnlineCandidate]
        let fallbackNote: String?
        let terminalError: String?
    }

    private struct FallbackQuery {
        let query: String
        let title: String
        let artist: String?
    }

    private struct FallbackSearchContext {
        let title: String
        let artist: String
        let primaryKeyword: String
        let query: LyricsMatchQuery
        let sources: [LyricsProviderSource]
        let generation: Int
    }

    private struct OnlineSourceStageResult {
        let batches: [OnlineSourceSearchBatch]
        let candidates: [OnlineLyricsCandidate]
        let ranked: [RankedOnlineCandidate]
        let notes: [String]
        let fatalError: (any Error)?
    }

    private struct CandidateAccumulator {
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

    private static let cancelledSearchOutcome = LibrarySearchOutcome(
        ranked: [], fallbackNote: nil, terminalError: nil
    )

    func searchWithFallback(
        title: String,
        artist: String,
        query: LyricsMatchQuery,
        scope: LyricsSearchScope,
        forceRefreshAMLLIndex: Bool = false,
        generation currentGeneration: Int
    ) async -> LibrarySearchOutcome {
        switch scope {
        case .all:
            return await searchAllSources(
                title: title,
                artist: artist,
                query: query,
                forceRefreshAMLLIndex: forceRefreshAMLLIndex,
                generation: currentGeneration
            )
        case .amllTtmlDb:
            return await searchAMLLOnly(
                title: title,
                artist: artist,
                query: query,
                forceRefreshAMLLIndex: forceRefreshAMLLIndex,
                generation: currentGeneration
            )
        case .netease:
            return await searchSingleOnlineSource(
                .netease, title: title, artist: artist, query: query, generation: currentGeneration
            )
        case .lrclib:
            return await searchSingleOnlineSource(
                .lrclib, title: title, artist: artist, query: query, generation: currentGeneration
            )
        }
    }

    // MARK: - 全部来源智能分级搜索

    private func searchAllSources(
        title: String,
        artist: String,
        query: LyricsMatchQuery,
        forceRefreshAMLLIndex: Bool,
        generation currentGeneration: Int
    ) async -> LibrarySearchOutcome {
        await resolvePreferredNeteaseSongIdIfNeeded(generation: currentGeneration)
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        let keyword = artist.isEmpty ? title : "\(title) \(artist)"
        let trimmedArtist = artist.isEmpty ? nil : artist
        let preferredId = preferredNeteaseSongId
        let album = effectiveAlbumHint

        // 第一阶段：并发检索 AMLL 逐字库与网易云。
        async let amllTask = fetchAMLLBatch(
            title: title,
            artist: trimmedArtist,
            album: album,
            preferredNeteaseSongId: preferredId,
            forceRefreshIndex: forceRefreshAMLLIndex
        )
        async let neteaseTask = LyricsMultiSourceHelper.fetchBatches(
            service: service,
            sources: [.netease],
            query: keyword,
            title: title,
            artist: trimmedArtist
        )
        let (amllResult, primaryNeteaseBatches) = await (amllTask, neteaseTask)
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        applyAMLLMetadata(from: amllResult)

        let neteaseContext = FallbackSearchContext(
            title: title, artist: artist, primaryKeyword: keyword,
            query: query, sources: [.netease], generation: currentGeneration
        )
        let neteaseStage = await completeOnlineSourceStage(
            initialBatches: primaryNeteaseBatches,
            context: neteaseContext
        )
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        var notes: [String] = []
        appendUniqueNotes(neteaseStage.notes, to: &notes)

        var combined = CandidateAccumulator()
        combined.append(amllResult.candidates)
        combined.append(neteaseStage.candidates)
        combined.rerank(query: query)

        // 第二阶段：AMLL 与网易云均无可用候选时，静默回退检索 LRCLIB。
        var lrclibBatches: [OnlineSourceSearchBatch] = []
        if combined.ranked.isEmpty {
            let primaryLRCLibBatches = await LyricsMultiSourceHelper.fetchBatches(
                service: service,
                sources: [.lrclib],
                query: keyword,
                title: title,
                artist: trimmedArtist
            )
            guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }
            let lrclibContext = FallbackSearchContext(
                title: title, artist: artist, primaryKeyword: keyword,
                query: query, sources: [.lrclib], generation: currentGeneration
            )
            let lrclibStage = await completeOnlineSourceStage(
                initialBatches: primaryLRCLibBatches,
                context: lrclibContext
            )
            guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }
            lrclibBatches = lrclibStage.batches
            appendUniqueNotes(lrclibStage.notes, to: &notes)
            combined.append(lrclibStage.candidates)
            combined.rerank(query: query)
        }

        let prioritized = prioritizeAMLLCandidates(combined.ranked, query: query)
        if !prioritized.isEmpty, let neteaseError = neteaseStage.fatalError {
            let reason = LyricsMultiSourceHelper.shortFailureReason(for: neteaseError)
            let allLRCLib = prioritized.allSatisfy { $0.candidate.source == .lrclib }
            let targetLabel = allLRCLib ? "LRCLIB" : "其他来源"
            appendUniqueNotes(["网易云\(reason)，已展示\(targetLabel)候选"], to: &notes)
        }

        let terminalError = prioritized.isEmpty
            ? LyricsMultiSourceHelper.terminalErrorMessage(from: neteaseStage.batches + lrclibBatches)
            : nil
        let combinedNote = notes.isEmpty ? nil : notes.joined(separator: "；")
        return LibrarySearchOutcome(
            ranked: prioritized,
            fallbackNote: combinedNote,
            terminalError: terminalError
        )
    }

    // MARK: - 单源搜索（不跨源回退）

    private func searchAMLLOnly(
        title: String,
        artist: String,
        query: LyricsMatchQuery,
        forceRefreshAMLLIndex: Bool,
        generation currentGeneration: Int
    ) async -> LibrarySearchOutcome {
        await resolvePreferredNeteaseSongIdIfNeeded(generation: currentGeneration)
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        let result = await fetchAMLLBatch(
            title: title,
            artist: artist.isEmpty ? nil : artist,
            album: effectiveAlbumHint,
            preferredNeteaseSongId: preferredNeteaseSongId,
            forceRefreshIndex: forceRefreshAMLLIndex
        )
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        applyAMLLMetadata(from: result)

        if let error = result.error {
            let message = LyricsMultiSourceHelper.isNoResultsError(error)
                ? OnlineLyricsError.noResults.userMessage
                : LyricsMultiSourceHelper.describeError(error, action: "检索 AMLL 逐字库失败")
            return LibrarySearchOutcome(ranked: [], fallbackNote: nil, terminalError: message)
        }

        let baseRanked = LyricsMatchRanker.rankOnline(candidates: result.candidates, query: query)
        let prioritized = prioritizeAMLLCandidates(baseRanked, query: query)
        let offlineNote = result.usedOfflineFallback
            ? "无法连接索引源，已复用本机离线缓存索引进行检索"
            : nil
        let terminalError = prioritized.isEmpty ? OnlineLyricsError.noResults.userMessage : nil
        return LibrarySearchOutcome(
            ranked: prioritized,
            fallbackNote: offlineNote,
            terminalError: terminalError
        )
    }

    private func searchSingleOnlineSource(
        _ source: LyricsProviderSource,
        title: String,
        artist: String,
        query: LyricsMatchQuery,
        generation currentGeneration: Int
    ) async -> LibrarySearchOutcome {
        let keyword = artist.isEmpty ? title : "\(title) \(artist)"
        let batches = await LyricsMultiSourceHelper.fetchBatches(
            service: service,
            sources: [source],
            query: keyword,
            title: title,
            artist: artist.isEmpty ? nil : artist
        )
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        let context = FallbackSearchContext(
            title: title, artist: artist, primaryKeyword: keyword,
            query: query, sources: [source], generation: currentGeneration
        )
        let stage = await completeOnlineSourceStage(
            initialBatches: batches,
            context: context
        )
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

        let terminalError = stage.ranked.isEmpty
            ? LyricsMultiSourceHelper.terminalErrorMessage(from: stage.batches)
            : nil
        let combinedNote = stage.notes.isEmpty ? nil : stage.notes.joined(separator: "；")
        return LibrarySearchOutcome(
            ranked: stage.ranked,
            fallbackNote: combinedNote,
            terminalError: terminalError
        )
    }

    // MARK: - 假名与仅按歌名查询改写

    private func completeOnlineSourceStage(
        initialBatches: [OnlineSourceSearchBatch],
        context: FallbackSearchContext
    ) async -> OnlineSourceStageResult {
        var accumulator = CandidateAccumulator()
        for batch in initialBatches {
            accumulator.append(batch.candidates)
        }
        accumulator.rerank(query: context.query)

        let fatalError = firstFatalError(in: initialBatches)
        var notes: [String] = []
        if fatalError == nil {
            if let kanaNote = await runKanaFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(kanaNote)
            }
            guard context.generation == generation, !Task.isCancelled else {
                return OnlineSourceStageResult(
                    batches: initialBatches, candidates: [], ranked: [], notes: [], fatalError: fatalError
                )
            }
            if let titleOnlyNote = await runTitleOnlyFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(titleOnlyNote)
            }
        }
        return OnlineSourceStageResult(
            batches: initialBatches,
            candidates: accumulator.merged,
            ranked: accumulator.ranked,
            notes: notes,
            fatalError: fatalError
        )
    }

    private func runKanaFallbackIfNeeded(
        context: FallbackSearchContext,
        accumulator: inout CandidateAccumulator
    ) async -> String? {
        guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }),
              let kana = JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji(context.title) else {
            return nil
        }
        var note: String?
        let kanaQueries = Self.kanaFallbackQueries(
            kana: kana, artist: context.artist, primaryKeyword: context.primaryKeyword
        )
        for fallback in kanaQueries {
            guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) else { break }
            guard context.generation == generation, !Task.isCancelled else { return nil }
            let batches = await LyricsMultiSourceHelper.fetchBatches(
                service: service, sources: context.sources,
                query: fallback.query, title: fallback.title, artist: fallback.artist
            )
            guard context.generation == generation, !Task.isCancelled else { return nil }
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

    private func runTitleOnlyFallbackIfNeeded(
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
            service: service, sources: context.sources, query: context.title, title: context.title, artist: nil
        )
        guard context.generation == generation, !Task.isCancelled else { return nil }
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

    private func firstFatalError(in batches: [OnlineSourceSearchBatch]) -> (any Error)? {
        for batch in batches {
            if let error = batch.error, !LyricsMultiSourceHelper.isNoResultsError(error) {
                return error
            }
        }
        return nil
    }

    private func appendUniqueNotes(_ incoming: [String], to notes: inout [String]) {
        for note in incoming where !note.isEmpty && !notes.contains(note) {
            notes.append(note)
        }
    }

    private static func kanaFallbackQueries(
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

    private static func hasTitleHit(_ ranked: [RankedOnlineCandidate]) -> Bool {
        ranked.contains { item in
            item.score.titleExact
                || item.score.titleContains
                || item.score.titleTransliterationMatch
                || item.score.titleAliasMatch
        }
    }
}
