import Foundation

/// 字幕转换为 LRC 的结果。
public struct SubtitleConversionResult: Equatable, Sendable {
    public let lrcText: String
    public let lineCount: Int

    public init(lrcText: String, lineCount: Int) {
        self.lrcText = lrcText
        self.lineCount = lineCount
    }
}

/// 纯本地 WebVTT / SubRip 字幕转 LRC 转换器（无 I/O、无子进程、无网络）。
public enum SubtitleToLRCConverter {
    private struct ParsedCue {
        let startMs: Int64
        let endMs: Int64
        let text: String
    }

    /// 将 WebVTT (`.vtt`) 或 SubRip (`.srt`) 字幕文本转换为标准 `[mm:ss.fff]` LRC 文本。
    /// - Parameters:
    ///   - rawSubtitle: 原始字幕内容。
    ///   - trimStartMs: 可选起始裁剪偏移（毫秒）；结束时间 ≤ 此值的 cue 会被滤除，剩余 cue 起点平移为 `max(0, startMs - trimStartMs)`。
    ///   - trimEndMs: 可选结束裁剪偏移（毫秒）；原始起始时间 ≥ 此值的 cue 会被滤除。
    public static func convert(
        _ rawSubtitle: String,
        trimStartMs: Int64? = nil,
        trimEndMs: Int64? = nil
    ) -> SubtitleConversionResult {
        if let trimStartMs, let trimEndMs, trimStartMs >= trimEndMs {
            return SubtitleConversionResult(lrcText: "", lineCount: 0)
        }
        let cues = parseCues(from: rawSubtitle)
        guard !cues.isEmpty else {
            return SubtitleConversionResult(lrcText: "", lineCount: 0)
        }

        var outputLines: [String] = []
        outputLines.reserveCapacity(cues.count)
        var lastEmittedText: String?

        for cue in cues {
            if let trimStartMs, cue.endMs <= trimStartMs {
                continue
            }
            if let trimEndMs, cue.startMs >= trimEndMs {
                continue
            }
            if lastEmittedText == cue.text {
                continue
            }
            let shiftedStartMs: Int64
            if let trimStartMs {
                shiftedStartMs = max(0, cue.startMs - trimStartMs)
            } else {
                shiftedStartMs = max(0, cue.startMs)
            }
            outputLines.append("\(formatLRCTimestamp(shiftedStartMs))\(cue.text)")
            lastEmittedText = cue.text
        }

        guard !outputLines.isEmpty else {
            return SubtitleConversionResult(lrcText: "", lineCount: 0)
        }
        return SubtitleConversionResult(
            lrcText: outputLines.joined(separator: "\n"),
            lineCount: outputLines.count
        )
    }

    /// 将裁剪时间字符串（秒数、`mm:ss`、`hh:mm:ss`，兼容可选小数秒）转为整数毫秒。
    public static func parseTrimTimestampMs(_ raw: String?) -> Int64? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 1:
            return parseSecondsPartMs(parts[0], allowComma: false, requireLessThan60: false)
        case 2:
            guard let minutes = parseNonNegativeInt64(parts[0]),
                  let secondsMs = parseSecondsPartMs(parts[1], allowComma: false, requireLessThan60: true),
                  let minutesMs = checkedMultiply(minutes, 60_000) else {
                return nil
            }
            return checkedAdd(minutesMs, secondsMs)
        case 3:
            guard let hours = parseNonNegativeInt64(parts[0]),
                  let minutes = parseNonNegativeInt64(parts[1]),
                  minutes < 60,
                  let secondsMs = parseSecondsPartMs(parts[2], allowComma: false, requireLessThan60: true),
                  let hoursMs = checkedMultiply(hours, 3_600_000),
                  let minutesMs = checkedMultiply(minutes, 60_000),
                  let hmMs = checkedAdd(hoursMs, minutesMs) else {
                return nil
            }
            return checkedAdd(hmMs, secondsMs)
        default:
            return nil
        }
    }

    /// 将毫秒格式化为标准 `[mm:ss.fff]` LRC 时间标签（分钟可超过 59）。
    public static func formatLRCTimestamp(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        let totalSeconds = clamped / 1_000
        let millis = clamped % 1_000
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        let minuteText = minutes < 10 ? "0\(minutes)" : "\(minutes)"
        let secondText = seconds < 10 ? "0\(seconds)" : "\(seconds)"
        let millisText: String
        if millis < 10 {
            millisText = "00\(millis)"
        } else if millis < 100 {
            millisText = "0\(millis)"
        } else {
            millisText = "\(millis)"
        }
        return "[\(minuteText):\(secondText).\(millisText)]"
    }

    // MARK: - Cue 解析

    private static func parseCues(from rawSubtitle: String) -> [ParsedCue] {
        var text = rawSubtitle
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var cues: [ParsedCue] = []
        var currentTiming: (startMs: Int64, endMs: Int64)?
        var currentLines: [String] = []
        var skippingBlock = false

        func flushCurrentCue() {
            guard let timing = currentTiming else { return }
            let cleaned = cleanCueLines(currentLines)
            if !cleaned.isEmpty {
                cues.append(ParsedCue(startMs: timing.startMs, endMs: timing.endMs, text: cleaned))
            }
            currentTiming = nil
            currentLines.removeAll(keepingCapacity: true)
        }

        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushCurrentCue()
                skippingBlock = false
                continue
            }
            if skippingBlock {
                continue
            }
            if currentTiming == nil, isSkippedBlockHeader(trimmed) {
                skippingBlock = true
                continue
            }
            if let timing = parseCueTimingLine(trimmed) {
                flushCurrentCue()
                currentTiming = timing
                continue
            }
            if currentTiming != nil {
                if isPureDigits(trimmed),
                   index + 1 < lines.count,
                   parseCueTimingLine(lines[index + 1].trimmingCharacters(in: .whitespaces)) != nil {
                    flushCurrentCue()
                    continue
                }
                currentLines.append(lines[index])
            }
        }
        flushCurrentCue()
        return cues
    }

    private static func isSkippedBlockHeader(_ trimmedLine: String) -> Bool {
        let prefixes = ["WEBVTT", "NOTE", "STYLE", "REGION"]
        for prefix in prefixes where trimmedLine == prefix
            || trimmedLine.hasPrefix("\(prefix) ")
            || trimmedLine.hasPrefix("\(prefix)\t") {
            return true
        }
        return false
    }

    private static func parseCueTimingLine(_ trimmedLine: String) -> (startMs: Int64, endMs: Int64)? {
        guard let arrowRange = trimmedLine.range(of: "-->") else { return nil }
        let startToken = trimmedLine[..<arrowRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let afterArrow = trimmedLine[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !startToken.isEmpty, !afterArrow.isEmpty else { return nil }
        let endToken = String(afterArrow.prefix(while: { !$0.isWhitespace }))
        guard let startMs = parseSubtitleTimestampMs(startToken),
              let endMs = parseSubtitleTimestampMs(endToken) else {
            return nil
        }
        return (startMs: startMs, endMs: max(startMs, endMs))
    }

    private static func parseSubtitleTimestampMs(_ token: String) -> Int64? {
        guard !token.isEmpty, !token.hasPrefix("-") else { return nil }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 2:
            guard let minutes = parseNonNegativeInt64(parts[0]),
                  let secondsMs = parseSecondsPartMs(parts[1], allowComma: true, requireLessThan60: true),
                  let minutesMs = checkedMultiply(minutes, 60_000) else {
                return nil
            }
            return checkedAdd(minutesMs, secondsMs)
        case 3:
            guard let hours = parseNonNegativeInt64(parts[0]),
                  let minutes = parseNonNegativeInt64(parts[1]),
                  minutes < 60,
                  let secondsMs = parseSecondsPartMs(parts[2], allowComma: true, requireLessThan60: true),
                  let hoursMs = checkedMultiply(hours, 3_600_000),
                  let minutesMs = checkedMultiply(minutes, 60_000),
                  let hmMs = checkedAdd(hoursMs, minutesMs) else {
                return nil
            }
            return checkedAdd(hmMs, secondsMs)
        default:
            return nil
        }
    }
}

// MARK: - 文本清理与整数时间解析辅助

private extension SubtitleToLRCConverter {

    static func cleanCueLines(_ rawLines: [String]) -> String {
        let cleanedParts: [String] = rawLines.compactMap { line in
            let withoutTags = stripInlineTags(line)
            let decoded = decodeHTMLEntities(withoutTags)
            let collapsed = collapseWhitespace(decoded)
            return collapsed.isEmpty ? nil : collapsed
        }
        return collapseWhitespace(cleanedParts.joined(separator: " "))
    }

    static func stripInlineTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex

        while cursor < text.endIndex {
            if text[cursor] == "<" {
                let nextIndex = text.index(after: cursor)
                if let closeIndex = findTagClose(in: text, from: nextIndex) {
                    let inner = text[nextIndex..<closeIndex]
                    if isInlineTagContent(inner) {
                        cursor = text.index(after: closeIndex)
                        continue
                    }
                }
            }
            output.append(text[cursor])
            cursor = text.index(after: cursor)
        }
        return output
    }

    static func findTagClose(in text: String, from start: String.Index) -> String.Index? {
        var index = start
        while index < text.endIndex {
            let char = text[index]
            if char == ">" { return index }
            if char == "<" { return nil }
            index = text.index(after: index)
        }
        return nil
    }

    static func isInlineTagContent(_ inner: Substring) -> Bool {
        guard let first = inner.first else { return false }
        if isASCIIAlpha(first) {
            return true
        }
        if first == "/" {
            let rest = inner.dropFirst()
            return rest.first.map(isASCIIAlpha) ?? false
        }
        if isASCIIDigit(first), inner.contains(":") {
            return inner.allSatisfy { isASCIIDigit($0) || $0 == ":" || $0 == "." || $0 == "," }
        }
        return false
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex

        while cursor < text.endIndex {
            if text[cursor] == "&",
               let (decoded, afterSemicolon) = matchHTMLEntity(in: text, from: cursor) {
                output.append(decoded)
                cursor = afterSemicolon
                continue
            }
            output.append(text[cursor])
            cursor = text.index(after: cursor)
        }
        return output
    }

    static func matchHTMLEntity(
        in text: String,
        from ampersand: String.Index
    ) -> (String, String.Index)? {
        let start = text.index(after: ampersand)
        var index = start
        var steps = 0
        while index < text.endIndex, steps < 12 {
            let ch = text[index]
            if ch == ";" {
                let entity = text[start..<index]
                guard let resolved = resolveEntity(entity) else { return nil }
                return (resolved, text.index(after: index))
            }
            if ch == "&" || ch.isWhitespace { return nil }
            index = text.index(after: index)
            steps += 1
        }
        return nil
    }

    static func resolveEntity(_ entity: Substring) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39": return "'"
        case "nbsp": return " "
        default:
            guard entity.hasPrefix("#") else { return nil }
            let body = entity.dropFirst()
            let codePoint: UInt32?
            if body.hasPrefix("x") || body.hasPrefix("X") {
                codePoint = UInt32(body.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(body, radix: 10)
            }
            guard let codePoint, codePoint != 0, let scalar = UnicodeScalar(codePoint) else { return nil }
            return scalar.value == 0x00A0 ? " " : String(scalar)
        }
    }

    static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var previousWasSpace = true
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.value == 0x00A0 {
                if !previousWasSpace {
                    result.append(" ")
                    previousWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                previousWasSpace = false
            }
        }
        if result.last == " " {
            result.removeLast()
        }
        return result
    }

    static func parseSecondsPartMs(
        _ part: String,
        allowComma: Bool,
        requireLessThan60: Bool
    ) -> Int64? {
        let separator: Character?
        if part.contains(".") {
            separator = "."
        } else if allowComma, part.contains(",") {
            separator = ","
        } else {
            separator = nil
        }

        let wholePart: String
        let fractionPart: String?
        if let separator {
            let pieces = part.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
            guard pieces.count == 2,
                  !pieces[0].isEmpty,
                  !pieces[1].isEmpty,
                  isPureDigits(pieces[1]) else {
                return nil
            }
            wholePart = pieces[0]
            fractionPart = pieces[1]
        } else {
            wholePart = part
            fractionPart = nil
        }

        guard let seconds = parseNonNegativeInt64(wholePart) else { return nil }
        if requireLessThan60, seconds >= 60 { return nil }
        guard let secondsMs = checkedMultiply(seconds, 1_000) else { return nil }
        let fractionMs = parseFractionMilliseconds(fractionPart)
        return checkedAdd(secondsMs, fractionMs)
    }

    static func parseFractionMilliseconds(_ digits: String?) -> Int64 {
        guard var fraction = digits else { return 0 }
        if fraction.count > 3 {
            fraction = String(fraction.prefix(3))
        }
        var ms: Int64 = 0
        var scale: Int64 = 100
        for char in fraction {
            if let ascii = char.asciiValue, (48...57).contains(ascii) {
                ms += Int64(ascii - 48) * scale
            }
            scale /= 10
        }
        return ms
    }

    static func isPureDigits(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy(isASCIIDigit)
    }

    static func parseNonNegativeInt64(_ digits: String) -> Int64? {
        guard isPureDigits(digits) else { return nil }
        var value: Int64 = 0
        for char in digits {
            guard let ascii = char.asciiValue, (48...57).contains(ascii) else { return nil }
            let (multiplied, mulOverflow) = value.multipliedReportingOverflow(by: 10)
            if mulOverflow { return nil }
            let (added, addOverflow) = multiplied.addingReportingOverflow(Int64(ascii - 48))
            if addOverflow { return nil }
            value = added
        }
        return value
    }

    static func isASCIIDigit(_ char: Character) -> Bool {
        guard let ascii = char.asciiValue else { return false }
        return (48...57).contains(ascii)
    }

    static func isASCIIAlpha(_ char: Character) -> Bool {
        guard let ascii = char.asciiValue else { return false }
        return (65...90).contains(ascii) || (97...122).contains(ascii)
    }

    static func checkedMultiply(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (result, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? nil : result
    }

    static func checkedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64? {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : result
    }
}
