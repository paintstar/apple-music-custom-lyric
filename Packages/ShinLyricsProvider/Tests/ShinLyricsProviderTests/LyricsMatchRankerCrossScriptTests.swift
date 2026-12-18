import Foundation
import Testing
@testable import ShinLyricsProvider

// 跨文字体系与音译匹配打分单测（纯函数，原创虚构曲目）。

@Suite("LyricsMatchRankerCrossScript")
struct LyricsMatchRankerCrossScriptTests {

    private func candidate(
        id: Int64, title: String, artists: [String], durationMs: Int64? = nil, aliases: [String] = []
    ) -> NeteaseSongCandidate {
        NeteaseSongCandidate(songId: id, title: title, artists: artists, durationMs: durationMs, aliases: aliases)
    }

    @Test("平假名与片假名歌名和歌手名归一等价")
    func hiraganaAndKatakanaNormalizeEqually() {
        #expect(LyricsMatchRanker.normalizeTitle("かわきをあめく") == LyricsMatchRanker.normalizeTitle("カワキヲアメク"))
        let score = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "カワキヲアメク", artists: ["テストカシュ"], durationMs: 251_000),
            query: LyricsMatchQuery(title: "かわきをあめく", artist: "てすとかしゅ", durationMs: 251_200)
        )
        #expect(score.titleExact)
        #expect(!score.titleTransliterationMatch)
        #expect(score.artistExact)
        #expect(score.isAutoHighEligible)
    }

    @Test("罗马音 kawakiwoameku 匹配 カワキヲアメク：高分排在翻唱前，且三证齐全可自动落位")
    func romajiTransliterationRanksAheadOfCoverAndAutoEligibleWithDuration() {
        let query = LyricsMatchQuery(title: "kawakiwoameku", artist: "虚拟原唱A", durationMs: 251_000)
        let original = candidate(id: 10, title: "カワキヲアメク", artists: ["虚拟原唱A"], durationMs: 251_800)
        let romajiCover = candidate(id: 20, title: "kawakiwoameku (Cover)", artists: ["虚拟原唱A"], durationMs: 251_000)
        let kanaCover = candidate(id: 30, title: "カワキヲアメク（翻唱）", artists: ["虚拟翻唱B"], durationMs: 251_000)

        let ranked = LyricsMatchRanker.rank(candidates: [romajiCover, kanaCover, original], query: query)
        #expect(ranked.map(\.candidate.songId) == [10, 20, 30])

        let topScore = ranked[0].score
        #expect(!topScore.titleExact)
        #expect(topScore.titleTransliterationMatch)
        #expect(!topScore.titleAliasMatch)
        #expect(topScore.totalScore == 95)
        #expect(topScore.confidence == .high)
        #expect(topScore.isAutoHighEligible)

        let coverScore = ranked[1].score
        #expect(!coverScore.titleTransliterationMatch)
        #expect(coverScore.titleContains)
        #expect(coverScore.totalScore == 75)
        #expect(!coverScore.isAutoHighEligible)
    }

    @Test("罗马音音译匹配缺少时长或时长超差时不自动落位，降为疑似匹配")
    func romajiTransliterationRequiresConfirmedCloseDuration() {
        let query = LyricsMatchQuery(title: "kawakiwoameku", artist: "虚拟原唱A", durationMs: 251_000)
        let noDuration = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "カワキヲアメク", artists: ["虚拟原唱A"]),
            query: query
        )
        #expect(noDuration.titleTransliterationMatch)
        #expect(noDuration.totalScore == 75)
        #expect(!noDuration.isAutoHighEligible)
        #expect(noDuration.confidence == .medium)

        let looseDuration = LyricsMatchRanker.score(
            candidate: candidate(id: 2, title: "カワキヲアメク", artists: ["虚拟原唱A"], durationMs: 256_000),
            query: query
        )
        #expect(looseDuration.titleTransliterationMatch)
        #expect(!looseDuration.isAutoHighEligible)
        #expect(looseDuration.confidence == .medium)
    }

    @Test("反向音译：假名查询匹配罗马音候选标题")
    func kanaQueryMatchesRomajiCandidateTitle() {
        let score = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "KawakiwoAmeku", artists: ["虚拟原唱A"], durationMs: 251_000),
            query: LyricsMatchQuery(title: "カワキヲアメク", artist: "虚拟原唱A", durationMs: 251_500)
        )
        #expect(!score.titleExact)
        #expect(score.titleTransliterationMatch)
        #expect(score.totalScore == 95)
        #expect(score.isAutoHighEligible)
    }

    @Test("别名命中给 +40 且不叠加包含分、不直接触发自动落位")
    func aliasMatchBoostsScoreWithoutAutoEligibility() {
        let query = LyricsMatchQuery(title: "星河译名", artist: "虚拟歌手X", durationMs: 220_000)
        let aliased = candidate(
            id: 1,
            title: "星河译名（虚构原题）",
            artists: ["虚拟歌手X"],
            durationMs: 220_000,
            aliases: ["星河译名"]
        )
        let score = LyricsMatchRanker.score(candidate: aliased, query: query)
        #expect(!score.titleExact)
        #expect(!score.titleTransliterationMatch)
        #expect(score.titleAliasMatch)
        #expect(score.titleContains)
        // 别名 +40 + 歌手 +30 + 时长 +20 = 90（不与包含 +25 叠加）
        #expect(score.totalScore == 90)
        #expect(!score.isAutoHighEligible)
        #expect(score.confidence == .medium)
    }

    @Test("罗马音查询通过假名音译命中候选别名")
    func romajiQueryMatchesKanaAlias() {
        let query = LyricsMatchQuery(title: "kawakiwoameku", artist: "虚拟歌手X", durationMs: 220_000)
        let aliased = candidate(
            id: 1,
            title: "虚构汉字主标题",
            artists: ["虚拟歌手X"],
            durationMs: 220_000,
            aliases: ["カワキヲアメク"]
        )
        let score = LyricsMatchRanker.score(candidate: aliased, query: query)
        #expect(!score.titleExact)
        #expect(!score.titleTransliterationMatch)
        #expect(score.titleAliasMatch)
        #expect(score.totalScore == 90)
        #expect(!score.isAutoHighEligible)
        #expect(score.confidence == .medium)
    }

    @Test("平片假名歌名+日语歌手音译+已知近时长 → 100 分高度匹配且可自动落位")
    func kanaTitleWithJapaneseArtistTransliterationIsHigh() {
        let query = LyricsMatchQuery(title: "かわきをあめく", artist: "Minami", durationMs: 251_000)
        let score = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "カワキヲアメク", artists: ["美波"], durationMs: 251_000),
            query: query
        )
        #expect(score.titleExact)
        #expect(!score.artistExact)
        #expect(score.artistTransliterationMatch)
        #expect(score.totalScore == 100)
        #expect(score.confidence == .high)
        #expect(score.isAutoHighEligible)
    }

    @Test("罗马音歌名+日语歌手音译三证齐全 → 高度匹配并排在罗马音翻唱之前")
    func romajiTitleAndJapaneseArtistTransliterationBeatsCover() {
        let query = LyricsMatchQuery(title: "Kawakiwoameku", artist: "Minami", durationMs: 251_000)
        let original = candidate(id: 10, title: "カワキヲアメク", artists: ["美波"], durationMs: 251_000)
        let cover = candidate(id: 20, title: "Kawaki wo Ameku", artists: ["Sati Akura"], durationMs: 252_400)

        let ranked = LyricsMatchRanker.rank(candidates: [cover, original], query: query)
        #expect(ranked.map(\.candidate.songId) == [10, 20])
        #expect(ranked[0].score.titleTransliterationMatch)
        #expect(ranked[0].score.artistTransliterationMatch)
        #expect(ranked[0].score.totalScore == 95)
        #expect(ranked[0].score.confidence == .high)
        #expect(ranked[0].score.isAutoHighEligible)
        #expect(!ranked[1].score.artistTransliterationMatch)
        #expect(ranked[1].score.confidence != .high)
        #expect(!ranked[1].score.isAutoHighEligible)
    }

    @Test("歌手音译匹配缺少时长或时长差 >3s 时不自动落位")
    func artistTransliterationRequiresConfirmedCloseDuration() {
        let query = LyricsMatchQuery(title: "かわきをあめく", artist: "Minami", durationMs: 251_000)
        let noDuration = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "カワキヲアメク", artists: ["美波"]),
            query: query
        )
        #expect(noDuration.artistTransliterationMatch)
        #expect(!noDuration.isAutoHighEligible)
        #expect(noDuration.confidence == .medium)

        let looseDuration = LyricsMatchRanker.score(
            candidate: candidate(id: 2, title: "カワキヲアメク", artists: ["美波"], durationMs: 255_000),
            query: query
        )
        #expect(looseDuration.artistTransliterationMatch)
        #expect(!looseDuration.isAutoHighEligible)
        #expect(looseDuration.confidence == .medium)
    }

    @Test("跨语种同歌手紧时长（≤1s）加 10 分但不自动落位，超 1s 不加分")
    func crossLanguageTightDurationBonusAppliesWithinOneSecond() {
        let query = LyricsMatchQuery(title: "Empty Harbor", artist: "Aoki Haru", durationMs: 200_000)
        let tight = LyricsMatchRanker.score(
            candidate: candidate(id: 1, title: "虚构空港", artists: ["青木ハル"], durationMs: 201_000), query: query
        )
        let loose = LyricsMatchRanker.score(
            candidate: candidate(id: 2, title: "虚构空港", artists: ["青木ハル"], durationMs: 201_001), query: query
        )
        #expect(tight.artistTransliterationMatch && tight.totalScore == 60 && tight.confidence == .medium)
        #expect(!tight.isAutoHighEligible && loose.totalScore == 50 && loose.confidence == .low)
    }

    @Test("繁简/译名歌手差但精确歌名近时长（55 分）高于缺歌手缺时长（50 分）且低于跨语种同歌手紧时长（60 分）")
    func artistVariantExactTitleCloseDurationRanksBetweenCrossLanguageTightAndMissingMeta() {
        let query = LyricsMatchQuery(title: "Empty Harbor", artist: "Aoki Haru", durationMs: 200_000)
        let crossLanguageTight = candidate(id: 1, title: "虚构空港", artists: ["青木ハル"], durationMs: 200_500)
        let translatedArtistClose = candidate(id: 2, title: "Empty Harbor", artists: ["阿奥基哈鲁"], durationMs: 201_200)
        let missingArtistAndDuration = candidate(id: 3, title: "Empty Harbor", artists: [], durationMs: nil)
        let ranked = LyricsMatchRanker.rank(
            candidates: [missingArtistAndDuration, translatedArtistClose, crossLanguageTight], query: query
        )
        #expect(ranked.map(\.candidate.songId) == [1, 2, 3])
        #expect(ranked.map(\.score.totalScore) == [60, 55, 50])
        #expect(ranked[1].score.confidence == .low && !ranked[1].score.isAutoHighEligible)
    }

    @Test("M2 同语种同歌手无关歌（时长差 0ms）不触发 +10 加分，排在精确同名译名/冲突歌手版本（55 分）之后")
    func sameWritingSystemUnrelatedSongDoesNotGetCrossLanguageBonus() {
        // 1) 同为拉丁文字体系：跨文字体系候选（60 .medium）> 精确同名冲突歌手（55 .low）> 同语种同歌手无关歌（50 .low）
        let latinQuery = LyricsMatchQuery(title: "Empty Harbor", artist: "Aoki Haru", durationMs: 200_000)
        let crossScriptTight = candidate(id: 1, title: "虚构空港", artists: ["青木ハル"], durationMs: 200_000)
        let sameTitleTranslatedArtist = candidate(id: 2, title: "Empty Harbor", artists: ["阿奥基哈鲁"], durationMs: 201_200)
        let sameScriptUnrelated = candidate(id: 3, title: "Silent Avenue", artists: ["Aoki Haru"], durationMs: 200_000)

        let latinRanked = LyricsMatchRanker.rank(
            candidates: [sameScriptUnrelated, sameTitleTranslatedArtist, crossScriptTight],
            query: latinQuery
        )
        #expect(latinRanked.map(\.candidate.songId) == [1, 2, 3])
        #expect(latinRanked.map(\.score.totalScore) == [60, 55, 50])
        #expect(latinRanked[0].score.confidence == .medium && !latinRanked[0].score.isAutoHighEligible)
        #expect(latinRanked[1].score.confidence == .low && !latinRanked[1].score.isAutoHighEligible)
        #expect(latinRanked[2].score.confidence == .low && !latinRanked[2].score.isAutoHighEligible)

        // 2) 同为中文东亚文字体系：精确同名冲突歌手（55 .low）> 同语种同歌手无关歌（0ms 时长差，50 .low）
        let cjkQuery = LyricsMatchQuery(title: "星河纸船", artist: "虚拟歌手X", durationMs: 200_000)
        let cjkSameTitleWrongArtist = candidate(id: 10, title: "星河纸船", artists: ["虚拟译名歌手"], durationMs: 200_500)
        let cjkUnrelatedSameArtist = candidate(id: 20, title: "海港回声", artists: ["虚拟歌手X"], durationMs: 200_000)

        let cjkRanked = LyricsMatchRanker.rank(
            candidates: [cjkUnrelatedSameArtist, cjkSameTitleWrongArtist],
            query: cjkQuery
        )
        #expect(cjkRanked.map(\.candidate.songId) == [10, 20])
        #expect(cjkRanked.map(\.score.totalScore) == [55, 50])
        #expect(cjkRanked.allSatisfy { $0.score.confidence == .low && !$0.score.isAutoHighEligible })
    }
}
