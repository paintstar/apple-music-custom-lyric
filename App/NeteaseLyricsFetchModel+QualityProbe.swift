import Foundation
import ShinAppleKit
import ShinLyricsProvider

// 候选打轴质量检查模型与后台渐进核验扩展：
// - 纯本地解析预取歌词（如 LRCLIB）与后台探测拉回的载荷（如网易云），统计精确打轴/未打轴行数、逐字能力与首句预览；
// - 后台串行探测前列网易云候选并缓存载荷，用户选定后直接交付、零重复请求；
// - 严格遵守世代号与取消边界，切歌/重搜/切模式/取消后旧结果绝不污染新状态。

/// 单条在线歌词候选的打轴与正文质量摘要。
struct CandidateTimingQuality: Equatable, Sendable {
    let hasNoLyrics: Bool
    let hasWordSyncedLyrics: Bool
    let timedLineCount: Int
    let untimedLineCount: Int
    let isSuspectedRomajiLyrics: Bool
    let preview: String?
    let tooltipPreview: String?

    var hasSyncedLyrics: Bool { timedLineCount > 0 }
    var isFullyTimed: Bool { timedLineCount > 0 && untimedLineCount == 0 }

    /// 排序优先级（越小越好；尚未探测的 `quality == nil` 在排序中视作 3）：
    /// 0 = 逐字完整打轴；1 = 逐字但有未打轴行；2 = 完整行级打轴；
    /// 3 = 待检测；4 = 部分未打轴；5 = 无时间轴纯文本；6 = 无歌词。
    var timingRank: Int {
        if hasNoLyrics { return 6 }
        if hasWordSyncedLyrics {
            return untimedLineCount == 0 ? 0 : 1
        }
        if timedLineCount > 0 {
            return untimedLineCount == 0 ? 2 : 4
        }
        return 5
    }

    static let noLyrics = CandidateTimingQuality(
        hasNoLyrics: true,
        hasWordSyncedLyrics: false,
        timedLineCount: 0,
        untimedLineCount: 0,
        isSuspectedRomajiLyrics: false,
        preview: nil,
        tooltipPreview: nil
    )

    /// 解析已拉取的在线歌词载荷，统计精确打轴行数、逐字能力、疑似罗马音及首句预览。
    static func inspect(payload: OnlineLyricsPayload) -> CandidateTimingQuality {
        let fallbackLRC = payload.fallbackLRC?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? payload.fallbackLRC
            : nil

        var effectiveText = payload.originalLRC
        var effectiveFormat = payload.format
        var parsedDocument: LyricDocument?

        if let primary = try? LyricsParser.parse(
            Data(payload.originalLRC.utf8),
            filename: filenameHint(for: payload.format)
        ) {
            let primaryTimedCount = primary.document.lines.filter { $0.startMs != nil }.count
            let needsYRCFallback = payload.format == .yrc
                && (!primary.isImportable || primary.document.sourceFormat != .yrc || primaryTimedCount == 0)
            if needsYRCFallback, let fallbackLRC,
               let fallbackResult = try? LyricsParser.parse(Data(fallbackLRC.utf8), filename: "online.lrc") {
                effectiveText = fallbackLRC
                effectiveFormat = .lrc
                parsedDocument = fallbackResult.document
            } else {
                parsedDocument = primary.document
            }
        } else if payload.format == .yrc, let fallbackLRC,
                  let fallbackResult = try? LyricsParser.parse(Data(fallbackLRC.utf8), filename: "online.lrc") {
            effectiveText = fallbackLRC
            effectiveFormat = .lrc
            parsedDocument = fallbackResult.document
        }

        let inspection = LyricsTextQualityInspector.inspect(
            syncedLyrics: effectiveText,
            plainLyrics: nil,
            format: effectiveFormat
        )
        if let doc = parsedDocument {
            let counts = lineTimingCounts(in: doc)
            return CandidateTimingQuality(
                hasNoLyrics: false,
                hasWordSyncedLyrics: counts.hasWordSynced,
                timedLineCount: counts.timed,
                untimedLineCount: counts.untimed,
                isSuspectedRomajiLyrics: inspection.isSuspectedRomajiLyrics,
                preview: inspection.preview,
                tooltipPreview: inspection.tooltipPreview
            )
        }

        return CandidateTimingQuality(
            hasNoLyrics: false,
            hasWordSyncedLyrics: false,
            timedLineCount: payload.isSynced ? 1 : 0,
            untimedLineCount: payload.isSynced ? 0 : 1,
            isSuspectedRomajiLyrics: inspection.isSuspectedRomajiLyrics,
            preview: inspection.preview,
            tooltipPreview: inspection.tooltipPreview
        )
    }

    /// 零网络本地解析候选已预取的同步或纯文本歌词（如 LRCLIB），无预取正文时返回 nil。
    static func inspectPrefetched(candidate: OnlineLyricsCandidate) -> CandidateTimingQuality? {
        let hasSyncedText = candidate.prefetchedSyncedLyrics?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasPlainText = candidate.prefetchedPlainLyrics?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard hasSyncedText || hasPlainText else { return nil }

        let text: String
        let filename: String?
        let fallbackSynced: Bool
        if hasSyncedText, let synced = candidate.prefetchedSyncedLyrics {
            text = synced
            filename = "online.lrc"
            fallbackSynced = candidate.hasSyncedLyrics ?? true
        } else if let plain = candidate.prefetchedPlainLyrics {
            text = plain
            filename = nil
            fallbackSynced = false
        } else {
            return nil
        }

        if let parsed = try? LyricsParser.parse(Data(text.utf8), filename: filename) {
            let counts = lineTimingCounts(in: parsed.document)
            return CandidateTimingQuality(
                hasNoLyrics: false,
                hasWordSyncedLyrics: counts.hasWordSynced,
                timedLineCount: counts.timed,
                untimedLineCount: counts.untimed,
                isSuspectedRomajiLyrics: candidate.isSuspectedRomajiLyrics,
                preview: candidate.lyricsPreview,
                tooltipPreview: candidate.lyricsPreviewTooltip
            )
        }

        return CandidateTimingQuality(
            hasNoLyrics: false,
            hasWordSyncedLyrics: false,
            timedLineCount: fallbackSynced ? 1 : 0,
            untimedLineCount: fallbackSynced ? 0 : 1,
            isSuspectedRomajiLyrics: candidate.isSuspectedRomajiLyrics,
            preview: candidate.lyricsPreview,
            tooltipPreview: candidate.lyricsPreviewTooltip
        )
    }

    private struct LineTimingCounts {
        let timed: Int
        let untimed: Int
        let hasWordSynced: Bool
    }

    private static func lineTimingCounts(in document: LyricDocument) -> LineTimingCounts {
        let timed = document.lines.filter { $0.startMs != nil }.count
        let untimed = document.lines.filter {
            $0.startMs == nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        let hasWordSynced = document.lines.contains { $0.wordSpans?.isEmpty == false }
        return LineTimingCounts(timed: timed, untimed: untimed, hasWordSynced: hasWordSynced)
    }

    private static func filenameHint(for format: OnlineLyricsPayload.Format) -> String {
        switch format {
        case .lrc: return "online.lrc"
        case .ttml: return "online.ttml"
        case .yrc: return "online.yrc"
        }
    }
}

@MainActor
extension NeteaseLyricsFetchModel {

    private struct QualityRankedEntry {
        let originalIndex: Int
        let item: RankedOnlineCandidate
        let tier: Int
        let hasNoLyrics: Bool
        let isSuspectedRomaji: Bool
        let timingRank: Int
        let untimedLineCount: Int
    }

    /// 同步计算已有预取歌词候选（如 LRCLIB）的打轴质量，零网络开销。
    func populatePrefetchedQualities(for ranked: [RankedOnlineCandidate]) {
        for item in ranked where candidateQualities[item.candidate.id] == nil {
            if let quality = CandidateTimingQuality.inspectPrefetched(candidate: item.candidate) {
                setCandidateQuality(quality, for: item.candidate.id)
            }
        }
    }

    /// 取消进行中的后台候选打轴质量核验，并复位核验中标志。
    func cancelCandidateProbing() {
        probeGeneration += 1
        probeTask?.cancel()
        probeTask = nil
        setProbingCandidateQuality(false)
    }

    /// 后台串行探测前列未检网易云候选（默认关闭 `maxNeteaseQualityProbeCount == 0`；
    /// 显式开启时优先探测 `.high` / `.medium` 候选，每完成一条立即缓存载荷并按打轴质量重排）。
    func scheduleCandidateQualityProbe(
        for ranked: [RankedOnlineCandidate],
        baseRanked: [RankedOnlineCandidate]? = nil,
        searchGeneration: Int,
        query: LyricsMatchQuery
    ) {
        cancelCandidateProbing()
        guard maxNeteaseQualityProbeCount > 0 else { return }

        let unprobed = ranked.filter {
            $0.candidate.source == .netease && candidateQualities[$0.candidate.id] == nil
        }
        let preferred = unprobed.filter { $0.score.confidence >= .medium }
        let remaining = unprobed.filter { $0.score.confidence < .medium }
        let targets = Array((preferred + remaining).prefix(maxNeteaseQualityProbeCount))
        guard !targets.isEmpty else { return }

        let stableBase = baseRanked ?? ranked
        let currentProbeGeneration = probeGeneration
        setProbingCandidateQuality(true)
        probeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if currentProbeGeneration == self.probeGeneration {
                    self.probeTask = nil
                    self.setProbingCandidateQuality(false)
                }
            }
            await self.runCandidateQualityProbeLoop(
                targets: targets,
                baseRanked: stableBase,
                probeGeneration: currentProbeGeneration,
                searchGeneration: searchGeneration,
                query: query
            )
        }
    }

    private func runCandidateQualityProbeLoop(
        targets: [RankedOnlineCandidate],
        baseRanked: [RankedOnlineCandidate],
        probeGeneration currentProbeGeneration: Int,
        searchGeneration: Int,
        query: LyricsMatchQuery
    ) async {
        for item in targets {
            guard isProbeStillValid(
                probeGeneration: currentProbeGeneration,
                searchGeneration: searchGeneration
            ) else {
                return
            }
            if candidateQualities[item.candidate.id] != nil {
                continue
            }
            do {
                let payload = try await service.fetchOnlineLyrics(for: item.candidate)
                guard isProbeStillValid(
                    probeGeneration: currentProbeGeneration,
                    searchGeneration: searchGeneration
                ) else {
                    return
                }
                prefetchedPayloads[item.candidate.id] = payload
                let quality = CandidateTimingQuality.inspect(payload: payload)
                setCandidateQuality(quality, for: item.candidate.id)
                let resorted = rerankCandidatesWithQuality(baseRanked, query: query)
                applyProbedCandidates(resorted, expectedSearchGeneration: searchGeneration)
            } catch is CancellationError {
                return
            } catch let error where Self.isNoLyricsError(error) {
                guard isProbeStillValid(
                    probeGeneration: currentProbeGeneration,
                    searchGeneration: searchGeneration
                ) else {
                    return
                }
                setCandidateQuality(.noLyrics, for: item.candidate.id)
                let resorted = rerankCandidatesWithQuality(baseRanked, query: query)
                applyProbedCandidates(resorted, expectedSearchGeneration: searchGeneration)
            } catch {
                // 网络/HTTP/限流等异常不误标为无歌词，提前结束本轮探测避免连续撞错。
                return
            }
        }
    }

    private func isProbeStillValid(probeGeneration currentProbeGeneration: Int, searchGeneration: Int) -> Bool {
        guard currentProbeGeneration == probeGeneration,
              searchGeneration == generation,
              !Task.isCancelled,
              case .candidates = phase else {
            return false
        }
        return true
    }

    /// 结合打轴质量对候选进行确定性重排：
    /// - Tier 0 & Tier 1（AMLL 精确网易云 ID 与标题无冲突置顶）始终保持最前；
    /// - Tier 2 先将明确无歌词与疑似罗马音下沉，正常候选按置信度分级，
    ///   同置信分级内分差 `<= 10` 的相近簇优先按 `timingRank`（及未打轴行数）优选，再比总分、时长差与原序。
    func rerankCandidatesWithQuality(
        _ ranked: [RankedOnlineCandidate],
        query: LyricsMatchQuery
    ) -> [RankedOnlineCandidate] {
        let entries = ranked.enumerated().map { index, item in
            makeQualityEntry(item: item, index: index, query: query)
        }
        let tier0 = entries.filter { $0.tier == 0 }
        let tier1 = entries.filter { $0.tier == 1 }
        let tier2 = entries.filter { $0.tier == 2 }

        let normal = sortTier2Bucket(tier2.filter { !$0.hasNoLyrics && !$0.isSuspectedRomaji })
        let romaji = sortTier2Bucket(tier2.filter { !$0.hasNoLyrics && $0.isSuspectedRomaji })
        let noLyrics = sortTier2Bucket(tier2.filter(\.hasNoLyrics))

        return (tier0 + tier1 + normal + romaji + noLyrics).map(\.item)
    }

    static func isNoLyricsError(_ error: any Error) -> Bool {
        if let onlineError = error as? OnlineLyricsError, onlineError == .noLyrics {
            return true
        }
        if let neteaseError = error as? NeteaseLyricsError, neteaseError == .noLyrics {
            return true
        }
        return false
    }

    private func makeQualityEntry(
        item: RankedOnlineCandidate,
        index: Int,
        query: LyricsMatchQuery
    ) -> QualityRankedEntry {
        let quality = candidateQualities[item.candidate.id]
        let timingRank: Int
        if let quality {
            timingRank = quality.timingRank
        } else if item.candidate.hasSyncedLyrics == false {
            timingRank = 5
        } else {
            timingRank = 3
        }
        let isRomaji = item.score.isSuspectedRomajiLyrics
            || item.candidate.isSuspectedRomajiLyrics
            || (quality?.isSuspectedRomajiLyrics == true)
        return QualityRankedEntry(
            originalIndex: index,
            item: item,
            tier: qualityDisplayTier(for: item, query: query),
            hasNoLyrics: quality?.hasNoLyrics == true,
            isSuspectedRomaji: isRomaji,
            timingRank: timingRank,
            untimedLineCount: quality?.untimedLineCount ?? 0
        )
    }

    private func qualityDisplayTier(for item: RankedOnlineCandidate, query: LyricsMatchQuery) -> Int {
        guard item.candidate.source == .amllTtmlDb else { return 2 }
        if isExactNeteaseMatch(item.candidate) {
            return 0
        }
        let titleMatched = item.score.titleExact
            || item.score.titleContains
            || item.score.titleTransliterationMatch
            || item.score.titleAliasMatch
        let queryArtists = LyricsMatchRanker.artistTokens(query.artist)
        let candidateArtists = item.candidate.artists.flatMap(LyricsMatchRanker.artistTokens)
        let hasArtistConflict = !queryArtists.isEmpty
            && !candidateArtists.isEmpty
            && !item.score.artistExact
            && !item.score.artistTransliterationMatch
            && !item.score.artistContains
        return (titleMatched && !hasArtistConflict) ? 1 : 2
    }

    private func sortTier2Bucket(_ entries: [QualityRankedEntry]) -> [QualityRankedEntry] {
        let confidenceOrder: [MatchConfidence] = [.high, .medium, .low]
        var result: [QualityRankedEntry] = []
        result.reserveCapacity(entries.count)
        for confidence in confidenceOrder {
            let group = entries
                .filter { $0.item.score.confidence == confidence }
                .sorted(by: Self.compareBaseMatchStrength)
            guard !group.isEmpty else { continue }
            result.append(contentsOf: Self.sortScoreClustersByTiming(group))
        }
        return result
    }

    /// 在同一置信分级内按总分相近簇（锚点分差 `<= 10`）分区后，簇内使用严格弱序按打轴质量优选。
    private static func sortScoreClustersByTiming(_ sortedGroup: [QualityRankedEntry]) -> [QualityRankedEntry] {
        var result: [QualityRankedEntry] = []
        result.reserveCapacity(sortedGroup.count)
        var cluster: [QualityRankedEntry] = []
        var anchorScore = 0

        for entry in sortedGroup {
            let score = entry.item.score.totalScore
            if cluster.isEmpty {
                anchorScore = score
                cluster.append(entry)
            } else if anchorScore - score <= 10 {
                cluster.append(entry)
            } else {
                result.append(contentsOf: cluster.sorted(by: compareClusterEntryByTiming))
                anchorScore = score
                cluster = [entry]
            }
        }
        if !cluster.isEmpty {
            result.append(contentsOf: cluster.sorted(by: compareClusterEntryByTiming))
        }
        return result
    }

    private static func compareBaseMatchStrength(_ lhs: QualityRankedEntry, _ rhs: QualityRankedEntry) -> Bool {
        if lhs.item.score.totalScore != rhs.item.score.totalScore {
            return lhs.item.score.totalScore > rhs.item.score.totalScore
        }
        return compareDurationAndOriginalOrder(lhs, rhs)
    }

    private static func compareClusterEntryByTiming(_ lhs: QualityRankedEntry, _ rhs: QualityRankedEntry) -> Bool {
        if lhs.timingRank != rhs.timingRank {
            return lhs.timingRank < rhs.timingRank
        }
        let isPartiallyTimed = lhs.timingRank == 1 || lhs.timingRank == 4
        if isPartiallyTimed, lhs.untimedLineCount != rhs.untimedLineCount {
            return lhs.untimedLineCount < rhs.untimedLineCount
        }
        return compareBaseMatchStrength(lhs, rhs)
    }

    private static func compareDurationAndOriginalOrder(_ lhs: QualityRankedEntry, _ rhs: QualityRankedEntry) -> Bool {
        switch (lhs.item.score.durationDeltaMs, rhs.item.score.durationDeltaMs) {
        case let (left?, right?) where left != right:
            return left < right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.originalIndex < rhs.originalIndex
        }
    }
}
