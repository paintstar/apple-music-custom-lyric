import Foundation

// domain/lyrics：YRC 逐字词标签扫描（前缀绝对毫秒三元组 + 容错二元组）。

extension YRCParser {

    private struct WordTagMatch {
        var startMs: SignedInt64ParseResult
        var durationMs: SignedInt64ParseResult
        var closeIndex: Int
    }

    /// 判断 `[ms,dur]` 行正文是否具有典型 YRC 前缀三元组词标签（避免误判 QRC 后缀二元组）。
    static func isYRCTripletBody(_ body: String) -> Bool {
        let chars = Array(body)
        var pos = 0
        while pos < chars.count, LRCTagScanner.isInlineSpace(chars[pos]) {
            pos += 1
        }
        if pos < chars.count, chars[pos] == "(",
           matchYRCWordTag(in: chars, from: pos, allowTwoTuple: false) != nil {
            return true
        }
        guard containsYRCTripletTag(in: chars) else { return false }
        return !QRCParser.containsQRCWordSuffix(in: body)
    }

    /// 扫描 YRC 逐字行正文：`(wordStartMs,wordDurMs,extra)word`（绝对毫秒，容错二元组变体）。
    static func scanYRCBody(
        _ body: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (text: String, wordSpans: [LyricWordSpan]?)? {
        if body.isEmpty { return ("", nil) }
        let chars = Array(body)
        var lineText = ""
        var spans: [LyricWordSpan] = []
        var activeSpanStart: Int64?
        var activeSpanEnd: Int64?
        var activeWord = ""
        var hasWordTag = false
        var pos = 0

        func flushActiveWord() {
            guard !activeWord.isEmpty else { return }
            if !hasWordTag && activeSpanStart == nil && lineText.isEmpty && activeWord.trimmed().isEmpty {
                activeWord = ""
                return
            }
            let location = lineText.utf16.count
            lineText.append(activeWord)
            let length = activeWord.utf16.count
            if let start = activeSpanStart, let end = activeSpanEnd,
               length > 0, !activeWord.trimmed().isEmpty {
                spans.append(
                    LyricWordSpan(utf16Location: location, utf16Length: length, startMs: start, endMs: end)
                )
            }
            activeWord = ""
        }

        while pos < chars.count {
            if chars[pos] == "(", let match = matchYRCWordTag(in: chars, from: pos, allowTwoTuple: true) {
                flushActiveWord()
                hasWordTag = true
                guard let resolved = resolveWordTiming(
                    match: match,
                    position: position,
                    diagnostics: &diagnostics
                ) else {
                    return nil
                }
                activeSpanStart = resolved.startMs
                activeSpanEnd = resolved.endMs
                pos = match.closeIndex + 1
                continue
            }
            activeWord.append(chars[pos])
            pos += 1
        }
        flushActiveWord()

        guard hasWordTag else {
            return (body.trimmed(), nil)
        }
        if spans.isEmpty && lineText.trimmed().isEmpty {
            return ("", nil)
        }
        return (lineText, spans.isEmpty ? nil : spans)
    }

    // MARK: - 词标签匹配与绝对毫秒解析

    private static func containsYRCTripletTag(in chars: [Character]) -> Bool {
        var pos = 0
        while pos < chars.count {
            if chars[pos] == "(", matchYRCWordTag(in: chars, from: pos, allowTwoTuple: false) != nil {
                return true
            }
            pos += 1
        }
        return false
    }

    private static func matchYRCWordTag(
        in chars: [Character],
        from start: Int,
        allowTwoTuple: Bool
    ) -> WordTagMatch? {
        guard start < chars.count, chars[start] == "(" else { return nil }
        guard let close = chars[(start + 1)...].firstIndex(of: ")") else { return nil }
        let slice = chars[(start + 1)..<close]
        if slice.contains("(") { return nil }
        let inner = String(slice)
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3 || (allowTwoTuple && parts.count == 2) else { return nil }

        let startResult = LyricRichFormatSupport.parseSignedInt64(String(parts[0]))
        let durationResult = LyricRichFormatSupport.parseSignedInt64(String(parts[1]))
        guard startResult != .invalid, durationResult != .invalid else { return nil }
        if parts.count == 3, LyricRichFormatSupport.parseSignedInt64(String(parts[2])) == .invalid {
            return nil
        }
        return WordTagMatch(startMs: startResult, durationMs: durationResult, closeIndex: close)
    }

    private static func resolveWordTiming(
        match: WordTagMatch,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (startMs: Int64, endMs: Int64)? {
        guard let clampedStart = clampWordComponent(
            match.startMs, label: "词开始时间", position: position, diagnostics: &diagnostics
        ),
        let clampedDuration = clampWordComponent(
            match.durationMs, label: "词持续时长", position: position, diagnostics: &diagnostics
        ) else {
            return nil
        }
        guard let endMs = LRCTagScanner.checkedAdd(clampedStart, clampedDuration) else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .wordTimestampOutOfRange,
                    message: "YRC 词起止时间之和超出 Int64 毫秒范围。",
                    position: position
                )
            )
            return nil
        }
        return (clampedStart, endMs)
    }

    private static func clampWordComponent(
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
                        message: "YRC \(label)为负值，已按 0 毫秒裁剪。",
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
                    message: "YRC \(label)数值溢出，拒绝继续解析该行。",
                    position: position
                )
            )
            return nil
        }
    }
}
