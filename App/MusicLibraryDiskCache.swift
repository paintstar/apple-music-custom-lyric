import Foundation
import ShinAppleKit

/// 资料库本地磁盘快照存储：以按曲目去重归一化的紧凑 JSON 落盘至 `library-cache.json`，仅保存歌单与曲目元数据。
actor MusicLibraryDiskCache: MusicLibraryDiskCaching {
    private var directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    var currentDirectory: URL {
        directory
    }

    private var snapshotFileURL: URL {
        directory.appendingPathComponent(
            MusicLibraryCacheLocation.libraryCacheFileName,
            isDirectory: false
        )
    }

    func loadSnapshot() async -> MusicLibraryDiskSnapshot? {
        let fileURL = snapshotFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(MusicLibraryDiskSnapshot.self, from: data),
              MusicLibraryDiskSnapshot.supportedSchemaVersions.contains(snapshot.schemaVersion) else {
            return nil
        }
        return snapshot
    }

    func saveSnapshot(_ snapshot: MusicLibraryDiskSnapshot) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        try data.write(to: snapshotFileURL, options: .atomic)
    }

    func clearSnapshot() async throws {
        let fileURL = snapshotFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    func relocate(to newDirectory: URL) async throws {
        let targetDirectory = newDirectory.standardizedFileURL
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let oldFileURL = snapshotFileURL
        let newFileURL = targetDirectory.appendingPathComponent(
            MusicLibraryCacheLocation.libraryCacheFileName,
            isDirectory: false
        )
        if oldFileURL != newFileURL, FileManager.default.fileExists(atPath: oldFileURL.path) {
            let data = try Data(contentsOf: oldFileURL)
            try data.write(to: newFileURL, options: .atomic)
            try? FileManager.default.removeItem(at: oldFileURL)
        }
        directory = targetDirectory
    }
}
