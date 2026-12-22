import Foundation

// domain/lyrics：schema v1 的 JSON 对象图校验分支。
// 在解码到模型前拦截非有限数、小数毫秒、越界时间及字段类型错误。

extension LyricSchemaValidator {

    /// 校验已解析的 JSON 对象图（用其他解码方式时的复用入口）。
    /// 数值必须以 NSNumber 到达；小数/非有限/越界在此拒绝，绝不取整或裁剪。
    public static func issues(inJSONObject root: [String: Any]) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        if let versionIssue = validateSchemaVersion(root["schemaVersion"]) {
            issues.append(versionIssue)
        }
        guard let rawLines = root["lines"] as? [[String: Any]] else {
            issues.append(.invalidStructure("缺少 lines 数组"))
            return issues
        }
        issues.append(contentsOf: validateJSONLines(rawLines))
        return issues
    }

    private static func validateSchemaVersion(_ value: Any?) -> LyricSchemaIssue? {
        guard let number = value as? NSNumber, !isBoolean(number) else {
            return .invalidStructure("缺少 schemaVersion 或类型不是数字")
        }
        guard let version = exactInt64(number) else {
            return .invalidStructure("schemaVersion 必须是整数")
        }
        guard version == Int64(LyricDocument.currentSchemaVersion) else {
            return .unsupportedSchemaVersion(found: Int(version))
        }
        return nil
    }

    private static func validateJSONLines(_ rawLines: [[String: Any]]) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        var seenIds = Set<UUID>()
        for (index, rawLine) in rawLines.enumerated() {
            let lineNumber = index + 1
            guard let idText = rawLine["id"] as? String, let id = UUID(uuidString: idText) else {
                issues.append(.invalidStructure("第 \(lineNumber) 行缺少合法的 id（UUID）"))
                continue
            }
            if seenIds.contains(id) {
                issues.append(.duplicateLineId(id))
            }
            seenIds.insert(id)
            issues.append(contentsOf: validateJSONLineFields(rawLine, lineId: id, lineNumber: lineNumber))
        }
        return issues
    }

    private static func validateJSONLineFields(
        _ rawLine: [String: Any],
        lineId: UUID,
        lineNumber: Int
    ) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        let startResult = parseOptionalMillis(
            rawLine["startMs"],
            fieldName: "startMs",
            lineId: lineId,
            lineNumber: lineNumber
        )
        if let issue = startResult.issue {
            issues.append(issue)
        }

        let endResult = parseOptionalMillis(
            rawLine["endMs"],
            fieldName: "endMs",
            lineId: lineId,
            lineNumber: lineNumber
        )
        if let issue = endResult.issue {
            issues.append(issue)
        } else if let endMs = endResult.value, startResult.issue == nil {
            issues.append(
                contentsOf: validateEndMsSemantics(
                    endMs: endMs,
                    startMs: startResult.value,
                    lineId: lineId,
                    lineNumber: lineNumber
                )
            )
        }

        issues.append(
            contentsOf: validateJSONWordSpans(
                rawLine: rawLine,
                startMs: startResult.value,
                startMsHadIssue: startResult.issue != nil,
                lineId: lineId,
                lineNumber: lineNumber
            )
        )
        issues.append(contentsOf: validateJSONVoiceAndParentFields(rawLine, lineNumber: lineNumber))
        return issues
    }

    private static func validateJSONWordSpans(
        rawLine: [String: Any],
        startMs: Int64?,
        startMsHadIssue: Bool,
        lineId: UUID,
        lineNumber: Int
    ) -> [LyricSchemaIssue] {
        let rawValue = rawLine["wordSpans"]
        if rawValue == nil || rawValue is NSNull {
            return []
        }
        guard let rawArray = rawValue as? [Any] else {
            return [.invalidStructure("第 \(lineNumber) 行 wordSpans 类型非法（应为数组或 null）")]
        }
        var issues: [LyricSchemaIssue] = []
        if !startMsHadIssue, startMs == nil {
            issues.append(.invalidStructure("第 \(lineNumber) 行未打轴（startMs 为空）却包含 wordSpans"))
        }
        guard !rawArray.isEmpty else {
            issues.append(.invalidStructure("第 \(lineNumber) 行 wordSpans 不能为空数组"))
            return issues
        }
        guard let lineText = rawLine["text"] as? String else {
            issues.append(.invalidStructure("第 \(lineNumber) 行包含 wordSpans 时缺少字符串类型 text 字段"))
            return issues
        }

        var parsedSpans: [LyricWordSpan] = []
        parsedSpans.reserveCapacity(rawArray.count)
        for (spanIndex, item) in rawArray.enumerated() {
            let ordinal = spanIndex + 1
            let result = parseJSONWordSpan(item, lineId: lineId, lineNumber: lineNumber, ordinal: ordinal)
            issues.append(contentsOf: result.issues)
            if let span = result.span {
                parsedSpans.append(span)
            }
        }

        if parsedSpans.count == rawArray.count {
            issues.append(
                contentsOf: validateWordSpansSemantics(
                    parsedSpans,
                    text: lineText,
                    lineId: lineId,
                    lineNumber: lineNumber
                )
            )
        }
        return issues
    }

    private static func parseJSONWordSpan(
        _ item: Any,
        lineId: UUID,
        lineNumber: Int,
        ordinal: Int
    ) -> (span: LyricWordSpan?, issues: [LyricSchemaIssue]) {
        guard let dict = item as? [String: Any] else {
            return (nil, [.invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 必须是 JSON 对象")])
        }
        var issues: [LyricSchemaIssue] = []
        let location = parseRequiredInt(dict["utf16Location"])
        if location == nil {
            issues.append(.invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 utf16Location 必须是整数"))
        }
        let length = parseRequiredInt(dict["utf16Length"])
        if length == nil {
            issues.append(.invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 utf16Length 必须是整数"))
        }
        let spanStart = parseRequiredMillis(
            dict["startMs"],
            fieldDescription: "第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 startMs",
            lineId: lineId
        )
        if let issue = spanStart.issue {
            issues.append(issue)
        }
        let spanEnd = parseRequiredMillis(
            dict["endMs"],
            fieldDescription: "第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 endMs",
            lineId: lineId
        )
        if let issue = spanEnd.issue {
            issues.append(issue)
        }
        guard issues.isEmpty,
              let loc = location,
              let len = length,
              let start = spanStart.value,
              let end = spanEnd.value else {
            return (nil, issues)
        }
        return (LyricWordSpan(utf16Location: loc, utf16Length: len, startMs: start, endMs: end), [])
    }

    private static func validateJSONVoiceAndParentFields(
        _ rawLine: [String: Any],
        lineNumber: Int
    ) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []

        if let rawAgent = rawLine["agentId"], !(rawAgent is NSNull) {
            if let agentText = rawAgent as? String {
                if agentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues.append(.invalidStructure("第 \(lineNumber) 行 agentId 不能为空字符串"))
                }
            } else {
                issues.append(.invalidStructure("第 \(lineNumber) 行 agentId 类型非法（应为字符串或 null）"))
            }
        }

        if let rawBackground = rawLine["isBackground"], !(rawBackground is NSNull) {
            if let number = rawBackground as? NSNumber, isBoolean(number) {
                // 合法 JSON 布尔
            } else {
                issues.append(.invalidStructure("第 \(lineNumber) 行 isBackground 类型非法（应为布尔值或 null）"))
            }
        }

        if let rawParent = rawLine["parentLineId"], !(rawParent is NSNull) {
            guard let parentText = rawParent as? String, UUID(uuidString: parentText) != nil else {
                issues.append(.invalidStructure("第 \(lineNumber) 行 parentLineId 必须是合法 UUID 字符串或 null"))
                return issues
            }
        }

        return issues
    }

    private static func parseOptionalMillis(
        _ value: Any?,
        fieldName: String,
        lineId: UUID,
        lineNumber: Int
    ) -> (value: Int64?, issue: LyricSchemaIssue?) {
        if value == nil || value is NSNull {
            return (nil, nil)
        }
        return parseRequiredMillis(
            value,
            fieldDescription: "第 \(lineNumber) 行 \(fieldName)",
            lineId: lineId
        )
    }

    private static func parseRequiredMillis(
        _ value: Any?,
        fieldDescription: String,
        lineId: UUID
    ) -> (value: Int64?, issue: LyricSchemaIssue?) {
        guard let number = value as? NSNumber, !isBoolean(number) else {
            return (nil, .invalidStructure("\(fieldDescription) 类型非法（应为整数毫秒或 null）"))
        }
        guard let finite = finiteDouble(number) else {
            return (nil, .nonFiniteTime(lineId: lineId))
        }
        if let intValue = exactInt64(number) {
            return (intValue, nil)
        }
        if finite != finite.rounded(.towardZero) {
            return (nil, .fractionalMilliseconds(lineId: lineId))
        }
        return (nil, .timeOutOfRange(lineId: lineId))
    }

    private static func parseRequiredInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBoolean(number),
              let int64Value = exactInt64(number) else {
            return nil
        }
        return Int(exactly: int64Value)
    }

    /// NSNumber 是否为 JSON 布尔（true/false 会桥接成 CFBoolean）。
    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// 非有限值返回 nil；否则返回 Double 值。
    private static func finiteDouble(_ number: NSNumber) -> Double? {
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }

    /// NSNumber 是否为可精确落入 Int64 的整数。
    private static func exactInt64(_ number: NSNumber) -> Int64? {
        switch String(cString: number.objCType) {
        case "c", "i", "s", "l", "q":
            return number.int64Value
        case "f", "d":
            return Int64(exactly: number.doubleValue)
        default:
            return nil
        }
    }
}
