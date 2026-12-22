import Foundation

// domain/lyrics：TTMLXMLCollector 的字符归集、帧闭合、缓冲刷新与时间属性解析。

struct TTMLTimingResult {
    var beginMs: Int64?
    var endMs: Int64?
    var hasError: Bool
}

extension TTMLXMLCollector {

    func handleFoundCharacters(_ string: String) {
        let lastIndex = stack.count - 1
        switch stack[lastIndex] {
        case .sidecarSpan(let isBg, var text):
            if !(string.allSatisfy({ $0.isWhitespace }) && (string.contains("\n") || string.contains("\r"))) {
                text.append(string)
            }
            stack[lastIndex] = .sidecarSpan(isBackground: isBg, text: text)
        case .sidecarText(var buffer):
            buffer.directBuffer.append(string)
            stack[lastIndex] = .sidecarText(buffer)
        default:
            appendCharactersToNearestTarget(string)
        }
    }

    func handleEndFrame(_ popped: Frame, parser: XMLParser) {
        switch popped {
        case .wordSpan(let startMs, let endMs, let hasError, let text):
            finishWordSpan(startMs: startMs, endMs: endMs, hasError: hasError, text: text, parser: parser)
        case .inlineTranslation(let lang, let forBg, let text):
            finishInlineTranslation(lang: lang, forBackground: forBg, text: text)
        case .inlineRoman(let lang, let forBg, let text):
            finishInlineRoman(lang: lang, forBackground: forBg, text: text)
        case .backgroundSpan(var bgBuilder):
            bgBuilder.flushDirectChunk()
            attachBackgroundBuilder(bgBuilder, parser: parser)
        case .paragraph(var collected):
            collected.main.flushDirectChunk()
            paragraphs.append(collected)
        case .sidecarSpan(let isBg, let text):
            attachSidecarSpan(isBackground: isBg, text: text)
        case .sidecarText(let buffer):
            finishSidecarText(buffer)
        default:
            break
        }
    }

    // MARK: - 帧闭合

    private func finishWordSpan(
        startMs: Int64?,
        endMs: Int64?,
        hasError: Bool,
        text: String,
        parser: XMLParser
    ) {
        guard let vocalIndex = nearestVocalFrameIndex() else { return }
        if hasError {
            markVocalError(at: vocalIndex)
            return
        }
        guard let start = startMs else {
            appendRawTextToVocal(text, at: vocalIndex)
            return
        }
        appendWordToVocal(text, startMs: start, endMs: endMs ?? start, at: vocalIndex, parser: parser)
    }

    private func finishInlineTranslation(lang: String?, forBackground: Bool, text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let entry = TTMLInlineTranslation(lang: lang, text: cleaned)
        if forBackground, let bgIndex = nearestBackgroundFrameIndex(),
           case .backgroundSpan(var bg) = stack[bgIndex] {
            bg.translations.append(entry)
            stack[bgIndex] = .backgroundSpan(bg)
        } else if let pIndex = nearestParagraphFrameIndex(),
                  case .paragraph(var collected) = stack[pIndex] {
            collected.main.translations.append(entry)
            stack[pIndex] = .paragraph(collected)
        }
    }

    private func finishInlineRoman(lang: String?, forBackground: Bool, text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let entry = TTMLInlineRoman(lang: lang, text: cleaned)
        if forBackground, let bgIndex = nearestBackgroundFrameIndex(),
           case .backgroundSpan(var bg) = stack[bgIndex] {
            if bg.roman == nil { bg.roman = entry }
            stack[bgIndex] = .backgroundSpan(bg)
        } else if let pIndex = nearestParagraphFrameIndex(),
                  case .paragraph(var collected) = stack[pIndex] {
            if collected.main.roman == nil { collected.main.roman = entry }
            stack[pIndex] = .paragraph(collected)
        }
    }

    private func attachBackgroundBuilder(_ bgBuilder: TTMLVocalBuilder, parser: XMLParser) {
        guard let pIndex = nearestParagraphFrameIndex() else { return }
        estimatedLineCount += 1
        if estimatedLineCount > options.maxLines {
            limitError = .tooManyLines(limit: options.maxLines, actual: estimatedLineCount)
            parser.abortParsing()
            return
        }
        if case .paragraph(var collected) = stack[pIndex] {
            collected.backgrounds.append(bgBuilder)
            stack[pIndex] = .paragraph(collected)
        }
    }

    private func attachSidecarSpan(isBackground: Bool, text: String) {
        guard !text.isEmpty else { return }
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            switch stack[idx] {
            case .sidecarSpan(let parentIsBg, var parentText):
                parentText.append(text)
                stack[idx] = .sidecarSpan(isBackground: parentIsBg, text: parentText)
                return
            case .sidecarText(var buffer):
                if isBackground {
                    if !buffer.bgText.isEmpty, !buffer.pendingBgGap.isEmpty {
                        buffer.bgText.append(buffer.pendingBgGap)
                        buffer.pendingBgGap = ""
                    }
                    buffer.bgText.append(text)
                } else {
                    if !buffer.mainText.isEmpty, !buffer.pendingMainGap.isEmpty {
                        buffer.mainText.append(buffer.pendingMainGap)
                        buffer.pendingMainGap = ""
                    }
                    buffer.mainText.append(text)
                }
                stack[idx] = .sidecarText(buffer)
                return
            default:
                continue
            }
        }
    }

    private func finishSidecarText(_ buffer: TTMLSidecarBuffer) {
        let cleanedMain = buffer.mainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedBg = buffer.bgText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedMain.isEmpty || !cleanedBg.isEmpty else { return }
        let entry = TTMLSidecarEntry(
            lang: buffer.lang,
            mainText: cleanedMain,
            backgroundText: cleanedBg.isEmpty ? nil : cleanedBg
        )
        switch buffer.kind {
        case .translation:
            sidecarTranslations[buffer.forKey, default: []].append(entry)
        case .transliteration:
            sidecarTransliterations[buffer.forKey, default: []].append(entry)
        }
    }

    // MARK: - 缓冲与文本归集

    func flushTopDirectBuffer() {
        guard !stack.isEmpty else { return }
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            switch stack[idx] {
            case .paragraph(var collected):
                collected.main.flushDirectChunk()
                stack[idx] = .paragraph(collected)
                return
            case .backgroundSpan(var bg):
                bg.flushDirectChunk()
                stack[idx] = .backgroundSpan(bg)
                return
            case .sidecarText(var buffer):
                flushSidecarDirectBuffer(&buffer)
                stack[idx] = .sidecarText(buffer)
                return
            case .passthrough:
                continue
            default:
                return
            }
        }
    }

    private func flushSidecarDirectBuffer(_ buffer: inout TTMLSidecarBuffer) {
        guard !buffer.directBuffer.isEmpty else { return }
        let raw = buffer.directBuffer
        buffer.directBuffer = ""
        if raw.allSatisfy({ $0.isWhitespace }) {
            if !raw.contains("\n"), !raw.contains("\r"), !buffer.mainText.isEmpty {
                buffer.pendingMainGap.append(raw)
            }
            return
        }
        if !buffer.mainText.isEmpty, !buffer.pendingMainGap.isEmpty {
            buffer.mainText.append(buffer.pendingMainGap)
            buffer.pendingMainGap = ""
        }
        buffer.mainText.append(raw.trimmingCharacters(in: .newlines))
    }

    private func appendCharactersToNearestTarget(_ string: String) {
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            switch stack[idx] {
            case .inlineTranslation(let lang, let forBg, var text):
                if !(string.allSatisfy({ $0.isWhitespace }) && (string.contains("\n") || string.contains("\r"))) {
                    text.append(string)
                }
                stack[idx] = .inlineTranslation(lang: lang, forBackground: forBg, text: text)
                return
            case .inlineRoman(let lang, let forBg, var text):
                if !(string.allSatisfy({ $0.isWhitespace }) && (string.contains("\n") || string.contains("\r"))) {
                    text.append(string)
                }
                stack[idx] = .inlineRoman(lang: lang, forBackground: forBg, text: text)
                return
            case .wordSpan(let startMs, let endMs, let hasError, var text):
                text.append(string)
                stack[idx] = .wordSpan(startMs: startMs, endMs: endMs, hasError: hasError, text: text)
                return
            case .backgroundSpan(var bg):
                bg.directChunkBuffer.append(string)
                stack[idx] = .backgroundSpan(bg)
                return
            case .paragraph(var collected):
                collected.main.directChunkBuffer.append(string)
                stack[idx] = .paragraph(collected)
                return
            case .passthrough:
                continue
            default:
                return
            }
        }
    }

    func appendBreakGapToActiveVocal() {
        guard let vocalIdx = nearestVocalFrameIndex() else { return }
        switch stack[vocalIdx] {
        case .backgroundSpan(var bg):
            bg.appendInlineGap(" ")
            stack[vocalIdx] = .backgroundSpan(bg)
        case .paragraph(var collected):
            collected.main.appendInlineGap(" ")
            stack[vocalIdx] = .paragraph(collected)
        default:
            break
        }
    }

    private func appendWordToVocal(
        _ text: String,
        startMs: Int64,
        endMs: Int64,
        at index: Int,
        parser: XMLParser
    ) {
        let beforeCount: Int
        let afterCount: Int
        switch stack[index] {
        case .backgroundSpan(var bg):
            beforeCount = bg.spans.count
            bg.appendWord(text, startMs: startMs, endMs: endMs)
            afterCount = bg.spans.count
            stack[index] = .backgroundSpan(bg)
        case .paragraph(var collected):
            beforeCount = collected.main.spans.count
            collected.main.appendWord(text, startMs: startMs, endMs: endMs)
            afterCount = collected.main.spans.count
            stack[index] = .paragraph(collected)
        default:
            return
        }
        if afterCount > options.maxWordSpansPerLine {
            limitError = .tooManyWordSpans(limit: options.maxWordSpansPerLine, actual: afterCount)
            parser.abortParsing()
            return
        }
        if afterCount > beforeCount {
            totalWordSpanCount += (afterCount - beforeCount)
            if totalWordSpanCount > options.maxTotalWordSpans {
                limitError = .tooManyWordSpans(limit: options.maxTotalWordSpans, actual: totalWordSpanCount)
                parser.abortParsing()
            }
        }
    }

    private func appendRawTextToVocal(_ text: String, at index: Int) {
        switch stack[index] {
        case .backgroundSpan(var bg):
            bg.directChunkBuffer.append(text)
            bg.flushDirectChunk()
            stack[index] = .backgroundSpan(bg)
        case .paragraph(var collected):
            collected.main.directChunkBuffer.append(text)
            collected.main.flushDirectChunk()
            stack[index] = .paragraph(collected)
        default:
            break
        }
    }

    private func markVocalError(at index: Int) {
        switch stack[index] {
        case .backgroundSpan(var bg):
            bg.hasError = true
            stack[index] = .backgroundSpan(bg)
        case .paragraph(var collected):
            collected.main.hasError = true
            stack[index] = .paragraph(collected)
        default:
            break
        }
    }

    // MARK: - 栈查询与时间属性

    var isInsideRubyAnnotation: Bool {
        stack.contains { if case .rubyAnnotation = $0 { return true }; return false }
    }

    var isInsideInlineAnnotation: Bool {
        stack.contains { frame in
            if case .inlineTranslation = frame { return true }
            if case .inlineRoman = frame { return true }
            return false
        }
    }

    var isInsideParagraph: Bool { nearestParagraphFrameIndex() != nil }
    var isInsideBackgroundSpan: Bool { nearestBackgroundFrameIndex() != nil }

    var isInsideSidecarText: Bool {
        stack.contains { if case .sidecarText = $0 { return true }; return false }
    }

    var isInsideSidecarBackgroundSpan: Bool {
        stack.contains { if case .sidecarSpan(let isBg, _) = $0 { return isBg }; return false }
    }

    func nearestVocalFrameIndex() -> Int? {
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            switch stack[idx] {
            case .backgroundSpan, .paragraph: return idx
            default: continue
            }
        }
        return nil
    }

    func nearestParagraphFrameIndex() -> Int? {
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            if case .paragraph = stack[idx] { return idx }
        }
        return nil
    }

    func nearestBackgroundFrameIndex() -> Int? {
        for idx in stride(from: stack.count - 1, through: 0, by: -1) {
            if case .backgroundSpan = stack[idx] { return idx }
        }
        return nil
    }

    func parseTimingAttributes(
        _ attrs: [String: String],
        lineNumber: Int,
        columnNumber: Int?
    ) -> TTMLTimingResult {
        let position = DiagnosticPosition(line: lineNumber, column: columnNumber)
        var hasError = false
        var beginMs: Int64?
        var endMs: Int64?

        if let rawBegin = attrs["begin"] {
            beginMs = decodeTimeAttribute(rawBegin, name: "begin", position: position, hasError: &hasError)
        }
        if let rawEnd = attrs["end"] {
            endMs = decodeTimeAttribute(rawEnd, name: "end", position: position, hasError: &hasError)
        }
        if endMs == nil, let rawDur = attrs["dur"],
           let durMs = decodeTimeAttribute(rawDur, name: "dur", position: position, hasError: &hasError),
           let start = beginMs {
            if let computedEnd = LRCTagScanner.checkedAdd(start, durMs) {
                endMs = computedEnd
            } else {
                hasError = true
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .error,
                        code: .timestampOutOfRange,
                        message: "TTML begin + dur 毫秒和超出可表示范围。",
                        position: position
                    )
                )
            }
        }
        if !hasError, let start = beginMs, let end = endMs, end < start {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .negativeDurationClamped,
                    message: "TTML 结束时间早于开始时间，已按 0 毫秒持续时长裁剪。",
                    position: position
                )
            )
            endMs = start
        }
        return TTMLTimingResult(beginMs: beginMs, endMs: endMs, hasError: hasError)
    }

    private func decodeTimeAttribute(
        _ raw: String,
        name: String,
        position: DiagnosticPosition,
        hasError: inout Bool
    ) -> Int64? {
        switch TTMLTimeParser.parse(raw) {
        case .success(let value):
            if value.fractionTruncated {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .fractionDigitsTruncated,
                        message: "TTML \(name) 小数秒超过 3 位，已按毫秒精度截断。",
                        position: position
                    )
                )
            }
            return value.ms
        case .failure(let error):
            hasError = true
            let code: LyricDiagnostic.Code
            let message: String
            switch error {
            case .formatInvalid:
                code = .timestampFormatInvalid
                message = "无法解析的 TTML \(name) 时间「\(raw)」，拒绝按 0 毫秒继续。"
            case .secondsOutOfRange(let sec):
                code = .secondsOutOfRange
                message = "TTML \(name) 时间分/秒数值 \(sec) 超出 0..<60，拒绝按 0 毫秒继续。"
            case .overflow:
                code = .timestampOutOfRange
                message = "TTML \(name) 时间「\(raw)」超出可表示范围。"
            }
            diagnostics.append(LyricDiagnostic(severity: .error, code: code, message: message, position: position))
            return nil
        }
    }

    static func localName(of qualifiedName: String) -> String {
        guard let colon = qualifiedName.lastIndex(of: ":") else { return qualifiedName }
        return String(qualifiedName[qualifiedName.index(after: colon)...])
    }

    static func attr(
        _ attributes: [String: String],
        local target: String,
        preferred: [String]
    ) -> String? {
        for key in preferred {
            if let value = attributes[key] {
                return value
            }
        }
        for (key, value) in attributes where localName(of: key) == target {
            return value
        }
        return nil
    }
}
