import Foundation
import ShinAppleKit

// MARK: - 歌词编辑服务：Tap-to-Sync 毫秒级直接打轴

extension LyricsEditingService {

    /// 直接以整数毫秒设置行起始时间（供空格打轴 / Tap-to-Sync 使用）。
    /// - Parameters:
    ///   - lineId: 目标行稳定 id（按 id 定位，绝不用数组下标）。
    ///   - startMs: 起始时间（毫秒）；传 `nil` 清除为未打轴；负值抛 `.invalidTimeInput(..., reason: .negativeNotAllowed)`。
    ///   - coalesce: 是否合并连续对同一行的时间修改；默认 `false`（每次空格打轴产生独立撤销记录，按一次撤销精准退回上一句）。
    /// - Returns: 更新后的编辑器快照；若目标行原 `startMs == startMs`，按 `mutate` 语义保持 no-op 不产生多余撤销点。
    @discardableResult
    public func setLineStartMs(
        lineId: UUID,
        startMs: Int64?,
        coalesce: Bool = false
    ) async throws -> LyricsEditingSnapshot {
        if let startMs, startMs < 0 {
            throw LyricsEditingError.invalidTimeInput(
                lineId: lineId,
                rawInput: "\(startMs)ms",
                reason: .negativeNotAllowed
            )
        }
        let coalesceKey = coalesce ? "time:\(lineId.uuidString)" : nil
        return try await mutate(coalesceKey: coalesceKey) { document in
            guard let index = Self.lineIndex(of: lineId, in: document) else {
                throw LyricsEditingError.lineNotFound(lineId: lineId)
            }
            Self.applyStartMs(startMs, to: &document.lines[index])
        }
    }

    /// 按起始时间变更规则同步维护 `startMs`、`endMs` 与 `wordSpans`：
    /// - `newStartMs == nil`：同步清零 `endMs = nil`、`wordSpans = nil`；
    /// - `oldStartMs != nil && newStartMs != nil`：按 `delta = newStartMs - oldStartMs` 对 `endMs`
    ///   与全部 `wordSpans` 做溢出检查刚性平移；若全部无溢出且 `>= 0`（且 `endMs >= newStartMs`）
    ///   则保留平移结果，否则安全清零降级为行级；
    /// - `oldStartMs == nil && newStartMs != nil`：保持 `endMs = nil`、`wordSpans = nil`。
    static func applyStartMs(_ newStartMs: Int64?, to line: inout LyricLine) {
        let oldStartMs = line.startMs
        line.startMs = newStartMs
        guard let newStartMs, let oldStartMs else {
            line.endMs = nil
            line.wordSpans = nil
            return
        }
        guard oldStartMs != newStartMs else { return }
        let (delta, deltaOverflow) = newStartMs.subtractingReportingOverflow(oldStartMs)
        guard !deltaOverflow,
              let shiftedEnd = shiftedEndMs(line.endMs, by: delta, minimum: newStartMs),
              let shiftedSpans = shiftedWordSpans(line.wordSpans, by: delta) else {
            line.endMs = nil
            line.wordSpans = nil
            return
        }
        line.endMs = shiftedEnd
        line.wordSpans = shiftedSpans
    }

    private static func shiftedEndMs(_ endMs: Int64?, by delta: Int64, minimum: Int64) -> Int64?? {
        guard let endMs else { return .some(nil) }
        let (shifted, overflow) = endMs.addingReportingOverflow(delta)
        guard !overflow, shifted >= 0, shifted >= minimum else { return nil }
        return .some(shifted)
    }

    private static func shiftedWordSpans(_ spans: [LyricWordSpan]?, by delta: Int64) -> [LyricWordSpan]?? {
        guard let spans else { return .some(nil) }
        var shifted: [LyricWordSpan] = []
        shifted.reserveCapacity(spans.count)
        for span in spans {
            let (newStart, startOverflow) = span.startMs.addingReportingOverflow(delta)
            let (newEnd, endOverflow) = span.endMs.addingReportingOverflow(delta)
            guard !startOverflow, !endOverflow, newStart >= 0, newEnd >= newStart else {
                return nil
            }
            shifted.append(LyricWordSpan(
                utf16Location: span.utf16Location,
                utf16Length: span.utf16Length,
                startMs: newStart,
                endMs: newEnd
            ))
        }
        return .some(shifted)
    }
}
