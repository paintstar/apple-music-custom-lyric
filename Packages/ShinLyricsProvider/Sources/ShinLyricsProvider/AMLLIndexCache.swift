import Foundation

// AMLL TTML DB 本地磁盘索引缓存（纯文件持久化，不含任何网络或 URLSession 原语）。
// 仅当调用方显式注入 `cacheDirectory` 时落盘（如 ~/Library/Caches/<bundle-id>/amll-ttml-db/）；
// 测试与 Mock 传入 `nil` 时完全零落盘。所有写入采用 `.atomic` 并严格校验 10 MiB 上限。

/// 索引磁盘缓存元数据（持久化为 `index-meta.json`）。
public struct AMLLIndexCacheMetadata: Codable, Equatable, Sendable {
    public let etag: String?
    public let updatedAt: Date
    public let entryCount: Int

    public init(etag: String?, updatedAt: Date, entryCount: Int) {
        self.etag = etag
        self.updatedAt = updatedAt
        self.entryCount = entryCount
    }
}

/// 从磁盘缓存读取到的索引原文与元数据快照。
public struct AMLLCachedIndexSnapshot: Equatable, Sendable {
    public let rawData: Data
    public let metadata: AMLLIndexCacheMetadata

    public init(rawData: Data, metadata: AMLLIndexCacheMetadata) {
        self.rawData = rawData
        self.metadata = metadata
    }
}

/// AMLL 索引磁盘缓存错误。
public enum AMLLIndexCacheError: Error, Equatable, Sendable {
    /// 索引文件（写入前或读取前）超出 10 MiB 体积上限。
    case indexTooLarge(limitBytes: Int, actualBytes: Int)
    /// 文件读写失败。
    case ioFailed(String)
}

/// AMLL 索引磁盘缓存 actor：串行化读写，支持原子写盘与严格体积上限校验。
public actor AMLLIndexCache {

    /// 索引文件读写体积硬上限：10 MiB。
    public static let maxIndexBytes = 10 * 1024 * 1024
    /// 元数据 JSON 文件最大读取体积：64 KiB。
    private static let maxMetadataBytes = 64 * 1024

    public static let indexFilename = "raw-lyrics-index.jsonl"
    public static let metadataFilename = "index-meta.json"

    public let cacheDirectory: URL?

    public init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
    }

    /// 读取本地缓存的索引字节与元数据；无缓存目录或文件不存在时返回 nil。
    /// 读取前先校验磁盘文件大小不超过 `maxIndexBytes`（10 MiB）。
    public func load() throws -> AMLLCachedIndexSnapshot? {
        guard let directory = cacheDirectory else { return nil }
        let indexURL = directory.appendingPathComponent(Self.indexFilename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return nil
        }

        let resourceValues: URLResourceValues
        do {
            resourceValues = try indexURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            throw AMLLIndexCacheError.ioFailed(error.localizedDescription)
        }
        if let fileSize = resourceValues.fileSize, fileSize > Self.maxIndexBytes {
            throw AMLLIndexCacheError.indexTooLarge(limitBytes: Self.maxIndexBytes, actualBytes: fileSize)
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: indexURL, options: [.mappedIfSafe])
        } catch {
            throw AMLLIndexCacheError.ioFailed(error.localizedDescription)
        }
        guard rawData.count <= Self.maxIndexBytes else {
            throw AMLLIndexCacheError.indexTooLarge(limitBytes: Self.maxIndexBytes, actualBytes: rawData.count)
        }

        let fallbackDate = resourceValues.contentModificationDate ?? Date()
        let metadata = (try? loadMetadata(in: directory))
            ?? AMLLIndexCacheMetadata(etag: nil, updatedAt: fallbackDate, entryCount: 0)
        return AMLLCachedIndexSnapshot(rawData: rawData, metadata: metadata)
    }

    /// 仅读取磁盘元数据（不加载完整索引正文），用于 UI 快速查询状态。
    public func loadMetadataOnly() -> AMLLIndexCacheMetadata? {
        guard let directory = cacheDirectory else { return nil }
        let indexURL = directory.appendingPathComponent(Self.indexFilename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return nil }
        return try? loadMetadata(in: directory)
    }

    /// 原子持久化索引文本与状态元数据；写入前强制校验 `rawData.count <= maxIndexBytes`。
    /// 若 `cacheDirectory == nil`，校验体积后直接返回（零落盘）。
    public func save(
        rawData: Data,
        etag: String?,
        updatedAt: Date,
        entryCount: Int
    ) throws {
        guard rawData.count <= Self.maxIndexBytes else {
            throw AMLLIndexCacheError.indexTooLarge(limitBytes: Self.maxIndexBytes, actualBytes: rawData.count)
        }
        guard let directory = cacheDirectory else { return }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let indexURL = directory.appendingPathComponent(Self.indexFilename, isDirectory: false)
            try rawData.write(to: indexURL, options: .atomic)
            try writeMetadata(
                AMLLIndexCacheMetadata(etag: etag, updatedAt: updatedAt, entryCount: entryCount),
                in: directory
            )
        } catch let cacheError as AMLLIndexCacheError {
            throw cacheError
        } catch {
            throw AMLLIndexCacheError.ioFailed(error.localizedDescription)
        }
    }

    /// 命中 304 Not Modified 时仅原子更新元数据时间戳与 ETag，无需重写索引正文。
    public func updateMetadata(etag: String?, updatedAt: Date, entryCount: Int) throws {
        guard let directory = cacheDirectory else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try writeMetadata(
                AMLLIndexCacheMetadata(etag: etag, updatedAt: updatedAt, entryCount: entryCount),
                in: directory
            )
        } catch let cacheError as AMLLIndexCacheError {
            throw cacheError
        } catch {
            throw AMLLIndexCacheError.ioFailed(error.localizedDescription)
        }
    }

    /// 清理磁盘缓存文件（`cacheDirectory == nil` 时无操作）。
    public func clear() throws {
        guard let directory = cacheDirectory else { return }
        let manager = FileManager.default
        for filename in [Self.indexFilename, Self.metadataFilename] {
            let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
            if manager.fileExists(atPath: fileURL.path) {
                do {
                    try manager.removeItem(at: fileURL)
                } catch {
                    throw AMLLIndexCacheError.ioFailed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - 内部元数据读写

    private func loadMetadata(in directory: URL) throws -> AMLLIndexCacheMetadata? {
        let metaURL = directory.appendingPathComponent(Self.metadataFilename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: metaURL.path) else {
            return nil
        }
        let values = try metaURL.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size > Self.maxMetadataBytes {
            return nil
        }
        let data = try Data(contentsOf: metaURL)
        guard data.count <= Self.maxMetadataBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AMLLIndexCacheMetadata.self, from: data)
    }

    private func writeMetadata(_ metadata: AMLLIndexCacheMetadata, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        let metaURL = directory.appendingPathComponent(Self.metadataFilename, isDirectory: false)
        try data.write(to: metaURL, options: .atomic)
    }
}
