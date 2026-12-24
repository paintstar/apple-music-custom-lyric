import Foundation

/// 跨曲播放生词原声例句前捕获的播放返程书签，用于一键恢复原队列与进度。
public struct VocabularyPlaybackReturnContext: Equatable, Sendable {
    public enum PriorStatus: String, Equatable, Sendable {
        case playing
        case paused
    }

    public let trackKey: String
    public let trackTitle: String?
    public let artist: String?
    public let positionMs: Int64
    public let durationMs: Int64?
    public let priorStatus: PriorStatus
    public let source: MusicLibrarySource
    public let isManagedSource: Bool
    public let shuffleEnabled: Bool?
    public let repeatMode: PlaybackRepeatMode?

    public init(
        trackKey: String,
        trackTitle: String? = nil,
        artist: String? = nil,
        positionMs: Int64,
        durationMs: Int64? = nil,
        priorStatus: PriorStatus,
        source: MusicLibrarySource,
        isManagedSource: Bool = false,
        shuffleEnabled: Bool? = nil,
        repeatMode: PlaybackRepeatMode? = nil
    ) {
        self.trackKey = trackKey
        self.trackTitle = trackTitle
        self.artist = artist
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.priorStatus = priorStatus
        self.source = source
        self.isManagedSource = isManagedSource
        self.shuffleEnabled = shuffleEnabled
        self.repeatMode = repeatMode
    }

    /// 恢复播放时的安全跳转位置（毫秒）：不足 500ms 归零，贴近曲末保留 500ms 余量。
    public var clampedRestorePositionMs: Int64 {
        guard positionMs >= 500 else { return 0 }
        if let durationMs, durationMs > 0 {
            let clamped = min(positionMs, max(0, durationMs - 500))
            return clamped < 500 ? 0 : clamped
        }
        return positionMs
    }
}
