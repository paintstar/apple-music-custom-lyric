import Foundation
import ShinAppleKit

/// 本机 com.apple.Music.sdef 已核查的公开字段；脚本只插入枚举字段与十六进制 ID。
enum MusicLibraryScriptSources {
    /// 每次 Apple Event 最多等待 4 秒；列间由宿主检查取消，不长时间占用播放采样锁。
    static let eventTimeoutSeconds = 4
    /// 整单/大歌单起播（play targetPlaylist）与重播超时，放宽至 10 秒避免大型歌单误报超时。
    static let playbackStartTimeoutSeconds = 10
    /// 批量引用复制（含 donor 连续区间整批复制）超时，放宽至 10 秒。
    static let appendTimeoutSeconds = 10
    /// 本地音频导入至 Music 时可能涉及拷贝/元信息索引，单独使用 15 秒超时。
    static let importTimeoutSeconds = 15

    enum TrackColumn: String, CaseIterable {
        case persistentID = "persistent ID"
        case title = "name"
        case artist
        case albumArtist = "album artist"
        case album
        case duration
        case favorite = "favorited"
        case dateAdded = "date added"
    }

    /// Music.sdef 的公开 eSpK 枚举值。没有公开的“喜爱歌曲”类型，不按名称或私有值猜测。
    enum PlaylistKind: UInt32 {
        case folder = 0x6B53_7046 // kSpF
        case library = 0x6B53_704C // kSpL
        case music = 0x6B53_705A // kSpZ
    }

    enum PlaylistColumn: String {
        case persistentID = "persistent ID"
        case name
        case kind = "special kind"
        case smart
    }

    static func trackColumn(_ column: TrackColumn, in source: MusicLibrarySource) throws -> String {
        try wrap("\(selection(source))\nreturn get \(column.rawValue) of every track of targetPlaylist")
    }

    /// 按已校验 persistent ID 增量读取单批曲目的 8 个公开字段；缺失字段保留 missing value。
    static func trackMetadata(persistentIDs: [String], in source: MusicLibrarySource) throws -> String {
        guard !persistentIDs.isEmpty, persistentIDs.allSatisfy(SongBinding.isValidPersistentID) else {
            throw MusicLibraryError.invalidRequest
        }
        let idList = "{" + persistentIDs.map { "\"\($0)\"" }.joined(separator: ", ") + "}"
        return try wrap("""
        \(selection(source))
        set requestedIDs to \(idList)
        set rows to {}
        repeat with requestedID in requestedIDs
            set targetID to contents of requestedID
            set matchedTracks to (tracks of targetPlaylist whose persistent ID is targetID)
            if (count of matchedTracks) > 0 then
                set targetTrack to item 1 of matchedTracks
                set pId to persistent ID of targetTrack
                set tName to missing value
                try
                    set tName to name of targetTrack
                end try
                set tArtist to missing value
                try
                    set tArtist to artist of targetTrack
                end try
                set tAlbumArtist to missing value
                try
                    set tAlbumArtist to album artist of targetTrack
                end try
                set tAlbum to missing value
                try
                    set tAlbum to album of targetTrack
                end try
                set tDur to missing value
                try
                    set tDur to duration of targetTrack
                end try
                set tFav to missing value
                try
                    set tFav to favorited of targetTrack
                end try
                set tDateAdded to missing value
                try
                    set tDateAdded to date added of targetTrack
                end try
                set end of rows to {pId, tName, tArtist, tAlbumArtist, tAlbum, tDur, tFav, tDateAdded}
            end if
        end repeat
        return rows
        """)
    }

    static func playlistColumn(_ column: PlaylistColumn) -> String {
        wrap("return get \(column.rawValue) of every user playlist")
    }

    /// 只识别公开词典中可分页读取的 library/user playlist，不猜测其它播放来源。
    static let currentPlaybackSource = wrap("""
    if not (exists current track) then return missing value
    if not (exists current playlist) then return missing value
    set playbackPlaylist to current playlist
    if (class of playbackPlaylist) is library playlist then return {"library"}
    if (class of playbackPlaylist) is user playlist then
        return {"playlist", (persistent ID of playbackPlaylist)}
    end if
    return missing value
    """)

    static func playlistParent(_ id: String) throws -> String {
        try wrap("""
        \(selection(.playlist(id: id)))
        try
            return get persistent ID of parent of targetPlaylist
        on error number errorNumber
            if errorNumber is -1728 then return missing value
            error number errorNumber
        end try
        """)
    }

    static func artwork(persistentID: String, in source: MusicLibrarySource = .library) throws -> String {
        guard SongBinding.isValidPersistentID(persistentID) else { throw MusicLibraryError.invalidRequest }
        let playlist: String
        switch source {
        case .library: playlist = "library playlist 1"
        case let .playlist(id):
            guard SongBinding.isValidPersistentID(id) else { throw MusicLibraryError.invalidRequest }
            playlist = "(first user playlist whose persistent ID is \"\(id)\")"
        }
        // 完整限定的引用只发一次 raw data 查询，不先 get 曲目或计数，减少在途阻塞。
        return wrap("""
        try
            return raw data of artwork 1 of (first track of \(playlist) whose persistent ID is "\(persistentID)")
        on error number errorNumber
            if errorNumber is -1728 then return missing value
            error number errorNumber
        end try
        """)
    }

    static func favorite(persistentID: String, value: Bool, in source: MusicLibrarySource = .library) throws -> String {
        try wrap("""
        \(trackSelection(persistentID, in: source))
        set targetDatabaseID to database ID of targetTrack
        set stableTracks to (tracks whose database ID is targetDatabaseID)
        if (count of stableTracks) is 0 then error number -1728
        set targetTrack to item 1 of stableTracks
        if (persistent ID of targetTrack) is not "\(persistentID)" then error number -1728
        set favorited of targetTrack to \(value ? "true" : "false")
        -- 取消喜爱可能使原歌单成员立即消失；重新从 application 的公开 track 集合定位。
        set stableTracks to (tracks whose database ID is targetDatabaseID)
        if (count of stableTracks) is 0 then error number -1728
        set confirmedTrack to item 1 of stableTracks
        if (persistent ID of confirmedTrack) is not "\(persistentID)" then error number -1728
        return favorited of confirmedTrack
        """)
    }

    private static func isSafeASCIIFileNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value)
            || (0x61...0x7A).contains(scalar.value)
            || (0x30...0x39).contains(scalar.value)
            || scalar == "."
            || scalar == "_"
            || scalar == "-"
    }

    static func isSafePOSIXFilePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              path.lowercased().hasSuffix(".m4a") else {
            return false
        }
        let hasForbiddenScalar = path.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
                || scalar == "\""
                || scalar == "\\"
        }
        guard !hasForbiddenScalar else { return false }
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        guard fileName.count > 4,
              fileName.unicodeScalars.allSatisfy(isSafeASCIIFileNameScalar) else {
            return false
        }
        return true
    }

    static func addAudioFile(posixPath: String) -> String {
        precondition(isSafePOSIXFilePath(posixPath))
        return wrap("""
        set importedFile to (POSIX file "\(posixPath)") as alias
        set addedTrack to (add importedFile to library playlist 1)
        if addedTrack is missing value then error number -1728
        set pId to persistent ID of addedTrack
        set tName to name of addedTrack
        set tArtist to ""
        try
            set tArtist to artist of addedTrack
        end try
        set tAlbumArtist to ""
        try
            set tAlbumArtist to album artist of addedTrack
        end try
        set tAlbum to ""
        try
            set tAlbum to album of addedTrack
        end try
        set tDur to 0
        try
            set tDur to duration of addedTrack
        end try
        set tFav to false
        try
            set tFav to favorited of addedTrack
        end try
        set tLoc to ""
        try
            set locValue to location of addedTrack
            if locValue is not missing value then set tLoc to POSIX path of (locValue as alias)
        end try
        return {pId, tName, tArtist, tAlbumArtist, tAlbum, tDur, tFav, tLoc}
        """, timeoutSeconds: importTimeoutSeconds)
    }

    private static func trackSelection(_ id: String, in source: MusicLibrarySource = .library) throws -> String {
        guard SongBinding.isValidPersistentID(id) else { throw MusicLibraryError.invalidRequest }
        return """
        \(try selection(source))
        set matchedTracks to (tracks of targetPlaylist whose persistent ID is "\(id)")
        if (count of matchedTracks) is 0 then error number -1728
        set targetTrack to item 1 of matchedTracks
        """
    }

    private static func selection(_ source: MusicLibrarySource) throws -> String {
        switch source {
        case .library:
            return "set targetPlaylist to library playlist 1"
        case .playlist(let id):
            guard SongBinding.isValidPersistentID(id) else { throw MusicLibraryError.invalidRequest }
            return """
            set matchedPlaylists to (user playlists whose persistent ID is "\(id)")
            if (count of matchedPlaylists) is 0 then error number -1728
            set targetPlaylist to item 1 of matchedPlaylists
            """
        }
    }

    private static func wrap(_ body: String, timeoutSeconds: Int = eventTimeoutSeconds) -> String {
        """
        if application id "com.apple.Music" is not running then error number -600
        with timeout of \(timeoutSeconds) seconds
            tell application id "com.apple.Music"
                \(body)
            end tell
        end timeout
        """
    }
}

/// 库读取和按歌单上下文点播共用的错误映射；不把系统错误中的用户曲目信息带入日志。
enum MusicLibraryScriptExecution {
    static func execute(_ source: String, cancellation: MusicLibraryCancellation? = nil,
                        checkCancellation: () throws -> Void = {}) throws -> NSAppleEventDescriptor {
        try MusicAppleScriptExecution.withCancellableLock {
            // 请求可能在等其它服务释放 OSA 时取消；获锁后必须重新检查才可发出事件。
            try cancellation?.check()
            try checkCancellation()
            guard let script = NSAppleScript(source: source) else {
                throw MusicScriptFailure.unknown("library:scriptConstruction")
            }
            var errorInfo: NSDictionary?
            let result = script.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                if code == -1728 { throw MusicLibraryError.sourceUnavailable }
                throw MusicScriptErrorMapper.failure(appleEventCode: code, detail: "library")
            }
            return result
        }
    }
}
