import Foundation

// 词级英文数字（0...999，含连字符百位/两位数及常见误写 fourty）与百分号折叠。
// 严格要求跨词折叠不得跨越非空白标点/括号阻断（`!nextToken.precededByPunctuationBarrier`）。

extension WordTimingMergeService {

    private enum EnglishNumberRole {
        case zero
        case ones(Int)
        case teens(Int)
        case tens(Int)
        case hundreds(Int)
        case composite(Int)
    }

    private struct PreFoldToken {
        let token: CanonicalToken
        let numberRole: EnglishNumberRole?
    }

    private static let englishOnes: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9
    ]

    private static let englishTeens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]

    private static let englishTens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fourty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]

    static func foldEnglishNumbersAndPercent(_ rawTokens: [CanonicalToken]) -> [CanonicalToken] {
        let preFolded = rawTokens.map(classifyWordNumberOrPercent)
        var result: [CanonicalToken] = []
        result.reserveCapacity(preFolded.count)
        var idx = 0
        while idx < preFolded.count {
            if let (percentToken, nextIdx) = tryFoldPerCent(preFolded, at: idx) {
                result.append(percentToken)
                idx = nextIdx
            } else if let (hundredToken, nextIdx) = tryFoldHundredNumber(preFolded, at: idx) {
                result.append(hundredToken)
                idx = nextIdx
            } else if let (tensToken, nextIdx) = tryFoldTensAndOnes(preFolded, at: idx) {
                result.append(tensToken)
                idx = nextIdx
            } else {
                result.append(materializePreFolded(preFolded[idx]))
                idx += 1
            }
        }
        return result
    }

    private static func classifyWordNumberOrPercent(_ token: CanonicalToken) -> PreFoldToken {
        guard case let .word(parts, joined) = token.kind else {
            return PreFoldToken(token: token, numberRole: nil)
        }
        if joined == "percent" {
            let pct = CanonicalToken(
                kind: .percent(isSymbol: false),
                utf16Range: token.utf16Range,
                unitRange: token.unitRange,
                segmentIndex: token.segmentIndex,
                precededByPunctuationBarrier: token.precededByPunctuationBarrier
            )
            return PreFoldToken(token: pct, numberRole: nil)
        }
        if let role = parseHyphenatedEnglishNumber(parts) {
            return PreFoldToken(token: token, numberRole: role)
        }
        if joined == "zero" { return PreFoldToken(token: token, numberRole: .zero) }
        if let v = englishOnes[joined] { return PreFoldToken(token: token, numberRole: .ones(v)) }
        if let v = englishTeens[joined] { return PreFoldToken(token: token, numberRole: .teens(v)) }
        if let v = englishTens[joined] { return PreFoldToken(token: token, numberRole: .tens(v)) }
        return PreFoldToken(token: token, numberRole: nil)
    }

    /// 识别连字符两位数（如 `forty-five` / `fourty-five`）与连字符百位（如 `one-hundred`…`nine-hundred`）。
    private static func parseHyphenatedEnglishNumber(_ parts: [String]) -> EnglishNumberRole? {
        guard parts.count >= 2 else { return nil }
        if parts.count == 2, parts[1] == "hundred", let digit = englishOnes[parts[0]] {
            return .hundreds(digit * 100)
        }
        for split in 1..<parts.count {
            let left = parts[0..<split].joined()
            let right = parts[split...].joined()
            if let t = englishTens[left], let o = englishOnes[right] {
                return .composite(t + o)
            }
        }
        return nil
    }

    private static func tryFoldPerCent(_ items: [PreFoldToken], at idx: Int) -> (CanonicalToken, Int)? {
        guard idx + 1 < items.count,
              canJoinAcrossGap(items[idx].token, items[idx + 1].token),
              wordJoined(items[idx].token) == "per",
              wordJoined(items[idx + 1].token) == "cent"
        else {
            return nil
        }
        let merged = mergeTokens(items[idx].token, items[idx + 1].token, kind: .percent(isSymbol: false))
        return (merged, idx + 2)
    }

    private static func tryFoldHundredNumber(_ items: [PreFoldToken], at idx: Int) -> (CanonicalToken, Int)? {
        let baseValue: Int
        var endIdx: Int
        if case .hundreds(let hundredsVal) = items[idx].numberRole {
            baseValue = hundredsVal
            endIdx = idx
        } else if idx + 1 < items.count,
                  canJoinAcrossGap(items[idx].token, items[idx + 1].token),
                  wordJoined(items[idx + 1].token) == "hundred",
                  let hundredsDigit = hundredsMultiplier(items[idx]) {
            baseValue = hundredsDigit * 100
            endIdx = idx + 1
        } else {
            return nil
        }

        var value = baseValue
        let afterHundred = endIdx + 1
        let tailStart: Int
        if afterHundred < items.count,
           canJoinAcrossGap(items[endIdx].token, items[afterHundred].token),
           wordJoined(items[afterHundred].token) == "and" {
            tailStart = afterHundred + 1
        } else {
            tailStart = afterHundred
        }
        if tailStart < items.count,
           canJoinAcrossGap(items[tailStart - 1].token, items[tailStart].token),
           let (tailVal, tailEndIdx) = consumeSubHundredTail(items, at: tailStart) {
            value += tailVal
            endIdx = tailEndIdx
        }
        let merged = mergeTokens(items[idx].token, items[endIdx].token, kind: .number(value))
        return (merged, endIdx + 1)
    }

    private static func consumeSubHundredTail(
        _ items: [PreFoldToken],
        at idx: Int
    ) -> (Int, Int)? {
        guard idx < items.count else { return nil }
        if let (tensVal, nextIdx) = tryFoldTensAndOnesValue(items, at: idx) {
            return (tensVal, nextIdx - 1)
        }
        if case let .number(raw) = items[idx].token.kind, (1...99).contains(raw) {
            return (raw, idx)
        }
        switch items[idx].numberRole {
        case .ones(let v), .teens(let v), .tens(let v), .composite(let v):
            return (v, idx)
        case .zero, .hundreds, nil:
            return nil
        }
    }

    private static func tryFoldTensAndOnes(_ items: [PreFoldToken], at idx: Int) -> (CanonicalToken, Int)? {
        guard let (value, nextIdx) = tryFoldTensAndOnesValue(items, at: idx) else { return nil }
        let merged = mergeTokens(items[idx].token, items[nextIdx - 1].token, kind: .number(value))
        return (merged, nextIdx)
    }

    private static func tryFoldTensAndOnesValue(_ items: [PreFoldToken], at idx: Int) -> (Int, Int)? {
        guard idx + 1 < items.count,
              canJoinAcrossGap(items[idx].token, items[idx + 1].token),
              case .tens(let tensVal) = items[idx].numberRole,
              case .ones(let onesVal) = items[idx + 1].numberRole
        else {
            return nil
        }
        return (tensVal + onesVal, idx + 2)
    }

    private static func canJoinAcrossGap(_ prev: CanonicalToken, _ next: CanonicalToken) -> Bool {
        prev.segmentIndex == next.segmentIndex && !next.precededByPunctuationBarrier
    }

    private static func hundredsMultiplier(_ item: PreFoldToken) -> Int? {
        if wordJoined(item.token) == "a" { return 1 }
        if case .ones(let v) = item.numberRole { return v }
        if case .number(let v) = item.token.kind, (1...9).contains(v) { return v }
        return nil
    }

    private static func materializePreFolded(_ item: PreFoldToken) -> CanonicalToken {
        guard let role = item.numberRole else { return item.token }
        let value: Int
        switch role {
        case .zero: value = 0
        case .ones(let v), .teens(let v), .tens(let v), .hundreds(let v), .composite(let v): value = v
        }
        return CanonicalToken(
            kind: .number(value),
            utf16Range: item.token.utf16Range,
            unitRange: item.token.unitRange,
            segmentIndex: item.token.segmentIndex,
            precededByPunctuationBarrier: item.token.precededByPunctuationBarrier
        )
    }

    private static func wordJoined(_ token: CanonicalToken) -> String? {
        if case let .word(_, joined) = token.kind { return joined }
        return nil
    }

    private static func mergeTokens(
        _ first: CanonicalToken,
        _ last: CanonicalToken,
        kind: CanonicalTokenKind
    ) -> CanonicalToken {
        let uRange: Range<Int>?
        if let u1 = first.unitRange, let u2 = last.unitRange {
            uRange = min(u1.lowerBound, u2.lowerBound)..<max(u1.upperBound, u2.upperBound)
        } else {
            uRange = first.unitRange ?? last.unitRange
        }
        return CanonicalToken(
            kind: kind,
            utf16Range: first.utf16Range.lowerBound..<last.utf16Range.upperBound,
            unitRange: uRange,
            segmentIndex: first.segmentIndex,
            precededByPunctuationBarrier: first.precededByPunctuationBarrier
        )
    }
}
