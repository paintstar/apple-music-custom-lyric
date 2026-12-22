import Foundation
import ShinAppleKit

// 富格式歌词（TTML XML 与网易云 YRC）正文提取扩展。
// 用于在疑似罗马音检测与候选预览之前剥离 XML 标签、内嵌注音/译文轨道、
// YRC 行头/词时间标签与 JSON 制作人元数据行，避免富格式语法符号误伤罗马音判定。

extension LyricsTextQualityInspector {

    private static let ttmlMaxInspectBytes = 2 * 1024 * 1024
    private static let yrcLineHeaderPattern = #"^\s*\[[+-]?[0-9]+,[+-]?[0-9]+\]"#
    private static let yrcWordTagPattern = #"\([+-]?[0-9]+,[+-]?[0-9]+(?:,[+-]?[0-9]+)?\)"#
    private static let yrcLineHeaderRegex = try? NSRegularExpression(pattern: yrcLineHeaderPattern)
    private static let yrcWordTagRegex = try? NSRegularExpression(pattern: yrcWordTagPattern)

    private static let ttmlHeadRegex = try? NSRegularExpression(
        pattern: #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?(?:head|metadata)\b[\s\S]*?</(?:[A-Za-z_][A-Za-z0-9_-]*:)?(?:head|metadata)>"#,
        options: [.caseInsensitive]
    )
    private static let ttmlAnnotationSpanRegex = try? NSRegularExpression(
        pattern: #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?span\b[^>]*\b(?:x-roman|x-translation)\b[^>]*>"#
            + #"[\s\S]*?</(?:[A-Za-z_][A-Za-z0-9_-]*:)?span>"#,
        options: [.caseInsensitive]
    )
    private static let ttmlLineBreakRegex = try? NSRegularExpression(
        pattern: #"</(?:[A-Za-z_][A-Za-z0-9_-]*:)?(?:p|div)>|<(?:[A-Za-z_][A-Za-z0-9_-]*:)?br\b[^>]*/?>"#,
        options: [.caseInsensitive]
    )
    private static let xmlTagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#)

    static func resolveFormat(
        for text: String,
        requested: OnlineLyricsPayload.Format?
    ) -> OnlineLyricsPayload.Format {
        if let requested {
            return requested
        }
        if looksLikeTTML(text) {
            return .ttml
        }
        if looksLikeYRC(text) {
            return .yrc
        }
        return .lrc
    }

    static func extractCleanedTTMLLines(from text: String, limit: Int?) -> [String] {
        let normalized = normalizeLineBreaks(in: text)
        let upper = normalized.uppercased()
        if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
            return []
        }

        let data = Data(normalized.utf8)
        if data.count <= ttmlMaxInspectBytes {
            var options = LyricParseOptions()
            options.maxBytes = ttmlMaxInspectBytes
            if let parsed = try? LyricsParser.parse(data, filename: "inspect.ttml", options: options),
               parsed.document.sourceFormat == .ttml,
               !parsed.document.lines.isEmpty {
                return filterLines(parsed.document.lines.map(\.text), limit: limit)
            }
        }

        // 片段或不完整 XML 回退：剥离 head/metadata、内嵌译文与注音 span 以及 XML 标签后按段落提取。
        let stripped = stripTTMLFallback(normalized)
        let candidates = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return filterLines(candidates, limit: limit)
    }

    static func extractCleanedYRCLines(from text: String, limit: Int?) -> [String] {
        let normalized = normalizeLineBreaks(in: text)
        var result: [String] = []
        if let limit {
            result.reserveCapacity(limit)
        }
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isYRCJSONMetadataLine(trimmed) else { continue }
            var stripped = replaceMatches(in: trimmed, regex: yrcLineHeaderRegex, with: "")
            stripped = replaceMatches(in: stripped, regex: yrcWordTagRegex, with: "")
            stripped = stripTimestampTags(in: stripped)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard shouldKeepCleanedLine(stripped) else { continue }
            result.append(stripped)
            if let limit, result.count >= limit {
                break
            }
        }
        return result
    }

    // MARK: - 内部嗅探与剥离辅助

    private static func looksLikeTTML(_ text: String) -> Bool {
        let trimmed = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<") else { return false }
        let ttPattern = #"<(?:[A-Za-z_][A-Za-z0-9_-]*:)?tt[\s>/:]"#
        return trimmed.range(of: ttPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func looksLikeYRC(_ text: String) -> Bool {
        let normalized = normalizeLineBreaks(in: text)
        var sawJSONMeta = false
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if isYRCJSONMetadataLine(trimmed) {
                sawJSONMeta = true
                continue
            }
            if OnlineLyricsPayload.containsTimedLine(in: trimmed, format: .yrc) {
                if let regex = yrcWordTagRegex {
                    let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                    if regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                        return true
                    }
                }
                if sawJSONMeta {
                    return true
                }
            }
        }
        return false
    }

    static func isYRCJSONMetadataLine(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["c"] is [Any] else {
            return false
        }
        return object["t"] != nil
    }

    private static func filterLines(_ lines: [String], limit: Int?) -> [String] {
        var result: [String] = []
        if let limit {
            result.reserveCapacity(limit)
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard shouldKeepCleanedLine(trimmed) else { continue }
            result.append(trimmed)
            if let limit, result.count >= limit {
                break
            }
        }
        return result
    }

    private static func stripTTMLFallback(_ text: String) -> String {
        var working = replaceMatches(in: text, regex: ttmlHeadRegex, with: "\n")
        working = replaceMatches(in: working, regex: ttmlAnnotationSpanRegex, with: "")
        working = replaceMatches(in: working, regex: ttmlLineBreakRegex, with: "\n")
        working = replaceMatches(in: working, regex: xmlTagRegex, with: "")
        return decodeBasicXMLEntities(working)
    }

    private static func decodeBasicXMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression?,
        with template: String
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
