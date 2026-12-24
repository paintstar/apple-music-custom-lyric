import Foundation
import ShinAppleKit

// 无损逐字时间轴合并的第二步（UTF-16 安全投影）与第三步（时间基线换算、全局中位数偏移、
// 相对平移及未匹配邻行保序守卫）。

extension WordTimingMergeService {

    struct AlignedLineTiming {
        let startMs: Int64
        let endMs: Int64?
        let wordSpans: [LyricWordSpan]
    }

    /// 文档级中位数基线偏移所需的最小有效样本行数。
    private static let minGlobalBaselineSamples = 3

    // MARK: - 第二步：UTF-16 安全投影

    static func projectWordSpans(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        if target.utf16Units == source.utf16Units {
            return validateProjectedSpans(source.wordSpans, against: target.utf16Units)
        }
        guard !target.trimmedUTF16.isEmpty, target.trimmedUTF16 == source.trimmedUTF16 else {
            return projectWordSpansByMatchKey(from: source, onto: target)
                .flatMap { validateProjectedSpans($0, against: target.utf16Units) }
        }
        var projected: [LyricWordSpan] = []
        projected.reserveCapacity(source.wordSpans.count)
        for span in source.wordSpans {
            let (rawEnd, overflow) = span.utf16Location.addingReportingOverflow(span.utf16Length)
            guard !overflow, span.utf16Location >= 0, span.utf16Length > 0 else { return nil }
            let clampedStart = max(span.utf16Location, source.leadingUTF16)
            let clampedEnd = min(rawEnd, source.trimmedEndUTF16)
            guard clampedEnd > clampedStart else { continue }
            let shiftedLocation = (clampedStart - source.leadingUTF16) + target.leadingUTF16
            let shiftedLength = clampedEnd - clampedStart
            projected.append(
                LyricWordSpan(
                    utf16Location: shiftedLocation,
                    utf16Length: shiftedLength,
                    startMs: span.startMs,
                    endMs: span.endMs
                )
            )
        }
        return validateProjectedSpans(projected, against: target.utf16Units)
    }

    static func validateProjectedSpans(
        _ spans: [LyricWordSpan],
        against utf16Units: [UInt16]
    ) -> [LyricWordSpan]? {
        guard !spans.isEmpty else { return nil }
        var previousEndUTF16: Int?
        for span in spans {
            guard span.utf16Location >= 0, span.utf16Length > 0 else { return nil }
            let (endUTF16, overflow) = span.utf16Location.addingReportingOverflow(span.utf16Length)
            guard !overflow, endUTF16 <= utf16Units.count else { return nil }
            if isLowSurrogate(utf16Units[span.utf16Location]) {
                return nil
            }
            if endUTF16 < utf16Units.count, isLowSurrogate(utf16Units[endUTF16]) {
                return nil
            }
            if let prevEnd = previousEndUTF16, span.utf16Location < prevEnd {
                return nil
            }
            previousEndUTF16 = endUTF16
        }
        return spans
    }

    private static func isLowSurrogate(_ unit: UInt16) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }

    // MARK: - 第三步：文档级全局基线偏移与单行时间对齐

    /// 当已匹配打轴样本 ≥ 3 且时间差中位数绝对值大于 2.5s 时，返回全局大剪辑偏移（`existing - converted`）。
    static func computeGlobalBaselineShiftMs(
        matches: [PreparedMatch],
        targets: [TargetLineEntry],
        offsets: TimingOffsets
    ) -> Int64? {
        var diffs: [Int64] = []
        diffs.reserveCapacity(matches.count)
        for match in matches {
            guard let existingStartMs = targets[match.targetPos].line.startMs,
                  let convertedStartMs = convertToExistingRawMs(match.sourceStartMs, offsets: offsets)
            else {
                continue
            }
            let (diff, overflow) = existingStartMs.subtractingReportingOverflow(convertedStartMs)
            if !overflow {
                diffs.append(diff)
            }
        }
        guard diffs.count >= minGlobalBaselineSamples else { return nil }
        diffs.sort()
        let mid = diffs.count / 2
        let median = diffs.count.isMultiple(of: 2)
            ? overflowSafeMidpoint(diffs[mid - 1], diffs[mid])
            : diffs[mid]
        return clampedAbsoluteDifference(median, 0) > sameBaselineThresholdMs ? median : nil
    }

    static func alignTiming(
        match: PreparedMatch,
        onto target: TargetLineEntry,
        offsets: TimingOffsets,
        globalBaselineShiftMs: Int64?,
        previousMergedStartMs: Int64?
    ) -> AlignedLineTiming? {
        guard let converted = convertPreparedTiming(match: match, offsets: offsets) else {
            return nil
        }
        let monotonicFloorMs: Int64? = match.allowsOverlapWithPrevious ? nil : previousMergedStartMs
        guard var shiftDelta = resolveShiftDelta(
            convertedStartMs: converted.startMs,
            existingStartMs: target.line.startMs,
            globalBaselineShiftMs: globalBaselineShiftMs,
            previousMergedStartMs: monotonicFloorMs
        ) else {
            return nil
        }
        let (candidateStart, startOverflow) = converted.startMs.addingReportingOverflow(shiftDelta)
        guard !startOverflow else { return nil }
        if let prev = monotonicFloorMs, candidateStart < prev {
            let shortfall = clampedAbsoluteDifference(prev, candidateStart)
            guard shortfall <= sameBaselineThresholdMs else { return nil }
            let (adjustedDelta, adjustOverflow) = shiftDelta.addingReportingOverflow(shortfall)
            guard !adjustOverflow else { return nil }
            shiftDelta = adjustedDelta
        }
        return applyShiftDelta(
            shiftDelta,
            startMs: converted.startMs,
            endMs: converted.endMs,
            spans: converted.spans,
            previousMergedStartMs: monotonicFloorMs
        )
    }

    // MARK: - 内部时间换算与平移辅助

    struct ConvertedTiming {
        let startMs: Int64
        let endMs: Int64?
        let spans: [LyricWordSpan]
    }

    static func convertPreparedTiming(
        match: PreparedMatch,
        offsets: TimingOffsets
    ) -> ConvertedTiming? {
        guard let convertedStartMs = convertToExistingRawMs(match.sourceStartMs, offsets: offsets) else {
            return nil
        }
        let convertedEndMs: Int64?
        if let rawEndMs = match.sourceEndMs {
            guard let converted = convertToExistingRawMsAllowingNegative(rawEndMs, offsets: offsets) else {
                return nil
            }
            convertedEndMs = converted
        } else {
            convertedEndMs = nil
        }

        var convertedSpans: [LyricWordSpan] = []
        convertedSpans.reserveCapacity(match.projectedSpans.count)
        for span in match.projectedSpans {
            guard let spanStart = convertToExistingRawMsAllowingNegative(span.startMs, offsets: offsets),
                  let spanEnd = convertToExistingRawMsAllowingNegative(span.endMs, offsets: offsets),
                  spanEnd >= spanStart
            else {
                return nil
            }
            convertedSpans.append(
                LyricWordSpan(
                    utf16Location: span.utf16Location,
                    utf16Length: span.utf16Length,
                    startMs: spanStart,
                    endMs: spanEnd
                )
            )
        }
        return ConvertedTiming(startMs: convertedStartMs, endMs: convertedEndMs, spans: convertedSpans)
    }

    private static func resolveShiftDelta(
        convertedStartMs: Int64,
        existingStartMs: Int64?,
        globalBaselineShiftMs: Int64?,
        previousMergedStartMs: Int64?
    ) -> Int64? {
        if let medianDiff = globalBaselineShiftMs {
            return resolveGlobalShiftDelta(
                convertedStartMs: convertedStartMs,
                existingStartMs: existingStartMs,
                medianDiff: medianDiff,
                previousMergedStartMs: previousMergedStartMs
            )
        }
        guard let existingStartMs else {
            return 0
        }
        let distance = clampedAbsoluteDifference(convertedStartMs, existingStartMs)
        let needsBaselineSnap = distance > sameBaselineThresholdMs
        if needsBaselineSnap {
            if let prev = previousMergedStartMs, existingStartMs < prev, convertedStartMs >= prev {
                return 0
            }
            let (delta, overflow) = existingStartMs.subtractingReportingOverflow(convertedStartMs)
            return overflow ? nil : delta
        }
        let breaksOrder = previousMergedStartMs.map { convertedStartMs < $0 && existingStartMs >= $0 } ?? false
        guard breaksOrder else {
            return 0
        }
        let (delta, overflow) = existingStartMs.subtractingReportingOverflow(convertedStartMs)
        return overflow ? nil : delta
    }

    private static func resolveGlobalShiftDelta(
        convertedStartMs: Int64,
        existingStartMs: Int64?,
        medianDiff: Int64,
        previousMergedStartMs: Int64?
    ) -> Int64? {
        guard let existingStartMs else {
            return medianDiff
        }
        let (diff, overflow) = existingStartMs.subtractingReportingOverflow(convertedStartMs)
        guard !overflow else { return nil }
        let (medianStart, mOverflow) = convertedStartMs.addingReportingOverflow(medianDiff)
        if clampedAbsoluteDifference(diff, medianDiff) <= sameBaselineThresholdMs {
            return (!mOverflow && medianStart >= 0) ? medianDiff : diff
        }
        if let prev = previousMergedStartMs, existingStartMs < prev, !mOverflow, medianStart >= prev {
            return medianDiff
        }
        return diff
    }

    static func applyShiftDelta(
        _ delta: Int64,
        startMs: Int64,
        endMs: Int64?,
        spans: [LyricWordSpan],
        previousMergedStartMs: Int64?
    ) -> AlignedLineTiming? {
        let (finalStartMs, startOverflow) = startMs.addingReportingOverflow(delta)
        guard !startOverflow, finalStartMs >= 0 else { return nil }
        if let prev = previousMergedStartMs, finalStartMs < prev {
            return nil
        }

        var finalEndMs: Int64?
        if let endMs {
            let (shiftedEnd, endOverflow) = endMs.addingReportingOverflow(delta)
            guard !endOverflow, shiftedEnd >= finalStartMs else { return nil }
            finalEndMs = shiftedEnd
        } else {
            finalEndMs = nil
        }

        var finalSpans: [LyricWordSpan] = []
        finalSpans.reserveCapacity(spans.count)
        var maxSpanEndMs: Int64?
        for span in spans {
            let (rawStart, sOverflow) = span.startMs.addingReportingOverflow(delta)
            let (rawEnd, eOverflow) = span.endMs.addingReportingOverflow(delta)
            guard !sOverflow, !eOverflow, rawEnd >= rawStart else {
                return nil
            }
            let shiftedStart = max(0, rawStart)
            let shiftedEnd = max(shiftedStart, rawEnd)
            maxSpanEndMs = maxSpanEndMs.map { max($0, shiftedEnd) } ?? shiftedEnd
            finalSpans.append(
                LyricWordSpan(
                    utf16Location: span.utf16Location,
                    utf16Length: span.utf16Length,
                    startMs: shiftedStart,
                    endMs: shiftedEnd
                )
            )
        }
        if let currentEndMs = finalEndMs, let maxSpanEndMs, maxSpanEndMs > currentEndMs {
            finalEndMs = maxSpanEndMs
        }
        return AlignedLineTiming(startMs: finalStartMs, endMs: finalEndMs, wordSpans: finalSpans)
    }

    private static func convertToExistingRawMs(
        _ incomingMs: Int64,
        offsets: TimingOffsets
    ) -> Int64? {
        guard let converted = convertToExistingRawMsAllowingNegative(incomingMs, offsets: offsets),
              converted >= 0
        else {
            return nil
        }
        return converted
    }

    private static func convertToExistingRawMsAllowingNegative(
        _ incomingMs: Int64,
        offsets: TimingOffsets
    ) -> Int64? {
        let (effective, overflow1) = incomingMs.subtractingReportingOverflow(offsets.incomingOffsetMs)
        guard !overflow1 else { return nil }
        let (converted, overflow2) = effective.addingReportingOverflow(offsets.existingOffsetMs)
        guard !overflow2 else { return nil }
        return converted
    }

    /// 零溢出计算两个 `Int64` 边界的整数中点（同号用差值折半，异号直接相加折半）。
    static func overflowSafeMidpoint(_ lower: Int64, _ upper: Int64) -> Int64 {
        if (lower >= 0) == (upper >= 0) {
            return lower + (upper - lower) / 2
        }
        return (lower + upper) / 2
    }
}
