import SwiftUI
import ShinLyricsProvider

/// 歌词库单条候选行（含来源/逐字胶囊、打轴完整度/无歌词/疑似罗马音提醒、匹配置信度与时长对照）。
struct OnlineLyricsCandidateRow: View {
    let item: RankedOnlineCandidate
    let localDurationMs: Int64?
    let isExactNeteaseMatch: Bool
    let quality: CandidateTimingQuality?
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    init(
        item: RankedOnlineCandidate,
        localDurationMs: Int64?,
        isExactNeteaseMatch: Bool = false,
        quality: CandidateTimingQuality? = nil,
        isSelected: Bool,
        onSelect: @escaping () -> Void,
        onDoubleClick: @escaping () -> Void
    ) {
        self.item = item
        self.localDurationMs = localDurationMs
        self.isExactNeteaseMatch = isExactNeteaseMatch
        self.quality = quality
        self.isSelected = isSelected
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
    }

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
                    if item.candidate.source == .amllTtmlDb {
                        if quality?.hasNoLyrics == true {
                            sourceBadge(.amllTtmlDb)
                            capsuleBadge("无歌词", tint: .secondary)
                                .help("该来源未收录这首歌的歌词")
                        } else {
                            capsuleBadge("逐字", tint: .purple)
                                .help("来自 AMLL 逐字库索引，点击获取后将预览正文并校验逐字完整度")
                            timingAndRomajiBadges(isWordSynced: true)
                        }
                    } else {
                        sourceBadge(item.candidate.source)
                        if quality?.hasNoLyrics == true {
                            capsuleBadge("无歌词", tint: .secondary)
                                .help("该来源未收录这首歌的歌词")
                        } else {
                            let isWordSynced = item.candidate.hasWordSyncedLyrics == true
                                || quality?.hasWordSyncedLyrics == true
                            if isWordSynced {
                                capsuleBadge("逐字", tint: .purple)
                                    .help("该候选提供逐字时间轴歌词")
                            }
                            timingAndRomajiBadges(isWordSynced: isWordSynced)
                        }
                    }
                    confidenceBadge(displayedConfidence)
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

    /// 手动列表置信度展示：保持 `LyricsMatchScore.isAutoHighEligible == false` 自动获取隔离边界，
    /// 仅在手动 UI 中为精确命中的 AMLL 候选展示绿色「高度匹配」。
    private var displayedConfidence: MatchConfidence {
        if item.candidate.source == .amllTtmlDb, !item.score.isSuspectedRomajiLyrics {
            let titleStrongMatch = item.score.titleExact || item.score.titleTransliterationMatch
            let artistStrongMatch = item.score.artistExact || item.score.artistTransliterationMatch
            if isExactNeteaseMatch || (titleStrongMatch && artistStrongMatch) {
                return .high
            }
        }
        return item.score.confidence
    }

    @ViewBuilder
    private func timingAndRomajiBadges(isWordSynced: Bool) -> some View {
        if let quality {
            if quality.timedLineCount > 0 && quality.untimedLineCount == 0 {
                if !isWordSynced {
                    capsuleBadge("已打轴", tint: .teal)
                        .help("全部 \(quality.timedLineCount) 行均已打轴")
                }
            } else if quality.timedLineCount > 0 && quality.untimedLineCount > 0 {
                capsuleBadge("\(quality.untimedLineCount) 行未打轴", tint: .orange)
                    .help("已打轴 \(quality.timedLineCount) 行，另有 \(quality.untimedLineCount) 行未打轴")
            } else if quality.timedLineCount == 0 && !quality.hasNoLyrics {
                capsuleBadge("无时间轴", tint: .secondary)
                    .help("该候选仅包含纯文本歌词，没有逐行时间轴")
            }
        } else if item.candidate.hasSyncedLyrics == false {
            capsuleBadge("无时间轴", tint: .secondary)
                .help("该候选仅包含纯文本歌词，没有逐行时间轴")
        }
        if quality?.isSuspectedRomajiLyrics == true || item.candidate.isSuspectedRomajiLyrics {
            capsuleBadge("疑似罗马音", tint: .orange)
                .help("歌词正文疑似为日语罗马音转写，点击获取后可在导入预览页核对正文")
        }
    }

    private func sourceBadge(_ source: LyricsProviderSource) -> some View {
        let tint: Color
        switch source {
        case .netease: tint = .blue
        case .lrclib: tint = .teal
        case .amllTtmlDb: tint = .purple
        }
        return capsuleBadge(source.displayName, tint: tint)
    }

    @ViewBuilder
    private func confidenceBadge(_ confidence: MatchConfidence) -> some View {
        if item.candidate.source == .amllTtmlDb, isExactNeteaseMatch, confidence == .high {
            capsuleBadge(confidence.displayName, tint: badgeColor(confidence))
                .help("该候选与当前歌曲本地记录的网易云曲目 ID 精确匹配")
        } else {
            capsuleBadge(confidence.displayName, tint: badgeColor(confidence))
        }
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
