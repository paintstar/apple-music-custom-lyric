import Foundation

// domain/lyrics：网易云 YRC 逐字歌词解析器。
// 语法：可选头部 [ti:]/[ar:]/[offset:] 与 JSON 元数据行 {"t":0,"c":[{"tx":"..."}]}，
// 逐字行格式为 [lineStartMs,lineDurMs](wordStartMs,wordDurMs,extra)word...
// 其中 wordStartMs 为曲目绝对毫秒，绝不叠加 lineStartMs。

public enum YRCParser {

    struct ParseState {
        var lines: [LyricLine] = []
        var metadata: [String: [String]] = [:]
        var offsetMs: Int64?
        var lastOffsetLine: Int?
        var maxTimedSoFar: Int64?
        var totalWordSpans: Int = 0
        var diagnostics: [LyricDiagnostic] = []
        var headerStartMsByLineId: [UUID: Int64] = [:]
    }

    struct LineTimingInput {
        var start: SignedInt64ParseResult
        var duration: SignedInt64ParseResult
        var body: String
        var position: DiagnosticPosition
    }

    static func parse(
        rawLines: [String],
        originalText: String,
        filename: String?,
        options: LyricParseOptions
    ) throws -> LyricParseResult {
        var state = ParseState()
        for (index, rawLine) in rawLines.enumerated() {
            try parseLine(rawLine, lineNumber: index + 1, options: options, state: &state)
        }

        let sortedLines = LyricsParser.sortLines(state.lines)
        let document = LyricDocument(
            sourceFormat: .yrc,
            sourceOffsetMs: state.offsetMs ?? 0,
            originalText: LyricRichFormatSupport.storedOriginalText(originalText, format: .yrc, options: options),
            originalFilename: filename,
            metadata: state.metadata,
            lines: sortedLines
        )
        return LyricParseResult(
            document: document,
            diagnostics: state.diagnostics,
            yrcHeaderStartMsByLineId: state.headerStartMsByLineId
        )
    }

    /// 嗅探文本行中是否含网易云 YRC 特征：
    /// `[ms,dur]` 行首伴随前缀三元组 `(wordStartMs,wordDurMs,extra)` 词标签，
    /// 或 JSON 元数据行（`{"t":...,"c":[...]}`）搭配 `[ms,dur]` 行 / `.yrc` 扩展名。
    static func matchesYRC(lines: [String], filename: String?) -> Bool {
        var hasLinePair = false
        var hasYRCWordTag = false
        var hasJSONMetadataLine = false

        for line in lines {
            let trimmed = line.trimmed()
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("{"), isYRCJSONMetadataLine(trimmed) {
                hasJSONMetadataLine = true
                continue
            }
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            if case .pair = LyricRichFormatSupport.parseLineHeaderPair(inner) {
                hasLinePair = true
                let body = String(trimmed[trimmed.index(after: close)...])
                if isYRCTripletBody(body) {
                    hasYRCWordTag = true
                    break
                }
            }
        }
        if hasYRCWordTag { return true }
        if hasJSONMetadataLine && (hasLinePair || hasYRCExtension(filename)) { return true }
        return hasLinePair && hasYRCExtension(filename)
    }

    // MARK: - 单行分发与定时行处理

    private static func parseLine(
        _ rawLine: String,
        lineNumber: Int,
        options: LyricParseOptions,
        state: inout ParseState
    ) throws {
        let trimmed = rawLine.trimmed()
        guard !trimmed.isEmpty else { return }
        let position = DiagnosticPosition(
            line: lineNumber,
            column: 1,
            snippet: String(rawLine.prefix(DiagnosticPosition.snippetLimit))
        )

        if trimmed.hasPrefix("{") {
            parseJSONMetadataLine(trimmed, position: position, state: &state)
            return
        }

        guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else {
            state.lines.append(LyricLine(startMs: nil, text: trimmed))
            return
        }
        let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        let body = String(trimmed[trimmed.index(after: close)...])

        switch LyricRichFormatSupport.parseLineHeaderPair(inner) {
        case .pair(let startResult, let durationResult):
            let input = LineTimingInput(
                start: startResult,
                duration: durationResult,
                body: body,
                position: position
            )
            try parseTimedLine(input, options: options, state: &state)
        case .notAPair:
            if case let .metadata(key, value) = LRCTagScanner.classifyBracket(inner) {
                applyMetadataTag(key: key, value: value, position: position, state: &state)
            } else {
                state.lines.append(LyricLine(startMs: nil, text: trimmed))
            }
        }
    }

    private static func parseTimedLine(
        _ input: LineTimingInput,
        options: LyricParseOptions,
        state: inout ParseState
    ) throws {
        guard let lineRange = resolveLineRange(input, diagnostics: &state.diagnostics) else { return }

        if input.body.trimmed().isEmpty {
            recordOrderingWarningIfNeeded(startMs: lineRange.startMs, position: input.position, state: &state)
            state.lines.append(
                LyricLine(startMs: lineRange.startMs, text: "", endMs: lineRange.endMs, wordSpans: nil)
            )
            return
        }

        guard let bodyResult = scanYRCBody(
            input.body,
            position: input.position,
            diagnostics: &state.diagnostics
        ) else {
            return
        }

        var lineStartMs = lineRange.startMs
        var lineEndMs = lineRange.endMs
        if let spans = bodyResult.wordSpans {
            try enforceWordSpanLimits(spans.count, options: options, totalWordSpans: &state.totalWordSpans)
            if let minWordStart = spans.map(\.startMs).min(), minWordStart < lineStartMs {
                lineStartMs = minWordStart
            }
            if let maxWordEnd = spans.map(\.endMs).max(), maxWordEnd > lineEndMs {
                state.diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .lineEndAdjustedToWordSpan,
                        message: "YRC 末词结束时间晚于行结束时间，已扩展行 endMs。",
                        position: input.position
                    )
                )
                lineEndMs = maxWordEnd
            }
        }

        recordOrderingWarningIfNeeded(startMs: lineStartMs, position: input.position, state: &state)
        let line = LyricLine(
            startMs: lineStartMs,
            text: bodyResult.text,
            endMs: lineEndMs,
            wordSpans: bodyResult.wordSpans
        )
        if lineStartMs < lineRange.startMs {
            state.headerStartMsByLineId[line.id] = lineRange.startMs
        }
        state.lines.append(line)
    }

    private static func resolveLineRange(
        _ input: LineTimingInput,
        diagnostics: inout [LyricDiagnostic]
    ) -> (startMs: Int64, endMs: Int64)? {
        guard case let .valid(lineStartMs) = input.start, lineStartMs >= 0 else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .timestampOutOfRange,
                    message: "YRC 行开始时间非法或为负值，拒绝按 0 毫秒继续。",
                    position: input.position
                )
            )
            return nil
        }
        guard case let .valid(rawDuration) = input.duration else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .timestampOutOfRange,
                    message: "YRC 行持续时长数值溢出，拒绝按 0 毫秒继续。",
                    position: input.position
                )
            )
            return nil
        }
        let clampedDuration: Int64
        if rawDuration < 0 {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .negativeDurationClamped,
                    message: "YRC 行持续时长为负值，已按 0 毫秒裁剪。",
                    position: input.position
                )
            )
            clampedDuration = 0
        } else {
            clampedDuration = rawDuration
        }
        guard let lineEndMs = LRCTagScanner.checkedAdd(lineStartMs, clampedDuration) else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .timestampOutOfRange,
                    message: "YRC 行起止时间之和超出 Int64 毫秒范围。",
                    position: input.position
                )
            )
            return nil
        }
        return (lineStartMs, lineEndMs)
    }

    static func recordOrderingWarningIfNeeded(
        startMs: Int64,
        position: DiagnosticPosition,
        state: inout ParseState
    ) {
        if let maxSeen = state.maxTimedSoFar, startMs < maxSeen {
            state.diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .outOfOrderTimestamps,
                    message: "YRC 时间戳乱序，已按时间稳定排序，不丢行。",
                    position: position
                )
            )
        }
        state.maxTimedSoFar = max(state.maxTimedSoFar ?? startMs, startMs)
    }

    private static func enforceWordSpanLimits(
        _ lineSpanCount: Int,
        options: LyricParseOptions,
        totalWordSpans: inout Int
    ) throws {
        if lineSpanCount > options.maxWordSpansPerLine {
            throw LyricParseError.tooManyWordSpans(limit: options.maxWordSpansPerLine, actual: lineSpanCount)
        }
        totalWordSpans += lineSpanCount
        if totalWordSpans > options.maxTotalWordSpans {
            throw LyricParseError.tooManyWordSpans(limit: options.maxTotalWordSpans, actual: totalWordSpans)
        }
    }

    private static func hasYRCExtension(_ filename: String?) -> Bool {
        filename?.lowercased().hasSuffix(".yrc") == true
    }
}
