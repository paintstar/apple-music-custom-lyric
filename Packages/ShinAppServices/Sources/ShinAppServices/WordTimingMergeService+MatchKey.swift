import Foundation
import ShinAppleKit

// 无损逐字时间轴合并的「有效字符」匹配键与逐字符安全投影。
//
// 背景：逐字源（AMLL TTML、网易云 YRC）与本地 LRC 同一句歌词常只差标点或大小写，
// 例如 LRC「…the lantern,」与 TTML「…the lantern」。旧实现要求原文 UTF-16 完全一致，
// 这类句子会被整句归为 `.textDiff` 跳过，播放时只剩整句纯白。
//
// 规则：
// - 有效字符 = 逐字素 NFKC + 小写后，去除空白与 Unicode 标点（P*）的字符；
//   两行有效字符序列逐一相等才视为同一句（措辞、字词增删仍不匹配）；
// - 投影时每个源词段只按其覆盖的有效字符映射到目标行同一有效字符的 UTF-16 区间，
//   时间戳原样沿用源词段，绝不插值或编造；
// - 目标行多出的标点（如尾随逗号）并入相邻词段，仅扩展字符区间、不改时间；
// - 仅由标点/空白组成的行没有有效字符，退回原文规范化文本作为匹配键，且只允许原文一致投影。

extension WordTimingMergeService {

    /// 一个有效字符及其在原文中所属字素的 UTF-16 区间。
    struct MatchKeyUnit {
        let character: Character
        let utf16Start: Int
        let utf16End: Int
    }

    /// 原文中一个字素的 UTF-16 区间；`isAbsorbable` 表示非空白且不含有效字符（标点类）。
    struct GraphemeSlot {
        let utf16Start: Int
        let utf16End: Int
        let isAbsorbable: Bool
    }

    struct MatchKeyProfile {
        let matchKey: String
        let units: [MatchKeyUnit]
        let graphemes: [GraphemeSlot]
    }

    /// 仅标点行的匹配键前缀，避免与常规有效字符键冲突。
    private static let punctuationOnlyKeyPrefix = "\u{1}"

    static func makeMatchKeyProfile(text: String, normalized: String) -> MatchKeyProfile {
        var units: [MatchKeyUnit] = []
        var graphemes: [GraphemeSlot] = []
        var cursor = 0
        for character in text {
            let start = cursor
            let end = start + character.utf16.count
            cursor = end
            var producedUnit = false
            if !character.isWhitespace, !character.isPunctuation {
                let folded = String(character).precomposedStringWithCompatibilityMapping.lowercased()
                for foldedCharacter in folded where !foldedCharacter.isWhitespace && !foldedCharacter.isPunctuation {
                    units.append(MatchKeyUnit(character: foldedCharacter, utf16Start: start, utf16End: end))
                    producedUnit = true
                }
            }
            graphemes.append(
                GraphemeSlot(
                    utf16Start: start,
                    utf16End: end,
                    isAbsorbable: !producedUnit && !character.isWhitespace
                )
            )
        }
        let matchKey = units.isEmpty
            ? punctuationOnlyKeyPrefix + normalized
            : String(units.map(\.character))
        return MatchKeyProfile(matchKey: matchKey, units: units, graphemes: graphemes)
    }

    // MARK: - 逐有效字符投影

    /// 有效字符序列一致但原文存在标点、大小写、全半角或空白差异时的逐字符投影。
    /// 任何不确定（序列不等、词段越界或乱序、投影后重叠）均返回 nil，由调用方跳过保护原句。
    static func projectWordSpansByMatchKey(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        guard !source.keyUnits.isEmpty,
              source.keyUnits.count == target.keyUnits.count,
              zip(source.keyUnits, target.keyUnits).allSatisfy({ $0.character == $1.character })
        else {
            return nil
        }
        var projected: [LyricWordSpan] = []
        projected.reserveCapacity(source.wordSpans.count)
        var previousSourceEnd = 0
        var unitCursor = 0
        for span in source.wordSpans {
            let (rawEnd, overflow) = span.utf16Location.addingReportingOverflow(span.utf16Length)
            guard !overflow, span.utf16Location >= previousSourceEnd, span.utf16Length > 0,
                  rawEnd <= source.utf16Units.count
            else {
                return nil
            }
            previousSourceEnd = rawEnd
            while unitCursor < source.keyUnits.count, source.keyUnits[unitCursor].utf16Start < span.utf16Location {
                unitCursor += 1
            }
            let firstUnit = unitCursor
            while unitCursor < source.keyUnits.count, source.keyUnits[unitCursor].utf16Start < rawEnd {
                unitCursor += 1
            }
            // 仅含空白或标点的源词段在目标中没有对应有效字符，直接略过（不产生新时间）。
            guard unitCursor > firstUnit else { continue }
            let targetStart = target.keyUnits[firstUnit].utf16Start
            let targetEnd = target.keyUnits[unitCursor - 1].utf16End
            if let last = projected.last, targetStart < last.utf16Location + last.utf16Length {
                return nil
            }
            projected.append(
                LyricWordSpan(
                    utf16Location: targetStart,
                    utf16Length: targetEnd - targetStart,
                    startMs: span.startMs,
                    endMs: span.endMs
                )
            )
        }
        guard !projected.isEmpty else { return nil }
        return absorbAdjacentPunctuation(projected, graphemes: target.graphemes)
    }

    /// 将目标行紧邻词段、未被覆盖的标点字素并入词段（先向后吸收尾随标点，再向前吸收前导标点）。
    private static func absorbAdjacentPunctuation(
        _ spans: [LyricWordSpan],
        graphemes: [GraphemeSlot]
    ) -> [LyricWordSpan] {
        var result = spans
        var slotByStart: [Int: GraphemeSlot] = [:]
        var slotByEnd: [Int: GraphemeSlot] = [:]
        for slot in graphemes {
            slotByStart[slot.utf16Start] = slot
            slotByEnd[slot.utf16End] = slot
        }
        for index in result.indices {
            let limit = index + 1 < result.count ? result[index + 1].utf16Location : Int.max
            var end = result[index].utf16Location + result[index].utf16Length
            while let slot = slotByStart[end], slot.isAbsorbable, slot.utf16End <= limit {
                end = slot.utf16End
            }
            result[index].utf16Length = end - result[index].utf16Location
        }
        for index in result.indices {
            let floor = index > 0 ? result[index - 1].utf16Location + result[index - 1].utf16Length : 0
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
}
