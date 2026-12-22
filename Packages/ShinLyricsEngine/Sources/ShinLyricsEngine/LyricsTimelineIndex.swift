import Foundation
import ShinAppleKit

// 纯时间轴索引与查询引擎：负责偏移换算、当前行/重叠行查询与逐字进度计算。
// 只回答「给定歌词文档和当前播放时间，应当显示什么」；
// 不认识 播放 SDK / SwiftUI / 系统事件 / 数据库 / 网络。
// SDK 报告的播放位置是权威时间，本引擎只做纯查询，不用计时器累加。

/// 歌词时间轴索引。对文档打轴行按有效起点（effectiveStartMs）构建有序时间组，
/// 构建一次、查询用二分查找。值类型，线程安全。
///
/// 偏移换算的唯一定义点在本类型（渲染/跳转/逐字进度/导出都复用）：
///
///     effectiveTimeMs = rawMs - document.sourceOffsetMs + userDelayMs
///
/// - `sourceOffsetMs` 只从文档读取，绝不二次应用，也绝不写回任何 `line.startMs`/`endMs`/`wordSpans`（零烘焙）。
/// - `userDelayMs` 由调用方传入（正数 = 歌词延后显示）；调整后用 `withUserDelayMs(_:)`
///   重建索引，文档模型与原始逐字时间片均保持不变。
/// - 等价查询坐标：`lyricsClockMs = playbackMs + sourceOffsetMs - userDelayMs`，
///   与上式互为逆运算（行生效当且仅当 `行原始 startMs <= lyricsClockMs`）。
public struct LyricsTimelineIndex: Equatable, Sendable {
    /// 文档内已打轴行的原始快照（保持文档来源顺序；未打轴行不进入引擎）。
    struct TimedEntry: Equatable, Sendable {
        let sourceOrder: Int
        let rawStartMs: Int64
        let rawEndMs: Int64?
        let id: UUID
        let text: String
        let wordSpans: [LyricWordSpan]?
        let agentId: String?
        let isBackground: Bool
    }

    /// 有序时间组：同 effectiveStartMs 的行同组；组内保持来源顺序。
    struct Group: Equatable, Sendable {
        let startMs: Int64
        /// 组内全部是空白行 → 清屏边界。
        let isClear: Bool
        let lines: [LyricsTimelineLine]
    }

    /// 显式 `endMs` 文档中参与并发活跃查询的非空可见行快照。
    struct VisibleSpan: Equatable, Sendable {
        let sourceOrder: Int
        let line: LyricsTimelineLine
        /// 生效结束边界（左闭右开）；nil 表示无显式终点且位于末组（延续至曲末/无限）。
        let activeEndMs: Int64?
    }

    /// 文档 sourceOffsetMs 的只读快照；文件 offset 与用户延迟分开保存。
    public let sourceOffsetMs: Int64
    /// 用户延迟（整数毫秒；正数 = 延后）。
    public let userDelayMs: Int64
    /// 索引中是否存在任意包含逐字时间片的打轴行。
    public let hasAnyWordSpans: Bool

    let entries: [TimedEntry]
    let entryIndexById: [UUID: Int]
    let hasExplicitEndMs: Bool
    let groups: [Group]
    let visibleSpans: [VisibleSpan]
    /// `visibleSpans[0...i]` 的前缀最大 `activeEndMs`；nil 表示前 `0...i` 至少有一条开放终点行（相当于 +∞）。
    let prefixMaxEndMs: [Int64?]
    let waitingIntervals: [LyricsWaitingInterval]

    /// 整份文档中符合展示时长的等待槽；已应用来源偏移与用户延迟，播放推进不改变它。
    public var indicatorIntervals: [LyricsWaitingInterval] { waitingIntervals.filter(\.shouldShowIndicator) }

    /// 按文档与当前用户延迟构建时间组索引。
    /// `startMs == nil` 的未打轴行永不参与高亮；纯文本/全部未打轴文档得到空索引。
    public init(document: LyricDocument, userDelayMs: Int64) {
        var timed: [TimedEntry] = []
        timed.reserveCapacity(document.lines.count)
        var indexById: [UUID: Int] = [:]
        indexById.reserveCapacity(document.lines.count)
        var anyWordSpans = false
        var anyExplicitEnd = false

        for line in document.lines {
            guard let start = line.startMs else { continue }
            let normalizedSpans: [LyricWordSpan]? = line.wordSpans.flatMap { $0.isEmpty ? nil : $0 }
            if normalizedSpans != nil {
                anyWordSpans = true
            }
            if line.endMs != nil {
                anyExplicitEnd = true
            }
            let order = timed.count
            timed.append(TimedEntry(
                sourceOrder: order,
                rawStartMs: start,
                rawEndMs: line.endMs,
                id: line.id,
                text: line.text,
                wordSpans: normalizedSpans,
                agentId: line.agentId,
                isBackground: line.isBackground == true
            ))
            indexById[line.id] = order
        }

        self.init(
            sourceOffsetMs: document.sourceOffsetMs,
            userDelayMs: userDelayMs,
            entries: timed,
            entryIndexById: indexById,
            hasAnyWordSpans: anyWordSpans,
            hasExplicitEndMs: anyExplicitEnd
        )
    }

    private init(
        sourceOffsetMs: Int64,
        userDelayMs: Int64,
        entries: [TimedEntry],
        entryIndexById: [UUID: Int],
        hasAnyWordSpans: Bool,
        hasExplicitEndMs: Bool
    ) {
        self.sourceOffsetMs = sourceOffsetMs
        self.userDelayMs = userDelayMs
        self.hasAnyWordSpans = hasAnyWordSpans
        self.entries = entries
        self.entryIndexById = entryIndexById
        self.hasExplicitEndMs = hasExplicitEndMs
        let built = Self.buildTimeline(
            entries: entries,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs,
            hasExplicitEndMs: hasExplicitEndMs
        )
        self.groups = built.groups
        self.visibleSpans = built.visibleSpans
        self.prefixMaxEndMs = built.prefixMaxEndMs
        self.waitingIntervals = Self.buildWaitingIntervals(groups: built.groups)
    }

    // MARK: - 偏移公式（唯一定义点）

    /// 偏移公式唯一定义点：`rawMs - sourceOffsetMs + userDelayMs`。
    /// 渲染、点击跳转、逐字进度、区间查询与导出必须共享此公式，不得各自实现方向不同的逻辑。
    public static func effectiveTimeMs(rawMs: Int64, sourceOffsetMs: Int64, userDelayMs: Int64) -> Int64 {
        rawMs - sourceOffsetMs + userDelayMs
    }

    /// 行起点偏移换算（转发至唯一定义点 `effectiveTimeMs`）。
    public static func effectiveStartMs(lineStartMs: Int64, sourceOffsetMs: Int64, userDelayMs: Int64) -> Int64 {
        effectiveTimeMs(rawMs: lineStartMs, sourceOffsetMs: sourceOffsetMs, userDelayMs: userDelayMs)
    }

    /// 等价查询坐标：`playbackMs + sourceOffsetMs - userDelayMs`。
    /// 与 `effectiveTimeMs` 互为逆运算：某行生效当且仅当
    /// `行原始 startMs <= lyricsClockMs`（区间规则同左闭右开）。
    public static func lyricsClockMs(playbackMs: Int64, sourceOffsetMs: Int64, userDelayMs: Int64) -> Int64 {
        playbackMs + sourceOffsetMs - userDelayMs
    }

    // MARK: - 索引信息与单行/逐字辅助查询

    /// 没有任何打轴行（纯文本/空文档）时为 true；此时任何查询都返回无当前行。
    public var isEmpty: Bool { groups.isEmpty }
    /// 有序时间组数量（同一有效起点算一组）。
    public var groupCount: Int { groups.count }
    /// 参与高亮的打轴行数量（未打轴行不计入）。
    public var timedLineCount: Int { entries.count }

    /// 用新的用户延迟重建索引；原始行/词时间片零烘焙，公式只应用一次，不产生累计偏移。
    public func withUserDelayMs(_ newDelayMs: Int64) -> LyricsTimelineIndex {
        LyricsTimelineIndex(
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: newDelayMs,
            entries: entries,
            entryIndexById: entryIndexById,
            hasAnyWordSpans: hasAnyWordSpans,
            hasExplicitEndMs: hasExplicitEndMs
        )
    }

    /// 某行未裁剪的有效起点；未知 id 或未打轴行返回 nil。
    public func effectiveStartMs(forLineId id: UUID) -> Int64? {
        guard let index = entryIndexById[id] else { return nil }
        return Self.effectiveTimeMs(
            rawMs: entries[index].rawStartMs,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs
        )
    }

    /// 某行未裁剪的显式有效终点；未知 id、未打轴行或无显式 `endMs` 时返回 nil。
    public func effectiveEndMs(forLineId id: UUID) -> Int64? {
        guard let index = entryIndexById[id], let rawEnd = entries[index].rawEndMs else { return nil }
        return Self.effectiveTimeMs(
            rawMs: rawEnd,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs
        )
    }

    /// 某行是否包含逐字时间片；未知 id 或未打轴行返回 false。
    public func hasWordSpans(forLineId id: UUID) -> Bool {
        guard let index = entryIndexById[id] else { return false }
        return entries[index].wordSpans != nil
    }

    /// 计算某行各逐字时间片在 `playbackMs` 时刻的归一化进度（纯查询，零烘焙）。
    /// 行不存在、无逐字时间片、`playbackMs` 为 nil 或负数一律返回 nil。
    public func wordProgresses(forLineId id: UUID, playbackMs: Int64?) -> [LyricsWordProgress]? {
        guard let playbackMs, playbackMs >= 0,
              let index = entryIndexById[id],
              let spans = entries[index].wordSpans
        else {
            return nil
        }

        let clockMs = Self.lyricsClockMs(
            playbackMs: playbackMs,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs
        )

        return spans.map { span in
            let progress: Double
            if span.endMs <= span.startMs {
                progress = clockMs >= span.startMs ? 1.0 : 0.0
            } else if clockMs <= span.startMs {
                progress = 0.0
            } else if clockMs >= span.endMs {
                progress = 1.0
            } else {
                let elapsed = Double(clockMs - span.startMs)
                let duration = Double(span.endMs - span.startMs)
                progress = min(max(elapsed / duration, 0.0), 1.0)
            }

            return LyricsWordProgress(
                utf16Location: span.utf16Location,
                utf16Length: span.utf16Length,
                effectiveStartMs: Self.effectiveTimeMs(
                    rawMs: span.startMs,
                    sourceOffsetMs: sourceOffsetMs,
                    userDelayMs: userDelayMs
                ),
                effectiveEndMs: Self.effectiveTimeMs(
                    rawMs: span.endMs,
                    sourceOffsetMs: sourceOffsetMs,
                    userDelayMs: userDelayMs
                ),
                progress: progress
            )
        }
    }

    // MARK: - 跳转与单句/AB 区间查询

    /// 点击歌词行 → 应请求的播放位置 = 该行 effectiveStartMs；
    /// 返回前按 `[0, durationMs]`（duration 已知时）裁剪，负值裁到 0。
    /// 纯查询函数：只计算目标位置，调用方再交给播放器 seek。
    /// 未知 id 或未打轴行返回 nil。
    public func seekPositionMs(forLineId id: UUID, durationMs: Int64?) -> Int64? {
        guard let effective = effectiveStartMs(forLineId: id) else { return nil }
        let nonNegative = max(effective, 0)
        guard let durationMs else { return nonNegative }
        return min(nonNegative, durationMs)
    }

    /// 查询从 `startLineId` 到 `endLineId`（含单句或同组起止）的生效播放区间 `[startMs, endMs)`。
    ///
    /// - 起始点按 `seekPositionMs(forLineId:durationMs:)` 计算（含偏移换算与 `[0, durationMs]` 裁剪）。
    /// - 若所选范围的结束组包含显式 `effectiveEndMs`，优先取所选范围内所有组的最大有效 `effectiveEndMs`
    ///   （`durationMs` 已知时取 `min(rawEnd, durationMs)`）；若退化 `<= startMs` 则回退旧的下一组起点/`durationMs` 规则。
    /// - 若结束组无显式 `effectiveEndMs`，沿用旧规则（下一组起点或 `durationMs`；`durationMs == nil` 且在末组返回 nil），
    ///   同时确保不被所选范围内更长显式 `effectiveEndMs` 提前截断。
    /// - 任一行不存在、未打轴、起止顺序倒置（`startEffective > endEffective`）或无合法正区间（`endMs <= startMs`）返回 nil。
    public func playbackSegment(
        fromLineId startLineId: UUID,
        toLineId endLineId: UUID,
        durationMs: Int64?
    ) -> LyricsPlaybackSegment? {
        if let durationMs, durationMs <= 0 {
            return nil
        }
        guard let startEffective = effectiveStartMs(forLineId: startLineId),
              let endEffective = effectiveStartMs(forLineId: endLineId),
              startEffective <= endEffective,
              let startMs = seekPositionMs(forLineId: startLineId, durationMs: durationMs),
              let startGroupIndex = groupIndex(atOrBefore: startEffective),
              groups[startGroupIndex].startMs == startEffective,
              let endGroupIndex = groupIndex(atOrBefore: endEffective),
              groups[endGroupIndex].startMs == endEffective
        else {
            return nil
        }

        let maxExplicitEndMs = maxExplicitEndMsInGroups(startGroupIndex...endGroupIndex)
        let endGroupHasExplicitEnd = groups[endGroupIndex].lines.contains { $0.effectiveEndMs != nil }

        if endGroupHasExplicitEnd, let explicitEnd = maxExplicitEndMs {
            let cappedExplicitEnd = durationMs.map { min(explicitEnd, $0) } ?? explicitEnd
            if cappedExplicitEnd > startMs {
                return LyricsPlaybackSegment(startMs: startMs, endMs: cappedExplicitEnd)
            }
        }

        let fallbackRawEndMs: Int64
        if endGroupIndex + 1 < groups.count {
            fallbackRawEndMs = groups[endGroupIndex + 1].startMs
        } else if let durationMs {
            fallbackRawEndMs = durationMs
        } else {
            return nil
        }

        let rawEndMs: Int64
        if !endGroupHasExplicitEnd, let explicitEnd = maxExplicitEndMs {
            rawEndMs = max(fallbackRawEndMs, explicitEnd)
        } else {
            rawEndMs = fallbackRawEndMs
        }

        let endMs = durationMs.map { min(rawEndMs, $0) } ?? rawEndMs
        guard endMs > startMs else { return nil }
        return LyricsPlaybackSegment(startMs: startMs, endMs: endMs)
    }

    private func maxExplicitEndMsInGroups(_ range: ClosedRange<Int>) -> Int64? {
        var maxEnd: Int64?
        for groupIdx in range {
            for line in groups[groupIdx].lines {
                guard let endMs = line.effectiveEndMs else { continue }
                maxEnd = maxEnd.map { max($0, endMs) } ?? endMs
            }
        }
        return maxEnd
    }
}
