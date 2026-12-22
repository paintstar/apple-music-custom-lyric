import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 自动获取高置信遍历的候选拒绝分类、LRCLIB 补充回退与待确认推荐/审计辅助。
// 与 AutoFetchModel+Acquisition.swift 同属 AutoFetchModel 扩展，拆分以控制单文件长度。
@MainActor
extension AutoFetchModel {
    static let maxEligibleAttemptsPerPass = 3

    enum AutoIngestOutcome {
        case ready
        case unsynced
        case romaji
    }

    enum RejectionReason: Equatable {
        case unsynced
        case romaji
        case unavailable(String)
    }

    struct RejectedAutoCandidate {
        let item: RankedOnlineCandidate
        let reason: RejectionReason
    }

    struct EligibleImportState {
        var attemptedIds: Set<String> = []
        var rejected: [RejectedAutoCandidate] = []
        var firstTransientError: (any Error)?
    }

    struct AutoSearchContext {
        let artist: String?
        let primaryKeyword: String
        let query: LyricsMatchQuery
    }

    struct CandidateAccumulator {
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

    struct AutoSearchResult {
        var accumulator: CandidateAccumulator
        let context: AutoSearchContext
        let searchedLRCLib: Bool

        var ranked: [RankedOnlineCandidate] { accumulator.ranked }
    }

    /// 已有网易云候选但高置信取词被拦截或遇瞬时故障时，尽力补充查询一次 LRCLIB；
    /// 无结果静默返回空列表，非 noResults 错误附带简短说明供审计呈现，不覆盖原有候选。
    func searchLRCLibFallback(
        track: MusicLibraryTrack,
        context: AutoSearchContext,
        run: AutoFetchRun
    ) async throws -> (candidates: [OnlineLyricsCandidate], errorNote: String?) {
        try run.check()
        do {
            let candidates = try await fetchService.searchOnlineSongs(
                query: context.primaryKeyword,
                title: track.title,
                artist: context.artist,
                source: .lrclib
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
            let reason = LyricsMultiSourceHelper.shortFailureReason(for: error)
            return ([], "回退 LRCLIB 失败：\(reason)")
        }
    }

    /// 过滤疑似罗马音及明确不可用候选后构造待确认记录并写入对齐原因的审计条目。
    func enqueuePendingFromCandidates(
        ranked: [RankedOnlineCandidate],
        rejected: [RejectedAutoCandidate],
        lrclibFallbackNote: String?,
        track: MusicLibraryTrack,
        run: AutoFetchRun
    ) async throws -> FetchOutcome {
        let confirmedRomajiIds = Set(
            rejected.compactMap { entry -> String? in
                if case .romaji = entry.reason { return entry.item.candidate.id }
                return nil
            }
        )
        let unavailableIds = Set(
            rejected.compactMap { entry -> String? in
                if case .unavailable = entry.reason { return entry.item.candidate.id }
                return nil
            }
        )
        let isRomaji: (RankedOnlineCandidate) -> Bool = { item in
            item.candidate.isSuspectedRomajiLyrics || confirmedRomajiIds.contains(item.candidate.id)
        }
        let recommendedTop = ranked.first {
            !isRomaji($0) && !unavailableIds.contains($0.candidate.id)
        }
        let note = Self.pendingNote(
            ranked: ranked,
            recommendedTop: recommendedTop,
            isRomaji: isRomaji
        )
        let detail = Self.pendingAuditDetail(
            ranked: ranked,
            recommendedTop: recommendedTop,
            rejected: rejected,
            lrclibFallbackNote: lrclibFallbackNote
        )
        return try await enqueuePendingWithAudit(
            track: track,
            top: recommendedTop,
            note: note,
            detail: detail,
            run: run
        )
    }

    /// 待确认记录（含最佳可用候选摘要或无推荐时的原因说明）。
    func pendingItem(
        for track: MusicLibraryTrack,
        top: RankedOnlineCandidate?,
        note: String?
    ) -> PendingAutoFetchItem {
        PendingAutoFetchItem(
            trackKey: track.trackRef,
            title: track.title,
            artist: artist(of: track),
            topCandidateTitle: top?.candidate.title,
            topCandidateArtist: top?.candidate.artistLine,
            note: note
        )
    }

    func enqueuePendingWithAudit(
        track: MusicLibraryTrack,
        top: RankedOnlineCandidate?,
        note: String?,
        detail: String,
        run: AutoFetchRun
    ) async throws -> FetchOutcome {
        try await repository.enqueuePending(
            pendingItem(for: track, top: top, note: note),
            isValid: { run.isValid }
        )
        await repository.appendAudit(AutoFetchAuditEntry(
            action: .pending,
            trackKey: track.trackRef,
            title: track.title,
            detail: detail
        ), isValid: { run.isValid })
        return .pending
    }

    /// 构造高置信自动落位审计详情；若由网易云 ID 匹配本机 AMLL 索引升级则明确记录。
    static func importedAuditDetail(
        item: RankedOnlineCandidate,
        upgradedAMLLCandidate: OnlineLyricsCandidate?
    ) -> String {
        if let upgradedAMLLCandidate {
            let sourceName = FetchProvenance.displayName(for: upgradedAMLLCandidate.source.rawValue)
            return "高置信匹配《\(item.candidate.title)》\(item.candidate.artistLine)"
                + "（来源：\(sourceName)，由已确认网易云 ID 匹配并优先升级 AMLL 逐字库，ID \(item.candidate.songId)），"
                + "已落位（自动获取，未核对）"
        }
        let sourceName = FetchProvenance.displayName(for: item.candidate.source.rawValue)
        return "高置信匹配《\(item.candidate.title)》\(item.candidate.artistLine)（来源：\(sourceName)），"
            + "已落位（自动获取，未核对）"
    }

    /// 识别单条候选取词/导入内容不可用类错误（可继续尝试下一候选，不中断整轮）。
    static func unavailableReason(for error: any Error) -> String? {
        if let onlineError = error as? OnlineLyricsError {
            switch onlineError {
            case .noLyrics: return "无可用歌词（可能为纯音乐或未收录）"
            case .restricted: return "歌词受限或需要登录"
            case .apiChanged(let detail): return "接口响应异常（\(detail)）"
            case .network, .httpStatus, .emptyQuery, .noResults: return nil
            }
        }
        if let neteaseError = error as? NeteaseLyricsError {
            return unavailableReason(for: OnlineLyricsError(netease: neteaseError))
        }
        if let importError = error as? ImportWorkflowError {
            switch importError {
            case .parseFailure, .schemaRejected, .previewHasErrors:
                return "歌词内容无法解析（\(importError.message)）"
            default:
                return nil
            }
        }
        if let parseError = error as? LyricParseError {
            return "歌词内容无法解析（\(parseError.message)）"
        }
        return nil
    }

    /// 识别可重试的瞬时网络/HTTP 异常。
    static func isTransientFetchError(_ error: any Error) -> Bool {
        if let onlineError = error as? OnlineLyricsError {
            switch onlineError {
            case .network, .httpStatus: return true
            case .apiChanged, .noLyrics, .emptyQuery, .noResults, .restricted: return false
            }
        }
        if let neteaseError = error as? NeteaseLyricsError {
            switch neteaseError {
            case .network, .httpStatus: return true
            case .apiChanged, .noLyrics, .emptyQuery, .noResults, .restricted: return false
            }
        }
        return false
    }

    private static func pendingNote(
        ranked: [RankedOnlineCandidate],
        recommendedTop: RankedOnlineCandidate?,
        isRomaji: (RankedOnlineCandidate) -> Bool
    ) -> String? {
        guard recommendedTop == nil, !ranked.isEmpty else { return nil }
        if ranked.allSatisfy(isRomaji) {
            return "仅找到疑似日语罗马音候选，建议切源或手动确认"
        }
        return "已搜到候选但暂不可用，建议手动搜索确认"
    }

    private static func pendingAuditDetail(
        ranked: [RankedOnlineCandidate],
        recommendedTop: RankedOnlineCandidate?,
        rejected: [RejectedAutoCandidate],
        lrclibFallbackNote: String?
    ) -> String {
        let baseDetail = basePendingAuditDetail(
            ranked: ranked,
            recommendedTop: recommendedTop,
            rejected: rejected
        )
        guard let lrclibFallbackNote, !lrclibFallbackNote.isEmpty else {
            return baseDetail
        }
        return "\(baseDetail)；\(lrclibFallbackNote)"
    }

    private static func basePendingAuditDetail(
        ranked: [RankedOnlineCandidate],
        recommendedTop: RankedOnlineCandidate?,
        rejected: [RejectedAutoCandidate]
    ) -> String {
        if let firstRejected = rejected.first {
            let candidate = firstRejected.item.candidate
            let sourceName = FetchProvenance.displayName(for: candidate.source.rawValue)
            let reasonText = rejectionDescription(firstRejected.reason)
            if rejected.count == 1 {
                return "候选歌词《\(candidate.title)》\(candidate.artistLine)（来源：\(sourceName)）"
                    + "\(reasonText)，已转入待确认列表"
            }
            return "已尝试 \(rejected.count) 条高置信候选均未自动落位"
                + "（首条《\(candidate.title)》\(candidate.artistLine)（来源：\(sourceName)）\(reasonText)），已转入待确认列表"
        }
        guard let best = recommendedTop ?? ranked.first else {
            return "未找到可自动落位的歌词候选，待确认"
        }
        let sourceName = FetchProvenance.displayName(for: best.candidate.source.rawValue)
        let reason: String
        if best.candidate.isSuspectedRomajiLyrics {
            reason = "歌词疑似日语罗马音，待确认"
        } else if best.candidate.hasSyncedLyrics == false {
            reason = "缺少同步时间轴，待确认"
        } else {
            reason = "未达高置信门槛（\(best.score.confidence.displayName)），待确认"
        }
        return "最佳候选《\(best.candidate.title)》\(best.candidate.artistLine)（来源：\(sourceName)）\(reason)"
    }

    private static func rejectionDescription(_ reason: RejectionReason) -> String {
        switch reason {
        case .unsynced: return "缺少同步时间轴"
        case .romaji: return "疑似为日语罗马音"
        case .unavailable(let detail): return detail
        }
    }

    /// 按载荷格式导入自动获取歌词：`.yrc`/`.ttml` 绕过 LRC 双语合成器直通解析，
    /// `.yrc` 解析失败或不可导入且带 `fallbackLRC` 时平滑回退常规 LRC 合成链路。
    func ingestAutoPayload(
        _ payload: OnlineLyricsPayload,
        into importService: ImportWorkflowService,
        run: AutoFetchRun
    ) async throws -> AutoIngestOutcome {
        if payload.format == .lrc {
            return try await ingestAutoLRCPayload(
                originalLRC: payload.originalLRC,
                translatedLRC: payload.translatedLRC,
                into: importService,
                run: run
            )
        }

        let fallbackLRC = payload.fallbackLRC?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? payload.fallbackLRC : nil
        do {
            let preview = try await importService.ingest(
                fileData: Data(payload.originalLRC.utf8),
                filename: nil,
                alignedTranslatedLRC: payload.translatedLRC,
                alignedRomanizedLRC: payload.romanizedLRC
            )
            try run.check()
            let formatMatches = (payload.format != .yrc || preview.sourceFormat == .yrc)
                && (payload.format != .ttml || preview.sourceFormat == .ttml)
            if preview.isImportable && formatMatches && preview.timedLineCount > 0 {
                return .ready
            }
            if payload.format == .yrc, let fallbackLRC {
                return try await ingestAutoFallbackLRC(
                    fallbackLRC,
                    translatedLRC: payload.fallbackTranslatedLRC,
                    into: importService,
                    run: run
                )
            }
            if !preview.isImportable {
                throw ImportWorkflowError.previewHasErrors
            }
            return .unsynced
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if payload.format == .yrc, let fallbackLRC, Self.isRecoverableRichParseError(error) {
                return try await ingestAutoFallbackLRC(
                    fallbackLRC,
                    translatedLRC: payload.fallbackTranslatedLRC,
                    into: importService,
                    run: run
                )
            }
            throw error
        }
    }

    private func ingestAutoFallbackLRC(
        _ fallbackLRC: String,
        translatedLRC: String?,
        into importService: ImportWorkflowService,
        run: AutoFetchRun
    ) async throws -> AutoIngestOutcome {
        guard OnlineLyricsPayload.containsTimedLine(in: fallbackLRC, format: .lrc) else {
            return .unsynced
        }
        guard !LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(fallbackLRC, format: .lrc) else {
            return .romaji
        }
        return try await ingestAutoLRCPayload(
            originalLRC: fallbackLRC,
            translatedLRC: translatedLRC,
            into: importService,
            run: run
        )
    }

    private func ingestAutoLRCPayload(
        originalLRC: String,
        translatedLRC: String?,
        into importService: ImportWorkflowService,
        run: AutoFetchRun
    ) async throws -> AutoIngestOutcome {
        let synthesis = BilingualLRCSynthesizer.synthesizeWithStatus(
            originalLRC: originalLRC,
            translatedLRC: translatedLRC
        )
        let preview = try await importService.ingest(
            fileData: Data(synthesis.text.utf8),
            filename: nil
        )
        try run.check()
        guard preview.timedLineCount > 0 else {
            return .unsynced
        }
        if case .matched = synthesis.translationStatus, preview.pairedTimestampsAvailable {
            _ = await importService.setBilingualMode(.pairedTimestamps)
        }
        return .ready
    }

    private static func isRecoverableRichParseError(_ error: any Error) -> Bool {
        if error is LyricParseError { return true }
        if let importError = error as? ImportWorkflowError {
            switch importError {
            case .parseFailure, .schemaRejected, .previewHasErrors:
                return true
            default:
                return false
            }
        }
        return false
    }
}
