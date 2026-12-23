import Foundation
import ShinAppleKit

// 无损逐字时间轴合并的「有效字符」匹配键与逐字符安全投影。
//
// 规则：
// - 有效字符 = 逐字素忽略空白、标点与非 Emoji 象形符号后，经 NFKC + 小写 + 简繁归一（仅用于比对，
//   绝不修改原文）得到的字符序列；两行有效字符序列逐一相等才视为同一句；
// - 投影时每个源词段只按其覆盖的有效字符映射到目标行同一有效字符的 UTF-16 区间，
//   时间戳原样沿用源词段，绝不插值或编造；
// - 若目标单字素经 NFKC 展开为多个有效字符且相邻源词段落入同一字素槽，合并到同一目标词段，
//   仅在真正逆序时拒绝；
// - 目标行多出的标点/符号并入相邻词段，仅扩展字符区间、不改时间；
// - 仅由标点/符号/空白组成的行没有有效字符，退回原文规范化文本作为匹配键，且只允许原文一致投影。

extension WordTimingMergeService {

    /// 一个有效字符及其在原文中所属字素的 UTF-16 区间。
    struct MatchKeyUnit {
        let character: Character
        let utf16Start: Int
        let utf16End: Int
    }

    /// 原文中一个字素的 UTF-16 区间；`isAbsorbable` 表示非空白且不含有效字符（标点/符号类）。
    struct GraphemeSlot {
        let utf16Start: Int
        let utf16End: Int
        let isAbsorbable: Bool
        let isOpeningPunctuation: Bool
    }

    struct MatchKeyProfile {
        let matchKey: String
        let units: [MatchKeyUnit]
        let graphemes: [GraphemeSlot]
    }

    /// 仅标点/符号行的匹配键前缀，避免与常规有效字符键冲突。
    static let punctuationOnlyKeyPrefix = "\u{1}"

    private static let traditionalToSimplifiedTransform = StringTransform(rawValue: "Traditional-Simplified")

    /// 判断字符在 MatchKey 比对中是否应被忽略：
    /// 空白、标点，以及非彩色象形 Emoji 的 Unicode 符号（含 `♥`/`♥️`/`❤️`/`♡`/`★`/`☆`/`～`/`~`/`♪`/`♫` 等）；
    /// 保留 `🌊`/`🎵` 等默认彩色象形 Emoji（`isEmojiPresentation == true`）。
    static func isIgnorableInMatchKey(_ character: Character) -> Bool {
        if character.isWhitespace || character.isPunctuation {
            return true
        }
        if character.isSymbol {
            return !character.unicodeScalars.contains { $0.properties.isEmojiPresentation }
        }
        return false
    }

    static func makeMatchKeyProfile(text: String, normalized: String) -> MatchKeyProfile {
        var units: [MatchKeyUnit] = []
        var graphemes: [GraphemeSlot] = []
        var cursor = 0
        for character in text {
            let start = cursor
            let end = start + character.utf16.count
            cursor = end
            var producedUnit = false
            if !isIgnorableInMatchKey(character) {
                let folded = String(character).precomposedStringWithCompatibilityMapping.lowercased()
                for foldedCharacter in folded where !isIgnorableInMatchKey(foldedCharacter) {
                    let simplified = simplifyIfCJKIdeograph(foldedCharacter)
                    for unitCharacter in simplified where !isIgnorableInMatchKey(unitCharacter) {
                        units.append(MatchKeyUnit(character: unitCharacter, utf16Start: start, utf16End: end))
                        producedUnit = true
                    }
                }
            }
            graphemes.append(
                GraphemeSlot(
                    utf16Start: start,
                    utf16End: end,
                    isAbsorbable: !producedUnit && !character.isWhitespace,
                    isOpeningPunctuation: isOpeningPunctuation(character)
                )
            )
        }
        let matchKey = units.isEmpty
            ? punctuationOnlyKeyPrefix + normalized
            : String(units.map(\.character))
        return MatchKeyProfile(matchKey: matchKey, units: units, graphemes: graphemes)
    }

    static func unitsEqual<S1: Collection, S2: Collection>(
        _ lhs: S1,
        _ rhs: S2
    ) -> Bool where S1.Element == MatchKeyUnit, S2.Element == MatchKeyUnit {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.character == $1.character }
    }

    // MARK: - 逐有效字符投影

    /// 有效字符序列一致但原文存在标点、符号、简繁、大小写、全半角或空白差异时的逐字符投影。
    static func projectWordSpansByMatchKey(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        guard let projected = projectWordSpansByUnits(
            sourceSpans: source.wordSpans,
            sourceUTF16Count: source.utf16Units.count,
            sourceUnits: source.keyUnits[...],
            targetUnits: target.keyUnits[...]
        ) else {
            return nil
        }
        return absorbAdjacentPunctuation(projected, graphemes: target.graphemes)
    }

    /// 通用投影原语：将 `sourceSpans` 经对齐的 `sourceUnits` 投影到 `targetUnits` 切片。
    /// - Parameter validateUnitRange: 可选回调，校验源词段覆盖的相对有效字符区间 `(firstOffset, lastOffset)`
    ///   是否合法（例如禁止单个词段跨越括号间隔）。
    static func projectWordSpansByUnits(
        sourceSpans: [LyricWordSpan],
        sourceUTF16Count: Int,
        sourceUnits: ArraySlice<MatchKeyUnit>,
        targetUnits: ArraySlice<MatchKeyUnit>,
        validateUnitRange: ((Int, Int) -> Bool)? = nil
    ) -> [LyricWordSpan]? {
        guard !sourceUnits.isEmpty, unitsEqual(sourceUnits, targetUnits) else {
            return nil
        }
        let srcBase = sourceUnits.startIndex
        let tgtBase = targetUnits.startIndex
        let unitCount = sourceUnits.count

        var projected: [LyricWordSpan] = []
        projected.reserveCapacity(sourceSpans.count)
        var previousSourceEnd = 0
        var unitOffset = 0
        for span in sourceSpans {
            guard let rawEnd = validatedSourceSpanEnd(
                span: span, previousEnd: previousSourceEnd, limit: sourceUTF16Count
            ) else {
                return nil
            }
            previousSourceEnd = rawEnd
            while unitOffset < unitCount, sourceUnits[srcBase + unitOffset].utf16Start < span.utf16Location {
                unitOffset += 1
            }
            let firstOffset = unitOffset
            while unitOffset < unitCount, sourceUnits[srcBase + unitOffset].utf16Start < rawEnd {
                unitOffset += 1
            }
            guard unitOffset > firstOffset else { continue }
            let lastOffset = unitOffset - 1
            if let validateUnitRange, !validateUnitRange(firstOffset, lastOffset) {
                return nil
            }
            let targetStart = targetUnits[tgtBase + firstOffset].utf16Start
            let targetEnd = targetUnits[tgtBase + lastOffset].utf16End
            let candidate = LyricWordSpan(
                utf16Location: targetStart,
                utf16Length: targetEnd - targetStart,
                startMs: span.startMs,
                endMs: span.endMs
            )
            guard appendOrMergeProjectedSpan(candidate, into: &projected) else {
                return nil
            }
        }
        return projected.isEmpty ? nil : projected
    }

    static func validatedSourceSpanEnd(span: LyricWordSpan, previousEnd: Int, limit: Int) -> Int? {
        let (rawEnd, overflow) = span.utf16Location.addingReportingOverflow(span.utf16Length)
        guard !overflow, span.utf16Location >= previousEnd, span.utf16Length > 0, rawEnd <= limit else {
            return nil
        }
        return rawEnd
    }

    static func advanceUnitRange(
        in units: [MatchKeyUnit],
        cursor: inout Int,
        startUTF16: Int,
        endUTF16: Int
    ) -> Range<Int> {
        let count = units.count
        while cursor < count, units[cursor].utf16Start < startUTF16 {
            cursor += 1
        }
        let first = cursor
        while cursor < count, units[cursor].utf16Start < endUTF16 {
            cursor += 1
        }
        return first..<cursor
    }

    /// 追加投影词段；当目标单字素因 NFKC 展开共享同一 UTF-16 槽位导致相邻源词段重叠时安全合并，
    /// 仅在真正逆序（`span.utf16Location < last.utf16Location`）时返回 false。
    static func appendOrMergeProjectedSpan(
        _ span: LyricWordSpan,
        into projected: inout [LyricWordSpan]
    ) -> Bool {
        guard span.utf16Length > 0 else { return false }
        let targetStart = span.utf16Location
        let targetEnd = targetStart + span.utf16Length
        if let last = projected.last {
            let lastEnd = last.utf16Location + last.utf16Length
            if targetStart < last.utf16Location {
                return false
            }
            if targetStart < lastEnd {
                let mergedEnd = max(lastEnd, targetEnd)
                projected[projected.count - 1] = LyricWordSpan(
                    utf16Location: last.utf16Location,
                    utf16Length: mergedEnd - last.utf16Location,
                    startMs: min(last.startMs, span.startMs),
                    endMs: max(last.endMs, span.endMs)
                )
                return true
            }
        }
        projected.append(span)
        return true
    }

    /// 将目标行紧邻词段、未被覆盖的可吸收标点/符号字素并入词段
    /// （先向后吸收尾随标点且不抢夺后词开括号/开引号，再向前吸收前导标点）。
    /// - Parameter allowedRanges: 可选的受限 UTF-16 范围列表；传入时每个词段仅在包含它的范围内吸收。
    static func absorbAdjacentPunctuation(
        _ spans: [LyricWordSpan],
        graphemes: [GraphemeSlot],
        allowedRanges: [Range<Int>]? = nil
    ) -> [LyricWordSpan] {
        var result = spans
        var slotByStart: [Int: GraphemeSlot] = [:]
        var slotByEnd: [Int: GraphemeSlot] = [:]
        for slot in graphemes {
            slotByStart[slot.utf16Start] = slot
            slotByEnd[slot.utf16End] = slot
        }
        let spanBounds: [Range<Int>] = result.map { span in
            let spanEnd = span.utf16Location + span.utf16Length
            guard let allowedRanges else { return 0..<Int.max }
            return allowedRanges.first { $0.lowerBound <= span.utf16Location && spanEnd <= $0.upperBound }
                ?? (span.utf16Location..<spanEnd)
        }
        for index in result.indices {
            let nextStart = index + 1 < result.count ? result[index + 1].utf16Location : Int.max
            let limit = min(nextStart, spanBounds[index].upperBound)
            let hasNextSpan = index + 1 < result.count
            var end = result[index].utf16Location + result[index].utf16Length
            while let slot = slotByStart[end], slot.isAbsorbable, slot.utf16End <= limit {
                if hasNextSpan, slot.isOpeningPunctuation {
                    break
                }
                end = slot.utf16End
            }
            result[index].utf16Length = end - result[index].utf16Location
        }
        for index in result.indices {
            let prevEnd = index > 0 ? result[index - 1].utf16Location + result[index - 1].utf16Length : 0
            let floor = max(prevEnd, spanBounds[index].lowerBound)
            let end = result[index].utf16Location + result[index].utf16Length
            var start = result[index].utf16Location
            while let slot = slotByEnd[start], slot.isAbsorbable, slot.utf16Start >= floor {
                start = slot.utf16Start
            }
            result[index].utf16Location = start
            result[index].utf16Length = end - start
        }
        return result
    }

    // MARK: - 字符归一化辅助

    private static func isCJKIdeographScalar(_ value: UInt32) -> Bool {
        (0x3400...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0x20000...0x2FA1F).contains(value)
    }

    private static func simplifyIfCJKIdeograph(_ character: Character) -> String {
        guard character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first,
              isCJKIdeographScalar(scalar.value),
              let transformed = String(character).applyingTransform(
                  traditionalToSimplifiedTransform,
                  reverse: false
              ),
              !transformed.isEmpty
        else {
            return String(character)
        }
        return transformed
    }

    private static func isOpeningPunctuation(_ character: Character) -> Bool {
        guard let firstScalar = character.unicodeScalars.first else { return false }
        let category = firstScalar.properties.generalCategory
        return category == .openPunctuation || category == .initialPunctuation
    }
}
