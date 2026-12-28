import AppKit
import Foundation

/// 延迟按非空歌词块计，原文、注音和译文一起移动。
enum LyricsRowCascadeStyle {
    // 新句跟在旧句后面，下一行的间隔略长，越靠下间隔越短，避免长视口拖尾。
    private static let anchorDelay: TimeInterval = 0.020
    private static let firstInterval: TimeInterval = 0.034
    private static let maxTrailingRows = 5
    static let minimumVisibleOffset: CGFloat = 0.005
    static let minimumTriggerDistance: CGFloat = 6

    static func delay(forRank rank: Int) -> TimeInterval {
        guard rank >= 0 else { return 0 }
        let depth = Double(min(rank, maxTrailingRows))
        return anchorDelay + firstInterval * depth / (1 + 0.1 * max(0, depth - 1))
    }
}

/// 每行的位置与视口处于同一坐标系，绘制只补偿二者之差，不改变排版。
struct LyricsRowCascadeMotion: Sendable {
    private struct Entry: Sendable {
        let rowIndex: Int
        var motion: LyricsScrollMotion
    }

    private var entries: [Entry] = []
    var isIdle: Bool { entries.isEmpty }

    mutating func clear() {
        entries.removeAll()
    }

    mutating func trigger(
        from currentOffset: CGFloat,
        to destinationOffset: CGFloat,
        omega: Double,
        orderedRowIndices: [Int],
        anchorRowIndex: Int
    ) {
        let distance = abs(destinationOffset - currentOffset)
        guard distance >= LyricsRowCascadeStyle.minimumTriggerDistance || !isIdle else { return }
        let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.rowIndex, $0.motion) })
        let isForward = destinationOffset > currentOffset
        // 锚点也可能是一个没有正文的间奏槽，此时紧随其后的正文从第一档延迟开始。
        let anchor = isForward
            ? orderedRowIndices.firstIndex { $0 >= anchorRowIndex } ?? orderedRowIndices.count
            : orderedRowIndices.lastIndex { $0 <= anchorRowIndex } ?? -1
        let hasAnchor = orderedRowIndices.contains(anchorRowIndex)
        entries = orderedRowIndices.enumerated().map { index, rowIndex in
            let rank = isForward ? index - anchor : anchor - index
            let skipsBlank = rank >= 0 && !hasAnchor
            var motion = previous[rowIndex] ?? LyricsScrollMotion(position: currentOffset)
            motion.retarget(
                destinationOffset, from: motion.position, omega: omega, transfersFocus: false,
                delay: LyricsRowCascadeStyle.delay(forRank: skipsBlank ? rank + 1 : rank)
            )
            return Entry(rowIndex: rowIndex, motion: motion)
        }
    }

    mutating func advance(by delta: TimeInterval, baseScrollOffset: CGFloat) -> [Int: CGFloat] {
        guard !isIdle else { return [:] }
        var offsets: [Int: CGFloat] = [:]
        offsets.reserveCapacity(entries.count)
        var allSettled = true
        var previousOffset = -CGFloat.greatestFiniteMagnitude
        for index in entries.indices {
            entries[index].motion.advance(by: delta)
            let entry = entries[index]
            if !entry.motion.isSettled { allSettled = false }
            // 快速改目标或中途反向也不允许下方的行追过上方的行。
            let offset = max(previousOffset, baseScrollOffset - entry.motion.position)
            previousOffset = offset
            if abs(offset) >= LyricsRowCascadeStyle.minimumVisibleOffset {
                offsets[entry.rowIndex] = offset
            }
        }
        if allSettled {
            clear()
            return [:]
        }
        return offsets
    }
}

@MainActor
extension LyricsTextLayout {
    func cascadeRowIndices(
        around anchorLineId: UUID, in sweep: NSRect
    ) -> (anchorRowIndex: Int, orderedNonBlankRows: [Int])? {
        guard let anchorIndex = rowIndices[anchorLineId] else { return nil }
        let margin = manager.maxCascadeVerticalPadding() + LyricsFocusDepthStyle.maxEffectiveRadius
        let candidates = visibleRows(in: sweep.insetBy(dx: 0, dy: -margin))
        let ordered = candidates.indices.filter { !rows[$0].isBlank && rows[$0].fullBlockRange.length > 0 }
        return ordered.isEmpty ? nil : (anchorIndex, ordered)
    }

    /// 原生选区一律用排版坐标。其余命中、辅助功能与标记和绘制共用同一组可见行偏移。
    func presentationOrigin(for row: Row) -> NSPoint {
        var origin = textView.textContainerOrigin
        if !manager.rowCascadeOffsets.isEmpty, !textView.hasTextSelection,
           let item = manager.rowCascadeOffsets.first(where: { $0.characters.location == row.originalRange.location }) {
            origin.y += item.offsetY
        }
        return origin
    }

    /// 只移动返回的行副本，文档定位、时间轴与 TextKit 仍使用未变的原始坐标。
    func presentedRows(in rect: NSRect) -> [Row] {
        let origin = textView.textContainerOrigin
        let query = rect.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 0, dy: -manager.maxCascadeVerticalPadding())
        return visibleRows(in: query).compactMap { row in
            let offset = presentationOrigin(for: row)
            var presented = row
            presented.interactionFrame = row.interactionFrame.offsetBy(dx: offset.x, dy: offset.y)
            guard presented.interactionFrame.maxY >= rect.minY, presented.interactionFrame.minY <= rect.maxY else { return nil }
            presented.frame = row.frame.offsetBy(dx: offset.x, dy: offset.y)
            return presented
        }
    }

    /// 将按行索引组织的视觉错峰偏移转换为有序字符块偏移并交给 `LyricsFocusLayoutManager` 绘制。
    func applyRowCascadeOffsets(_ offsetsByRowIndex: [Int: CGFloat]) {
        guard !offsetsByRowIndex.isEmpty else {
            if !manager.rowCascadeOffsets.isEmpty {
                manager.rowCascadeOffsets = []
            }
            return
        }
        var resolved: [LyricsFocusLayoutManager.RowCascadeOffset] = []
        resolved.reserveCapacity(offsetsByRowIndex.count)
        for rowIndex in offsetsByRowIndex.keys.sorted() {
            guard rowIndex >= 0, rowIndex < rows.count,
                  let offsetY = offsetsByRowIndex[rowIndex],
                  abs(offsetY) >= LyricsRowCascadeStyle.minimumVisibleOffset else { continue }
            let range = rows[rowIndex].fullBlockRange
            guard range.length > 0 else { continue }
            resolved.append(.init(characters: range, offsetY: offsetY))
        }
        manager.rowCascadeOffsets = resolved
    }
}
