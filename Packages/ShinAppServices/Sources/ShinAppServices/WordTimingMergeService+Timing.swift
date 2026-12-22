import Foundation
import ShinAppleKit

// 无损逐字时间轴合并的第二步（UTF-16 安全投影）与第三步（时间基线换算与相对平移）。

extension WordTimingMergeService {

    struct AlignedLineTiming {
        let startMs: Int64
        let endMs: Int64?
        let wordSpans: [LyricWordSpan]
    }

    // MARK: - 第二步：UTF-16 安全投影

    static func projectWordSpans(
        from source: SourceLineEntry,
        onto target: TargetLineEntry
    ) -> [LyricWordSpan]? {
        if target.utf16Units == source.utf16Units {
            return validateProjectedSpans(source.wordSpans, against: target.utf16Units)
        }
        guard !target.trimmedUTF16.isEmpty, target.trimmedUTF16 == source.trimmedUTF16 else {
            // 原文仅差标点、大小写、全半角或空白时，按有效字符逐一投影；否则返回 nil 保护原句。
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

    private static func validateProjectedSpans(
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

    // MARK: - 第三步：时间基线对齐

    static func alignTiming(
        from source: SourceLineEntry,
        projectedSpans: [LyricWordSpan],
        onto target: TargetLineEntry,
        offsets: TimingOffsets,
        previousMergedStartMs: Int64?
    ) -> AlignedLineTiming? {
        guard let convertedStartMs = convertToExistingRawMs(
            source.startMs,
            offsets: offsets
        ) else {
            return nil
        }
        let convertedEndMs: Int64?
        if let rawEndMs = source.line.endMs {
            guard let converted = convertToExistingRawMs(rawEndMs, offsets: offsets) else {
                return nil
            }
            convertedEndMs = converted
        } else {
            convertedEndMs = nil
        }

        var convertedSpans: [LyricWordSpan] = []
        convertedSpans.reserveCapacity(projectedSpans.count)
        for span in projectedSpans {
            guard let spanStart = convertToExistingRawMs(span.startMs, offsets: offsets),
                  let spanEnd = convertToExistingRawMs(span.endMs, offsets: offsets),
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

        guard let shiftDelta = resolveShiftDelta(
            convertedStartMs: convertedStartMs,
            existingStartMs: target.line.startMs,
            previousMergedStartMs: previousMergedStartMs
        ) else {
            return nil
        }

        return applyShiftDelta(
            shiftDelta,
            startMs: convertedStartMs,
            endMs: convertedEndMs,
            spans: convertedSpans,
            previousMergedStartMs: previousMergedStartMs
        )
    }

    private static func resolveShiftDelta(
        convertedStartMs: Int64,
        existingStartMs: Int64?,
        previousMergedStartMs: Int64?
    ) -> Int64? {
        guard let existingStartMs else {
            return 0
        }
        let distance = clampedAbsoluteDifference(convertedStartMs, existingStartMs)
        let needsBaselineSnap = distance > sameBaselineThresholdMs
        let breaksOrder = previousMergedStartMs.map { convertedStartMs < $0 && existingStartMs >= $0 } ?? false
        guard needsBaselineSnap || breaksOrder else {
            return 0
        }
        let (delta, overflow) = existingStartMs.subtractingReportingOverflow(convertedStartMs)
        return overflow ? nil : delta
    }

    private static func applyShiftDelta(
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

        let finalEndMs: Int64?
        if let endMs {
            let (shiftedEnd, endOverflow) = endMs.addingReportingOverflow(delta)
            guard !endOverflow, shiftedEnd >= finalStartMs else { return nil }
            finalEndMs = shiftedEnd
        } else {
            finalEndMs = nil
        }

        var finalSpans: [LyricWordSpan] = []
        finalSpans.reserveCapacity(spans.count)
        var previousSpanStartMs: Int64?
        for span in spans {
            let (shiftedStart, sOverflow) = span.startMs.addingReportingOverflow(delta)
            let (shiftedEnd, eOverflow) = span.endMs.addingReportingOverflow(delta)
            guard !sOverflow, !eOverflow,
                  shiftedStart >= 0,
                  shiftedEnd >= shiftedStart
            else {
                return nil
            }
            if let prevSpan = previousSpanStartMs, shiftedStart < prevSpan {
                return nil
            }
            previousSpanStartMs = shiftedStart
            finalSpans.append(
                LyricWordSpan(
                    utf16Location: span.utf16Location,
                    utf16Length: span.utf16Length,
                    startMs: shiftedStart,
                    endMs: shiftedEnd
                )
            )
        }
        return AlignedLineTiming(startMs: finalStartMs, endMs: finalEndMs, wordSpans: finalSpans)
    }

    private static func convertToExistingRawMs(
        _ incomingMs: Int64,
        offsets: TimingOffsets
    ) -> Int64? {
        let (effective, overflow1) = incomingMs.subtractingReportingOverflow(offsets.incomingOffsetMs)
        guard !overflow1 else { return nil }
        let (converted, overflow2) = effective.addingReportingOverflow(offsets.existingOffsetMs)
        guard !overflow2, converted >= 0 else { return nil }
        return converted
    }
}
