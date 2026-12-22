import Foundation

// domain/lyrics：网易云配套 `ytlrc`（译文）与 `yromalrc`（音译）时间戳对齐挂载纯函数。
// 优先精确毫秒匹配（优先有 wordSpans / 非 JSON 元数据行，同时间戳按出现顺序配对）；
// 无精确匹配时在唯一且不冲突前提下做 ≤15ms 容差匹配；绝不覆盖已有人工译文或修改原文/wordSpans。

extension YRCParser {

    /// 无精确匹配时的最大容差（整数毫秒），仅用于吸收偶发厘秒舍入偏差。
    private static let alignmentToleranceMs: Int64 = 15

    private struct TimedAnnotation {
        var startMs: Int64
        var text: String
    }

    private struct EligibleLine {
        var lineIndex: Int
        var startMs: Int64
        var priorityTier: Int
    }

    private struct AnnotationMatch {
        var lineIndex: Int
        var text: String
    }

    /// 将网易云配套 `ytlrc`（译文 LRC）与 `yromalrc`（音译 LRC）按时间戳挂载到 `LyricDocument`。
    /// - Note: 纯函数，不修改原文档的 `line.id`、`line.text`、`wordSpans` 与已有译文/注音。
    public static func attachAlignedAnnotations(
        to document: LyricDocument,
        translatedLRC: String?,
        romanizedLRC: String?,
        translationLanguage: String = "zh-Hans",
        pronunciationStyle: PronunciationStyle = .custom
        // swiftlint:disable:next large_tuple
    ) -> (document: LyricDocument, matchedTranslationCount: Int, matchedPronunciationCount: Int) {
        let translations = parseTimedAnnotations(from: translatedLRC)
        let pronunciations = parseTimedAnnotations(from: romanizedLRC)
        guard !translations.isEmpty || !pronunciations.isEmpty else {
            return (document, 0, 0)
        }

        let eligibleLines = collectEligibleLines(from: document.lines)
        guard !eligibleLines.isEmpty else {
            return (document, 0, 0)
        }

        var updated = document
        var matchedTranslationCount = 0
        var matchedPronunciationCount = 0

        if !translations.isEmpty {
            let matches = matchAnnotations(translations, to: eligibleLines)
            for match in matches {
                let langKey = LyricRichFormatSupport.normalizeTranslationLanguageKey(
                    translationLanguage,
                    fallbackText: match.text
                )
                guard updated.lines[match.lineIndex].translations[langKey] == nil else {
                    continue
                }
                updated.lines[match.lineIndex].translations[langKey] = Translation(
                    text: match.text,
                    source: .imported,
                    needsReview: false
                )
                matchedTranslationCount += 1
            }
        }

        if !pronunciations.isEmpty {
            let inferredDocLang = inferDocumentLanguage(from: updated)
            let matches = matchAnnotations(pronunciations, to: eligibleLines)
            for match in matches {
                guard updated.lines[match.lineIndex].pronunciation == nil else {
                    continue
                }
                let resolvedStyle = resolvePronunciationStyle(
                    given: pronunciationStyle,
                    romanText: match.text,
                    sourceText: updated.lines[match.lineIndex].text,
                    documentLanguage: inferredDocLang
                )
                updated.lines[match.lineIndex].pronunciation = LinePronunciation(
                    style: resolvedStyle,
                    text: match.text,
                    source: .imported(),
                    needsReview: false
                )
                matchedPronunciationCount += 1
            }
        }

        return (updated, matchedTranslationCount, matchedPronunciationCount)
    }

    // MARK: - 解析与候选收集

    private static func parseTimedAnnotations(from lrc: String?) -> [TimedAnnotation] {
        guard let lrc, !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        guard let parsed = try? LyricsParser.parse(Data(lrc.utf8)) else {
            return []
        }
        return parsed.document.lines.compactMap { line in
            guard let startMs = line.startMs else { return nil }
            let text = line.text.trimmed()
            guard !text.isEmpty else { return nil }
            return TimedAnnotation(startMs: startMs, text: text)
        }
    }

    /// 收集所有非空打轴行并标定同时间戳优先级：
    /// 0 = 含 `wordSpans` 的逐字行；1 = 含 `endMs` 的定时行；2 = 普通行 / JSON 元数据行。
    private static func collectEligibleLines(from lines: [LyricLine]) -> [EligibleLine] {
        var result: [EligibleLine] = []
        result.reserveCapacity(lines.count)
        for (index, line) in lines.enumerated() {
            guard let startMs = line.startMs, !line.text.trimmed().isEmpty else { continue }
            let tier: Int
            if line.wordSpans != nil {
                tier = 0
            } else if line.endMs != nil {
                tier = 1
            } else {
                tier = 2
            }
            result.append(EligibleLine(lineIndex: index, startMs: startMs, priorityTier: tier))
        }
        return result
    }

    // MARK: - 两阶段对齐（精确毫秒优先，其次 ≤15ms 唯一无冲突容差）

    private static func matchAnnotations(
        _ annotations: [TimedAnnotation],
        to eligibleLines: [EligibleLine]
    ) -> [AnnotationMatch] {
        var exactBuckets: [Int64: [EligibleLine]] = [:]
        for line in eligibleLines {
            exactBuckets[line.startMs, default: []].append(line)
        }
        for key in exactBuckets.keys {
            exactBuckets[key]?.sort { ($0.priorityTier, $0.lineIndex) < ($1.priorityTier, $1.lineIndex) }
        }

        var bucketCursor: [Int64: Int] = [:]
        var claimedLineIndices = Set<Int>()
        var matched: [AnnotationMatch] = []
        var unmatchedForTolerance: [TimedAnnotation] = []

        for annotation in annotations {
            guard let bucket = exactBuckets[annotation.startMs] else {
                unmatchedForTolerance.append(annotation)
                continue
            }
            let cursor = bucketCursor[annotation.startMs, default: 0]
            guard cursor < bucket.count else { continue }
            let target = bucket[cursor]
            bucketCursor[annotation.startMs] = cursor + 1
            claimedLineIndices.insert(target.lineIndex)
            matched.append(AnnotationMatch(lineIndex: target.lineIndex, text: annotation.text))
        }

        if !unmatchedForTolerance.isEmpty {
            let toleranceMatches = matchWithinTolerance(
                unmatchedForTolerance,
                eligibleLines: eligibleLines,
                claimedLineIndices: claimedLineIndices
            )
            matched.append(contentsOf: toleranceMatches)
        }
        return matched
    }

    private static func matchWithinTolerance(
        _ annotations: [TimedAnnotation],
        eligibleLines: [EligibleLine],
        claimedLineIndices: Set<Int>
    ) -> [AnnotationMatch] {
        let remaining = eligibleLines
            .filter { !claimedLineIndices.contains($0.lineIndex) }
            .sorted { ($0.startMs, $0.priorityTier, $0.lineIndex) < ($1.startMs, $1.priorityTier, $1.lineIndex) }
        guard !remaining.isEmpty else { return [] }

        var proposals: [Int: [TimedAnnotation]] = [:]
        for annotation in annotations {
            let candidates = linesWithinTolerance(of: annotation.startMs, in: remaining)
            guard let uniqueTarget = resolveUniqueToleranceTarget(from: candidates) else { continue }
            proposals[uniqueTarget.lineIndex, default: []].append(annotation)
        }

        var matched: [AnnotationMatch] = []
        for (lineIndex, proposed) in proposals where proposed.count == 1 {
            matched.append(AnnotationMatch(lineIndex: lineIndex, text: proposed[0].text))
        }
        matched.sort { $0.lineIndex < $1.lineIndex }
        return matched
    }

    private static func linesWithinTolerance(
        of targetMs: Int64,
        in sortedLines: [EligibleLine]
    ) -> [EligibleLine] {
        let (lowerBound, lowerOverflow) = targetMs.subtractingReportingOverflow(alignmentToleranceMs)
        let minMs = lowerOverflow ? Int64.min : lowerBound
        let (upperBound, upperOverflow) = targetMs.addingReportingOverflow(alignmentToleranceMs)
        let maxMs = upperOverflow ? Int64.max : upperBound

        var low = 0
        var high = sortedLines.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedLines[mid].startMs < minMs {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var result: [EligibleLine] = []
        var cursor = low
        while cursor < sortedLines.count, sortedLines[cursor].startMs <= maxMs {
            result.append(sortedLines[cursor])
            cursor += 1
        }
        return result
    }

    private static func resolveUniqueToleranceTarget(from candidates: [EligibleLine]) -> EligibleLine? {
        if candidates.count == 1 {
            return candidates[0]
        }
        guard candidates.count > 1 else { return nil }
        let lyricOnly = candidates.filter { $0.priorityTier < 2 }
        return lyricOnly.count == 1 ? lyricOnly[0] : nil
    }

    // MARK: - 语言与注音样式推断

    private static func inferDocumentLanguage(from document: LyricDocument) -> String? {
        if let declared = document.sourceLanguage?.trimmed(), !declared.isEmpty {
            return declared
        }
        let sample = document.lines.map(\.text).joined(separator: " ")
        if LyricRichFormatSupport.containsKana(sample) {
            return "ja"
        }
        if LyricRichFormatSupport.containsHangul(sample) {
            return "ko"
        }
        return nil
    }

    private static func resolvePronunciationStyle(
        given: PronunciationStyle,
        romanText: String,
        sourceText: String,
        documentLanguage: String?
    ) -> PronunciationStyle {
        if given != .custom {
            return given
        }
        return LyricRichFormatSupport.inferPronunciationStyle(
            lang: nil,
            romanText: romanText,
            sourceText: sourceText,
            documentLanguage: documentLanguage
        )
    }
}
