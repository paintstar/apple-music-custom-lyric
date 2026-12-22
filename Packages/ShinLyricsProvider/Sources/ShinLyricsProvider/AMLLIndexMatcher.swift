import Foundation

// AMLL 本机全量索引检索与候选构造（纯内存，不发任何搜索词至外部服务端）。
// 支持不区分大小写、NFKC 归一化、多语言 musicName 别名、罗马音↔假名音译、
// 歌手跨文字读音匹配与已知网易云 ID 精确置顶。

struct AMLLLocalSearchQuery: Equatable, Sendable {
    let title: String
    let artist: String?
    let album: String?
    let preferredNeteaseSongId: Int64?
    let limit: Int
}

enum AMLLIndexMatcher {

    private struct NormalizedQuery {
        let rawTitle: String
        let normalizedTitle: String
        let titleKana: String?
        let titleTokens: [String]
        let rawArtist: String?
        let artistTokens: Set<String>
        let normalizedAlbum: String
        let preferredNeteaseSongId: Int64?
    }

    private struct ScoredHit {
        let index: Int
        let entry: AMLLIndexEntry
        let isPreferredNetease: Bool
        let totalScore: Int
        let titleScore: Int
        let artistScore: Int
        let albumScore: Int
    }

    static func search(
        entries: [AMLLIndexEntry],
        query input: AMLLLocalSearchQuery
    ) -> (candidates: [OnlineLyricsCandidate], exactNeteaseMatchCount: Int) {
        let query = makeQuery(from: input)

        var hits: [ScoredHit] = []
        var exactNeteaseCount = 0

        for (index, entry) in entries.enumerated() {
            let isPreferred = query.preferredNeteaseSongId.map { entry.ncmMusicIds.contains($0) } ?? false
            if isPreferred {
                exactNeteaseCount += 1
            }
            if let hit = evaluate(entry: entry, index: index, query: query, isPreferred: isPreferred) {
                hits.append(hit)
            }
        }

        hits.sort { lhs, rhs in
            if lhs.isPreferredNetease != rhs.isPreferredNetease {
                return lhs.isPreferredNetease
            }
            if lhs.totalScore != rhs.totalScore {
                return lhs.totalScore > rhs.totalScore
            }
            if lhs.titleScore != rhs.titleScore {
                return lhs.titleScore > rhs.titleScore
            }
            if lhs.artistScore != rhs.artistScore {
                return lhs.artistScore > rhs.artistScore
            }
            if lhs.albumScore != rhs.albumScore {
                return lhs.albumScore > rhs.albumScore
            }
            return lhs.index < rhs.index
        }

        let cappedLimit = max(1, input.limit)
        let candidates = hits.prefix(cappedLimit).map { hit in
            makeCandidate(from: hit.entry, preferredNeteaseSongId: query.preferredNeteaseSongId)
        }
        return (candidates, exactNeteaseCount)
    }

    static func makeCandidate(
        from entry: AMLLIndexEntry,
        preferredNeteaseSongId: Int64? = nil
    ) -> OnlineLyricsCandidate {
        let primaryTitle = entry.musicNames.first ?? entry.rawLyricFile
        let aliases = Array(entry.musicNames.dropFirst())
        let songId: Int64
        if let preferredNeteaseSongId, entry.ncmMusicIds.contains(preferredNeteaseSongId) {
            songId = preferredNeteaseSongId
        } else {
            songId = entry.ncmMusicIds.first ?? 0
        }
        return OnlineLyricsCandidate(
            source: .amllTtmlDb,
            externalRef: LyricsProviderSource.amllTtmlDb.externalRef(itemKey: entry.rawLyricFile),
            songId: songId,
            title: primaryTitle,
            artists: entry.artists,
            album: entry.albums.first,
            durationMs: nil,
            aliases: aliases,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: nil,
            prefetchedPlainLyrics: nil,
            providerItemKey: entry.rawLyricFile,
            matchedNeteaseSongIds: entry.ncmMusicIds,
            hasWordSyncedLyrics: true
        )
    }

    private static func makeQuery(from input: AMLLLocalSearchQuery) -> NormalizedQuery {
        let trimmedTitle = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = LyricsMatchRanker.normalizeTitle(trimmedTitle)
        let titleKana = JapaneseRomajiTransliterator
            .toHiraganaIfLikelyRomaji(trimmedTitle)
            .map(LyricsMatchRanker.normalizeTitle)
            .flatMap { $0.isEmpty ? nil : $0 }
        let titleTokens = trimmedTitle
            .precomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace)
            .map { LyricsMatchRanker.normalizeTitle(String($0)) }
            .filter { !$0.isEmpty }
        let trimmedArtist = input.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistTokens = Set(LyricsMatchRanker.artistTokens(trimmedArtist))
        let normalizedAlbum = LyricsMatchRanker.normalizeTitle(
            input.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        )
        return NormalizedQuery(
            rawTitle: trimmedTitle,
            normalizedTitle: normalizedTitle,
            titleKana: titleKana,
            titleTokens: titleTokens,
            rawArtist: (trimmedArtist?.isEmpty == true) ? nil : trimmedArtist,
            artistTokens: artistTokens,
            normalizedAlbum: normalizedAlbum,
            preferredNeteaseSongId: input.preferredNeteaseSongId
        )
    }

    private static func evaluate(
        entry: AMLLIndexEntry,
        index: Int,
        query: NormalizedQuery,
        isPreferred: Bool
    ) -> ScoredHit? {
        let titleScore = scoreTitle(entry: entry, query: query)
        let artistScore = scoreArtist(entry: entry, query: query)
        let albumScore = scoreAlbum(entry: entry, query: query)

        let combinedTokenScore = (titleScore == 0 && query.titleTokens.count >= 2)
            ? scoreMultiTokenFreeform(entry: entry, tokens: query.titleTokens)
            : 0
        let effectiveTitleScore = max(titleScore, combinedTokenScore)

        let hasTextQuery = !query.normalizedTitle.isEmpty
            || !query.artistTokens.isEmpty
            || !query.normalizedAlbum.isEmpty
        let matched: Bool
        if isPreferred {
            matched = true
        } else if !hasTextQuery {
            matched = false
        } else if !query.normalizedTitle.isEmpty {
            matched = effectiveTitleScore > 0 || (artistScore >= 40 && albumScore >= 10)
        } else if !query.artistTokens.isEmpty {
            matched = artistScore > 0
        } else {
            matched = albumScore > 0
        }
        guard matched else { return nil }

        let totalScore = effectiveTitleScore + artistScore + albumScore
        return ScoredHit(
            index: index,
            entry: entry,
            isPreferredNetease: isPreferred,
            totalScore: totalScore,
            titleScore: effectiveTitleScore,
            artistScore: artistScore,
            albumScore: albumScore
        )
    }

    private static func scoreTitle(entry: AMLLIndexEntry, query: NormalizedQuery) -> Int {
        guard !query.normalizedTitle.isEmpty else { return 0 }
        var best = 0
        for name in entry.musicNames {
            let normalized = LyricsMatchRanker.normalizeTitle(name)
            guard !normalized.isEmpty else { continue }
            if normalized == query.normalizedTitle {
                return 100
            }
            if let queryKana = query.titleKana, normalized == queryKana {
                best = max(best, 90)
                continue
            }
            if let nameKana = JapaneseRomajiTransliterator
                .toHiraganaIfLikelyRomaji(name)
                .map(LyricsMatchRanker.normalizeTitle),
               nameKana == query.normalizedTitle {
                best = max(best, 90)
                continue
            }
            if normalized.hasPrefix(query.normalizedTitle) || query.normalizedTitle.hasPrefix(normalized) {
                best = max(best, 75)
            } else if normalized.contains(query.normalizedTitle) || query.normalizedTitle.contains(normalized) {
                best = max(best, 60)
            }
        }
        return best
    }

    private static func scoreArtist(entry: AMLLIndexEntry, query: NormalizedQuery) -> Int {
        guard !query.artistTokens.isEmpty else { return 0 }
        let candidateTokens = entry.artists.flatMap(LyricsMatchRanker.artistTokens)
        guard !candidateTokens.isEmpty else { return 0 }
        if !query.artistTokens.isDisjoint(with: candidateTokens) {
            return 45
        }
        if let rawArtist = query.rawArtist,
           entry.artists.contains(where: {
               JapaneseRomajiTransliterator.artistsMatchByJapaneseReading(rawArtist, $0)
           }) {
            return 40
        }
        let containsMatch = query.artistTokens.contains { queryToken in
            candidateTokens.contains { $0.contains(queryToken) || queryToken.contains($0) }
        }
        return containsMatch ? 25 : 0
    }

    private static func scoreAlbum(entry: AMLLIndexEntry, query: NormalizedQuery) -> Int {
        guard !query.normalizedAlbum.isEmpty else { return 0 }
        var best = 0
        for album in entry.albums {
            let normalized = LyricsMatchRanker.normalizeTitle(album)
            guard !normalized.isEmpty else { continue }
            if normalized == query.normalizedAlbum {
                return 20
            }
            if normalized.contains(query.normalizedAlbum) || query.normalizedAlbum.contains(normalized) {
                best = max(best, 10)
            }
        }
        return best
    }

    private static func scoreMultiTokenFreeform(entry: AMLLIndexEntry, tokens: [String]) -> Int {
        let haystack = (entry.musicNames + entry.artists + entry.albums)
            .map(LyricsMatchRanker.normalizeTitle)
            .filter { !$0.isEmpty }
        guard !haystack.isEmpty else { return 0 }
        let matchedCount = tokens.filter { token in
            haystack.contains { $0.contains(token) }
        }.count
        guard matchedCount == tokens.count else { return 0 }
        return 55
    }
}
