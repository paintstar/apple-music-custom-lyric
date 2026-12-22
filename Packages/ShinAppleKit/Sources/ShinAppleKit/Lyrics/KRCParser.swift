import Foundation

// domain/lyrics：明文 KRC（酷狗逐字歌词）核心解析与词标签扫描。
// 语法：[lineStartMs,lineDurMs]<wordOffsetMs,wordDurMs,0>word...

enum KRCParser {

    struct LanguageTagRecord {
        var base64: String
        var position: DiagnosticPosition
    }

    struct ParseState {
        var lines: [LyricLine] = []
        var timedLineIndices: [Int] = []
        var metadata: [String: [String]] = [:]
        var offsetMs: Int64?
        var lastOffsetLine: Int?
        var maxTimedSoFar: Int64?
        var totalWordSpans: Int = 0
        var languageRecords: [LanguageTagRecord] = []
        var diagnostics: [LyricDiagnostic] = []
    }

    private struct LineTimingInput {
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
        applyEmbeddedLanguages(state: &state)

        let sortedLines = LyricsParser.sortLines(state.lines)
        let document = LyricDocument(
            sourceFormat: .krc,
            sourceOffsetMs: state.offsetMs ?? 0,
            originalText: LyricRichFormatSupport.storedOriginalText(originalText, format: .krc, options: options),
            originalFilename: filename,
            metadata: state.metadata,
            lines: sortedLines
        )
        return LyricParseResult(document: document, diagnostics: state.diagnostics)
    }

    /// 嗅探文本行中是否含典型明文 KRC 特征（`[ms,dur]` + `<off,dur,0>` 或 `[language:...]`）。
    static func matchesPlaintextKRC(lines: [String], filename: String?) -> Bool {
        var hasLinePair = false
        var hasKRCWordTag = false
        var hasLanguageHeader = false

        for line in lines {
            let trimmed = line.trimmed()
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { continue }
            let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            if inner.lowercased().hasPrefix("language:") {
                hasLanguageHeader = true
                continue
            }
            if case .pair = LyricRichFormatSupport.parseLineHeaderPair(inner) {
                hasLinePair = true
                let body = String(trimmed[trimmed.index(after: close)...])
                if containsKRCWordTag(in: body) {
                    hasKRCWordTag = true
                    break
                }
            }
        }
        if hasKRCWordTag { return true }
        if hasLanguageHeader && (hasLinePair || hasKRCExtension(filename)) { return true }
        return hasLinePair && hasKRCExtension(filename)
    }

    // MARK: - 单行解析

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
        recordOrderingWarningIfNeeded(startMs: lineRange.startMs, position: input.position, state: &state)

        guard let bodyResult = scanKRCBody(
            input.body,
            lineStartMs: lineRange.startMs,
            position: input.position,
            diagnostics: &state.diagnostics
        ) else {
            return
        }

        var lineEndMs = lineRange.endMs
        if let spans = bodyResult.wordSpans {
            try enforceWordSpanLimits(spans.count, options: options, totalWordSpans: &state.totalWordSpans)
            if let maxWordEnd = spans.map(\.endMs).max(), maxWordEnd > lineEndMs {
                state.diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .lineEndAdjustedToWordSpan,
                        message: "KRC 末词结束时间晚于行结束时间，已扩展行 endMs。",
                        position: input.position
                    )
                )
                lineEndMs = maxWordEnd
            }
        }

        let lineIndex = state.lines.count
        state.lines.append(
            LyricLine(
                startMs: lineRange.startMs,
                text: bodyResult.text,
                endMs: lineEndMs,
                wordSpans: bodyResult.wordSpans
            )
        )
        state.timedLineIndices.append(lineIndex)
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
                    message: "KRC 行开始时间非法或为负值，拒绝按 0 毫秒继续。",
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
                    message: "KRC 行持续时长数值溢出，拒绝按 0 毫秒继续。",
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
                    message: "KRC 行持续时长为负值，已按 0 毫秒裁剪。",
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
                    message: "KRC 行起止时间之和超出 Int64 毫秒范围。",
                    position: input.position
                )
            )
            return nil
        }
        return (lineStartMs, lineEndMs)
    }

    private static func recordOrderingWarningIfNeeded(
        startMs: Int64,
        position: DiagnosticPosition,
        state: inout ParseState
    ) {
        if let maxSeen = state.maxTimedSoFar, startMs < maxSeen {
            state.diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .outOfOrderTimestamps,
                    message: "KRC 时间戳乱序，已按时间稳定排序，不丢行。",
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

    private static func hasKRCExtension(_ filename: String?) -> Bool {
        filename?.lowercased().hasSuffix(".krc") == true
    }
}
