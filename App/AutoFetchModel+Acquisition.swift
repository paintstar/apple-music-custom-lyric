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
    }

    /// 搜索单曲候选并按置信度落位/入待确认队列。
    func fetchAndImport(track: MusicLibraryTrack, run: AutoFetchRun) async -> FetchOutcome {
        do {
            let ranked = try await searchCandidates(for: track, run: run)
            guard run.isValid else { return .skipped }
            guard let top = ranked.first else {
                try await repository.enqueuePending(pendingItem(for: track, top: nil), isValid: { run.isValid })
                return .pending
            }
            return try await handleTopCandidate(top, track: track, run: run)
        } catch {
            return await handleFetchError(error, track: track, run: run)
        }
    }

    private func handleTopCandidate(
        _ top: RankedOnlineCandidate,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> FetchOutcome {
        let sourceName = FetchProvenance.displayName(for: top.candidate.source.rawValue)
        guard top.score.isAutoHighEligible else {
            return try await enqueuePendingWithAudit(
                track: track,
                top: top,
                detail: "最佳候选《\(top.candidate.title)》\(top.candidate.artistLine)（来源：\(sourceName)）"
                    + "未达高置信门槛（\(top.score.confidence.displayName)），待确认",
                run: run
            )
        }
        switch try await autoImport(track: track, top: top, run: run) {
        case .alreadyBound:
            return .skipped
        case .unsyncedRequiresConfirmation:
            guard run.isValid else { return .skipped }
            return try await enqueuePendingWithAudit(
                track: track,
                top: top,
                detail: "候选歌词《\(top.candidate.title)》\(top.candidate.artistLine)（来源：\(sourceName)）"
                    + "缺少同步时间轴，已转入待确认列表",
                run: run
            )
        case .imported:
            guard run.isValid else { return .skipped }
            await repository.appendAudit(AutoFetchAuditEntry(
                action: .imported,
                trackKey: track.trackRef,
                title: track.title,
                detail: "高置信匹配《\(top.candidate.title)》\(top.candidate.artistLine)（来源：\(sourceName)），"
                    + "已落位（自动获取，未核对）"
            ), isValid: { run.isValid })
            return .imported
        }
    }

    private func enqueuePendingWithAudit(
        track: MusicLibraryTrack,
        top: RankedOnlineCandidate,
        detail: String,
        run: AutoFetchRun
    ) async throws -> FetchOutcome {
        try await repository.enqueuePending(pendingItem(for: track, top: top), isValid: { run.isValid })
        await repository.appendAudit(AutoFetchAuditEntry(
            action: .pending,
            trackKey: track.trackRef,
            title: track.title,
            detail: detail
        ), isValid: { run.isValid })
        return .pending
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
    private func artist(of track: MusicLibraryTrack) -> String? {
        track.artist ?? track.albumArtist
    }

    private struct AutoSearchContext {
        let artist: String?
        let primaryKeyword: String
        let query: LyricsMatchQuery
    }

    private struct CandidateAccumulator {
        var merged: [OnlineLyricsCandidate] = []
        var seenIds: Set<String> = []
        var ranked: [RankedOnlineCandidate] = []

        mutating func append(_ incoming: [OnlineLyricsCandidate], query: LyricsMatchQuery) {
            var added = false
            for candidate in incoming where seenIds.insert(candidate.id).inserted {
                merged.append(candidate)
                added = true
            }
            if added {
                ranked = LyricsMatchRanker.rankOnline(candidates: merged, query: query)
            }
        }
    }

    /// 网易云优先（含罗马音→假名回退），未命中高置信同步词时再补充搜索 LRCLIB 合并打分。
    private func searchCandidates(
        for track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> [RankedOnlineCandidate] {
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
        if !accumulator.ranked.contains(where: { $0.score.isAutoHighEligible }) {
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
        return accumulator.ranked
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

    /// 待确认记录（含最佳候选摘要，帮助用户判断）。
    private func pendingItem(
        for track: MusicLibraryTrack, top: RankedOnlineCandidate?
    ) -> PendingAutoFetchItem {
        PendingAutoFetchItem(
            trackKey: track.trackRef,
            title: track.title,
            artist: artist(of: track),
            topCandidateTitle: top?.candidate.title,
            topCandidateArtist: top?.candidate.artistLine
        )
    }

    /// 高置信候选自动落位：每首一个独立导入会话（自动管线专用实例，
    /// 不与用户手动导入互抢），走与手动导入完全相同的解析/校验/事务提交。
    /// 任一环节发现无有效时间轴均取消会话并返回 `.unsyncedRequiresConfirmation`，由调用方转入待确认队列。
    private func autoImport(
        track: MusicLibraryTrack, top: RankedOnlineCandidate, run: AutoFetchRun
    ) async throws -> AutoImportResult {
        guard top.candidate.hasSyncedLyrics != false else {
            return .unsyncedRequiresConfirmation
        }
        let artist = artist(of: track)
        let payload = try await fetchService.fetchOnlineLyrics(for: top.candidate)
        try run.check()
        guard payload.isSynced else {
            return .unsyncedRequiresConfirmation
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
        return confirmed != nil ? .imported : .alreadyBound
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
