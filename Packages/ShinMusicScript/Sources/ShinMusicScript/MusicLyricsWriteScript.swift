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
        with timeout of 10 seconds
            tell application id "com.apple.Music"
                set matchedTracks to (tracks of library playlist 1 whose persistent ID is pid)
                if (count of matchedTracks) is 0 then
                    return {"not_found", "unknown", ""}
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
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then
                        error errMsg number errNum
                    end if
                end try
                if allowOverwrite is false then
                    set existingLyrics to ""
                    try
                        set rawExisting to lyrics of targetTrack
                        if rawExisting is not missing value then
                            set existingLyrics to rawExisting as text
                        end if
                    on error errMsg number errNum
                        if errNum is -1743 or errNum is -1712 or errNum is -600 then
                            error errMsg number errNum
                        end if
                        return {"read_error", cloudToken, errNum as text}
                    end try
                    if (length of existingLyrics) > 0 then
                        return {"existing_lyrics", cloudToken, existingLyrics}
                    end if
                end if
                try
                    set lyrics of targetTrack to lyricsText
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then
                        error errMsg number errNum
                    end if
                    return {"write_error", cloudToken, errNum as text}
                end try
                set readBack to ""
                try
                    set rawReadBack to lyrics of targetTrack
                    if rawReadBack is not missing value then
                        set readBack to rawReadBack as text
                    end if
                on error errMsg number errNum
                    if errNum is -1743 or errNum is -1712 or errNum is -600 then
                        error errMsg number errNum
                    end if
                    return {"readback_error", cloudToken, errNum as text}
                end try
                return {"ok", cloudToken, readBack}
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

    /// 在 OSA 串行门内编译静态脚本并通过 Apple Event 传参执行写入与回读。
    static func execute(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation
    ) throws -> MusicLyricsWriteOutcome {
        try execute(
            lyricsText: lyricsText,
            persistentID: persistentID,
            overwriteExisting: overwriteExisting,
            cancellation: cancellation,
            invoke: invokeHandler
        )
    }

    /// 可注入脚本执行器的核心流程（供单测验证空白已有歌词自动重写与前置校验）。
    static func execute(
        lyricsText: String,
        persistentID: String,
        overwriteExisting: Bool,
        cancellation: MusicLibraryCancellation,
        invoke: (String, String, Bool, MusicLibraryCancellation) throws -> NSAppleEventDescriptor
    ) throws -> MusicLyricsWriteOutcome {
        guard SongBinding.isValidPersistentID(persistentID),
              isValidLyricsText(lyricsText) else {
            throw MusicLibraryError.invalidRequest
        }
        try cancellation.check()
        let firstDescriptor = try invoke(persistentID, lyricsText, overwriteExisting, cancellation)
        try cancellation.check()
        let firstResponse = try extractResponse(firstDescriptor)
        // 「音乐」中已有歌词仅含空白或回车时，不视作实质冲突，直接在本次调用中执行覆盖写入与回读校验。
        if !overwriteExisting,
           firstResponse.statusToken == "existing_lyrics",
           normalizeLineEndings(firstResponse.payload).isEmpty {
            try cancellation.check()
            let retryDescriptor = try invoke(persistentID, lyricsText, true, cancellation)
            try cancellation.check()
            return try parseDescriptor(
                retryDescriptor,
                persistentID: persistentID,
                expectedLyrics: lyricsText
            )
        }
        return try parseOutcome(
            statusToken: firstResponse.statusToken,
            cloudToken: firstResponse.cloudToken,
            payload: firstResponse.payload,
            persistentID: persistentID,
            expectedLyrics: lyricsText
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

extension MusicLyricsWriteScript {
    private struct ScriptResponse {
        let statusToken: String
        let cloudToken: String
        let payload: String
    }

    private static func extractResponse(_ descriptor: NSAppleEventDescriptor) throws -> ScriptResponse {
        guard descriptor.descriptorType == typeAEList,
              let items = try? MusicLibraryDescriptorParser.list(descriptor),
              items.count == 3,
              let statusToken = MusicLibraryDescriptorParser.text(items[0]),
              let cloudToken = MusicLibraryDescriptorParser.text(items[1]),
              let payload = MusicLibraryDescriptorParser.text(items[2]) else {
            throw MusicScriptFailure.unknown("lyrics:unexpectedResult")
        }
        return ScriptResponse(statusToken: statusToken, cloudToken: cloudToken, payload: payload)
    }

    /// 解析 AppleScript 返回的三元列表 `{statusToken, cloudToken, payload}`。
    static func parseDescriptor(
        _ descriptor: NSAppleEventDescriptor,
        persistentID: String,
        expectedLyrics: String
    ) throws -> MusicLyricsWriteOutcome {
        let response = try extractResponse(descriptor)
        return try parseOutcome(
            statusToken: response.statusToken,
            cloudToken: response.cloudToken,
            payload: response.payload,
            persistentID: persistentID,
            expectedLyrics: expectedLyrics
        )
    }

    /// 纯函数响应解析：结合状态标记、云状态与写后回读/已有文本判定最终写入结果。
    static func parseOutcome(
        statusToken: String,
        cloudToken: String,
        payload: String,
        persistentID: String,
        expectedLyrics: String
    ) throws -> MusicLyricsWriteOutcome {
        let cloudStatus = parseCloudStatus(cloudToken)
        switch statusToken {
        case "not_found":
            return MusicLyricsWriteOutcome(persistentID: persistentID, status: .trackNotInLibrary)
        case "existing_lyrics":
            if normalizeLineEndings(payload) == normalizeLineEndings(expectedLyrics) {
                return MusicLyricsWriteOutcome(
                    persistentID: persistentID,
                    status: .alreadyUpToDate(cloudStatus: cloudStatus)
                )
            }
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .skippedExistingLyrics(
                    existingPreview: preview(payload),
                    cloudStatus: cloudStatus
                )
            )
        case "write_error":
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .rejectedByMusic(
                    cloudStatus: cloudStatus,
                    detail: sanitizedWriteErrorDetail(payload)
                )
            )
        case "read_error":
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .rejectedByMusic(
                    cloudStatus: cloudStatus,
                    detail: sanitizedReadErrorDetail(payload)
                )
            )
        case "readback_error":
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .rejectedByMusic(
                    cloudStatus: cloudStatus,
                    detail: sanitizedReadbackErrorDetail(payload)
                )
            )
        case "ok":
            if normalizeLineEndings(payload) == normalizeLineEndings(expectedLyrics) {
                return MusicLyricsWriteOutcome(
                    persistentID: persistentID,
                    status: .written(cloudStatus: cloudStatus)
                )
            }
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .rejectedByMusic(
                    cloudStatus: cloudStatus,
                    detail: readbackMismatchDetail
                )
            )
        default:
            throw MusicScriptFailure.unknown("lyrics:unexpectedResult")
        }
    }

    /// 仅接受纯 ASCII 整数错误码，避免把原始脚本文本或歌词回显给界面。
    static func parseNumericErrorCode(_ payload: String) -> Int? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let digits: Substring = (trimmed.hasPrefix("-") || trimmed.hasPrefix("+"))
            ? trimmed.dropFirst()
            : trimmed[...]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(trimmed)
    }

    private static func sanitizedWriteErrorDetail(_ payload: String) -> String {
        guard let code = parseNumericErrorCode(payload) else {
            return "「音乐」拒绝写入自定义歌词"
        }
        if code == -10006 {
            return "「音乐」拒绝修改此曲目的自定义歌词（可能受 Apple Music 订阅或只读权限限制，错误码 -10006）"
        }
        return "「音乐」拒绝写入自定义歌词（错误码 \(code)）"
    }

    private static func sanitizedReadErrorDetail(_ payload: String) -> String {
        guard let code = parseNumericErrorCode(payload) else {
            return "无法读取「音乐」中此曲目的现有歌词，已取消写入以防误覆盖"
        }
        return "无法读取「音乐」中此曲目的现有歌词，已取消写入以防误覆盖（错误码 \(code)）"
    }

    private static func sanitizedReadbackErrorDetail(_ payload: String) -> String {
        guard let code = parseNumericErrorCode(payload) else {
            return "写入后无法从「音乐」回读校验自定义歌词"
        }
        return "写入后无法从「音乐」回读校验自定义歌词（错误码 \(code)）"
    }

    /// 将固定 ASCII 云状态 token 映射为领域枚举。
    static func parseCloudStatus(_ token: String) -> MusicTrackCloudStatus {
        switch token {
        case "uploaded": return .uploaded
        case "matched": return .matched
        case "purchased": return .purchased
        case "subscription": return .subscription
        case "not_uploaded": return .notUploaded
        case "ineligible": return .ineligible
        default: return .unknown
        }
    }

    /// 统一换行符（`\r\n` 与 `\r` 转为 `\n`）并去除首尾空白换行。
    static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 截取已有歌词预览，超长时保留前 120 字符并附加省略号。
    static func preview(_ text: String, maxLength: Int = existingPreviewMaxLength) -> String {
        let normalized = normalizeLineEndings(text)
        guard normalized.count > maxLength else { return normalized }
        return String(normalized.prefix(maxLength)) + "…"
    }
}
