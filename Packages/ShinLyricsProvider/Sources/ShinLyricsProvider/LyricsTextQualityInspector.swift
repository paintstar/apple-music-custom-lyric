import Foundation

// 歌词文本清洗、预览提取与疑似日语罗马音歌词检测（纯函数，无网络与持久化副作用）。
// 用于在候选展示与多源排序阶段提供歌词预览，并识别整段为拉丁转写日语罗马音的歌词以降低误配权重。

/// 单趟歌词文本质量检查结果（避免对同一份文本重复执行全量正则清洗）。
public struct LyricsTextInspection: Equatable, Sendable {
    public let isSuspectedRomajiLyrics: Bool
    public let preview: String?
    public let tooltipPreview: String?

    public init(
        isSuspectedRomajiLyrics: Bool,
        preview: String?,
        tooltipPreview: String?
    ) {
        self.isSuspectedRomajiLyrics = isSuspectedRomajiLyrics
        self.preview = preview
        self.tooltipPreview = tooltipPreview
    }

    /// 无可用正文行时的默认空结果。
    public static let empty = LyricsTextInspection(
        isSuspectedRomajiLyrics: false,
        preview: nil,
        tooltipPreview: nil
    )
}

/// 在线歌词文本质量检查器。
public enum LyricsTextQualityInspector {

    // MARK: - 固定规则与判定阈值

    /// 默认单行摘要预览最大行数与最大字符数。
    public static let defaultPreviewMaxLines = 2
    public static let defaultPreviewMaxCharacters = 90
    /// 默认悬停多行预览最大行数与最大字符数。
    public static let defaultTooltipMaxLines = 4
    public static let defaultTooltipMaxCharacters = 220

    /// 疑似罗马音检测所需的最小有效正文行数，避免短文本或单句标题误报。
    private static let minimumLineCount = 2
    /// 东亚文字标量绝对数下限（需与 `eastAsianCombinedRatioLimit` 同时满足才短路，避免单行汉字演职员署名误短路）。
    private static let eastAsianScalarCountLimit = 6
    /// 东亚文字标量单独短路占比上限：达到或超过即视为正常东亚文字歌词。
    private static let eastAsianScalarRatioLimit = 0.08
    /// 东亚文字标量达到绝对数下限时的组合占比门槛。
    private static let eastAsianCombinedRatioLimit = 0.03
    /// 非 Hepburn 长音的其他非 ASCII 字母占非东亚字母比例上限（防止误伤欧陆语言）。
    private static let otherNonASCIILetterRatioLimit = 0.03
    /// 疑似罗马音检测所需的最小拉丁词段数。
    private static let minimumTokenCount = 8
    /// 合法日语音节词占比门槛（允许日文歌混入少量英文短语）。
    private static let minimumValidRomajiRatio = 0.72
    /// 排除高频撞车英文短词后的合法罗马音词占比门槛。
    private static let minimumNonEnglishRomajiRatio = 0.45
    /// 高辨识度日语特征词最小命中次数。
    private static let minimumDistinctiveHits = 2
    /// 高辨识度日语特征词最小去重词种数（防止斯瓦希里语等重复出现 1–2 个短助词时误报）。
    private static let minimumDistinctiveUniqueWords = 3
    /// 高辨识度日语特征词占比门槛。
    private static let minimumDistinctiveRatio = 0.12
    /// 按日语动词/形容词尾缀判定特征词的最小词长。
    private static let minimumSuffixWordLength = 5

    /// 纯 LRC 元数据标签行（如 `[ti:...]`, `[ar:...]`, `[offset:...]`）。
    private static let metadataLinePattern = #"^\s*\[[a-zA-Z]+:[^\]]*\]\s*$"#
    /// 常见纯段落标签行（如 `[Intro]`、`[Verse 1: Vocal]`、`[Chorus - A]`、`[Guitar Solo]`），不区分大小写。
    private static let sectionTagPattern =
        #"^\s*\[(?:intro|outro|verse|chorus|pre-chorus|post-chorus|bridge|hook|interlude|"#
        + #"solo|instrumental|refrain|coda|ending|break|rap|spoken|guitar\s+solo|piano\s+solo)"#
        + #"(?:[\s:#-][^\]]*)?\]\s*$"#
    /// 常见制作/演职员署名行（罗马音检测与预览提取时优先跳过，避免署名块干扰判断或占满预览）。
    private static let creditLinePattern =
        #"^\s*(?:作词|作詞|作曲|编曲|編曲|演唱|歌手|制作人|制作|製作|监制|監製|和声|和聲|"#
        + #"吉他|贝斯|貝斯|鼓|键盘|鍵盤|弦乐|弦樂|录音|錄音|混音|母带|母帶|统筹|統籌|"#
        + #"出品|发行|發行|词曲|詞曲|词|詞|曲|OP|SP|Lyrics|Composer|Arranger|Producer|"#
        + #"Vocal|Guitar|Bass|Drums|Mixing|Mastering)\s*[:：]"#
    /// 行首/行内 LRC 时间标签与逐字增强时间标签。
    private static let timestampTagPattern =
        #"\[[0-9]{1,3}:[0-5][0-9](?:[.:][0-9]{1,3})?\]|<[0-9]{1,3}:[0-5][0-9](?:[.:][0-9]{1,3})?>"#

    private static let metadataLineRegex = try? NSRegularExpression(pattern: metadataLinePattern)
    private static let sectionTagRegex = try? NSRegularExpression(
        pattern: sectionTagPattern,
        options: [.caseInsensitive]
    )
    private static let creditLineRegex = try? NSRegularExpression(
        pattern: creditLinePattern,
        options: [.caseInsensitive]
    )
    private static let timestampTagRegex = try? NSRegularExpression(pattern: timestampTagPattern)

    // MARK: - 公开 API

    /// 单趟清洗并同时返回疑似罗马音判定、单行摘要预览与悬停多行预览。
    /// 优先使用 `syncedLyrics`，若清洗后无有效正文行则回退清洗 `plainLyrics`。
    public static func inspect(
        syncedLyrics: String?,
        plainLyrics: String?,
        format: OnlineLyricsPayload.Format? = nil
    ) -> LyricsTextInspection {
        let cleanedLines: [String]
        if let synced = syncedLyrics {
            let syncedLines = extractCleanedLines(from: synced, format: format, limit: nil)
            if !syncedLines.isEmpty {
                cleanedLines = syncedLines
            } else if let plain = plainLyrics {
                cleanedLines = extractCleanedLines(from: plain, format: format, limit: nil)
            } else {
                cleanedLines = []
            }
        } else if let plain = plainLyrics {
            cleanedLines = extractCleanedLines(from: plain, format: format, limit: nil)
        } else {
            cleanedLines = []
        }

        guard !cleanedLines.isEmpty else {
            return .empty
        }

        return LyricsTextInspection(
            isSuspectedRomajiLyrics: isSuspectedJapaneseRomaji(cleanedLines: cleanedLines),
            preview: formatPreview(
                from: cleanedLines,
                maxLines: defaultPreviewMaxLines,
                maxCharacters: defaultPreviewMaxCharacters,
                separator: " / "
            ),
            tooltipPreview: formatPreview(
                from: cleanedLines,
                maxLines: defaultTooltipMaxLines,
                maxCharacters: defaultTooltipMaxCharacters,
                separator: "\n"
            )
        )
    }

    /// 清洗歌词文本：自动识别 TTML / YRC / LRC，统一换行与 BOM、跳过元数据与纯段落标签行、
    /// 剥离时间/富格式标签并过滤空/纯符号间奏占位行。
    public static func extractCleanedLines(from text: String) -> [String] {
        extractCleanedLines(from: text, format: nil, limit: nil)
    }

    /// 按指定格式清洗歌词文本（支持 `.lrc` / `.ttml` / `.yrc`）。
    public static func extractCleanedLines(
        from text: String,
        format: OnlineLyricsPayload.Format
    ) -> [String] {
        extractCleanedLines(from: text, format: format, limit: nil)
    }

    /// 提取单行摘要预览（取前 `maxLines` 行以 `" / "` 拼接，超过 `maxCharacters` 时截断并附加 `"…"`）。
    public static func previewText(
        from text: String?,
        format: OnlineLyricsPayload.Format? = nil,
        maxLines: Int = defaultPreviewMaxLines,
        maxCharacters: Int = defaultPreviewMaxCharacters
    ) -> String? {
        buildPreview(
            from: text,
            format: format,
            maxLines: maxLines,
            maxCharacters: maxCharacters,
            separator: " / "
        )
    }

    /// 提取悬停多行预览（取前 `maxLines` 行以 `"\n"` 拼接，超过 `maxCharacters` 时截断并附加 `"…"`）。
    public static func tooltipPreviewText(
        from text: String?,
        format: OnlineLyricsPayload.Format? = nil,
        maxLines: Int = defaultTooltipMaxLines,
        maxCharacters: Int = defaultTooltipMaxCharacters
    ) -> String? {
        buildPreview(
            from: text,
            format: format,
            maxLines: maxLines,
            maxCharacters: maxCharacters,
            separator: "\n"
        )
    }

    /// 判断歌词文本是否疑似整段为拉丁字母转写的日语罗马音歌词（自动剥离 TTML XML / YRC 标签与 JSON 制作人行）。
    public static func isSuspectedJapaneseRomajiLyrics(_ text: String) -> Bool {
        let cleanedLines = extractCleanedLines(from: text, format: nil, limit: nil)
        return isSuspectedJapaneseRomaji(cleanedLines: cleanedLines)
    }

    /// 按指定格式判断歌词文本是否疑似整段为拉丁字母转写的日语罗马音歌词。
    public static func isSuspectedJapaneseRomajiLyrics(
        _ text: String,
        format: OnlineLyricsPayload.Format
    ) -> Bool {
        let cleanedLines = extractCleanedLines(from: text, format: format, limit: nil)
        return isSuspectedJapaneseRomaji(cleanedLines: cleanedLines)
    }

    // MARK: - 内部辅助逻辑

    private struct ScriptCounts {
        var totalLetters = 0
        var eastAsianLetters = 0
        var otherNonASCIILetters = 0
    }

    private static func extractCleanedLines(
        from text: String,
        format: OnlineLyricsPayload.Format?,
        limit: Int?
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        if let limit, limit <= 0 {
            return []
        }
        let resolvedFormat = resolveFormat(for: text, requested: format)
        switch resolvedFormat {
        case .ttml:
            return extractCleanedTTMLLines(from: text, limit: limit)
        case .yrc:
            return extractCleanedYRCLines(from: text, limit: limit)
        case .lrc:
            return extractCleanedLRCLines(from: text, limit: limit)
        }
    }

    static func extractCleanedLRCLines(from text: String, limit: Int?) -> [String] {
        let normalized = normalizeLineBreaks(in: text)
        var result: [String] = []
        if let limit { result.reserveCapacity(limit) }
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmedRaw = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRaw.isEmpty, !isYRCJSONMetadataLine(trimmedRaw) else { continue }
            let stripped = stripTimestampTags(in: trimmedRaw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isYRCJSONMetadataLine(stripped), shouldKeepCleanedLine(stripped) else { continue }
            result.append(stripped)
            if let limit, result.count >= limit { break }
        }
        return result
    }

    static func normalizeLineBreaks(in text: String) -> String {
        text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    static func shouldKeepCleanedLine(_ line: String) -> Bool {
        !line.isEmpty
            && !matchesMetadataLine(line)
            && !matchesSectionTagLine(line)
            && containsLetterOrNumber(line)
    }

    private static func isSuspectedJapaneseRomaji(cleanedLines: [String]) -> Bool {
        guard cleanedLines.count >= minimumLineCount else { return false }

        let bodyLines = cleanedLines.filter { !matchesCreditLine($0) }
        let targetLines = bodyLines.count >= minimumLineCount ? bodyLines : cleanedLines
        let precomposedLines = targetLines.map(\.precomposedStringWithCanonicalMapping)

        let counts = countScriptScalars(inPrecomposedLines: precomposedLines)
        guard counts.totalLetters > 0 else { return false }
        let eastAsianRatio = Double(counts.eastAsianLetters) / Double(counts.totalLetters)
        if eastAsianRatio >= eastAsianScalarRatioLimit
            || (counts.eastAsianLetters >= eastAsianScalarCountLimit
                && eastAsianRatio >= eastAsianCombinedRatioLimit) {
            return false
        }

        let nonEastAsianLetters = counts.totalLetters - counts.eastAsianLetters
        guard nonEastAsianLetters > 0 else { return false }
        if Double(counts.otherNonASCIILetters) / Double(nonEastAsianLetters) >= otherNonASCIILetterRatioLimit {
            return false
        }

        let tokens = extractLatinTokens(fromPrecomposedLines: precomposedLines)
        guard tokens.count >= minimumTokenCount else { return false }

        var validRomajiCount = 0
        var validNonCommonEnglishCount = 0
        var distinctiveHits = 0
        var distinctiveUniqueWords: Set<String> = []

        for token in tokens {
            guard JapaneseRomajiTransliterator.isValidRomajiWord(token, allowLabialNasalM: true) else {
                continue
            }
            validRomajiCount += 1
            if !isLyricsCommonEnglishWord(token) {
                validNonCommonEnglishCount += 1
                if isDistinctiveJapaneseRomajiWord(token) {
                    distinctiveHits += 1
                    distinctiveUniqueWords.insert(token)
                }
            }
        }

        let totalTokens = Double(tokens.count)
        let validRatio = Double(validRomajiCount) / totalTokens
        let nonEnglishRomajiRatio = Double(validNonCommonEnglishCount) / totalTokens
        let distinctiveRatio = Double(distinctiveHits) / totalTokens

        return validRatio >= minimumValidRomajiRatio
            && nonEnglishRomajiRatio >= minimumNonEnglishRomajiRatio
            && distinctiveHits >= minimumDistinctiveHits
            && distinctiveUniqueWords.count >= minimumDistinctiveUniqueWords
            && distinctiveRatio >= minimumDistinctiveRatio
    }

    private static func buildPreview(
        from text: String?,
        format: OnlineLyricsPayload.Format?,
        maxLines: Int,
        maxCharacters: Int,
        separator: String
    ) -> String? {
        guard let text, maxLines > 0, maxCharacters > 0 else { return nil }
        let lines = extractCleanedLines(from: text, format: format, limit: nil)
        return formatPreview(
            from: lines,
            maxLines: maxLines,
            maxCharacters: maxCharacters,
            separator: separator
        )
    }

    private static func formatPreview(
        from cleanedLines: [String],
        maxLines: Int,
        maxCharacters: Int,
        separator: String
    ) -> String? {
        guard maxLines > 0, maxCharacters > 0, !cleanedLines.isEmpty else { return nil }
        let bodyLines = cleanedLines.filter { !matchesCreditLine($0) }
        let sourceLines = bodyLines.isEmpty ? cleanedLines : bodyLines
        let joined = sourceLines.prefix(maxLines).joined(separator: separator)
        guard joined.count > maxCharacters else { return joined }
        if maxCharacters == 1 { return "…" }
        var truncated = String(joined.prefix(maxCharacters - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while truncated.hasSuffix("/") {
            truncated.removeLast()
            truncated = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return truncated + "…"
    }

    private static func matchesMetadataLine(_ line: String) -> Bool {
        guard let regex = metadataLineRegex else {
            return line.range(of: metadataLinePattern, options: .regularExpression) != nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return regex.firstMatch(in: line, options: [], range: range) != nil
    }

    private static func matchesSectionTagLine(_ line: String) -> Bool {
        guard let regex = sectionTagRegex else {
            return line.range(of: sectionTagPattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return regex.firstMatch(in: line, options: [], range: range) != nil
    }

    private static func matchesCreditLine(_ line: String) -> Bool {
        guard let regex = creditLineRegex else {
            return line.range(of: creditLinePattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return regex.firstMatch(in: line, options: [], range: range) != nil
    }

    static func stripTimestampTags(in line: String) -> String {
        guard let regex = timestampTagRegex else {
            return line.replacingOccurrences(of: timestampTagPattern, with: "", options: .regularExpression)
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return regex.stringByReplacingMatches(in: line, options: [], range: range, withTemplate: "")
    }
}

// MARK: - 字符集统计与拉丁词段提取

extension LyricsTextQualityInspector {

    private static func containsLetterOrNumber(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    private static func containsASCIILetter(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isASCIILetter)
    }

    private static func countScriptScalars(inPrecomposedLines lines: [String]) -> ScriptCounts {
        var counts = ScriptCounts()
        for line in lines {
            for scalar in line.unicodeScalars {
                guard scalar.properties.isAlphabetic else { continue }
                counts.totalLetters += 1
                if JapaneseRomajiTransliterator.isCJKOrKanaOrHangulScalar(scalar) {
                    counts.eastAsianLetters += 1
                } else if isASCIILetter(scalar) || hepburnLongVowelScalars.contains(scalar) {
                    continue
                } else {
                    counts.otherNonASCIILetters += 1
                }
            }
        }
        return counts
    }

    static func extractLatinTokens(from lines: [String]) -> [String] {
        extractLatinTokens(fromPrecomposedLines: lines.map(\.precomposedStringWithCanonicalMapping))
    }

    private static func extractLatinTokens(fromPrecomposedLines lines: [String]) -> [String] {
        var tokens: [String] = []
        for line in lines {
            let normalized = normalizeHepburnLongVowels(line)
            var current = ""
            for char in normalized {
                if isTokenSeparator(char) {
                    appendCleanedToken(&current, to: &tokens)
                } else {
                    current.append(char)
                }
            }
            appendCleanedToken(&current, to: &tokens)
        }
        return tokens
    }

    private static func normalizeHepburnLongVowels(_ text: String) -> String {
        let lowered = text.lowercased()
        var output = ""
        output.reserveCapacity(lowered.count)
        for char in lowered {
            if let replacement = hepburnLongVowelReplacements[char] {
                output.append(replacement)
            } else {
                output.append(char)
            }
        }
        return output
    }

    private static func isApostrophe(_ char: Character) -> Bool {
        char == "'" || char == "’"
    }

    private static func isTokenSeparator(_ char: Character) -> Bool {
        if isApostrophe(char) { return false }
        return char.isWhitespace || char.isPunctuation || char.isSymbol || char == "-"
    }

    private static func appendCleanedToken(_ current: inout String, to tokens: inout [String]) {
        guard !current.isEmpty else { return }
        var token = current
        current = ""

        while let first = token.first, isApostrophe(first) {
            token.removeFirst()
        }
        while let last = token.last, isApostrophe(last) {
            token.removeLast()
        }

        if containsASCIILetter(token) {
            tokens.append(token)
        }
    }

    private static func isLyricsCommonEnglishWord(_ token: String) -> Bool {
        JapaneseRomajiTransliterator.isCommonEnglishWord(token) || lyricsCommonEnglishWords.contains(token)
    }

    private static func isDistinctiveJapaneseRomajiWord(_ token: String) -> Bool {
        if distinctiveJapaneseWords.contains(token) {
            return true
        }
        guard token.count >= minimumSuffixWordLength else { return false }
        return distinctiveJapaneseSuffixes.contains { token.hasSuffix($0) }
    }
}
