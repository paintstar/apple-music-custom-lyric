import Foundation

// domain/lyrics：明文 QRC（QQ 音乐逐字歌词）入口、XML 外壳容错提取与 LRC 自动回退。

enum QRCParser {

    struct ParseState {
        var lines: [LyricLine] = []
        var metadata: [String: [String]] = [:]
        var offsetMs: Int64?
        var lastOffsetLine: Int?
        var maxTimedSoFar: Int64?
        var totalWordSpans: Int = 0
        var diagnostics: [LyricDiagnostic] = []
    }

    struct LineTimingInput {
        var start: SignedInt64ParseResult
        var duration: SignedInt64ParseResult
        var body: String
        var position: DiagnosticPosition
    }

    static func parse(
        text: String,
        filename: String?,
        options: LyricParseOptions
    ) throws -> LyricParseResult {
        let isXMLWrapped = containsQRCXMLWrapper(text)
        let contentText: String
        if isXMLWrapped {
            guard let extracted = extractLyricContentFromXML(text),
                  !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let diagnostic = LyricDiagnostic(
                    severity: .error,
                    code: .xmlParseError,
                    message: "QRC XML 中未找到有效的 LyricContent 歌词内容。",
                    position: DiagnosticPosition(line: 1)
                )
                let document = LyricDocument(
                    sourceFormat: .qrc,
                    originalText: LyricRichFormatSupport.storedOriginalText(text, format: .qrc, options: options),
                    originalFilename: filename,
                    lines: []
                )
                return LyricParseResult(document: document, diagnostics: [diagnostic])
            }
            contentText = extracted
        } else {
            contentText = text
        }

        let contentLines = LyricInputDecoding.splitLines(contentText)
        guard contentLines.count <= options.maxLines else {
            throw LyricParseError.tooManyLines(limit: options.maxLines, actual: contentLines.count)
        }

        // XML 内实为标准 LRC（无 [ms,dur] 行头且有 [mm:ss]）时自动回退走 LRC 解析器。
        if isXMLWrapped && shouldFallbackToLRC(lines: contentLines) {
            return try LyricsParser.parseLRC(
                rawLines: contentLines,
                originalText: text,
                filename: filename,
                options: options
            )
        }

        var state = ParseState()
        for (index, rawLine) in contentLines.enumerated() {
            try parseLine(rawLine, lineNumber: index + 1, options: options, state: &state)
        }

        let sortedLines = LyricsParser.sortLines(state.lines)
        let document = LyricDocument(
            sourceFormat: .qrc,
            sourceOffsetMs: state.offsetMs ?? 0,
            originalText: LyricRichFormatSupport.storedOriginalText(text, format: .qrc, options: options),
            originalFilename: filename,
            metadata: state.metadata,
            lines: sortedLines
        )
        return LyricParseResult(document: document, diagnostics: state.diagnostics)
    }

    /// 检测是否带有 `<QrcInfos>` XML 外壳。
    static func containsQRCXMLWrapper(_ text: String) -> Bool {
        text.range(of: "<QrcInfos", options: .caseInsensitive) != nil
    }

    /// 嗅探裸 QRC 特征：`[ms,dur]` 行首且伴随后缀 `(ms,dur)` 词时间戳（或 `.qrc` 扩展名）。
    static func matchesBareQRC(lines: [String], filename: String?) -> Bool {
        var hasLinePair = false
        for line in lines {
            let trimmed = line.trimmed()
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            if case .pair = LyricRichFormatSupport.parseLineHeaderPair(inner) {
                hasLinePair = true
                let body = String(trimmed[trimmed.index(after: close)...])
                if containsQRCWordSuffix(in: body) {
                    return true
                }
            }
        }
        return hasLinePair && filename?.lowercased().hasSuffix(".qrc") == true
    }

    // MARK: - 容错提取 `<Lyric_1 LyricContent="..."/>`

    /// 容错提取 `LyricContent` 属性值：保留属性内裸换行并单遍反转义 XML 实体。
    static func extractLyricContentFromXML(_ xml: String) -> String? {
        guard let attrRange = xml.range(of: "LyricContent", options: .caseInsensitive) else {
            return nil
        }
        var cursor = attrRange.upperBound
        while cursor < xml.endIndex, xml[cursor].isWhitespace {
            cursor = xml.index(after: cursor)
        }
        guard cursor < xml.endIndex, xml[cursor] == "=" else { return nil }
        cursor = xml.index(after: cursor)
        while cursor < xml.endIndex, xml[cursor].isWhitespace {
            cursor = xml.index(after: cursor)
        }
        guard cursor < xml.endIndex, xml[cursor] == "\"" || xml[cursor] == "'" else { return nil }
        let quote = xml[cursor]
        let valueStart = xml.index(after: cursor)

        guard let valueEnd = findClosingAttributeQuote(in: xml, from: valueStart, quote: quote) else {
            return nil
        }
        let rawValue = String(xml[valueStart..<valueEnd])
        return LyricRichFormatSupport.decodeXMLEntities(rawValue)
    }

    private static func findClosingAttributeQuote(
        in xml: String,
        from start: String.Index,
        quote: Character
    ) -> String.Index? {
        var search = start
        var fallbackQuote: String.Index?
        while search < xml.endIndex {
            if xml[search] == quote {
                if fallbackQuote == nil { fallbackQuote = search }
                if isAttributeTerminatorAfterQuote(in: xml, quoteIndex: search) {
                    return search
                }
            }
            search = xml.index(after: search)
        }
        return fallbackQuote
    }

    private static func isAttributeTerminatorAfterQuote(in xml: String, quoteIndex: String.Index) -> Bool {
        var cursor = xml.index(after: quoteIndex)
        while cursor < xml.endIndex, xml[cursor].isWhitespace {
            cursor = xml.index(after: cursor)
        }
        guard cursor < xml.endIndex else { return true }
        if xml[cursor] == ">" { return true }
        if xml[cursor] == "/" {
            let next = xml.index(after: cursor)
            return next < xml.endIndex && xml[next] == ">"
        }
        if xml[cursor].isLetter || xml[cursor] == "_" {
            while cursor < xml.endIndex,
                  xml[cursor].isLetter || xml[cursor].isNumber || xml[cursor] == "_"
                    || xml[cursor] == "-" || xml[cursor] == ":" {
                cursor = xml.index(after: cursor)
            }
            while cursor < xml.endIndex, xml[cursor].isWhitespace {
                cursor = xml.index(after: cursor)
            }
            return cursor < xml.endIndex && xml[cursor] == "="
        }
        return false
    }

    private static func shouldFallbackToLRC(lines: [String]) -> Bool {
        var hasLRCTimestamp = false
        for line in lines {
            let trimmed = line.trimmed()
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            if case .pair = LyricRichFormatSupport.parseLineHeaderPair(inner) {
                return false
            }
            switch LRCTagScanner.classifyBracket(inner) {
            case .timestamp, .malformedTimestamp:
                hasLRCTimestamp = true
            case .metadata, .empty, .literal:
                continue
            }
        }
        return hasLRCTimestamp
    }
}
