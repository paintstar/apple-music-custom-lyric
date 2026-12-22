import CoreServices
import Foundation
import ShinAppleKit

extension MusicLyricsWriteScript {
    struct ScriptResponse {
        let statusToken: String
        let cloudToken: String
        let payload: String
        let playbackPreservation: MusicLyricsPlaybackPreservation?
    }

    /// 兼容 3 元素（旧单测 mock）与 4 元素（生产静态脚本）描述符。
    static func extractResponse(
        _ descriptor: NSAppleEventDescriptor,
        targetPersistentID: String
    ) throws -> ScriptResponse {
        guard descriptor.descriptorType == typeAEList,
              let items = try? MusicLibraryDescriptorParser.list(descriptor),
              items.count == 3 || items.count == 4,
              let statusToken = MusicLibraryDescriptorParser.text(items[0]),
              let cloudToken = MusicLibraryDescriptorParser.text(items[1]),
              let payload = MusicLibraryDescriptorParser.text(items[2]) else {
            throw MusicScriptFailure.unknown("lyrics:unexpectedResult")
        }
        let preservation: MusicLyricsPlaybackPreservation?
        if items.count == 4 {
            preservation = try MusicLyricsPlaybackPreservation.parse(
                items[3],
                targetPersistentID: targetPersistentID
            )
        } else {
            preservation = nil
        }
        return ScriptResponse(
            statusToken: statusToken,
            cloudToken: cloudToken,
            payload: payload,
            playbackPreservation: preservation
        )
    }

    /// 解析 AppleScript 返回的三元或四元列表为详细写入结果。
    static func parseExecutionResult(
        _ descriptor: NSAppleEventDescriptor,
        persistentID: String,
        expectedLyrics: String
    ) throws -> MusicLyricsWriteExecutionResult {
        let response = try extractResponse(descriptor, targetPersistentID: persistentID)
        let outcome = try parseOutcome(
            statusToken: response.statusToken,
            cloudToken: response.cloudToken,
            payload: response.payload,
            persistentID: persistentID,
            expectedLyrics: expectedLyrics
        )
        return MusicLyricsWriteExecutionResult(
            outcome: outcome,
            playbackPreservation: response.playbackPreservation
        )
    }

    /// 解析 AppleScript 返回的三元或四元列表为写入结果。
    static func parseDescriptor(
        _ descriptor: NSAppleEventDescriptor,
        persistentID: String,
        expectedLyrics: String
    ) throws -> MusicLyricsWriteOutcome {
        try parseExecutionResult(
            descriptor,
            persistentID: persistentID,
            expectedLyrics: expectedLyrics
        ).outcome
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
        case "potential_apple_lyrics":
            return MusicLyricsWriteOutcome(
                persistentID: persistentID,
                status: .skippedPotentialAppleLyrics(cloudStatus: cloudStatus)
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
