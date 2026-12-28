import Foundation

/// 清理应用托管播放列表后的统计摘要。
public struct MusicManagedPlaylistCleanupSummary: Equatable, Sendable {
    public let removedCount: Int
    public let skippedPlayingCount: Int

    public init(removedCount: Int, skippedPlayingCount: Int) {
        self.removedCount = removedCount
        self.skippedPlayingCount = skippedPlayingCount
    }
}

/// 资料库本地磁盘缓存快照；仅保存歌单与曲目元数据，不含音频数据。
public struct MusicLibraryDiskSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public static let supportedSchemaVersions: Set<Int> = [1, 2]

    public var schemaVersion: Int
    public var updatedAt: Date
    public var playlists: [MusicLibraryPlaylist]
    public var sources: [String: [MusicLibraryTrack]]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        updatedAt: Date = Date(),
        playlists: [MusicLibraryPlaylist] = [],
        sources: [String: [MusicLibraryTrack]] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.playlists = playlists
        self.sources = sources
    }

    /// 检查指定版本号是否在当前支持的缓存格式范围内。
    public static func supportsSchemaVersion(_ version: Int) -> Bool {
        supportedSchemaVersions.contains(version)
    }

    /// 当前快照版本号是否在支持读取的兼容范围内。
    public var isSupportedSchemaVersion: Bool {
        Self.supportsSchemaVersion(schemaVersion)
    }

    /// 将资料库来源映射为稳定的持久化字典键。
    public static func sourceKey(for source: MusicLibrarySource) -> String {
        switch source {
        case .library:
            return "library"
        case .playlist(let id):
            return "playlist:\(id)"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case updatedAt
        case playlists
        case sources
        case tracksByID
        case sourceTrackIDs
        case sourceTrackOverrides
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let playlists = try container.decode([MusicLibraryPlaylist].self, forKey: .playlists)

        let decodedSources: [String: [MusicLibraryTrack]]
        if schemaVersion == 1 {
            decodedSources = try container.decode([String: [MusicLibraryTrack]].self, forKey: .sources)
        } else if container.contains(.tracksByID) || container.contains(.sourceTrackIDs) {
            let tracksByID = try container.decode([String: MusicLibraryTrack].self, forKey: .tracksByID)
            let sourceTrackIDs = try container.decode([String: [String]].self, forKey: .sourceTrackIDs)
            let sourceTrackOverrides = try container.decodeIfPresent(
                [String: [String: MusicLibraryTrack]].self,
                forKey: .sourceTrackOverrides
            ) ?? [:]
            decodedSources = try Self.reconstructSources(
                tracksByID: tracksByID,
                sourceTrackIDs: sourceTrackIDs,
                sourceTrackOverrides: sourceTrackOverrides,
                codingPath: container.codingPath
            )
        } else if schemaVersion != Self.currentSchemaVersion, container.contains(.sources) {
            decodedSources = try container.decode([String: [MusicLibraryTrack]].self, forKey: .sources)
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.tracksByID,
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "v\(schemaVersion) 资料库缓存快照缺少 tracksByID 与 sourceTrackIDs"
                )
            )
        }

        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.playlists = playlists
        self.sources = decodedSources
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(playlists, forKey: .playlists)

        if schemaVersion == 1 {
            try container.encode(sources, forKey: .sources)
            return
        }

        let normalized = Self.normalizeSources(sources)
        try container.encode(normalized.tracksByID, forKey: .tracksByID)
        try container.encode(normalized.sourceTrackIDs, forKey: .sourceTrackIDs)
        if !normalized.sourceTrackOverrides.isEmpty {
            try container.encode(normalized.sourceTrackOverrides, forKey: .sourceTrackOverrides)
        }
    }

    private struct NormalizedSources {
        let tracksByID: [String: MusicLibraryTrack]
        let sourceTrackIDs: [String: [String]]
        let sourceTrackOverrides: [String: [String: MusicLibraryTrack]]
    }

    private static func normalizeSources(_ sources: [String: [MusicLibraryTrack]]) -> NormalizedSources {
        let libraryKey = sourceKey(for: .library)
        var orderedSourceKeys: [String] = []
        orderedSourceKeys.reserveCapacity(sources.count)
        if sources[libraryKey] != nil {
            orderedSourceKeys.append(libraryKey)
        }
        orderedSourceKeys.append(contentsOf: sources.keys.filter { $0 != libraryKey }.sorted())

        var tracksByID: [String: MusicLibraryTrack] = [:]
        for key in orderedSourceKeys {
            guard let tracks = sources[key] else { continue }
            for track in tracks where tracksByID[track.persistentID] == nil {
                tracksByID[track.persistentID] = track
            }
        }

        var sourceTrackIDs: [String: [String]] = [:]
        sourceTrackIDs.reserveCapacity(sources.count)
        var sourceTrackOverrides: [String: [String: MusicLibraryTrack]] = [:]
        for key in orderedSourceKeys {
            guard let tracks = sources[key] else { continue }
            sourceTrackIDs[key] = tracks.map(\.persistentID)
            var overrides: [String: MusicLibraryTrack] = [:]
            for track in tracks where tracksByID[track.persistentID] != track {
                overrides[track.persistentID] = track
            }
            if !overrides.isEmpty {
                sourceTrackOverrides[key] = overrides
            }
        }

        return NormalizedSources(
            tracksByID: tracksByID,
            sourceTrackIDs: sourceTrackIDs,
            sourceTrackOverrides: sourceTrackOverrides
        )
    }

    private static func reconstructSources(
        tracksByID: [String: MusicLibraryTrack],
        sourceTrackIDs: [String: [String]],
        sourceTrackOverrides: [String: [String: MusicLibraryTrack]],
        codingPath: [CodingKey]
    ) throws -> [String: [MusicLibraryTrack]] {
        var reconstructed: [String: [MusicLibraryTrack]] = [:]
        reconstructed.reserveCapacity(sourceTrackIDs.count)
        for (sourceKey, trackIDs) in sourceTrackIDs {
            let overrides = sourceTrackOverrides[sourceKey]
            var tracks: [MusicLibraryTrack] = []
            tracks.reserveCapacity(trackIDs.count)
            for trackID in trackIDs {
                if let overrideTrack = overrides?[trackID] {
                    tracks.append(overrideTrack)
                } else if let canonicalTrack = tracksByID[trackID] {
                    tracks.append(canonicalTrack)
                } else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: codingPath + [CodingKeys.sourceTrackIDs],
                            debugDescription: "来源 \(sourceKey) 引用了缺失的曲目 ID：\(trackID)"
                        )
                    )
                }
            }
            reconstructed[sourceKey] = tracks
        }
        return reconstructed
    }
}

/// 资料库磁盘缓存持久化协议；具体文件读写与路径管理由上层服务实现。
public protocol MusicLibraryDiskCaching: Sendable {
    func loadSnapshot() async -> MusicLibraryDiskSnapshot?
    func saveSnapshot(_ snapshot: MusicLibraryDiskSnapshot) async throws
    func clearSnapshot() async throws
}
