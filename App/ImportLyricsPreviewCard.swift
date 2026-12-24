import SwiftUI
import ShinAppServices

/// 导入预览页歌词正文预览卡（全格式可见，支持缺少逐字一键筛选与前 10 句折叠/展开）。
struct ImportLyricsPreviewCard: View {
    let preview: ImportPreview

    @State private var onlyMissingWordTimings = false
    @State private var isExpanded = false

    private static let collapsedLineLimit = 10

    private var isWordTimingContext: Bool {
        preview.wordTimedLineCount > 0 || preview.expectsWordTimings
    }

    private var canFilterMissingWordTimings: Bool {
        isWordTimingContext && preview.missingVocalWordTimingLineCount > 0
    }

    private var filteredLines: [ImportPreviewLine] {
        if canFilterMissingWordTimings && onlyMissingWordTimings {
            return preview.previewLines.filter { !$0.hasWordSpans && !$0.isMetadataOrMarker }
        }
        return preview.previewLines
    }

    private var visibleLines: [ImportPreviewLine] {
        if isExpanded || filteredLines.count <= Self.collapsedLineLimit {
            return filteredLines
        }
        return Array(filteredLines.prefix(Self.collapsedLineLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar
            if visibleLines.isEmpty {
                Text("当前没有可预览的正文歌词。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(visibleLines) { line in
                        previewRow(line)
                    }
                }
                if filteredLines.count > Self.collapsedLineLimit {
                    expandToggleButton
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: preview.documentId) { _, _ in
            onlyMissingWordTimings = false
            isExpanded = false
        }
        .onChange(of: preview.commitMode) { _, _ in
            if !canFilterMissingWordTimings {
                onlyMissingWordTimings = false
            }
        }
        .onChange(of: canFilterMissingWordTimings) { _, available in
            if !available {
                onlyMissingWordTimings = false
            }
        }
    }

    private var previewTitle: String {
        let prefix = preview.commitMode == .mergeWordTimings ? "合并后歌词预览" : "歌词预览"
        return "\(prefix)（共 \(preview.nonBlankLineCount) 句）"
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Label(previewTitle, systemImage: "text.alignleft")
                .font(.callout.weight(.semibold))
            Spacer(minLength: 0)
            if canFilterMissingWordTimings {
                Toggle("仅看缺少逐字（\(preview.missingVocalWordTimingLineCount)）", isOn: $onlyMissingWordTimings)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
            }
        }
    }

    private var expandToggleButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(isExpanded ? "收起" : "展开全部 \(filteredLines.count) 句")
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption2)
            }
            .font(.caption)
        }
        .buttonStyle(.link)
        .padding(.top, 2)
    }

    private func previewRow(_ line: ImportPreviewLine) -> some View {
        let badge = lineStatusBadge(for: line)
        let highlightMissing = isWordTimingContext && !line.hasWordSpans && !line.isMetadataOrMarker
        return HStack(alignment: .top, spacing: 8) {
            timestampLabel(for: line.startMs)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if line.isBackground {
                        Text("和声")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }
                    Text(line.text)
                        .font(line.isBackground ? .caption : .callout)
                        .foregroundStyle(line.isBackground ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let pronunciation = line.pronunciationText {
                    Text(pronunciation)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let translation = line.translationText {
                    Text(translation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if let badge {
                Text(badge.text)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(badge.tint.opacity(0.14), in: Capsule())
                    .fixedSize()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            highlightMissing ? Color.orange.opacity(0.07) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
    }

    @ViewBuilder
    private func timestampLabel(for startMs: Int64?) -> some View {
        if let startMs {
            Text(Self.formatCompactTimestamp(startMs))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .leading)
                .padding(.top, 2)
        } else {
            Text("未打轴")
                .font(.caption2)
                .foregroundStyle(.orange)
                .frame(minWidth: 38, alignment: .leading)
                .padding(.top, 2)
        }
    }

    private func lineStatusBadge(for line: ImportPreviewLine) -> (text: String, tint: Color)? {
        if line.isMetadataOrMarker && !line.hasWordSpans {
            return ("元信息", .secondary)
        }
        if isWordTimingContext {
            if line.hasWordSpans {
                return ("逐字", .purple)
            }
            return line.startMs != nil ? ("仅行级", .orange) : ("未打轴", .orange)
        }
        return line.startMs == nil ? ("未打轴", .orange) : nil
    }

    private static func formatCompactTimestamp(_ ms: Int64) -> String {
        let totalSeconds = max(0, ms) / 1_000
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}
