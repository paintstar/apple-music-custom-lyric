import Foundation
import ShinAppleData
import ShinAppleKit

// MARK: - Apple Music 自定义歌词同步模型与存储契约

/// Apple Music 歌词同步服务所需的本地歌词库只读查询契约；默认由 `GRDBLyricsStore` 满足。
public protocol AppleMusicLyricsSyncStore: Sendable {
    func document(id: UUID) async throws -> LyricDocument?
    func bindings(referencing documentId: UUID) async throws -> [SongBinding]
    func allDocumentSummaries() async throws -> [DocumentSummary]
    func allBindings() async throws -> [SongBinding]
}

extension GRDBLyricsStore: AppleMusicLyricsSyncStore {}

/// 单首曲目同步至 Apple Music 自定义歌词的执行结果。
public struct AppleMusicTrackSyncItemResult: Sendable, Equatable, Identifiable {
    public var id: String { trackKey }
    public let trackKey: String
    public let persistentID: String?
    public let titleHint: String?
    public let artistHint: String?
    public let outcome: Outcome

    public enum Outcome: Sendable, Equatable {
        case written(cloudStatus: MusicTrackCloudStatus)
        case alreadyUpToDate(cloudStatus: MusicTrackCloudStatus)
        case skippedExistingLyrics(existingPreview: String, cloudStatus: MusicTrackCloudStatus)
        case skippedPotentialAppleLyrics(cloudStatus: MusicTrackCloudStatus)
        case skippedNoPersistentID
        case trackNotInLibrary
        case rejectedByMusic(cloudStatus: MusicTrackCloudStatus, detail: String)
        case failed(message: String)
    }

    public init(
        trackKey: String,
        persistentID: String?,
        titleHint: String?,
        artistHint: String?,
        outcome: Outcome
    ) {
        self.trackKey = trackKey
        self.persistentID = persistentID
        self.titleHint = titleHint
        self.artistHint = artistHint
        self.outcome = outcome
    }
}

/// 单篇歌词文档同步报告（可能覆盖该文档关联的一首或多首曲目）。
public struct AppleMusicDocumentSyncReport: Sendable, Equatable {
    public let documentId: UUID
    /// 加载到的本地歌词文档版本（未加载到文档前失败或取消时为 `nil`）。
    public let documentRevision: Int?
    public let format: AppleMusicLyricsFormat
    public let formatResult: AppleMusicLyricsFormatResult?
    public let items: [AppleMusicTrackSyncItemResult]
    public let failureReason: String?

    public init(
        documentId: UUID,
        documentRevision: Int? = nil,
        format: AppleMusicLyricsFormat,
        formatResult: AppleMusicLyricsFormatResult?,
        items: [AppleMusicTrackSyncItemResult],
        failureReason: String?
    ) {
        self.documentId = documentId
        self.documentRevision = documentRevision
        self.format = format
        self.formatResult = formatResult
        self.items = items
        self.failureReason = failureReason
    }

    public var writtenCount: Int {
        items.reduce(0) { count, item in
            if case .written = item.outcome { return count + 1 }
            return count
        }
    }

    public var alreadyUpToDateCount: Int {
        items.reduce(0) { count, item in
            if case .alreadyUpToDate = item.outcome { return count + 1 }
            return count
        }
    }

    public var skippedExistingCount: Int {
        items.reduce(0) { count, item in
            if case .skippedExistingLyrics = item.outcome { return count + 1 }
            return count
        }
    }

    public var skippedPotentialAppleLyricsCount: Int {
        items.reduce(0) { count, item in
            if case .skippedPotentialAppleLyrics = item.outcome { return count + 1 }
            return count
        }
    }

    public var trackNotInLibraryCount: Int {
        items.reduce(0) { count, item in
            if case .trackNotInLibrary = item.outcome { return count + 1 }
            return count
        }
    }

    public var rejectedOrFailedCount: Int {
        items.reduce(0) { count, item in
            switch item.outcome {
            case .rejectedByMusic, .failed: return count + 1
            default: return count
            }
        }
    }

    public var skippedNoPersistentIDCount: Int {
        items.reduce(0) { count, item in
            if case .skippedNoPersistentID = item.outcome { return count + 1 }
            return count
        }
    }

    /// 所有因目标曲目已有自定义歌词而跳过的结果项（按执行顺序）。
    public var existingConflicts: [AppleMusicTrackSyncItemResult] {
        items.filter { item in
            if case .skippedExistingLyrics = item.outcome { return true }
            return false
        }
    }

    /// 所有因曲目属于 Apple Music 曲库或未知云状态、可能自带官方歌词而跳过的结果项（按执行顺序）。
    public var potentialAppleLyricsConflicts: [AppleMusicTrackSyncItemResult] {
        items.filter { item in
            if case .skippedPotentialAppleLyrics = item.outcome { return true }
            return false
        }
    }

    /// 所有需要用户显式确认覆盖的冲突项（按原顺序包含已有自定义歌词与可能自带 Apple 官方歌词）。
    public var confirmationConflicts: [AppleMusicTrackSyncItemResult] {
        items.filter { item in
            switch item.outcome {
            case .skippedExistingLyrics, .skippedPotentialAppleLyrics:
                return true
            default:
                return false
            }
        }
    }

    /// 所有需用户确认覆盖的冲突项对应的 `trackKey` 列表。
    public var conflictTrackKeys: [String] {
        confirmationConflicts.map(\.trackKey)
    }

    public var firstExistingConflict: AppleMusicTrackSyncItemResult? {
        existingConflicts.first
    }
}

/// 全库批量同步的实时进度快照。
public struct AppleMusicBatchSyncProgress: Sendable, Equatable {
    public let completedTracks: Int
    public let totalTracks: Int
    public let currentTrackTitle: String?

    public init(completedTracks: Int, totalTracks: Int, currentTrackTitle: String?) {
        self.completedTracks = completedTracks
        self.totalTracks = totalTracks
        self.currentTrackTitle = currentTrackTitle
    }
}

/// 全库批量同步汇总报告。
public struct AppleMusicBatchSyncReport: Sendable, Equatable {
    public let format: AppleMusicLyricsFormat
    public let items: [AppleMusicTrackSyncItemResult]
    public let cancelled: Bool
    public let failureReason: String?
    /// 因关联歌词文档清洗后无正文（或执行期间文档已被移除）而跳过的目标曲目数。
    public let skippedEmptyDocumentCount: Int

    public init(
        format: AppleMusicLyricsFormat,
        items: [AppleMusicTrackSyncItemResult],
        cancelled: Bool,
        failureReason: String? = nil,
        skippedEmptyDocumentCount: Int = 0
    ) {
        self.format = format
        self.items = items
        self.cancelled = cancelled
        self.failureReason = failureReason
        self.skippedEmptyDocumentCount = skippedEmptyDocumentCount
    }

    public var writtenCount: Int {
        items.reduce(0) { count, item in
            if case .written = item.outcome { return count + 1 }
            return count
        }
    }

    public var alreadyUpToDateCount: Int {
        items.reduce(0) { count, item in
            if case .alreadyUpToDate = item.outcome { return count + 1 }
            return count
        }
    }

    public var skippedExistingCount: Int {
        items.reduce(0) { count, item in
            if case .skippedExistingLyrics = item.outcome { return count + 1 }
            return count
        }
    }

    public var skippedPotentialAppleLyricsCount: Int {
        items.reduce(0) { count, item in
            if case .skippedPotentialAppleLyrics = item.outcome { return count + 1 }
            return count
        }
    }

    public var trackNotInLibraryCount: Int {
        items.reduce(0) { count, item in
            if case .trackNotInLibrary = item.outcome { return count + 1 }
            return count
        }
    }

    public var rejectedOrFailedCount: Int {
        items.reduce(0) { count, item in
            switch item.outcome {
            case .rejectedByMusic, .failed: return count + 1
            default: return count
            }
        }
    }

    public var skippedNoPersistentIDCount: Int {
        items.reduce(0) { count, item in
            if case .skippedNoPersistentID = item.outcome { return count + 1 }
            return count
        }
    }

    public var totalProcessedCount: Int {
        items.count
    }
}

// MARK: - 结果与错误映射

enum AppleMusicLyricsSyncMapper {
    static func mapWriteOutcome(
        _ status: MusicLyricsWriteOutcome.Status
    ) -> AppleMusicTrackSyncItemResult.Outcome {
        switch status {
        case .written(let cloudStatus):
            return .written(cloudStatus: cloudStatus)
        case .alreadyUpToDate(let cloudStatus):
            return .alreadyUpToDate(cloudStatus: cloudStatus)
        case let .skippedExistingLyrics(existingPreview, cloudStatus):
            return .skippedExistingLyrics(existingPreview: existingPreview, cloudStatus: cloudStatus)
        case .skippedPotentialAppleLyrics(let cloudStatus):
            return .skippedPotentialAppleLyrics(cloudStatus: cloudStatus)
        case .trackNotInLibrary:
            return .trackNotInLibrary
        case let .rejectedByMusic(cloudStatus, detail):
            return .rejectedByMusic(cloudStatus: cloudStatus, detail: detail)
        }
    }

    /// 将底层播放/资料库/存储异常映射为面向用户的清晰中文提示。
    static func describeError(_ error: Error) -> String {
        switch error {
        case let playbackError as PlaybackError:
            return describePlaybackError(playbackError)
        case let libraryError as MusicLibraryError:
            return describeLibraryError(libraryError)
        case let contextError as MusicPlaybackContextError:
            return contextError.errorDescription ?? "与「音乐」App 通信失败，请稍后重试。"
        case let dataError as ShinAppleDataError:
            return ShinDataFaultPresentation.message(for: dataError)
        case let localized as LocalizedError where !(localized.errorDescription ?? "").isEmpty:
            return localized.errorDescription ?? "写入自定义歌词失败。"
        default:
            return "写入自定义歌词失败：\(error.localizedDescription)"
        }
    }

    private static func describePlaybackError(_ error: PlaybackError) -> String {
        switch error {
        case .unauthorized:
            return "需要允许 ShinApple 控制「音乐」App。请在系统设置的自动化权限中允许后重试。"
        case .musicNotRunning:
            return "「音乐」App 未运行，请先打开「音乐」App 后重试。"
        case .userCancelled:
            return "操作已取消。"
        case .trackUnavailable:
            return "当前曲目不可用，无法写入自定义歌词。"
        case .network:
            return "网络连接异常，无法完成歌词写入。"
        case .configurationMissing:
            return "播放控制配置不可用。"
        case .initializationFailed(let reason):
            return "「音乐」App 连接初始化失败：\(reason)"
        case .unknown(let raw):
            if raw == "music:timeout" {
                return "「音乐」App 响应超时，请稍后重试。"
            }
            if raw.hasPrefix("music:commandUnsupported:") {
                return "当前「音乐」App 不支持写入自定义歌词。"
            }
            return "「音乐」App 返回异常（\(raw)），请检查「音乐」App 后重试。"
        }
    }

    private static func describeLibraryError(_ error: MusicLibraryError) -> String {
        switch error {
        case .invalidRequest:
            return "写入请求无效（曲目标识非法或歌词长度超过「音乐」App 限制）。"
        case .sourceUnavailable:
            return "当前无法在「音乐」资料库中定位该曲目，请刷新后重试。"
        case .contentsChanged:
            return "写入期间「音乐」资料库发生变化，请稍后重试。"
        case .playbackModeUnconfirmed:
            return error.errorDescription ?? "「音乐」App 状态未能确认，请稍后重试。"
        case .unsupported:
            return "当前播放连接不支持写入 Apple Music 自定义歌词。"
        }
    }
}
