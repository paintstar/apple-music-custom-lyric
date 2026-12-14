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
            document.lines[index].startMs = startMs
        }
    }
}
