import Foundation

// MARK: - 规则与词表

extension LyricMetadataLineClassifier {
    enum RoleMatch {
        case strong
        case context
        case none
    }

    private struct KeyAtom {
        let text: String
        let isEnglish: Bool
        let match: RoleMatch
    }

    private static let maxCreditKeyLength = 48

    private static let sectionTagKeywords: Set<String> = [
        "intro", "verse", "pre chorus", "prechorus", "chorus", "post chorus", "postchorus",
        "bridge", "outro", "interlude", "instrumental", "hook", "solo", "break", "refrain", "coda",
        "guitar solo", "piano solo", "drum solo", "bass solo", "violin solo", "sax solo",
        "instrumental solo", "instrumental break", "dance break", "music", "pure music", "end",
        "间奏", "前奏", "尾奏", "尾声", "副歌", "主歌", "桥段", "导歌", "过门", "独奏",
        "纯音乐", "纯音乐 请欣赏", "纯音乐请欣赏", "结束", "完"
    ]

    private static let nonVocalPlaceholders: Set<String> = [
        "纯音乐 请欣赏", "纯音乐请欣赏", "纯音乐", "pure music", "instrumental", "end", "music"
    ]

    private static let strongNonLatinRoles: Set<String> = [
        "作词", "作曲", "词曲", "编曲", "演唱", "主唱", "原唱", "翻唱", "歌手",
        "制作人", "出品", "发行", "混音", "混音师", "母带", "母带工程", "母带工程师",
        "母带制作", "录音", "录音棚", "录音师", "人声录音", "人声录音棚", "人声录音师",
        "乐器录音", "乐器录音棚", "乐器录音师", "人声编辑", "和声编写", "录音监制",
        "音乐监制", "弦乐监制", "弦乐编写", "弦乐录音", "弦乐演奏", "乐器独奏", "乐器演奏",
        "管弦乐演奏", "音乐制作", "音乐制作人", "音频编辑", "制谱", "封面设计", "时间轴",
        "작사", "작곡", "편곡", "프로듀서", "믹싱", "마스터링"
    ]

    private static let strongEnglishRoles: Set<String> = [
        "lyrics", "lyricist", "words by", "composer", "composed by", "music by",
        "arranger", "arrangement", "arranged by", "vocal artist", "performed by",
        "producer", "produced by", "mixing engineer", "mixed by", "mastering engineer",
        "mastered by", "recording engineer", "recording studio", "backing vocal",
        "backing vocals", "voicing arrangement", "music supervisor", "instrument solo",
        "instrumental solo", "music copyist", "credits"
    ]

    private static let contextNonLatinRoles: Set<String> = [
        "词", "曲", "歌", "监制", "制作", "人声", "和声", "弦乐", "乐队",
        "吉他", "贝斯", "钢琴", "鼓", "小提琴", "大提琴", "文案", "封面",
        "助理", "统筹", "企划", "翻译", "校对", "后期", "调音", "演奏", "歌名", "曲名", "专辑",
        "노래"
    ]

    private static let contextEnglishRoles: Set<String> = [
        "vocal", "vocals", "singer", "music", "mixing", "mastering", "recording",
        "studio", "supervisor", "strings", "orchestra", "guitar", "bass", "piano",
        "drums", "assistant"
    ]

    // MARK: - 结构标记与非人声行

    static func isSectionOrNonVocalMarker(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isPunctuationOrSymbolOnly(trimmed) {
            return true
        }
        if let inner = unwrapSingleBracketPair(trimmed), isSectionTag(inner) {
            return true
        }
        return isNonVocalPlaceholder(trimmed)
    }

    private static func isPunctuationOrSymbolOnly(_ text: String) -> Bool {
        !text.unicodeScalars.contains { scalar in
            scalar.properties.isAlphabetic
                || scalar.properties.isIdeographic
                || scalar.properties.numericType != nil
        }
    }

    private static func unwrapSingleBracketPair(_ text: String) -> String? {
        let pairs: [(Character, Character)] = [
            ("[", "]"), ("［", "］"), ("【", "】"), ("（", "）"), ("(", ")"), ("〔", "〕")
        ]
        guard text.count >= 2, let first = text.first, let last = text.last else { return nil }
        for (open, close) in pairs where first == open && last == close {
            let inner = String(text.dropFirst().dropLast())
            if !inner.contains(close) {
                return inner
            }
        }
        return nil
    }

    private static func isSectionTag(_ rawInner: String) -> Bool {
        let normalized = collapseTagSeparators(normalizeText(rawInner))
        guard !normalized.isEmpty else { return false }
        if sectionTagKeywords.contains(normalized) {
            return true
        }
        let stripped = stripTrailingSectionIndex(normalized)
        return !stripped.isEmpty && sectionTagKeywords.contains(stripped)
    }

    private static func collapseTagSeparators(_ text: String) -> String {
        let separatorSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-_—–·:："))
        return text.components(separatedBy: separatorSet)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripTrailingSectionIndex(_ text: String) -> String {
        var working = text
        while let last = working.unicodeScalars.last, last.properties.numericType != nil {
            working.removeLast()
        }
        working = working.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#")))
        return working
    }

    private static func isNonVocalPlaceholder(_ text: String) -> Bool {
        let decorative = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-—–~～*·♪♫!！.。"))
        let normalized = normalizeText(text).trimmingCharacters(in: decorative)
        guard !normalized.isEmpty else { return false }
        let collapsed = normalized
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，、")))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return nonVocalPlaceholders.contains(collapsed)
    }

    // MARK: - 演职员键值对与续行

    static func parseCreditKeyValue(from rawText: String) -> (key: String, value: String)? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIndex = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return nil
        }
        let key = trimmed[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.count <= maxCreditKeyLength, !value.isEmpty else {
            return nil
        }
        let forbiddenInKey = CharacterSet(charactersIn: "?？!！。,，「」『』\"“”")
        guard key.rangeOfCharacter(from: forbiddenInKey) == nil else {
            return nil
        }
        return (key, value)
    }

    static func hasSentenceEndingPunctuation(in value: String) -> Bool {
        let sentenceEnders = CharacterSet(charactersIn: "。！？!?")
        return value.rangeOfCharacter(from: sentenceEnders) != nil
    }

    static func matchCreditKey(_ rawKey: String) -> RoleMatch {
        let (atoms, isCompound) = extractKeyAtoms(from: rawKey)
        guard !atoms.isEmpty else { return .none }

        let hasStrong = atoms.contains { $0.match == .strong }
        let hasContext = atoms.contains { $0.match == .context }
        guard hasStrong || hasContext else { return .none }

        let hasMixedScripts = atoms.contains { $0.isEnglish } && atoms.contains { !$0.isEnglish }
        for atom in atoms where atom.match == .none {
            if atom.isEnglish {
                let wordCount = atom.text.split(separator: " ").count
                guard wordCount <= 3, atom.text.count <= 24 else { return .none }
            } else {
                guard isCompound || hasMixedScripts, atom.text.count <= 4 else { return .none }
            }
        }
        return hasStrong ? .strong : .context
    }

    static func isCreditContinuationLine(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "/" || first == "／" else {
            return false
        }
        let rest = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return false }
        let sentencePunctuation = CharacterSet(charactersIn: "?？!！。")
        return rest.rangeOfCharacter(from: sentencePunctuation) == nil
    }

    // MARK: - 首行标题署名

    static func isTitleCreditHeader(_ rawText: String, metadata: [String: [String]]) -> Bool {
        guard let rawTitle = metadataValue(for: "ti", in: metadata) else {
            return false
        }
        let normTitle = normalizeHeaderComponent(rawTitle)
        guard !normTitle.isEmpty else { return false }

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizeHeaderComponent(trimmed) == normTitle {
            return true
        }
        guard let rawArtist = metadataValue(for: "ar", in: metadata) else {
            return false
        }
        let normArtist = normalizeHeaderComponent(rawArtist)
        guard !normArtist.isEmpty else { return false }

        return matchesTitleArtistPair(trimmed, normTitle: normTitle, normArtist: normArtist)
    }

    private static func metadataValue(for tag: String, in metadata: [String: [String]]) -> String? {
        if let direct = metadata[tag]?.first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !direct.isEmpty {
            return direct
        }
        for (key, values) in metadata where key.lowercased() == tag {
            if let value = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func normalizeHeaderComponent(_ raw: String) -> String {
        normalizeText(raw)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func matchesTitleArtistPair(
        _ line: String,
        normTitle: String,
        normArtist: String
    ) -> Bool {
        let dashChars: Set<Character> = ["-", "–", "—", "－"]
        var index = line.startIndex
        while index < line.endIndex {
            if dashChars.contains(line[index]) {
                var end = index
                while end < line.endIndex, dashChars.contains(line[end]) {
                    end = line.index(after: end)
                }
                let left = normalizeHeaderComponent(String(line[..<index]))
                let right = normalizeHeaderComponent(String(line[end...]))
                if (left == normTitle && right == normArtist) || (left == normArtist && right == normTitle) {
                    return true
                }
                index = end
            } else {
                index = line.index(after: index)
            }
        }
        return false
    }

    // MARK: - 键名拆分与英文短语匹配

    private static func extractKeyAtoms(from rawKey: String) -> (atoms: [KeyAtom], isCompound: Bool) {
        let normalized = normalizeText(rawKey)
        let compoundSeparators = CharacterSet(charactersIn: "/、&+|")
        let segments = normalized.components(separatedBy: compoundSeparators)
        var atoms: [KeyAtom] = []
        for segment in segments {
            let cleaned = segment
                .replacingOccurrences(of: "(", with: " ")
                .replacingOccurrences(of: ")", with: " ")
            atoms.append(contentsOf: splitScriptAtoms(from: cleaned))
        }
        return (atoms, segments.count > 1)
    }

    private static func splitScriptAtoms(from text: String) -> [KeyAtom] {
        var result: [KeyAtom] = []
        var buffer = ""
        var currentIsEnglish: Bool?

        func flush() {
            guard let isEnglish = currentIsEnglish else { return }
            appendNormalizedAtom(buffer, isEnglish: isEnglish, to: &result)
            buffer = ""
            currentIsEnglish = nil
        }

        for scalar in text.unicodeScalars {
            let isASCIIAlpha = (scalar.value >= 0x61 && scalar.value <= 0x7A)
            let isSpaceOrJoin = CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar == "-" || scalar == "_"
            if isASCIIAlpha {
                if currentIsEnglish == false { flush() }
                currentIsEnglish = true
                buffer.unicodeScalars.append(scalar)
            } else if isSpaceOrJoin {
                if currentIsEnglish == true {
                    buffer.append(" ")
                } else if currentIsEnglish == false {
                    flush()
                }
            } else if scalar.properties.isAlphabetic || scalar.properties.isIdeographic {
                if currentIsEnglish == true { flush() }
                currentIsEnglish = false
                buffer.unicodeScalars.append(scalar)
            }
        }
        flush()
        return result
    }

    private static func appendNormalizedAtom(_ raw: String, isEnglish: Bool, to result: inout [KeyAtom]) {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return }
        let match = isEnglish ? matchEnglishAtom(collapsed) : matchNonLatinAtom(collapsed)
        result.append(KeyAtom(text: collapsed, isEnglish: isEnglish, match: match))
    }

    private static func matchNonLatinAtom(_ atom: String) -> RoleMatch {
        if strongNonLatinRoles.contains(atom) { return .strong }
        if contextNonLatinRoles.contains(atom) { return .context }
        return .none
    }

    private static func matchEnglishAtom(_ phrase: String) -> RoleMatch {
        if strongEnglishRoles.contains(phrase) { return .strong }
        if contextEnglishRoles.contains(phrase) { return .context }
        if phrase.hasSuffix(" by") {
            let stem = String(phrase.dropLast(3)).trimmingCharacters(in: .whitespaces)
            if strongEnglishRoles.contains(stem) { return .strong }
            if contextEnglishRoles.contains(stem) { return .context }
        }
        return matchComposedEnglishPhrase(phrase)
    }

    private static func matchComposedEnglishPhrase(_ phrase: String) -> RoleMatch {
        let words = phrase.split(separator: " ").map(String.init)
        guard words.count >= 2, words.count <= 5 else { return .none }

        // 检查整段英文短语能否完全由强词表与上下文词表覆盖（如 "vocal recording studio"）。
        var dp = [RoleMatch?](repeating: nil, count: words.count + 1)
        dp[0] = .context
        for start in 0..<words.count {
            guard let prefixMatch = dp[start] else { continue }
            for end in (start + 1)...min(words.count, start + 3) {
                let slice = words[start..<end].joined(separator: " ")
                let sliceMatch: RoleMatch
                if strongEnglishRoles.contains(slice) {
                    sliceMatch = .strong
                } else if contextEnglishRoles.contains(slice) {
                    sliceMatch = .context
                } else {
                    continue
                }
                let combined: RoleMatch = (prefixMatch == .strong || sliceMatch == .strong) ? .strong : .context
                if dp[end] == nil || combined == .strong {
                    dp[end] = combined
                }
            }
        }
        return dp[words.count] ?? .none
    }
}
