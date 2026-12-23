import Foundation
import os

/// 托管播放上下文索引持久化存储：支持透明 JSON 文件后端（含旧 UserDefaults 一次性迁移）及测试用 UserDefaults 后端。
public final class MusicPlaybackContextStore: @unchecked Sendable {
    public static let contextsFileName = "playback-contexts.json"
    static let storageKey = "ShinApple.musicPlaybackContexts"

    private enum Backend: @unchecked Sendable {
        case userDefaults(UserDefaults)
        case file(url: URL, legacyDefaults: UserDefaults?)
    }

    private struct State: Sendable {
        var backend: Backend
        var ownedNames: [String: String]
    }

    private let state: OSAllocatedUnfairLock<State>

    init(defaults: UserDefaults = .standard) {
        let initialRecords = Self.decodeRecords(from: defaults) ?? []
        self.state = OSAllocatedUnfairLock(initialState: State(
            backend: .userDefaults(defaults),
            ownedNames: Self.playlistNames(from: initialRecords)
        ))
    }

    init(fileURL: URL, legacyDefaults: UserDefaults? = .standard) {
        let normalizedURL = fileURL.standardizedFileURL
        let initialRecords = Self.peekRecords(at: normalizedURL, legacyDefaults: legacyDefaults)
        self.state = OSAllocatedUnfairLock(initialState: State(
            backend: .file(url: normalizedURL, legacyDefaults: legacyDefaults),
            ownedNames: Self.playlistNames(from: initialRecords)
        ))
    }

    convenience init(directory: URL, legacyDefaults: UserDefaults? = .standard) {
        let fileURL = directory.appendingPathComponent(Self.contextsFileName, isDirectory: false)
        self.init(fileURL: fileURL, legacyDefaults: legacyDefaults)
    }

    /// 线程安全的本机托管歌单名称快照，供资料库歌单列表收起唯一后缀名。
    func ownedPlaylistNames() -> [String: String] {
        state.withLock { $0.ownedNames }
    }

    func load() -> [MusicPlaybackContextOwnership] {
        let backend = state.withLock { $0.backend }
        let records: [MusicPlaybackContextOwnership]
        switch backend {
        case let .userDefaults(defaults):
            records = Self.decodeRecords(from: defaults) ?? []
        case let .file(fileURL, legacyDefaults):
            if FileManager.default.fileExists(atPath: fileURL.path) {
                records = Self.decodeRecords(from: fileURL) ?? []
            } else if let legacyDefaults, let migrated = Self.decodeRecords(from: legacyDefaults) {
                if (try? Self.writeAtomically(migrated, to: fileURL)) != nil {
                    legacyDefaults.removeObject(forKey: Self.storageKey)
                }
                records = migrated
            } else {
                records = []
            }
        }
        let names = Self.playlistNames(from: records)
        state.withLock { $0.ownedNames = names }
        return records
    }

    func save(_ records: [MusicPlaybackContextOwnership]) {
        let backend = state.withLock { $0.backend }
        switch backend {
        case let .userDefaults(defaults):
            if let data = try? JSONEncoder().encode(records) {
                defaults.set(data, forKey: Self.storageKey)
            }
        case let .file(fileURL, _):
            try? Self.writeAtomically(records, to: fileURL)
        }
        let names = Self.playlistNames(from: records)
        state.withLock { $0.ownedNames = names }
    }

    @discardableResult
    func relocate(
        to newFileURL: URL,
        records: [MusicPlaybackContextOwnership]
    ) throws -> [MusicPlaybackContextOwnership] {
        let targetURL = newFileURL.standardizedFileURL
        let currentBackend = state.withLock { $0.backend }
        let isDifferentTarget: Bool
        switch currentBackend {
        case let .file(url, _):
            isDifferentTarget = url.standardizedFileURL != targetURL
        case .userDefaults:
            isDifferentTarget = true
        }
        let merged: [MusicPlaybackContextOwnership]
        if isDifferentTarget,
           FileManager.default.fileExists(atPath: targetURL.path),
           let existing = Self.decodeRecords(from: targetURL) {
            merged = Self.mergeRecords(existing: existing, incoming: records)
        } else {
            merged = records
        }
        try Self.writeAtomically(merged, to: targetURL)
        let names = Self.playlistNames(from: merged)
        let previousBackend: Backend = state.withLock { current in
            let old = current.backend
            current.backend = .file(url: targetURL, legacyDefaults: nil)
            current.ownedNames = names
            return old
        }
        switch previousBackend {
        case let .file(previousURL, _):
            if previousURL.standardizedFileURL != targetURL,
               FileManager.default.fileExists(atPath: previousURL.path) {
                try? FileManager.default.removeItem(at: previousURL)
            }
        case let .userDefaults(defaults):
            defaults.removeObject(forKey: Self.storageKey)
        }
        return merged
    }

    static func ownedPlaylistNames(defaults: UserDefaults = .standard) -> [String: String] {
        playlistNames(from: decodeRecords(from: defaults) ?? [])
    }

    static func playlistNames(from records: [MusicPlaybackContextOwnership]) -> [String: String] {
        records.reduce(into: [:]) { names, ownership in
            names[ownership.playlistID] = MusicPlaybackContextScripts.expectedName(for: ownership)
        }
    }

    private static func peekRecords(
        at fileURL: URL,
        legacyDefaults: UserDefaults?
    ) -> [MusicPlaybackContextOwnership] {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return decodeRecords(from: fileURL) ?? []
        }
        if let legacyDefaults, let legacy = decodeRecords(from: legacyDefaults) {
            return legacy
        }
        return []
    }

    private static func decodeRecords(from defaults: UserDefaults) -> [MusicPlaybackContextOwnership]? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode([MusicPlaybackContextOwnership].self, from: data)
    }

    private static func decodeRecords(from fileURL: URL) -> [MusicPlaybackContextOwnership]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode([MusicPlaybackContextOwnership].self, from: data)
    }

    private struct RecordKey: Hashable {
        let playlistID: String
        let token: UUID
    }

    private static func mergeRecords(
        existing: [MusicPlaybackContextOwnership],
        incoming: [MusicPlaybackContextOwnership]
    ) -> [MusicPlaybackContextOwnership] {
        let incomingKeys = Set(incoming.map { RecordKey(playlistID: $0.playlistID, token: $0.token) })
        var merged: [MusicPlaybackContextOwnership] = []
        var seenExisting = Set<RecordKey>()
        for record in existing {
            let key = RecordKey(playlistID: record.playlistID, token: record.token)
            if !incomingKeys.contains(key), seenExisting.insert(key).inserted {
                merged.append(record)
            }
        }
        var seenIncoming = Set<RecordKey>()
        var deduplicatedIncoming: [MusicPlaybackContextOwnership] = []
        for record in incoming.reversed() {
            let key = RecordKey(playlistID: record.playlistID, token: record.token)
            if seenIncoming.insert(key).inserted {
                deduplicatedIncoming.append(record)
            }
        }
        merged.append(contentsOf: deduplicatedIncoming.reversed())
        return merged
    }

    private static func writeAtomically(_ records: [MusicPlaybackContextOwnership], to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records)
        try data.write(to: fileURL, options: .atomic)
    }
}
