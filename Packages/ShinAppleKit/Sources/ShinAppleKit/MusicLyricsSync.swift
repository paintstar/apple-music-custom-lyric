import Foundation

/// 写入 Apple Music 自定义歌词时的文本排版格式。
public enum AppleMusicLyricsFormat: String, CaseIterable, Codable, Sendable, Identifiable {
    case originalOnly
    case originalAndTranslation
    case originalPronunciationAndTranslation

    public var id: String { rawValue }

    /// 面向界面展示的中文名称。
    public var displayName: String {
        switch self {
        case .originalOnly:
            return "仅原文"
        case .originalAndTranslation:
            return "原文 + 译文"
        case .originalPronunciationAndTranslation:
            return "原文 + 注音 + 译文"
        }
    }
}

/// 曲目在「音乐」资料库中的 iCloud 状态，用于区分可写本地/上传曲目与受限订阅曲目。
public enum MusicTrackCloudStatus: String, Codable, Sendable, Equatable {
    case uploaded
    case matched
    case purchased
    case subscription
    case notUploaded
    case ineligible
    case unknown

    /// 面向界面展示的中文状态说明。
    public var displayName: String {
        switch self {
        case .uploaded:
            return "已上传"
        case .matched:
            return "已匹配"
        case .purchased:
            return "已购买"
        case .subscription:
            return "Apple Music 订阅"
        case .notUploaded:
            return "未上传本地文件"
        case .ineligible:
            return "不适用云端"
        case .unknown:
            return "未知来源"
        }
    }
    /// 曲目是否可能自带 Apple Music 官方曲库歌词（公开脚本无法检测官方歌词是否存在）。
    /// 仅纯本地或用户自传音频（`uploaded` / `notUploaded` / `ineligible`）确定无官方曲库歌词，
    /// `subscription` / `matched` / `purchased` / `unknown` 在写入前均须显式确认。
    public var mayHaveAppleOfficialLyrics: Bool {
        switch self {
        case .uploaded, .notUploaded, .ineligible:
            return false
        case .subscription, .matched, .purchased, .unknown:
            return true
        }
    }
}

/// 向「音乐」资料库写入自定义歌词并完成回读校验后的结构化结果。
public struct MusicLyricsWriteOutcome: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        /// 已写入并通过写后回读校验。
        case written(cloudStatus: MusicTrackCloudStatus)
        /// 曲目现有歌词在换行归一化后已与目标一致，无需重复写入。
        case alreadyUpToDate(cloudStatus: MusicTrackCloudStatus)
        /// 曲目已存在不同歌词且未勾选覆盖，附带预览供用户确认。
        case skippedExistingLyrics(existingPreview: String, cloudStatus: MusicTrackCloudStatus)
        /// 曲目属于 Apple Music 曲库或未知云状态且未显式确认覆盖：可能自带 Apple 官方歌词，已跳过写入等待确认。
        case skippedPotentialAppleLyrics(cloudStatus: MusicTrackCloudStatus)
        /// 未在「音乐」资料库中找到对应 persistent ID 的曲目。
        case trackNotInLibrary
        /// 「音乐」拒绝写入或写后回读未保留预期内容。
        case rejectedByMusic(cloudStatus: MusicTrackCloudStatus, detail: String)
    }

    public let persistentID: String
    public let status: Status

    public init(persistentID: String, status: Status) {
        self.persistentID = persistentID
        self.status = status
    }
}
