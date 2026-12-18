import SwiftUI
import ShinLyricsProvider

/// 歌词库单条候选行（含来源胶囊、无时间轴/疑似罗马音提醒、匹配置信度、时长对照与正文首句预览）。
struct OnlineLyricsCandidateRow: View {
    let item: RankedOnlineCandidate
    let localDurationMs: Int64?
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.candidate.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(item.candidate.title)
                    sourceBadge(item.candidate.source)
                    if item.candidate.hasSyncedLyrics == false {
                        capsuleBadge("无时间轴", tint: .secondary)
                            .help("该候选仅包含纯文本歌词，没有逐行时间轴")
                    }
                    if item.candidate.isSuspectedRomajiLyrics {
                        capsuleBadge("疑似罗马音", tint: .orange)
                            .help("歌词正文疑似为日语罗马音转写，请核对下方预览")
                    }
                    confidenceBadge(item.score.confidence)
                }
                HStack(spacing: 8) {
                    Text(item.candidate.artistLine.isEmpty ? "（无歌手信息）" : item.candidate.artistLine)
                    if let album = item.candidate.album {
                        Text("· \(album)")
                    }
                    if let text = durationLine {
                        Text("· \(text)")
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if let aliasLine = item.candidate.aliasLine {
                    Text(aliasLine)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let preview = item.candidate.lyricsPreview {
                    Text("预览：\(preview)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(item.candidate.lyricsPreviewTooltip ?? preview)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onSelect()
            onDoubleClick()
        }
        .onTapGesture { onSelect() }
    }

    private func sourceBadge(_ source: LyricsProviderSource) -> some View {
        let tint: Color = source == .netease ? .blue : .teal
        return capsuleBadge(source.displayName, tint: tint)
    }

    private func confidenceBadge(_ confidence: MatchConfidence) -> some View {
        capsuleBadge(confidence.displayName, tint: badgeColor(confidence))
    }

    private func capsuleBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
            .fixedSize()
            .layoutPriority(1)
    }

    private func badgeColor(_ confidence: MatchConfidence) -> Color {
        switch confidence {
        case .high: return .green
        case .medium: return .orange
        case .low: return .secondary
        }
    }

    /// 时长对照行：本地已知时长时显示差值，否则显示候选自身时长。
    private var durationLine: String? {
        guard let remote = item.candidate.durationMs else { return nil }
        if let local = localDurationMs {
            let delta = abs(local - remote)
            return "时长差 \(String(format: "%.1f", Double(delta) / 1000))s"
        }
        return "时长 \(String(format: "%.1f", Double(remote) / 1000))s"
    }
}
