import Foundation
import ShinLyricsProvider

/// Mock 多源服务：`--mock` 演示专用，纯内存返回原创虚构候选与歌词，零网络访问、零磁盘落盘。
struct MockLyricsFetchService: LyricsFetchServicing {
    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty || !trimmedTitle.isEmpty else {
            throw OnlineLyricsError.emptyQuery
        }
        try await Task.sleep(for: .milliseconds(200))
        switch source {
        case .netease: return Self.mockNeteaseCandidates()
        case .lrclib: return Self.mockLRCLibCandidates()
        case .amllTtmlDb:
            return Self.mockAMLLCandidates(
                title: trimmedTitle.isEmpty ? trimmedQuery : trimmedTitle,
                artist: artist,
                preferredNeteaseSongId: nil
            ).candidates
        }
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        try await Task.sleep(for: .milliseconds(200))
        switch candidate.source {
        case .netease:
            if candidate.songId == 9_100_101 {
                return OnlineLyricsPayload(
                    source: .netease,
                    externalRef: candidate.externalRef,
                    originalLRC: Self.mockNeteaseYRC,
                    translatedLRC: Self.mockNeteaseYTLRC,
                    isSynced: true,
                    format: .yrc,
                    romanizedLRC: nil,
                    fallbackLRC: Self.mockSyncedLRC,
                    fallbackTranslatedLRC: Self.mockTranslatedLRC
                )
            }
            return OnlineLyricsPayload(
                source: .netease,
                externalRef: candidate.externalRef,
                originalLRC: Self.mockSyncedLRC,
                translatedLRC: Self.mockTranslatedLRC,
                isSynced: true
            )
        case .lrclib:
            return Self.mockLRCLibPayload(for: candidate)
        case .amllTtmlDb:
            let xml = candidate.providerItemKey == "demo-harbor-echo.ttml"
                ? Self.mockAMLLHarborTTML
                : Self.mockAMLLSyncedTTML
            return OnlineLyricsPayload(
                source: .amllTtmlDb,
                externalRef: candidate.externalRef,
                originalLRC: xml,
                translatedLRC: nil,
                isSynced: true,
                format: .ttml
            )
        }
    }

    func searchAMLLSongs(
        title: String,
        artist: String?,
        album: String?,
        preferredNeteaseSongId: Int64?,
        forceRefreshIndex: Bool
    ) async throws -> AMLLSearchResponse {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasQuery = !trimmedTitle.isEmpty || !trimmedArtist.isEmpty
            || !trimmedAlbum.isEmpty || (preferredNeteaseSongId ?? 0) > 0
        guard hasQuery else {
            throw OnlineLyricsError.emptyQuery
        }
        try await Task.sleep(for: .milliseconds(160))
        let built = Self.mockAMLLCandidates(
            title: trimmedTitle.isEmpty ? "模拟歌曲" : trimmedTitle,
            artist: trimmedArtist.isEmpty ? nil : trimmedArtist,
            preferredNeteaseSongId: preferredNeteaseSongId
        )
        return AMLLSearchResponse(
            candidates: built.candidates,
            indexStatus: Self.mockAMLLStatus(isFromCache: !forceRefreshIndex),
            exactNeteaseMatchCount: built.exactNeteaseMatchCount,
            usedOfflineFallback: false
        )
    }

    func refreshAMLLIndex() async throws -> AMLLIndexStatus {
        try await Task.sleep(for: .milliseconds(160))
        return Self.mockAMLLStatus(isFromCache: false)
    }

    func currentAMLLIndexStatus() async -> AMLLIndexStatus? {
        Self.mockAMLLStatus(isFromCache: true)
    }

    func findCachedAMLLMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate? {
        switch neteaseSongId {
        case 9_100_101:
            return OnlineLyricsCandidate(
                source: .amllTtmlDb,
                songId: 9_100_101,
                title: "模拟歌曲",
                artists: ["演示歌手一"],
                album: "虚构逐字演示辑",
                aliases: ["模拟逐字版本"],
                hasSyncedLyrics: true,
                providerItemKey: "demo-synced-lines.ttml",
                matchedNeteaseSongIds: [9_100_101],
                hasWordSyncedLyrics: true
            )
        case 9_100_202:
            return OnlineLyricsCandidate(
                source: .amllTtmlDb,
                songId: 9_100_202,
                title: "模拟歌曲 (海风逐字版)",
                artists: ["演示歌手一"],
                album: "虚构海港声景",
                aliases: ["Harbor Echo Demo"],
                hasSyncedLyrics: true,
                providerItemKey: "demo-harbor-echo.ttml",
                matchedNeteaseSongIds: [9_100_202],
                hasWordSyncedLyrics: true
            )
        default:
            return nil
        }
    }

    private static func mockLRCLibPayload(for candidate: OnlineLyricsCandidate) -> OnlineLyricsPayload {
        if let synced = candidate.prefetchedSyncedLyrics, !synced.isEmpty {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: candidate.externalRef,
                originalLRC: synced,
                translatedLRC: nil,
                isSynced: true
            )
        }
        if let plain = candidate.prefetchedPlainLyrics, !plain.isEmpty {
            return OnlineLyricsPayload(
                source: .lrclib,
                externalRef: candidate.externalRef,
                originalLRC: plain,
                translatedLRC: nil,
                isSynced: false
            )
        }
        return OnlineLyricsPayload(
            source: .lrclib,
            externalRef: candidate.externalRef,
            originalLRC: Self.mockLRCLibSyncedLRC,
            translatedLRC: nil,
            isSynced: true
        )
    }

    private static func mockAMLLStatus(isFromCache: Bool) -> AMLLIndexStatus {
        AMLLIndexStatus(
            entryCount: 1_280,
            updatedAt: Date(),
            isFromCache: isFromCache,
            etag: "\"mock-amll-v1\""
        )
    }

    private static func mockAMLLCandidates(
        title: String,
        artist: String?,
        preferredNeteaseSongId: Int64?
    ) -> (candidates: [OnlineLyricsCandidate], exactNeteaseMatchCount: Int) {
        let artistName = artist ?? "演示歌手一"
        let hasPreferred = (preferredNeteaseSongId ?? 0) > 0
        let matchedIds: [Int64] = preferredNeteaseSongId.map { $0 > 0 ? [$0] : [] } ?? [9_100_101]
        let primary = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: matchedIds.first ?? 9_100_101,
            title: title,
            artists: [artistName],
            album: "虚构逐字演示辑",
            aliases: ["模拟逐字版本"],
            hasSyncedLyrics: true,
            providerItemKey: "demo-synced-lines.ttml",
            matchedNeteaseSongIds: matchedIds,
            hasWordSyncedLyrics: true
        )
        let secondary = OnlineLyricsCandidate(
            source: .amllTtmlDb,
            songId: 9_100_202,
            title: "\(title) (海风逐字版)",
            artists: [artistName],
            album: "虚构海港声景",
            aliases: ["Harbor Echo Demo"],
            hasSyncedLyrics: true,
            providerItemKey: "demo-harbor-echo.ttml",
            matchedNeteaseSongIds: [9_100_202],
            hasWordSyncedLyrics: true
        )
        return ([primary, secondary], hasPreferred ? 1 : 0)
    }

    private static func mockNeteaseCandidates() -> [OnlineLyricsCandidate] {
        [
            OnlineLyricsCandidate(
                source: .netease,
                songId: 9_100_101,
                title: "模拟歌曲",
                artists: ["演示歌手一"],
                album: "虚构演示专辑",
                durationMs: 201_000,
                hasWordSyncedLyrics: true
            ),
            OnlineLyricsCandidate(
                source: .netease,
                songId: 9_100_102,
                title: "模拟歌曲 (Live版)",
                artists: ["演示歌手一", "客串歌手二"],
                durationMs: 233_000
            )
        ]
    }

    private static func mockLRCLibCandidates() -> [OnlineLyricsCandidate] {
        [
            OnlineLyricsCandidate(
                source: .lrclib,
                songId: 8_200_101,
                title: "模拟歌曲",
                artists: ["演示歌手一"],
                album: "虚构开源演示集",
                durationMs: 201_000,
                hasSyncedLyrics: true,
                prefetchedSyncedLyrics: mockLRCLibSyncedLRC,
                prefetchedPlainLyrics: mockLRCLibPlainLyrics
            ),
            OnlineLyricsCandidate(
                source: .lrclib,
                songId: 8_200_102,
                title: "模拟歌曲 (清唱版)",
                artists: ["演示歌手一"],
                album: "虚构清唱录",
                durationMs: 198_000,
                hasSyncedLyrics: false,
                prefetchedSyncedLyrics: nil,
                prefetchedPlainLyrics: mockLRCLibPlainLyrics
            ),
            OnlineLyricsCandidate(
                source: .lrclib,
                songId: 8_200_103,
                title: "模拟歌曲 (Romaji)",
                artists: ["演示歌手一"],
                album: "虚构罗马音演示集",
                durationMs: 201_000,
                hasSyncedLyrics: true,
                prefetchedSyncedLyrics: mockLRCLibRomajiLRC,
                prefetchedPlainLyrics: nil
            )
        ]
    }

    private static let mockNeteaseYRC = """
    {"t":0,"c":[{"tx":"作词: 演示词人"}]}
    [1000,3200](1000,900,0)模拟(1900,900,0)歌词(2800,1400,0)第一行
    [4500,3600](4500,1000,0)模拟(5500,1000,0)歌词(6500,1600,0)第二行
    [9000,3600](9000,1000,0)模拟(10000,1000,0)歌词(11000,1600,0)第三行
    """

    private static let mockNeteaseYTLRC = """
    [00:01.000]模拟译文第一行
    [00:04.500]模拟译文第二行
    [00:09.000]模拟译文第三行
    """

    private static let mockSyncedLRC = """
    [ti:模拟歌曲]
    [ar:演示歌手一]
    [00:01.000]模拟歌词第一行
    [00:04.500]模拟歌词第二行
    [00:09.000]模拟歌词第三行
    """

    private static let mockTranslatedLRC = """
    [00:01.000]模拟译文第一行
    [00:04.500]模拟译文第二行
    [00:09.000]模拟译文第三行
    """

    private static let mockLRCLibSyncedLRC = """
    [00:01.200]星光照亮虚构的海岸线
    [00:05.000]夜风吹过未曾命名的街
    [00:09.400]旋律在演示回声里盘旋
    """

    private static let mockLRCLibPlainLyrics = """
    星光照亮虚构的海岸线
    夜风吹过未曾命名的街
    旋律在演示回声里盘旋
    """

    private static let mockLRCLibRomajiLRC = """
    [00:01.000]Yoru no kaze ga kokoro ni fukeba
    [00:05.200]Shizuka na yume wo zutto miteiru
    [00:09.600]Ashita no sora wa kitto hareru yo
    """

    private static let mockAMLLSyncedTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xml:lang="zh-Hans">
      <body>
        <div>
          <p begin="0:01.000" end="0:04.200">
            <span begin="0:01.000" end="0:01.900">模拟</span><span
              begin="0:01.900" end="0:02.800">歌词</span><span
              begin="0:02.800" end="0:04.200">第一行</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">模拟逐字译文第一行</span>
          </p>
          <p begin="0:04.500" end="0:08.100">
            <span begin="0:04.500" end="0:05.500">模拟</span><span
              begin="0:05.500" end="0:06.500">歌词</span><span
              begin="0:06.500" end="0:08.100">第二行</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">模拟逐字译文第二行</span>
          </p>
          <p begin="0:09.000" end="0:12.600">
            <span begin="0:09.000" end="0:10.000">模拟</span><span
              begin="0:10.000" end="0:11.000">歌词</span><span
              begin="0:11.000" end="0:12.600">第三行</span>
            <span ttm:role="x-translation" xml:lang="zh-Hans">模拟逐字译文第三行</span>
          </p>
        </div>
      </body>
    </tt>
    """

    private static let mockAMLLHarborTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml"
        xmlns:ttm="http://www.w3.org/ns/ttml#metadata"
        xml:lang="zh-Hans">
      <body>
        <div>
          <p begin="0:01.200" end="0:04.600">
            <span begin="0:01.200" end="0:02.200">星光</span><span
              begin="0:02.200" end="0:03.200">照亮</span><span
              begin="0:03.200" end="0:04.600">虚构的海岸线</span>
          </p>
          <p begin="0:05.000" end="0:08.800">
            <span begin="0:05.000" end="0:06.100">夜风</span><span
              begin="0:06.100" end="0:07.300">吹过</span><span
              begin="0:07.300" end="0:08.800">未曾命名的街</span>
          </p>
          <p begin="0:09.400" end="0:13.200">
            <span begin="0:09.400" end="0:10.500">旋律</span><span
              begin="0:10.500" end="0:11.800">在演示回声</span><span
              begin="0:11.800" end="0:13.200">里盘旋</span>
          </p>
        </div>
      </body>
    </tt>
    """
}
