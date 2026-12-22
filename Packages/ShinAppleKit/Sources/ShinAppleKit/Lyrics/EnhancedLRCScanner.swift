import Foundation

// domain/lyrics：增强型 LRC（Enhanced LRC）行内 `<mm:ss.ff>` 逐字标签扫描与多行首展开。
// 复用 LRCTagScanner 严格整数毫秒换算；不合法/非时间戳的 `<...>` 保留在正文文本中。

enum EnhancedLRCScanner {

    struct LineOutput {
        var text: String
        var endMs: Int64?
        var wordSpans: [LyricWordSpan]?
    }

    struct RawToken {
        var text: String
        var startMs: Int64?
        var column: Int?
    }

    struct LineInput {
        var body: String
        var bodyStartColumn: Int
        var leadingTimes: [Int64]
        var position: DiagnosticPosition
    }

    /// 针对单个或多个行首时间戳，解析增强型 LRC 正文并产出对应 `LyricLine` 列表。
    /// - Note: 不含任何有效 `<mm:ss...>` 行内时间戳时，与标准 LRC 行为 100% 一致。
    static func buildLines(
        input: LineInput,
        options: LyricParseOptions,
        totalWordSpans: inout Int,
        diagnostics: inout [LyricDiagnostic]
    ) throws -> [LyricLine] {
        guard !input.leadingTimes.isEmpty else { return [] }
        let scanned = scanInlineTokens(
            body: input.body,
            bodyStartColumn: input.bodyStartColumn,
            position: input.position,
            diagnostics: &diagnostics
        )
        guard scanned.hasValidInlineTag else {
            let trimmed = input.body.trimmed()
            return input.leadingTimes.map { LyricLine(startMs: $0, text: trimmed) }
        }

        let anchorMs = input.leadingTimes[0]
        let baseOutput = assembleLine(
            tokens: scanned.tokens,
            closingTagMs: scanned.closingTagMs,
            lineStartMs: anchorMs,
            position: input.position,
            diagnostics: &diagnostics
        )
        if let spans = baseOutput.wordSpans, spans.count > options.maxWordSpansPerLine {
            throw LyricParseError.tooManyWordSpans(limit: options.maxWordSpansPerLine, actual: spans.count)
        }

        var lines: [LyricLine] = []
        lines.reserveCapacity(input.leadingTimes.count)
        for (idx, lineStartMs) in input.leadingTimes.enumerated() {
            let instanceOutput: LineOutput
            if idx == 0 {
                instanceOutput = baseOutput
            } else {
                instanceOutput = shiftedOutput(
                    baseOutput,
                    fromAnchorMs: anchorMs,
                    toLineStartMs: lineStartMs,
                    position: input.position,
                    diagnostics: &diagnostics
                )
            }
            if let spans = instanceOutput.wordSpans {
                totalWordSpans += spans.count
                if totalWordSpans > options.maxTotalWordSpans {
                    throw LyricParseError.tooManyWordSpans(
                        limit: options.maxTotalWordSpans,
                        actual: totalWordSpans
                    )
                }
            }
            lines.append(
                LyricLine(
                    startMs: lineStartMs,
                    text: instanceOutput.text,
                    endMs: instanceOutput.endMs,
                    wordSpans: instanceOutput.wordSpans
                )
            )
        }
        return lines
    }

    // MARK: - 行内标签词法扫描

    private struct ScanResult {
        var tokens: [RawToken]
        var closingTagMs: Int64?
        var hasValidInlineTag: Bool
    }

    private static func scanInlineTokens(
        body: String,
        bodyStartColumn: Int,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> ScanResult {
        let chars = Array(body)
        var tokens: [RawToken] = []
        var currentText = ""
        var currentStartMs: Int64?
        var currentColumn: Int?
        var hasValidTag = false
        var pos = 0

        while pos < chars.count {
            if chars[pos] == "<", let close = chars[(pos + 1)...].firstIndex(of: ">") {
                let inner = String(chars[(pos + 1)..<close])
                if let tagValue = validInlineTimestamp(inner) {
                    hasValidTag = true
                    let tagColumn = bodyStartColumn + pos
                    if tagValue.fractionTruncated {
                        diagnostics.append(
                            LyricDiagnostic(
                                severity: .warning,
                                code: .fractionDigitsTruncated,
                                message: "行内词时间戳小数秒超过 3 位，已按毫秒精度截断。",
                                position: position.with(column: tagColumn)
                            )
                        )
                    }
                    if !currentText.isEmpty || currentStartMs != nil {
                        tokens.append(
                            RawToken(text: currentText, startMs: currentStartMs, column: currentColumn)
                        )
                    }
                    currentText = ""
                    currentStartMs = tagValue.ms
                    currentColumn = tagColumn
                    pos = close + 1
                    continue
                }
            }
            currentText.append(chars[pos])
            pos += 1
        }

        var closingTagMs: Int64?
        if hasValidTag {
            if currentText.trimmed().isEmpty, let trailingMs = currentStartMs {
                // 行尾闭合 `<mm:ss.ff>`（其后仅余空白或空串）：作为末词与整行 endMs。
                closingTagMs = trailingMs
            } else if !currentText.isEmpty || currentStartMs != nil {
                tokens.append(RawToken(text: currentText, startMs: currentStartMs, column: currentColumn))
            }
        }
        return ScanResult(tokens: tokens, closingTagMs: closingTagMs, hasValidInlineTag: hasValidTag)
    }

    /// 仅接受合法的 LRC 时间戳形状与值；不合法或非时间戳返回 nil（由调用方按正文保留）。
    private static func validInlineTimestamp(_ inner: String) -> TimestampValue? {
        guard case let .timestamp(timestamp) = LRCTagScanner.classifyBracket(inner),
              case let .success(value) = LRCTagScanner.timestampValue(timestamp) else {
            return nil
        }
        return value
    }

    // MARK: - 组装逐字 Span 与行尾 endMs

    private static func assembleLine(
        tokens: [RawToken],
        closingTagMs: Int64?,
        lineStartMs: Int64,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> LineOutput {
        var lineText = ""
        var spans: [LyricWordSpan] = []

        for (index, token) in tokens.enumerated() {
            let wordStartMs = token.startMs ?? lineStartMs
            let nextTagMs: Int64?
            if index + 1 < tokens.count {
                nextTagMs = tokens[index + 1].startMs
            } else {
                nextTagMs = closingTagMs
            }

            let wordEndMs: Int64
            if let nextMs = nextTagMs {
                if nextMs < wordStartMs {
                    diagnostics.append(
                        LyricDiagnostic(
                            severity: .warning,
                            code: .negativeDurationClamped,
                            message: "增强型 LRC 词结束时间早于词开始时间，已按 0 毫秒持续时长裁剪。",
                            position: position.with(column: token.column)
                        )
                    )
                    wordEndMs = wordStartMs
                } else {
                    wordEndMs = nextMs
                }
            } else {
                wordEndMs = wordStartMs
            }

            let utf16Location = lineText.utf16.count
            lineText.append(token.text)
            let utf16Length = token.text.utf16.count
            if utf16Length > 0 && !token.text.trimmed().isEmpty {
                spans.append(
                    LyricWordSpan(
                        utf16Location: utf16Location,
                        utf16Length: utf16Length,
                        startMs: wordStartMs,
                        endMs: wordEndMs
                    )
                )
            }
        }

        let trimmed = LyricRichFormatSupport.trimTextAndSpans(lineText, spans: spans.isEmpty ? nil : spans)
        var resolvedEndMs: Int64?
        if let closingMs = closingTagMs {
            if closingMs < lineStartMs {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .negativeDurationClamped,
                        message: "增强型 LRC 行尾闭合时间早于行首时间，已裁剪至行首时间。",
                        position: position
                    )
                )
                resolvedEndMs = lineStartMs
            } else {
                resolvedEndMs = closingMs
            }
        }
        if let maxWordEnd = trimmed.spans?.map(\.endMs).max(),
           let currentEnd = resolvedEndMs,
           maxWordEnd > currentEnd {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .lineEndAdjustedToWordSpan,
                    message: "末词结束时间晚于行尾闭合时间，已扩展行 endMs。",
                    position: position
                )
            )
            resolvedEndMs = maxWordEnd
        }
        return LineOutput(text: trimmed.text, endMs: resolvedEndMs, wordSpans: trimmed.spans)
    }

    /// 多行首时间戳展开：按 `lineStartMs - anchorMs` 刚性平移逐字时间与行尾时间；
    /// 若发生负时间、溢出或与展开行起点冲突，则安全降级为行级时间并产出警告。
    private static func shiftedOutput(
        _ base: LineOutput,
        fromAnchorMs anchorMs: Int64,
        toLineStartMs targetStartMs: Int64,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> LineOutput {
        let (delta, deltaOverflow) = targetStartMs.subtractingReportingOverflow(anchorMs)
        guard !deltaOverflow else {
            return dropWordSpansOnConflict(base, position: position, diagnostics: &diagnostics)
        }

        var shiftedEndMs: Int64?
        if let baseEnd = base.endMs {
            guard let candidate = LRCTagScanner.checkedAdd(baseEnd, delta),
                  candidate >= targetStartMs else {
                return dropWordSpansOnConflict(base, position: position, diagnostics: &diagnostics)
            }
            shiftedEndMs = candidate
        }

        var shiftedSpans: [LyricWordSpan]?
        if let baseSpans = base.wordSpans {
            var mapped: [LyricWordSpan] = []
            mapped.reserveCapacity(baseSpans.count)
            for span in baseSpans {
                guard let newStart = LRCTagScanner.checkedAdd(span.startMs, delta),
                      let newEnd = LRCTagScanner.checkedAdd(span.endMs, delta),
                      newStart >= 0,
                      newEnd >= newStart else {
                    return dropWordSpansOnConflict(base, position: position, diagnostics: &diagnostics)
                }
                mapped.append(
                    LyricWordSpan(
                        utf16Location: span.utf16Location,
                        utf16Length: span.utf16Length,
                        startMs: newStart,
                        endMs: newEnd
                    )
                )
            }
            shiftedSpans = mapped
        }

        return LineOutput(text: base.text, endMs: shiftedEndMs, wordSpans: shiftedSpans)
    }

    private static func dropWordSpansOnConflict(
        _ base: LineOutput,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> LineOutput {
        diagnostics.append(
            LyricDiagnostic(
                severity: .warning,
                code: .wordSpansDroppedOnMultiTimestamp,
                message: "多行首时间戳展开后的逐字时间存在冲突或越界，对应行已降级为行级时间。",
                position: position
            )
        )
        return LineOutput(text: base.text, endMs: nil, wordSpans: nil)
    }
}
