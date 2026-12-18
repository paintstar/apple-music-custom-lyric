import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsProvider

// 原创夹具 + URLProtocol 挂起实际 provider 请求，验证 App 自动获取的跨 await 边界。
private enum CheckError: Error { case failed(String) }

private actor FixtureLibrary: MusicLibraryBrowsing {
    var members: [String: [MusicLibraryTrack]]
    var failedPlaylists: Set<String> = []
    init(_ members: [String: [MusicLibraryTrack]]) { self.members = members }
    func fail(_ playlist: String) { failedPlaylists.insert(playlist) }
    func recover(_ playlist: String) { failedPlaylists.remove(playlist) }
    func setTracks(_ tracks: [MusicLibraryTrack], in playlist: String) { members[playlist] = tracks }
    func prepareMusicInBackground() async throws {}
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] {
        members.keys.sorted().map { MusicLibraryPlaylist(id: $0, name: "原创歌单\($0)") }
    }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        guard case let .playlist(id) = source else { throw MusicLibraryError.unsupported }
        if failedPlaylists.contains(id) { throw MusicLibraryError.sourceUnavailable }
        let tracks = members[id] ?? []
        return MusicLibraryTrackPage(tracks: tracks, totalCount: tracks.count, nextOffset: nil)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {
        throw MusicLibraryError.unsupported
    }
}

private final class HTTPFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let tracks: [Int64: MusicLibraryTrack]
    private var currentSong: Int64 = 0
    private var held: FixtureURLProtocol?
    private var holdNextLyrics: Bool
    private var holdSong: Int64?
    private var failuresRemaining: [Int64: Int]
    private var lyricCounts: [Int64: Int] = [:]
    private var searchCounts: [String: Int] = [:]

    init(tracks: [Int64: MusicLibraryTrack], hold: Bool = false, holdSong: Int64? = nil, failures: [Int64: Int] = [:]) {
        self.tracks = tracks
        holdNextLyrics = hold
        self.holdSong = holdSong
        failuresRemaining = failures
    }
    var hasHeldResponse: Bool { lock.withLock { held != nil } }
    func lyricsCount(_ id: Int64) -> Int { lock.withLock { lyricCounts[id, default: 0] } }
    func searchesCount(_ title: String) -> Int { lock.withLock { searchCounts[title, default: 0] } }
    func selectSong(_ id: Int64) { lock.withLock { currentSong = id } }

    func receive(_ transport: FixtureURLProtocol) {
        guard let url = transport.request.url else {
            transport.reject(); return
        }
        if url.host == NeteaseLyricsClient.apiHost, url.path == NeteaseLyricsClient.searchPath {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "s" })?.value
            guard let (id, track) = tracks.first(where: { _, track in
                query == "\(track.title) \(track.artist ?? "")"
            }) else {
                transport.reject(); return
            }
            lock.withLock { searchCounts[track.title, default: 0] += 1 }
            let object: [String: Any] = ["code": 200, "result": ["songs": [[
                "id": id, "name": track.title, "duration": track.durationMs ?? 20_000,
                "artists": [["name": track.artist ?? "原创歌手"]]
            ]]]]
            transport.respond(data: try! JSONSerialization.data(withJSONObject: object), status: 200)
            return
        }
        guard url.host == NeteaseLyricsClient.eapiHost, url.path == NeteaseLyricsClient.eapiLyricPath else {
            transport.reject(); return
        }
        let decision: (hold: Bool, fail: Bool) = lock.withLock {
            lyricCounts[currentSong, default: 0] += 1
            let fail = failuresRemaining[currentSong, default: 0] > 0
            if fail { failuresRemaining[currentSong, default: 0] -= 1 }
            if holdNextLyrics || holdSong == currentSong {
                holdNextLyrics = false
                holdSong = nil
                held = transport
                return (true, fail)
            }
            return (false, fail)
        }
        if !decision.hold { deliver(transport, fail: decision.fail) }
    }

    func release() throws {
        let transport = lock.withLock { () -> FixtureURLProtocol? in
            defer { held = nil }
            return held
        }
        guard let transport else { throw CheckError.failed("请求未进入挂起点") }
        deliver(transport, fail: false)
    }
    private func deliver(_ transport: FixtureURLProtocol, fail: Bool) {
        let lyrics = "[00:01.000]纸舟慢慢越过晨光\n[00:06.000]窗边留下一片晴朗"
        let object: [String: Any] = ["code": 200, "lrc": ["lyric": lyrics]]
        transport.respond(data: try! JSONSerialization.data(withJSONObject: object), status: fail ? 503 : 200)
    }
}

private final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private static let stateLock = NSLock()
    private let requestLock = NSLock()
    private var stopped = false
    nonisolated(unsafe) private static var fixture: HTTPFixture?
    static func install(_ fixture: HTTPFixture) { stateLock.withLock { Self.fixture = fixture } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let fixture = Self.stateLock.withLock({ Self.fixture }) else { reject(); return }
        fixture.receive(self)
    }
    override func stopLoading() { requestLock.withLock { stopped = true } }
    func reject() { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) }
    func respond(data: Data, status: Int) {
        guard !requestLock.withLock({ stopped }) else { return }
        guard let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
        else { reject(); return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private struct FixtureFetchService: LyricsFetchServicing {
    let fixture: HTTPFixture
    let client: NeteaseLyricsClient
    init(_ fixture: HTTPFixture) {
        self.fixture = fixture
        FixtureURLProtocol.install(fixture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        client = NeteaseLyricsClient(session: URLSession(configuration: configuration), minimumRequestInterval: 0)
    }

    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        switch source {
        case .netease:
            do {
                return try await client.searchSongs(query: query).map(OnlineLyricsCandidate.init(netease:))
            } catch let error as NeteaseLyricsError {
                throw OnlineLyricsError(netease: error)
            }
        case .lrclib:
            throw OnlineLyricsError.noResults
        }
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        switch candidate.source {
        case .netease:
            fixture.selectSong(candidate.songId)
            do {
                return OnlineLyricsPayload(netease: try await client.fetchLyrics(songId: candidate.songId))
            } catch let error as NeteaseLyricsError {
                throw OnlineLyricsError(netease: error)
            }
        case .lrclib:
            throw OnlineLyricsError.noLyrics
        }
    }
}

private actor ManualSearchFixture: LyricsFetchServicing {
    struct SearchRequest: Equatable, Sendable {
        let source: LyricsProviderSource
        let query: String
    }

    private(set) var requests: [SearchRequest] = []
    private(set) var fetchedRefs: [String] = []
    var keywords: [String] { requests.map(\.query) }
    let candidatesBySource: [LyricsProviderSource: [OnlineLyricsCandidate]]
    let payloadsByRef: [String: OnlineLyricsPayload]
    let searchErrorsBySource: [LyricsProviderSource: any Error]
    let fetchErrorsByRef: [String: any Error]

    init(
        candidates: [OnlineLyricsCandidate] = [],
        lrclibCandidates: [OnlineLyricsCandidate] = [],
        payloadsByRef: [String: OnlineLyricsPayload] = [:],
        searchErrorsBySource: [LyricsProviderSource: any Error] = [:],
        fetchErrorsByRef: [String: any Error] = [:]
    ) {
        var map: [LyricsProviderSource: [OnlineLyricsCandidate]] = [:]
        if !candidates.isEmpty { map[.netease] = candidates }
        if !lrclibCandidates.isEmpty { map[.lrclib] = lrclibCandidates }
        self.candidatesBySource = map
        self.payloadsByRef = payloadsByRef
        self.searchErrorsBySource = searchErrorsBySource
        self.fetchErrorsByRef = fetchErrorsByRef
    }

    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        requests.append(SearchRequest(source: source, query: query))
        if let error = searchErrorsBySource[source] {
            throw error
        }
        let items = candidatesBySource[source] ?? []
        if items.isEmpty { throw OnlineLyricsError.noResults }
        return items
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        fetchedRefs.append(candidate.externalRef)
        if let error = fetchErrorsByRef[candidate.externalRef] {
            throw error
        }
        if let payload = payloadsByRef[candidate.externalRef] {
            return payload
        }
        if let synced = candidate.prefetchedSyncedLyrics, !synced.isEmpty {
            return OnlineLyricsPayload(
                source: candidate.source,
                externalRef: candidate.externalRef,
                originalLRC: synced,
                translatedLRC: nil,
                isSynced: true
            )
        }
        return OnlineLyricsPayload(
            source: candidate.source,
            externalRef: candidate.externalRef,
            originalLRC: "[00:01.000]原创纸舟沿岸出发",
            translatedLRC: nil,
            isSynced: true
        )
    }
}

private actor SuspendableSearchFixture: LyricsFetchServicing {
    private let neteaseCandidates: [OnlineLyricsCandidate]
    private let lrclibCandidates: [OnlineLyricsCandidate]
    private var heldContinuation: CheckedContinuation<[OnlineLyricsCandidate], any Error>?
    private(set) var requests: [ManualSearchFixture.SearchRequest] = []
    var hasHeldNeteaseSearch: Bool { heldContinuation != nil }

    init(neteaseCandidates: [OnlineLyricsCandidate], lrclibCandidates: [OnlineLyricsCandidate]) {
        self.neteaseCandidates = neteaseCandidates
        self.lrclibCandidates = lrclibCandidates
    }

    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        requests.append(.init(source: source, query: query))
        switch source {
        case .netease:
            return try await withCheckedThrowingContinuation { continuation in
                heldContinuation = continuation
            }
        case .lrclib:
            return lrclibCandidates
        }
    }

    func releaseNeteaseSearch() throws {
        guard let continuation = heldContinuation else {
            throw CheckError.failed("网易云搜索未进入挂起点")
        }
        heldContinuation = nil
        continuation.resume(returning: neteaseCandidates)
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        throw OnlineLyricsError.noLyrics
    }
}

private actor SuspendableManualGuardFixture: LyricsFetchServicing {
    private let lrclibCandidates: [OnlineLyricsCandidate]
    private let payload: OnlineLyricsPayload
    private var heldSearch: CheckedContinuation<[OnlineLyricsCandidate], any Error>?
    private var heldFetch: CheckedContinuation<OnlineLyricsPayload, any Error>?
    private(set) var requests: [ManualSearchFixture.SearchRequest] = []
    private(set) var fetchCount = 0
    var hasHeldSearch: Bool { heldSearch != nil }
    var hasHeldFetch: Bool { heldFetch != nil }

    init(lrclibCandidates: [OnlineLyricsCandidate], payload: OnlineLyricsPayload) {
        self.lrclibCandidates = lrclibCandidates
        self.payload = payload
    }

    func searchOnlineSongs(
        query: String,
        title: String,
        artist: String?,
        source: LyricsProviderSource
    ) async throws -> [OnlineLyricsCandidate] {
        requests.append(.init(source: source, query: query))
        return try await withCheckedThrowingContinuation { continuation in
            heldSearch = continuation
        }
    }

    func releaseSearch() throws {
        guard let continuation = heldSearch else {
            throw CheckError.failed("手动搜索未进入挂起点")
        }
        heldSearch = nil
        continuation.resume(returning: lrclibCandidates)
    }

    func fetchOnlineLyrics(for candidate: OnlineLyricsCandidate) async throws -> OnlineLyricsPayload {
        fetchCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            heldFetch = continuation
        }
    }

    func releaseFetch() throws {
        guard let continuation = heldFetch else {
            throw CheckError.failed("手动取词未进入挂起点")
        }
        heldFetch = nil
        continuation.resume(returning: payload)
    }
}

private final class SilentSubscription: PlaybackSubscriptionHandle, @unchecked Sendable { func cancel() {} }
private final class SilentController: PlaybackController, @unchecked Sendable {
    func snapshot() -> PlaybackSnapshot { PlaybackSnapshot() }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        SilentSubscription()
    }
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {}
    func seek(positionMs: Int64) async throws {}
    func play() async throws {}
    func pause() async throws {}
    func next() async throws {}
    func previous() async throws {}
    func dispose() {}
}

@main
private struct AutoFetchCheck {
    @MainActor static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckError.failed(message) }
    }
    @MainActor static func wait(_ message: String, until condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while !condition() {
            if clock.now >= deadline { throw CheckError.failed("等待超时：\(message)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    @MainActor static func waitAsync(_ message: String, until condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while !(await condition()) {
            if clock.now >= deadline { throw CheckError.failed("等待超时：\(message)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    static func track(_ id: String, _ title: String) -> MusicLibraryTrack {
        MusicLibraryTrack(persistentID: id, title: title, artist: "原创歌手甲", durationMs: 20_000)
    }
    @MainActor static func makeStore(_ root: URL, _ name: String) throws -> GRDBLyricsStore {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try GRDBLyricsStore(path: directory.appendingPathComponent("lyrics.sqlite").path)
    }
    @MainActor static func configure(_ model: AutoFetchModel, playlists: [String]) async throws {
        try await model.repository.saveSettings(AutoFetchSettings(isEnabled: true, playlistIDs: playlists))
        for id in playlists {
            try await model.repository.saveSnapshot(PlaylistMembershipSnapshot(
                playlistID: id, playlistName: "原创歌单\(id)", memberTrackKeys: []
            ))
        }
        await model.reloadState()
    }

    @MainActor static func manualWins(_ root: URL) async throws {
        let song = track("FA000001", "晨光纸舟")
        let store = try makeStore(root, "manual-wins")
        let http = HTTPFixture(tracks: [1001: song], hold: true)
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A"])
        let refresh = Task { await model.refreshNow() }
        try await wait("歌词 HTTP 已挂起") { http.hasHeldResponse }
        let manual = LyricDocument(lines: [LyricLine(startMs: 0, text: "人工留下原创的一行")])
        let binding = SongBinding(persistentID: song.persistentID, lyricDocumentId: manual.id)
        try await store.save(document: manual, binding: binding)
        try http.release()
        await refresh.value
        try require(try await store.document(forTrackKey: song.trackRef) == manual, "自动结果替换了人工歌词")
        try require(try await store.binding(forTrackKey: song.trackRef) == binding, "自动结果改写了人工绑定")
        try require(try await store.allDocuments().count == 1, "自动管线留下孤立文档")
        print("PASS 请求挂起期间人工保存优先，自动结果不换绑、不留孤立文档")
    }

    @MainActor static func failedPlaylistProtects(_ root: URL) async throws {
        let song = track("FA000002", "晴窗星影")
        let store = try makeStore(root, "failed-playlist")
        let provenance = FetchProvenance(provider: "netease", externalRef: "netease:song:1002", matchKind: .autoHigh,
                                         queryTitle: song.title, queryArtist: song.artist)
        let document = LyricDocument(metadata: provenance.metadataFields(fetchedAt: LyricTimestamp.now(), revisionAtFetch: 1),
                                     lines: [LyricLine(startMs: 0, text: "星影落在原创晴窗")])
        try require(document.isAutoFetched && document.isUneditedSinceFetch && !document.hasManualTranslation,
                    "夹具必须满足自动删除候选条件")
        try await store.save(document: document, binding: SongBinding(persistentID: song.persistentID, lyricDocumentId: document.id))
        let library = FixtureLibrary(["A": [], "B": [song]])
        await library.fail("B")
        let http = HTTPFixture(tracks: [1002: song])
        let model = AutoFetchModel(store: store, library: library, fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A", "B"])
        for id in ["A", "B"] {
            try await model.repository.saveSnapshot(PlaylistMembershipSnapshot(
                playlistID: id, playlistName: "原创歌单\(id)", memberTrackKeys: [song.trackRef]
            ))
        }
        await model.refreshNow()
        try require(try await store.document(forTrackKey: song.trackRef) == document,
                    "B 读取失败时无法证明离开所有歌单，不应删除歌词")
        try require(model.lastRunSummary?.contains("暂缓清理") == true, "歌单读取失败未说明暂缓清理")
        await library.recover("B")
        await model.refreshNow()
        try require(try await store.document(forTrackKey: song.trackRef) == document,
                    "读取恢复后歌曲仍属于 B，不应清理")
        await library.setTracks([], in: "B")
        await model.refreshNow()
        try require(try await store.document(id: document.id) == nil,
                    "读取恢复且移出所有歌单后未清理自动歌词")
        print("PASS A 移出而 B 读取失败时保留；读取恢复后按实际成员准确清理")
    }

    @MainActor static func failedFetchRetries(_ root: URL) async throws {
        let failed = track("FA000010", "慢云小桥")
        let succeeded = track("FA000011", "暖风湖面")
        let store = try makeStore(root, "retry")
        let http = HTTPFixture(tracks: [1010: failed, 1011: succeeded], failures: [1010: 1])
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [failed, succeeded]]), fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A"])
        await model.refreshNow()
        try require(try await store.binding(forTrackKey: failed.trackRef) == nil, "首次失败被当成成功")
        try require(try await store.binding(forTrackKey: succeeded.trackRef) != nil, "同轮成功项未落位")
        await model.refreshNow()
        try require(try await store.binding(forTrackKey: failed.trackRef) != nil, "第二轮未重试首次失败项")
        try require(http.lyricsCount(1010) == 2 && http.lyricsCount(1011) == 1, "失败项/成功项的请求去重错误")
        await model.refreshNow()
        try require(http.lyricsCount(1010) == 2 && http.lyricsCount(1011) == 1, "成功基准仍重复取词")
        try require(http.searchesCount(succeeded.title) == 1, "已成功项仍重复搜索")
        print("PASS 失败项第二轮重试，成功项不重复搜索或取词")
    }

    @MainActor static func partialProgressSurvivesRestart(_ root: URL, interrupt: Bool) async throws {
        let succeeded = track("FA000040", "晨岸竹影")
        let unfinished = track("FA000041", "长桥微雨")
        let store = try makeStore(root, interrupt ? "interrupted-restart" : "failed-restart")
        let library = FixtureLibrary(["A": [succeeded, unfinished]])
        let http = HTTPFixture(tracks: [1040: succeeded, 1041: unfinished],
                               holdSong: interrupt ? 1041 : nil, failures: interrupt ? [:] : [1041: 1])
        let model = AutoFetchModel(store: store, library: library, fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A"])
        if interrupt {
            let refresh = Task { await model.refreshNow() }
            try await wait("成功项落位后第二项请求挂起") { http.hasHeldResponse }
            try require(try await store.binding(forTrackKey: succeeded.trackRef) != nil,
                        "中断前第一项必须已成功落位")
            refresh.cancel()
            try http.release()
            await refresh.value
        } else {
            await model.refreshNow()
        }
        guard let saved = try await store.document(forTrackKey: succeeded.trackRef) else {
            throw CheckError.failed("部分完成轮次未保留成功项")
        }
        try require(saved.isAutoFetched && saved.isUneditedSinceFetch, "成功夹具不是未编辑的自动歌词")
        try require(try await store.binding(forTrackKey: unfinished.trackRef) == nil, "失败或中断项意外落库")
        await library.setTracks([unfinished], in: "A")
        // 使用相同持久化库创建全新模型，不复用原模型的内存队列或运行令牌。
        let restarted = AutoFetchModel(store: store, library: library, fetchService: FixtureFetchService(http))
        await restarted.refreshNow()
        try require(try await store.binding(forTrackKey: succeeded.trackRef) == nil,
                    "成功项在失败/中断后移出歌单，重启后仍遗留绑定")
        try require(try await store.document(id: saved.id) == nil, "成功项移出后未清理自动文档")
        try require(try await store.binding(forTrackKey: unfinished.trackRef) != nil, "重启后未继续未完成项")
        try require(http.lyricsCount(1040) == 1 && http.searchesCount(succeeded.title) == 1,
                    "已成功且移出的歌曲重复获取")
        try require(http.lyricsCount(1041) == 2, "未完成项没有准确重试一次")
        await restarted.refreshNow()
        try require(http.lyricsCount(1040) == 1 && http.lyricsCount(1041) == 2, "重启完成后仍重复获取")
        print(interrupt
              ? "PASS 部分成功后中断并重建模型：移出成功项仍清理，未完成项准确重试"
              : "PASS A 成功/B 失败后移出 A 并重建模型：A 清理、B 重试、成功项不重复获取")
    }

    @MainActor static func settingsInvalidate(_ root: URL, disable: Bool) async throws {
        let song = track(disable ? "FA000020" : "FA000021", disable ? "木叶轻声" : "远岸风铃")
        let store = try makeStore(root, disable ? "disabled" : "selection")
        let http = HTTPFixture(tracks: [1020: song], hold: true)
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A"])
        let refresh = Task { await model.refreshNow() }
        try await wait("配置变更前请求已挂起") { http.hasHeldResponse }
        if disable {
            await model.setEnabled(false)
            let afterDisable = try await store.currentSnapshot()
            try http.release()
            await refresh.value
            try require(await model.repository.loadSettings().isEnabled == false, "停用设置未持久化")
            try require(try await store.currentSnapshot() == afterDisable, "停用后旧轮继续写入持久化状态")
        } else {
            let change = Task { await model.togglePlaylist("A") }
            try await wait("取消歌单选择已生效") { model.settings.playlistIDs.isEmpty }
            try http.release()
            await refresh.value
            await change.value
            try require(await model.repository.loadSettings().playlistIDs.isEmpty, "歌单选择未持久化")
            try require(await model.repository.snapshot(playlistID: "A") == nil, "取消勾选未清除旧快照")
        }
        try require(try await store.allDocuments().isEmpty, "配置变更期间旧 HTTP 结果仍落库")
        try require(await model.repository.pendingItems().isEmpty, "配置变更期间旧结果进入待确认")
        print(disable ? "PASS 停用使挂起结果失效" : "PASS 更改歌单选择使挂起结果失效")
    }

    @MainActor static func storageSwitchStopsOldRun(_ root: URL) async throws {
        let song = track("FA000030", "浅湾新月")
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        let store = try makeStore(root, "source")
        let kept = LyricDocument(lines: [LyricLine(startMs: 0, text: "手工保留的一页月光")])
        try await store.save(document: kept, binding: SongBinding(persistentID: "FA000031", lyricDocumentId: kept.id))
        let app = AppModel(isMock: false, controller: SilentController(), searchService: nil, makeLyricsDatabase: {
            LyricsDatabase.Database(store: store, locationDescription: "原创检查源库", directory: source)
        })
        await app.start()  // 初始未启用自动获取，不发网络请求。
        let http = HTTPFixture(tracks: [1030: song], hold: true)
        let oldModel = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: FixtureFetchService(http))
        app.autoFetch = oldModel
        try await configure(oldModel, playlists: ["A"])
        let refresh = Task { await oldModel.refreshNow() }
        try await wait("切目录前歌词请求已挂起") { http.hasHeldResponse }
        let before = try await store.currentSnapshot()
        let switching = Task { await app.switchLyricsStorage(to: target) }
        try await wait("保存位置切换已暂停旧自动获取") { oldModel.isSuspended && app.isSwitchingStorage }
        try require(!FileManager.default.fileExists(atPath: target.appendingPathComponent("lyrics.sqlite").path),
                    "旧请求尚未退出就复制了数据库")
        try http.release()
        await refresh.value
        await switching.value
        try require(app.lyricsDatabaseDirectory?.path == target.path && app.lyricsStore !== store, "未切换到新库")
        try require(app.autoFetch !== oldModel && oldModel.isSuspended, "切换后旧自动获取模型仍可执行")
        try require(try await store.currentSnapshot() == before, "切换期间旧轮改写了旧库")
        let copied = try GRDBLyricsStore(path: target.appendingPathComponent("lyrics.sqlite").path)
        try require(try await copied.currentSnapshot() == before, "复制快照被旧请求结果污染")
        await oldModel.refreshNow()
        try require(http.lyricsCount(1030) == 1, "切换后旧模型仍发出新请求")
        try require(try await copied.currentSnapshot() == before, "旧模型复用改写了新库")
        print("PASS 真实 AppModel 切目录先停止旧轮，旧库与复制快照保持一致")
    }

    @MainActor static func resourceDeletionStopsQueuedWork(_ root: URL) async throws {
        let first = track("FA000060", "原创晨曦纸船")
        let target = track("FA000061", "原创山间云窗")
        let other = track("FA000062", "原创湖畔小灯")
        let store = try makeStore(root, "resource-deletion")
        let kept = LyricDocument(lines: [LyricLine(startMs: 0, text: "用户准备放弃的原创云窗歌词")])
        try await store.save(document: kept, binding: SongBinding(persistentID: target.persistentID, lyricDocumentId: kept.id))
        let library = FixtureLibrary(["A": [first, target, other]])
        let http = HTTPFixture(tracks: [1060: first, 1061: target, 1062: other], holdSong: 1060)
        let model = AutoFetchModel(store: store, library: library, fetchService: FixtureFetchService(http))
        try await configure(model, playlists: ["A"])
        try await model.repository.enqueuePending(PendingAutoFetchItem(
            trackKey: target.trackRef, title: target.title, artist: target.artist,
            topCandidateTitle: nil, topCandidateArtist: nil
        ))
        let refresh = Task { await model.refreshNow() }
        try await wait("删前第一项 HTTP 挂起") { http.hasHeldResponse }
        let revision = model.stateRevision
        let settingChange = Task { await model.setEnabled(true) }
        try await wait("设置变更使旧轮失效") { model.stateRevision > revision }
        var queuedRefreshEntered = false
        let queuedRefresh = Task {
            queuedRefreshEntered = true
            await model.refreshNow()
        }
        try await wait("另一轮刷新已排队") { queuedRefreshEntered }
        let clock = ContinuousClock()
        let started = clock.now
        let shouldResume = try await model.suspendForResourceDeletion(trackKeys: [target.trackRef])
        try require(clock.now - started < .seconds(2), "资源删除仍在等待整个 HTTP 超时")
        try require(shouldResume && model.isSuspended, "资源删除未持有自动获取暂停")
        await refresh.value
        await queuedRefresh.value
        await settingChange.value
        try require(!model.isRefreshing, "取消后旧刷新仍在运行")
        try http.release() // 已取消 URLProtocol 不应再回写旧响应。
        try require(try await model.repository.workItems().allSatisfy {
            $0.kind != .fetch || $0.trackKey != target.trackRef
        }, "目标歌曲的获取待办未持久移除")
        try require(await model.repository.pendingItems().allSatisfy { $0.trackKey != target.trackRef }, "目标待确认项未移除")
        _ = try await store.deleteAssociation(forTrackKey: target.trackRef,
                                             expectedDocumentId: kept.id, expectedRevision: kept.revision)
        model.resume()
        await model.refreshNow()
        try require(try await store.document(forTrackKey: target.trackRef) == nil, "主动刷新重抓了用户删除的歌词")
        try require(http.searchesCount(target.title) == 0 && http.lyricsCount(1061) == 0, "删除后没有成员变化却重新请求目标")
        let firstBinding = try await store.binding(forTrackKey: first.trackRef)
        let otherBinding = try await store.binding(forTrackKey: other.trackRef)
        try require(firstBinding != nil && otherBinding != nil, "其他歌曲未继续既有获取待办")
        try require(!(await model.repository.ignoredTrackKeys()).contains(target.trackRef), "资源删除误加永久忽略清单")
        await library.setTracks([first, other], in: "A")
        await model.refreshNow()
        await library.setTracks([first, target, other], in: "A")
        await model.refreshNow()
        try require(try await store.binding(forTrackKey: target.trackRef) != nil && http.lyricsCount(1061) == 1,
                    "真实移出再加入后目标歌曲未按新成员变化获取")
        print("PASS 显式删除取消旧轮及排队刷新，清目标持久待办；其他工作继续，再次入歌单可重新获取")
    }

    @MainActor static func resourceDeletionFailureRestoresState(_ root: URL) async throws {
        let store = try makeStore(root, "resource-deletion-failure")
        let model = AutoFetchModel(store: store, library: FixtureLibrary([:]),
                                   fetchService: FixtureFetchService(HTTPFixture(tracks: [:])))
        try await store.setSettingValue("damaged-json", forKey: AutoFetchStore.workKey)
        for alreadySuspended in [false, true] {
            if alreadySuspended { try await model.suspendAndWait() }
            do {
                _ = try await model.suspendForResourceDeletion(trackKeys: ["music-script:persistent:FA000063"])
                throw CheckError.failed("损坏待办应拒绝删除准备")
            } catch is ShinAppleDataError {}
            try require(model.isSuspended == alreadySuspended, "准备删除失败未恢复原暂停状态")
        }
        model.resume()
        print("PASS 删除准备失败恢复此前暂停状态，不让自动获取永久暂停")
    }

    @MainActor static func verifyOnlineTitlePrefill() async throws {
        let examples = [
            ("  原创晨岸 \n", "原创晨岸"),
            ("原创晨岸(feat. 纸灯)", "原创晨岸"),
            ("原创晨岸 [现场]", "原创晨岸"),
            ("原创晨岸(现场) [客席]", "原创晨岸"),
            ("原创晨岸（现场）［客席］", "原创晨岸"),
            ("原创晨岸（现场［客席（纸灯）］）", "原创晨岸"),
            ("原创晨岸[现场 (客席)]", "原创晨岸"),
            ("原创(纸舟)晨岸 [现场]", "原创(纸舟)晨岸"),
            ("原创[纸舟]晨岸", "原创[纸舟]晨岸"),
            ("原创晨岸(现场", "原创晨岸(现场"),
            ("原创晨岸[现场)", "原创晨岸[现场)"),
            ("原创晨岸（现场］", "原创晨岸（现场］"),
            ("(原创晨岸)", "(原创晨岸)"),
            (" ［原创晨岸］(现场) ", "［原创晨岸］(现场)")
        ]
        for (raw, expected) in examples {
            let query = LyricsMatchQuery(title: raw, artist: "纸舟乐队", durationMs: 20_000)
            let target = ImportSessionTarget(trackKey: "music-script:persistent:FA000054", titleHint: raw)
            let model = NeteaseLyricsFetchModel(service: ManualSearchFixture(), matchQuery: query, target: target)
            try require(model.queryTitle == expected, "末尾括号附注回填错误：\(raw)")
            try require(model.matchQuery == query && model.target == target, "回填清理改写了原始匹配或导入目标")
        }
        let returned = [
            OnlineLyricsCandidate(source: .netease, songId: 1070, title: "原创晨岸 (Live)", artists: ["纸舟乐队"], durationMs: 20_000),
            OnlineLyricsCandidate(source: .netease, songId: 1071, title: "原创晨岸 [翻唱]", artists: ["纸舟乐队"], durationMs: 20_000)
        ]
        let service = ManualSearchFixture(candidates: returned)
        let model = NeteaseLyricsFetchModel(
            service: service,
            matchQuery: LyricsMatchQuery(title: "原创晨岸 (Live)", artist: "纸舟乐队", durationMs: 20_000),
            target: ImportSessionTarget(trackKey: "music-script:persistent:FA000054", titleHint: "原创晨岸 (Live)")
        )
        await model.search()
        try require(await service.keywords == ["原创晨岸 纸舟乐队"], "首次搜索没有发送清理后的歌名及默认歌手")
        guard case let .candidates(ranked) = model.phase else { throw CheckError.failed("未收到手动搜索候选") }
        try require(ranked.map(\.candidate).sorted { $0.songId < $1.songId } == returned,
                    "搜索候选的原始版本信息被清理或遗漏")
        model.queryTitle = "  用户原创曲 [自选版]  "
        await model.search()
        try require(await service.keywords.last == "用户原创曲 [自选版] 纸舟乐队", "用户手填括号内容被再次清理")
    }

    @MainActor static func onlineFetchPrefillsCurrentSong() async throws {
        try await verifyOnlineTitlePrefill()
        let app = AppModel(isMock: false, controller: SilentController(), searchService: nil)
        let rawTitle = "  原创晨岸(feat. 纸灯) [现场] \n"
        var snapshot = PlaybackSnapshot(trackEpoch: 1, title: rawTitle, artist: "  纸舟乐队 \n",
                                        durationMs: 20_000, status: .paused,
                                        trackRef: "music-script:persistent:FA000050")
        app.applySnapshot(snapshot)
        app.beginOnlineFetch()
        guard let opened = app.lyricsFetchModel else { throw CheckError.failed("未打开在线获取") }
        try require(opened.queryTitle == "原创晨岸" && opened.matchQuery.title == rawTitle
                    && opened.target.titleHint == rawTitle, "当前曲目没有仅清理默认搜索歌名")
        try require(app.selectedSong == nil && opened.queryArtist == "纸舟乐队", "真实歌曲未回填快照歌手")
        try require(opened.target.artistHint == "纸舟乐队" && opened.matchQuery.artist == "纸舟乐队",
                    "导入目标与搜索匹配歌手不一致")
        opened.queryArtist = "用户填写的原创歌手"
        opened.queryTitle = "用户输入原创曲 [自选版]"
        snapshot.trackEpoch += 1
        snapshot.trackRef = "music-script:persistent:FA000051"
        snapshot.title = "新曲原创歌名（重录）"
        snapshot.artist = "新曲原创歌手"
        app.applySnapshot(snapshot)
        try require(app.lyricsFetchModel === opened && opened.queryArtist == "用户填写的原创歌手"
                    && opened.queryTitle == "用户输入原创曲 [自选版]" && opened.matchQuery.title == rawTitle
                    && opened.target.trackKey == "music-script:persistent:FA000050"
                    && opened.matchQuery.artist == "纸舟乐队", "切歌覆盖了弹窗输入或固定目标")
        for artist: String? in [nil, " \n\t"] {
            snapshot.artist = artist
            app.applySnapshot(snapshot)
            app.beginOnlineFetch()
            try require(app.lyricsFetchModel?.queryArtist == "" && app.lyricsFetchModel?.target.artistHint == nil,
                        "未知或空白歌手未保持为空")
        }

        let selected = SongSummary(identity: CatalogIdentity(storefront: "test", catalogSongId: "artist-prefill"),
                                   title: "原创旧曲", artistName: "旧曲原创歌手", durationMs: 20_000)
        let catalogApp = AppModel(isMock: false, controller: SilentController(), searchService: MockCatalogSearchService())
        catalogApp.play(selected)
        snapshot.track = selected.identity
        snapshot.trackRef = nil
        snapshot.artist = nil
        catalogApp.applySnapshot(snapshot)
        catalogApp.beginOnlineFetch()
        try require(catalogApp.lyricsFetchModel?.queryArtist == selected.artistName, "同一曲目的目录歌手未回退")
        snapshot.track = nil
        snapshot.trackRef = "music-script:persistent:FA000052"
        catalogApp.applySnapshot(snapshot)
        catalogApp.beginOnlineFetch()
        try require(catalogApp.lyricsFetchModel?.queryArtist == "", "不同曲目借用了旧选中歌曲的歌手")
        let pending = PendingAutoFetchItem(trackKey: "music-script:persistent:FA000053", title: "原创待确认［练习版］",
                                          artist: "待确认原创歌手", topCandidateTitle: nil, topCandidateArtist: nil)
        app.beginOnlineFetch(for: pending)
        try require(app.lyricsFetchModel?.queryArtist == pending.artist
                    && app.lyricsFetchModel?.queryTitle == "原创待确认"
                    && app.lyricsFetchModel?.target.titleHint == pending.title, "待确认项未正确回填自身歌名和歌手")
        print("PASS 在线获取默认清理歌名末尾附注，回填当前歌手，保留目标/候选及用户输入")
    }

    @MainActor static func importedLyricsRefreshBeforeBatchEnds(_ root: URL) async throws {
        let playing = track("FA000071", "原创晴窗纸舟")
        let waiting = track("FA000072", "原创岸边晚灯")
        let store = try makeStore(root, "live-panel-refresh")
        let http = HTTPFixture(tracks: [1071: playing, 1072: waiting], holdSong: 1072)
        let app = AppModel(isMock: false, controller: SilentController(), searchService: nil)
        app.applySnapshot(PlaybackSnapshot(trackEpoch: 1, positionMs: 1_500, durationMs: 20_000,
                                           status: .paused, trackRef: playing.trackRef))
        app.installLyricsServiceGraph(store: store, note: "原创测试临时歌词库")
        guard let panel = app.lyricsPanel else { throw CheckError.failed("歌词面板未创建") }
        app.refreshLyricsPanel()
        try await wait("首次获取前歌词面板无绑定") { panel.state == .unbound && panel.displayedTrackEpoch == 1 }
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [playing, waiting]]),
                                   fetchService: FixtureFetchService(http))
        model.onLibraryChanged = { [weak app] in app?.refreshLyricsPanel() }
        app.autoFetch = model
        try await configure(model, playlists: ["A"])
        let refresh = Task { await model.refreshNow() }
        try await wait("第二首歌词请求挂起") { http.hasHeldResponse }
        guard let document = try await store.document(forTrackKey: playing.trackRef) else {
            throw CheckError.failed("第一首歌词应已提交数据库")
        }
        await app.library?.refresh()
        try require(app.library?.items.contains { $0.documentId == document.id && $0.bindingCount == 1 } == true,
                    "缓存资源应能看到当前歌曲已保存歌词")
        // 后面的 HTTP 仍未结束，已成功写入的当前歌曲应立即显示。
        do {
            try await wait("整轮未结束时当前歌词已显示") { panel.currentDocumentId == document.id }
        } catch {
            model.invalidateCurrentRun()
            try http.release()
            await refresh.value
            throw error
        }
        model.invalidateCurrentRun()
        try http.release()
        await refresh.value
        try require(panel.currentDocumentId == document.id, "后续取消不得撤回已显示的歌词")
        print("PASS 当前歌词在批量获取尚未完成时即时显示，后续取消不遗留无歌词状态")
    }

    @MainActor static func manualFetchDefaultsToNeteaseAndLRCLibFallback() async throws {
        let neteaseCandidate = OnlineLyricsCandidate(
            source: .netease, songId: 7001, title: "原创晚舟", artists: ["纸灯乐团"], durationMs: 210_000
        )
        let lrclibCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 7002, title: "原创晚舟", artists: ["纸灯乐团"], durationMs: 210_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]晚风拂过虚构长堤\n[00:05.000]纸灯照亮静止港湾"
        )
        let service = ManualSearchFixture(candidates: [neteaseCandidate], lrclibCandidates: [lrclibCandidate])
        let model = NeteaseLyricsFetchModel(
            service: service,
            matchQuery: LyricsMatchQuery(title: "原创晚舟", artist: "纸灯乐团", durationMs: 210_000),
            target: ImportSessionTarget(trackKey: "music-script:persistent:FA000080", titleHint: "原创晚舟")
        )
        try require(model.searchScope == .netease, "手动在线获取默认搜索范围应为网易云")
        try require(!model.hasAttemptedLibrarySearch, "初始不应标记为已发起歌词库搜索")

        // 未搜词前预选来源仅更新 scope，不发网络请求。
        await model.selectSearchScope(.lrclib)
        try require(model.searchScope == .lrclib && !model.hasAttemptedLibrarySearch, "未搜索前切换来源仅应预选")
        try require(await service.requests.isEmpty, "未搜索前预选来源不得发起网络请求")
        await model.selectSearchScope(.netease)
        let requestsAfterPreselect = await service.requests
        try require(model.searchScope == .netease && requestsAfterPreselect.isEmpty, "切回网易云预选仍不得发请求")

        await model.search()
        try require(model.hasAttemptedLibrarySearch, "非空搜索后应标记 hasAttemptedLibrarySearch")
        try require(
            await service.requests == [.init(source: .netease, query: "原创晚舟 纸灯乐团")],
            "默认搜索应仅请求网易云一次"
        )
        guard case let .candidates(initialRanked) = model.phase,
              initialRanked.map(\.candidate) == [neteaseCandidate] else {
            throw CheckError.failed("默认搜索未返回网易云候选")
        }

        await model.switchToLRCLibAndSearch()
        try require(model.searchScope == .lrclib, "一键切换备选后搜索范围应变为 LRCLIB")
        try require(
            await service.requests == [
                .init(source: .netease, query: "原创晚舟 纸灯乐团"),
                .init(source: .lrclib, query: "原创晚舟 纸灯乐团")
            ],
            "切换至 LRCLIB 备选应仅新增一次 LRCLIB 请求"
        )
        guard case let .candidates(lrclibRanked) = model.phase,
              lrclibRanked.map(\.candidate) == [lrclibCandidate] else {
            throw CheckError.failed("切换备选后未返回 LRCLIB 候选")
        }

        await model.selectSearchScope(.all)
        try require(model.searchScope == .all, "切换全部来源后 searchScope 应变为 .all")
        try require(
            await service.requests.count == 4,
            "在候选态切换至全部来源应新增网易云与 LRCLIB 两次请求"
        )
        guard case let .candidates(allRanked) = model.phase,
              allRanked.map(\.candidate) == [neteaseCandidate, lrclibCandidate] else {
            throw CheckError.failed("全部来源未按同分优先网易云返回双源候选")
        }

        await model.selectSearchScope(.all)
        try require(await service.requests.count == 4, "重复选择相同来源不得发起多余请求")

        let mockLRCLib = try await MockLyricsFetchService().searchOnlineSongs(
            query: "模拟歌曲", title: "模拟歌曲", artist: "演示歌手一", source: .lrclib
        )
        try require(mockLRCLib.contains { $0.hasSyncedLyrics == true && !$0.isSuspectedRomajiLyrics && $0.lyricsPreview != nil },
                    "Mock LRCLIB 缺少正常同步预览候选")
        try require(mockLRCLib.contains { $0.hasSyncedLyrics == false && $0.lyricsPreview != nil },
                    "Mock LRCLIB 缺少无时间轴候选")
        try require(mockLRCLib.contains { $0.isSuspectedRomajiLyrics && $0.lyricsPreview != nil },
                    "Mock LRCLIB 缺少疑似日语罗马音候选")
        print("PASS 手动获取默认仅搜网易云，切源状态机预选与重搜均不重发多余请求")
    }

    @MainActor static func scopeSwitchDuringSearchingDiscardsStaleResults() async throws {
        let neteaseCandidate = OnlineLyricsCandidate(
            source: .netease, songId: 7101, title: "原创潮汐灯", artists: ["纸灯乐团"], durationMs: 210_000
        )
        let lrclibCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 7102, title: "原创潮汐灯", artists: ["纸灯乐团"], durationMs: 210_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创潮汐灯亮在海岸\n[00:05.000]温柔风声拂过长堤"
        )
        let service = SuspendableSearchFixture(
            neteaseCandidates: [neteaseCandidate],
            lrclibCandidates: [lrclibCandidate]
        )
        let model = NeteaseLyricsFetchModel(
            service: service,
            matchQuery: LyricsMatchQuery(title: "原创潮汐灯", artist: "纸灯乐团", durationMs: 210_000),
            target: ImportSessionTarget(trackKey: "music-script:persistent:FA000089", titleHint: "原创潮汐灯")
        )

        let staleSearch = Task { await model.search() }
        try await waitAsync("网易云搜索已挂起") { await service.hasHeldNeteaseSearch }
        try require(model.phase == .searching && model.searchScope == .netease, "挂起期间应处于网易云搜索态")

        await model.selectSearchScope(.lrclib)
        try require(model.searchScope == .lrclib, "搜索中切源后 searchScope 应立即更新为 LRCLIB")
        guard case let .candidates(lrclibRanked) = model.phase,
              lrclibRanked.map(\.candidate) == [lrclibCandidate] else {
            throw CheckError.failed("搜索中切源后未返回 LRCLIB 候选")
        }

        try await service.releaseNeteaseSearch()
        await staleSearch.value
        try require(model.searchScope == .lrclib, "放行旧请求后 searchScope 被意外改写")
        guard case let .candidates(finalRanked) = model.phase,
              finalRanked.map(\.candidate) == [lrclibCandidate] else {
            throw CheckError.failed("旧网易云搜索结果未按 generation 丢弃，串台覆盖了 LRCLIB 候选")
        }
        print("PASS 搜索挂起期间切换来源不串台，旧来源返回结果被 generation 准确丢弃")
    }

    @MainActor static func emptyTitleScopeSwitchAndFallbackResetState() async throws {
        let neteaseCandidate = OnlineLyricsCandidate(
            source: .netease, songId: 7201, title: "原创晚风集", artists: ["纸灯乐团"], durationMs: 205_000
        )
        let lrclibCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 7202, title: "原创晚风集", artists: ["纸灯乐团"], durationMs: 205_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创晚风吹过旧岸\n[00:05.000]月光留在纸页之间"
        )
        let service = ManualSearchFixture(candidates: [neteaseCandidate], lrclibCandidates: [lrclibCandidate])
        let model = NeteaseLyricsFetchModel(
            service: service,
            matchQuery: LyricsMatchQuery(title: "原创晚风集", artist: "纸灯乐团", durationMs: 205_000),
            target: ImportSessionTarget(trackKey: "music-script:persistent:FA000090", titleHint: "原创晚风集")
        )

        await model.search()
        guard case .candidates = model.phase else { throw CheckError.failed("首次搜索应进入候选态") }
        try require(model.hasAttemptedLibrarySearch, "首次有效搜索后 hasAttemptedLibrarySearch 应为 true")

        model.queryTitle = "   \t "
        await model.switchToLRCLibAndSearch()
        try require(model.searchScope == .lrclib, "空歌名一键切换备选后 scope 应更新为 LRCLIB")
        try require(model.phase == .idle, "空歌名切换备选未清理旧候选")
        try require(model.alertMessage == OnlineLyricsError.emptyQuery.userMessage, "空歌名切换备选未设置空词提示")
        try require(!model.hasAttemptedLibrarySearch, "空歌名校验失败不得残留 hasAttemptedLibrarySearch")
        try require(await service.requests.count == 1, "空歌名切换备选不应发起新网络请求")

        model.queryTitle = "原创晚风集"
        await model.search()
        guard case .candidates = model.phase else { throw CheckError.failed("恢复歌名后应重新进入候选态") }
        try require(model.hasAttemptedLibrarySearch, "恢复歌名重搜后 hasAttemptedLibrarySearch 应为 true")

        model.queryTitle = "\n "
        await model.selectSearchScope(.all)
        try require(model.searchScope == .all, "空歌名切至全部来源后 scope 应更新为 .all")
        try require(model.phase == .idle, "空歌名切源未重置为空闲态")
        try require(model.alertMessage == OnlineLyricsError.emptyQuery.userMessage, "空歌名切源未提示输入歌名")
        try require(!model.hasAttemptedLibrarySearch, "空歌名切源后 hasAttemptedLibrarySearch 应复位为 false")
        try require(await service.requests.count == 2, "空歌名切源不得发起新网络请求")

        model.queryTitle = "原创晚风集"
        await model.search()
        model.cancel()
        try require(model.phase == .idle && !model.hasAttemptedLibrarySearch, "cancel() 未复位 hasAttemptedLibrarySearch")
        print("PASS 空歌名边界清空旧候选并复位 hasAttemptedLibrarySearch，不误触发备选回退按钮")
    }

    @MainActor static func autoFetchPendingFiltersRomajiRecommendation(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """

        // 1) 网易云低置信跨语种真词（50 分）+ LRCLIB 罗马音（45 分）→ 待确认推荐网易云真词。
        let crossLangTrack = MusicLibraryTrack(
            persistentID: "FA000083", title: "Haru no Akari", artist: "原创歌手甲", durationMs: 200_000
        )
        let neteaseReal = OnlineLyricsCandidate(
            source: .netease, songId: 8301, title: "原创春灯", artists: ["原创歌手甲"], durationMs: 202_000
        )
        let lrclibRomaji = OnlineLyricsCandidate(
            source: .lrclib, songId: 8302, title: "Haru no Akari", artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: romajiLRC
        )
        let crossQuery = LyricsMatchQuery(
            title: crossLangTrack.title, artist: crossLangTrack.artist, durationMs: crossLangTrack.durationMs
        )
        try require(LyricsMatchRanker.score(candidate: neteaseReal, query: crossQuery).totalScore == 50,
                    "夹具错误：跨语种真词候选应为 50 分")
        try require(LyricsMatchRanker.score(candidate: lrclibRomaji, query: crossQuery).totalScore == 45,
                    "夹具错误：罗马音候选应为 45 分")

        let mixedStore = try makeStore(root, "pending-filter-mixed")
        let mixedModel = AutoFetchModel(
            store: mixedStore,
            library: FixtureLibrary(["A": [crossLangTrack]]),
            fetchService: ManualSearchFixture(candidates: [neteaseReal], lrclibCandidates: [lrclibRomaji])
        )
        try await configure(mixedModel, playlists: ["A"])
        await mixedModel.refreshNow()
        try require(try await mixedStore.document(forTrackKey: crossLangTrack.trackRef) == nil,
                    "低置信候选不应自动落位")
        guard let mixedPending = mixedModel.pendingItems.first(where: { $0.trackKey == crossLangTrack.trackRef }) else {
            throw CheckError.failed("跨语种低置信场景未进入待确认列表")
        }
        try require(mixedPending.topCandidateTitle == "原创春灯" && mixedPending.topCandidateArtist == "原创歌手甲",
                    "有非罗马音候选时应推荐网易云真词")

        // 2) 网易云更低分真词（30 分，无时长）+ LRCLIB 罗马音（45 分）→ 依然跳过罗马音推荐网易云真词。
        let lowerScoreTrack = MusicLibraryTrack(
            persistentID: "FA000084", title: "Kaze no Michi", artist: "原创歌手甲", durationMs: 200_000
        )
        let neteaseLower = OnlineLyricsCandidate(
            source: .netease, songId: 8401, title: "原创风路", artists: ["原创歌手甲"], durationMs: nil
        )
        let lrclibHigherRomaji = OnlineLyricsCandidate(
            source: .lrclib, songId: 8402, title: "Kaze no Michi", artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: romajiLRC
        )
        let lowerQuery = LyricsMatchQuery(
            title: lowerScoreTrack.title, artist: lowerScoreTrack.artist, durationMs: lowerScoreTrack.durationMs
        )
        try require(LyricsMatchRanker.score(candidate: neteaseLower, query: lowerQuery).totalScore == 30
                    && LyricsMatchRanker.score(candidate: lrclibHigherRomaji, query: lowerQuery).totalScore == 45,
                    "夹具错误：低分真词应低于罗马音得分以验证跳过逻辑")
        let lowerStore = try makeStore(root, "pending-filter-lower-real")
        let lowerModel = AutoFetchModel(
            store: lowerStore,
            library: FixtureLibrary(["A": [lowerScoreTrack]]),
            fetchService: ManualSearchFixture(candidates: [neteaseLower], lrclibCandidates: [lrclibHigherRomaji])
        )
        try await configure(lowerModel, playlists: ["A"])
        await lowerModel.refreshNow()
        guard let lowerPending = lowerModel.pendingItems.first(where: { $0.trackKey == lowerScoreTrack.trackRef }) else {
            throw CheckError.failed("低分真词场景未进入待确认列表")
        }
        try require(lowerPending.topCandidateTitle == "原创风路", "即使罗马音分数更高，待确认仍应跳过罗马音推荐真词")

        // 3) 仅有 LRCLIB 罗马音候选 → topCandidateTitle 必须为 nil。
        let romajiOnlyTrack = MusicLibraryTrack(
            persistentID: "FA000085", title: "Yoru no Fune", artist: "原创歌手甲", durationMs: 200_000
        )
        let romajiOnlyCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 8501, title: "Yoru no Fune", artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true, prefetchedSyncedLyrics: romajiLRC
        )
        let romajiOnlyStore = try makeStore(root, "pending-filter-romaji-only")
        let romajiOnlyModel = AutoFetchModel(
            store: romajiOnlyStore,
            library: FixtureLibrary(["A": [romajiOnlyTrack]]),
            fetchService: ManualSearchFixture(candidates: [], lrclibCandidates: [romajiOnlyCandidate])
        )
        try await configure(romajiOnlyModel, playlists: ["A"])
        await romajiOnlyModel.refreshNow()
        try require(try await romajiOnlyStore.document(forTrackKey: romajiOnlyTrack.trackRef) == nil,
                    "纯罗马音候选不应自动落位")
        guard let romajiPending = romajiOnlyModel.pendingItems.first(where: { $0.trackKey == romajiOnlyTrack.trackRef }) else {
            throw CheckError.failed("纯罗马音场景未进入待确认列表")
        }
        try require(
            romajiPending.topCandidateTitle == nil
                && romajiPending.topCandidateArtist == nil
                && romajiPending.note?.contains("罗马音") == true,
            "仅有罗马音候选时不得向用户推荐罗马音，并应填写罗马音说明"
        )

        // 4) 仅无时间轴纯文本候选 → 审计文案应明确注明「缺少同步时间轴，待确认」。
        let plainTrack = MusicLibraryTrack(
            persistentID: "FA000088", title: "原创晴窗清唱", artist: "原创歌手甲", durationMs: 200_000
        )
        let plainCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 8801, title: "原创晴窗清唱", artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: false, prefetchedSyncedLyrics: nil,
            prefetchedPlainLyrics: "清晨微风拂过虚构庭院\n纸舟停在温柔河岸"
        )
        let plainStore = try makeStore(root, "pending-unsynced-audit")
        let plainModel = AutoFetchModel(
            store: plainStore,
            library: FixtureLibrary(["A": [plainTrack]]),
            fetchService: ManualSearchFixture(candidates: [], lrclibCandidates: [plainCandidate])
        )
        try await configure(plainModel, playlists: ["A"])
        await plainModel.refreshNow()
        try require(try await plainStore.document(forTrackKey: plainTrack.trackRef) == nil,
                    "无时间轴候选不应自动落位")
        let plainAudit = await plainModel.repository.auditEntries()
        try require(
            plainAudit.contains {
                $0.trackKey == plainTrack.trackRef && $0.action == .pending
                    && $0.detail.contains("缺少同步时间轴，待确认")
            },
            "纯文本无时间轴待确认审计未注明缺少同步时间轴"
        )
        print("PASS 待确认列表过滤罗马音推荐（有真词推真词、仅罗马音置空）且无时间轴审计文案清晰")
    }

    @MainActor static func autoFetchFallsBackToLRCLibWhenNeteaseHighRejected(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """

        // 1) 网易云高置信候选取词返回无时间轴纯文本 → 自动回退查 LRCLIB 命中同步词并落位。
        let unsyncedTrack = MusicLibraryTrack(
            persistentID: "FA000086", title: "原创雨后晴桥", artist: "原创歌手甲", durationMs: 200_000
        )
        let neteaseUnsynced = OnlineLyricsCandidate(
            source: .netease, songId: 8601, title: unsyncedTrack.title, artists: ["原创歌手甲"], durationMs: 200_000
        )
        let neteaseUnsyncedPayload = OnlineLyricsPayload(
            source: .netease,
            externalRef: neteaseUnsynced.externalRef,
            originalLRC: "原创雨后晴桥上的微风\n轻轻吹过清晨的窗沿",
            translatedLRC: nil,
            isSynced: false
        )
        let lrclibSynced1 = OnlineLyricsCandidate(
            source: .lrclib, songId: 8602, title: unsyncedTrack.title, artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创雨后晴桥上的微风\n[00:05.000]纸灯映着微亮水面"
        )
        let store1 = try makeStore(root, "fallback-after-netease-unsynced")
        let service1 = ManualSearchFixture(
            candidates: [neteaseUnsynced],
            lrclibCandidates: [lrclibSynced1],
            payloadsByRef: [neteaseUnsynced.externalRef: neteaseUnsyncedPayload]
        )
        let model1 = AutoFetchModel(store: store1, library: FixtureLibrary(["A": [unsyncedTrack]]), fetchService: service1)
        try await configure(model1, playlists: ["A"])
        await model1.refreshNow()
        guard let imported1 = try await store1.document(forTrackKey: unsyncedTrack.trackRef) else {
            throw CheckError.failed("网易云无时间轴被拦截后未回退 LRCLIB 自动落位")
        }
        try require(imported1.fetchProvider == "lrclib" && imported1.isAutoFetched && imported1.lines.count == 2,
                    "回退 LRCLIB 落位文档来源或内容不正确")
        try require(model1.pendingItems.isEmpty, "回退 LRCLIB 成功落位后不应残留待确认项")
        try require(await service1.requests.map(\.source) == [.netease, .lrclib],
                    "应先搜网易云，取词被拒后再补充搜索 LRCLIB")

        // 2) 网易云高置信候选取词返回疑似罗马音 → 自动回退查 LRCLIB 命中真词并落位。
        let romajiTrack = MusicLibraryTrack(
            persistentID: "FA000087", title: "原创星河灯岸", artist: "原创歌手甲", durationMs: 200_000
        )
        let neteaseRomaji = OnlineLyricsCandidate(
            source: .netease, songId: 8701, title: romajiTrack.title, artists: ["原创歌手甲"], durationMs: 200_000
        )
        let neteaseRomajiPayload = OnlineLyricsPayload(
            source: .netease,
            externalRef: neteaseRomaji.externalRef,
            originalLRC: romajiLRC,
            translatedLRC: nil,
            isSynced: true
        )
        let lrclibSynced2 = OnlineLyricsCandidate(
            source: .lrclib, songId: 8702, title: romajiTrack.title, artists: ["原创歌手甲"], durationMs: 200_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]星河映在原创灯岸\n[00:06.000]长风轻轻拂过旧桥"
        )
        let store2 = try makeStore(root, "fallback-after-netease-romaji")
        let service2 = ManualSearchFixture(
            candidates: [neteaseRomaji],
            lrclibCandidates: [lrclibSynced2],
            payloadsByRef: [neteaseRomaji.externalRef: neteaseRomajiPayload]
        )
        let model2 = AutoFetchModel(store: store2, library: FixtureLibrary(["A": [romajiTrack]]), fetchService: service2)
        try await configure(model2, playlists: ["A"])
        await model2.refreshNow()
        guard let imported2 = try await store2.document(forTrackKey: romajiTrack.trackRef) else {
            throw CheckError.failed("网易云疑似罗马音被拦截后未回退 LRCLIB 自动落位")
        }
        try require(imported2.fetchProvider == "lrclib" && imported2.isAutoFetched && imported2.lines.count == 2,
                    "罗马音拦截回退 LRCLIB 落位文档来源或内容不正确")
        try require(model2.pendingItems.isEmpty, "罗马音拦截回退 LRCLIB 成功后不应残留待确认项")
        try require(await service2.requests.map(\.source) == [.netease, .lrclib],
                    "罗马音拦截后应按网易云 → LRCLIB 顺序回退")
        print("PASS 网易云高置信取词遇无时间轴或疑似罗马音时自动回退 LRCLIB 命中同步词落位")
    }

    @MainActor static func autoFetchBlocksRomajiLyricsFromLRCLib(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """

        // 1) 搜索阶段预取的原创罗马音歌词（歌名/歌手/时长全匹配且带时间轴）不得自动落位。
        let prefetchedSong = track("FA000081", "原创星夜回声")
        let prefetchedCandidate = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 8001,
            title: prefetchedSong.title,
            artists: [prefetchedSong.artist ?? "原创歌手甲"],
            durationMs: prefetchedSong.durationMs,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: romajiLRC
        )
        try require(prefetchedCandidate.isSuspectedRomajiLyrics, "预取原创罗马音夹具应触发罗马音检测")
        let prefetchedStore = try makeStore(root, "romaji-prefetched")
        let prefetchedService = ManualSearchFixture(candidates: [], lrclibCandidates: [prefetchedCandidate])
        let prefetchedModel = AutoFetchModel(
            store: prefetchedStore,
            library: FixtureLibrary(["A": [prefetchedSong]]),
            fetchService: prefetchedService
        )
        try await configure(prefetchedModel, playlists: ["A"])
        await prefetchedModel.refreshNow()
        try require(try await prefetchedStore.document(forTrackKey: prefetchedSong.trackRef) == nil,
                    "搜索阶段预取的疑似罗马音歌词意外落位入库")
        try require(try await prefetchedStore.allDocuments().isEmpty, "预取罗马音拦截后遗留文档")
        let prefetchedPending = await prefetchedModel.repository.pendingItems()
        try require(prefetchedPending.contains { $0.trackKey == prefetchedSong.trackRef },
                    "预取罗马音候选未进入待确认列表")
        try require(prefetchedModel.pendingItems.contains { $0.trackKey == prefetchedSong.trackRef },
                    "预取罗马音候选未刷新到模型 pendingItems")
        let prefetchedAudit = await prefetchedModel.repository.auditEntries()
        try require(
            prefetchedAudit.contains {
                $0.trackKey == prefetchedSong.trackRef && $0.action == .pending
                    && $0.detail.contains("歌词疑似日语罗马音，待确认")
            },
            "预取罗马音待确认审计未注明罗马音原因"
        )

        // 2) 拉取详情阶段（未预取正文）返回原创罗马音同步歌词时同样不得自动落位。
        let fetchedSong = track("FA000082", "原创海风灯塔")
        let fetchedCandidate = OnlineLyricsCandidate(
            source: .lrclib,
            songId: 8002,
            title: fetchedSong.title,
            artists: [fetchedSong.artist ?? "原创歌手甲"],
            durationMs: fetchedSong.durationMs,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: nil,
            prefetchedPlainLyrics: nil
        )
        let fetchedPayload = OnlineLyricsPayload(
            source: .lrclib,
            externalRef: fetchedCandidate.externalRef,
            originalLRC: romajiLRC,
            translatedLRC: nil,
            isSynced: true
        )
        try require(!fetchedCandidate.isSuspectedRomajiLyrics && fetchedPayload.isSuspectedRomajiLyrics,
                    "详情阶段夹具应仅在取回正文后检出罗马音")
        let fetchedStore = try makeStore(root, "romaji-fetched")
        let fetchedService = ManualSearchFixture(
            candidates: [],
            lrclibCandidates: [fetchedCandidate],
            payloadsByRef: [fetchedCandidate.externalRef: fetchedPayload]
        )
        let fetchedModel = AutoFetchModel(
            store: fetchedStore,
            library: FixtureLibrary(["A": [fetchedSong]]),
            fetchService: fetchedService
        )
        try await configure(fetchedModel, playlists: ["A"])
        await fetchedModel.refreshNow()
        try require(try await fetchedStore.document(forTrackKey: fetchedSong.trackRef) == nil,
                    "详情阶段返回的疑似罗马音歌词意外落位入库")
        try require(try await fetchedStore.allDocuments().isEmpty, "详情罗马音拦截后遗留文档")
        let fetchedPending = await fetchedModel.repository.pendingItems()
        try require(fetchedPending.contains { $0.trackKey == fetchedSong.trackRef },
                    "详情罗马音候选未进入待确认列表")
        try require(fetchedModel.pendingItems.contains { $0.trackKey == fetchedSong.trackRef },
                    "详情罗马音候选未刷新到模型 pendingItems")
        let fetchedAudit = await fetchedModel.repository.auditEntries()
        try require(
            fetchedAudit.contains {
                $0.trackKey == fetchedSong.trackRef && $0.action == .pending
                    && $0.detail.contains("疑似为日语罗马音，已转入待确认列表")
            },
            "详情罗马音待确认审计未注明罗马音原因"
        )
        print("PASS 自动获取回退 LRCLIB 时，搜索预取与详情拉取两阶段均拦截疑似罗马音并转入待确认")
    }

    @MainActor static func autoFetchTriesNextHighNeteaseCandidateBeforeLRCLib(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """
        let song = MusicLibraryTrack(
            persistentID: "FA000091", title: "原创风铃渡口", artist: "原创歌手乙", durationMs: 200_000
        )
        let candidateA = OnlineLyricsCandidate(
            source: .netease, songId: 9101, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let candidateB = OnlineLyricsCandidate(
            source: .netease, songId: 9102, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let lrclibCandidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 9103, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]备选开源同步歌词"
        )
        let romajiPayload = OnlineLyricsPayload(
            source: .netease, externalRef: candidateA.externalRef,
            originalLRC: romajiLRC, translatedLRC: nil, isSynced: true
        )
        let realPayload = OnlineLyricsPayload(
            source: .netease, externalRef: candidateB.externalRef,
            originalLRC: "[00:01.000]原创风铃在渡口轻轻摇晃\n[00:05.000]晚霞映照宁静的水面",
            translatedLRC: nil, isSynced: true
        )
        let store = try makeStore(root, "netease-second-high-wins")
        let service = ManualSearchFixture(
            candidates: [candidateA, candidateB],
            lrclibCandidates: [lrclibCandidate],
            payloadsByRef: [
                candidateA.externalRef: romajiPayload,
                candidateB.externalRef: realPayload
            ]
        )
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: service)
        try await configure(model, playlists: ["A"])
        await model.refreshNow()

        guard let imported = try await store.document(forTrackKey: song.trackRef) else {
            throw CheckError.failed("网易云候选 A 为罗马音时未继续尝试同源高置信候选 B 落位")
        }
        try require(
            imported.fetchProvider == "netease"
                && imported.metadata[FetchedLyricsMetadataKeys.externalRef]?.first == candidateB.externalRef
                && imported.isAutoFetched && imported.lines.count == 2,
            "应直接落位网易云候选 B 的同步真词"
        )
        try require(await service.requests.map(\.source) == [.netease], "同源高置信候选 B 已落位，不应触发 LRCLIB 请求")
        try require(
            await service.fetchedRefs == [candidateA.externalRef, candidateB.externalRef],
            "应按序尝试候选 A 后直接落位候选 B"
        )
        try require(model.pendingItems.isEmpty, "候选 B 落位成功后不应残留待确认项")
        print("PASS 双高置信网易云候选：A 罗马音被拒后由 B 同步真词直接落位且不触发 LRCLIB")
    }

    @MainActor static func autoFetchContinuesPastNoLyricsAndFallsBackOrEnqueuesPending(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """

        // 1) 候选 A 罗马音 + 候选 B 抛 noLyrics → 不记 .failed，自动回退 LRCLIB 命中同步词落位。
        let fallbackSong = MusicLibraryTrack(
            persistentID: "FA000092", title: "原创晨雾木桥", artist: "原创歌手乙", durationMs: 200_000
        )
        let neteaseA1 = OnlineLyricsCandidate(
            source: .netease, songId: 9201, title: fallbackSong.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let neteaseB1 = OnlineLyricsCandidate(
            source: .netease, songId: 9202, title: fallbackSong.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let lrclibHit = OnlineLyricsCandidate(
            source: .lrclib, songId: 9203, title: fallbackSong.title, artists: ["原创歌手乙"], durationMs: 200_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创晨雾轻轻掠过木桥\n[00:05.500]远处灯火照亮微凉河面"
        )
        let store1 = try makeStore(root, "h1-romaji-nolyrics-lrclib-hit")
        let service1 = ManualSearchFixture(
            candidates: [neteaseA1, neteaseB1],
            lrclibCandidates: [lrclibHit],
            payloadsByRef: [
                neteaseA1.externalRef: OnlineLyricsPayload(
                    source: .netease, externalRef: neteaseA1.externalRef,
                    originalLRC: romajiLRC, translatedLRC: nil, isSynced: true
                )
            ],
            fetchErrorsByRef: [neteaseB1.externalRef: OnlineLyricsError.noLyrics]
        )
        let model1 = AutoFetchModel(store: store1, library: FixtureLibrary(["A": [fallbackSong]]), fetchService: service1)
        try await configure(model1, playlists: ["A"])
        await model1.refreshNow()
        guard let imported1 = try await store1.document(forTrackKey: fallbackSong.trackRef) else {
            throw CheckError.failed("候选 A 罗马音 + 候选 B noLyrics 后未自动回退 LRCLIB 落位")
        }
        try require(imported1.fetchProvider == "lrclib" && imported1.isAutoFetched, "应由 LRCLIB 同步词落位")
        try require(model1.pendingItems.isEmpty, "LRCLIB 落位后不应有待确认项")
        try require(await service1.requests.map(\.source) == [.netease, .lrclib], "应顺次查网易云后回退 LRCLIB")
        let audit1 = await model1.repository.auditEntries()
        try require(audit1.allSatisfy { $0.action != .failed }, "单条候选 noLyrics 不应记为 .failed")

        // 2) 候选 A 罗马音 + 候选 B 抛 noLyrics + LRCLIB 无结果 → 进入待确认而非 .failed，不死循环重试。
        let pendingSong = MusicLibraryTrack(
            persistentID: "FA000093", title: "原创星灯远岸", artist: "原创歌手乙", durationMs: 200_000
        )
        let neteaseA2 = OnlineLyricsCandidate(
            source: .netease, songId: 9211, title: pendingSong.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let neteaseB2 = OnlineLyricsCandidate(
            source: .netease, songId: 9212, title: pendingSong.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let store2 = try makeStore(root, "h1-romaji-nolyrics-lrclib-empty")
        let service2 = ManualSearchFixture(
            candidates: [neteaseA2, neteaseB2],
            lrclibCandidates: [],
            payloadsByRef: [
                neteaseA2.externalRef: OnlineLyricsPayload(
                    source: .netease, externalRef: neteaseA2.externalRef,
                    originalLRC: romajiLRC, translatedLRC: nil, isSynced: true
                )
            ],
            fetchErrorsByRef: [neteaseB2.externalRef: OnlineLyricsError.noLyrics]
        )
        let model2 = AutoFetchModel(store: store2, library: FixtureLibrary(["A": [pendingSong]]), fetchService: service2)
        try await configure(model2, playlists: ["A"])
        await model2.refreshNow()
        try require(try await store2.document(forTrackKey: pendingSong.trackRef) == nil, "全部不可用时不应落库")
        guard let pending2 = model2.pendingItems.first(where: { $0.trackKey == pendingSong.trackRef }) else {
            throw CheckError.failed("LRCLIB 无结果后未转入待确认队列")
        }
        try require(
            pending2.topCandidateTitle == nil && pending2.note == "已搜到候选但暂不可用，建议手动搜索确认",
            "全部候选罗马音或不可用时应置空推荐并给出暂不可用说明"
        )
        let audit2 = await model2.repository.auditEntries()
        try require(
            audit2.contains { $0.trackKey == pendingSong.trackRef && $0.action == .pending }
                && audit2.allSatisfy { $0.action != .failed },
            "应记为待确认且不记 .failed"
        )
        try require(try await model2.repository.workItems().isEmpty, "入待确认后应完成待办，避免死循环重试")
        print("PASS H1 回归：候选 A 罗马音 + 候选 B noLyrics 时回退 LRCLIB 落位，LRCLIB 无结果则入待确认而非 .failed")
    }

    @MainActor static func autoFetchFallsBackToLRCLibWhenSingleNeteaseHasNoLyrics(_ root: URL) async throws {
        let song = MusicLibraryTrack(
            persistentID: "FA000094", title: "原创青石小巷", artist: "原创歌手乙", durationMs: 200_000
        )
        let neteaseOnly = OnlineLyricsCandidate(
            source: .netease, songId: 9301, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let lrclibSynced = OnlineLyricsCandidate(
            source: .lrclib, songId: 9302, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创青石小巷留着雨痕\n[00:05.000]屋檐微光点亮归途"
        )
        let store = try makeStore(root, "single-netease-nolyrics-fallback")
        let service = ManualSearchFixture(
            candidates: [neteaseOnly],
            lrclibCandidates: [lrclibSynced],
            fetchErrorsByRef: [neteaseOnly.externalRef: OnlineLyricsError.noLyrics]
        )
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: service)
        try await configure(model, playlists: ["A"])
        await model.refreshNow()

        guard let imported = try await store.document(forTrackKey: song.trackRef) else {
            throw CheckError.failed("单条高置信网易云候选 noLyrics 时未回退 LRCLIB 落位")
        }
        try require(imported.fetchProvider == "lrclib" && imported.isAutoFetched && imported.lines.count == 2,
                    "回退 LRCLIB 落位文档不正确")
        try require(await service.requests.map(\.source) == [.netease, .lrclib], "应先查网易云再回退 LRCLIB")
        try require(model.pendingItems.isEmpty, "落位成功后不应残留待确认项")
        let audit = await model.repository.auditEntries()
        try require(audit.allSatisfy { $0.action != .failed }, "回退成功不应记 .failed")
        print("PASS 单条高置信网易云候选抛 noLyrics 时自动回退 LRCLIB 命中同步词落位")
    }

    @MainActor static func autoFetchRecordsLRCLibFallbackErrorWhenRejectedMovesToPending(_ root: URL) async throws {
        let romajiLRC = """
        [00:01.000]Yoru no kaze ga kokoro ni fukeba
        [00:05.200]Shizuka na yume wo zutto miteiru
        [00:09.600]Ashita no sora wa kitto hareru yo
        """
        let song = MusicLibraryTrack(
            persistentID: "FA000095", title: "原创秋风灯塔", artist: "原创歌手乙", durationMs: 200_000
        )
        let neteaseRomaji = OnlineLyricsCandidate(
            source: .netease, songId: 9401, title: song.title, artists: ["原创歌手乙"], durationMs: 200_000
        )
        let store = try makeStore(root, "lrclib-fallback-network-error")
        let service = ManualSearchFixture(
            candidates: [neteaseRomaji],
            payloadsByRef: [
                neteaseRomaji.externalRef: OnlineLyricsPayload(
                    source: .netease, externalRef: neteaseRomaji.externalRef,
                    originalLRC: romajiLRC, translatedLRC: nil, isSynced: true
                )
            ],
            searchErrorsBySource: [.lrclib: OnlineLyricsError.network("模拟 LRCLIB 连接超时")]
        )
        let model = AutoFetchModel(store: store, library: FixtureLibrary(["A": [song]]), fetchService: service)
        try await configure(model, playlists: ["A"])
        await model.refreshNow()

        try require(try await store.document(forTrackKey: song.trackRef) == nil, "罗马音拦截且回退异常时不应落库")
        guard let pending = model.pendingItems.first(where: { $0.trackKey == song.trackRef }) else {
            throw CheckError.failed("LRCLIB 回退抛网络错误后未转入待确认队列")
        }
        try require(
            pending.topCandidateTitle == nil && pending.note?.contains("罗马音") == true,
            "仅剩确认罗马音候选时应置空推荐并提示罗马音原因"
        )
        let audit = await model.repository.auditEntries()
        try require(audit.allSatisfy { $0.action != .failed }, "已有内容拒绝时 LRCLIB 回退异常不得覆盖为 .failed")
        try require(
            audit.contains {
                $0.trackKey == song.trackRef && $0.action == .pending
                    && $0.detail.contains("回退 LRCLIB 失败")
                    && $0.detail.contains("网络连接失败")
            },
            "待确认审计未附带 LRCLIB 回退失败原因"
        )
        try require(try await model.repository.workItems().isEmpty, "入待确认后应完成待办")
        print("PASS 网易云高置信被拒后 LRCLIB 回退遇网络错误：不记 .failed，入待确认并记录回退失败说明")
    }

    @MainActor static func manualFetchGuardsDuplicateLRCLibSwitchAndSearchDuringFetching() async throws {
        let candidate = OnlineLyricsCandidate(
            source: .lrclib, songId: 9501, title: "原创晴空纸船", artists: ["纸灯乐团"], durationMs: 205_000,
            hasSyncedLyrics: true,
            prefetchedSyncedLyrics: "[00:01.000]原创晴空纸船驶离河岸\n[00:05.000]微风带着轻快旋律"
        )
        let payload = OnlineLyricsPayload(
            source: .lrclib, externalRef: candidate.externalRef,
            originalLRC: "[00:01.000]原创晴空纸船驶离河岸\n[00:05.000]微风带着轻快旋律",
            translatedLRC: nil, isSynced: true
        )
        let service = SuspendableManualGuardFixture(lrclibCandidates: [candidate], payload: payload)
        let model = NeteaseLyricsFetchModel(
            service: service,
            matchQuery: LyricsMatchQuery(title: "原创晴空纸船", artist: "纸灯乐团", durationMs: 205_000),
            target: ImportSessionTarget(trackKey: "music-script:persistent:FA000096", titleHint: "原创晴空纸船")
        )
        var delivered: FetchedLyricsDelivery?
        model.onDelivered = { delivered = $0 }

        // 1) 已在 .lrclib 搜索中重复调用 switchToLRCLibAndSearch() 不发重复请求。
        let firstSwitch = Task { await model.switchToLRCLibAndSearch() }
        try await waitAsync("LRCLIB 搜索已挂起") { await service.hasHeldSearch }
        try require(model.searchScope == .lrclib && model.phase == .searching, "切至 LRCLIB 后应处于搜索态")
        await model.switchToLRCLibAndSearch()
        try require(await service.requests.count == 1, "已在 LRCLIB 搜索中重复点击不应发重复请求")
        try await service.releaseSearch()
        await firstSwitch.value
        guard case let .candidates(ranked) = model.phase, ranked.count == 1 else {
            throw CheckError.failed("放行 LRCLIB 搜索后未进入候选态")
        }

        // 2) .fetching 期间调用 search() 不打断正在进行的取词，也不发新请求。
        let deliverTask = Task { await model.deliver(ranked[0]) }
        try await waitAsync("手动取词已挂起") { await service.hasHeldFetch }
        try require(model.phase == .fetching(candidate), "取词期间应处于 .fetching 状态")
        await model.search()
        try require(model.phase == .fetching(candidate), ".fetching 期间误调用 search() 打断了正在进行的取词")
        try require(await service.requests.count == 1, ".fetching 期间调用 search() 不得发起新搜索请求")
        try await service.releaseFetch()
        await deliverTask.value
        try require(model.phase == .delivered && delivered != nil, "放行取词后应顺利交付")

        // 3) .delivered 之后调用 search() 同样直接忽略。
        await model.search()
        let finalRequestCount = await service.requests.count
        try require(model.phase == .delivered && finalRequestCount == 1, ".delivered 后调用 search() 不应改状态或发请求")
        print("PASS 手动获取防护：LRCLIB 搜索中连点幂等不重发，.fetching/.delivered 期间 search() 不打断取词")
    }

    @MainActor static func main() async {
        do {
            guard let fakeHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
                throw CheckError.failed("缺少临时 HOME 隔离配置")
            }
            try require(NSHomeDirectory() == fakeHome, "HOME 隔离未生效，拒绝运行")
            try require(URLProtocol.registerClass(FixtureURLProtocol.self), "HTTP 拦截器注册失败")
            defer { URLProtocol.unregisterClass(FixtureURLProtocol.self) }
            let root = URL(fileURLWithPath: fakeHome).deletingLastPathComponent().appendingPathComponent("databases")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            UserDefaults.standard.removeObject(forKey: LyricsDatabase.overrideDefaultsKey)
            defer { UserDefaults.standard.removeObject(forKey: LyricsDatabase.overrideDefaultsKey) }
            try await manualWins(root)
            try await failedPlaylistProtects(root)
            try await failedFetchRetries(root)
            try await partialProgressSurvivesRestart(root, interrupt: false)
            try await partialProgressSurvivesRestart(root, interrupt: true)
            try await settingsInvalidate(root, disable: true)
            try await settingsInvalidate(root, disable: false)
            try await storageSwitchStopsOldRun(root)
            try await onlineFetchPrefillsCurrentSong()
            try await resourceDeletionStopsQueuedWork(root)
            try await resourceDeletionFailureRestoresState(root)
            try await importedLyricsRefreshBeforeBatchEnds(root)
            try await manualFetchDefaultsToNeteaseAndLRCLibFallback()
            try await scopeSwitchDuringSearchingDiscardsStaleResults()
            try await emptyTitleScopeSwitchAndFallbackResetState()
            try await autoFetchBlocksRomajiLyricsFromLRCLib(root)
            try await autoFetchPendingFiltersRomajiRecommendation(root)
            try await autoFetchFallsBackToLRCLibWhenNeteaseHighRejected(root)
            try await autoFetchTriesNextHighNeteaseCandidateBeforeLRCLib(root)
            try await autoFetchContinuesPastNoLyricsAndFallsBackOrEnqueuesPending(root)
            try await autoFetchFallsBackToLRCLibWhenSingleNeteaseHasNoLyrics(root)
            try await autoFetchRecordsLRCLibFallbackErrorWhenRejectedMovesToPending(root)
            try await manualFetchGuardsDuplicateLRCLibSwitchAndSearchDuringFetching()
            print("auto-fetch-check：23 项模型集成场景通过；真实 Music/网络未访问。")
        } catch {
            FileHandle.standardError.write(Data("FAIL auto-fetch-check：\(error)\n".utf8))
            exit(1)
        }
    }
}
