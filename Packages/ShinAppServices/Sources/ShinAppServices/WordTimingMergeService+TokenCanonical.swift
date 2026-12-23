import Foundation
import ShinAppleKit

// 词级规范分词（原始字素扫描）：
// 扫描原文 UTF-16 区间产出有序 CanonicalToken 序列，记录精确 UTF-16 范围、keyUnits 切片，
// 以及是否被非空白标点/括号阻断（`precededByPunctuationBarrier`），防止跨标点/括号误合并。

extension WordTimingMergeService {

    enum CanonicalTokenKind: Equatable {
        case number(Int)
        case percent(isSymbol: Bool)
        case word(parts: [String], joined: String)
        case unit(Character)
    }

    struct CanonicalToken {
        let kind: CanonicalTokenKind
        let utf16Range: Range<Int>
        let unitRange: Range<Int>?
        let segmentIndex: Int
        /// 与上一个词元之间是否出现过非空白标点/括号/符号阻断（如 `,`/`.`/`(`/`)`）。
        let precededByPunctuationBarrier: Bool
    }

    private struct RawGrapheme {
        let character: Character
        let utf16Start: Int
        let utf16End: Int
    }

    private static let intraWordHyphens: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{2212}", "－"]
    private static let intraWordApostrophes: Set<Character> = ["'", "’", "ʼ", "`", "´"]

    /// 对整行或指定 UTF-16 子区间进行词级规范分词并折叠英文数字与百分号。
    static func tokenizeCanonical(
        text: String,
        keyUnits: [MatchKeyUnit],
        within allowedRange: Range<Int>? = nil,
        segmentIndex: Int = 0
    ) -> [CanonicalToken] {
        let rawGraphemes = collectRawGraphemes(in: text, within: allowedRange)
        guard !rawGraphemes.isEmpty else { return [] }
        let rawTokens = scanRawCanonicalTokens(
            graphemes: rawGraphemes,
            keyUnits: keyUnits,
            segmentIndex: segmentIndex
        )
        return foldEnglishNumbersAndPercent(rawTokens)
    }

    /// 对方案 A 的多个 `outsideSegments` 依次分词并保留每词所属 `segmentIndex`。
    static func tokenizeOutsideSegments(
        text: String,
        keyUnits: [MatchKeyUnit],
        outsideSegments: [OutsideSegment]
    ) -> [CanonicalToken] {
        var result: [CanonicalToken] = []
        for (segIndex, segment) in outsideSegments.enumerated() {
            let segTokens = tokenizeCanonical(
                text: text,
                keyUnits: keyUnits,
                within: segment.utf16Range,
                segmentIndex: segIndex
            )
            result.append(contentsOf: segTokens)
        }
        return result
    }

    // MARK: - 原始字素扫描

    private static func collectRawGraphemes(
        in text: String,
        within allowedRange: Range<Int>?
    ) -> [RawGrapheme] {
        var result: [RawGrapheme] = []
        var cursor = 0
        for character in text {
            let start = cursor
            let end = start + character.utf16.count
            cursor = end
            if let allowedRange, start < allowedRange.lowerBound || end > allowedRange.upperBound {
                continue
            }
            result.append(RawGrapheme(character: character, utf16Start: start, utf16End: end))
        }
        return result
    }

    private static func scanRawCanonicalTokens(
        graphemes: [RawGrapheme],
        keyUnits: [MatchKeyUnit],
        segmentIndex: Int
    ) -> [CanonicalToken] {
        var tokens: [CanonicalToken] = []
        var index = 0
        var sawNonWhitespaceBarrier = false
        while index < graphemes.count {
            let item = graphemes[index]
            if item.character == "%" || item.character == "％" {
                tokens.append(
                    CanonicalToken(
                        kind: .percent(isSymbol: true),
                        utf16Range: item.utf16Start..<item.utf16End,
                        unitRange: nil,
                        segmentIndex: segmentIndex,
                        precededByPunctuationBarrier: sawNonWhitespaceBarrier
                    )
                )
                sawNonWhitespaceBarrier = false
                index += 1
            } else if isDigitGrapheme(item.character) {
                let (token, nextIndex) = consumeNumberToken(
                    graphemes: graphemes,
                    from: index,
                    keyUnits: keyUnits,
                    segmentIndex: segmentIndex,
                    barrier: sawNonWhitespaceBarrier
                )
                tokens.append(token)
                sawNonWhitespaceBarrier = false
                index = nextIndex
            } else if isLatinLetterGrapheme(item.character) {
                let (token, nextIndex) = consumeLatinWordToken(
                    graphemes: graphemes,
                    from: index,
                    keyUnits: keyUnits,
                    segmentIndex: segmentIndex,
                    barrier: sawNonWhitespaceBarrier
                )
                tokens.append(token)
                sawNonWhitespaceBarrier = false
                index = nextIndex
            } else {
                let emitted = appendNonLatinUnitTokens(
                    for: item,
                    keyUnits: keyUnits,
                    segmentIndex: segmentIndex,
                    barrier: sawNonWhitespaceBarrier,
                    into: &tokens
                )
                if emitted {
                    sawNonWhitespaceBarrier = false
                } else if !item.character.isWhitespace {
                    sawNonWhitespaceBarrier = true
                }
                index += 1
            }
        }
        return tokens
    }

    private static func consumeNumberToken(
        graphemes: [RawGrapheme],
        from startIndex: Int,
        keyUnits: [MatchKeyUnit],
        segmentIndex: Int,
        barrier: Bool
    ) -> (CanonicalToken, Int) {
        var index = startIndex
        var digits = ""
        while index < graphemes.count, let ascii = asciiDigits(from: graphemes[index].character) {
            digits.append(ascii)
            index += 1
        }
        let range = graphemes[startIndex].utf16Start..<graphemes[index - 1].utf16End
        let uRange = unitRange(in: keyUnits, covering: range)
        let kind: CanonicalTokenKind = (digits.count <= 9).flatMap { $0 ? Int(digits) : nil }
            .map { .number($0) } ?? .word(parts: [digits], joined: digits)
        let token = CanonicalToken(
            kind: kind,
            utf16Range: range,
            unitRange: uRange,
            segmentIndex: segmentIndex,
            precededByPunctuationBarrier: barrier
        )
        return (token, index)
    }

    private static func consumeLatinWordToken(
        graphemes: [RawGrapheme],
        from startIndex: Int,
        keyUnits: [MatchKeyUnit],
        segmentIndex: Int,
        barrier: Bool
    ) -> (CanonicalToken, Int) {
        var parts: [String] = []
        var currentPart = ""
        var index = startIndex
        var lastIncludedIndex = startIndex

        while index < graphemes.count {
            let ch = graphemes[index].character
            if let letters = foldedLatinLetters(from: ch) {
                currentPart.append(letters)
                lastIncludedIndex = index
                index += 1
            } else if intraWordApostrophes.contains(ch),
                      index + 1 < graphemes.count,
                      isLatinLetterGrapheme(graphemes[index + 1].character) {
                lastIncludedIndex = index
                index += 1
            } else if intraWordHyphens.contains(ch),
                      hasLatinFollowing(graphemes: graphemes, after: index) {
                if !currentPart.isEmpty {
                    parts.append(currentPart)
                    currentPart = ""
                }
                lastIncludedIndex = index
                index += 1
            } else {
                break
            }
        }
        if !currentPart.isEmpty {
            parts.append(currentPart)
        }
        let range = graphemes[startIndex].utf16Start..<graphemes[lastIncludedIndex].utf16End
        let uRange = unitRange(in: keyUnits, covering: range)
        let token = CanonicalToken(
            kind: .word(parts: parts, joined: parts.joined()),
            utf16Range: range,
            unitRange: uRange,
            segmentIndex: segmentIndex,
            precededByPunctuationBarrier: barrier
        )
        return (token, index)
    }

    private static func appendNonLatinUnitTokens(
        for grapheme: RawGrapheme,
        keyUnits: [MatchKeyUnit],
        segmentIndex: Int,
        barrier: Bool,
        into tokens: inout [CanonicalToken]
    ) -> Bool {
        let range = grapheme.utf16Start..<grapheme.utf16End
        guard let uRange = unitRange(in: keyUnits, covering: range) else { return false }
        for (offset, uIdx) in uRange.enumerated() {
            let unit = keyUnits[uIdx]
            tokens.append(
                CanonicalToken(
                    kind: .unit(unit.character),
                    utf16Range: unit.utf16Start..<unit.utf16End,
                    unitRange: uIdx..<(uIdx + 1),
                    segmentIndex: segmentIndex,
                    precededByPunctuationBarrier: offset == 0 ? barrier : false
                )
            )
        }
        return true
    }

    // MARK: - 字符判定辅助

    private static func unitRange(in keyUnits: [MatchKeyUnit], covering utf16Range: Range<Int>) -> Range<Int>? {
        var first: Int?
        var last: Int?
        for (idx, unit) in keyUnits.enumerated() {
            if unit.utf16Start >= utf16Range.lowerBound && unit.utf16End <= utf16Range.upperBound {
                if first == nil { first = idx }
                last = idx
            } else if unit.utf16Start >= utf16Range.upperBound {
                break
            }
        }
        guard let first, let last else { return nil }
        return first..<(last + 1)
    }

    private static func asciiDigits(from character: Character) -> String? {
        let folded = String(character).precomposedStringWithCompatibilityMapping
        guard !folded.isEmpty, folded.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
            return nil
        }
        return folded
    }

    private static func isDigitGrapheme(_ character: Character) -> Bool {
        asciiDigits(from: character) != nil
    }

    private static func foldedLatinLetters(from character: Character) -> String? {
        guard !isIgnorableInMatchKey(character) else { return nil }
        let folded = String(character).precomposedStringWithCompatibilityMapping.lowercased()
        guard !folded.isEmpty else { return nil }
        var output = ""
        for ch in folded where !isIgnorableInMatchKey(ch) {
            guard ch.isLetter, !containsEastAsianScript(String(ch)) else { return nil }
            output.append(ch)
        }
        return output.isEmpty ? nil : output
    }

    private static func isLatinLetterGrapheme(_ character: Character) -> Bool {
        foldedLatinLetters(from: character) != nil
    }

    private static func hasLatinFollowing(graphemes: [RawGrapheme], after hyphenIndex: Int) -> Bool {
        let next = hyphenIndex + 1
        guard next < graphemes.count else { return false }
        if isLatinLetterGrapheme(graphemes[next].character) { return true }
        return intraWordApostrophes.contains(graphemes[next].character)
            && next + 1 < graphemes.count
            && isLatinLetterGrapheme(graphemes[next + 1].character)
    }
}

private extension Bool {
    func flatMap<T>(_ transform: (Bool) -> T?) -> T? {
        transform(self)
    }
}
