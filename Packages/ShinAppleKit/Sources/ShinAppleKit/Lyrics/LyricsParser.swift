import Foundation

// domain/lyrics：歌词导入流水线。
// 字节 → 加密魔数拦截 → 编码校验 → 多格式嗅探分发 → 逐行解析+诊断 → 归一化 → LyricDocument。
// 纯 Swift、无副作用：不访问网络、不依赖任何 SDK / UI / 数据库。
//
// offset 语义是本项目约定，不是 LRC 统一标准：
// 解析出的 offset 原样存入 document.sourceOffsetMs（正值 = 原文件歌词提前），
// 绝不把它加到任何 line.startMs 上；换算只在查询/跳转/导出边界进行。
// 多个 offset 的文档化规则：最后一个有效值生效，被覆盖值产出 warning。
public enum LyricsParser {

    /// 二进制加密 KRC 文件头魔数 `"krc1"`（ASCII）。
    private static let encryptedKRCMagic: [UInt8] = [0x6B, 0x72, 0x63, 0x31]

    /// 解析字节数据并返回文档与诊断。
    /// - Throws: `LyricParseError`（超限/加密二进制格式/空输入/无法解码时，不产出半成品文档）。
    public static func parse(
        _ data: Data,
        filename: String? = nil,
        options: LyricParseOptions = LyricParseOptions()
    ) throws -> LyricParseResult {
        guard data.count <= options.maxBytes else {
            throw LyricParseError.inputTooLarge(limitBytes: options.maxBytes, actualBytes: data.count)
        }
        let bytes = [UInt8](data)
        if bytes.starts(with: encryptedKRCMagic) {
            throw LyricParseError.unsupportedEncryptedFormat(formatName: "KRC")
        }

        let text = try LyricInputDecoding.decode(bytes)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LyricParseError.emptyInput
        }

        // XML 富格式优先嗅探（TTML 解除 10,000 物理换行上限，改为限制产出歌词行数）。
        if isTTMLDocument(text) {
            return try TTMLParser.parse(text: text, filename: filename, options: options)
        }
        if QRCParser.containsQRCXMLWrapper(text) {
            return try QRCParser.parse(text: text, filename: filename, options: options)
        }

        let rawLines = LyricInputDecoding.splitLines(text)
        guard rawLines.count <= options.maxLines else {
            throw LyricParseError.tooManyLines(limit: options.maxLines, actual: rawLines.count)
        }

        // 明文 KRC、网易云 YRC 与裸 QRC 嗅探在 LRC 之前，防止头部 [ti:] 元信息被误判为 LRC。
        if KRCParser.matchesPlaintextKRC(lines: rawLines, filename: filename) {
            return try KRCParser.parse(rawLines: rawLines, originalText: text, filename: filename, options: options)
        }
        if YRCParser.matchesYRC(lines: rawLines, filename: filename) {
            return try YRCParser.parse(rawLines: rawLines, originalText: text, filename: filename, options: options)
        }
        if QRCParser.matchesBareQRC(lines: rawLines, filename: filename) {
            return try QRCParser.parse(text: text, filename: filename, options: options)
        }

        let format = detectLRCOrPlainText(in: rawLines)
        if format == .lrc {
            return try parseLRC(rawLines: rawLines, originalText: text, filename: filename, options: options)
        }

        // 纯文本：所有行 startMs = nil；去掉首尾空白行，保留内部空行作段落分隔。
        let plainLines = normalizePlainText(rawLines).map { LyricLine(startMs: nil, text: $0) }
        let document = LyricDocument(
            sourceFormat: .text,
            sourceOffsetMs: 0,
            originalText: text,
            originalFilename: filename,
            metadata: [:],
            lines: plainLines
        )
        return LyricParseResult(document: document, diagnostics: [])
    }

    /// 按导入的时间戳语法解析方括号内的内容。用于需要精确配对的场景，小数秒需能完整表示为毫秒。
    public static func exactTimestampMilliseconds(inTagContent content: String) -> Int64? {
        guard case let .timestamp(timestamp) = LRCTagScanner.classifyBracket(content),
              case let .success(value) = LRCTagScanner.timestampValue(timestamp),
              !value.fractionTruncated else { return nil }
        return value.ms
    }

    /// 供 QRC XML 内 LRC 回退与主分发共享的 LRC/Enhanced LRC 解析入口。
    static func parseLRC(
        rawLines: [String],
        originalText: String,
        filename: String?,
        options: LyricParseOptions
    ) throws -> LyricParseResult {
        var context = ParseContext()
        for (index, rawLine) in rawLines.enumerated() {
            try parseLRCLine(rawLine, lineNumber: index + 1, options: options, context: &context)
        }
        let document = LyricDocument(
            sourceFormat: .lrc,
            sourceOffsetMs: context.offsetMs ?? 0,
            originalText: originalText,
            originalFilename: filename,
            metadata: context.metadata,
            lines: normalize(context.entries)
        )
        return LyricParseResult(document: document, diagnostics: context.diagnostics)
    }

    /// 对收集完成的行按 `(startMs, 原顺序)` 稳定排序，未打轴行保持原顺序排在末尾。
    static func sortLines(_ lines: [LyricLine]) -> [LyricLine] {
        let entries = lines.enumerated().map { LineEntry(order: $0.offset, line: $0.element) }
        return normalize(entries)
    }

    // MARK: - 解析上下文

    private struct LineEntry {
        var order: Int
        var line: LyricLine
    }

    private struct TimedEntry {
        var startMs: Int64
        var order: Int
        var line: LyricLine
    }

    private struct LineScanState {
        var times: [Int64] = []
        var hasError = false
        var consumedAnyTag = false
    }

    private struct ParseContext {
        var entries: [LineEntry] = []
        var diagnostics: [LyricDiagnostic] = []
        var metadata: [String: [String]] = [:]
        var offsetMs: Int64?
        var lastOffsetLine: Int?
        var maxTimedSoFar: Int64?
        var totalWordSpans: Int = 0

        mutating func appendLine(_ line: LyricLine) {
            entries.append(LineEntry(order: entries.count, line: line))
        }

        mutating func addDiagnostic(
            _ severity: LyricDiagnostic.Severity,
            _ code: LyricDiagnostic.Code,
            _ message: String,
            position: DiagnosticPosition
        ) {
            diagnostics.append(
                LyricDiagnostic(severity: severity, code: code, message: message, position: position)
            )
        }
    }

    // MARK: - 归一化

    private static func normalize(_ entries: [LineEntry]) -> [LyricLine] {
        var timed: [TimedEntry] = []
        var untimed: [LyricLine] = []
        for entry in entries {
            if let ms = entry.line.startMs {
                timed.append(TimedEntry(startMs: ms, order: entry.order, line: entry.line))
            } else {
                untimed.append(entry.line)
            }
        }
        timed.sort { ($0.startMs, $0.order) < ($1.startMs, $1.order) }
        return timed.map(\.line) + untimed
    }

    // MARK: - LRC / Enhanced LRC 行解析

    private enum TagOutcome {
        case consumed
        case plainText
    }

    private static func parseLRCLine(
        _ line: String,
        lineNumber: Int,
        options: LyricParseOptions,
        context: inout ParseContext
    ) throws {
        let chars = Array(line)
        let position = DiagnosticPosition(
            line: lineNumber,
            column: nil,
            snippet: String(line.prefix(DiagnosticPosition.snippetLimit))
        )
        var state = LineScanState()
        var pos = 0

        scanTags: while pos < chars.count {
            while pos < chars.count, LRCTagScanner.isInlineSpace(chars[pos]) {
                pos += 1
            }
            guard pos < chars.count, chars[pos] == "[" else { break }
            guard let close = chars[pos...].firstIndex(of: "]") else { break }
            let inner = String(chars[(pos + 1)..<close])
            let tagPosition = position.with(column: pos + 1)
            switch consumeTag(inner, position: tagPosition, state: &state, context: &context) {
            case .consumed:
                state.consumedAnyTag = true
                pos = close + 1
            case .plainText:
                break scanTags
            }
        }

        guard !state.hasError else { return }
        let rawBody = String(chars[pos...])
        if !state.times.isEmpty {
            let lineInput = EnhancedLRCScanner.LineInput(
                body: rawBody,
                bodyStartColumn: pos + 1,
                leadingTimes: state.times,
                position: position
            )
            let built = try EnhancedLRCScanner.buildLines(
                input: lineInput,
                options: options,
                totalWordSpans: &context.totalWordSpans,
                diagnostics: &context.diagnostics
            )
            for builtLine in built {
                context.appendLine(builtLine)
            }
        } else {
            appendUntimedOrJSONMetadataLine(
                rawBody: rawBody,
                bodyStartColumn: pos + 1,
                consumedAnyTag: state.consumedAnyTag,
                position: position,
                context: &context
            )
        }
    }

    private static func appendUntimedOrJSONMetadataLine(
        rawBody: String,
        bodyStartColumn: Int,
        consumedAnyTag: Bool,
        position: DiagnosticPosition,
        context: inout ParseContext
    ) {
        let trimmedText = rawBody.trimmed()
        guard !trimmedText.isEmpty else { return }
        if !consumedAnyTag, YRCParser.isYRCJSONMetadataLine(trimmedText) {
            let jsonPosition = position.with(column: bodyStartColumn)
            if let entry = YRCParser.parseJSONMetadataEntry(
                trimmedText,
                position: jsonPosition,
                diagnostics: &context.diagnostics
            ) {
                recordTimestampOrder(startMs: entry.startMs, position: jsonPosition, context: &context)
                context.appendLine(LyricLine(startMs: entry.startMs, text: entry.text))
            }
            return
        }
        context.appendLine(LyricLine(startMs: nil, text: trimmedText))
    }

    private static func consumeTag(
        _ inner: String,
        position: DiagnosticPosition,
        state: inout LineScanState,
        context: inout ParseContext
    ) -> TagOutcome {
        switch LRCTagScanner.classifyBracket(inner) {
        case .empty:
            context.addDiagnostic(.warning, .emptyTagIgnored, "忽略空标签「[]」。", position: position)
        case .timestamp(let timestamp):
            applyTimestamp(timestamp, position: position, state: &state, context: &context)
        case .malformedTimestamp:
            state.hasError = true
            context.addDiagnostic(
                .error, .timestampFormatInvalid,
                "无法解析的时间戳「[\(inner.trimmed())]」，拒绝按 0 毫秒继续。",
                position: position
            )
        case .metadata(let key, let value):
            applyMetadata(key: key, value: value, position: position, context: &context)
        case .literal:
            return .plainText
        }
        return .consumed
    }

    private static func applyTimestamp(
        _ timestamp: LRCTimestamp,
        position: DiagnosticPosition,
        state: inout LineScanState,
        context: inout ParseContext
    ) {
        switch LRCTagScanner.timestampValue(timestamp) {
        case .failure(let failure):
            state.hasError = true
            let code: LyricDiagnostic.Code
            let message: String
            switch failure {
            case .secondsOutOfRange(let seconds):
                code = .secondsOutOfRange
                message = "时间戳秒数 \(seconds) 超出 0..<60，拒绝按 0 毫秒继续。"
            case .overflow:
                code = .timestampOutOfRange
                message = "时间戳数值超出可表示范围。"
            }
            context.addDiagnostic(.error, code, message, position: position)
        case .success(let value):
            if value.fractionTruncated {
                context.addDiagnostic(
                    .warning, .fractionDigitsTruncated,
                    "小数秒超过 3 位，已按毫秒精度截断。",
                    position: position
                )
            }
            recordTimestampOrder(startMs: value.ms, position: position, context: &context)
            state.times.append(value.ms)
        }
    }

    private static func recordTimestampOrder(
        startMs: Int64,
        position: DiagnosticPosition,
        context: inout ParseContext
    ) {
        if let maxSeen = context.maxTimedSoFar, startMs < maxSeen {
            context.addDiagnostic(
                .warning, .outOfOrderTimestamps,
                "时间戳乱序（早于此前最大时间），已按时间稳定排序，不丢行。",
                position: position
            )
        }
        context.maxTimedSoFar = max(context.maxTimedSoFar ?? startMs, startMs)
    }

    private static func applyMetadata(
        key: String,
        value: String,
        position: DiagnosticPosition,
        context: inout ParseContext
    ) {
        guard !key.isEmpty else { return }
        if key.lowercased() == "offset" {
            if let parsed = LRCTagScanner.parseOffsetMs(value) {
                if context.offsetMs != nil {
                    context.addDiagnostic(
                        .warning, .offsetSuperseded,
                        "发现重复 offset 标签：按本项目规则采用最后一个有效值（覆盖第 \(context.lastOffsetLine ?? position.line ?? 0) 行的值）。",
                        position: position
                    )
                }
                context.offsetMs = parsed
                context.lastOffsetLine = position.line
            } else {
                context.addDiagnostic(
                    .warning, .offsetInvalid,
                    "offset 值「\(value)」不是整数毫秒，已忽略。",
                    position: position
                )
            }
            return
        }
        context.metadata[key, default: []].append(value)
    }
}

// MARK: - 格式嗅探与纯文本归一化

private extension LyricsParser {

    /// 检测是否为 TTML XML 文档（兼容前置 `<?xml ...?>`、XML 注释与被禁止的 `<!DOCTYPE`）。
    static func isTTMLDocument(_ text: String) -> Bool {
        guard let rootStart = indexAfterXMLProlog(in: text) else { return false }
        let rest = text[rootStart...]
        let loweredPrefix = rest.prefix(10).lowercased()
        if loweredPrefix.hasPrefix("<!doctype") || loweredPrefix.hasPrefix("<!entity") {
            return !QRCParser.containsQRCXMLWrapper(text)
        }
        return startsWithTTElement(rest)
    }

    static func indexAfterXMLProlog(in text: String) -> String.Index? {
        var cursor = text.startIndex
        while cursor < text.endIndex {
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex else { return nil }
            let rest = text[cursor...]
            if rest.hasPrefix("<?"), let endPI = rest.range(of: "?>") {
                cursor = endPI.upperBound
                continue
            }
            if rest.hasPrefix("<!--"), let endComment = rest.range(of: "-->") {
                cursor = endComment.upperBound
                continue
            }
            return cursor
        }
        return nil
    }

    static func startsWithTTElement(_ slice: Substring) -> Bool {
        guard slice.hasPrefix("<tt"),
              let after = slice.index(slice.startIndex, offsetBy: 3, limitedBy: slice.endIndex),
              after < slice.endIndex else {
            return false
        }
        let boundary = slice[after]
        return boundary.isWhitespace || boundary == ">" || boundary == "/" || boundary == ":"
    }

    static func detectLRCOrPlainText(in lines: [String]) -> LyricSourceFormat {
        for line in lines {
            let trimmedLine = line.drop { LRCTagScanner.isInlineSpace($0) }
            guard trimmedLine.first == "[" else { continue }
            let content = String(trimmedLine)
            guard let close = content.firstIndex(of: "]"), close > content.startIndex else { continue }
            let inner = String(content[content.index(after: content.startIndex)..<close])
            switch LRCTagScanner.classifyBracket(inner) {
            case .timestamp, .malformedTimestamp, .metadata:
                return .lrc
            case .empty, .literal:
                continue
            }
        }
        return .text
    }

    static func normalizePlainText(_ rawLines: [String]) -> [String] {
        let trimmedLines = rawLines.map { $0.trimmed() }
        var start = 0
        var end = trimmedLines.count
        while start < end, trimmedLines[start].isEmpty {
            start += 1
        }
        while end > start, trimmedLines[end - 1].isEmpty {
            end -= 1
        }
        return Array(trimmedLines[start..<end])
    }
}
