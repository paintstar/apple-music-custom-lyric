import CoreServices
import Foundation
import Testing
import ShinAppleKit
@testable import ShinMusicScript

struct IncrementalTrackMetadataTests {
    @Test("trackMetadata 模板使用 missing value 初始化、拒绝非法与空输入，并通过本机 Music 词典编译")
    func trackMetadataTemplateCompilesAndValidates() async throws {
        let libraryScript = try MusicLibraryScriptSources.trackMetadata(
            persistentIDs: [Fixtures.pidA, Fixtures.pidB],
            in: .library
        )
        #expect(libraryScript.contains("library playlist 1"))
        #expect(libraryScript.contains("set tArtist to missing value"))
        #expect(libraryScript.contains("set tAlbumArtist to missing value"))
        #expect(libraryScript.contains("set tDateAdded to missing value"))
        #expect(!libraryScript.contains("set tArtist to \"\""))
        try await MusicScriptTestExecution.compile(libraryScript)

        let playlistScript = try MusicLibraryScriptSources.trackMetadata(
            persistentIDs: [Fixtures.pidA],
            in: .playlist(id: Fixtures.pidB)
        )
        #expect(playlistScript.contains("user playlists whose persistent ID is \"\(Fixtures.pidB)\""))
        try await MusicScriptTestExecution.compile(playlistScript)

        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLibraryScriptSources.trackMetadata(persistentIDs: [], in: .library)
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLibraryScriptSources.trackMetadata(
                persistentIDs: ["\" & do shell script \"example"],
                in: .library
            )
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLibraryScriptSources.trackMetadata(
                persistentIDs: [Fixtures.pidA],
                in: .playlist(id: "not-hex-id")
            )
        }
    }

    @Test("trackRows 严格解析 8 字段行，保留特殊字符与 nil 缺失语义，拒绝损坏结构")
    func trackRowsParserHandlesValidMissingAndMalformedData() throws {
        let addedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let missingValue = NSAppleEventDescriptor(typeCode: 0x6D73_6E67)

        let row1 = Self.aeList([
            NSAppleEventDescriptor(string: Fixtures.pidA),
            NSAppleEventDescriptor(string: "原创|晴空\n\"回响\""),
            NSAppleEventDescriptor(string: "虚构歌者"),
            NSAppleEventDescriptor(string: "虚构合集"),
            NSAppleEventDescriptor(string: "远方"),
            NSAppleEventDescriptor(double: 185.6789),
            NSAppleEventDescriptor(boolean: true),
            NSAppleEventDescriptor(date: addedDate)
        ])
        let row2 = Self.aeList([
            NSAppleEventDescriptor(string: Fixtures.pidB),
            missingValue,
            missingValue,
            .null(),
            missingValue,
            NSAppleEventDescriptor(double: .greatestFiniteMagnitude),
            missingValue,
            missingValue
        ])

        let parsed = try MusicLibraryDescriptorParser.trackRows(Self.aeList([row1, row2]))
        #expect(parsed.count == 2)
        #expect(parsed[0] == MusicLibraryTrack(
            persistentID: Fixtures.pidA,
            title: "原创|晴空\n\"回响\"",
            artist: "虚构歌者",
            albumArtist: "虚构合集",
            album: "远方",
            durationMs: 185_679,
            isFavorite: true,
            dateAdded: addedDate
        ))
        #expect(parsed[1] == MusicLibraryTrack(
            persistentID: Fixtures.pidB,
            title: "",
            artist: nil,
            albumArtist: nil,
            album: nil,
            durationMs: nil,
            isFavorite: nil,
            dateAdded: nil
        ))

        // 空结果列表返回空数组
        #expect(try MusicLibraryDescriptorParser.trackRows(Self.aeList([])).isEmpty)

        // 缺少字段或非法 persistent ID 必须拒绝
        let shortRow = Self.aeList([NSAppleEventDescriptor(string: Fixtures.pidA)])
        #expect(throws: MusicLibraryError.contentsChanged) {
            try MusicLibraryDescriptorParser.trackRows(Self.aeList([shortRow]))
        }
        let invalidIDRow = Self.aeList([
            NSAppleEventDescriptor(string: "not-a-valid-id"),
            NSAppleEventDescriptor(string: "标题"),
            missingValue, missingValue, missingValue, missingValue, missingValue, missingValue
        ])
        #expect(throws: MusicLibraryError.contentsChanged) {
            try MusicLibraryDescriptorParser.trackRows(Self.aeList([invalidIDRow]))
        }
    }

    @Test("MusicLibraryCache 与控制器转发增量 ID/元数据查询，支持去重、跳过缺失与错误映射")
    func cacheAndControllerIncrementalMetadataForwarding() async throws {
        let reader = IncrementalMetadataReaderFixture()
        let controller = MusicScriptPlaybackController(
            executor: FakeMusicScriptExecutor(),
            playbackContext: MusicPlaybackContext(),
            libraryReader: reader
        )
        defer { controller.dispose() }

        let allIDs = try await controller.loadTrackPersistentIDs(in: .library)
        #expect(allIDs == MockMusicLibrary.tracks.map(\.persistentID))

        // 空列表直接返回空数组，不调用读取器。
        let empty = try await controller.loadTracks(byPersistentIDs: [], in: .library)
        #expect(empty.isEmpty && reader.readCalls == 0)

        // 传入乱序、重复及不存在 ID：保持输入去重顺序并静默跳过不存在 ID（走默认协议实现）。
        let t2 = MockMusicLibrary.tracks[2]
        let t0 = MockMusicLibrary.tracks[0]
        let missingID = "FFFFFFFFFFFFFFFF"
        let fetched = try await controller.loadTracks(
            byPersistentIDs: [t2.persistentID, missingID, t0.persistentID, t2.persistentID],
            in: .playlist(id: Fixtures.pidB)
        )
        #expect(fetched == [t2, t0])
        #expect(reader.readCalls == 1)

        // 非法 ID 拒绝
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.loadTracks(byPersistentIDs: ["invalid"], in: .library)
        }
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.loadTracks(byPersistentIDs: [t0.persistentID], in: .playlist(id: "invalid"))
        }

        // 脚本错误经 MusicScriptMapping 正确映射为 PlaybackError
        reader.nextError = MusicScriptFailure.musicNotRunning
        await #expect(throws: PlaybackError.musicNotRunning) {
            try await controller.loadTrackPersistentIDs(in: .library)
        }
        reader.nextError = MusicScriptFailure.permissionDenied
        await #expect(throws: PlaybackError.unauthorized) {
            try await controller.loadTracks(byPersistentIDs: [t0.persistentID], in: .library)
        }
    }

    private static func aeList(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
        let descriptor = NSAppleEventDescriptor(listDescriptor: ())
        for (index, item) in items.enumerated() {
            descriptor.insert(item, at: index + 1)
        }
        return descriptor
    }
}

private final class IncrementalMetadataReaderFixture: MusicLibraryScriptReading, @unchecked Sendable {
    private let lock = NSLock()
    private var readTrackCalls = 0
    private var failure: (any Error)?

    var readCalls: Int { lock.withLock { readTrackCalls } }
    var nextError: (any Error)? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }

    func readPlaylists(cancellation: MusicLibraryCancellation) throws -> [MusicLibraryPlaylist] {
        MockMusicLibrary.playlists
    }

    func readTrackPersistentIDs(in source: MusicLibrarySource, cancellation: MusicLibraryCancellation) throws -> [String] {
        try cancellation.check()
        if let err = lock.withLock({ () -> (any Error)? in
            let current = failure; failure = nil; return current
        }) {
            throw err
        }
        return MockMusicLibrary.tracks.map(\.persistentID)
    }

    func readTracks(in source: MusicLibrarySource, cancellation: MusicLibraryCancellation) throws -> [MusicLibraryTrack] {
        try cancellation.check()
        if let err = lock.withLock({ () -> (any Error)? in
            let current = failure; failure = nil; return current
        }) {
            throw err
        }
        lock.withLock { readTrackCalls += 1 }
        return MockMusicLibrary.tracks
    }
}
