import Foundation

// domain/lyrics：QRC 逐行解析、后缀绝对时间戳状态机与元信息处理。

extension QRCParser {

    private struct WordSuffixMatch {
        var startMs: SignedInt64ParseResult
        var durationMs: SignedInt64ParseResult
        var closeIndex: Int
    }

    static func parseLine(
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

        if input.body.trimmed().isEmpty {
            state.lines.append(
                LyricLine(startMs: lineRange.startMs, text: "", endMs: lineRange.endMs, wordSpans: nil)
            )
            return
        }

        guard let bodyResult = scanQRCBody(
            input.body,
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
                        message: "QRC 末词结束时间晚于行结束时间，已扩展行 endMs。",
                        position: input.position
                    )
                )
                lineEndMs = maxWordEnd
            }
        }

        state.lines.append(
            LyricLine(
                startMs: lineRange.startMs,
                text: bodyResult.text,
                endMs: lineEndMs,
                wordSpans: bodyResult.wordSpans
            )
        )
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
                    message: "QRC 行开始时间非法或为负值，拒绝按 0 毫秒继续。",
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
                    message: "QRC 行持续时长数值溢出，拒绝按 0 毫秒继续。",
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
                    message: "QRC 行持续时长为负值，已按 0 毫秒裁剪。",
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
                    message: "QRC 行起止时间之和超出 Int64 毫秒范围。",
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
                    message: "QRC 时间戳乱序，已按时间稳定排序，不丢行。",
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

    // MARK: - 状态机扫描后缀绝对时间戳 `(\s*-?\d+\s*,\s*-?\d+\s*)`

    private static func scanQRCBody(
        _ body: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (text: String, wordSpans: [LyricWordSpan]?)? {
        let chars = Array(body)
        var pendingWord: [Character] = []
        var lineText = ""
        var spans: [LyricWordSpan] = []
        var hasWordTag = false
        var pos = 0

        while pos < chars.count {
            if chars[pos] == "(", let match = matchQRCWordSuffix(in: chars, from: pos) {
                hasWordTag = true
                guard let resolved = resolveSuffixTiming(
                    match: match,
                    position: position,
                    diagnostics: &diagnostics
                ) else {
                    return nil
                }
                let wordText = String(pendingWord)
                pendingWord.removeAll(keepingCapacity: true)
                let location = lineText.utf16.count
                lineText.append(wordText)
                let length = wordText.utf16.count
                if length > 0 && !wordText.trimmed().isEmpty {
                    spans.append(
                        LyricWordSpan(
                            utf16Location: location,
                            utf16Length: length,
                            startMs: resolved.startMs,
                            endMs: resolved.endMs
                        )
                    )
                }
                pos = match.closeIndex + 1
                continue
            }
            pendingWord.append(chars[pos])
            pos += 1
        }

        if !pendingWord.isEmpty {
            lineText.append(String(pendingWord))
        }
        return hasWordTag ? (lineText, spans.isEmpty ? nil : spans) : (body.trimmed(), nil)
    }

    private static func resolveSuffixTiming(
        match: WordSuffixMatch,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (startMs: Int64, endMs: Int64)? {
        guard let clampedStart = clampSuffixComponent(
            match.startMs, label: "词开始时间", position: position, diagnostics: &diagnostics
        ),
        let clampedDuration = clampSuffixComponent(
            match.durationMs, label: "词持续时长", position: position, diagnostics: &diagnostics
        ) else {
            return nil
        }
        guard let endMs = LRCTagScanner.checkedAdd(clampedStart, clampedDuration) else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .wordTimestampOutOfRange,
                    message: "QRC 词起止时间之和超出 Int64 毫秒范围。",
                    position: position
                )
            )
            return nil
        }
        return (clampedStart, endMs)
    }

    private static func clampSuffixComponent(
        _ parsed: SignedInt64ParseResult,
        label: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> Int64? {
        switch parsed {
        case .valid(let value):
            if value < 0 {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .negativeDurationClamped,
                        message: "QRC \(label)为负值，已按 0 毫秒裁剪。",
                        position: position
                    )
                )
                return 0
            }
            return value
        case .overflow, .invalid:
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .wordTimestampOutOfRange,
                    message: "QRC \(label)数值溢出，拒绝继续解析该行。",
                    position: position
                )
            )
            return nil
        }
    }

    private static func matchQRCWordSuffix(in chars: [Character], from start: Int) -> WordSuffixMatch? {
        guard start < chars.count, chars[start] == "(" else { return nil }
        guard let close = chars[(start + 1)...].firstIndex(of: ")") else { return nil }
        let slice = chars[(start + 1)..<close]
        if slice.contains("(") { return nil }
        let inner = String(slice)
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startResult = LyricRichFormatSupport.parseSignedInt64(String(parts[0]))
        let durResult = LyricRichFormatSupport.parseSignedInt64(String(parts[1]))
        guard startResult != .invalid, durResult != .invalid else { return nil }
        return WordSuffixMatch(startMs: startResult, durationMs: durResult, closeIndex: close)
    }

    static func containsQRCWordSuffix(in body: String) -> Bool {
        let chars = Array(body)
        var pos = 0
        while pos < chars.count {
            if chars[pos] == "(", matchQRCWordSuffix(in: chars, from: pos) != nil {
                return true
            }
            pos += 1
        }
        return false
    }

    private static func applyMetadataTag(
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
}
