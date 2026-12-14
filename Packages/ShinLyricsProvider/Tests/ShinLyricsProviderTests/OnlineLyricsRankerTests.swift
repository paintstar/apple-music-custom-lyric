import Foundation
import Testing
@testable import ShinLyricsProvider

// 多源统一模型与多源打分排序器单测（纯函数，原创虚构曲目）。

@Suite("OnlineLyricsRanker")
struct OnlineLyricsRankerTests {

    private func onlineCandidate(
        source: LyricsProviderSource,
        id: Int64,
        title: String,
        artists: [String],
        durationMs: Int64? = nil,
        aliases: [String] = [],
        hasSyncedLyrics: Bool? = nil
    ) -> OnlineLyricsCandidate {
        OnlineLyricsCandidate(
            source: source,
            songId: id,
            title: title,
            artists: artists,
            durationMs: durationMs,
            aliases: aliases,
            hasSyncedLyrics: hasSyncedLyrics
        )
    }

    @Test("多源统一模型：来源展示名、外部引用与网易云便捷转换")
    func onlineModelsAndNeteaseConversions() throws {
        #expect(LyricsProviderSource.allCases == [.netease, .lrclib])
        #expect(LyricsProviderSource.netease.id == "netease")
        #expect(LyricsProviderSource.netease.displayName == "网易云")
        #expect(LyricsProviderSource.lrclib.id == "lrclib")
        #expect(LyricsProviderSource.lrclib.displayName == "LRCLIB")

        let encoded = try JSONEncoder().encode(LyricsProviderSource.lrclib)
        let decoded = try JSONDecoder().decode(LyricsProviderSource.self, from: encoded)
        #expect(decoded == .lrclib)

        let netease = NeteaseSongCandidate(
            songId: 1001,
            title: "星河纸船",
            artists: ["虚拟歌手甲", "客串歌手乙"],
            album: "虚构夜航集",
            durationMs: 234_000,
            aliases: ["星河小舟"]
        )
        let converted = OnlineLyricsCandidate(netease: netease)
        #expect(converted.source == .netease)
        #expect(converted.externalRef == "netease:song:1001")
        #expect(converted.id == "netease:song:1001")
        #expect(converted.hasSyncedLyrics == nil)
        #expect(converted.prefetchedSyncedLyrics == nil)
        #expect(converted.prefetchedPlainLyrics == nil)
        #expect(converted.artistLine == "虚拟歌手甲 / 客串歌手乙")
        #expect(converted.aliasLine == "星河小舟")

        let payload = OnlineLyricsPayload(
            netease: NeteaseLyrics(songId: 1001, originalLRC: "[00:01.00]虚构原文", translatedLRC: "[00:01.00]虚构译文")
        )
        #expect(payload.source == .netease)
        #expect(payload.externalRef == "netease:song:1001")
        #expect(payload.isSynced)
        #expect(payload.translatedLRC == "[00:01.00]虚构译文")

        let unsyncedNeteasePayload = OnlineLyricsPayload(
            netease: NeteaseLyrics(songId: 1002, originalLRC: "虚构无时间轴纯文本\n第二行纯文本", translatedLRC: nil)
        )
        #expect(!unsyncedNeteasePayload.isSynced)

        let invalidSecondsNeteasePayload = OnlineLyricsPayload(
            netease: NeteaseLyrics(songId: 1003, originalLRC: "[00:60.00]非法秒数行", translatedLRC: nil)
        )
        #expect(!invalidSecondsNeteasePayload.isSynced)

        let mappedErrors: [OnlineLyricsError] = [
            OnlineLyricsError(netease: .network("超时")),
            OnlineLyricsError(netease: .httpStatus(500)),
            OnlineLyricsError(netease: .apiChanged("字段变更")),
            OnlineLyricsError(netease: .noLyrics),
            OnlineLyricsError(netease: .emptyQuery),
            OnlineLyricsError(netease: .noResults),
            OnlineLyricsError(netease: .restricted)
        ]
        #expect(mappedErrors.allSatisfy { !$0.userMessage.isEmpty })
    }

    @Test("时间轴检测：识别合法行首 LRC 时间标签，拒绝非法秒数与纯文本", arguments: [
        ("[00:01.00]虚构同步行", true),
        ("  \t[1:05.5]带缩进与单分一位小数", true),
        ("[120:59:999]三位分钟与双冒号毫秒", true),
        ("[00:00]整秒时间标签", true),
        ("\u{FEFF}[00:02.30]带BOM首行", true),
        ("[ti:虚构歌名]\r\n[00:12.34]CRLF后续同步行", true),
        ("[ar:虚构歌手]\r[00:12.34]CR后续同步行", true),
        ("", false),
        ("   \n\t  ", false),
        ("普通纯文本第一行\n普通纯文本第二行", false),
        ("[ti:虚构歌名]\n[ar:虚构歌手]\n无时间标签正文", false),
        ("正文中间出现 [00:10.00] 不算行首标签", false),
        ("[00:60.00]秒数超出00至59范围", false),
        ("[01:99.00]非法秒数99", false),
        ("[00:5.00]单位秒数不合法", false),
        ("[1234:00.00]四位分钟超范围", false),
        ("[00:01.1234]四位小数超范围", false)
    ])
    func containsTimedLineDetectsValidLRCTimestamps(text: String, expected: Bool) {
        #expect(OnlineLyricsPayload.containsTimedLine(in: text) == expected)
    }

    @Test("无时间轴纯文本歌词（hasSyncedLyrics == false）禁止自动落位且置信度上限为 medium")
    func unsyncedLyricsBlocksAutoHighAndCapsConfidenceAtMedium() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 234_000)

        let unsyncedExact = onlineCandidate(
            source: .lrclib,
            id: 201,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 234_000,
            hasSyncedLyrics: false
        )
        let unsyncedScore = LyricsMatchRanker.score(candidate: unsyncedExact, query: query)
        #expect(unsyncedScore.titleExact)
        #expect(unsyncedScore.artistExact)
        #expect(unsyncedScore.totalScore == 100)
        #expect(!unsyncedScore.isAutoHighEligible)
        #expect(unsyncedScore.confidence == .medium)

        // 同样条件的同步歌词与未知状态歌词可以达到 high 且自动落位
        let syncedScore = LyricsMatchRanker.score(
            candidate: onlineCandidate(
                source: .lrclib,
                id: 202,
                title: "星河纸船",
                artists: ["虚拟歌手甲"],
                durationMs: 234_000,
                hasSyncedLyrics: true
            ),
            query: query
        )
        #expect(syncedScore.isAutoHighEligible)
        #expect(syncedScore.confidence == .high)

        let unknownSyncScore = LyricsMatchRanker.score(
            candidate: onlineCandidate(
                source: .netease,
                id: 203,
                title: "星河纸船",
                artists: ["虚拟歌手甲"],
                durationMs: 234_000,
                hasSyncedLyrics: nil
            ),
            query: query
        )
        #expect(unknownSyncScore.isAutoHighEligible)
        #expect(unknownSyncScore.confidence == .high)

        // 跨文字音译 + 近时长场景下，hasSyncedLyrics == false 同样不能自动落位
        let transliterationQuery = LyricsMatchQuery(title: "kawakiwoameku", artist: "虚拟原唱A", durationMs: 251_000)
        let unsyncedTranslitScore = LyricsMatchRanker.score(
            candidate: onlineCandidate(
                source: .lrclib,
                id: 204,
                title: "カワキヲアメク",
                artists: ["虚拟原唱A"],
                durationMs: 251_100,
                hasSyncedLyrics: false
            ),
            query: transliterationQuery
        )
        #expect(unsyncedTranslitScore.titleTransliterationMatch)
        #expect(!unsyncedTranslitScore.isAutoHighEligible)
        #expect(unsyncedTranslitScore.confidence == .medium)

        // 本身低分的无时间轴候选仍保持 .low（不抬升到 .medium）
        let lowUnsyncedScore = LyricsMatchRanker.score(
            candidate: onlineCandidate(
                source: .lrclib,
                id: 205,
                title: "完全无关的歌名",
                artists: ["无关歌手"],
                durationMs: 260_000,
                hasSyncedLyrics: false
            ),
            query: query
        )
        #expect(!lowUnsyncedScore.isAutoHighEligible)
        #expect(lowUnsyncedScore.confidence == .low)
    }

    @Test("同分排序：优先有时间轴（hasSyncedLyrics != false），再按毫秒时长差升序，最后保序")
    func equalScoreOrdersSyncedBeforeUnsyncedThenDurationDeltaThenInputOrder() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 234_000)
        let unsyncedClosest = onlineCandidate(
            source: .lrclib,
            id: 1,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 234_000,
            hasSyncedLyrics: false
        )
        let syncedLooseInTolerance = onlineCandidate(
            source: .lrclib,
            id: 2,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 236_500,
            hasSyncedLyrics: true
        )
        let neteaseCloser = onlineCandidate(
            source: .netease,
            id: 3,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 234_200,
            hasSyncedLyrics: nil
        )
        let syncedTieFirst = onlineCandidate(
            source: .lrclib,
            id: 4,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: 233_800,
            hasSyncedLyrics: true
        )

        let ranked = LyricsMatchRanker.rankOnline(
            candidates: [unsyncedClosest, syncedLooseInTolerance, neteaseCloser, syncedTieFirst],
            query: query
        )
        // 四条均为 100 分：
        // neteaseCloser(delta=200) 与 syncedTieFirst(delta=200) 均为有轴/未知，按输入顺序排前两位；
        // syncedLooseInTolerance(delta=2500) 排第三；
        // unsyncedClosest 即使 delta=0 也因无时间轴排在最后。
        #expect(ranked.allSatisfy { $0.score.totalScore == 100 })
        #expect(ranked.map(\.candidate.id) == [
            "netease:song:3",
            "lrclib:track:4",
            "lrclib:track:2",
            "lrclib:track:1"
        ])
    }

    @Test("伴奏过滤与时长差排序：多源 rankOnline 与既有网易云 rank 行为完全一致")
    func instrumentalFilteringAndOrderingMatchNeteaseRanker() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 234_000)
        let neteaseCandidates = [
            NeteaseSongCandidate(songId: 1, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 236_500),
            NeteaseSongCandidate(songId: 2, title: "星河纸船（伴奏）", artists: ["虚拟歌手甲"], durationMs: 234_000),
            NeteaseSongCandidate(songId: 90, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 234_300),
            NeteaseSongCandidate(songId: 3, title: "星河纸船 - Instrumental", artists: ["虚拟歌手甲"], durationMs: 234_000),
            NeteaseSongCandidate(songId: 40, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 233_700),
            NeteaseSongCandidate(songId: 5, title: "星河纸船 (Live)", artists: ["虚拟歌手甲"], durationMs: 234_000),
            NeteaseSongCandidate(songId: 6, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: nil)
        ]

        let neteaseRanked = LyricsMatchRanker.rank(candidates: neteaseCandidates, query: query)
        let onlineRanked = LyricsMatchRanker.rankOnline(
            candidates: neteaseCandidates.map(OnlineLyricsCandidate.init(netease:)),
            query: query
        )

        #expect(onlineRanked.map(\.candidate.songId) == neteaseRanked.map(\.candidate.songId))
        #expect(onlineRanked.map(\.score) == neteaseRanked.map(\.score))
    }
}
