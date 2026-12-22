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
        hasSyncedLyrics: Bool? = nil,
        prefetchedSyncedLyrics: String? = nil,
        prefetchedPlainLyrics: String? = nil
    ) -> OnlineLyricsCandidate {
        OnlineLyricsCandidate(
            source: source,
            songId: id,
            title: title,
            artists: artists,
            durationMs: durationMs,
            aliases: aliases,
            hasSyncedLyrics: hasSyncedLyrics,
            prefetchedSyncedLyrics: prefetchedSyncedLyrics,
            prefetchedPlainLyrics: prefetchedPlainLyrics
        )
    }

    @Test("多源统一模型：来源展示名、外部引用与网易云便捷转换")
    func onlineModelsAndNeteaseConversions() throws {
        #expect(LyricsProviderSource.allCases == [.netease, .lrclib, .amllTtmlDb])
        #expect(LyricsProviderSource.netease.id == "netease")
        #expect(LyricsProviderSource.netease.displayName == "网易云")
        #expect(LyricsProviderSource.lrclib.id == "lrclib")
        #expect(LyricsProviderSource.lrclib.displayName == "LRCLIB")
        #expect(LyricsProviderSource.amllTtmlDb.id == "amll-ttml-db")
        #expect(LyricsProviderSource.amllTtmlDb.displayName == "AMLL 逐字库")
        #expect(
            LyricsProviderSource.amllTtmlDb.externalRef(itemKey: "1700000001-1001-ab12.ttml")
                == "amll-ttml-db:raw:1700000001-1001-ab12.ttml"
        )
        #expect(LyricsProviderSource.amllTtmlDb.externalRef(songId: 1001) == "amll-ttml-db:ncm:1001")

        let encoded = try JSONEncoder().encode(LyricsProviderSource.amllTtmlDb)
        let decoded = try JSONDecoder().decode(LyricsProviderSource.self, from: encoded)
        #expect(decoded == .amllTtmlDb)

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
        #expect(!converted.isSuspectedRomajiLyrics)
        #expect(converted.lyricsPreview == nil)
        #expect(converted.lyricsPreviewTooltip == nil)
        #expect(converted.artistLine == "虚拟歌手甲 / 客串歌手乙")
        #expect(converted.aliasLine == "星河小舟")

        let payload = OnlineLyricsPayload(
            netease: NeteaseLyrics(songId: 1001, originalLRC: "[00:01.00]虚构原文", translatedLRC: "[00:01.00]虚构译文")
        )
        #expect(payload.source == .netease)
        #expect(payload.externalRef == "netease:song:1001")
        #expect(payload.isSynced)
        #expect(!payload.isSuspectedRomajiLyrics)
        #expect(payload.translatedLRC == "[00:01.00]虚构译文")

        let romajiPayload = OnlineLyricsPayload(
            source: .lrclib,
            externalRef: "lrclib:track:999",
            originalLRC: OnlineLyricsRankerQualityTests.fictionalRomajiLRC,
            isSynced: true
        )
        #expect(romajiPayload.isSuspectedRomajiLyrics)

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

    @Test("时间轴检测：支持按格式识别 LRC / YRC / TTML 时间标记")
    func containsTimedLineDetectsYRCAndTTML() {
        #expect(OnlineLyricsPayload.containsTimedLine(in: "[1200,3400](1200,500,0)星", format: .yrc))
        #expect(OnlineLyricsPayload.containsTimedLine(in: "  \t[0,500]正文", format: .yrc))
        #expect(!OnlineLyricsPayload.containsTimedLine(in: "[00:01.00]普通LRC行", format: .yrc))
        #expect(!OnlineLyricsPayload.containsTimedLine(in: #"{"t":0,"c":[{"tx":"作词"}]}"#, format: .yrc))

        #expect(
            OnlineLyricsPayload.containsTimedLine(
                in: #"<tt><body><div><p begin="0:01.000" end="0:04.000">虚构句</p></div></body></tt>"#,
                format: .ttml
            )
        )
        #expect(
            !OnlineLyricsPayload.containsTimedLine(
                in: #"<tt><body><div><p>无时间段落</p></div></body></tt>"#,
                format: .ttml
            )
        )
        #expect(
            !OnlineLyricsPayload.containsTimedLine(
                in: #"<tt><body><div><p begin="">空时间属性</p></div></body></tt>"#,
                format: .ttml
            )
        )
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

    @Test("同分排序：有时间轴/未知优先于纯文本，网易云优先于 LRCLIB，再按毫秒时长差升序")
    func equalScoreOrdersSyncedBeforeUnsyncedThenNeteaseThenDurationDelta() {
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
            candidates: [unsyncedClosest, syncedLooseInTolerance, syncedTieFirst, neteaseCloser],
            query: query
        )
        // 四条均为 100 分：
        // 有轴/未知优先于纯文本，且网易云优先于 LRCLIB，因此 neteaseCloser 即使输入靠后也排首位；
        // 同源 LRCLIB 内按时长差升序：syncedTieFirst(delta=200) 排在 syncedLooseInTolerance(delta=2500) 前；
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

@Suite("OnlineLyricsRankerQuality")
struct OnlineLyricsRankerQualityTests {

    static let fictionalRomajiLRC = """
    [00:01.00]Kimi no koto zutto omotte iru
    [00:05.00]Yoru no sora ni kaze ga fuku
    [00:09.00]Namida wa mou misenai yo
    """

    private func onlineCandidate(
        source: LyricsProviderSource,
        id: Int64,
        title: String,
        artists: [String],
        durationMs: Int64? = nil,
        hasSyncedLyrics: Bool? = nil,
        prefetchedSyncedLyrics: String? = nil,
        prefetchedPlainLyrics: String? = nil
    ) -> OnlineLyricsCandidate {
        OnlineLyricsCandidate(
            source: source,
            songId: id,
            title: title,
            artists: artists,
            durationMs: durationMs,
            hasSyncedLyrics: hasSyncedLyrics,
            prefetchedSyncedLyrics: prefetchedSyncedLyrics,
            prefetchedPlainLyrics: prefetchedPlainLyrics
        )
    }

    @Test("同分排序：网易云优先于 LRCLIB，即使 LRCLIB 时长差更小且输入靠前")
    func equalScorePrefersNeteaseOverLRCLibEvenWithLargerDurationDelta() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 234_000)
        let lrclibExactDuration = onlineCandidate(
            source: .lrclib, id: 10, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 234_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: "[00:01.00]夜の港に風が吹く\n[00:05.00]静かな波に星が揺れる"
        )
        let neteaseLargerDelta = onlineCandidate(
            source: .netease, id: 20, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 236_500
        )
        let ranked = LyricsMatchRanker.rankOnline(candidates: [lrclibExactDuration, neteaseLargerDelta], query: query)
        #expect(ranked.allSatisfy { $0.score.totalScore == 100 })
        #expect(ranked.map(\.candidate.id) == ["netease:song:20", "lrclib:track:10"])
    }

    @Test("同分来源优先级：AMLL 逐字库 > 网易云 > LRCLIB，且 AMLL 仍禁止自动高置信落位")
    func equalScorePrioritizesAMLLOverNeteaseOverLRCLibWhileBlockingAutoHigh() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: nil)
        let lrclib = onlineCandidate(
            source: .lrclib, id: 10, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: nil, hasSyncedLyrics: true
        )
        let netease = onlineCandidate(
            source: .netease, id: 20, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: nil
        )
        let amll = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 20,
            title: "星河纸船",
            artists: ["虚拟歌手甲"],
            durationMs: nil,
            hasSyncedLyrics: true,
            providerItemKey: "1700000004-13-new1.ttml",
            matchedNeteaseSongIds: [20],
            hasWordSyncedLyrics: true
        )

        let ranked = LyricsMatchRanker.rankOnline(candidates: [lrclib, netease, amll], query: query)
        #expect(ranked.allSatisfy { $0.score.totalScore == 80 })
        #expect(ranked.map(\.candidate.source) == [.amllTtmlDb, .netease, .lrclib])
        #expect(!ranked[0].score.isAutoHighEligible)
        #expect(ranked[0].score.confidence == .medium)
    }

    @Test("疑似罗马音候选：总分扣 55（45 分）、置信度锁定 .low、禁止自动落位，纯文本+罗马音同样锁定 .low")
    func suspectedRomajiCandidateIsPenalizedCappedAndDemoted() {
        let query = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手甲", durationMs: 200_000)
        let romajiExact = onlineCandidate(
            source: .lrclib, id: 1, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: Self.fictionalRomajiLRC
        )
        #expect(romajiExact.isSuspectedRomajiLyrics)
        #expect(romajiExact.lyricsPreview == "Kimi no koto zutto omotte iru / Yoru no sora ni kaze ga fuku")
        #expect(romajiExact.lyricsPreviewTooltip?.contains("\n") == true)

        // 歌名精确 +50 + 歌手精确 +30 + 近时长 +20 - 疑似罗马音 55 = 45
        let romajiScore = LyricsMatchRanker.score(candidate: romajiExact, query: query)
        #expect(romajiScore.totalScore == 45 && romajiScore.isSuspectedRomajiLyrics)
        #expect(romajiScore.confidence == .low && !romajiScore.isAutoHighEligible)

        // hasSyncedLyrics == false && isSuspectedRomajiLyrics == true 同时成立：仍锁定 .low 且不可自动落位
        let unsyncedRomaji = onlineCandidate(
            source: .lrclib, id: 4, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: false, prefetchedPlainLyrics: Self.fictionalRomajiLRC
        )
        let unsyncedRomajiScore = LyricsMatchRanker.score(candidate: unsyncedRomaji, query: query)
        #expect(unsyncedRomajiScore.totalScore == 45 && unsyncedRomajiScore.isSuspectedRomajiLyrics)
        #expect(unsyncedRomajiScore.confidence == .low && !unsyncedRomajiScore.isAutoHighEligible)

        // 同为 45 分的非罗马音候选（标题包含 +25 + 近时长 +20，缺歌手）必须排在疑似罗马音前
        let nonRomajiTie = onlineCandidate(
            source: .lrclib, id: 2, title: "星河纸船 (Live)", artists: [], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: "[00:01.00]夜の港に風が吹く\n[00:05.00]静かな波に星が揺れる"
        )
        let neteaseNormal = onlineCandidate(
            source: .netease, id: 3, title: "星河纸船", artists: ["虚拟歌手甲"], durationMs: 200_500
        )

        let ranked = LyricsMatchRanker.rankOnline(
            candidates: [unsyncedRomaji, romajiExact, nonRomajiTie, neteaseNormal], query: query
        )
        #expect(ranked.map(\.candidate.id) == ["netease:song:3", "lrclib:track:2", "lrclib:track:1", "lrclib:track:4"])
        #expect(ranked[1].score.totalScore == 45 && ranked[2].score.totalScore == 45)
        #expect(!ranked[1].score.isSuspectedRomajiLyrics && ranked[2].score.isSuspectedRomajiLyrics)
    }

    @Test("跨语种综合排序：紧时长(60) > 繁简/译名歌手差(55) > 1.5s跨语种(50) > 全匹配罗马音(45)")
    func crossLanguageOriginalBeatsArtistMismatchMissingMetaAndSuspectedRomaji() {
        let query = LyricsMatchQuery(title: "Empty Harbor", artist: "Aoki Haru", durationMs: 200_000)

        // 网易云跨语种紧时长：歌手音译(+30) + 近时长(+20) + 跨语种紧时长(+10) = 60 (.medium)
        let neteaseCrossTight = onlineCandidate(
            source: .netease, id: 101, title: "虚构空港", artists: ["青木ハル"], durationMs: 200_000
        )
        // 繁简/译名歌手差但精确歌名近时长：+50 -15 +20 = 55 (.low)
        let artistVariantClose = onlineCandidate(
            source: .netease, id: 102, title: "Empty Harbor", artists: ["阿奥基哈鲁"], durationMs: 201_200
        )
        // 跨语种同歌手 1.5s 时长差：歌手音译(+30) + 近时长(+20) = 50 (.low)
        let neteaseCrossMid = onlineCandidate(
            source: .netease, id: 103, title: "虚构空港", artists: ["青木ハル"], durationMs: 201_500
        )
        // 缺歌手缺时长精确歌名：+50 = 50 (.low)
        let missingArtistAndDuration = onlineCandidate(
            source: .netease, id: 104, title: "Empty Harbor", artists: [], durationMs: nil
        )
        // LRCLIB 元数据全匹配但疑似罗马音：+50 +30 +20 -55 = 45 (.low, !isAutoHighEligible)
        let lrclibRomajiExact = onlineCandidate(
            source: .lrclib, id: 105, title: "Empty Harbor", artists: ["Aoki Haru"], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: Self.fictionalRomajiLRC
        )

        let ranked = LyricsMatchRanker.rankOnline(
            candidates: [
                lrclibRomajiExact, missingArtistAndDuration, neteaseCrossMid, artistVariantClose, neteaseCrossTight
            ],
            query: query
        )
        #expect(ranked.map(\.candidate.id) == [
            "netease:song:101", "netease:song:102", "netease:song:103", "netease:song:104", "lrclib:track:105"
        ])
        #expect(ranked.map(\.score.totalScore) == [60, 55, 50, 50, 45])
        #expect(ranked[0].score.confidence == .medium && !ranked[0].score.isAutoHighEligible)
        #expect(ranked[1].score.confidence == .low && !ranked[1].score.isAutoHighEligible)
        #expect(ranked[2].score.confidence == .low && ranked[2].score.artistTransliterationMatch)
        #expect(ranked[4].score.confidence == .low && !ranked[4].score.isAutoHighEligible)
    }
}
