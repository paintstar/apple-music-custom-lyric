import Foundation

// 备份 JSON 结构化预检（v4 逐字时间片、声部与标量类型检查）。
// 从 BackupWalk.swift 拆出，与 BackupWalk+Study.swift 保持一致的模块拆分，
// 避免主遍历文件逼近 SwiftLint 长度上限。

extension BackupWalk.Walker {

    /// v4 行级逐字与多声部/背景和声字段预检。
    func walkLineRichKey(key: String, value: Any, path: String, depth: Int) throws {
        switch key {
        case "wordSpans":
            try walkWordSpans(value, path: path, depth: depth)
        case "agentId":
            try requireStringOrNil(value, path: path, expected: "字符串或 null")
        case "isBackground":
            try requireBoolOrNil(value, path: path)
        case "parentLineId":
            try requireUUIDOrNil(value, path: path)
        default:
            break
        }
    }

    /// 校验单行 `wordSpans`（单行上限 + 全库累计上限 + 逐元素结构遍历）。
    func walkWordSpans(_ value: Any, path: String, depth: Int) throws {
        if value is NSNull { return }
        guard let array = value as? [Any] else {
            throw BackupRejection.wrongType(path: path, expected: "数组")
        }
        guard array.count <= limits.maxWordSpansPerLine else {
            throw BackupRejection.oversizedArray(
                path: path, count: array.count, limit: limits.maxWordSpansPerLine
            )
        }
        let (updatedTotal, overflow) = totalWordSpans.addingReportingOverflow(array.count)
        guard !overflow, updatedTotal <= limits.maxTotalWordSpans else {
            throw BackupRejection.oversizedArray(
                path: path,
                count: overflow ? Int.max : updatedTotal,
                limit: limits.maxTotalWordSpans
            )
        }
        totalWordSpans = updatedTotal
        for (index, element) in array.enumerated() {
            guard let dict = element as? [String: Any] else {
                throw BackupRejection.wrongType(path: "\(path)[\(index)]", expected: "对象")
            }
            try walkObject(dict, path: "\(path)[\(index)]", level: .wordSpan, depth: depth + 1)
        }
    }

    func walkWordSpanKey(key: String, value: Any, path: String) throws {
        switch key {
        case "utf16Location", "utf16Length":
            _ = try requireInt(value, path: path, expected: "整数")
        case "startMs", "endMs":
            // 数值语义（小数/越界/负值/endMs < startMs）由 LyricSchemaValidator 校验。
            try requireNumber(value, path: path, expected: "整数毫秒")
        default:
            break
        }
    }

    func requireInt(_ value: Any, path: String, expected: String) throws -> Int {
        guard let number = value as? NSNumber, !isBoolean(number), let int = exactInt(number) else {
            throw BackupRejection.wrongType(path: path, expected: expected)
        }
        return int
    }

    func requireIntOrNil(_ value: Any, path: String, expected: String) throws {
        if value is NSNull { return }
        _ = try requireInt(value, path: path, expected: expected)
    }

    func requireNumber(_ value: Any, path: String, expected: String) throws {
        guard let number = value as? NSNumber, !isBoolean(number) else {
            throw BackupRejection.wrongType(path: path, expected: expected)
        }
    }

    func requireNumberOrNil(_ value: Any, path: String, expected: String) throws {
        if value is NSNull { return }
        try requireNumber(value, path: path, expected: expected)
    }

    func requireBool(_ value: Any, path: String) throws {
        guard let number = value as? NSNumber, isBoolean(number) else {
            throw BackupRejection.wrongType(path: path, expected: "布尔")
        }
    }

    func requireBoolOrNil(_ value: Any, path: String) throws {
        if value is NSNull { return }
        guard let number = value as? NSNumber, isBoolean(number) else {
            throw BackupRejection.wrongType(path: path, expected: "布尔或 null")
        }
    }

    func requireString(_ value: Any, path: String, expected: String) throws {
        guard value is String else {
            throw BackupRejection.wrongType(path: path, expected: expected)
        }
    }

    func requireStringOrNil(_ value: Any, path: String, expected: String) throws {
        if value is NSNull { return }
        try requireString(value, path: path, expected: expected)
    }

    func requireUUID(_ value: Any, path: String) throws {
        guard let text = value as? String, UUID(uuidString: text) != nil else {
            throw BackupRejection.invalidUUID(
                path: path, value: (value as? String) ?? String(describing: value)
            )
        }
    }

    func requireUUIDOrNil(_ value: Any, path: String) throws {
        if value is NSNull { return }
        try requireUUID(value, path: path)
    }

    private func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private func exactInt(_ number: NSNumber) -> Int? {
        switch String(cString: number.objCType) {
        case "c", "i", "s", "l", "q":
            return number.intValue
        case "f", "d":
            return Int(exactly: number.doubleValue)
        default:
            return nil
        }
    }
}
