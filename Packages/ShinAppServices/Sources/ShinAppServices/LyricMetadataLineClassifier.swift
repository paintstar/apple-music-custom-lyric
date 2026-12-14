import Foundation
import ShinAppleKit

// MARK: - 本地非歌词行识别与翻译同文去重器

/// 纯本地歌词元数据与结构标记识别器（无 IO、网络或 UI 依赖）。
/// 用于在 AI 批量翻译/注音及重点词汇提炼前跳过制作信息与非人声占位行，并识别与原文一致的冗余译文。
public enum LyricMetadataLineClassifier {
    private static let shortDocumentLineThreshold = 12
    private static let standardHeaderContextAnchor = 3
    private static let standardFooterContextAnchor = 2
    private static let continuationHeaderZoneLimit = 15
    private static let continuationFooterZoneLimit = 12

    /// 识别文档中无需 AI 处理的非歌词行，返回稳定 `LyricLine.id` 到跳过原因的映射。
    public static func classifyLines(in document: LyricDocument) -> [UUID: LyricSkipReason] {
        let nonEmpty = document.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !nonEmpty.isEmpty else { return [:] }

        let count = nonEmpty.count
        var reasons = [LyricSkipReason?](repeating: nil, count: count)
        let parsedKeys = nonEmpty.map { parseCreditKeyValue(from: $0.text) }

        // 第一遍：结构标记、首行标题署名、任意位置强岗位词、极前后锚点区上下文岗位词。
        for index in 0..<count {
            let text = nonEmpty[index].text
            if isSectionOrNonVocalMarker(text) {
                reasons[index] = .sectionOrNonVocalMarker
                continue
            }
            if index == 0, isTitleCreditHeader(text, metadata: document.metadata) {
                reasons[index] = .creditMetadata
                continue
            }
            guard let pair = parsedKeys[index] else { continue }
            let match = matchCreditKey(pair.key)
            if match == .strong {
                reasons[index] = .creditMetadata
            } else if match == .context,
                      !hasSentenceEndingPunctuation(in: pair.value),
                      isInContextAnchorZone(index: index, count: count) {
                reasons[index] = .creditMetadata
            }
        }

        // 第二遍：沿已建立的演职员区块向相邻行传播上下文岗位词与 "/" 续行。
        propagateAdjacentCredits(
            nonEmpty: nonEmpty,
            parsedKeys: parsedKeys,
            reasons: &reasons
        )

        var result: [UUID: LyricSkipReason] = [:]
        for index in 0..<count {
            if let reason = reasons[index] {
                result[nonEmpty[index].id] = reason
            }
        }
        return result
    }

    /// 判断译文是否与原文实质相同（忽略全半角、繁简、大小写、空白、标点与符号差异）。
    public static func isTranslationIdenticalToOriginal(original: String, translation: String) -> Bool {
        let normalizedOriginal = normalizedForIdenticalComparison(original)
        let normalizedTranslation = normalizedForIdenticalComparison(translation)
        guard !normalizedOriginal.isEmpty, !normalizedTranslation.isEmpty else {
            return false
        }
        return normalizedOriginal == normalizedTranslation
    }

    // MARK: - 内部规范化与传播

    static func normalizeText(_ raw: String) -> String {
        let nfkc = raw.precomposedStringWithCompatibilityMapping
        let simplified = nfkc.applyingTransform(
            StringTransform("Traditional-Simplified"),
            reverse: false
        ) ?? nfkc
        return simplified.lowercased()
    }

    private static func normalizedForIdenticalComparison(_ raw: String) -> String {
        let normalized = normalizeText(raw)
        let filtered = normalized.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.punctuationCharacters.contains(scalar)
                && !CharacterSet.symbols.contains(scalar)
        }
        return String(String.UnicodeScalarView(filtered))
    }

    private static func isInContextAnchorZone(index: Int, count: Int) -> Bool {
        if count <= shortDocumentLineThreshold {
            let headerLimit = min(2, count / 4)
            return index < headerLimit
        }
        return index < standardHeaderContextAnchor
            || index >= max(0, count - standardFooterContextAnchor)
    }

    private static func isContextCreditCandidate(_ pair: (key: String, value: String)?) -> Bool {
        guard let pair else { return false }
        return matchCreditKey(pair.key) == .context && !hasSentenceEndingPunctuation(in: pair.value)
    }

    private static func propagateAdjacentCredits(
        nonEmpty: [LyricLine],
        parsedKeys: [(key: String, value: String)?],
        reasons: inout [LyricSkipReason?]
    ) {
        let count = nonEmpty.count
        var inHeaderZone = (0..<count).map { $0 < continuationHeaderZoneLimit }
        var inFooterZone = (0..<count).map { $0 >= max(0, count - continuationFooterZoneLimit) }

        var changed = true
        while changed {
            changed = false
            expandEdgeZones(
                reasons: reasons,
                inHeaderZone: &inHeaderZone,
                inFooterZone: &inFooterZone
            )
            for index in 0..<count where reasons[index] == nil {
                let prevIsCredit = index > 0 && reasons[index - 1] == .creditMetadata
                let nextIsCredit = index + 1 < count && reasons[index + 1] == .creditMetadata
                let inEdgeZone = inHeaderZone[index] || inFooterZone[index]

                if prevIsCredit || nextIsCredit, isContextCreditCandidate(parsedKeys[index]) {
                    reasons[index] = .creditMetadata
                    changed = true
                } else if inEdgeZone, prevIsCredit, isCreditContinuationLine(nonEmpty[index].text) {
                    reasons[index] = .creditMetadata
                    changed = true
                } else if inFooterZone[index],
                          nextIsCredit,
                          index > 0,
                          reasons[index - 1] == nil,
                          isCreditContinuationLine(nonEmpty[index].text),
                          isContextCreditCandidate(parsedKeys[index - 1]) {
                    // 尾部演职员表反向传播遇到夹在两行岗位间的 "/" 续行时，连同前置岗位行一并恢复。
                    reasons[index - 1] = .creditMetadata
                    reasons[index] = .creditMetadata
                    changed = true
                }
            }
        }
    }

    private static func expandEdgeZones(
        reasons: [LyricSkipReason?],
        inHeaderZone: inout [Bool],
        inFooterZone: inout [Bool]
    ) {
        let count = reasons.count
        guard count > 1 else { return }
        for index in 1..<count {
            if inHeaderZone[index - 1], reasons[index - 1] == .creditMetadata {
                inHeaderZone[index] = true
            }
        }
        for index in stride(from: count - 2, through: 0, by: -1) {
            if inFooterZone[index + 1], reasons[index + 1] == .creditMetadata {
                inFooterZone[index] = true
            }
        }
    }
}
