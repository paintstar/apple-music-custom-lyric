import Foundation

// domain/lyrics：多格式（TTML/KRC/QRC/YRC/Enhanced LRC）共享的纯 Swift 内部工具。
// 统一整数毫秒解析、UTF-16 词段偏移裁剪、外层括号剥离、语言键归一与注音样式推断。

enum SignedInt64ParseResult: Equatable {
    case valid(Int64)
    case overflow
    case invalid
}

enum LineHeaderPairResult: Equatable {
    case pair(start: SignedInt64ParseResult, duration: SignedInt64ParseResult)
    case notAPair
}

enum LyricRichFormatSupport {

    static let unknownMetadataMaxUTF8Bytes = 1_024

    /// 严格解析带可选正负号的十进制整数为 Int64，区分格式非法与数值溢出。
    static func parseSignedInt64(_ raw: String) -> SignedInt64ParseResult {
        let trimmed = raw.trimmed()
        guard !trimmed.isEmpty else { return .invalid }
        var rest = Substring(trimmed)
        var negative = false
        if let first = rest.first, first == "+" || first == "-" {
            negative = first == "-"
            rest = rest.dropFirst()
        }
        guard !rest.isEmpty, rest.allSatisfy({ LRCTagScanner.decimalDigitValue($0) != nil }) else {
            return .invalid
        }
        if negative {
            // 逐位向下累加，完整支持 Int64.min。
            var value = Int64(0)
            for character in rest {
                guard let digit = LRCTagScanner.decimalDigitValue(character) else { return .invalid }
                let (multiplied, multOverflow) = value.multipliedReportingOverflow(by: 10)
                if multOverflow { return .overflow }
                let (subtracted, subOverflow) = multiplied.subtractingReportingOverflow(Int64(digit))
                if subOverflow { return .overflow }
                value = subtracted
            }
            return .valid(value)
        }
        guard let magnitude = LRCTagScanner.digitsToInt64(String(rest)) else {
            return .overflow
        }
        return .valid(magnitude)
    }

    /// 识别形如 `1234,567`（可选正负号与空白）的 KRC/QRC 行首时间对。
    static func parseLineHeaderPair(_ inner: String) -> LineHeaderPairResult {
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .notAPair }
        let start = parseSignedInt64(String(parts[0]))
        let duration = parseSignedInt64(String(parts[1]))
        if start == .invalid || duration == .invalid {
            return .notAPair
        }
        return .pair(start: start, duration: duration)
    }

    /// 富格式 `originalText` 体积收敛：超过上限时置 nil，避免 SQLite 与备份膨胀。
    static func storedOriginalText(
        _ text: String,
        format: LyricSourceFormat,
        options: LyricParseOptions
    ) -> String? {
        switch format {
        case .ttml, .qrc, .krc, .yrc:
            return text.utf8.count <= options.richFormatOriginalTextMaxBytes ? text : nil
        case .lrc, .text, .nativeJSON:
            return text
        }
    }

    /// 裁剪文本首尾空白并同步平移/裁切 UTF-16 `wordSpans` 区间。
    static func trimTextAndSpans(
        _ text: String,
        spans: [LyricWordSpan]?
    ) -> (text: String, spans: [LyricWordSpan]?) {
        guard !text.isEmpty else { return ("", nil) }
        var startIndex = text.startIndex
        while startIndex < text.endIndex, text[startIndex].isWhitespace {
            startIndex = text.index(after: startIndex)
        }
        var endIndex = text.endIndex
        while endIndex > startIndex {
            let prev = text.index(before: endIndex)
            if text[prev].isWhitespace {
                endIndex = prev
            } else {
                break
            }
        }
        let startUTF16 = text.utf16.distance(from: text.startIndex, to: startIndex)
        let endUTF16 = text.utf16.distance(from: text.startIndex, to: endIndex)
        let trimmedText = String(text[startIndex..<endIndex])
        guard !trimmedText.isEmpty else { return ("", nil) }
        return (trimmedText, sliceWordSpans(spans, windowStartUTF16: startUTF16, windowEndUTF16: endUTF16))
    }

    /// 剥离和声外层配对的圆括号（含全半角混配如 `(...)`、`（...）`、`(...）`、`（...)`），并精确同步调整 `wordSpans` 的 UTF-16 偏移。
    static func stripOuterParentheses(
        _ text: String,
        spans: [LyricWordSpan]?
    ) -> (text: String, spans: [LyricWordSpan]?) {
        let trimmed = trimTextAndSpans(text, spans: spans)
        let currentText = trimmed.text
        let currentSpans = trimmed.spans
        guard currentText.count >= 2,
              let first = currentText.first,
              let last = currentText.last,
              isMatchingOuterParen(open: first, close: last),
              outerParenEnclosesEntireText(currentText) else {
            return (currentText, currentSpans)
        }

        let innerStart = currentText.index(after: currentText.startIndex)
        let innerEnd = currentText.index(before: currentText.endIndex)
        let startUTF16 = currentText.utf16.distance(from: currentText.startIndex, to: innerStart)
        let endUTF16 = currentText.utf16.distance(from: currentText.startIndex, to: innerEnd)
        let unwrappedText = String(currentText[innerStart..<innerEnd])
        let unwrappedSpans = sliceWordSpans(currentSpans, windowStartUTF16: startUTF16, windowEndUTF16: endUTF16)
        return trimTextAndSpans(unwrappedText, spans: unwrappedSpans)
    }

    /// 按 UTF-16 窗口 `[windowStartUTF16, windowEndUTF16)` 裁切并重基准化 `wordSpans`。
    static func sliceWordSpans(
        _ spans: [LyricWordSpan]?,
        windowStartUTF16: Int,
        windowEndUTF16: Int
    ) -> [LyricWordSpan]? {
        guard let spans, !spans.isEmpty, windowEndUTF16 > windowStartUTF16 else { return nil }
        var adjusted: [LyricWordSpan] = []
        adjusted.reserveCapacity(spans.count)
        for span in spans {
            let oldStart = span.utf16Location
            let oldEnd = span.utf16Location + span.utf16Length
            let clampedStart = max(oldStart, windowStartUTF16)
            let clampedEnd = min(oldEnd, windowEndUTF16)
            if clampedEnd > clampedStart {
                adjusted.append(
                    LyricWordSpan(
                        utf16Location: clampedStart - windowStartUTF16,
                        utf16Length: clampedEnd - clampedStart,
                        startMs: span.startMs,
                        endMs: span.endMs
                    )
                )
            }
        }
        return adjusted.isEmpty ? nil : adjusted
    }

    /// 归一化译文语言键：`zh-CN` / `zh-SG` 等简体标记统一为 `"zh-Hans"`。
    static func normalizeTranslationLanguageKey(_ raw: String?, fallbackText: String = "") -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return containsHanScript(fallbackText) ? "zh-Hans" : "und"
        }
        let lowered = trimmed.replacingOccurrences(of: "_", with: "-").lowercased()
        switch lowered {
        case "zh-cn", "zh-sg", "zh-hans", "zh-hans-cn", "zh-hans-sg", "zh":
            return "zh-Hans"
        case "zh-tw", "zh-hk", "zh-mo", "zh-hant", "zh-hant-tw", "zh-hant-hk", "zh-hant-mo":
            return "zh-Hant"
        default:
            return trimmed
        }
    }

    /// 推断逐行注音样式（优先依据显式 `xml:lang`，缺失时按注音/原文脚本及文档语言推断）。
    static func inferPronunciationStyle(
        lang: String?,
        romanText: String,
        sourceText: String,
        documentLanguage: String?
    ) -> PronunciationStyle {
        let loweredLang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !loweredLang.isEmpty {
            if loweredLang.contains("ipa") { return .ipa }
            if loweredLang.contains("hira") || loweredLang.contains("kana") { return .furigana }
            if loweredLang.hasPrefix("ja") || loweredLang.hasPrefix("jp") { return .romaji }
            if loweredLang.hasPrefix("ko") || loweredLang.hasPrefix("kr") { return .hangulRomanization }
        }
        if containsKana(romanText) && !containsLatinLetter(romanText) {
            return .furigana
        }
        if containsKana(sourceText) {
            return .romaji
        }
        if containsHangul(sourceText) {
            return .hangulRomanization
        }
        let docLang = documentLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if docLang.hasPrefix("ja") || docLang.hasPrefix("jp") {
            return .romaji
        }
        if docLang.hasPrefix("ko") || docLang.hasPrefix("kr") {
            return .hangulRomanization
        }
        return .custom
    }

    /// 按 UTF-8 字节上限安全截断字符串（不切破 Unicode 标量/字素簇）。
    static func truncateUTF8(_ value: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard value.utf8.count > maxBytes else { return (value, false) }
        var result = ""
        var byteCount = 0
        for character in value {
            let charBytes = character.utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            result.append(character)
            byteCount += charBytes
        }
        return (result, true)
    }

    /// 单遍 XML 实体反转义（保留裸换行，不双重反转义 `&amp;lt;`）。
    static func decodeXMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex
        while index < input.endIndex {
            if input[index] == "&", let semi = input[index...].firstIndex(of: ";") {
                let entity = String(input[input.index(after: index)..<semi])
                if let decoded = decodeSingleXMLEntity(entity) {
                    output.append(decoded)
                    index = input.index(after: semi)
                    continue
                }
            }
            output.append(input[index])
            index = input.index(after: index)
        }
        return output
    }

    private static func decodeSingleXMLEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            guard entity.hasPrefix("#") else { return nil }
            let code = entity.dropFirst()
            let scalarValue: UInt32?
            if code.hasPrefix("x") || code.hasPrefix("X") {
                scalarValue = UInt32(code.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(code, radix: 10)
            }
            guard let scalarValue, let scalar = UnicodeScalar(scalarValue) else { return nil }
            return String(scalar)
        }
    }

    private static func isOpenParen(_ ch: Character) -> Bool {
        ch == "(" || ch == "（"
    }

    private static func isCloseParen(_ ch: Character) -> Bool {
        ch == ")" || ch == "）"
    }

    private static func isMatchingOuterParen(open: Character, close: Character) -> Bool {
        isOpenParen(open) && isCloseParen(close)
    }

    private static func outerParenEnclosesEntireText(_ text: String) -> Bool {
        var depth = 0
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if isOpenParen(ch) {
                depth += 1
            } else if isCloseParen(ch) {
                depth -= 1
            }
            let next = text.index(after: index)
            if depth <= 0 && next < text.endIndex {
                return false
            }
            index = next
        }
        return depth == 0
    }

    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }

    static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0xAC00...0xD7AF).contains(scalar.value)
                || (0x1100...0x11FF).contains(scalar.value)
                || (0x3130...0x318F).contains(scalar.value)
        }
    }

    private static func containsHanScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func containsLatinLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x0041...0x005A).contains(scalar.value) || (0x0061...0x007A).contains(scalar.value)
        }
    }
}
