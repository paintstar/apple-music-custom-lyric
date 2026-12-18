import Foundation

// 多源在线歌词候选打分与排序扩展。
// 复用 LyricsMatchRanker 的伴奏过滤、歌名/歌手/跨文字音译与时长差打分规则，
// 额外约束纯文本无时间轴歌词（hasSyncedLyrics == false）与疑似罗马音歌词不可自动落位且同分靠后，
// 并在同分同质时优先网易云（更常携带原文与中文翻译）。

/// 多源打分后的候选（排序产物）。
public struct RankedOnlineCandidate: Identifiable, Equatable, Sendable {
    public let candidate: OnlineLyricsCandidate
    public let score: LyricsMatchScore

    public var id: String { candidate.id }

    public init(candidate: OnlineLyricsCandidate, score: LyricsMatchScore) {
        self.candidate = candidate
        self.score = score
    }
}

extension LyricsMatchRanker {

    /// 为单个多源在线候选打分。
    /// 若 `candidate.hasSyncedLyrics == false`，强制 `isAutoHighEligible = false` 且 `confidence` 最高不超过 `.medium`；
    /// 若 `candidate.isSuspectedRomajiLyrics == true`，扣分、禁止自动落位并锁定 `confidence == .low`。
    public static func score(
        candidate: OnlineLyricsCandidate,
        query: LyricsMatchQuery
    ) -> LyricsMatchScore {
        scoreCore(
            input: ScoreInput(
                title: candidate.title,
                artists: candidate.artists,
                durationMs: candidate.durationMs,
                aliases: candidate.aliases,
                hasSyncedLyrics: candidate.hasSyncedLyrics,
                isSuspectedRomajiLyrics: candidate.isSuspectedRomajiLyrics
            ),
            query: query
        )
    }

    /// 排除明确伴奏版本后按以下优先级排列多源候选：
    /// 1. 总分降序；
    /// 2. 非疑似罗马音优先于疑似罗马音；
    /// 3. 有时间轴或未知（`hasSyncedLyrics != false`）优先于明确纯文本；
    /// 4. 网易云优先于 LRCLIB；
    /// 5. 原始毫秒时长差升序（已知优先）；
    /// 6. 保留输入顺序。
    public static func rankOnline(
        candidates: [OnlineLyricsCandidate],
        query: LyricsMatchQuery
    ) -> [RankedOnlineCandidate] {
        candidates
            .filter { !isInstrumentalVersion($0.title) }
            .enumerated()
            .map { index, candidate in
                (
                    index: index,
                    ranked: RankedOnlineCandidate(
                        candidate: candidate,
                        score: score(candidate: candidate, query: query)
                    )
                )
            }
            .sorted { lhs, rhs in
                if lhs.ranked.score.totalScore != rhs.ranked.score.totalScore {
                    return lhs.ranked.score.totalScore > rhs.ranked.score.totalScore
                }
                let leftNotRomaji = !lhs.ranked.score.isSuspectedRomajiLyrics
                let rightNotRomaji = !rhs.ranked.score.isSuspectedRomajiLyrics
                if leftNotRomaji != rightNotRomaji {
                    return leftNotRomaji
                }
                let leftSyncedOrUnknown = lhs.ranked.candidate.hasSyncedLyrics != false
                let rightSyncedOrUnknown = rhs.ranked.candidate.hasSyncedLyrics != false
                if leftSyncedOrUnknown != rightSyncedOrUnknown {
                    return leftSyncedOrUnknown
                }
                let leftIsNetease = lhs.ranked.candidate.source == .netease
                let rightIsNetease = rhs.ranked.candidate.source == .netease
                if leftIsNetease != rightIsNetease {
                    return leftIsNetease
                }
                switch (lhs.ranked.score.durationDeltaMs, rhs.ranked.score.durationDeltaMs) {
                case let (left?, right?) where left != right:
                    return left < right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.index < rhs.index
                }
            }
            .map { $0.ranked }
    }
}
