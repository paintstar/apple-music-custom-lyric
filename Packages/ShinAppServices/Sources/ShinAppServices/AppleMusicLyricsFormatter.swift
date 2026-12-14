import Foundation
import ShinAppleKit

// MARK: - Apple Music 自定义歌词纯文本排版格式器
//
// 无状态纯函数（不执行 I/O、不依赖 UI 或播放系统），严格只读取权威 `document.lines`，
// 绝不读取 `document.originalText`，绝不输出 LRC 时间轴或内部 UI 标记（如「· 待复核」）。
// 排版针对 iPhone / Mac 端「音乐」App 静态歌词阅读体验优化：
// - 纯单行条目紧凑衔接，保留文档显式段落空行；
// - 含注音或译文的多行条目内部紧密拼接、条目之间自动空行成组。

/// Apple Music 自定义歌词纯文本格式化结果。
public struct AppleMusicLyricsFormatResult: Sendable, Equatable {
    /// 面向 Apple Music 自定义歌词字段的纯文本；无正文内容时为空字符串。
    public let text: String
    /// 实际输出的正文歌词条目数（不含空行）。
    public let renderedLineCount: Int
    /// 实际包含的注音行数。
    public let includedPronunciationCount: Int
    /// 实际包含的译文行数。
    public let includedTranslationCount: Int

    public init(
        text: String,
        renderedLineCount: Int,
        includedPronunciationCount: Int,
        includedTranslationCount: Int
    ) {
        self.text = text
        self.renderedLineCount = renderedLineCount
        self.includedPronunciationCount = includedPronunciationCount
        self.includedTranslationCount = includedTranslationCount
    }
}

/// 将本地 `LyricDocument` 排版为适合写入 Apple Music 自定义歌词的纯文本。
public enum AppleMusicLyricsFormatter {
    /// 默认译文语言代码（简体中文）。
    public static let defaultTranslationLanguage = "zh-Hans"

    private struct FormattedEntry {
        let lines: [String]

        var isMultiLine: Bool { lines.count > 1 }
        var text: String { lines.joined(separator: "\n") }
    }

    /// 按指定排版模式将文档 `lines` 格式化为纯文本。
    public static func format(
        document: LyricDocument,
        format: AppleMusicLyricsFormat,
        translationLanguage: String = defaultTranslationLanguage
    ) -> AppleMusicLyricsFormatResult {
        let needsTranslation = format == .originalAndTranslation
            || format == .originalPronunciationAndTranslation
        let preparedLines = document.lines.map { line in
            (original: cleanLyricText(line.text), line: line)
        }
        let effectiveTranslationLanguage = needsTranslation
            ? resolveTranslationLanguage(in: preparedLines, preferred: translationLanguage)
            : nil

        var chunks: [String] = []
        var previousEntry: FormattedEntry?
        var pendingBlankLine = false
        var renderedLineCount = 0
        var includedPronunciationCount = 0
        var includedTranslationCount = 0

        for (original, line) in preparedLines {
            if original.isEmpty {
                if previousEntry != nil {
                    pendingBlankLine = true
                }
                continue
            }

            var entryLines = [original]

            if format == .originalPronunciationAndTranslation,
               let rawPronunciation = line.pronunciation?.text {
                let pronunciation = cleanLyricText(rawPronunciation)
                if !pronunciation.isEmpty {
                    entryLines.append(pronunciation)
                    includedPronunciationCount += 1
                }
            }

            if let language = effectiveTranslationLanguage,
               let rawTranslation = line.translations[language]?.text {
                let translation = cleanLyricText(rawTranslation)
                if !translation.isEmpty {
                    entryLines.append(translation)
                    includedTranslationCount += 1
                }
            }

            let entry = FormattedEntry(lines: entryLines)
            if let previous = previousEntry {
                let separator = (pendingBlankLine || previous.isMultiLine || entry.isMultiLine) ? "\n\n" : "\n"
                chunks.append(separator)
            }
            chunks.append(entry.text)
            previousEntry = entry
            pendingBlankLine = false
            renderedLineCount += 1
        }

        guard renderedLineCount > 0 else {
            return AppleMusicLyricsFormatResult(
                text: "",
                renderedLineCount: 0,
                includedPronunciationCount: 0,
                includedTranslationCount: 0
            )
        }

        return AppleMusicLyricsFormatResult(
            text: chunks.joined(),
            renderedLineCount: renderedLineCount,
            includedPronunciationCount: includedPronunciationCount,
            includedTranslationCount: includedTranslationCount
        )
    }

    /// 若文档存在 `preferred` 语言的非空译文则优先使用；否则按字典序稳定回退到第一个非空译文语言键。
    private static func resolveTranslationLanguage(
        in lines: [(original: String, line: LyricLine)],
        preferred: String
    ) -> String? {
        var fallbackLanguage: String?
        for entry in lines where !entry.original.isEmpty {
            for (language, translation) in entry.line.translations {
                guard !cleanLyricText(translation.text).isEmpty else { continue }
                if language == preferred {
                    return preferred
                }
                if let current = fallbackLanguage {
                    if language < current {
                        fallbackLanguage = language
                    }
                } else {
                    fallbackLanguage = language
                }
            }
        }
        return fallbackLanguage
    }

    /// 规范换行、剥离非法控制字符与残留的 LRC 时间戳标签，剔除内部空白子行并裁剪首尾空白。
    static func cleanLyricText(_ raw: String) -> String {
        let sanitized = stripDisallowedControlCharacters(from: raw)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{0085}", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        let cleanedLines = sanitized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { subline -> String? in
                let stripped = stripLRCTimestamps(fromLine: subline)
                    .trimmingCharacters(in: .whitespaces)
                return stripped.isEmpty ? nil : stripped
            }
        return cleanedLines.joined(separator: "\n")
    }

    /// 剥离 `\0` 及除 `\t`、`\n`、`\r` 外的 C0 / DEL 控制字符（`0x00...0x08`、`0x0B`、`0x0C`、`0x0E...0x1F`、`0x7F`）。
    private static func stripDisallowedControlCharacters(from text: String) -> String {
        guard text.unicodeScalars.contains(where: isDisallowedControlScalar) else {
            return text
        }
        let filtered = text.unicodeScalars.filter { !isDisallowedControlScalar($0) }
        return String(String.UnicodeScalarView(filtered))
    }

    private static func isDisallowedControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        if value == 0x09 || value == 0x0A || value == 0x0D {
            return false
        }
        return value <= 0x1F || value == 0x7F
    }

    /// 剥离残留的 LRC 时间标签并保留 `[Chorus]`、`[副歌]`、`[12:30]`、`[2024:05]` 等非时间戳方括号文本。
    static func stripLRCTimestamps(from text: String) -> String {
        guard text.contains("[") || text.contains("<") else {
            return text
        }
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { stripLRCTimestamps(fromLine: $0) }
            .joined(separator: "\n")
    }

    /// 按单行剥离时间标签：行首连续 `[...]` 允许 `[mm:ss]`，行内 `[...]` 须含小数秒或双冒号两位百分秒；
    /// 增强尖括号 `<mm:ss(.ff|:ff)>` 维持全行识别，所有标签均限制分钟数最多 3 位。
    private static func stripLRCTimestamps(fromLine line: Substring) -> String {
        guard line.contains("[") || line.contains("<") else {
            return String(line)
        }
        var output = ""
        output.reserveCapacity(line.count)
        var index = line.startIndex

        var leadingCursor = index
        while leadingCursor < line.endIndex, line[leadingCursor].isWhitespace {
            leadingCursor = line.index(after: leadingCursor)
        }
        var afterLeadingTags = leadingCursor
        while afterLeadingTags < line.endIndex, line[afterLeadingTags] == "[" {
            guard let tagEnd = findTimestampTagEnd(
                in: line,
                from: afterLeadingTags,
                closing: "]",
                requireFraction: false
            ) else {
                break
            }
            afterLeadingTags = tagEnd
        }
        if afterLeadingTags > leadingCursor {
            index = afterLeadingTags
        }

        while index < line.endIndex {
            let character = line[index]
            if character == "[" || character == "<" {
                let closing: Character = character == "[" ? "]" : ">"
                let requireFraction = (character == "[")
                if let tagEnd = findTimestampTagEnd(
                    in: line,
                    from: index,
                    closing: closing,
                    requireFraction: requireFraction
                ) {
                    index = tagEnd
                    continue
                }
            }
            output.append(character)
            index = line.index(after: index)
        }
        return output
    }

    /// 若 `start` 处是一个合法 LRC 时间标签，返回闭合符之后的索引；否则返回 nil。
    private static func findTimestampTagEnd(
        in text: Substring,
        from start: String.Index,
        closing: Character,
        requireFraction: Bool
    ) -> String.Index? {
        let openChar = text[start]
        var cursor = text.index(after: start)
        while cursor < text.endIndex {
            let current = text[cursor]
            if current == closing {
                let body = text[text.index(after: start)..<cursor]
                guard isLRCTimestampBody(body, requireFraction: requireFraction) else { return nil }
                return text.index(after: cursor)
            }
            if current == openChar || current == "\n" {
                return nil
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    /// 判断括号内容是否为 LRC 时间戳：`1~3 位分钟:两位秒(.小数秒|:两位百分秒)?`，秒数须在 00...59。
    private static func isLRCTimestampBody(_ raw: Substring, requireFraction: Bool) -> Bool {
        let body = raw.trimmingCharacters(in: .whitespaces)
        guard let colon = body.firstIndex(of: ":") else { return false }
        let minutes = body[..<colon]
        let remainder = body[body.index(after: colon)...]
        guard !minutes.isEmpty, minutes.count <= 3, minutes.allSatisfy(isASCIIDigit) else {
            return false
        }

        let seconds: Substring
        if let fractionSep = remainder.firstIndex(where: { $0 == "." || $0 == ":" }) {
            seconds = remainder[..<fractionSep]
            let fraction = remainder[remainder.index(after: fractionSep)...]
            guard !fraction.isEmpty, fraction.allSatisfy(isASCIIDigit) else { return false }
            if remainder[fractionSep] == ":", fraction.count != 2 {
                return false
            }
        } else {
            guard !requireFraction else { return false }
            seconds = remainder
        }

        guard seconds.count == 2,
              seconds.allSatisfy(isASCIIDigit),
              let secondsValue = Int(seconds),
              (0..<60).contains(secondsValue) else {
            return false
        }
        return true
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (48...57).contains(ascii)
    }
}
