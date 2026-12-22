import Foundation

// domain/lyrics：schema v1 校验。
// 供存储层与备份导入复用的入口。所有问题都直接拒绝：
// 校验是纯函数，绝不修改传入数据，调用方据结果决定是否入库，
// 任何失败都不允许触碰已有库数据。

/// schema 校验问题（拒绝理由）。
public enum LyricSchemaIssue: Error, Equatable, Sendable {
    /// schemaVersion 不是当前支持的版本（如未来版本）：拒绝导入，原库不变。
    case unsupportedSchemaVersion(found: Int)
    /// 重复 line.id：行身份必须唯一，翻译按 id 绑定，重复会错配。
    case duplicateLineId(UUID)
    /// 非有限时间（NaN/无穷大）：只能出现在 JSON 层，模型层 Int64 不可能。
    case nonFiniteTime(lineId: UUID)
    /// 小数毫秒：拒绝（不静默取整）。
    case fractionalMilliseconds(lineId: UUID)
    /// 时间超出 Int64 毫秒范围（或不允许的负毫秒时间）。
    case timeOutOfRange(lineId: UUID)
    /// 结构/类型非法，message 描述位置与原因。
    case invalidStructure(String)
}

/// schema v1 校验器。
public enum LyricSchemaValidator {

    /// 校验内存中的文档。返回空数组表示合法。
    /// 说明：startMs/endMs/wordSpans 时间为 Int64，模型层天然不可能出现小数/非有限时间，
    /// 因此这两类问题只在 JSON 备份入口（`issuesInBackupJSON`）检查。
    public static func issues(in document: LyricDocument) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        if document.schemaVersion != LyricDocument.currentSchemaVersion {
            issues.append(.unsupportedSchemaVersion(found: document.schemaVersion))
        }
        var seenIds = Set<UUID>()
        for (index, line) in document.lines.enumerated() {
            if seenIds.contains(line.id) {
                issues.append(.duplicateLineId(line.id))
            }
            seenIds.insert(line.id)
            issues.append(contentsOf: validateModelLine(line, index: index))
        }
        return issues
    }

    /// 校验 JSON 备份字节（备份导入入口）。
    ///
    /// 用 JSONSerialization 在解码到模型之前检查数值形状：
    /// 小数毫秒、非有限时间、越界时间在这里显式拒绝，避免解码层把小数
    /// 静默截断成整数毫秒。非 JSON 标准的非有限字面量（如 1e999）会在
    /// JSON 解析层被直接拒绝。未知键一律忽略（白名单解析），
    /// 未来版本由 schemaVersion 检查拒绝。
    public static func issuesInBackupJSON(_ data: Data) -> [LyricSchemaIssue] {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return [.invalidStructure("不是合法 JSON：\(error.localizedDescription)")]
        }
        guard let root = raw as? [String: Any] else {
            return [.invalidStructure("顶层必须是 JSON 对象")]
        }
        return issues(inJSONObject: root)
    }

    // MARK: - 模型层与共享语义校验

    private static func validateModelLine(_ line: LyricLine, index: Int) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        let lineNumber = index + 1

        if let endMs = line.endMs {
            issues.append(
                contentsOf: validateEndMsSemantics(
                    endMs: endMs,
                    startMs: line.startMs,
                    lineId: line.id,
                    lineNumber: lineNumber
                )
            )
        }

        if let spans = line.wordSpans {
            if line.startMs == nil {
                issues.append(.invalidStructure("第 \(lineNumber) 行未打轴（startMs 为空）却包含 wordSpans"))
            }
            issues.append(
                contentsOf: validateWordSpansSemantics(
                    spans,
                    text: line.text,
                    lineId: line.id,
                    lineNumber: lineNumber
                )
            )
        }

        if let agentId = line.agentId,
           agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.invalidStructure("第 \(lineNumber) 行 agentId 不能为空字符串"))
        }

        return issues
    }

    static func validateEndMsSemantics(
        endMs: Int64,
        startMs: Int64?,
        lineId: UUID,
        lineNumber: Int
    ) -> [LyricSchemaIssue] {
        var issues: [LyricSchemaIssue] = []
        if endMs < 0 {
            issues.append(.timeOutOfRange(lineId: lineId))
        }
        guard let startMs else {
            issues.append(.invalidStructure("第 \(lineNumber) 行未打轴（startMs 为空）却设置了 endMs"))
            return issues
        }
        if endMs < startMs {
            issues.append(.invalidStructure("第 \(lineNumber) 行 endMs（\(endMs)）早于 startMs（\(startMs)）"))
        }
        return issues
    }

    /// 共享逐字时间片语义校验：
    /// - 数组非空；
    /// - 单项 `startMs >= 0`、`endMs >= startMs`（允许相邻词延音时间微重叠，不强制 `prev.endMs <= curr.startMs`）；
    /// - `utf16Location >= 0`、`utf16Length > 0`、`utf16Location + utf16Length <= text.utf16.count`；
    /// - 起止边界不得落于 UTF-16 低代理项（`0xDC00...0xDFFF`）；
    /// - 相邻 span 按 UTF-16 区间严格非重叠递增（`prevEnd <= currStart`）。
    static func validateWordSpansSemantics(
        _ spans: [LyricWordSpan],
        text: String,
        lineId: UUID,
        lineNumber: Int
    ) -> [LyricSchemaIssue] {
        guard !spans.isEmpty else {
            return [.invalidStructure("第 \(lineNumber) 行 wordSpans 不能为空数组")]
        }
        var issues: [LyricSchemaIssue] = []
        let utf16Units = Array(text.utf16)
        var previousEndUTF16: Int?

        for (spanIndex, span) in spans.enumerated() {
            let ordinal = spanIndex + 1
            if span.startMs < 0 || span.endMs < 0 {
                issues.append(.timeOutOfRange(lineId: lineId))
            } else if span.endMs < span.startMs {
                issues.append(
                    .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 endMs 早于 startMs")
                )
            }

            let rangeIssues = validateSpanUTF16Range(
                span: span,
                utf16Units: utf16Units,
                previousEndUTF16: &previousEndUTF16,
                lineNumber: lineNumber,
                ordinal: ordinal
            )
            issues.append(contentsOf: rangeIssues)
        }
        return issues
    }

    private static func validateSpanUTF16Range(
        span: LyricWordSpan,
        utf16Units: [UInt16],
        previousEndUTF16: inout Int?,
        lineNumber: Int,
        ordinal: Int
    ) -> [LyricSchemaIssue] {
        guard span.utf16Location >= 0, span.utf16Length > 0 else {
            return [
                .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 UTF-16 偏移或长度非法")
            ]
        }
        let (endUTF16, overflow) = span.utf16Location.addingReportingOverflow(span.utf16Length)
        guard !overflow, endUTF16 <= utf16Units.count else {
            return [
                .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 UTF-16 区间超出正文长度")
            ]
        }

        var issues: [LyricSchemaIssue] = []
        if isLowSurrogate(utf16Units[span.utf16Location]) {
            issues.append(
                .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 起始边界落于 UTF-16 低代理项")
            )
        }
        if endUTF16 < utf16Units.count, isLowSurrogate(utf16Units[endUTF16]) {
            issues.append(
                .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 结束边界落于 UTF-16 低代理项")
            )
        }
        if let prevEnd = previousEndUTF16, span.utf16Location < prevEnd {
            issues.append(
                .invalidStructure("第 \(lineNumber) 行第 \(ordinal) 个 wordSpan 的 UTF-16 区间与前一项重叠或未递增")
            )
        }
        previousEndUTF16 = endUTF16
        return issues
    }

    private static func isLowSurrogate(_ unit: UInt16) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }
}
