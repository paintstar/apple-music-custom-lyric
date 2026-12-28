import AppKit
import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinMusicScript

// 保存位置切换回归（ADR-0008）：经 makeLyricsDatabase 注入驱动真实 AppModel。
// 覆盖：切换立即生效且数据完整搬运 / 偏好持久化并影响下次启动 / 服务全家
// 重建后粘贴导入可用 / 失败原子性（目录不可写时旧库照常工作）/ 恢复默认。
// 全部使用临时目录与原创内容，不访问 Music.app。

private final class CheckSubscription: PlaybackSubscriptionHandle, @unchecked Sendable {
    let cancellation: @Sendable () -> Void
    init(_ cancellation: @escaping @Sendable () -> Void) { self.cancellation = cancellation }
    func cancel() { cancellation() }
}

private final class CheckController: PlaybackController, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PlaybackSnapshot
    private var handlers: [UUID: @Sendable (PlaybackSnapshot) -> Void] = [:]
    init(_ initial: PlaybackSnapshot) { current = initial }
    func snapshot() -> PlaybackSnapshot { lock.withLock { current } }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        let id = UUID()
        lock.withLock { handlers[id] = handler }
        return CheckSubscription { [weak self] in
            _ = self?.lock.withLock { self?.handlers.removeValue(forKey: id) }
        }
    }
    func publish(_ snapshot: PlaybackSnapshot) {
        let callbacks = lock.withLock {
            current = snapshot
            return Array(handlers.values)
        }
        for callback in callbacks { callback(snapshot) }
    }
    func seek(positionMs: Int64) async throws {}
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {}
    func play() async throws {}
    func pause() async throws {}
    func next() async throws {}
    func previous() async throws {}
    func dispose() {}
}

private final class StubMusicExecutor: MusicScriptExecutor, @unchecked Sendable {
    func readSnapshot() -> MusicSnapshotOutcome { .musicNotRunning }
    func play() throws {}
    func pause() throws {}
    func nextTrack() throws {}
    func previousTrack() throws {}
    func seek(toSeconds seconds: Double) throws {}
    func playPersistentID(_ persistentID: String) throws {}
}

private final class CacheCleanupBrowsingController: PlaybackController, MusicLibraryBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private var playlists: [MusicLibraryPlaylist]
    private var cleanupSummary = MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 0)
    private var playlistsAfterCleanup: [MusicLibraryPlaylist]?
    private var playlistReads = 0

    init(playlists: [MusicLibraryPlaylist]) {
        self.playlists = playlists
    }

    var loadPlaylistsCount: Int { lock.withLock { playlistReads } }

    func configureCleanup(
        summary: MusicManagedPlaylistCleanupSummary,
        remainingPlaylists: [MusicLibraryPlaylist]? = nil
    ) {
        lock.withLock {
            cleanupSummary = summary
            playlistsAfterCleanup = remainingPlaylists
        }
    }

    func snapshot() -> PlaybackSnapshot { PlaybackSnapshot() }
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle {
        CheckSubscription {}
    }
    func seek(positionMs: Int64) async throws {}
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws {}
    func play() async throws {}
    func pause() async throws {}
    func next() async throws {}
    func previous() async throws {}
    func dispose() {}

    func prepareMusicInBackground() async throws {}
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] {
        lock.withLock {
            playlistReads += 1
            return playlists
        }
    }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        MusicLibraryTrackPage(tracks: [], totalCount: 0, nextOffset: nil)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {}
    func clearManagedPlaybackPlaylists() async throws -> MusicManagedPlaylistCleanupSummary {
        lock.withLock {
            if let remaining = playlistsAfterCleanup {
                playlists = remaining
            }
            return cleanupSummary
        }
    }
}

@main
private struct DataLocationCheck {

    @MainActor static func runChecks() async throws {
        // 偏好隔离兜底：无论之前环境如何，本进程从零开始、结束不留痕。
        UserDefaults.standard.removeObject(forKey: LyricsDatabase.overrideDefaultsKey)
        defer {
            UserDefaults.standard.removeObject(forKey: LyricsDatabase.overrideDefaultsKey)
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shin-data-location-check-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 初始库 A：带一首歌的歌词。
        let dirA = root.appendingPathComponent("location-a", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        let storeA = try GRDBLyricsStore(path: dirA.appendingPathComponent("lyrics.sqlite").path)
        let documentA = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "晨光落在窗沿"),
            LyricLine(startMs: 10_000, text: "纸船驶过浅湾")
        ])
        let bindingA = SongBinding(persistentID: "ABCDEF01", lyricDocumentId: documentA.id)
        try await storeA.save(document: documentA, binding: bindingA)

        let snapshot = PlaybackSnapshot(
            trackEpoch: 1, title: "原创位置测试", positionMs: 2_000, durationMs: 30_000,
            status: .paused, seq: 1, sessionEpoch: 1, trackRef: bindingA.trackKey
        )
        var makeDatabaseCount = 0
        let model = AppModel(
            isMock: false, controller: CheckController(snapshot), searchService: nil,
            makeLyricsDatabase: {
                makeDatabaseCount += 1
                return LyricsDatabase.Database(
                    store: storeA,
                    locationDescription: "初始数据目录：\(dirA.path)",
                    directory: dirA
                )
            }
        )
        await model.start()
        precondition(model.lyricsPanel != nil && makeDatabaseCount == 1, "启动应完成歌词库初始化")
        precondition(model.lyricsDatabaseDirectory?.path == dirA.path)

        // 1) 切换到空目录 B：数据搬运、立即生效、偏好持久化、服务全家重建。
        let dirB = root.appendingPathComponent("location-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        model.isImportPresented = true
        await model.switchLyricsStorage(to: dirB)
        precondition(model.storageSwitchMessage?.contains("已切换到") == true,
                     "切换应成功：\(model.storageSwitchMessage ?? "?")")
        precondition(model.isImportPresented == false, "切换应关闭进行中的导入窗口")
        precondition(model.lyricsDatabaseDirectory?.path == dirB.path, "应立即改用新目录")
        precondition(model.lyricsStore !== storeA, "应改用新的库连接")
        precondition(model.importFlow != nil && model.lyricsEditor != nil && model.library != nil,
                     "服务全家应重建")
        precondition(model.lyricsDatabaseNote.contains(dirB.path), "位置说明应更新")
        let storeB = try GRDBLyricsStore(path: dirB.appendingPathComponent("lyrics.sqlite").path)
        let restoredAtB = try await storeB.document(forTrackKey: bindingA.trackKey)
        precondition(restoredAtB == documentA, "切换后数据应完整出现在新位置")
        precondition(FileManager.default.fileExists(atPath: dirA.appendingPathComponent("lyrics.sqlite").path),
                     "旧位置文件应保留作安全副本")
        precondition(LyricsDatabase.storedOverrideDirectory()?.path == dirB.path, "偏好应持久化")

        // 2) 新库上继续可用：粘贴导入 → 确认 → 从新位置读回。
        let flowB = model.importFlow
        precondition(flowB != nil)
        let trackKeyB = "music-script:persistent:BEEF0002"
        model.isImportPresented = true
        await flowB?.openSession(target: ImportSessionTarget(
            trackKey: trackKeyB, titleHint: "切换后新导入", artistHint: "测试歌手", durationHintMs: 20_000
        ))
        flowB?.pastedText = "[00:00.00]第一行切换后\n[00:04.00]第二行切换后"
        await flowB?.ingestPastedText()
        guard case .ready = flowB?.phase else {
            preconditionFailure("切换后粘贴导入应可解析：\(flowB?.alertMessage ?? "?")")
        }
        await flowB?.confirm()
        guard case .idle = flowB?.phase, flowB?.alertMessage == nil, !model.isImportPresented else {
            preconditionFailure("切换后应成功完成导入并收起窗口：\(flowB?.alertMessage ?? "?")")
        }
        let bindingAtB = try await storeB.binding(forTrackKey: trackKeyB)
        precondition(bindingAtB != nil, "新导入应写入新位置")

        // 3) 下次启动尊重已保存的自定义目录（真实 makeStore 路径，含假 HOME 隔离）。
        let model2 = AppModel(
            isMock: false, controller: CheckController(snapshot), searchService: nil
        )
        await model2.start()
        precondition(model2.lyricsDatabaseDirectory?.path == dirB.path,
                     "启动应尊重已保存的自定义目录：\(model2.lyricsDatabaseNote)")
        let reopenedAtB = try await model2.lyricsStore?.document(forTrackKey: bindingA.trackKey)
        precondition(reopenedAtB == documentA, "重启路径打开的库应含原数据")
        let defaultLibraryCacheDir = try MusicLibraryCacheLocation.defaultRealDirectory()
        precondition(
            model2.libraryCacheStorage.directory?.path != defaultLibraryCacheDir.path,
            "未传 cacheLocation 的测试 AppModel 必须隔离磁盘缓存，不得触碰默认 LibraryCache"
        )

        // 4) 失败原子性：目标目录不可写时旧库照常工作、偏好不被改写。
        let dirC = root.appendingPathComponent("location-c", isDirectory: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dirC.path)
        await model.switchLyricsStorage(to: dirC)
        precondition(model.storageSwitchMessage?.contains("无法使用所选位置") == true,
                     "不可写目录应给出中文失败说明：\(model.storageSwitchMessage ?? "?")")
        precondition(model.lyricsDatabaseDirectory?.path == dirB.path, "失败后应保持原位置")
        precondition(LyricsDatabase.storedOverrideDirectory()?.path == dirB.path, "失败后偏好不变")
        let readableAfterFailure = try await model.lyricsStore?.document(forTrackKey: bindingA.trackKey)
        precondition(readableAfterFailure == documentA, "失败后原库照常可读")

        // 5) 恢复默认位置：数据搬回默认目录，偏好清除。
        //    保险断言：默认目录必须解析到脚本设定的假 HOME——否则立即失败，
        //    绝不允许检查脚本触碰真实用户目录。
        let expectedFakeHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? "/非假HOME"
        let expectedDefaultDir = URL(fileURLWithPath: expectedFakeHome)
            .appendingPathComponent("Library/Application Support/ShinApple", isDirectory: true)
        let defaultDir = try LyricsDatabase.defaultRealDirectory()
        precondition(
            defaultDir.path == expectedDefaultDir.path,
            "默认目录未解析到假 HOME（实际 \(defaultDir.path)，期望 \(expectedDefaultDir.path)），为保护真实数据直接失败"
        )
        await model.switchLyricsStorage(to: nil)
        precondition(model.storageSwitchMessage?.contains("已切换到") == true,
                     "恢复默认应成功：\(model.storageSwitchMessage ?? "?")")
        precondition(model.lyricsDatabaseDirectory?.path == defaultDir.path, "应回到默认目录")
        precondition(LyricsDatabase.storedOverrideDirectory() == nil, "恢复默认后偏好应清除")
        let defaultStore = try GRDBLyricsStore(path: defaultDir.appendingPathComponent("lyrics.sqlite").path)
        let restoredAtDefault = try await defaultStore.document(forTrackKey: bindingA.trackKey)
        precondition(restoredAtDefault == documentA, "恢复默认后数据应完整")
        let lateImportAtDefault = try await defaultStore.binding(forTrackKey: trackKeyB)
        precondition(lateImportAtDefault != nil, "切换期间新增的数据也应搬到默认位置")

        // 6) 重复切换到当前位置：无操作成功路径。
        await model.switchLyricsStorage(to: nil)
        precondition(model.storageSwitchMessage?.contains("已在当前保存位置") == true,
                     "重复切换到当前位置应提示而非重复搬数据")

        // 7) 目录可写而目标库无法打开，首次存在性检查不足以授权删除目标路径。
        let emptySource = root.appendingPathComponent("empty-source", isDirectory: true)
        try FileManager.default.createDirectory(at: emptySource, withIntermediateDirectories: true)
        let emptyStore = try GRDBLyricsStore(path: emptySource.appendingPathComponent("lyrics.sqlite").path)
        let emptyModel = AppModel(
            isMock: false, controller: CheckController(snapshot), searchService: nil,
            makeLyricsDatabase: {
                LyricsDatabase.Database(store: emptyStore, locationDescription: "空测试库", directory: emptySource)
            }
        )
        await emptyModel.start()
        let brokenLocation = root.appendingPathComponent("broken-location", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenLocation, withIntermediateDirectories: true)
        let link = brokenLocation.appendingPathComponent("lyrics.sqlite")
        let missingTarget = root.appendingPathComponent("missing-directory/lyrics.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missingTarget)
        precondition(!FileManager.default.fileExists(atPath: link.path), "检查应走最初未发现目标库的路径")
        await emptyModel.switchLyricsStorage(to: brokenLocation)
        precondition(emptyModel.storageSwitchMessage?.contains("打开新位置失败") == true, "应报告目标库打开失败")
        let preservedLink = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        precondition(preservedLink == missingTarget.path, "打开失败应保留目标路径")
        precondition(emptyModel.lyricsStore === emptyStore && LyricsDatabase.storedOverrideDirectory() == nil,
                     "打开失败应保留源库和保存位置偏好")

        try await runLibraryCacheChecks(root: root, snapshot: snapshot)

        print("PASS 保存位置切换与真实缓存组件：歌词库切换/磁盘缓存/位置校验/迁移回滚/空目录清空保护/空闲清单清理刷新")
    }

    @MainActor private static func runLibraryCacheChecks(root: URL, snapshot: PlaybackSnapshot) async throws {
        let suiteName = "com.shinapple.library-cache-check.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("无法创建测试隔离 UserDefaults")
        }
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        // A) MusicLibraryDiskCache：紧凑 v2 去重 JSON 读写往返、兼容 v1 旧格式、非法 schemaVersion 返回 nil、relocate 搬迁并清理旧文件
        let cacheDirA = root.appendingPathComponent("disk-cache-a", isDirectory: true)
        let cacheDirB = root.appendingPathComponent("disk-cache-b", isDirectory: true)
        let track = MusicLibraryTrack(
            persistentID: "ABCD1234EF567890",
            title: "磁盘往返曲目",
            artist: "海风合唱",
            album: "缓存原创集",
            durationMs: 195_000,
            isFavorite: true,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let playlist = MusicLibraryPlaylist(id: "PL-CACHE", name: "磁盘缓存歌单")
        let diskSnapshot = MusicLibraryDiskSnapshot(
            schemaVersion: MusicLibraryDiskSnapshot.currentSchemaVersion,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_123),
            playlists: [playlist],
            sources: [
                MusicLibraryDiskSnapshot.sourceKey(for: .library): [track],
                MusicLibraryDiskSnapshot.sourceKey(for: .playlist(id: "PL-CACHE")): [track]
            ]
        )
        let diskCache = MusicLibraryDiskCache(directory: cacheDirA)
        try await diskCache.saveSnapshot(diskSnapshot)
        let fileA = cacheDirA.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        let rawJSON = try String(contentsOf: fileA, encoding: .utf8)
        precondition(rawJSON.contains("2023-11-14T22:15:23Z"), "应以 ISO-8601 格式落盘 updatedAt")
        precondition(!rawJSON.contains("\n"), "library-cache.json 应为紧凑单行 JSON（无多行缩进）")
        precondition(rawJSON.contains("\"tracksByID\"") && rawJSON.contains("\"sourceTrackIDs\""),
                     "library-cache.json 应采用 v2 归一化结构")
        precondition(!rawJSON.contains("\"sources\""), "v2 library-cache.json 不应包含旧顶层 sources 字段")
        precondition(rawJSON.components(separatedBy: track.title).count - 1 == 1,
                     "跨源重复曲目标题应仅序列化一次")
        let loaded = await diskCache.loadSnapshot()
        precondition(loaded == diskSnapshot, "MusicLibraryDiskCache JSON 读写往返应完全一致")

        let legacyV1Dir = root.appendingPathComponent("disk-cache-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyV1Dir, withIntermediateDirectories: true)
        let legacyV1File = legacyV1Dir.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        let legacyV1JSON = """
        {
          "playlists": [
            {
              "id": "PL-CACHE",
              "isFolder": false,
              "isSmart": false,
              "name": "磁盘缓存歌单"
            }
          ],
          "schemaVersion": 1,
          "sources": {
            "library": [
              {
                "album": "缓存原创集",
                "artist": "海风合唱",
                "dateAdded": "2023-11-14T22:13:20Z",
                "durationMs": 195000,
                "isFavorite": true,
                "persistentID": "ABCD1234EF567890",
                "title": "磁盘往返曲目"
              }
            ],
            "playlist:PL-CACHE": [
              {
                "album": "缓存原创集",
                "artist": "海风合唱",
                "dateAdded": "2023-11-14T22:13:20Z",
                "durationMs": 195000,
                "isFavorite": true,
                "persistentID": "ABCD1234EF567890",
                "title": "磁盘往返曲目"
              }
            ]
          },
          "updatedAt": "2023-11-14T22:15:23Z"
        }
        """
        try Data(legacyV1JSON.utf8).write(to: legacyV1File, options: .atomic)
        let legacyV1Cache = MusicLibraryDiskCache(directory: legacyV1Dir)
        let legacyV1Loaded = await legacyV1Cache.loadSnapshot()
        let expectedLegacyV1 = MusicLibraryDiskSnapshot(
            schemaVersion: 1,
            updatedAt: diskSnapshot.updatedAt,
            playlists: diskSnapshot.playlists,
            sources: diskSnapshot.sources
        )
        precondition(legacyV1Loaded == expectedLegacyV1, "手工写入的 v1 旧格式 library-cache.json 应兼容读取")

        let invalidDir = root.appendingPathComponent("disk-cache-invalid", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidDir, withIntermediateDirectories: true)
        let invalidSnapshot = MusicLibraryDiskSnapshot(
            schemaVersion: MusicLibraryDiskSnapshot.currentSchemaVersion + 99,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_123),
            playlists: [],
            sources: [:]
        )
        let invalidEncoder = JSONEncoder()
        invalidEncoder.dateEncodingStrategy = .iso8601
        let invalidFile = invalidDir.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        try invalidEncoder.encode(invalidSnapshot).write(to: invalidFile, options: .atomic)
        let invalidCache = MusicLibraryDiskCache(directory: invalidDir)
        let invalidLoaded = await invalidCache.loadSnapshot()
        precondition(invalidLoaded == nil, "非法 schemaVersion 必须返回 nil")

        try await diskCache.relocate(to: cacheDirB)
        let fileB = cacheDirB.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        let relocatedDir = await diskCache.currentDirectory
        let relocatedSnapshot = await diskCache.loadSnapshot()
        precondition(relocatedDir.path == cacheDirB.standardizedFileURL.path,
                     "relocate 后 currentDirectory 应指向新目录")
        precondition(FileManager.default.fileExists(atPath: fileB.path), "relocate 后新目录应存在缓存文件")
        precondition(!FileManager.default.fileExists(atPath: fileA.path), "relocate 后旧目录缓存文件应被清理")
        precondition(relocatedSnapshot == diskSnapshot, "relocate 后新目录快照应完整可读")

        // B) MusicLibraryCacheLocation：指向文件而非目录或只读目录时返回错误且不静默回退默认目录
        let notADirectory = root.appendingPathComponent("cache-file-not-dir", isDirectory: false)
        try Data("not-a-dir".utf8).write(to: notADirectory)
        MusicLibraryCacheLocation.storeOverride(notADirectory, defaults: testDefaults)
        let fileResolved = MusicLibraryCacheLocation.resolveStartupDirectory(isMock: false, defaults: testDefaults)
        precondition(fileResolved.directory == nil && fileResolved.usesCustomLocation
                     && fileResolved.errorMessage?.contains("不是文件夹") == true,
                     "缓存覆盖路径为文件时必须返回错误且绝不静默回退默认目录：\(fileResolved.errorMessage ?? "nil")")

        let readOnlyDir = root.appendingPathComponent("cache-readonly-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }
        MusicLibraryCacheLocation.storeOverride(readOnlyDir, defaults: testDefaults)
        let roResolved = MusicLibraryCacheLocation.resolveStartupDirectory(isMock: false, defaults: testDefaults)
        precondition(roResolved.directory == nil && roResolved.usesCustomLocation
                     && roResolved.errorMessage?.contains("不可写") == true,
                     "只读缓存目录必须返回错误且绝不静默回退默认目录：\(roResolved.errorMessage ?? "nil")")

        // C) LibraryCacheStorageModel：switchDirectory 迁移与失败回滚
        let storageDir1 = root.appendingPathComponent("storage-dir-1", isDirectory: true)
        let storageDir2 = root.appendingPathComponent("storage-dir-2", isDirectory: true)
        let storageDirRollback = root.appendingPathComponent("storage-dir-rollback", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir1, withIntermediateDirectories: true)
        let storageDiskCache = MusicLibraryDiskCache(directory: storageDir1)
        try await storageDiskCache.saveSnapshot(diskSnapshot)
        let contextsFile1 = storageDir1.appendingPathComponent(MusicLibraryCacheLocation.playbackContextsFileName)
        try Data("[]".utf8).write(to: contextsFile1, options: .atomic)
        let scriptController = MusicScriptPlaybackController(
            executor: StubMusicExecutor(),
            startsSampler: false,
            playbackContextDirectory: storageDir1
        )
        defer { scriptController.dispose() }
        let storageModel = LibraryCacheStorageModel(
            resolved: .init(directory: storageDir1.standardizedFileURL, usesCustomLocation: false, isMock: false, errorMessage: nil),
            diskCache: storageDiskCache,
            controller: scriptController,
            browser: nil,
            defaults: testDefaults
        )
        await storageModel.switchDirectory(to: storageDir2)
        let movedCache2 = storageDir2.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        let movedContexts2 = storageDir2.appendingPathComponent(MusicLibraryCacheLocation.playbackContextsFileName)
        precondition(storageModel.directory?.path == storageDir2.standardizedFileURL.path
                     && storageModel.usesCustomLocation
                     && storageModel.statusMessage?.contains("已切换缓存位置") == true,
                     "switchDirectory 应成功切换并更新状态：\(storageModel.statusMessage ?? "nil")")
        precondition(FileManager.default.fileExists(atPath: movedCache2.path)
                     && FileManager.default.fileExists(atPath: movedContexts2.path),
                     "switchDirectory 应迁移 library-cache.json 与 playback-contexts.json")
        precondition(!FileManager.default.fileExists(atPath: storageDir1.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName).path)
                     && !FileManager.default.fileExists(atPath: contextsFile1.path),
                     "switchDirectory 迁移后应清理原目录缓存文件")

        // 构造回滚场景：目标目录本身可写，但 playback-contexts.json 位置被非空目录占据导致第二步迁移失败
        let blockingDir = storageDirRollback.appendingPathComponent(
            MusicLibraryCacheLocation.playbackContextsFileName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        try Data("block".utf8).write(to: blockingDir.appendingPathComponent("keep"))
        await storageModel.switchDirectory(to: storageDirRollback)
        let rolledBackCache = storageDir2.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        let leftoverRollbackCache = storageDirRollback.appendingPathComponent(MusicLibraryCacheLocation.libraryCacheFileName)
        precondition(storageModel.directory?.path == storageDir2.standardizedFileURL.path
                     && storageModel.statusMessage?.contains("迁移播放清单索引失败") == true,
                     "playback-contexts.json 迁移失败时应回滚并保留原目录：\(storageModel.statusMessage ?? "nil")")
        precondition(FileManager.default.fileExists(atPath: rolledBackCache.path)
                     && !FileManager.default.fileExists(atPath: leftoverRollbackCache.path),
                     "回滚后 library-cache.json 应回到原目录且目标目录无残留")
        let rolledBackDir = await storageDiskCache.currentDirectory
        let rolledBackSnapshot = await storageDiskCache.loadSnapshot()
        precondition(rolledBackDir.path == storageDir2.standardizedFileURL.path
                     && rolledBackSnapshot == diskSnapshot,
                     "回滚后 diskCache 应继续可读原快照")

        // D) directory == nil 时 clearLocalCache 不覆盖目录不可用错误消息
        let unavailableMessage = "资料库与播放缓存目录不可用：测试目录损坏"
        let brokenStorage = LibraryCacheStorageModel(
            resolved: .init(directory: nil, usesCustomLocation: true, isMock: false, errorMessage: unavailableMessage),
            diskCache: nil,
            controller: CheckController(snapshot),
            browser: nil,
            defaults: testDefaults
        )
        await brokenStorage.clearLocalCache()
        precondition(brokenStorage.statusMessage == unavailableMessage,
                     "directory == nil 时调用 clearLocalCache 不得覆盖不可用错误提示：\(brokenStorage.statusMessage ?? "nil")")

        // E) 侧栏自动隐藏托管临时清单（保留非托管同名用户歌单），且 clearIdleManagedPlaylists 清理后触发歌单刷新
        let keptPlaylist = MusicLibraryPlaylist(id: "PL-USER", name: "用户普通歌单")
        let sameNameUserPlaylist = MusicLibraryPlaylist(
            id: "PL-USER-SAMENAME",
            name: "ShinApple · 当前播放",
            isManaged: false
        )
        let managedPlaylist = MusicLibraryPlaylist(
            id: "PL-MANAGED",
            name: "ShinApple · 当前播放",
            isManaged: true
        )
        let cleanupController = CacheCleanupBrowsingController(
            playlists: [keptPlaylist, sameNameUserPlaylist, managedPlaylist]
        )
        let cleanupBrowser = MusicLibraryBrowserModel(service: cleanupController)
        defer { cleanupBrowser.cancelForTermination() }
        cleanupBrowser.startIfNeeded()
        for _ in 0..<100 where cleanupBrowser.isLoading || cleanupController.loadPlaylistsCount < 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(cleanupController.loadPlaylistsCount == 1
                     && cleanupBrowser.playlists.map(\.id) == ["PL-USER", "PL-USER-SAMENAME"],
                     "应自动隐藏托管清单并保留非托管用户歌单（含同名普通歌单）：\(cleanupBrowser.playlists.map(\.id))")
        let cleanupStorage = LibraryCacheStorageModel(
            resolved: .init(directory: storageDir2.standardizedFileURL, usesCustomLocation: true, isMock: false, errorMessage: nil),
            diskCache: nil,
            controller: cleanupController,
            browser: cleanupBrowser,
            defaults: testDefaults
        )
        cleanupController.configureCleanup(
            summary: MusicManagedPlaylistCleanupSummary(removedCount: 0, skippedPlayingCount: 1)
        )
        await cleanupStorage.clearIdleManagedPlaylists()
        precondition(cleanupStorage.managedPlaylistCleanupMessage?.contains("正在播放") == true
                     && cleanupController.loadPlaylistsCount == 1,
                     "未删除任何清单时不应冗余刷新歌单")

        cleanupController.configureCleanup(
            summary: MusicManagedPlaylistCleanupSummary(removedCount: 1, skippedPlayingCount: 0),
            remainingPlaylists: [keptPlaylist, sameNameUserPlaylist]
        )
        await cleanupStorage.clearIdleManagedPlaylists()
        await cleanupBrowser.playlistTask?.value
        precondition(cleanupStorage.managedPlaylistCleanupMessage?.contains("已清理 1 个空闲缓存播放清单") == true,
                     "清理消息应准确反映已清理数量：\(cleanupStorage.managedPlaylistCleanupMessage ?? "nil")")
        precondition(cleanupController.loadPlaylistsCount == 2
                     && cleanupBrowser.playlists.map(\.id) == ["PL-USER", "PL-USER-SAMENAME"],
                     "清理出空闲托管清单后应立即触发 browser.refreshPlaylists() 刷新侧栏")

        // 若当前恰好停留在托管清单页，同步歌单目录识别到 isManaged 后自动切回 .recent
        cleanupBrowser.select(.playlist("PL-MANAGED"))
        cleanupBrowser.applyPlaylists(
            [keptPlaylist, sameNameUserPlaylist, managedPlaylist],
            sequence: cleanupBrowser.playlistSequence
        )
        precondition(cleanupBrowser.destination == .recent,
                     "同步识别当前页为托管临时清单时应自动切回 .recent")
    }

    static func main() {
        let app = NSApplication.shared
        Task { @MainActor in
            do {
                try await runChecks()
                fflush(nil)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }
}
