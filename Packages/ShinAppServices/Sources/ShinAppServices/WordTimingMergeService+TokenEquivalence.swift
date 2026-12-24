import Foundation

// 词级规范等价判定（双向对称、零特定歌曲硬编码）：
// - 精确等价（数字、百分号、非拉丁单字、同拼写拉丁词）；
// - 卡拉 OK 连字符拉音/颤音/跨连字符重叠切分/纯哼唱拖腔尾音；
// - 纯字母 3+ 连续拉伸折叠（绝不误配 to ↔ too）；
// - 常见英文口语/缩约/合写 1:1 与 2:1 / 1:2。

extension WordTimingMergeService {

    enum TokenMatchQuality {
        case none
        case equivalent
        case exactUnits
    }

    /// 严格受限的纯非实义拖腔/哼唱音节白名单（防 well-known / check-in / mother-in-law 误配）。
    private static let vocalFillerSyllables: Set<String> = [
        "oh", "ooh", "oo", "ah", "aah", "aa", "eh", "ee",
        "uh", "uuh", "uu", "mm", "mmm", "hm", "hmm", "ha", "ho", "woah", "whoa"
    ]

    /// 严格受限的句首/句尾独立纯语气叹词白名单（严禁加入 la/le/el/a/i/no/so/to/do/go/na/yo 等跨语种实义或语法词）。
    static let boundaryVocalFillerWords: Set<String> = vocalFillerSyllables.union([
        "yeah", "yea", "haha", "hahaha", "hey"
    ])

    static func isBoundaryVocalFillerToken(_ token: CanonicalToken) -> Bool {
        guard case let .word(parts, _) = token.kind, !parts.isEmpty else {
            return false
        }
        return parts.allSatisfy { part in
            boundaryVocalFillerWords.contains(part)
                || (hasTripleRepeatedLetter(part) && boundaryVocalFillerWords.contains(collapseRepeatedLetters(part)))
        }
    }

    static func isAllBoundaryVocalFillerLine(_ tokens: [CanonicalToken]) -> Bool {
        !tokens.isEmpty && tokens.allSatisfy(isBoundaryVocalFillerToken)
    }

    /// 常见英文 1:1 口语拼写变体归约表。
    private static let colloquialOneToOneCanonical: [String: String] = [
        "yea": "yeah",
        "yeah": "yeah",
        "ok": "okay",
        "okay": "okay",
        "til": "till",
        "till": "till",
        "thru": "through",
        "through": "through",
        "cause": "because",
        "cos": "because",
        "cuz": "because",
        "because": "because"
    ]

    /// 常见英文 1:2 / 2:1 合写与缩约完整表。
    private static let oneToTwoLexicon: [String: (String, String)] = [
        "everyday": ("every", "day"),
        "cannot": ("can", "not"),
        "alright": ("all", "right"),
        "gonna": ("going", "to"),
        "wanna": ("want", "to"),
        "gotta": ("got", "to"),
        "kinda": ("kind", "of"),
        "sorta": ("sort", "of"),
        "outta": ("out", "of"),
        "lemme": ("let", "me"),
        "gimme": ("give", "me"),
        "dunno": ("dont", "know"),
        "im": ("i", "am"),
        "youre": ("you", "are"),
        "theyre": ("they", "are"),
        "dont": ("do", "not"),
        "cant": ("can", "not"),
        "wont": ("will", "not"),
        "wouldnt": ("would", "not"),
        "couldnt": ("could", "not"),
        "shouldnt": ("should", "not"),
        "isnt": ("is", "not"),
        "arent": ("are", "not"),
        "wasnt": ("was", "not"),
        "werent": ("were", "not"),
        "didnt": ("did", "not"),
        "doesnt": ("does", "not"),
        "havent": ("have", "not"),
        "hasnt": ("has", "not"),
        "ive": ("i", "have"),
        "youve": ("you", "have"),
        "weve": ("we", "have"),
        "theyve": ("they", "have"),
        "ill": ("i", "will"),
        "youll": ("you", "will"),
        "theyll": ("they", "will"),
        "thats": ("that", "is"),
        "whats": ("what", "is"),
        "hes": ("he", "is"),
        "shes": ("she", "is")
    ]

    static func matchTokensOneToOne(
        _ lhs: CanonicalToken,
        _ rhs: CanonicalToken,
        lhsUnits: [MatchKeyUnit],
        rhsUnits: [MatchKeyUnit]
    ) -> TokenMatchQuality {
        switch (lhs.kind, rhs.kind) {
        case let (.number(a), .number(b)):
            guard a == b else { return .none }
            return hasExactUnits(lhs, rhs, lhsUnits: lhsUnits, rhsUnits: rhsUnits) ? .exactUnits : .equivalent
        case (.percent, .percent):
            return hasExactUnits(lhs, rhs, lhsUnits: lhsUnits, rhsUnits: rhsUnits) ? .exactUnits : .equivalent
        case let (.unit(a), .unit(b)):
            return a == b ? .exactUnits : .none
        case (.word, .word):
            return matchWordTokens(lhs: lhs, rhs: rhs, lhsUnits: lhsUnits, rhsUnits: rhsUnits)
        default:
            return .none
        }
    }

    static func matchesOneToTwo(
        single: CanonicalToken,
        pairFirst: CanonicalToken,
        pairSecond: CanonicalToken
    ) -> Bool {
        guard pairFirst.segmentIndex == pairSecond.segmentIndex,
              !pairSecond.precededByPunctuationBarrier,
              case let .word(singleParts, singleJoined) = single.kind,
              case let .word(firstParts, firstJoined) = pairFirst.kind,
              case let .word(secondParts, secondJoined) = pairSecond.kind
        else {
            return false
        }
        let singleForms = canonicalHyphenatedForms(parts: singleParts, joined: singleJoined)
        let firstForms = canonicalHyphenatedForms(parts: firstParts, joined: firstJoined)
        let secondForms = canonicalHyphenatedForms(parts: secondParts, joined: secondJoined)
        for form in singleForms {
            if let expected = oneToTwoLexicon[form],
               firstForms.contains(expected.0),
               secondForms.contains(expected.1) {
                return true
            }
        }
        return false
    }

    /// 检查两侧拉丁词是否因连字符拉音/颤音/重叠切分/拖腔尾音等价（任一侧 `parts.count >= 2`）。
    static func matchesHyphenatedElongation(
        lhsParts: [String],
        lhsJoined: String,
        rhsParts: [String],
        rhsJoined: String
    ) -> Bool {
        guard lhsParts.count >= 2 || rhsParts.count >= 2 else { return false }
        let lhsForms = canonicalHyphenatedForms(parts: lhsParts, joined: lhsJoined)
        let rhsForms = canonicalHyphenatedForms(parts: rhsParts, joined: rhsJoined)
        return !lhsForms.isDisjoint(with: rhsForms)
    }

    /// 纯字母长拖音折叠：仅当至少一侧含连续 ≥ 3 个相同字母且压缩相邻重复字母后一致时等价（绝不误配 to ↔ too）。
    static func matchesLetterElongation(_ lhs: String, _ rhs: String) -> Bool {
        guard hasTripleRepeatedLetter(lhs) || hasTripleRepeatedLetter(rhs) else {
            return false
        }
        return collapseRepeatedLetters(lhs) == collapseRepeatedLetters(rhs)
    }

    // MARK: - 私有辅助

    private static func matchWordTokens(
        lhs: CanonicalToken,
        rhs: CanonicalToken,
        lhsUnits: [MatchKeyUnit],
        rhsUnits: [MatchKeyUnit]
    ) -> TokenMatchQuality {
        guard case let .word(lhsParts, lhsJoined) = lhs.kind,
              case let .word(rhsParts, rhsJoined) = rhs.kind
        else {
            return .none
        }
        if lhsJoined == rhsJoined {
            return hasExactUnits(lhs, rhs, lhsUnits: lhsUnits, rhsUnits: rhsUnits) ? .exactUnits : .equivalent
        }
        if matchesHyphenatedElongation(
            lhsParts: lhsParts, lhsJoined: lhsJoined,
            rhsParts: rhsParts, rhsJoined: rhsJoined
        ) {
            return .equivalent
        }
        if matchesLetterElongation(lhsJoined, rhsJoined) {
            return .equivalent
        }
        if matchesColloquialOneToOne(lhsJoined, rhsJoined) {
            return .equivalent
        }
        return .none
    }

    private static func hasExactUnits(
        _ lhs: CanonicalToken,
        _ rhs: CanonicalToken,
        lhsUnits: [MatchKeyUnit],
        rhsUnits: [MatchKeyUnit]
    ) -> Bool {
        guard let lu = lhs.unitRange, let ru = rhs.unitRange, !lu.isEmpty else {
            return false
        }
        return unitsEqual(lhsUnits[lu], rhsUnits[ru])
    }

    /// 计算单个拉丁词的所有合法连字符归约形态（不含原始以外的任何猜测）。
    private static func canonicalHyphenatedForms(parts: [String], joined: String) -> Set<String> {
        var forms: Set<String> = [joined]
        guard parts.count >= 2 else { return forms }

        // 1) 重复与后缀音节折叠 + 跨连字符公共后缀-前缀重叠拼接。
        let reduced = foldRepeatedAndSuffixParts(parts)
        forms.insert(reduced.joined())
        forms.insert(mergeOverlappingParts(reduced))

        // 2) 剥离词尾连续纯哼唱/拖腔音节（至少保留首部件）。
        var trimmed = parts
        while trimmed.count > 1, let last = trimmed.last, vocalFillerSyllables.contains(last) {
            trimmed.removeLast()
        }
        if trimmed.count < parts.count {
            let trimmedReduced = foldRepeatedAndSuffixParts(trimmed)
            forms.insert(trimmedReduced.joined())
            forms.insert(mergeOverlappingParts(trimmedReduced))
        }
        return forms
    }

    private static func foldRepeatedAndSuffixParts(_ parts: [String]) -> [String] {
        guard let first = parts.first else { return [] }
        var reduced: [String] = [first]
        for part in parts.dropFirst() {
            guard !part.isEmpty, let prev = reduced.last else { continue }
            if part == prev || prev.hasSuffix(part) {
                continue
            }
            reduced.append(part)
        }
        return reduced
    }

    private static func mergeOverlappingParts(_ parts: [String]) -> String {
        guard let first = parts.first else { return "" }
        var merged = first
        for next in parts.dropFirst() {
            let maxOverlap = min(merged.count, next.count)
            var overlap = 0
            if maxOverlap >= 1 {
                for length in stride(from: maxOverlap, through: 1, by: -1) where merged.hasSuffix(next.prefix(length)) {
                    overlap = length
                    break
                }
            }
            merged.append(contentsOf: next.dropFirst(overlap))
        }
        return merged
    }

    private static func hasTripleRepeatedLetter(_ word: String) -> Bool {
        var previous: Character?
        var runLength = 0
        for ch in word {
            if ch == previous {
                runLength += 1
                if runLength >= 3 { return true }
            } else {
                previous = ch
                runLength = 1
            }
        }
        return false
    }

    private static func collapseRepeatedLetters(_ word: String) -> String {
        var result = ""
        result.reserveCapacity(word.count)
        var previous: Character?
        for ch in word where ch != previous {
            result.append(ch)
            previous = ch
        }
        return result
    }

    private static func matchesColloquialOneToOne(_ lhs: String, _ rhs: String) -> Bool {
        if let leftCanon = colloquialOneToOneCanonical[lhs],
           let rightCanon = colloquialOneToOneCanonical[rhs],
           leftCanon == rightCanon {
            return true
        }
        return matchesInIngVariant(lhs, rhs) || matchesInIngVariant(rhs, lhs)
    }

    private static func matchesInIngVariant(_ shortForm: String, _ fullForm: String) -> Bool {
        guard shortForm.hasSuffix("in"),
              shortForm.count >= 5,
              fullForm == shortForm + "g"
        else {
            return false
        }
        return true
    }
}
