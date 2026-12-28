import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 批量获取单条候选的 AMLL 缓存同 ID 升级、YRC/TTML/LRC 解析与事务提交扩展。
// 绝不自动落位无时长 AMLL 候选、无时间轴纯文本或疑似日语罗马音歌词；
// 提交经 confirmImportIfUnbound 原子防覆盖，并统一写入 auto-high 来源注记。

@MainActor
extension PlaylistBatchLyricsModel {
    private static let maxCandidateAttempts = 3

    enum CandidateCommitOutcome {
        case imported
        case alreadyBound
        case unsynced
        case romaji
    }

    private enum IngestOutcome {
        case ready
        case unsynced
        case romaji
    }

    func tryRankedCandidates(
        in ranked: [RankedOnlineCandidate],
        track: MusicLibraryTrack,
        artist: String?,
        state: inout CandidateAttemptState,
        run: PlaylistBatchRun
    ) async throws -> TrackFetchOutcome? {
        var attempts = 0
        for item in ranked {
            guard attempts < Self.maxCandidateAttempts else { break }
            let candidate = item.candidate
            guard !state.attemptedIds.contains(candidate.id), candidate.source != .amllTtmlDb else { continue }
            guard candidate.hasSyncedLyrics != false, !candidate.isSuspectedRomajiLyrics else {
                state.rejectedUnavailableCount += 1
                continue
            }
            state.attemptedIds.insert(candidate.id)
            attempts += 1
            try run.check()
            if let outcome = try await attemptSingleCandidate(
                candidate, track: track, artist: artist, state: &state, run: run
            ) {
                return outcome
            }
        }
        return nil
    }

    private func attemptSingleCandidate(
        _ candidate: OnlineLyricsCandidate,
        track: MusicLibraryTrack,
        artist: String?,
        state: inout CandidateAttemptState,
        run: PlaylistBatchRun
    ) async throws -> TrackFetchOutcome? {
        do {
            switch try await fetchAndCommitCandidate(candidate, track: track, artist: artist, run: run) {
            case .imported: return .imported
            case .alreadyBound: return .alreadyBound
            case .unsynced, .romaji:
                state.rejectedUnavailableCount += 1
                return nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try run.check()
            if AutoFetchModel.unavailableReason(for: error) != nil {
                state.rejectedUnavailableCount += 1
            } else if AutoFetchModel.isTransientFetchError(error) {
                if state.firstTransientError == nil { state.firstTransientError = error }
            } else {
                throw error
            }
            return nil
        }
    }

    func fetchAndCommitCandidate(
        _ candidate: OnlineLyricsCandidate,
        track: MusicLibraryTrack,
        artist: String?,
        run: PlaylistBatchRun
    ) async throws -> CandidateCommitOutcome {
        if candidate.source == .netease,
           let upgraded = try await tryUpgradeToCachedAMLL(
               neteaseCandidate: candidate, track: track, artist: artist, run: run
           ) {
            return upgraded
        }
        let payload = try await fetchService.fetchOnlineLyrics(for: candidate)
        try run.check()
        return try await commitPayload(payload, candidate: candidate, track: track, artist: artist, run: run)
    }

    private func tryUpgradeToCachedAMLL(
        neteaseCandidate: OnlineLyricsCandidate,
        track: MusicLibraryTrack,
        artist: String?,
        run: PlaylistBatchRun
    ) async throws -> CandidateCommitOutcome? {
        guard neteaseCandidate.songId > 0,
              let amllCandidate = await fetchService.findCachedAMLLMatch(neteaseSongId: neteaseCandidate.songId) else {
            try run.check()
            return nil
        }
        try run.check()
        guard amllCandidate.source == .amllTtmlDb else { return nil }
        do {
            let payload = try await fetchService.fetchOnlineLyrics(for: amllCandidate)
            try run.check()
            let outcome = try await commitPayload(
                payload, candidate: amllCandidate, track: track, artist: artist, run: run
            )
            switch outcome {
            case .imported, .alreadyBound: return outcome
            case .unsynced, .romaji: return nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try run.check()
            return nil
        }
    }

    private func commitPayload(
        _ payload: OnlineLyricsPayload,
        candidate: OnlineLyricsCandidate,
        track: MusicLibraryTrack,
        artist: String?,
        run: PlaylistBatchRun
    ) async throws -> CandidateCommitOutcome {
        guard payload.isSynced else { return .unsynced }
        guard !payload.isSuspectedRomajiLyrics else { return .romaji }

        let importService = ImportWorkflowService(store: store)
        let target = ImportSessionTarget(
            trackKey: track.trackRef, titleHint: track.title,
            artistHint: artist, durationHintMs: track.durationMs
        )
        let provenance = FetchProvenance(
            provider: candidate.source.rawValue, externalRef: candidate.externalRef,
            matchKind: .autoHigh, queryTitle: track.title, queryArtist: artist
        )
        try await importService.openImportSession(target: target, provenance: provenance)
        do {
            try run.check()
            switch try await ingestPayload(payload, into: importService, run: run) {
            case .unsynced: await importService.cancel(); return .unsynced
            case .romaji: await importService.cancel(); return .romaji
            case .ready: break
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

    private func ingestPayload(
        _ payload: OnlineLyricsPayload,
        into importService: ImportWorkflowService,
        run: PlaylistBatchRun
    ) async throws -> IngestOutcome {
        if payload.format == .lrc {
            return try await ingestLRCPayload(
                originalLRC: payload.originalLRC, translatedLRC: payload.translatedLRC,
                into: importService, run: run
            )
        }
        let fallbackLRC = payload.fallbackLRC?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? payload.fallbackLRC : nil
        do {
            let preview = try await importService.ingest(
                fileData: Data(payload.originalLRC.utf8), filename: nil,
                alignedTranslatedLRC: payload.translatedLRC, alignedRomanizedLRC: payload.romanizedLRC
            )
            try run.check()
            let formatMatches = (payload.format != .yrc || preview.sourceFormat == .yrc)
                && (payload.format != .ttml || preview.sourceFormat == .ttml)
            if preview.isImportable && formatMatches && preview.timedLineCount > 0 { return .ready }
            if payload.format == .yrc, let fallbackLRC {
                return try await ingestFallbackLRC(
                    fallbackLRC, translatedLRC: payload.fallbackTranslatedLRC, into: importService, run: run
                )
            }
            if !preview.isImportable { throw ImportWorkflowError.previewHasErrors }
            return .unsynced
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if payload.format == .yrc, let fallbackLRC, Self.isRecoverableRichParseError(error) {
                return try await ingestFallbackLRC(
                    fallbackLRC, translatedLRC: payload.fallbackTranslatedLRC, into: importService, run: run
                )
            }
            throw error
        }
    }

    private func ingestFallbackLRC(
        _ fallbackLRC: String,
        translatedLRC: String?,
        into importService: ImportWorkflowService,
        run: PlaylistBatchRun
    ) async throws -> IngestOutcome {
        guard OnlineLyricsPayload.containsTimedLine(in: fallbackLRC, format: .lrc) else { return .unsynced }
        guard !LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(fallbackLRC, format: .lrc) else {
            return .romaji
        }
        return try await ingestLRCPayload(
            originalLRC: fallbackLRC, translatedLRC: translatedLRC, into: importService, run: run
        )
    }

    private func ingestLRCPayload(
        originalLRC: String,
        translatedLRC: String?,
        into importService: ImportWorkflowService,
        run: PlaylistBatchRun
    ) async throws -> IngestOutcome {
        let synthesis = BilingualLRCSynthesizer.synthesizeWithStatus(
            originalLRC: originalLRC, translatedLRC: translatedLRC
        )
        let preview = try await importService.ingest(fileData: Data(synthesis.text.utf8), filename: nil)
        try run.check()
        guard preview.timedLineCount > 0 else { return .unsynced }
        if case .matched = synthesis.translationStatus, preview.pairedTimestampsAvailable {
            _ = await importService.setBilingualMode(.pairedTimestamps)
        }
        return .ready
    }

    private static func isRecoverableRichParseError(_ error: any Error) -> Bool {
        if error is LyricParseError { return true }
        if let importError = error as? ImportWorkflowError {
            switch importError {
            case .parseFailure, .schemaRejected, .previewHasErrors: return true
            default: return false
            }
        }
        return false
    }

    static func normalizedArtist(of track: MusicLibraryTrack) -> String? {
        for raw in [track.artist, track.albumArtist] {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    static func kanaFallbackQueries(
        kana: String, artist: String?, primaryKeyword: String
    ) -> [SearchQueryEntry] {
        var queries: [SearchQueryEntry] = []
        if let artist, !artist.isEmpty {
            let withArtist = "\(kana) \(artist)"
            if withArtist != primaryKeyword {
                queries.append(SearchQueryEntry(query: withArtist, title: kana, artist: artist))
            }
        }
        if kana != primaryKeyword {
            queries.append(SearchQueryEntry(query: kana, title: kana, artist: nil))
        }
        return queries
    }

    static func hasTitleHit(_ ranked: [RankedOnlineCandidate]) -> Bool {
        ranked.contains { item in
            item.score.titleExact || item.score.titleContains
                || item.score.titleTransliterationMatch || item.score.titleAliasMatch
        }
    }

    static func makeFetchSummaryBanner(
        listTitle: String,
        isPartialList: Bool,
        counts: BatchFetchCounts,
        cancelled: Bool
    ) -> BatchBanner {
        var parts = [cancelled ? "已取消「\(listTitle)」批量获取歌词" : "「\(listTitle)」批量获取完成"]
        if counts.imported > 0 { parts.append("已获取 \(counts.imported) 首") }
        if counts.skippedExisting > 0 { parts.append("已有歌词跳过 \(counts.skippedExisting) 首") }
        if counts.unmatched > 0 { parts.append("未找到可用同步歌词 \(counts.unmatched) 首") }
        if counts.failed > 0 { parts.append("失败 \(counts.failed) 首") }
        let suffix = isPartialList ? "（仅针对当前已同步曲目）。" : "。"
        let tone: BatchBannerTone = cancelled ? .info
            : (counts.failed > 0 && counts.imported == 0 ? .error
                : (counts.failed > 0 || counts.unmatched > 0 ? .warning
                    : (counts.imported > 0 ? .success : .info)))
        return BatchBanner(tone: tone, text: parts.joined(separator: "，") + suffix)
    }
}
