import CoreServices
import Foundation
import ShinAppleKit

/// 原声例句返程书签的纯静态 AppleScript 模板与描述符解析器（禁止拼接任何用户文本）。
enum MusicVocabularyReturnScripts {
    /// 单次原子捕获当前播放曲目、可靠来源、进度与随机/循环选项；不可可靠恢复时返回 `{"none"}`。
    static let captureSource: String = """
    if application id "com.apple.Music" is not running then return {"none"}
    with timeout of 4 seconds
        tell application id "com.apple.Music"
            try
                if not (exists current track) then return {"none"}
                set ps to player state
                if ps is playing then
                    set priorState to "playing"
                else if ps is paused then
                    set priorState to "paused"
                else
                    return {"none"}
                end if
                set curTrack to current track
                set activePID to persistent ID of curTrack
                if activePID is missing value or activePID is "" then return {"none"}
                if not (exists current playlist) then return {"none"}
                set cp to current playlist
                set playlistKind to "none"
                set playlistPID to ""
                if (class of cp) is library playlist then
                    if (count of (tracks of library playlist 1 whose persistent ID is activePID)) is 0 then return {"none"}
                    set playlistKind to "library"
                else if (class of cp) is user playlist then
                    if (special kind of cp) is folder then return {"none"}
                    if (count of (tracks of cp whose persistent ID is activePID)) is 0 then return {"none"}
                    set playlistKind to "user"
                    set playlistPID to persistent ID of cp
                else
                    return {"none"}
                end if
            on error number errNum
                if errNum is -1743 or errNum is -1712 then error number errNum
                return {"none"}
            end try
            set trackName to ""
            set trackArtist to ""
            set rawPos to -1.0
            set rawDur to -1.0
            set shuffleToken to "unknown"
            set repeatToken to "unknown"
            try
                set rawName to name of curTrack
                if rawName is not missing value then set trackName to rawName as text
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            try
                set rawArtist to artist of curTrack
                if rawArtist is not missing value then set trackArtist to rawArtist as text
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            try
                set posValue to player position
                if posValue is not missing value then set rawPos to posValue as real
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            try
                set durValue to duration of curTrack
                if durValue is not missing value then set rawDur to durValue as real
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            try
                if shuffle enabled then
                    set shuffleToken to "true"
                else
                    set shuffleToken to "false"
                end if
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            try
                set repeatValue to song repeat
                if repeatValue is off then set repeatToken to "off"
                if repeatValue is one then set repeatToken to "one"
                if repeatValue is all then set repeatToken to "all"
            on error number errNum
                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
            end try
            set metaPart to {"ok", activePID, trackName, trackArtist, priorState, rawPos, rawDur}
            return metaPart & {playlistKind, playlistPID, shuffleToken, repeatToken}
        end tell
    end timeout
    """

    static func restoreRepeatScript(_ mode: PlaybackRepeatMode) -> String {
        let literal: String
        switch mode {
        case .off: literal = "off"
        case .one: literal = "one"
        case .all: literal = "all"
        }
        return """
        if application id "com.apple.Music" is not running then error number -600
        with timeout of 4 seconds
            tell application id "com.apple.Music"
                set song repeat to \(literal)
                return "ok"
            end tell
        end timeout
        """
    }

    /// 纯 Swift 解析捕获描述符：返回 nil 表示无可靠返程上下文；协议结构异常时抛错。
    static func parseCapture(
        _ descriptor: NSAppleEventDescriptor?,
        ownedPlaylistIDs: Set<String>
    ) throws -> VocabularyPlaybackReturnContext? {
        guard let descriptor else { return nil }
        guard descriptor.descriptorType == typeAEList,
              let items = try? MusicLibraryDescriptorParser.list(descriptor),
              !items.isEmpty,
              let marker = MusicLibraryDescriptorParser.text(items[0]) else {
            throw MusicScriptFailure.unknown("vocabularyReturn:unexpectedResult")
        }
        if marker == "none", items.count == 1 { return nil }
        guard marker == "ok", items.count == 11 else {
            throw MusicScriptFailure.unknown("vocabularyReturn:unexpectedResult")
        }
        guard let activePID = MusicLibraryDescriptorParser.text(items[1]),
              SongBinding.isValidPersistentID(activePID),
              let priorStatus = MusicLibraryDescriptorParser.text(items[4])
                  .flatMap(VocabularyPlaybackReturnContext.PriorStatus.init(rawValue:)),
              let (source, isManaged) = parseSource(
                  kindDescriptor: items[7], idDescriptor: items[8], ownedPlaylistIDs: ownedPlaylistIDs
              ) else {
            return nil
        }
        let rawTitle = MusicLibraryDescriptorParser.text(items[2])
        let rawArtist = MusicLibraryDescriptorParser.text(items[3])
        return VocabularyPlaybackReturnContext(
            trackKey: SongBinding.trackKey(persistentID: activePID),
            trackTitle: rawTitle?.isEmpty == false ? rawTitle : nil,
            artist: rawArtist?.isEmpty == false ? rawArtist : nil,
            positionMs: parsePositionMs(items[5]),
            durationMs: parseDurationMs(items[6]),
            priorStatus: priorStatus,
            source: source,
            isManagedSource: isManaged,
            shuffleEnabled: parseShuffle(items[9]),
            repeatMode: MusicLibraryDescriptorParser.text(items[10]).flatMap(PlaybackRepeatMode.init(rawValue:))
        )
    }

    private static func parseSource(
        kindDescriptor: NSAppleEventDescriptor, idDescriptor: NSAppleEventDescriptor, ownedPlaylistIDs: Set<String>
    ) -> (MusicLibrarySource, Bool)? {
        switch MusicLibraryDescriptorParser.text(kindDescriptor) {
        case "library": return (.library, false)
        case "user":
            guard let playlistPID = MusicLibraryDescriptorParser.text(idDescriptor),
                  SongBinding.isValidPersistentID(playlistPID) else { return nil }
            let isManaged = ownedPlaylistIDs.contains(playlistPID)
                || ownedPlaylistIDs.contains { $0.caseInsensitiveCompare(playlistPID) == .orderedSame }
            return (.playlist(id: playlistPID), isManaged)
        default: return nil
        }
    }

    private static func parsePositionMs(_ descriptor: NSAppleEventDescriptor) -> Int64 {
        guard let seconds = MusicLibraryDescriptorParser.number(descriptor),
              seconds.isFinite, seconds >= 0, let ms = MusicScriptMapping.secondsToMs(seconds) else { return 0 }
        return max(0, ms)
    }

    private static func parseDurationMs(_ descriptor: NSAppleEventDescriptor) -> Int64? {
        guard let seconds = MusicLibraryDescriptorParser.number(descriptor), seconds.isFinite, seconds > 0 else { return nil }
        return MusicScriptMapping.secondsToMs(seconds)
    }

    private static func parseShuffle(_ descriptor: NSAppleEventDescriptor) -> Bool? {
        switch MusicLibraryDescriptorParser.text(descriptor) {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }
}

/// 原声例句返程捕获与循环恢复执行协议，便于单测注入零 Music 事件假实现。
public protocol MusicVocabularyReturnExecuting: Sendable {
    func capture(ownedPlaylistIDs: Set<String>, checkCancellation: () throws -> Void) throws -> VocabularyPlaybackReturnContext?
    func restoreRepeat(_ mode: PlaybackRepeatMode, checkCancellation: () throws -> Void) throws
}

public struct AppleScriptMusicVocabularyReturnExecutor: MusicVocabularyReturnExecuting {
    public init() {}

    public func capture(
        ownedPlaylistIDs: Set<String>, checkCancellation: () throws -> Void
    ) throws -> VocabularyPlaybackReturnContext? {
        let descriptor = try Self.executeStatic(MusicVocabularyReturnScripts.captureSource, checkCancellation: checkCancellation)
        return try MusicVocabularyReturnScripts.parseCapture(descriptor, ownedPlaylistIDs: ownedPlaylistIDs)
    }

    public func restoreRepeat(_ mode: PlaybackRepeatMode, checkCancellation: () throws -> Void) throws {
        _ = try Self.executeStatic(MusicVocabularyReturnScripts.restoreRepeatScript(mode), checkCancellation: checkCancellation)
    }

    private static func executeStatic(_ source: String, checkCancellation: () throws -> Void) throws -> NSAppleEventDescriptor {
        try MusicAppleScriptExecution.withCancellableLock {
            try checkCancellation()
            guard let script = NSAppleScript(source: source) else {
                throw MusicScriptFailure.unknown("vocabularyReturn:scriptConstruction")
            }
            var errorInfo: NSDictionary?
            let descriptor = script.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                throw MusicScriptErrorMapper.failure(appleEventCode: code, detail: "vocabularyReturn")
            }
            return descriptor
        }
    }
}
