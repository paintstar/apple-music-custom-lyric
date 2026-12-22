import Foundation
import ShinAppleKit
import ShinAppServices

// MARK: - Apple Music 自定义歌词同步状态载体

/// 同步结果轻量反馈条的数据载体。
struct AppleMusicSyncFeedback: Identifiable, Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case success
        case info
        case warning
        case error
    }

    let id: UUID
    let tone: Tone
    let title: String
    let detail: String?

    init(id: UUID = UUID(), tone: Tone, title: String, detail: String? = nil) {
        self.id = id
        self.tone = tone
        self.title = title
        self.detail = detail
    }
}

/// 当「音乐」中目标曲目已有自定义歌词，或属于可能自带 Apple 官方歌词的曲库曲目时，
/// 向用户发起覆盖或写入确认的请求快照。
struct AppleMusicOverwriteRequest: Identifiable, Equatable, Sendable {
    enum ConflictKind: Equatable, Sendable {
        case existingCustomLyrics
        case potentialAppleOfficialLyrics(cloudStatus: MusicTrackCloudStatus)
        case mixed
    }

    let id: UUID
    let documentId: UUID
    let preferredTrackKey: String?
    let format: AppleMusicLyricsFormat
    let conflictKind: ConflictKind
    let trackLabel: String
    let existingPreview: String?
    let conflictCount: Int
    let generation: Int
    let expectedRevision: Int?
    let conflictTrackKeys: [String]
    let conflictItems: [AppleMusicTrackSyncItemResult]
    let priorNonConflictItems: [AppleMusicTrackSyncItemResult]
    let conflictSummaryLabel: String
    let priorSummaryNote: String?

    init(
        id: UUID = UUID(),
        documentId: UUID,
        preferredTrackKey: String?,
        format: AppleMusicLyricsFormat,
        conflictKind: ConflictKind,
        trackLabel: String,
        existingPreview: String?,
        conflictCount: Int,
        generation: Int,
        expectedRevision: Int?,
        conflictTrackKeys: [String],
        conflictItems: [AppleMusicTrackSyncItemResult],
        priorNonConflictItems: [AppleMusicTrackSyncItemResult],
        conflictSummaryLabel: String,
        priorSummaryNote: String?
    ) {
        self.id = id
        self.documentId = documentId
        self.preferredTrackKey = preferredTrackKey
        self.format = format
        self.conflictKind = conflictKind
        self.trackLabel = trackLabel
        self.existingPreview = existingPreview
        self.conflictCount = conflictCount
        self.generation = generation
        self.expectedRevision = expectedRevision
        self.conflictTrackKeys = conflictTrackKeys
        self.conflictItems = conflictItems
        self.priorNonConflictItems = priorNonConflictItems
        self.conflictSummaryLabel = conflictSummaryLabel
        self.priorSummaryNote = priorSummaryNote
    }
}
