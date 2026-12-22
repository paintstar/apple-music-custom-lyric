import Foundation

// domain/lyrics：YRC JSON 制作人元数据行与头部 `[key:val]` / `[offset:]` 元信息解析。

extension YRCParser {

    static func parseJSONMetadataLine(
        _ trimmed: String,
        position: DiagnosticPosition,
        state: inout ParseState
    ) {
        guard let entry = parseJSONMetadataEntry(
            trimmed,
            position: position,
            diagnostics: &state.diagnostics
        ) else {
            return
        }
        recordOrderingWarningIfNeeded(startMs: entry.startMs, position: position, state: &state)
        state.lines.append(LyricLine(startMs: entry.startMs, text: entry.text, endMs: nil, wordSpans: nil))
    }

    /// 解析网易云 JSON 制作人元数据行（`{"t":ms,"c":[{"tx":"..."}]}`）。
    /// 结构非法、时间戳越界或拼接文本为空时记录 warning 诊断并返回 nil，供 YRC 与 LRC 共用。
    static func parseJSONMetadataEntry(
        _ trimmed: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (startMs: Int64, text: String)? {
        guard let root = parseJSONObject(trimmed) else {
            appendInvalidMetadataWarning(
                "YRC JSON 元数据行格式非法，已安全忽略。",
                position: position,
                diagnostics: &diagnostics
            )
            return nil
        }
        guard let startMs = extractMetadataTimestamp(
            from: root,
            position: position,
            diagnostics: &diagnostics
        ) else {
            return nil
        }
        guard let text = extractMetadataText(from: root), !text.isEmpty else {
            appendInvalidMetadataWarning(
                "YRC JSON 元数据行拼接文本为空或结构非法，已安全忽略。",
                position: position,
                diagnostics: &diagnostics
            )
            return nil
        }
        return (startMs: startMs, text: text)
    }

    static func isYRCJSONMetadataLine(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let root = parseJSONObject(trimmed) else {
            return false
        }
        return root["t"] != nil && root["c"] is [Any]
    }

    static func applyMetadataTag(
        key: String,
        value: String,
        position: DiagnosticPosition,
        state: inout ParseState
    ) {
        if key.lowercased() == "offset" {
            if let parsed = LRCTagScanner.parseOffsetMs(value) {
                if state.offsetMs != nil {
                    state.diagnostics.append(
                        LyricDiagnostic(
                            severity: .warning,
                            code: .offsetSuperseded,
                            message: "发现重复 offset 标签：采用最后一个有效值（覆盖第 \(state.lastOffsetLine ?? 0) 行）。",
                            position: position
                        )
                    )
                }
                state.offsetMs = parsed
                state.lastOffsetLine = position.line
            } else {
                state.diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .offsetInvalid,
                        message: "offset 值「\(value)」不是整数毫秒，已忽略。",
                        position: position
                    )
                )
            }
            return
        }
        state.metadata[key, default: []].append(value)
    }

    // MARK: - JSON 辅助

    private static func extractMetadataTimestamp(
        from root: [String: Any],
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> Int64? {
        guard let rawT = root["t"], !(rawT is NSNull),
              let number = rawT as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            appendInvalidMetadataWarning(
                "YRC JSON 元数据行缺少整数时间戳 t，已安全忽略。",
                position: position,
                diagnostics: &diagnostics
            )
            return nil
        }
        if let value = exactInt64(number) {
            guard value >= 0 else {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .timestampOutOfRange,
                        message: "YRC JSON 元数据行时间戳 t 为负值，已安全忽略。",
                        position: position
                    )
                )
                return nil
            }
            return value
        }
        let doubleValue = number.doubleValue
        if !doubleValue.isFinite || doubleValue == doubleValue.rounded(.towardZero) {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .timestampOutOfRange,
                    message: "YRC JSON 元数据行时间戳 t 超出 Int64 毫秒范围，已安全忽略。",
                    position: position
                )
            )
        } else {
            appendInvalidMetadataWarning(
                "YRC JSON 元数据行时间戳 t 不是整数毫秒，已安全忽略。",
                position: position,
                diagnostics: &diagnostics
            )
        }
        return nil
    }

    private static func extractMetadataText(from root: [String: Any]) -> String? {
        guard let entries = root["c"] as? [Any] else { return nil }
        var combined = ""
        for entry in entries {
            guard let item = entry as? [String: Any],
                  let tx = item["tx"] as? String else {
                continue
            }
            combined.append(tx)
        }
        return combined.trimmed()
    }

    private static func appendInvalidMetadataWarning(
        _ message: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) {
        diagnostics.append(
            LyricDiagnostic(
                severity: .warning,
                code: .metadataLineInvalid,
                message: message,
                position: position
            )
        )
    }

    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: []) else {
            return nil
        }
        return object as? [String: Any]
    }

    private static func exactInt64(_ number: NSNumber) -> Int64? {
        switch String(cString: number.objCType) {
        case "c", "i", "s", "l", "q":
            return number.int64Value
        case "C", "I", "S", "L", "Q":
            return Int64(exactly: number.uint64Value)
        case "f", "d":
            return Int64(exactly: number.doubleValue)
        default:
            return nil
        }
    }
}
