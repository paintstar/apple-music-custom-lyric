import Foundation

// domain/lyrics：TTML 时间表达式严格整数毫秒解析器。
// 支持 hh:mm:ss.fff、m:ss.fff/mm:ss.fff、ss.fff、mm:ss、ss、12.34s、1234ms（及 m/h 后缀）。
// 全程 Int64 整数运算，禁用 Double；小数超 3 位截断并标记 warning；非法值报错绝不归 0。

enum TTMLTimeError: Error, Equatable {
    case formatInvalid
    case secondsOutOfRange(Int64)
    case overflow
}

enum TTMLTimeParser {

    /// 解析 TTML 时间属性（begin/end/dur）为非负整数毫秒。
    static func parse(_ raw: String) -> Result<TimestampValue, TTMLTimeError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else {
            return .failure(.formatInvalid)
        }

        if trimmed.hasSuffix("ms") {
            return parseMetricMilliseconds(String(trimmed.dropLast(2)))
        }
        if trimmed.hasSuffix("s") {
            return parseDecimalSeconds(String(trimmed.dropLast(1)), allowSecondsAtOrAbove60: true)
        }
        if trimmed.hasSuffix("m") {
            return parseMetricMinutesOrHours(String(trimmed.dropLast(1)), unitMs: 60_000)
        }
        if trimmed.hasSuffix("h") {
            return parseMetricMinutesOrHours(String(trimmed.dropLast(1)), unitMs: 3_600_000)
        }
        if trimmed.contains(":") {
            return parseClockTime(trimmed)
        }
        return parseDecimalSeconds(trimmed, allowSecondsAtOrAbove60: true)
    }

    /// `hh:mm:ss(.fff)?` 或 `mm:ss(.fff)?`（支持单位数分钟如 `3:38.097`）。
    private static func parseClockTime(_ text: String) -> Result<TimestampValue, TTMLTimeError> {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 2:
            return parseMinutesSeconds(minuteStr: String(parts[0]), secondExpr: String(parts[1]))
        case 3:
            return parseHoursMinutesSeconds(
                hourStr: String(parts[0]),
                minuteStr: String(parts[1]),
                secondExpr: String(parts[2])
            )
        default:
            return .failure(.formatInvalid)
        }
    }

    private static func parseMinutesSeconds(
        minuteStr: String,
        secondExpr: String
    ) -> Result<TimestampValue, TTMLTimeError> {
        guard LRCTagScanner.isDigits(minuteStr) else { return .failure(.formatInvalid) }
        guard let minutes = LRCTagScanner.digitsToInt64(minuteStr) else { return .failure(.overflow) }
        let secResult = parseDecimalSeconds(secondExpr, allowSecondsAtOrAbove60: false)
        switch secResult {
        case .failure(let error):
            return .failure(error)
        case .success(let secValue):
            guard let minutesMs = LRCTagScanner.checkedMultiply(minutes, 60_000),
                  let total = LRCTagScanner.checkedAdd(minutesMs, secValue.ms) else {
                return .failure(.overflow)
            }
            return .success(TimestampValue(ms: total, fractionTruncated: secValue.fractionTruncated))
        }
    }

    private static func parseHoursMinutesSeconds(
        hourStr: String,
        minuteStr: String,
        secondExpr: String
    ) -> Result<TimestampValue, TTMLTimeError> {
        guard LRCTagScanner.isDigits(hourStr), LRCTagScanner.isDigits(minuteStr) else {
            return .failure(.formatInvalid)
        }
        guard let hours = LRCTagScanner.digitsToInt64(hourStr),
              let minutes = LRCTagScanner.digitsToInt64(minuteStr) else {
            return .failure(.overflow)
        }
        guard minutes < 60 else { return .failure(.secondsOutOfRange(minutes)) }
        let secResult = parseDecimalSeconds(secondExpr, allowSecondsAtOrAbove60: false)
        switch secResult {
        case .failure(let error):
            return .failure(error)
        case .success(let secValue):
            guard let hoursMs = LRCTagScanner.checkedMultiply(hours, 3_600_000),
                  let minutesMs = LRCTagScanner.checkedMultiply(minutes, 60_000),
                  let hmMs = LRCTagScanner.checkedAdd(hoursMs, minutesMs),
                  let total = LRCTagScanner.checkedAdd(hmMs, secValue.ms) else {
                return .failure(.overflow)
            }
            return .success(TimestampValue(ms: total, fractionTruncated: secValue.fractionTruncated))
        }
    }

    /// `ss` 或 `ss.fff`（十进制秒；小数超 3 位截断并标记 warning）。
    private static func parseDecimalSeconds(
        _ expr: String,
        allowSecondsAtOrAbove60: Bool
    ) -> Result<TimestampValue, TTMLTimeError> {
        guard let split = splitIntegerAndFraction(expr) else {
            return .failure(.formatInvalid)
        }
        guard let seconds = LRCTagScanner.digitsToInt64(split.integer) else {
            return .failure(.overflow)
        }
        if !allowSecondsAtOrAbove60, seconds >= 60 {
            return .failure(.secondsOutOfRange(seconds))
        }
        let fraction = LRCTagScanner.fractionMilliseconds(split.fraction)
        guard let secondsMs = LRCTagScanner.checkedMultiply(seconds, 1_000),
              let total = LRCTagScanner.checkedAdd(secondsMs, fraction.ms) else {
            return .failure(.overflow)
        }
        return .success(TimestampValue(ms: total, fractionTruncated: fraction.truncated))
    }

    /// `1234ms` 或 `1234.5ms`（小数毫秒截断为整数毫秒并标记 warning）。
    private static func parseMetricMilliseconds(_ expr: String) -> Result<TimestampValue, TTMLTimeError> {
        guard let split = splitIntegerAndFraction(expr) else {
            return .failure(.formatInvalid)
        }
        guard let ms = LRCTagScanner.digitsToInt64(split.integer) else {
            return .failure(.overflow)
        }
        let truncated = split.fraction != nil
        return .success(TimestampValue(ms: ms, fractionTruncated: truncated))
    }

    /// `1.5m` / `1h` 等公制时间，纯整数缩放。
    private static func parseMetricMinutesOrHours(
        _ expr: String,
        unitMs: Int64
    ) -> Result<TimestampValue, TTMLTimeError> {
        guard let split = splitIntegerAndFraction(expr) else {
            return .failure(.formatInvalid)
        }
        guard let whole = LRCTagScanner.digitsToInt64(split.integer),
              let wholeMs = LRCTagScanner.checkedMultiply(whole, unitMs) else {
            return .failure(.overflow)
        }
        var extraMs = Int64(0)
        var truncated = false
        if let fraction = split.fraction {
            var remainingUnit = unitMs
            for character in fraction {
                guard let digit = LRCTagScanner.decimalDigitValue(character) else {
                    return .failure(.formatInvalid)
                }
                if remainingUnit >= 10 {
                    remainingUnit /= 10
                    guard let contribution = LRCTagScanner.checkedMultiply(Int64(digit), remainingUnit),
                          let sum = LRCTagScanner.checkedAdd(extraMs, contribution) else {
                        return .failure(.overflow)
                    }
                    extraMs = sum
                } else {
                    truncated = true
                }
            }
        }
        guard let total = LRCTagScanner.checkedAdd(wholeMs, extraMs) else {
            return .failure(.overflow)
        }
        return .success(TimestampValue(ms: total, fractionTruncated: truncated))
    }

    private static func splitIntegerAndFraction(_ expr: String) -> (integer: String, fraction: String?)? {
        guard !expr.isEmpty else { return nil }
        if let dot = expr.firstIndex(of: ".") {
            let integer = String(expr[..<dot])
            let fraction = String(expr[expr.index(after: dot)...])
            guard LRCTagScanner.isDigits(integer), LRCTagScanner.isDigits(fraction) else {
                return nil
            }
            return (integer, fraction)
        }
        guard LRCTagScanner.isDigits(expr) else { return nil }
        return (expr, nil)
    }
}
