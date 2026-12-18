import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 单曲获取与自动导入：网易云优先、LRCLIB 同步词回退；每次异步返回后检查运行有效性，提交时再在事务内重验。
@MainActor
extension AutoFetchModel {
    private enum AutoImportResult {
        case imported
        case alreadyBound
        case unsyncedRequiresConfirmation
        case romajiRequiresConfirmation
    }

    /// 搜索单曲候选并按置信度落位/入待确认队列。
    func fetchAndImport(track: MusicLibraryTrack, run: AutoFetchRun) async -> FetchOutcome {
        do {
            let searchResult = try await searchCandidates(for: track, run: run)
            guard run.isValid else { return .skipped }
            return try await handleCandidates(searchResult, track: track, run: run)
        } catch {
            return await handleFetchError(error, track: track, run: run)
        }
    }

    private func handleCandidates(
        _ initialResult: AutoSearchResult,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> FetchOutcome {
        var searchResult = initialResult
        guard !searchResult.ranked.isEmpty else {
            try await repository.enqueuePending(
                pendingItem(for: track, top: nil, note: nil),
                isValid: { run.isValid }
            )
            return .pending
        }

        var state = EligibleImportState()
        if let outcome = try await tryAutoImportEligible(
            in: searchResult.ranked,
            state: &state,
            track: track,
            run: run
        ) {
            return outcome
        }

        var lrclibFallbackNote: String?
        if (!state.rejected.isEmpty || state.firstTransientError != nil) && !searchResult.searchedLRCLib {
            try run.check()
            let fallback = try await searchLRCLibFallback(
                track: track, context: searchResult.context, run: run
            )
            lrclibFallbackNote = fallback.errorNote
            if !fallback.candidates.isEmpty {
                let fallbackIds = Set(fallback.candidates.map(\.id))
                searchResult.accumulator.append(fallback.candidates, query: searchResult.context.query)
                let fallbackRanked = searchResult.ranked.filter { fallbackIds.contains($0.candidate.id) }
                if let outcome = try await tryAutoImportEligible(
                    in: fallbackRanked,
                    state: &state,
                    track: track,
                    run: run
                ) {
                    return outcome
                }
            }
        }

        if state.rejected.isEmpty, let transientError = state.firstTransientError {
            throw transientError
        }

        guard run.isValid else { return .skipped }
        return try await enqueuePendingFromCandidates(
            ranked: searchResult.ranked,
            rejected: state.rejected,
            lrclibFallbackNote: lrclibFallbackNote,
            track: track,
            run: run
        )
    }

    private func tryAutoImportEligible(
        in ranked: [RankedOnlineCandidate],
        state: inout EligibleImportState,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> FetchOutcome? {
        var attempts = 0
        for item in ranked where item.score.isAutoHighEligible && !state.attemptedIds.contains(item.candidate.id) {
            guard attempts < Self.maxEligibleAttemptsPerPass else { break }
            state.attemptedIds.insert(item.candidate.id)
            attempts += 1
            try run.check()
            if let outcome = try await attemptSingleAutoImport(
                item: item, state: &state, track: track, run: run
            ) {
                return outcome
            }
        }
        return nil
    }

    private func attemptSingleAutoImport(
        item: RankedOnlineCandidate,
        state: inout EligibleImportState,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> FetchOutcome? {
        do {
            switch try await autoImport(track: track, top: item, run: run) {
            case .alreadyBound:
                return .skipped
            case .unsyncedRequiresConfirmation:
                state.rejected.append(RejectedAutoCandidate(item: item, reason: .unsynced))
            case .romajiRequiresConfirmation:
                state.rejected.append(RejectedAutoCandidate(item: item, reason: .romaji))
            case .imported:
                return await recordAutoImported(item: item, track: track, run: run)
            }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try run.check()
            try recordAutoImportError(error, item: item, state: &state)
            return nil
        }
    }

    private func recordAutoImported(
        item: RankedOnlineCandidate,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async -> FetchOutcome {
        guard run.isValid else { return .skipped }
        let sourceName = FetchProvenance.displayName(for: item.candidate.source.rawValue)
        await repository.appendAudit(AutoFetchAuditEntry(
            action: .imported,
            trackKey: track.trackRef,
            title: track.title,
            detail: "高置信匹配《\(item.candidate.title)》\(item.candidate.artistLine)（来源：\(sourceName)），"
                + "已落位（自动获取，未核对）"
        ), isValid: { run.isValid })
        return .imported
    }

    private func recordAutoImportError(
        _ error: any Error,
        item: RankedOnlineCandidate,
        state: inout EligibleImportState
    ) throws {
        if let reason = Self.unavailableReason(for: error) {
            state.rejected.append(RejectedAutoCandidate(item: item, reason: .unavailable(reason)))
        } else if Self.isTransientFetchError(error) {
            if state.firstTransientError == nil {
                state.firstTransientError = error
            }
        } else {
            throw error
        }
    }

    private func handleFetchError(
        _ error: any Error,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async -> FetchOutcome {
        if error is CancellationError || !run.isValid {
            return .skipped
        }
        let detail: String
        if let onlineError = error as? OnlineLyricsError {
            detail = onlineError.userMessage
        } else if let neteaseError = error as? NeteaseLyricsError {
            detail = neteaseError.userMessage
        } else {
            detail = "导入失败：\(ErrorText.describe(error))"
        }
        await appendFailure(track: track, detail: detail, run: run)
        return .failed
    }

    /// 曲目的展示/搜索用歌手（优先曲艺人，回退专辑艺人）。
    func artist(of track: MusicLibraryTrack) -> String? {
        track.artist ?? track.albumArtist
    }

    /// 网易云优先（含罗马音→假名回退），未命中高置信同步词时再补充搜索 LRCLIB 合并打分。
    private func searchCandidates(
        for track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> AutoSearchResult {
        let artist = artist(of: track)
        let keyword = artist.map { "\(track.title) \($0)" } ?? track.title
        let query = LyricsMatchQuery(
            title: track.title, artist: artist, durationMs: track.durationMs
        )
        let context = AutoSearchContext(artist: artist, primaryKeyword: keyword, query: query)

        var accumulator = CandidateAccumulator()
        var neteaseError: (any Error)?
        var neteaseNoResults = false

        do {
            let primary = try await fetchService.searchOnlineSongs(
                query: keyword,
                title: track.title,
                artist: artist,
                source: .netease
            )
            accumulator.append(primary, query: query)
        } catch where LyricsMultiSourceHelper.isNoResultsError(error) {
            neteaseNoResults = true
        } catch {
            neteaseError = error
        }
        try run.check()

        if neteaseError == nil,
           !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }),
           let kana = JapaneseRomajiTransliterator.toHiraganaIfLikelyRomaji(track.title) {
            try await appendNeteaseKanaFallback(
                kana: kana,
                context: context,
                run: run,
                accumulator: &accumulator
            )
        }

        var lrclibError: (any Error)?
        var lrclibNoResults = false
        var searchedLRCLib = false
        if !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) {
            searchedLRCLib = true
            try run.check()
            do {
                let lrclibCandidates = try await fetchService.searchOnlineSongs(
                    query: keyword,
                    title: track.title,
                    artist: artist,
                    source: .lrclib
                )
                try run.check()
                accumulator.append(lrclibCandidates, query: query)
            } catch where LyricsMultiSourceHelper.isNoResultsError(error) {
                lrclibNoResults = true
            } catch {
                lrclibError = error
            }
            try run.check()
        }

        if accumulator.merged.isEmpty {
            if let neteaseError { throw neteaseError }
            if let lrclibError { throw lrclibError }
            if neteaseNoResults || lrclibNoResults { throw OnlineLyricsError.noResults }
        }
        return AutoSearchResult(accumulator: accumulator, context: context, searchedLRCLib: searchedLRCLib)
    }

    private func appendNeteaseKanaFallback(
        kana: String,
        context: AutoSearchContext,
        run: AutoFetchRun,
        accumulator: inout CandidateAccumulator
    ) async throws {
        let trimmedArtist = context.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var kanaQueries: [String] = []
        if !trimmedArtist.isEmpty {
            let kanaWithArtist = "\(kana) \(trimmedArtist)"
            if kanaWithArtist != context.primaryKeyword { kanaQueries.append(kanaWithArtist) }
        }
        if kana != context.primaryKeyword { kanaQueries.append(kana) }

        for fallbackQuery in kanaQueries {
            guard !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) else { break }
            try run.check()
            let kanaCandidates = try await searchNeteaseAllowingNoResults(
                query: fallbackQuery,
                title: kana,
                artist: trimmedArtist.isEmpty ? nil : trimmedArtist
            )
            try run.check()
            accumulator.append(kanaCandidates, query: context.query)
        }
    }

    private func searchNeteaseAllowingNoResults(
        query: String,
        title: String,
        artist: String?
    ) async throws -> [OnlineLyricsCandidate] {
        do {
            return try await fetchService.searchOnlineSongs(
                query: query,
                title: title,
                artist: artist,
                source: .netease
            )
        } catch where LyricsMultiSourceHelper.isNoResultsError(error) {
            return []
        }
    }

    /// 高置信候选自动落位：每首一个独立导入会话（自动管线专用实例，
    /// 不与用户手动导入互抢），走与手动导入完全相同的解析/校验/事务提交。
    /// 任一环节发现无有效时间轴或疑似日语罗马音均取消会话并转入待确认队列；
    /// 会话打开后如遇解析或确认异常亦立即取消会话再上抛。
    private func autoImport(
        track: MusicLibraryTrack, top: RankedOnlineCandidate, run: AutoFetchRun
    ) async throws -> AutoImportResult {
        guard top.candidate.hasSyncedLyrics != false else {
            return .unsyncedRequiresConfirmation
        }
        guard !top.candidate.isSuspectedRomajiLyrics else {
            return .romajiRequiresConfirmation
        }
        let artist = artist(of: track)
        let payload = try await fetchService.fetchOnlineLyrics(for: top.candidate)
        try run.check()
        guard payload.isSynced else {
            return .unsyncedRequiresConfirmation
        }
        guard !payload.isSuspectedRomajiLyrics else {
            return .romajiRequiresConfirmation
        }

        let synthesis = BilingualLRCSynthesizer.synthesizeWithStatus(
            originalLRC: payload.originalLRC,
            translatedLRC: payload.translatedLRC
        )
        let importService = ImportWorkflowService(store: store)
        let target = ImportSessionTarget(
            trackKey: track.trackRef,
            titleHint: track.title,
            artistHint: artist,
            durationHintMs: track.durationMs
        )
        let provenance = FetchProvenance(
            provider: top.candidate.source.rawValue,
            externalRef: top.candidate.externalRef,
            matchKind: .autoHigh,
            queryTitle: track.title,
            queryArtist: artist
        )
        try await importService.openImportSession(target: target, provenance: provenance)
        do {
            try run.check()
            let preview = try await importService.ingest(
                fileData: Data(synthesis.text.utf8), filename: nil
            )
            try run.check()
            guard preview.timedLineCount > 0 else {
                await importService.cancel()
                return .unsyncedRequiresConfirmation
            }
            if case .matched = synthesis.translationStatus, preview.pairedTimestampsAvailable {
                _ = await importService.setBilingualMode(.pairedTimestamps)
            }
            try run.check()
            let confirmed = try await importService.confirmImportIfUnbound(isValid: { run.isValid })
            if confirmed == nil {
                await importService.cancel()
                return .alreadyBound
            }
            return .imported
        } catch {
            await importService.cancel()
            throw error
        }
    }

    /// 获取/导入失败统一记审计（用户可在设置页核对失败原因）。
    private func appendFailure(track: MusicLibraryTrack, detail: String, run: AutoFetchRun) async {
        await repository.appendAudit(AutoFetchAuditEntry(
            action: .failed,
            trackKey: track.trackRef,
            title: track.title,
            detail: "获取失败：\(detail)"
        ), isValid: { run.isValid })
    }
}
