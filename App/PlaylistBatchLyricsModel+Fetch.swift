import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 主页列表批量获取缺失歌词扩展：
// - 一次性过滤已有绑定的曲目（人工成果与已有歌词一律跳过、绝不覆盖）；
// - 曲目之间严格串行处理并复用同一 LyricsFetchServicing（维持提供方限速）；
// - 直接按内部排序第一名起最多尝试前 3 条可用候选（不要求达到后台高置信门槛），
//   同时拒绝无时间轴纯文本、疑似日语罗马音与无时长 AMLL 候选。

@MainActor
extension PlaylistBatchLyricsModel {
    enum TrackFetchOutcome {
        case imported, alreadyBound, unmatched, failed, cancelled
    }

    struct CandidateAttemptState {
        var attemptedIds: Set<String> = []
        var rejectedUnavailableCount = 0
        var firstTransientError: (any Error)?
    }

    struct SearchQueryEntry {
        let query: String
        let title: String
        let artist: String?
    }

    private struct SearchFallbackContext {
        let trimmedTitle: String
        let artist: String?
        let primaryKeyword: String
        let query: LyricsMatchQuery
    }

    private struct BatchSearchResult {
        var accumulator: AutoFetchModel.CandidateAccumulator
        let context: SearchFallbackContext
        let searchedLRCLib: Bool
        let terminalError: (any Error)?
    }

    struct BatchFetchCounts {
        var imported = 0
        var skippedExisting = 0
        var unmatched = 0
        var failed = 0
    }

    @discardableResult
    func startBatchFetch(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) -> Task<Void, Never>? {
        guard !isInvalidated, !isSuspended, !isBusy else { return nil }
        let uniqueTracks = Self.deduplicatedTracks(tracks)
        guard !uniqueTracks.isEmpty else {
            banner = BatchBanner(tone: .info, text: "「\(listTitle)」中暂无可获取歌词的歌曲。")
            return nil
        }

        fetchConfirmation = nil
        deleteConfirmation = nil
        banner = nil
        let run = PlaylistBatchRun()
        activeRun = run
        phase = .fetching(BatchFetchProgress(
            listTitle: listTitle, completed: 0, total: uniqueTracks.count,
            currentTrackTitle: "正在检查已有歌词…", importedCount: 0,
            skippedExistingCount: 0, unmatchedCount: 0, failedCount: 0
        ))

        let task = Task { [weak self] in
            guard let self else { return }
            await withTaskCancellationHandler {
                await self.performBatchFetch(
                    uniqueTracks: uniqueTracks, listTitle: listTitle,
                    isPartialList: isPartialList, run: run
                )
            } onCancel: { run.invalidate() }
        }
        activeTask = task
        return task
    }

    /// 异步执行批量获取并等待结束，方便测试直接验证结果。
    func runBatchFetch(
        tracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool = false
    ) async {
        guard let task = startBatchFetch(
            tracks: tracks, listTitle: listTitle, isPartialList: isPartialList
        ) else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func launchPreparedBatchFetch(
        missingTracks: [MusicLibraryTrack],
        skippedExistingCount: Int,
        listTitle: String,
        isPartialList: Bool
    ) -> Task<Void, Never> {
        deleteConfirmation = nil
        banner = nil
        let run = PlaylistBatchRun()
        activeRun = run
        phase = .fetching(BatchFetchProgress(
            listTitle: listTitle, completed: 0, total: missingTracks.count,
            currentTrackTitle: missingTracks.first?.title ?? "", importedCount: 0,
            skippedExistingCount: skippedExistingCount, unmatchedCount: 0, failedCount: 0
        ))
        let task = Task { [weak self] in
            guard let self else { return }
            await withTaskCancellationHandler {
                await self.executeMissingTrackFetch(
                    missingTracks: missingTracks,
                    initialSkippedExisting: skippedExistingCount,
                    listTitle: listTitle,
                    isPartialList: isPartialList,
                    run: run
                )
            } onCancel: { run.invalidate() }
        }
        activeTask = task
        return task
    }

    private func performBatchFetch(
        uniqueTracks: [MusicLibraryTrack],
        listTitle: String,
        isPartialList: Bool,
        run: PlaylistBatchRun
    ) async {
        guard let existingTrackKeys = await loadExistingTrackKeys(listTitle: listTitle, run: run) else {
            activeRun = nil; activeTask = nil; phase = .idle
            return
        }
        let missingTracks = uniqueTracks.filter { !existingTrackKeys.contains($0.trackRef) }
        if missingTracks.isEmpty {
            activeRun = nil; activeTask = nil; phase = .idle
            let scopeHint = isPartialList ? "当前已同步的 " : ""
            banner = BatchBanner(
                tone: .info, text: "「\(listTitle)」\(scopeHint)\(uniqueTracks.count) 首歌曲均已有本地歌词，无需获取。"
            )
            return
        }
        await executeMissingTrackFetch(
            missingTracks: missingTracks,
            initialSkippedExisting: uniqueTracks.count - missingTracks.count,
            listTitle: listTitle,
            isPartialList: isPartialList,
            run: run
        )
    }

    private func executeMissingTrackFetch(
        missingTracks: [MusicLibraryTrack],
        initialSkippedExisting: Int,
        listTitle: String,
        isPartialList: Bool,
        run: PlaylistBatchRun
    ) async {
        defer { activeRun = nil; activeTask = nil; phase = .idle }
        var counts = BatchFetchCounts(skippedExisting: initialSkippedExisting)
        var cancelled = false
        for (index, track) in missingTracks.enumerated() {
            guard run.isValid, !Task.isCancelled else { cancelled = true; break }
            phase = .fetching(BatchFetchProgress(
                listTitle: listTitle, completed: index, total: missingTracks.count,
                currentTrackTitle: track.title, importedCount: counts.imported,
                skippedExistingCount: counts.skippedExisting,
                unmatchedCount: counts.unmatched, failedCount: counts.failed
            ))
            if await processMissingTrack(track, counts: &counts, run: run) {
                cancelled = true
                break
            }
        }

        if counts.imported > 0 { onLibraryChanged?() }
        guard !isInvalidated else { return }
        banner = Self.makeFetchSummaryBanner(
            listTitle: listTitle, isPartialList: isPartialList,
            counts: counts, cancelled: cancelled || !run.isValid || Task.isCancelled
        )
    }

    private func loadExistingTrackKeys(listTitle: String, run: PlaylistBatchRun) async -> Set<String>? {
        do {
            let keys = Set((try await store.allBindings()).map(\.trackKey))
            try run.check()
            return keys
        } catch {
            if !isInvalidated && !(error is CancellationError) {
                banner = BatchBanner(
                    tone: .error, text: "检查「\(listTitle)」已有歌词失败：\(ErrorText.describe(error))"
                )
            }
            return nil
        }
    }

    /// 处理单首缺失歌词曲目；返回 true 表示任务已取消应立即中止循环。
    private func processMissingTrack(
        _ track: MusicLibraryTrack,
        counts: inout BatchFetchCounts,
        run: PlaylistBatchRun
    ) async -> Bool {
        if (try? await store.binding(forTrackKey: track.trackRef)) != nil {
            counts.skippedExisting += 1
            return false
        }
        guard run.isValid, !Task.isCancelled else { return true }
        switch await fetchBestAvailableLyrics(for: track, run: run) {
        case .imported:
            counts.imported += 1
            onDidImportTrack?(track.trackRef)
            return false
        case .alreadyBound:
            counts.skippedExisting += 1
            return false
        case .unmatched:
            counts.unmatched += 1
            return false
        case .failed:
            counts.failed += 1
            return false
        case .cancelled:
            return true
        }
    }

    private func fetchBestAvailableLyrics(
        for track: MusicLibraryTrack,
        run: PlaylistBatchRun
    ) async -> TrackFetchOutcome {
        do {
            var search = try await searchCandidates(for: track, run: run)
            try run.check()
            guard !search.accumulator.ranked.isEmpty else {
                return search.terminalError == nil ? .unmatched : .failed
            }

            var state = CandidateAttemptState()
            if let outcome = try await tryRankedCandidates(
                in: search.accumulator.ranked, track: track,
                artist: search.context.artist, state: &state, run: run
            ) {
                return outcome
            }

            if !search.searchedLRCLib {
                if let outcome = try await tryLazyLRCLibFallback(
                    track: track, search: &search, state: &state, run: run
                ) {
                    return outcome
                }
            }

            guard run.isValid, !Task.isCancelled else { return .cancelled }
            return (state.rejectedUnavailableCount == 0 && state.firstTransientError != nil) ? .failed : .unmatched
        } catch is CancellationError {
            return .cancelled
        } catch {
            return run.isValid ? .failed : .cancelled
        }
    }

    private func tryLazyLRCLibFallback(
        track: MusicLibraryTrack,
        search: inout BatchSearchResult,
        state: inout CandidateAttemptState,
        run: PlaylistBatchRun
    ) async throws -> TrackFetchOutcome? {
        try run.check()
        let fallback = try await searchLRCLibAllowingFailure(
            keyword: search.context.primaryKeyword, title: track.title,
            artist: search.context.artist, run: run
        )
        if !fallback.candidates.isEmpty {
            let newIds = Set(fallback.candidates.map(\.id))
            search.accumulator.append(fallback.candidates, query: search.context.query)
            let addedRanked = search.accumulator.ranked.filter { newIds.contains($0.candidate.id) }
            return try await tryRankedCandidates(
                in: addedRanked, track: track, artist: search.context.artist, state: &state, run: run
            )
        }
        if let fallbackError = fallback.error, state.firstTransientError == nil {
            state.firstTransientError = fallbackError
        }
        return nil
    }

    private func searchCandidates(
        for track: MusicLibraryTrack,
        run: PlaylistBatchRun
    ) async throws -> BatchSearchResult {
        let artist = Self.normalizedArtist(of: track)
        let trimmedTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryKeyword = artist.map { "\(track.title) \($0)" } ?? track.title
        let query = LyricsMatchQuery(title: track.title, artist: artist, durationMs: track.durationMs)
        let context = SearchFallbackContext(
            trimmedTitle: trimmedTitle, artist: artist, primaryKeyword: primaryKeyword, query: query
        )
        var accumulator = AutoFetchModel.CandidateAccumulator()
        var neteaseError: (any Error)?

        do {
            let primary = try await fetchService.searchOnlineSongs(
                query: primaryKeyword, title: track.title, artist: artist, source: .netease
            )
            accumulator.append(primary, query: query)
        } catch is CancellationError {
            throw CancellationError()
        } catch where LyricsMultiSourceHelper.isNoResultsError(error) {
            // 无结果不视为致命异常，继续走回退搜索与 LRCLIB。
        } catch {
            neteaseError = error
        }
        try run.check()

        if neteaseError == nil {
            try await runNeteaseQueryFallbacks(context: context, run: run, accumulator: &accumulator)
        }

        var lrclibError: (any Error)?
        var searchedLRCLib = false
        if !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) {
            searchedLRCLib = true
            let fallback = try await searchLRCLibAllowingFailure(
                keyword: primaryKeyword, title: track.title, artist: artist, run: run
            )
            accumulator.append(fallback.candidates, query: query)
            lrclibError = fallback.error
        }

        return BatchSearchResult(
            accumulator: accumulator, context: context, searchedLRCLib: searchedLRCLib,
            terminalError: accumulator.merged.isEmpty ? (neteaseError ?? lrclibError) : nil
        )
    }

    private func runNeteaseQueryFallbacks(
        context: SearchFallbackContext,
        run: PlaylistBatchRun,
        accumulator: inout AutoFetchModel.CandidateAccumulator
    ) async throws {
        let cleanedTitle = NeteaseLyricsFetchModel.prefilledTitle(context.trimmedTitle)
        if !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }),
           !cleanedTitle.isEmpty, cleanedTitle != context.trimmedTitle {
            let cleanedKeyword = context.artist.map { "\(cleanedTitle) \($0)" } ?? cleanedTitle
            let candidates = try await searchNeteaseIgnoringErrors(
                SearchQueryEntry(query: cleanedKeyword, title: cleanedTitle, artist: context.artist), run: run
            )
            accumulator.append(candidates, query: context.query)
        }

        if !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }),
           let kana = JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji(cleanedTitle) {
            for entry in Self.kanaFallbackQueries(
                kana: kana, artist: context.artist, primaryKeyword: context.primaryKeyword
            ) {
                guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) else { break }
                let candidates = try await searchNeteaseIgnoringErrors(entry, run: run)
                accumulator.append(candidates, query: context.query)
            }
        }

        if !Self.hasTitleHit(accumulator.ranked), let artist = context.artist, !artist.isEmpty {
            let searchTitle = cleanedTitle.isEmpty ? context.trimmedTitle : cleanedTitle
            if !searchTitle.isEmpty {
                let candidates = try await searchNeteaseIgnoringErrors(
                    SearchQueryEntry(query: searchTitle, title: searchTitle, artist: nil), run: run
                )
                accumulator.append(candidates, query: context.query)
            }
        }
    }

    private func searchNeteaseIgnoringErrors(
        _ entry: SearchQueryEntry, run: PlaylistBatchRun
    ) async throws -> [OnlineLyricsCandidate] {
        try run.check()
        do {
            let candidates = try await fetchService.searchOnlineSongs(
                query: entry.query, title: entry.title, artist: entry.artist, source: .netease
            )
            try run.check()
            return candidates
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try run.check()
            return []
        }
    }

    private func searchLRCLibAllowingFailure(
        keyword: String, title: String, artist: String?, run: PlaylistBatchRun
    ) async throws -> (candidates: [OnlineLyricsCandidate], error: (any Error)?) {
        let primary = try await queryLRCLibOnce(keyword: keyword, title: title, artist: artist, run: run)
        if !primary.candidates.isEmpty || primary.error != nil { return primary }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTitle = NeteaseLyricsFetchModel.prefilledTitle(trimmedTitle)
        guard !cleanedTitle.isEmpty, cleanedTitle != trimmedTitle else { return primary }
        let cleanedKeyword = artist.map { "\(cleanedTitle) \($0)" } ?? cleanedTitle
        return try await queryLRCLibOnce(keyword: cleanedKeyword, title: cleanedTitle, artist: artist, run: run)
    }

    private func queryLRCLibOnce(
        keyword: String, title: String, artist: String?, run: PlaylistBatchRun
    ) async throws -> (candidates: [OnlineLyricsCandidate], error: (any Error)?) {
        try run.check()
        do {
            let candidates = try await fetchService.searchOnlineSongs(
                query: keyword, title: title, artist: artist, source: .lrclib
            )
            try run.check()
            return (candidates, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch where LyricsMultiSourceHelper.isNoResultsError(error) {
            try run.check()
            return ([], nil)
        } catch {
            try run.check()
            return ([], error)
        }
    }
}
