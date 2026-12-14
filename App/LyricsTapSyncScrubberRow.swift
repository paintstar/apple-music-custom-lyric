import SwiftUI
import ShinAppleKit
import ShinAppServices

/// 歌词编辑器「空格打轴模式」内嵌全宽播放进度条行。
/// 复用项目原生 `PlaybackScrubber`（拖动仅预览、松手发一次带快照校验的 seek、切歌自动取消拖动），
/// 让用户在打轴弹窗内直接拖动定位，无需退出编辑器操作主窗口进度条。
struct LyricsTapSyncScrubberRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: PlaybackSnapshot
    let positionMs: Int64?
    let durationMs: Int64?
    let canSeek: Bool
    let onPreview: (Int64?) -> Void
    let onSeek: (Int64, PlaybackSnapshot) -> Void

    var body: some View {
        let resolvedDuration = max(durationMs ?? 0, 1)
        let isEnabled = canSeek && (durationMs ?? 0) > 1
        PlaybackScrubber(
            snapshot: snapshot,
            positionMs: positionMs,
            durationMs: resolvedDuration,
            enabled: isEnabled,
            reduceMotion: reduceMotion,
            onPreview: onPreview,
            onSeek: onSeek
        )
        .frame(height: ThinPlaybackSliderSizing.hitHeight)
        .accessibilityLabel("打轴播放进度")
    }
}

/// 打轴栏当前播放时间与总时长读数胶囊（拖动进度条预览期间高亮显示预览时间）。
struct LyricsTapSyncClockBadge: View {
    let positionMs: Int64?
    let displayedMs: Int64?
    let durationMs: Int64?
    let isPlaying: Bool
    let isPreviewingScrub: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
            Text(formattedClock)
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(clockColor)
                .lineLimit(1)
                .frame(minWidth: 74, alignment: .leading)
            if let durationMs, durationMs > 0 {
                Text("/ \(PlayerBarView.formatDuration(durationMs))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .fixedSize()
        .help("当前权威播放进度（拖动下方进度条可快速跳转；未知时显示 --:--.---）")
    }

    private var statusDotColor: Color {
        guard positionMs != nil else { return .secondary.opacity(0.45) }
        return isPlaying ? .green : .orange
    }

    private var clockColor: Color {
        if isPreviewingScrub { return Color.accentColor }
        return displayedMs == nil ? .secondary : .primary
    }

    private var formattedClock: String {
        guard let displayedMs else { return "--:--.---" }
        return LyricTimeInputParser.displayString(from: displayedMs)
    }
}
