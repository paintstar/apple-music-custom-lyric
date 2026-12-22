import Foundation

// AMLL TTML DB（amll-dev/amll-ttml-db）索引模型与 JSONL 倒序去重解析。
// 纯内存值逻辑：不含网络原语、不含文件 I/O，不依赖 UI 或数据库。

/// `metadata/raw-lyrics-index.jsonl` 单条去重后的核心索引记录。
/// 仅保留检索与关联必需字段，未知键一律丢弃，单值截断至 ≤1 KiB 防脏键污染。
public struct AMLLIndexEntry: Codable, Equatable, Sendable {
    public let rawLyricFile: String
    public let musicNames: [String]
    public let artists: [String]
    public let albums: [String]
    public let ncmMusicIds: [Int64]
    public let amMusicIds: [String]
    public let qqMusicIds: [String]
    public let spotifyMusicIds: [String]

    public init(
        rawLyricFile: String,
        musicNames: [String],
        artists: [String] = [],
        albums: [String] = [],
        ncmMusicIds: [Int64] = [],
        amMusicIds: [String] = [],
        qqMusicIds: [String] = [],
        spotifyMusicIds: [String] = []
    ) {
        self.rawLyricFile = rawLyricFile
        self.musicNames = musicNames
        self.artists = artists
        self.albums = albums
        self.ncmMusicIds = ncmMusicIds
        self.amMusicIds = amMusicIds
        self.qqMusicIds = qqMusicIds
        self.spotifyMusicIds = spotifyMusicIds
    }
}

/// AMLL 索引缓存状态，供 UI 展示条目数、更新时间、缓存命中与 ETag 摘要。
public struct AMLLIndexStatus: Codable, Equatable, Sendable {
    public let entryCount: Int
    public let updatedAt: Date?
    public let isFromCache: Bool
    public let etag: String?

    public init(
        entryCount: Int,
        updatedAt: Date?,
        isFromCache: Bool,
        etag: String?
    ) {
        self.entryCount = entryCount
        self.updatedAt = updatedAt
        self.isFromCache = isFromCache
        self.etag = etag
    }
}

/// AMLL 本机索引检索结果。
public struct AMLLSearchResponse: Equatable, Sendable {
    public let candidates: [OnlineLyricsCandidate]
    public let indexStatus: AMLLIndexStatus
    public let exactNeteaseMatchCount: Int
    public let usedOfflineFallback: Bool

    public init(
        candidates: [OnlineLyricsCandidate],
        indexStatus: AMLLIndexStatus,
        exactNeteaseMatchCount: Int,
        usedOfflineFallback: Bool
    ) {
        self.candidates = candidates
        self.indexStatus = indexStatus
        self.exactNeteaseMatchCount = exactNeteaseMatchCount
        self.usedOfflineFallback = usedOfflineFallback
    }
}

/// AMLL JSONL 索引解析器与文件名白名单校验器。
public enum AMLLIndexParser {

    /// 单个元数据字符串值最大 UTF-8 字节数（1 KiB），防止脏键超长数据污染内存。
    public static let maxMetadataValueBytes = 1_024
    /// 每个核心字段最多保留的值数量。
    private static let maxValuesPerField = 64
    private static let rawFilenameRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9._-]+\.ttml$"#)

    /// 严格校验 `rawLyricFile` 文件名，阻止路径穿越与非法字符。
    public static func validatedRawLyricFilename(_ raw: String) -> String? {
        guard !raw.isEmpty,
              raw.utf8.count <= 255,
              !raw.hasPrefix("."),
              !raw.contains("..") else {
            return nil
        }
        if let regex = rawFilenameRegex {
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            guard regex.firstMatch(in: raw, options: [], range: range) != nil else { return nil }
        } else {
            guard raw.range(of: #"^[A-Za-z0-9._-]+\.ttml$"#, options: .regularExpression) != nil else {
                return nil
            }
        }
        return raw
    }

    /// 解析 `metadata/raw-lyrics-index.jsonl` 并按行倒序去重，取每个 `rawLyricFile` 及平台 ID 最新修订。
    public static func parse(data: Data) throws -> [AMLLIndexEntry] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw OnlineLyricsError.apiChanged("AMLL 索引不是有效的 UTF-8 文本")
        }
        return try parse(text: text)
    }

    /// 解析索引文本并倒序去重。
    public static func parse(text: String) throws -> [AMLLIndexEntry] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else {
            throw OnlineLyricsError.apiChanged("AMLL 索引内容为空")
        }

        var state = DedupState()
        var entries: [AMLLIndexEntry] = []
        for rawLine in lines.reversed() {
            guard let parsed = parseSingleLine(rawLine) else { continue }
            if let accepted = state.accept(parsed) {
                entries.append(accepted)
            }
        }
        guard !entries.isEmpty else {
            throw OnlineLyricsError.apiChanged("AMLL 索引不包含任何有效条目")
        }
        return entries
    }

    private struct MetadataAccumulator {
        var musicNames: [String] = []
        var artists: [String] = []
        var albums: [String] = []
        var ncmIds: [Int64] = []
        var amIds: [String] = []
        var qqIds: [String] = []
        var spotifyIds: [String] = []

        mutating func apply(key: String, rawValues: [Any]) {
            switch key {
            case "musicName":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &musicNames)
            case "artists":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &artists)
            case "album":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &albums)
            case "ncmMusicId":
                AMLLIndexParser.appendPositiveInt64s(rawValues, to: &ncmIds)
            case "amMusicId":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &amIds)
            case "qqMusicId":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &qqIds)
            case "spotifyId", "spotifyMusicId":
                AMLLIndexParser.appendCleanStrings(rawValues, to: &spotifyIds)
            default:
                break // 未知或自定义脏键一律丢弃。
            }
        }
    }

    private struct DedupState {
        var seenFiles: Set<String> = []
        var seenNcmIds: Set<Int64> = []
        var seenAmIds: Set<String> = []
        var seenQqIds: Set<String> = []
        var seenSpotifyIds: Set<String> = []

        mutating func accept(_ entry: AMLLIndexEntry) -> AMLLIndexEntry? {
            guard !seenFiles.contains(entry.rawLyricFile) else { return nil }

            let hadNcm = !entry.ncmMusicIds.isEmpty
            let hadAnyPlatformId = hadNcm
                || !entry.amMusicIds.isEmpty
                || !entry.qqMusicIds.isEmpty
                || !entry.spotifyMusicIds.isEmpty

            let freshNcm = entry.ncmMusicIds.filter { !seenNcmIds.contains($0) }
            let freshAm = entry.amMusicIds.filter { !seenAmIds.contains($0) }
            let freshQq = entry.qqMusicIds.filter { !seenQqIds.contains($0) }
            let freshSpotify = entry.spotifyMusicIds.filter { !seenSpotifyIds.contains($0) }

            if hadNcm && freshNcm.isEmpty {
                return nil
            }
            if hadAnyPlatformId
                && freshNcm.isEmpty
                && freshAm.isEmpty
                && freshQq.isEmpty
                && freshSpotify.isEmpty {
                return nil
            }

            seenFiles.insert(entry.rawLyricFile)
            seenNcmIds.formUnion(freshNcm)
            seenAmIds.formUnion(freshAm)
            seenQqIds.formUnion(freshQq)
            seenSpotifyIds.formUnion(freshSpotify)

            return AMLLIndexEntry(
                rawLyricFile: entry.rawLyricFile,
                musicNames: entry.musicNames,
                artists: entry.artists,
                albums: entry.albums,
                ncmMusicIds: freshNcm,
                amMusicIds: freshAm,
                qqMusicIds: freshQq,
                spotifyMusicIds: freshSpotify
            )
        }
    }

    private static func parseSingleLine(_ rawLine: Substring) -> AMLLIndexEntry? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let lineData = trimmed.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let rawFile = root["rawLyricFile"] as? String,
              let validFile = validatedRawLyricFilename(rawFile) else {
            return nil
        }

        var fields = MetadataAccumulator()
        if let pairs = root["metadata"] as? [[Any]] {
            for pair in pairs where pair.count >= 2 {
                guard let key = pair[0] as? String,
                      let rawValues = pair[1] as? [Any] else { continue }
                fields.apply(key: key, rawValues: rawValues)
            }
        }

        return AMLLIndexEntry(
            rawLyricFile: validFile,
            musicNames: fields.musicNames,
            artists: fields.artists,
            albums: fields.albums,
            ncmMusicIds: fields.ncmIds,
            amMusicIds: fields.amIds,
            qqMusicIds: fields.qqIds,
            spotifyMusicIds: fields.spotifyIds
        )
    }

    private static func appendCleanStrings(_ rawValues: [Any], to target: inout [String]) {
        var seen = Set(target)
        for item in rawValues {
            guard target.count < maxValuesPerField else { break }
            guard let stringValue = extractScalarString(item) else { continue }
            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = truncateUTF8(trimmed, maxBytes: maxMetadataValueBytes)
            guard !bounded.isEmpty, seen.insert(bounded).inserted else { continue }
            target.append(bounded)
        }
    }

    private static func appendPositiveInt64s(_ rawValues: [Any], to target: inout [Int64]) {
        var seen = Set(target)
        for item in rawValues {
            guard target.count < maxValuesPerField else { break }
            let parsed: Int64?
            if let text = item as? String {
                parsed = Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
            } else if let number = item as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                parsed = number.int64Value
            } else {
                parsed = nil
            }
            guard let value = parsed, value > 0, seen.insert(value).inserted else { continue }
            target.append(value)
        }
    }

    private static func extractScalarString(_ value: Any) -> String? {
        if let text = value as? String {
            return text
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        return nil
    }

    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var output = ""
        var byteCount = 0
        for char in text {
            let charBytes = char.utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            output.append(char)
            byteCount += charBytes
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
