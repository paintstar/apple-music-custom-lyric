import Foundation
import ShinAppleKit

/// 歌词写入后掉播恢复的一层快速续播结果。
enum MusicLyricsFirstTrackRestartResult: Equatable, Sendable {
    case started(previousShuffle: Bool?)
    case notFirst
}

/// 歌词写入后掉播恢复脚本构造器：仅插入白名单校验过的十六进制 persistent ID 与布尔值。
enum MusicLyricsPlaybackRecoveryScripts {
    /// Tier 1：检查目标歌单存在、非文件夹、有曲目且首曲为 `activePID`；仅在需要时暂关随机后整单起播。
    static func restartIfFirstTrack(
        activePID: String,
        in source: MusicLibrarySource,
        priorShuffle: Bool?
    ) throws -> String {
        guard SongBinding.isValidPersistentID(activePID) else {
            throw MusicLibraryError.invalidRequest
        }
        let playlistSelection = try playlistSelectionClause(for: source)
        let shuffleBlock = shufflePreparationClause(priorShuffle: priorShuffle)
        return wrap("""
        \(playlistSelection)
        if (special kind of targetPlaylist) is folder then return {"not_first", "unknown"}
        if (count of tracks of targetPlaylist) is 0 then return {"not_first", "unknown"}
        if (persistent ID of track 1 of targetPlaylist) is not "\(activePID)" then return {"not_first", "unknown"}
        \(shuffleBlock)
        try
            play targetPlaylist without once
        on error number errNum
            if disabledShuffle is true then
                try
                    set shuffle enabled to true
                end try
            end if
            error number errNum
        end try
        if disabledShuffle is true then
            return {"started", "true"}
        end if
        return {"started", previousShuffle}
        """)
    }

    /// Tier 3：优先在原用户歌单中按 persistent ID 定位曲目，失败回退 `library playlist 1` 并立即起播。
    static func playTrackFallback(
        activePID: String,
        in source: MusicLibrarySource?
    ) throws -> String {
        guard SongBinding.isValidPersistentID(activePID) else {
            throw MusicLibraryError.invalidRequest
        }
        let userPlaylistAttempt = try userPlaylistFallbackClause(activePID: activePID, in: source)
        return wrap("""
        set targetTrack to missing value
        \(userPlaylistAttempt)
        if targetTrack is missing value then
            set libTracks to (tracks of library playlist 1 whose persistent ID is "\(activePID)")
            if (count of libTracks) is 0 then error number -1728
            set targetTrack to item 1 of libTracks
        end if
        play targetTrack without once
        return "ok"
        """)
    }

    /// 恢复 Tier 1 起播期间临时关闭的随机播放状态。
    static func restoreShuffle(_ enabled: Bool) -> String {
        wrap("""
        set shuffle enabled to \(enabled ? "true" : "false")
        return "ok"
        """)
    }

    private static func playlistSelectionClause(for source: MusicLibrarySource) throws -> String {
        switch source {
        case .library:
            return "set targetPlaylist to library playlist 1"
        case .playlist(let playlistID):
            guard SongBinding.isValidPersistentID(playlistID) else {
                throw MusicLibraryError.invalidRequest
            }
            return """
            set matchedPlaylists to (user playlists whose persistent ID is "\(playlistID)")
            if (count of matchedPlaylists) is 0 then return {"not_first", "unknown"}
            set targetPlaylist to item 1 of matchedPlaylists
            """
        }
    }

    private static func shufflePreparationClause(priorShuffle: Bool?) -> String {
        let disableWhenUnknown = (priorShuffle == true)
            ? """
            if previousShuffle is "unknown" then
                try
                    set shuffle enabled to false
                    set disabledShuffle to true
                on error number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                end try
                if disabledShuffle is false then return {"not_first", "unknown"}
            end if
            """
            : ""
        return """
        set previousShuffle to "unknown"
        set disabledShuffle to false
        try
            if shuffle enabled then
                set previousShuffle to "true"
            else
                set previousShuffle to "false"
            end if
        on error number errNum
            if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
        end try
        if previousShuffle is "true" then
            try
                set shuffle enabled to false
                set disabledShuffle to true
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            if disabledShuffle is false then return {"not_first", "unknown"}
        end if
        \(disableWhenUnknown)
        """
    }

    private static func userPlaylistFallbackClause(
        activePID: String,
        in source: MusicLibrarySource?
    ) throws -> String {
        guard case let .playlist(playlistID) = source else { return "" }
        guard SongBinding.isValidPersistentID(playlistID) else {
            throw MusicLibraryError.invalidRequest
        }
        return """
        try
            set matchedPlaylists to (user playlists whose persistent ID is "\(playlistID)")
            if (count of matchedPlaylists) > 0 then
                set targetPlaylist to item 1 of matchedPlaylists
                if (special kind of targetPlaylist) is not folder then
                    set matchedTracks to (tracks of targetPlaylist whose persistent ID is "\(activePID)")
                    if (count of matchedTracks) > 0 then
                        set targetTrack to item 1 of matchedTracks
                    end if
                end if
            end if
        on error number errNum
            if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
        end try
        """
    }

    private static func wrap(_ body: String) -> String {
        """
        if application id "com.apple.Music" is not running then error number -600
        with timeout of \(MusicLibraryScriptSources.eventTimeoutSeconds) seconds
            tell application id "com.apple.Music"
                \(body)
            end tell
        end timeout
        """
    }
}

/// 歌词写入后掉播恢复动作的抽象接口，允许单元测试注入假实现而不触碰真实 Music.app。
protocol MusicLyricsPlaybackRecovering: Sendable {
    func restartIfFirstTrack(
        activePID: String,
        in source: MusicLibrarySource,
        priorShuffle: Bool?,
        checkCancellation: () throws -> Void
    ) throws -> MusicLyricsFirstTrackRestartResult

    func playTrackFallback(
        activePID: String,
        in source: MusicLibrarySource?,
        checkCancellation: () throws -> Void
    ) throws

    func restoreShuffle(
        _ enabled: Bool,
        checkCancellation: () throws -> Void
    ) throws
}

struct AppleScriptLyricsPlaybackRecoverer: MusicLyricsPlaybackRecovering {
    func restartIfFirstTrack(
        activePID: String,
        in source: MusicLibrarySource,
        priorShuffle: Bool?,
        checkCancellation: () throws -> Void
    ) throws -> MusicLyricsFirstTrackRestartResult {
        let script = try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
            activePID: activePID,
            in: source,
            priorShuffle: priorShuffle
        )
        let descriptor = try MusicLibraryScriptExecution.execute(script, checkCancellation: checkCancellation)
        return try Self.parseRestartResult(descriptor)
    }

    func playTrackFallback(
        activePID: String,
        in source: MusicLibrarySource?,
        checkCancellation: () throws -> Void
    ) throws {
        let script = try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
            activePID: activePID,
            in: source
        )
        _ = try MusicLibraryScriptExecution.execute(script, checkCancellation: checkCancellation)
    }

    func restoreShuffle(
        _ enabled: Bool,
        checkCancellation: () throws -> Void
    ) throws {
        let script = MusicLyricsPlaybackRecoveryScripts.restoreShuffle(enabled)
        _ = try MusicLibraryScriptExecution.execute(script, checkCancellation: checkCancellation)
    }

    static func parseRestartResult(
        _ descriptor: NSAppleEventDescriptor
    ) throws -> MusicLyricsFirstTrackRestartResult {
        let items = try MusicLibraryDescriptorParser.list(descriptor)
        guard items.count == 2,
              let marker = MusicLibraryDescriptorParser.text(items[0]) else {
            throw MusicScriptFailure.unknown("lyricsRecovery:unexpectedResult")
        }
        switch marker {
        case "not_first":
            return .notFirst
        case "started":
            let previousShuffle: Bool?
            switch MusicLibraryDescriptorParser.text(items[1]) {
            case "true": previousShuffle = true
            case "false": previousShuffle = false
            default: previousShuffle = nil
            }
            return .started(previousShuffle: previousShuffle)
        default:
            throw MusicScriptFailure.unknown("lyricsRecovery:unexpectedResult")
        }
    }
}
