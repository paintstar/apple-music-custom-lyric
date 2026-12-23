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
    public static let currentSchemaVersion = 1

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

    /// 将资料库来源映射为稳定的持久化字典键。
    public static func sourceKey(for source: MusicLibrarySource) -> String {
        switch source {
        case .library:
            return "library"
        case .playlist(let id):
            return "playlist:\(id)"
        }
    }
}

/// 资料库磁盘缓存持久化协议；具体文件读写与路径管理由上层服务实现。
public protocol MusicLibraryDiskCaching: Sendable {
    func loadSnapshot() async -> MusicLibraryDiskSnapshot?
    func saveSnapshot(_ snapshot: MusicLibraryDiskSnapshot) async throws
    func clearSnapshot() async throws
}
