import CoreServices
import Foundation
import ShinAppleKit

/// 安全静态 AppleScript 自定义歌词写入器。
///
/// 安全约束：
/// - 脚本源码完全为静态常量，绝不将歌词文本、曲目名或 persistent ID 拼接进脚本；
/// - 所有参数通过 AppleScript subroutine Apple Event 参数列表传递；
/// - 执行前校验 persistent ID 白名单、NUL 字符、非纯空白与歌词字节上限，并在写后强制回读校验；
/// - 脚本错误仅返回数字错误码并映射为固定脱敏中文文案，绝不透传原始 errMsg。
enum MusicLyricsWriteScript {
    /// 写入歌词文本的安全 UTF-8 字节上限（256 KiB）。
    static let maxLyricsUTF8Bytes = 256 * 1_024
    /// 已有歌词预览最大字符数。
    static let existingPreviewMaxLength = 120
    /// 静态 AppleScript handler 名称。
    static let handlerName = "write_track_lyrics"

    /// AppleScript subroutine 事件常量（ASRegistry / AEDataModel）。
    static let kASAppleScriptSuite: OSType = 0x6173_6372 // 'ascr'
    static let kASSubroutineEvent: OSType = 0x7073_6272 // 'psbr'
    static let keyASSubroutineName: OSType = 0x736E_616D // 'snam'
    static let keyDirectObject: OSType = 0x2D2D_2D2D // '----'

    /// 写后回读不匹配时的统一提示。
    static let readbackMismatchDetail =
        "「音乐」未保留写入的自定义歌词（该曲目可能受 Apple Music 订阅/曲库歌词策略限制）"

    /// 完全静态的 AppleScript handler 源码，禁止任何运行期字符串拼接。
    static let handlerSource: String = """
    on write_track_lyrics(pid, lyricsText, allowOverwrite)
        if application id "com.apple.Music" is not running then error number -600
        set emptyPlayback to {"none", "", "stopped", -1.0, -1.0, "none", "", "unknown"}
        with timeout of 10 seconds
            tell application id "com.apple.Music"
                set matchedTracks to (tracks of library playlist 1 whose persistent ID is pid)
                if (count of matchedTracks) is 0 then
                    return {"not_found", "unknown", "", emptyPlayback}
                end if
                set targetTrack to item 1 of matchedTracks
                set cloudToken to "unknown"
                try
                    set cs to cloud status of targetTrack
                    if cs is uploaded then
                        set cloudToken to "uploaded"
                    else if cs is matched then
                        set cloudToken to "matched"
                    else if cs is purchased then
                        set cloudToken to "purchased"
                    else if cs is subscription then
                        set cloudToken to "subscription"
                    else if cs is (not uploaded) then
                        set cloudToken to "not_uploaded"
                    else if cs is ineligible then
                        set cloudToken to "ineligible"
                    end if
                on error number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                end try
                if allowOverwrite is false then
                    set existingLyrics to ""
                    try
                        set rawExisting to lyrics of targetTrack
                        if rawExisting is not missing value then
                            set existingLyrics to rawExisting as text
                        end if
                    on error number errNum
                        if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                        return {"read_error", cloudToken, errNum as text, emptyPlayback}
                    end try
                    if (length of existingLyrics) > 0 then
                        return {"existing_lyrics", cloudToken, existingLyrics, emptyPlayback}
                    end if
                    if cloudToken is not "uploaded" and cloudToken is not "not_uploaded" and cloudToken is not "ineligible" then
                        return {"potential_apple_lyrics", cloudToken, "", emptyPlayback}
                    end if
                end if
                set hadActiveTrack to false
                set activePID to ""
                set priorState to "stopped"
                set priorPosition to -1.0
                set priorDuration to -1.0
                set priorPlaylistKind to "none"
                set priorPlaylistPID to ""
                set priorShuffle to "unknown"
                set pausedForWrite to false
                try
                    if exists current track then
                        set curTrack to current track
                        set activePID to persistent ID of curTrack
                        if activePID is not "" then
                            set hadActiveTrack to true
                            set ps to player state
                            if ps is playing then
                                set priorState to "playing"
                            else if ps is paused then
                                set priorState to "paused"
                            else if ps is stopped then
                                set priorState to "stopped"
                            end if
                            try
                                set rawPos to player position
                                if rawPos is not missing value then set priorPosition to rawPos as real
                            on error number errNum
                                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                            end try
                            try
                                set rawDur to duration of curTrack
                                if rawDur is not missing value then set priorDuration to rawDur as real
                            on error number errNum
                                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                            end try
                            try
                                if exists current playlist then
                                    set cp to current playlist
                                    if (class of cp) is library playlist then
                                        set priorPlaylistKind to "library"
                                    else if (class of cp) is user playlist then
                                        set priorPlaylistKind to "user"
                                        set priorPlaylistPID to persistent ID of cp
                                    end if
                                end if
                            on error number errNum
                                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                            end try
                            try
                                if shuffle enabled then
                                    set priorShuffle to "true"
                                else
                                    set priorShuffle to "false"
                                end if
                            on error number errNum
                                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                            end try
                        end if
                    end if
                on error number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                end try
                if hadActiveTrack and activePID is pid and priorState is "playing" then
                    try
                        pause
                        set pausedForWrite to true
                    on error number errNum
                        if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                    end try
                end if
                set writeStatus to "ok"
                set writePayload to ""
                try
                    set lyrics of targetTrack to lyricsText
                on error number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                    set writeStatus to "write_error"
                    set writePayload to errNum as text
                end try
                if writeStatus is "ok" then
                    try
                        set rawReadBack to lyrics of targetTrack
                        if rawReadBack is not missing value then
                            set writePayload to rawReadBack as text
                        end if
                    on error number errNum
                        if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                        set writeStatus to "readback_error"
                        set writePayload to errNum as text
                    end try
                end if
                set playbackAction to "none"
                if hadActiveTrack and (priorState is "playing" or priorState is "paused") then
                    set postActivePID to ""
                    set postStopped to false
                    try
                        if exists current track then set postActivePID to persistent ID of current track
                        if player state is stopped then set postStopped to true
                    on error number errNum
                        if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                        set postActivePID to ""
                        set postStopped to true
                    end try
                    if postActivePID is activePID and postStopped is false then
                        if pausedForWrite is true then
                            try
                                play
                                set playbackAction to "resumed"
                            on error number errNum
                                if errNum is -1743 or errNum is -1712 or errNum is -600 then error number errNum
                                set playbackAction to "dropped"
                            end try
                        else
                            set playbackAction to "intact"
                        end if
                    else if postActivePID is "" or postStopped is true then
                        set playbackAction to "dropped"
                    else
                        set playbackAction to "changed"
                    end if
                end if
                set playbackInfo to {playbackAction, activePID, priorState, priorPosition, priorDuration, ¬
                    priorPlaylistKind, priorPlaylistPID, priorShuffle}
                return {writeStatus, cloudToken, writePayload, playbackInfo}
            end tell
        end timeout
    end write_track_lyrics
    """

    /// 校验待写入歌词文本：非纯空白、不含 NUL 字符且未超过 UTF-8 字节上限。
    static func isValidLyricsText(_ lyricsText: String) -> Bool {
        lyricsText.utf8.count <= maxLyricsUTF8Bytes
            && !lyricsText.unicodeScalars.contains { $0.value == 0 }
            && !normalizeLineEndings(lyricsText).isEmpty
    }
}

extension MusicLyricsWriteScript {
    /// 在 OSA 串行门内编译静态脚本并通过 Apple Event 传参执行写入与回读。
    static func execute(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteOutcome {
        try executeDetailed(
            lyricsText: lyricsText,
            persistentID: persistentID,
            overwriteExisting: overwriteExisting,
            cancellation: cancellation
        ).outcome
    }

    /// 可注入脚本执行器的核心流程（供单测验证空白已有歌词自动重写与前置校验）。
    static func execute(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation,
        invoke: (String, String, Bool, MusicLibraryCancellation) throws -> NSAppleEventDescriptor
    ) throws -> MusicLyricsWriteOutcome {
        try executeDetailed(
            lyricsText: lyricsText,
            persistentID: persistentID,
            overwriteExisting: overwriteExisting,
            cancellation: cancellation,
            invoke: invoke
        ).outcome
    }

    /// 执行静态脚本写入并返回包含写前/写后播放保护上下文的详细结果。
    static func executeDetailed(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteExecutionResult {
        try executeDetailed(
            lyricsText: lyricsText,
            persistentID: persistentID,
            overwriteExisting: overwriteExisting,
            cancellation: cancellation,
            invoke: invokeHandler
        )
    }

    /// 可注入脚本执行器的详细写入流程（同时返回播放状态保护信息）。
    static func executeDetailed(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation,
        invoke: (String, String, Bool, MusicLibraryCancellation) throws -> NSAppleEventDescriptor
    ) throws -> MusicLyricsWriteExecutionResult {
        guard SongBinding.isValidPersistentID(persistentID),
              isValidLyricsText(lyricsText) else {
            throw MusicLibraryError.invalidRequest
        }
        try cancellation.check()
        let firstDescriptor = try invoke(persistentID, lyricsText, overwriteExisting, cancellation)
        try cancellation.check()
        let firstResponse = try extractResponse(firstDescriptor, targetPersistentID: persistentID)
        // 「音乐」中已有歌词仅含空白或回车时，不视作已有自定义歌词冲突；
        // 但若曲目可能自带 Apple 官方歌词，绝不能静默以 overwriteExisting: true 重试覆盖。
        if !overwriteExisting,
           firstResponse.statusToken == "existing_lyrics",
           normalizeLineEndings(firstResponse.payload).isEmpty {
            let cloudStatus = parseCloudStatus(firstResponse.cloudToken)
            if cloudStatus.mayHaveAppleOfficialLyrics {
                return MusicLyricsWriteExecutionResult(
                    outcome: MusicLyricsWriteOutcome(
                        persistentID: persistentID,
                        status: .skippedPotentialAppleLyrics(cloudStatus: cloudStatus)
                    ),
                    playbackPreservation: firstResponse.playbackPreservation
                )
            }
            try cancellation.check()
            let retryDescriptor = try invoke(persistentID, lyricsText, true, cancellation)
            try cancellation.check()
            return try parseExecutionResult(
                retryDescriptor,
                persistentID: persistentID,
                expectedLyrics: lyricsText
            )
        }
        let outcome = try parseOutcome(
            statusToken: firstResponse.statusToken,
            cloudToken: firstResponse.cloudToken,
            payload: firstResponse.payload,
            persistentID: persistentID,
            expectedLyrics: lyricsText
        )
        return MusicLyricsWriteExecutionResult(
            outcome: outcome,
            playbackPreservation: firstResponse.playbackPreservation
        )
    }

    private static func invokeHandler(
        persistentID: String,
        lyricsText: String,
        allowOverwrite: Bool,
        cancellation: MusicLibraryCancellation
    ) throws -> NSAppleEventDescriptor {
        let event = makeSubroutineEvent(
            persistentID: persistentID,
            lyricsText: lyricsText,
            allowOverwrite: allowOverwrite
        )
        return try MusicAppleScriptExecution.withCancellableLock {
            try cancellation.check()
            guard let script = NSAppleScript(source: handlerSource) else {
                throw MusicScriptFailure.unknown("lyrics:scriptConstruction")
            }
            var compileError: NSDictionary?
            guard script.compileAndReturnError(&compileError), compileError == nil else {
                let code = (compileError?[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                throw MusicScriptErrorMapper.failure(appleEventCode: code, detail: "lyrics:compile")
            }
            try cancellation.check()
            var errorInfo: NSDictionary?
            let descriptor = script.executeAppleEvent(event, error: &errorInfo)
            if let errorInfo {
                let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                throw MusicScriptErrorMapper.failure(appleEventCode: code, detail: "lyrics")
            }
            return descriptor
        }
    }

    /// 构造调用 `write_track_lyrics(pid, lyricsText, allowOverwrite)` 的 Apple Event 描述符。
    static func makeSubroutineEvent(
        persistentID: String,
        lyricsText: String,
        allowOverwrite: Bool
    ) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: NSAppleEventDescriptor.currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(
            NSAppleEventDescriptor(string: handlerName),
            forKeyword: AEKeyword(keyASSubroutineName)
        )
        let parameters = NSAppleEventDescriptor.list()
        parameters.insert(NSAppleEventDescriptor(string: persistentID), at: 1)
        parameters.insert(NSAppleEventDescriptor(string: lyricsText), at: 2)
        parameters.insert(NSAppleEventDescriptor(boolean: allowOverwrite), at: 3)
        event.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
        return event
    }
}
