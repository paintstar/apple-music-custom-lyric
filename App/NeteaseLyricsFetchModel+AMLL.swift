import Foundation
import ShinLyricsProvider

// AMLL 逐字库辅助扩展：提供已知网易云 ID 解析、索引缓存状态查询、轻量 ETag 304 刷新、
// 本机检索批次封装及手动列表置顶重排（保持 LyricsMatchRanker 自动获取隔离不变）。

@MainActor
extension NeteaseLyricsFetchModel {

    struct AMLLFetchOutcome: Sendable {
        let candidates: [OnlineLyricsCandidate]
        let indexStatus: AMLLIndexStatus?
        let usedOfflineFallback: Bool
        let error: (any Error)?
    }

    var effectiveAlbumHint: String? {
        let trimmed = albumHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// 解析当前歌曲本地记录的网易云曲目 ID（用于 AMLL 索引精确置顶）。
    func resolvePreferredNeteaseSongIdIfNeeded(generation currentGeneration: Int) async {
        guard !hasResolvedPreferredNeteaseSongId else { return }
        guard let resolver = preferredNeteaseSongIdResolver else {
            hasResolvedPreferredNeteaseSongId = true
            return
        }
        let resolved = await resolver()
        guard currentGeneration == generation, !Task.isCancelled else { return }
        if let resolved, resolved > 0 {
            preferredNeteaseSongId = resolved
        }
        hasResolvedPreferredNeteaseSongId = true
    }

    /// 懒加载当前本机 AMLL 索引缓存状态（不触发网络请求），供「刷新索引」按钮 tooltip 展示。
    func loadAMLLIndexStatusIfNeeded() {
        guard amllIndexStatus == nil, !isRefreshingAMLLIndex, phase != .delivered else { return }
        amllRefreshTask?.cancel()
        amllRefreshGeneration += 1
        let currentRefreshGeneration = amllRefreshGeneration
        amllRefreshTask = Task { [weak self] in
            guard let self else { return }
            let status = await self.service.currentAMLLIndexStatus()
            guard currentRefreshGeneration == self.amllRefreshGeneration,
                  !Task.isCancelled,
                  self.phase != .delivered else { return }
            if self.amllIndexStatus == nil {
                self.amllIndexStatus = status
            }
            self.amllRefreshTask = nil
        }
    }

    /// 点击「刷新索引」：按 ETag 304 刷新 AMLL 本机索引；当前在 AMLL 单源或已搜索过且歌名非空时顺带重搜。
    func refreshAMLLIndexAndSearch() {
        guard phase != .delivered, !isRefreshingAMLLIndex, !isFetchingAnyLyrics else { return }
        let title = queryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeIncludesAMLL = searchScope == .amllTtmlDb || searchScope == .all
        let shouldRerunSearch = !title.isEmpty
            && scopeIncludesAMLL
            && (searchScope == .amllTtmlDb || hasAttemptedLibrarySearch)
        if shouldRerunSearch {
            cancelAMLLRefresh()
            _ = startLibrarySearch(forceRefreshAMLLIndex: true)
            return
        }

        amllRefreshTask?.cancel()
        amllRefreshGeneration += 1
        let currentRefreshGeneration = amllRefreshGeneration
        isRefreshingAMLLIndex = true
        alertMessage = nil
        amllUsedOfflineFallback = false
        amllRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if currentRefreshGeneration == self.amllRefreshGeneration {
                    self.amllRefreshTask = nil
                }
            }
            do {
                let status = try await self.service.refreshAMLLIndex()
                guard currentRefreshGeneration == self.amllRefreshGeneration,
                      !Task.isCancelled,
                      self.phase != .delivered else { return }
                self.isRefreshingAMLLIndex = false
                self.amllIndexStatus = status
            } catch is CancellationError {
                return
            } catch {
                guard currentRefreshGeneration == self.amllRefreshGeneration,
                      !Task.isCancelled,
                      self.phase != .delivered else { return }
                self.isRefreshingAMLLIndex = false
                self.alertMessage = LyricsMultiSourceHelper.describeError(error, action: "刷新 AMLL 索引失败")
            }
        }
    }

    /// 取消进行中的独立 AMLL 索引状态/刷新任务。
    func cancelAMLLRefresh() {
        amllRefreshGeneration += 1
        amllRefreshTask?.cancel()
        amllRefreshTask = nil
        isRefreshingAMLLIndex = false
    }

    /// 判断候选是否命中当前歌曲已知的网易云曲目 ID。
    func isExactNeteaseMatch(_ candidate: OnlineLyricsCandidate) -> Bool {
        guard let preferredId = preferredNeteaseSongId, preferredId > 0 else { return false }
        return candidate.matchedNeteaseSongIds.contains(preferredId)
    }

    func fetchAMLLBatch(
        title: String,
        artist: String?,
        album: String?,
        preferredNeteaseSongId: Int64?,
        forceRefreshIndex: Bool
    ) async -> AMLLFetchOutcome {
        do {
            let response = try await service.searchAMLLSongs(
                title: title,
                artist: artist,
                album: album,
                preferredNeteaseSongId: preferredNeteaseSongId,
                forceRefreshIndex: forceRefreshIndex
            )
            return AMLLFetchOutcome(
                candidates: response.candidates,
                indexStatus: response.indexStatus,
                usedOfflineFallback: response.usedOfflineFallback,
                error: nil
            )
        } catch {
            return AMLLFetchOutcome(
                candidates: [],
                indexStatus: nil,
                usedOfflineFallback: false,
                error: error
            )
        }
    }

    func applyAMLLMetadata(from outcome: AMLLFetchOutcome) {
        if let status = outcome.indexStatus {
            amllIndexStatus = status
        }
        amllUsedOfflineFallback = outcome.usedOfflineFallback
    }

    /// 将符合条件的 AMLL 逐字候选优先置顶：
    /// 0) 精确命中已知网易云曲目 ID 的 AMLL 候选；
    /// 1) 标题匹配（精确/音译/别名/包含）且无明确歌手冲突的 AMLL 候选；
    /// 2) 其余候选（网易云、LRCLIB 及存在明确歌手冲突或标题未命中的 AMLL 候选）保持 `rankOnline` 顺序。
    func prioritizeAMLLCandidates(
        _ ranked: [RankedOnlineCandidate],
        query: LyricsMatchQuery
    ) -> [RankedOnlineCandidate] {
        ranked.enumerated()
            .sorted { lhs, rhs in
                let leftTier = displayPriorityTier(for: lhs.element, query: query)
                let rightTier = displayPriorityTier(for: rhs.element, query: query)
                if leftTier != rightTier {
                    return leftTier < rightTier
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private func displayPriorityTier(
        for item: RankedOnlineCandidate,
        query: LyricsMatchQuery
    ) -> Int {
        guard item.candidate.source == .amllTtmlDb else { return 2 }
        if isExactNeteaseMatch(item.candidate) {
            return 0
        }
        let titleMatched = item.score.titleExact
            || item.score.titleContains
            || item.score.titleTransliterationMatch
            || item.score.titleAliasMatch
        if titleMatched, !Self.hasExplicitArtistConflict(candidate: item.candidate, score: item.score, query: query) {
            return 1
        }
        return 2
    }

    private static func hasExplicitArtistConflict(
        candidate: OnlineLyricsCandidate,
        score: LyricsMatchScore,
        query: LyricsMatchQuery
    ) -> Bool {
        let queryArtists = LyricsMatchRanker.artistTokens(query.artist)
        let candidateArtists = candidate.artists.flatMap(LyricsMatchRanker.artistTokens)
        return !queryArtists.isEmpty
            && !candidateArtists.isEmpty
            && !score.artistExact
            && !score.artistTransliterationMatch
            && !score.artistContains
    }
}
