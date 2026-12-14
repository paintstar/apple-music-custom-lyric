import Foundation
import ShinAppleKit
import ShinLyricsEngine

/// 歌词编辑器 Tap-to-Sync 打轴纯计算辅助（无 UI、播放系统或存储依赖）。
///
/// 统一遵循项目偏移公式：`生效时间 = 行时间 - sourceOffsetMs + userDelayMs`
/// （直接复用 `LyricsTimelineIndex` 的唯一定义点）。
public enum LyricsTapSyncCalculator {

    /// 反向换算：将当前权威播放位置转换为应写入 `line.startMs` 的存储时间。
    ///
    /// 公式：`max(0, playbackPositionMs - reactionCompensationMs + sourceOffsetMs - userDelayMs)`。
    /// - Parameters:
    ///   - playbackPositionMs: 当前权威播放进度（毫秒）。
    ///   - sourceOffsetMs: 文档源文件偏移（毫秒）。
    ///   - userDelayMs: 当前曲目用户延迟（毫秒，正值 = 延后显示）。
    ///   - reactionCompensationMs: 反应补偿（毫秒）；约定 `>= 0` 表示把打下的时间戳往前挪以抵消人手反应延迟，亦支持负值微调。
    public static func lineStartMs(
        playbackPositionMs: Int64,
        sourceOffsetMs: Int64,
        userDelayMs: Int64,
        reactionCompensationMs: Int64 = 0
    ) -> Int64 {
        let compensatedPlaybackMs = playbackPositionMs - reactionCompensationMs
        let rawLineStartMs = LyricsTimelineIndex.lyricsClockMs(
            playbackMs: compensatedPlaybackMs,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs
        )
        return max(0, rawLineStartMs)
    }

    /// 正向换算：从某行的 `startMs` 换算出应请求跳转（seek）的音频播放位置。
    ///
    /// 公式：`max(0, lineStartMs - sourceOffsetMs + userDelayMs)`。
    public static func playbackTargetMs(
        lineStartMs: Int64,
        sourceOffsetMs: Int64,
        userDelayMs: Int64
    ) -> Int64 {
        let effectiveMs = LyricsTimelineIndex.effectiveStartMs(
            lineStartMs: lineStartMs,
            sourceOffsetMs: sourceOffsetMs,
            userDelayMs: userDelayMs
        )
        return max(0, effectiveMs)
    }

    /// 返回当前行之后的下一条目标行 id；找不到当前行或已到末尾时返回 nil。
    public static func nextLineId(
        after currentLineId: UUID,
        in lines: [LyricLine],
        skipEmptyLines: Bool
    ) -> UUID? {
        guard let currentIndex = lines.firstIndex(where: { $0.id == currentLineId }) else {
            return nil
        }
        let nextStart = lines.index(after: currentIndex)
        guard nextStart < lines.endIndex else { return nil }
        for index in nextStart..<lines.endIndex {
            let candidate = lines[index]
            if !skipEmptyLines || !isEmptyLine(candidate) {
                return candidate.id
            }
        }
        return nil
    }

    /// 返回当前行之前的上一条目标行 id；找不到当前行或已在开头时返回 nil。
    public static func previousLineId(
        before currentLineId: UUID,
        in lines: [LyricLine],
        skipEmptyLines: Bool
    ) -> UUID? {
        guard let currentIndex = lines.firstIndex(where: { $0.id == currentLineId }),
              currentIndex > lines.startIndex else {
            return nil
        }
        for index in stride(from: currentIndex - 1, through: lines.startIndex, by: -1) {
            let candidate = lines[index]
            if !skipEmptyLines || !isEmptyLine(candidate) {
                return candidate.id
            }
        }
        return nil
    }

    /// 选择初始打轴光标位置：优先第一条未打轴的非空行（当 `skipEmptyLines` 为 true）；
    /// 若全部已打轴则返回第一条非空行或首行；空文档返回 nil。
    public static func initialTargetLineId(
        in lines: [LyricLine],
        skipEmptyLines: Bool
    ) -> UUID? {
        guard !lines.isEmpty else { return nil }
        let candidates = skipEmptyLines ? lines.filter { !isEmptyLine($0) } : lines
        if let firstUntimed = candidates.first(where: { $0.startMs == nil }) {
            return firstUntimed.id
        }
        if let firstCandidate = candidates.first {
            return firstCandidate.id
        }
        return lines.first?.id
    }

    /// 统计打轴进度（已打轴行数与总目标行数）。
    public static func syncProgress(
        in lines: [LyricLine],
        skipEmptyLines: Bool
    ) -> (synced: Int, total: Int) {
        let candidates = skipEmptyLines ? lines.filter { !isEmptyLine($0) } : lines
        let synced = candidates.filter { $0.startMs != nil }.count
        return (synced: synced, total: candidates.count)
    }

    private static func isEmptyLine(_ line: LyricLine) -> Bool {
        line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
