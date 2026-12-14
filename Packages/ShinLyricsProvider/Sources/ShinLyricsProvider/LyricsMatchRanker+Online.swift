import Foundation

// 多源在线歌词候选打分与排序扩展。
// 复用 LyricsMatchRanker 的伴奏过滤、歌名/歌手/跨文字音译与时长差打分规则，
// 额外约束纯文本无时间轴歌词（hasSyncedLyrics == false）不可自动落位且同分靠后。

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
    /// 若 `candidate.hasSyncedLyrics == false`，强制 `isAutoHighEligible = false` 且 `confidence` 最高不超过 `.medium`。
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
                hasSyncedLyrics: candidate.hasSyncedLyrics
            ),
            query: query
        )
    }

    /// 排除明确伴奏版本后按总分降序排列多源候选；
    /// 同分时优先有时间轴（`hasSyncedLyrics != false`），其次原始毫秒时长差升序（已知优先），
    /// 仍相同则保留输入顺序。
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
                let leftSyncedOrUnknown = lhs.ranked.candidate.hasSyncedLyrics != false
                let rightSyncedOrUnknown = rhs.ranked.candidate.hasSyncedLyrics != false
                if leftSyncedOrUnknown != rightSyncedOrUnknown {
                    return leftSyncedOrUnknown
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
