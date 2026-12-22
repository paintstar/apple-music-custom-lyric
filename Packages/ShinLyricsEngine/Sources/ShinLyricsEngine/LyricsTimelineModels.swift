import Foundation

// 纯时间轴查询结果类型（当前行规则）。
// 结果只携带行的稳定 id（UUID），绝不把数组下标当身份。

/// 查询结果中的一行可见歌词。来自命中的时间组或活跃重叠区间，按文档来源顺序排列。
public struct LyricsTimelineLine: Equatable, Sendable {
    /// 对应 LyricLine.id（稳定 UUID）。
    public let id: UUID
    public let text: String
    /// 已按偏移公式换算的有效起点（整数毫秒，可能为负）。
    public let effectiveStartMs: Int64
    /// 已按偏移公式换算的显式有效终点（整数毫秒，可能为负）；无显式终点时为 nil。
    public let effectiveEndMs: Int64?
    /// 原始声部标识（如 TTML `ttm:agent` 的 `"v1"` / `"v2"`）；普通单人行为 nil。
    public let agentId: String?
    /// 是否为背景和声行；普通主唱行为 false。
    public let isBackground: Bool

    public init(
        id: UUID,
        text: String,
        effectiveStartMs: Int64,
        effectiveEndMs: Int64? = nil,
        agentId: String? = nil,
        isBackground: Bool = false
    ) {
        self.id = id
        self.text = text
        self.effectiveStartMs = effectiveStartMs
        self.effectiveEndMs = effectiveEndMs
        self.agentId = agentId
        self.isBackground = isBackground
    }
}

extension LyricsTimelineLine {
    /// 空白文本（空或仅空白字符）视为清屏行。
    var isBlank: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 单个逐字/逐音节时间片在当前播放位置下的进度快照。
public struct LyricsWordProgress: Equatable, Sendable {
    /// 相对 `LyricLine.text` 的 UTF-16 起始偏移。
    public let utf16Location: Int
    /// 相对 `LyricLine.text` 的 UTF-16 长度。
    public let utf16Length: Int
    /// 已按偏移公式换算的有效词起点（整数毫秒）。
    public let effectiveStartMs: Int64
    /// 已按偏移公式换算的有效词终点（整数毫秒）。
    public let effectiveEndMs: Int64
    /// 归一化扫词进度，严格夹紧在 `0.0...1.0`。
    public let progress: Double

    public init(
        utf16Location: Int,
        utf16Length: Int,
        effectiveStartMs: Int64,
        effectiveEndMs: Int64,
        progress: Double
    ) {
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
        self.effectiveStartMs = effectiveStartMs
        self.effectiveEndMs = effectiveEndMs
        if progress.isNaN {
            self.progress = 0.0
        } else {
            self.progress = min(max(progress, 0.0), 1.0)
        }
    }

    public var isCompleted: Bool { progress >= 1.0 }
    public var isActive: Bool { progress > 0.0 && progress < 1.0 }
}

/// 清屏边界：命中「全部行文本为空白的定时时间组」或显式 `endMs` 产生的长间隙/尾奏。
/// 此时没有可见行，但该区间仍被消耗——
/// 这与「首组之前/未知时间」的无当前行语义不同，调用方可区分处理。
public struct LyricsTimelineClearBoundary: Equatable, Sendable {
    /// 清屏生效起点（整数毫秒，应用偏移后可能为负）。
    public let startMs: Int64
    /// 构成该清屏边界的空白行稳定 id（通常一行；同时间戳多空行时多行；显式 endMs 清屏为空数组）。
    public let lineIds: [UUID]

    public init(startMs: Int64, lineIds: [UUID]) {
        self.startMs = startMs
        self.lineIds = lineIds
    }
}

/// 可确定下一句起点的等待区间。只来自前奏、明确 LRC 定时空白或显式 `endMs` 段间空白，不推测未声明的句尾。
/// 起止均为应用来源 offset 和用户延迟后的播放坐标，区间左闭右开。
public struct LyricsWaitingInterval: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case prelude
        case interlude
    }

    /// 展示启发式：不足三秒的明确等待仍保留清屏边界，只省略圆点提示。
    public static let minimumIndicatorDurationMs: Int64 = 3_000
    public let startMs: Int64
    public let endMs: Int64
    /// 下一组中第一条非空歌词的稳定 id。
    public let nextLineId: UUID
    /// 连续空白段首行；无空白行锚定（前奏或显式 `endMs` 间奏）时为 nil，由视图在下一句前展示等待位。
    public let anchorLineId: UUID?
    /// 等待区间语义类型（前奏或间奏），不再由 `anchorLineId == nil` 间接推断。
    public let kind: Kind

    public init(
        startMs: Int64,
        endMs: Int64,
        nextLineId: UUID,
        anchorLineId: UUID?,
        kind: Kind? = nil
    ) {
        self.startMs = startMs
        self.endMs = endMs
        self.nextLineId = nextLineId
        self.anchorLineId = anchorLineId
        self.kind = kind ?? (anchorLineId == nil ? .prelude : .interlude)
    }

    public var shouldShowIndicator: Bool {
        let duration = endMs.subtractingReportingOverflow(startMs)
        return !duration.overflow && duration.partialValue >= Self.minimumIndicatorDurationMs
    }
}

/// 单句或 AB 句段在当前偏移下的生效播放区间 `[startMs, endMs)`（整数毫秒）。
public struct LyricsPlaybackSegment: Equatable, Sendable {
    public let startMs: Int64
    public let endMs: Int64

    public init(startMs: Int64, endMs: Int64) {
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// 时间轴查询结果。三种情形互斥，用于区分「清屏边界」与「无歌词/未知时间」。
public enum LyricsTimelineQueryResult: Equatable, Sendable {
    /// 无当前行：首组之前、文档无可打轴行、playbackMs 为 nil 或负数、
    /// 或 duration 已知且 playbackMs 已到达/越过结束边界。不猜测、不虚构。
    case noCurrentLine
    /// 命中定时空白清屏组：无可见行，但区间被该组消耗（下一组开始前保持清屏）。
    case cleared(boundary: LyricsTimelineClearBoundary)
    /// 命中可见行组：同时间戳多行一起返回，按文档来源顺序。
    case current(lines: [LyricsTimelineLine])
}

/// 主歌词面板前瞻滚动呈现结果（纯查询输出，不改动 `query` / `waitingInterval` 权威语义）。
public struct LyricsScrollPresentation: Equatable, Sendable {
    public let query: LyricsTimelineQueryResult
    public let waitingInterval: LyricsWaitingInterval?
    public let scrollAnchorLineId: UUID?
    public let prefersWaitingSlot: Bool
    public let nextTransitionMs: Int64?
    public let upcomingActiveStartMs: Int64?

    public init(
        query: LyricsTimelineQueryResult,
        waitingInterval: LyricsWaitingInterval?,
        scrollAnchorLineId: UUID?,
        prefersWaitingSlot: Bool,
        nextTransitionMs: Int64?,
        upcomingActiveStartMs: Int64?
    ) {
        self.query = query
        self.waitingInterval = waitingInterval
        self.scrollAnchorLineId = scrollAnchorLineId
        self.prefersWaitingSlot = prefersWaitingSlot
        self.nextTransitionMs = nextTransitionMs
        self.upcomingActiveStartMs = upcomingActiveStartMs
    }
}
