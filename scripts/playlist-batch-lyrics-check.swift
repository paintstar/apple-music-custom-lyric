import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 主页列表批量歌词操作离线回归检查（全原创虚构夹具、纯内存服务与临时 SQLite）。

private enum CheckError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self { case .failed(let message): return message }
    }
}

private func expect(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckError.failed(message) }
}

private func makeTrack(
    id: String,
    title: String,
    artist: String? = "原创歌手",
    durationMs: Int64? = 200_000
) -> MusicLibraryTrack {
    MusicLibraryTrack(persistentID: id, title: title, artist: artist, durationMs: durationMs)
}

private func makeTempStore(name: String) throws -> (store: GRDBLyricsStore, dir: URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("shin-batch-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = try GRDBLyricsStore(path: dir.appendingPathComponent("lyrics.sqlite").path)
    return (store, dir)
}

private func makeDoc(
    title: String,
    lineText: String,
    revision: Int = 1,
    provenance: FetchProvenance? = nil,
    revisionAtFetch: Int? = nil,
    manualTranslation: String? = nil
) -> LyricDocument {
    var metadata: [String: [String]] = ["ti": [title]]
    if let provenance {
        let fields = provenance.metadataFields(
            fetchedAt: "2026-01-01T00:00:00Z",
            revisionAtFetch: revisionAtFetch ?? revision
        )
        for (k, v) in fields { metadata[k] = v }
    }
    var translations: [String: Translation] = [:]
    if let manualTranslation {
        translations["zh-Hans"] = Translation(text: manualTranslation, source: .manual)
    }
    let line = LyricLine(
        startMs: 1_000, text: lineText,
        translations: translations, endMs: 5_000
    )
    return LyricDocument(
        id: UUID(), revision: revision, sourceFormat: .lrc,
        metadata: metadata, lines: [line]
    )
}

private func bindDoc(
    _ doc: LyricDocument,
    to track: MusicLibraryTrack,
    in store: GRDBLyricsStore
) async throws {
    let binding = SongBinding(
        persistentID: track.persistentID, lyricDocumentId: doc.id,
        titleHint: track.title, artistHint: track.artist, durationHintMs: track.durationMs
    )
    try await store.save(document: doc, binding: binding)
}

// MARK: - 纯内存 Mock LyricsFetchServicing

private actor MemoryFetchService: LyricsFetchServicing {
    struct SearchCall: Equatable, Sendable {
        let source: LyricsProviderSource
        let query: String
        let title: String
        let artist: String?
    }

    private(set) var searchCalls: [SearchCall] = []
    private(set) var fetchedRefs: [String] = []
    private(set) var amllLookupIds: [Int64] = []

    var searchHandler: @Sendable (SearchCall) async throws -> [OnlineLyricsCandidate]
    var fetchHandler: @Sendable (OnlineLyricsCandidate) async throws -> OnlineLyricsPayload
    var amllMatchHandler: @Sendable (Int64) async -> OnlineLyricsCandidate?

    init(
        search: @escaping @Sendable (SearchCall) async throws -> [OnlineLyricsCandidate],
        fetch: @escaping @Sendable (OnlineLyricsCandidate) async throws -> OnlineLyricsPayload,
        amllMatch: @escaping @Sendable (Int64) async -> OnlineLyricsCandidate? = { _ in nil }
    ) {
        self.searchHandler = search
        self.fetchHandler = fetch
        self.amllMatchHandler = amllMatch
    }

    func searchOnlineSongs(
        query: String, title: String, artist: String?, source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        let call = SearchCall(source: source, query: query, title: title, artist: artist)
        searchCalls.append(call)
        return try await searchHandler(call)
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        fetchedRefs.append(candidate.externalRef)
        return try await fetchHandler(candidate)
    }

    func findCachedAMLLMatch(neteaseSongId: Int64) async -> OnlineLyricsCandidate? {
        amllLookupIds.append(neteaseSongId)
        return await amllMatchHandler(neteaseSongId)
    }
}

private actor PauseGate {
    private var arrivedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var arrived = false
    private var released = false

    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { arrivedContinuation = $0 }
    }

    func pauseHere() async {
        arrived = true
        arrivedContinuation?.resume()
        arrivedContinuation = nil
        if released { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

// MARK: - 场景 1：跳过已有歌词（人工优先）+ 去重 + 全已有零网络

@MainActor
private func checkSkipExistingAndManualPriority() async throws {
    let (store, dir) = try makeTempStore(name: "skip-existing")
    defer { try? FileManager.default.removeItem(at: dir) }

    let trackManual = makeTrack(id: "A1001", title: "手工风铃", artist: "晨雾乐队")
    let trackEdited = makeTrack(id: "A1002", title: "已修星河", artist: "晨雾乐队")
    let trackMissA = makeTrack(id: "A1003", title: "初夏纸舟", artist: "南风")
    let trackMissB = makeTrack(id: "A1004", title: "暮色灯塔", artist: "南风")

    let manualDoc = makeDoc(title: "手工风铃", lineText: "人工手写歌词不可覆盖")
    try await bindDoc(manualDoc, to: trackManual, in: store)

    let editedProv = FetchProvenance(
        provider: "netease", externalRef: "netease:song:9002",
        matchKind: .autoHigh, queryTitle: "已修星河", queryArtist: "晨雾乐队"
    )
    let editedDoc = makeDoc(
        title: "已修星河", lineText: "人工微调后的歌词",
        revision: 2, provenance: editedProv, revisionAtFetch: 1
    )
    try await bindDoc(editedDoc, to: trackEdited, in: store)

    let service = MemoryFetchService(
        search: { call in
            guard call.source == .netease else { throw OnlineLyricsError.noResults }
            if call.title == "初夏纸舟" {
                return [OnlineLyricsCandidate(
                    source: .netease, songId: 1003, title: "初夏纸舟",
                    artists: ["南风"], durationMs: 200_000
                )]
            }
            if call.title == "暮色灯塔" {
                return [OnlineLyricsCandidate(
                    source: .netease, songId: 1004, title: "暮色灯塔",
                    artists: ["南风"], durationMs: 200_000
                )]
            }
            throw OnlineLyricsError.noResults
        },
        fetch: { candidate in
            OnlineLyricsPayload(
                source: candidate.source, externalRef: candidate.externalRef,
                originalLRC: "[00:01.00]原创歌词：\(candidate.title)\n[00:05.00]微风吹过海岸"
            )
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)
    var importedRefs: [String] = []
    var libraryChangedCount = 0
    model.onDidImportTrack = { importedRefs.append($0) }
    model.onLibraryChanged = { libraryChangedCount += 1 }

    // 含重复项 trackMissA，应自动去重只处理一次。
    let input = [trackManual, trackMissA, trackEdited, trackMissA, trackMissB]

    // 1a. 先预检统计：准确统计 total / existing / missing，且预检与取消均零网络请求。
    guard let preview = await model.computeFetchPreview(tracks: input, listTitle: "原创清单") else {
        throw CheckError.failed("有缺词曲目时应生成批量获取二次确认预览")
    }
    try expect(preview.totalTrackCount == 4 && preview.existingCount == 2 && preview.missingCount == 2,
               "预检计数应为 total=4/existing=2/missing=2，实际：\(preview.totalTrackCount)/\(preview.existingCount)/\(preview.missingCount)")
    try expect(preview.missingTracks.map(\.trackRef) == [trackMissA.trackRef, trackMissB.trackRef],
               "缺失曲目列表应去重保序")
    let previewSearches = await service.searchCalls
    let previewFetches = await service.fetchedRefs
    try expect(previewSearches.isEmpty && previewFetches.isEmpty,
               "预检阶段绝不能发起任何网络请求")

    model.cancelFetchConfirmation(preview)
    try expect(model.fetchConfirmation == nil && model.phase == .idle, "取消获取确认应清空弹窗并保持 idle")
    let cancelSearches = await service.searchCalls
    let cancelFetches = await service.fetchedRefs
    try expect(cancelSearches.isEmpty && cancelFetches.isEmpty,
               "取消批量获取确认后必须零网络请求")

    // 1b. 重新预检并确认执行：仅拉取缺失曲目、绝不覆盖已有手动/已编辑歌词。
    guard let confirmedPreview = await model.computeFetchPreview(tracks: input, listTitle: "原创清单") else {
        throw CheckError.failed("再次预检应生成批量获取确认预览")
    }
    await model.runConfirmedBatchFetch(confirmedPreview)

    let calls = await service.searchCalls
    let fetched = await service.fetchedRefs
    try expect(!calls.contains(where: { $0.title == "手工风铃" || $0.title == "已修星河" }),
               "已有歌词的曲目不应触发在线搜索")
    try expect(fetched == ["netease:song:1003", "netease:song:1004"],
               "应严格按顺序只拉取去重后的 2 首缺失曲目，实际：\(fetched)")
    try expect(importedRefs == [trackMissA.trackRef, trackMissB.trackRef],
               "onDidImportTrack 应按顺序通知新导入曲目")
    try expect(libraryChangedCount == 1, "完成后应回调一次 onLibraryChanged")

    let storedManual = try await store.document(forTrackKey: trackManual.trackRef)
    let storedEdited = try await store.document(forTrackKey: trackEdited.trackRef)
    try expect(storedManual?.id == manualDoc.id && storedManual?.lines.first?.text == "人工手写歌词不可覆盖",
               "手动导入歌词必须完好无损")
    try expect(storedEdited?.id == editedDoc.id && storedEdited?.revision == 2,
               "已编辑自动歌词必须完好无损")

    // 1c. 第二轮全部已有歌词：预检不弹确认框、零网络并直接提示均已有本地歌词。
    let callsBeforeSecond = (await service.searchCalls).count
    let secondPreview = await model.computeFetchPreview(tracks: input, listTitle: "原创清单")
    try expect(secondPreview == nil && model.fetchConfirmation == nil, "全部已有歌词不应弹出获取确认框")
    try expect((await service.searchCalls).count == callsBeforeSecond, "全部已有歌词时必须零网络调用")
    try expect(model.banner?.text.contains("均已有本地歌词，无需获取") == true,
               "应直接提示均已有本地歌词，实际：\(model.banner?.text ?? "nil")")
    print("PASS 1) 获取预检确认/取消零网络 + 跳过已有歌词（人工优先）+ 去重 + 全已有直出提示")
}

// MARK: - 场景 2：按内部排序第一拉取（非高置信 .medium/.low）+ 去括号附注 + auto-high 注记

@MainActor
private func checkTopRankedNonHighConfidence() async throws {
    let (store, dir) = try makeTempStore(name: "top-ranked")
    defer { try? FileManager.default.removeItem(at: dir) }

    let track = makeTrack(
        id: "A2001", title: "晴空纸鸢 (Live 2026)", artist: "北岸乐团", durationMs: 215_000
    )
    let topCandidate = OnlineLyricsCandidate(
        source: .netease, songId: 2001, title: "晴空纸鸢",
        artists: ["北岸乐团 现场"], durationMs: 216_000
    )
    let lowerCandidate = OnlineLyricsCandidate(
        source: .netease, songId: 2002, title: "晴空纸鸢 翻唱版",
        artists: ["路人甲"], durationMs: 245_000
    )
    let query = LyricsMatchQuery(title: track.title, artist: track.artist, durationMs: track.durationMs)
    let topScore = LyricsMatchRanker.score(candidate: topCandidate, query: query)
    try expect(!topScore.isAutoHighEligible, "夹具验证：候选 2001 不应达到后台自动高置信门槛")

    let service = MemoryFetchService(
        search: { call in
            if call.source == .netease && call.title == "晴空纸鸢" {
                return [lowerCandidate, topCandidate]
            }
            throw OnlineLyricsError.noResults
        },
        fetch: { candidate in
            OnlineLyricsPayload(
                source: candidate.source, externalRef: candidate.externalRef,
                originalLRC: "[00:02.00]纸鸢飞过晴空\n[00:08.00]云影轻轻掠过"
            )
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)
    await model.runBatchFetch(tracks: [track], listTitle: "现场歌单")

    let fetched = await service.fetchedRefs
    try expect(fetched == ["netease:song:2001"], "应跳过低分候选，直接拉取内部排序第一名，实际：\(fetched)")

    let doc = try await store.document(forTrackKey: track.trackRef)
    try expect(doc != nil, "非高置信排序第一名应成功落库")
    try expect(doc?.isAutoFetched == true && doc?.isUneditedSinceFetch == true,
               "批量落库文档应带 autoHigh 注记且初始未编辑")
    try expect(doc?.metadata[FetchedLyricsMetadataKeys.externalRef]?.first == "netease:song:2001",
               "应记录选中候选的 externalRef")

    // LRCLIB 去括号附注标题回退：网易云无结果时，LRCLIB 按原题无结果后应补试去括号附注标题。
    let featTrack = makeTrack(
        id: "A2002", title: "Starlit Harbour (feat. Nova)", artist: "Coastal Drift", durationMs: 205_000
    )
    let lrclibCleanedCandidate = OnlineLyricsCandidate(
        source: .lrclib, songId: 2050, title: "Starlit Harbour",
        artists: ["Coastal Drift"], durationMs: 205_000, hasSyncedLyrics: true
    )
    let lrclibFallbackService = MemoryFetchService(
        search: { call in
            if call.source == .lrclib && call.title == "Starlit Harbour" {
                return [lrclibCleanedCandidate]
            }
            throw OnlineLyricsError.noResults
        },
        fetch: { candidate in
            OnlineLyricsPayload(
                source: candidate.source, externalRef: candidate.externalRef,
                originalLRC: "[00:01.00]Lanterns glow beside the harbour\n[00:05.00]Drifting past the quiet pier"
            )
        }
    )
    let lrclibModel = PlaylistBatchLyricsModel(store: store, fetchService: lrclibFallbackService)
    await lrclibModel.runBatchFetch(tracks: [featTrack], listTitle: "英文歌单")
    let lrclibDoc = try await store.document(forTrackKey: featTrack.trackRef)
    try expect(lrclibDoc?.metadata[FetchedLyricsMetadataKeys.externalRef]?.first == "lrclib:track:2050",
               "LRCLIB 应在原题无结果后按去括号附注标题命中并落库")
    print("PASS 2) 排序第一（非高置信）+ 网易云/LRCLIB 去括号附注回退 + auto-high 注记")
}

// MARK: - 场景 3：无时间轴与疑似罗马音保护 + 顺延下一候选 + 全部不可用不写库 + 懒回退 LRCLIB

@MainActor
private func checkUnsyncedAndRomajiFallback() async throws {
    let (store, dir) = try makeTempStore(name: "quality-fallback")
    defer { try? FileManager.default.removeItem(at: dir) }

    let romajiLRC = """
    [00:01.00]watashi wa yoru no sora wo mite iru
    [00:05.00]kimi no koe ga kikoeru kara
    [00:09.00]ashita no kaze ga fuku made zutto
    [00:13.00]kokoro no naka de utatte iru yo
    """
    try expect(
        LyricsTextQualityInspector.isSuspectedJapaneseRomajiLyrics(romajiLRC, format: .lrc),
        "夹具验证：测试罗马音样例必须触发疑似日语罗马音检测"
    )

    let trackFallback = makeTrack(id: "A3001", title: "海风明信片", artist: "汐声", durationMs: 200_000)
    let trackAllBad = makeTrack(id: "A3002", title: "纯音乐晨雾", artist: "汐声", durationMs: 180_000)
    let trackLazyLrc = makeTrack(id: "A3003", title: "微雨窗台", artist: "汐声", durationMs: 195_000)

    let candUnsynced = OnlineLyricsCandidate(
        source: .netease, songId: 3101, title: "海风明信片", artists: ["汐声"], durationMs: 200_000
    )
    let candRomaji = OnlineLyricsCandidate(
        source: .netease, songId: 3102, title: "海风明信片", artists: ["汐声"], durationMs: 200_500
    )
    let candGood = OnlineLyricsCandidate(
        source: .netease, songId: 3103, title: "海风明信片", artists: ["汐声"], durationMs: 201_000
    )
    let candPrefetchedPlain = OnlineLyricsCandidate(
        source: .lrclib, songId: 3201, title: "纯音乐晨雾", artists: ["汐声"],
        durationMs: 180_000, hasSyncedLyrics: false, prefetchedPlainLyrics: "只有纯文本没有时间轴"
    )
    let candNeteaseNoLyric = OnlineLyricsCandidate(
        source: .netease, songId: 3301, title: "微雨窗台", artists: ["汐声"], durationMs: 195_000
    )
    let candLRCLibRescue = OnlineLyricsCandidate(
        source: .lrclib, songId: 3302, title: "微雨窗台", artists: ["汐声"],
        durationMs: 195_000, hasSyncedLyrics: true
    )

    let service = MemoryFetchService(
        search: { call in
            if call.title == "海风明信片", call.source == .netease {
                return [candUnsynced, candRomaji, candGood]
            }
            if call.title == "纯音乐晨雾" {
                return call.source == .lrclib ? [candPrefetchedPlain] : []
            }
            if call.title == "微雨窗台" {
                return call.source == .netease ? [candNeteaseNoLyric] : [candLRCLibRescue]
            }
            throw OnlineLyricsError.noResults
        },
        fetch: { candidate in
            switch candidate.externalRef {
            case "netease:song:3101":
                return OnlineLyricsPayload(
                    source: .netease, externalRef: candidate.externalRef,
                    originalLRC: "这是没有时间轴的纯文本歌词\n第二行也没有时间", isSynced: false
                )
            case "netease:song:3102":
                return OnlineLyricsPayload(
                    source: .netease, externalRef: candidate.externalRef,
                    originalLRC: romajiLRC, isSynced: true
                )
            case "netease:song:3103":
                return OnlineLyricsPayload(
                    source: .netease, externalRef: candidate.externalRef,
                    originalLRC: "[00:01.00]海风寄来明信片\n[00:06.00]浪花写满夏天",
                    translatedLRC: "[00:01.00]Sea breeze brings a postcard\n[00:06.00]Waves write the summer",
                    isSynced: true
                )
            case "netease:song:3301":
                throw OnlineLyricsError.noLyrics
            case "lrclib:track:3302":
                return OnlineLyricsPayload(
                    source: .lrclib, externalRef: candidate.externalRef,
                    originalLRC: "[00:02.00]微雨落在窗台\n[00:07.00]茶香漫开房间",
                    isSynced: true
                )
            default:
                throw OnlineLyricsError.noLyrics
            }
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)
    await model.runBatchFetch(tracks: [trackFallback, trackAllBad, trackLazyLrc], listTitle: "品质测试")

    let fetched = await service.fetchedRefs
    try expect(!fetched.contains("lrclib:track:3201"), "明确无时间轴候选应在搜索结果阶段即跳过取词")
    let docFallback = try await store.document(forTrackKey: trackFallback.trackRef)
    try expect(docFallback?.metadata[FetchedLyricsMetadataKeys.externalRef]?.first == "netease:song:3103",
               "无时间轴 #1 与罗马音 #2 跳过后应采用 #3 同步歌词")
    try expect(docFallback?.lines.first?.translations.isEmpty == false, "LRC 双语译文应同步写入")
    try expect(try await store.binding(forTrackKey: trackAllBad.trackRef) == nil,
               "仅无时间轴候选时绝不得写库")
    let docRescue = try await store.document(forTrackKey: trackLazyLrc.trackRef)
    try expect(docRescue?.metadata[FetchedLyricsMetadataKeys.externalRef]?.first == "lrclib:track:3302",
               "网易云高置信无歌词时应懒回退 LRCLIB 并成功落库")
    try expect(model.banner?.text.contains("未找到可用同步歌词 1 首") == true,
               "摘要应统计未找到同步歌词数量，实际：\(model.banner?.text ?? "nil")")
    print("PASS 3) 无时间轴与疑似罗马音保护 + 顺延尝试 + 懒回退 LRCLIB")
}

// MARK: - 场景 4：AMLL 本地缓存同 ID 升级与失败无缝回退网易云

@MainActor
private func checkAMLLUpgradeAndFallback() async throws {
    let (store, dir) = try makeTempStore(name: "amll-upgrade")
    defer { try? FileManager.default.removeItem(at: dir) }

    let trackUpgrade = makeTrack(id: "A4001", title: "星轨逐字", artist: "光年", durationMs: 210_000)
    let trackFallback = makeTrack(id: "A4002", title: "星轨回退", artist: "光年", durationMs: 210_000)

    let sampleTTML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tt xmlns="http://www.w3.org/ns/ttml">
      <body><div>
        <p begin="00:01.000" end="00:05.000"><span begin="00:01.000" end="00:02.500">星轨</span><span begin="00:02.500" end="00:05.000">流淌</span></p>
      </div></body>
    </tt>
    """

    let service = MemoryFetchService(
        search: { call in
            guard call.source == .netease else { throw OnlineLyricsError.noResults }
            if call.title == "星轨逐字" {
                return [OnlineLyricsCandidate(
                    source: .netease, songId: 4001, title: "星轨逐字", artists: ["光年"], durationMs: 210_000
                )]
            }
            if call.title == "星轨回退" {
                return [OnlineLyricsCandidate(
                    source: .netease, songId: 4002, title: "星轨回退", artists: ["光年"], durationMs: 210_000
                )]
            }
            throw OnlineLyricsError.noResults
        },
        fetch: { candidate in
            switch candidate.externalRef {
            case "amll-ttml-db:raw:track-4001.ttml":
                return OnlineLyricsPayload(
                    source: .amllTtmlDb, externalRef: candidate.externalRef,
                    originalLRC: sampleTTML, isSynced: true, format: .ttml
                )
            case "amll-ttml-db:raw:track-4002.ttml":
                throw OnlineLyricsError.httpStatus(503)
            case "netease:song:4002":
                return OnlineLyricsPayload(
                    source: .netease, externalRef: candidate.externalRef,
                    originalLRC: "[00:01.00]网易云无缝回退歌词\n[00:04.00]依然保持同步",
                    isSynced: true, format: .lrc
                )
            default:
                throw OnlineLyricsError.noLyrics
            }
        },
        amllMatch: { songId in
            if songId == 4001 {
                return OnlineLyricsCandidate(
                    source: .amllTtmlDb, songId: 0, title: "星轨逐字", artists: ["光年"],
                    providerItemKey: "track-4001.ttml", matchedNeteaseSongIds: [4001], hasWordSyncedLyrics: true
                )
            }
            if songId == 4002 {
                return OnlineLyricsCandidate(
                    source: .amllTtmlDb, songId: 0, title: "星轨回退", artists: ["光年"],
                    providerItemKey: "track-4002.ttml", matchedNeteaseSongIds: [4002], hasWordSyncedLyrics: true
                )
            }
            return nil
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)
    await model.runBatchFetch(tracks: [trackUpgrade, trackFallback], listTitle: "逐字清单")

    let docUp = try await store.document(forTrackKey: trackUpgrade.trackRef)
    try expect(docUp?.fetchProvider == FetchProvenance.amllTtmlDbProvider && docUp?.sourceFormat == .ttml,
               "命中本机 AMLL 缓存时应无缝升级为 TTML 逐字歌词")
    let docFb = try await store.document(forTrackKey: trackFallback.trackRef)
    try expect(docFb?.fetchProvider == "netease" && docFb?.lines.first?.text == "网易云无缝回退歌词",
               "AMLL 拉取失败时应无缝回退网易云原候选")
    let fetched = await service.fetchedRefs
    try expect(!fetched.contains("netease:song:4001"), "AMLL 升级成功后不应再请求网易云歌词正文")
    print("PASS 4) AMLL 本地缓存同 ID 升级与失败回退")
}

// MARK: - 场景 5：中途取消

@MainActor
private func checkCancellationMidRun() async throws {
    let (store, dir) = try makeTempStore(name: "cancel-mid-run")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t1 = makeTrack(id: "A5001", title: "第一首", artist: "行者")
    let t2 = makeTrack(id: "A5002", title: "第二首", artist: "行者")
    let t3 = makeTrack(id: "A5003", title: "第三首", artist: "行者")
    let gate = PauseGate()

    let service = MemoryFetchService(
        search: { call in
            guard call.source == .netease else { throw OnlineLyricsError.noResults }
            let idMap: [String: Int64] = ["第一首": 5001, "第二首": 5002, "第三首": 5003]
            guard let id = idMap[call.title] else { throw OnlineLyricsError.noResults }
            return [OnlineLyricsCandidate(
                source: .netease, songId: id, title: call.title, artists: ["行者"], durationMs: 200_000
            )]
        },
        fetch: { candidate in
            if candidate.songId == 5002 {
                await gate.pauseHere()
            }
            return OnlineLyricsPayload(
                source: .netease, externalRef: candidate.externalRef,
                originalLRC: "[00:01.00]歌词：\(candidate.title)"
            )
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)
    let task = model.startBatchFetch(tracks: [t1, t2, t3], listTitle: "取消测试")
    await gate.waitUntilArrived()
    model.cancelActiveOperation()
    await gate.release()
    await task?.value

    try expect(try await store.binding(forTrackKey: t1.trackRef) != nil, "取消前已完成的第 1 首应保留")
    try expect(try await store.binding(forTrackKey: t2.trackRef) == nil, "取消时挂起中的第 2 首不应落库")
    try expect(try await store.binding(forTrackKey: t3.trackRef) == nil, "第 3 首不应落库")
    let searchedTitles = await service.searchCalls.map(\.title)
    try expect(!searchedTitles.contains("第三首"), "取消后绝不应继续搜索第 3 首")
    try expect(model.phase == .idle && model.banner?.text.contains("已取消") == true,
               "取消后应回到 idle 并展示已取消摘要")
    print("PASS 5) 中途取消及时终止且保留已完成曲目")
}

// MARK: - 场景 6：批量删除（.autoOnly / .all）+ 共享文档保护 + 过期版本拒绝 + autoFetch 暂停恢复

@MainActor
private func checkBatchDeleteSafetyAndLocks() async throws {
    let (store, dir) = try makeTempStore(name: "batch-delete")
    defer { try? FileManager.default.removeItem(at: dir) }

    let autoSolo = makeTrack(id: "D6001", title: "自动独占")
    let autoShared = makeTrack(id: "D6002", title: "自动共享")
    let manualSolo = makeTrack(id: "D6003", title: "手动导入")
    let userConf = makeTrack(id: "D6004", title: "用户确认")
    let editedAuto = makeTrack(id: "D6005", title: "编辑自动")
    let autoManualTr = makeTrack(id: "D6006", title: "自动含手译")
    let manualShared = makeTrack(id: "D6007", title: "手动共享")
    let unboundTrack = makeTrack(id: "D6008", title: "无词曲目")
    let outsideA = makeTrack(id: "D6901", title: "列表外A")
    let outsideB = makeTrack(id: "D6902", title: "列表外B")

    let autoProv = { (id: Int64) in
        FetchProvenance(provider: "netease", externalRef: "netease:song:\(id)",
                        matchKind: .autoHigh, queryTitle: "Q", queryArtist: "A")
    }
    let userProv = FetchProvenance(provider: "netease", externalRef: "netease:song:6004",
                                   matchKind: .userConfirmed, queryTitle: "用户确认", queryArtist: "A")

    let docAutoSolo = makeDoc(title: "自动独占", lineText: "自动1", provenance: autoProv(6001))
    let docAutoShared = makeDoc(title: "自动共享", lineText: "自动2", provenance: autoProv(6002))
    let docManual = makeDoc(title: "手动导入", lineText: "手动1")
    let docUserConf = makeDoc(title: "用户确认", lineText: "确认1", provenance: userProv)
    let docEdited = makeDoc(title: "编辑自动", lineText: "已改", revision: 2,
                            provenance: autoProv(6005), revisionAtFetch: 1)
    let docAutoManTr = makeDoc(title: "自动含手译", lineText: "原文",
                               provenance: autoProv(6006), manualTranslation: "人工译文")
    let docManualShared = makeDoc(title: "手动共享", lineText: "共享手动")

    try await bindDoc(docAutoSolo, to: autoSolo, in: store)
    try await bindDoc(docAutoShared, to: autoShared, in: store)
    try await store.updateBinding(SongBinding(persistentID: outsideA.persistentID, lyricDocumentId: docAutoShared.id))
    try await bindDoc(docManual, to: manualSolo, in: store)
    try await bindDoc(docUserConf, to: userConf, in: store)
    try await bindDoc(docEdited, to: editedAuto, in: store)
    try await bindDoc(docAutoManTr, to: autoManualTr, in: store)
    try await bindDoc(docManualShared, to: manualShared, in: store)
    try await store.updateBinding(SongBinding(persistentID: outsideB.persistentID, lyricDocumentId: docManualShared.id))

    let dummyService = MemoryFetchService(
        search: { _ in throw OnlineLyricsError.noResults },
        fetch: { _ in throw OnlineLyricsError.noLyrics }
    )
    let library = LyricsLibraryModel(store: store)
    let autoFetch = AutoFetchModel(store: store, library: nil, fetchService: dummyService)
    let model = PlaylistBatchLyricsModel(store: store, fetchService: dummyService)

    var suspendedTrackKeyBatches: [Set<String>] = []
    var libraryChanges = 0
    model.onLibraryChanged = { libraryChanges += 1 }
    model.beginDeletionLock = { library.beginAssociationDeletion() }
    model.endDeletionLock = { library.finishAssociationDeletion() }
    model.onWillDeleteAssociations = { keys in
        suspendedTrackKeyBatches.append(keys)
        let shouldResume = try await autoFetch.suspendForResourceDeletion(trackKeys: keys)
        return { if shouldResume { autoFetch.resume() } }
    }

    // 6a. 无已关联曲目：不弹确认，给提示。
    let emptyPreview = await model.computeDeletePreview(tracks: [unboundTrack], listTitle: "空白歌单")
    try expect(emptyPreview == nil && model.deleteConfirmation == nil, "无已关联歌词不应弹出确认框")
    try expect(model.banner?.text.contains("暂无已关联的本地歌词") == true, "应提示暂无已关联歌词")

    // 6b. 混合来源预览计数校验。
    let allListTracks = [autoSolo, autoShared, manualSolo, userConf, editedAuto, autoManualTr, manualShared, unboundTrack]
    guard let preview = await model.computeDeletePreview(tracks: allListTracks, listTitle: "混合歌单") else {
        throw CheckError.failed("应生成删除预览")
    }
    try expect(preview.totalBoundCount == 7, "总关联曲目数应为 7，实际：\(preview.totalBoundCount)")
    try expect(preview.autoCount == 2 && preview.manualCount == 5,
               "自动=2/手动=5，实际：\(preview.autoCount)/\(preview.manualCount)")
    try expect(preview.hasMixedSources, "应识别为混合来源")
    try expect(preview.autoOnlyDeleteDocumentCount == 1 && preview.autoOnlySharedDocumentCount == 1,
               "autoOnly 文档统计应为 删1/保1，实际：\(preview.autoOnlyDeleteDocumentCount)/\(preview.autoOnlySharedDocumentCount)")
    try expect(preview.allDeleteDocumentCount == 5 && preview.allSharedDocumentCount == 2,
               "all 文档统计应为 删5/保2，实际：\(preview.allDeleteDocumentCount)/\(preview.allSharedDocumentCount)")

    // 6c. 执行 .autoOnly：只删未编辑自动歌词，共享保留，人工全部完好。
    await model.runBatchDelete(preview, scope: .autoOnly)
    try expect(!library.isDeletingResources && !autoFetch.isSuspended, "删除完成后互斥锁与 autoFetch 须释放恢复")
    try expect(suspendedTrackKeyBatches.last == [autoSolo.trackRef, autoShared.trackRef],
               "暂停自动获取应传入本次删除的目标 trackKeys")
    try expect(try await store.binding(forTrackKey: autoSolo.trackRef) == nil, "autoSolo 应已解绑")
    try expect(try await store.document(id: docAutoSolo.id) == nil, "独占自动文档应随最后一条关联删除")
    try expect(try await store.binding(forTrackKey: autoShared.trackRef) == nil, "autoShared 应已解绑")
    try expect(try await store.document(id: docAutoShared.id) != nil, "列表外共享自动文档必须保留")
    try expect(try await store.binding(forTrackKey: outsideA.trackRef) != nil, "列表外 A 绑定必须保留")
    for preserved in [manualSolo, userConf, editedAuto, autoManualTr, manualShared] {
        try expect(try await store.binding(forTrackKey: preserved.trackRef) != nil,
                   "autoOnly 不得删除人工/确认/已编辑/人工译文曲目：\(preserved.title)")
    }

    // 6d. 预览后编辑文档（revision 冲突保护）+ .all 删除其余全部。
    guard let preview2 = await model.computeDeletePreview(tracks: allListTracks, listTitle: "混合歌单") else {
        throw CheckError.failed("剩余 5 首应生成二次预览")
    }
    try expect(preview2.totalBoundCount == 5 && !preview2.hasMixedSources && preview2.manualCount == 5,
               "第二次预览应为纯手动/已编辑 5 首")

    // 模拟弹窗打开期间用户编辑了 docManual（revision 1 -> 2）。
    var editedManual = docManual
    editedManual.revision = 2
    editedManual.lines[0].text = "弹窗期间新增人工编辑"
    let manualBinding = try await store.binding(forTrackKey: manualSolo.trackRef)!
    try await store.save(document: editedManual, binding: manualBinding)

    await model.runBatchDelete(preview2, scope: .all)
    try expect(!library.isDeletingResources && !autoFetch.isSuspended, "二次删除后互斥锁与 autoFetch 须释放恢复")
    try expect(libraryChanges == 2, "两次成功删除应各触发一次 onLibraryChanged")

    let protectedDoc = try await store.document(forTrackKey: manualSolo.trackRef)
    try expect(protectedDoc?.revision == 2 && protectedDoc?.lines.first?.text == "弹窗期间新增人工编辑",
               "预览后发生编辑的文档必须因 revisionConflict 受到保护不被删除")
    try expect(model.banner?.text.contains("跳过 1 首期间发生修改的歌曲") == true && model.banner?.tone == .warning,
               "摘要应报告跳过修改曲目，实际：\(model.banner?.text ?? "nil")")

    for removed in [userConf, editedAuto, autoManualTr, manualShared] {
        try expect(try await store.binding(forTrackKey: removed.trackRef) == nil,
                   "其余曲目在 .all 确认后应全部解绑：\(removed.title)")
    }
    try expect(try await store.document(id: docUserConf.id) == nil, "独占文档 docUserConf 应被删除")
    try expect(try await store.document(id: docEdited.id) == nil, "独占文档 docEdited 应被删除")
    try expect(try await store.document(id: docAutoManTr.id) == nil, "独占文档 docAutoManTr 应被删除")
    try expect(try await store.document(id: docManualShared.id) != nil, "列表外共享手动文档必须保留")
    try expect(try await store.binding(forTrackKey: outsideB.trackRef) != nil, "列表外 B 绑定必须保留")
    print("PASS 6) 批量删除（.autoOnly/.all）+ 共享保护 + 过期版本拒绝 + autoFetch 暂停恢复")
}

// MARK: - 场景 7：AppModel 挂载、删除阻塞换库与退出失效

@MainActor
private func checkAppModelLifecycleAndStorageSwitch() async throws {
    let (store, dir) = try makeTempStore(name: "app-lifecycle")
    let targetDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("shin-batch-target-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: targetDir)
    }

    let app = AppModel(
        isMock: false,
        controller: MockPlaybackController(),
        searchService: nil,
        makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "测试临时库", directory: dir)
        }
    )
    await app.start()
    guard let batch = app.playlistBatchLyrics else {
        throw CheckError.failed("AppModel 启动后应挂载 playlistBatchLyrics")
    }

    // 删除进行中时，必须阻断保存位置切换并给出准确文案。
    batch.phase = .deleting(PlaylistBatchLyricsModel.BatchDeleteProgress(
        listTitle: "测试列表", completed: 0, total: 1, currentTrackTitle: "占位"
    ))
    await app.switchLyricsStorage(to: targetDir)
    try expect(
        app.storageSwitchMessage == "正在删除列表关联歌词，请完成后再切换保存位置。",
        "删除中切库应被阻断，实际消息：\(app.storageSwitchMessage ?? "nil")"
    )
    try expect(app.lyricsDatabaseDirectory == dir, "被阻断后数据库目录不应变化")

    // 恢复 idle 并成功切换保存位置：旧 batch 实例应失效并重建新实例。
    batch.phase = .idle
    await app.switchLyricsStorage(to: targetDir)
    try expect(batch.isInvalidated, "切换保存位置后旧 playlistBatchLyrics 必须失效")
    try expect(app.playlistBatchLyrics != nil && app.playlistBatchLyrics !== batch,
               "切换保存位置后应重建新的 playlistBatchLyrics")

    let newBatch = app.playlistBatchLyrics!
    app.prepareForTermination()
    try expect(newBatch.isInvalidated, "prepareForTermination 必须使 playlistBatchLyrics 失效")
    print("PASS 7) AppModel 挂载、删除中阻塞换库、换库重建与退出失效")
}

// MARK: - 场景 8：macOS SwiftUI confirmationDialog 收起先于按钮 action 的时序与 Esc 宽限作废

@MainActor
private func checkConfirmationDialogDismissTiming() async throws {
    let (store, dir) = try makeTempStore(name: "dialog-dismiss-timing")
    defer { try? FileManager.default.removeItem(at: dir) }

    let trackFetch = makeTrack(id: "A8001", title: "弹窗时序曲", artist: "原声")
    let trackEsc = makeTrack(id: "A8002", title: "按Esc取消曲", artist: "原声")

    let service = MemoryFetchService(
        search: { call in
            guard call.source == .netease else { throw OnlineLyricsError.noResults }
            let id: Int64 = call.title == "弹窗时序曲" ? 8001 : 8002
            return [OnlineLyricsCandidate(
                source: .netease, songId: id, title: call.title, artists: ["原声"], durationMs: 200_000
            )]
        },
        fetch: { candidate in
            OnlineLyricsPayload(
                source: .netease, externalRef: candidate.externalRef,
                originalLRC: "[00:01.00]时序验证歌词：\(candidate.title)\n[00:05.00]第二行"
            )
        }
    )

    let model = PlaylistBatchLyricsModel(store: store, fetchService: service)

    // 8a. 批量获取：Binding.set(false) 先于「开始获取」action 触发，确认必须生效并成功落库。
    guard let fetchPreview = await model.computeFetchPreview(tracks: [trackFetch], listTitle: "时序歌单") else {
        throw CheckError.failed("8a 应生成获取预览")
    }
    try expect(model.fetchConfirmation?.id == fetchPreview.id, "预检后应进入弹窗呈现态")
    model.handleConfirmationDialogDismissed()
    try expect(model.fetchConfirmation == nil, "弹窗收起后应立即清空呈现态防止重弹")
    try expect(model.pendingFetchConfirmation?.id == fetchPreview.id, "宽限期内应保留待消费获取令牌")
    await model.runConfirmedBatchFetch(fetchPreview)
    try expect(model.pendingFetchConfirmation == nil, "确认消费后应清空待消费令牌")
    try expect(try await store.document(forTrackKey: trackFetch.trackRef) != nil,
               "收起先于 action 时，确认获取必须成功落库")

    // 8b. 批量删除：Binding.set(false) 先于「删除」action 触发，确认必须生效并成功解绑删文档。
    guard let delPreview = await model.computeDeletePreview(tracks: [trackFetch], listTitle: "时序歌单") else {
        throw CheckError.failed("8b 应生成删除预览")
    }
    try expect(model.deleteConfirmation?.id == delPreview.id, "删除预检后应进入弹窗呈现态")
    model.handleConfirmationDialogDismissed()
    try expect(model.deleteConfirmation == nil, "删除弹窗收起后应立即清空呈现态")
    await model.runBatchDelete(delPreview, scope: .all)
    try expect(model.pendingDeleteConfirmation == nil, "删除确认消费后应清空待消费令牌")
    try expect(try await store.binding(forTrackKey: trackFetch.trackRef) == nil,
               "收起先于 action 时，确认删除必须成功解绑")

    // 8c. 显式点击「取消」按钮（先 set(false) 后 cancel*）：立即销毁待消费令牌。
    guard let explicitCancelPreview = await model.computeFetchPreview(tracks: [trackEsc], listTitle: "时序歌单") else {
        throw CheckError.failed("8c 应生成获取预览")
    }
    model.handleConfirmationDialogDismissed()
    model.cancelFetchConfirmation(explicitCancelPreview)
    try expect(model.pendingFetchConfirmation == nil, "显式取消应立即清空待消费令牌")
    try expect(model.confirmBatchFetch(explicitCancelPreview) == nil, "显式取消后旧预览不可再确认")

    // 8d. 模拟按 Esc / 点击外部取消获取：宽限期到期后自动清理，零网络，旧预览再确认被拒绝。
    let searchesBeforeEsc = (await service.searchCalls).count
    guard let escFetchPreview = await model.computeFetchPreview(tracks: [trackEsc], listTitle: "时序歌单") else {
        throw CheckError.failed("8d 获取应生成预览")
    }
    model.handleConfirmationDialogDismissed()
    try await Task.sleep(nanoseconds: 350_000_000)
    try expect(model.pendingFetchConfirmation == nil, "宽限期到期后应自动清理未消费获取令牌")
    try expect(model.confirmBatchFetch(escFetchPreview) == nil, "宽限期过后旧获取预览必须被拒绝")
    let searchesAfterEsc = (await service.searchCalls).count
    try expect(searchesAfterEsc == searchesBeforeEsc, "按 Esc 取消获取绝不能触发网络请求")

    // 8e. 模拟按 Esc / 点击外部取消删除：宽限期到期后自动清理，零写库，旧预览再确认被拒绝。
    let keptDoc = makeDoc(title: "按Esc取消曲", lineText: "受保护歌词")
    try await bindDoc(keptDoc, to: trackEsc, in: store)
    guard let escDelPreview = await model.computeDeletePreview(tracks: [trackEsc], listTitle: "时序歌单") else {
        throw CheckError.failed("8e 删除应生成预览")
    }
    model.handleConfirmationDialogDismissed()
    try await Task.sleep(nanoseconds: 350_000_000)
    try expect(model.pendingDeleteConfirmation == nil, "宽限期到期后应自动清理未消费删除令牌")
    try expect(model.confirmBatchDelete(escDelPreview, scope: .all) == nil, "宽限期过后旧删除预览必须被拒绝")
    try expect(try await store.document(forTrackKey: trackEsc.trackRef)?.id == keptDoc.id,
               "按 Esc 取消删除绝不能改动本地歌词库")

    print("PASS 8) confirmationDialog 收起先于 action 确认成功 + 显式取消/Esc 宽限作废")
}

@main
struct PlaylistBatchLyricsCheck {
    static func main() async {
        do {
            try expect(
                ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]?.isEmpty == false,
                "必须通过隔离的 CFFIXED_USER_HOME 运行，避免污染用户偏好"
            )
            try await checkSkipExistingAndManualPriority()
            try await checkTopRankedNonHighConfidence()
            try await checkUnsyncedAndRomajiFallback()
            try await checkAMLLUpgradeAndFallback()
            try await checkCancellationMidRun()
            try await checkBatchDeleteSafetyAndLocks()
            try await checkAppModelLifecycleAndStorageSwitch()
            try await checkConfirmationDialogDismissTiming()
            print("playlist-batch-lyrics-check：全部 8 组核心场景通过。")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
