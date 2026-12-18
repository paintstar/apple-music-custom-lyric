import Foundation
import ShinLyricsProvider

// 在线歌词库多源搜索与回退（假名音译回退、仅按歌名回退、多源合并去重重排）。
// 与 NeteaseLyricsFetchModel.swift 拆分以控制单文件长度。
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
        sources: [LyricsProviderSource],
        generation currentGeneration: Int
    ) async -> LibrarySearchOutcome {
        let keyword = artist.isEmpty ? title : "\(title) \(artist)"
        let batches = await LyricsMultiSourceHelper.fetchBatches(
            service: service, sources: sources, query: keyword, title: title, artist: artist.isEmpty ? nil : artist
        )
        guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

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
                title: title, artist: artist, primaryKeyword: keyword,
                query: query, sources: fallbackSources, generation: currentGeneration
            )
            if let kanaNote = await runKanaFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(kanaNote)
            }
            guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }

            if let titleOnlyNote = await runTitleOnlyFallbackIfNeeded(context: context, accumulator: &accumulator) {
                notes.append(titleOnlyNote)
            }
            guard currentGeneration == generation, !Task.isCancelled else { return Self.cancelledSearchOutcome }
        }

        if let partialNote = LyricsMultiSourceHelper.partialFailureNote(batches: batches, merged: accumulator.merged) {
            notes.append(partialNote)
        }

        let terminalError = accumulator.merged.isEmpty
            ? LyricsMultiSourceHelper.terminalErrorMessage(from: batches) : nil
        let combinedNote = notes.isEmpty ? nil : notes.joined(separator: "；")
        return LibrarySearchOutcome(
            ranked: accumulator.ranked, fallbackNote: combinedNote, terminalError: terminalError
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
