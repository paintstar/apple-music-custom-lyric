import SwiftUI
import ShinAppServices

// 导入预览页的核心状态概览与学习快速补全卡片。
// 从 ImportFlowView 拆分以保持单文件精简、层次清晰。

/// 歌词状态胶囊概览条：横向直观展示行数、时间轴、译文与注音就绪情况。
struct ImportStatusPillBar: View {
    let preview: ImportPreview

    private enum Tone {
        case neutral
        case positive
        case warning
        case muted

        var foreground: Color {
            switch self {
            case .neutral: return .primary
            case .positive: return .green
            case .warning: return .orange
            case .muted: return .secondary
            }
        }

        var background: Color {
            switch self {
            case .neutral: return Color.secondary.opacity(0.11)
            case .positive: return Color.green.opacity(0.13)
            case .warning: return Color.orange.opacity(0.14)
            case .muted: return Color.secondary.opacity(0.10)
            }
        }
    }

    private var activeEmbeddedTranslationCount: Int {
        preview.includeEmbeddedTranslations ? preview.embeddedTranslationLineCount : 0
    }

    private var activeEmbeddedPronunciationCount: Int {
        preview.includeEmbeddedPronunciations ? preview.embeddedPronunciationLineCount : 0
    }

    private var hasTranslation: Bool {
        if preview.commitMode == .mergeWordTimings, let merge = preview.wordTimingMerge {
            return merge.existingTranslationCount > 0
        }
        return (preview.bilingual?.translatedLineCount ?? 0) > 0
            || activeEmbeddedTranslationCount > 0
            || preview.aiTranslationLineCount > 0
    }

    private var hasPronunciation: Bool {
        if preview.commitMode == .mergeWordTimings, let merge = preview.wordTimingMerge {
            return merge.existingPronunciationCount > 0
        }
        return preview.pronunciationLineCount > 0 || activeEmbeddedPronunciationCount > 0
    }

    private var timingBadge: (text: String, tone: Tone) {
        if preview.totalLineCount > 0 && preview.untimedLineCount == 0 {
            return ("含时间轴", .positive)
        }
        if preview.timedLineCount > 0 && preview.untimedLineCount > 0 {
            return ("\(preview.untimedLineCount) 行未打轴", .warning)
        }
        return ("无时间轴", .warning)
    }

    private var wordTimingBadge: (text: String, tone: Tone)? {
        guard preview.vocalLineCount > 0 else { return nil }
        if preview.vocalWordTimedLineCount == preview.vocalLineCount {
            return ("逐字完整（\(preview.vocalWordTimedLineCount) 句）", .positive)
        }
        if preview.vocalWordTimedLineCount > 0 && preview.missingVocalWordTimingLineCount > 0 {
            return ("部分逐字（\(preview.vocalWordTimedLineCount)/\(preview.vocalLineCount) 句）", .warning)
        }
        if preview.expectsWordTimings && preview.vocalWordTimedLineCount == 0 {
            return ("无逐字时间轴", .warning)
        }
        return nil
    }

    var body: some View {
        let timing = timingBadge
        HStack(spacing: 6) {
            pill("共 \(preview.totalLineCount) 行", tone: .neutral)
            pill(timing.text, tone: timing.tone)
            if let wordTiming = wordTimingBadge {
                pill(wordTiming.text, tone: wordTiming.tone)
            }
            pill(hasTranslation ? "含译文" : "无译文", tone: hasTranslation ? .positive : .muted)
            pill(hasPronunciation ? "含注音" : "无注音", tone: hasPronunciation ? .positive : .muted)
            Spacer(minLength: 0)
        }
    }

    private func pill(_ text: String, tone: Tone) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.background, in: Capsule())
            .fixedSize()
    }
}

/// 一站式「快速补全」卡片：按当前缺失状态提供直达 AI 译文 / 注音按钮，并在无时间轴时给出打轴指引。
struct ImportQuickEnhanceCard: View {
    let preview: ImportPreview
    let isBusy: Bool
    let onOpenAIStudy: (AIStudyPreviewModel.TaskOption) -> Void

    private var bilingualTranslatedCount: Int {
        preview.bilingual?.translatedLineCount ?? 0
    }

    private var embeddedTranslatedCount: Int {
        preview.includeEmbeddedTranslations ? preview.embeddedTranslationLineCount : 0
    }

    private var embeddedPronouncedCount: Int {
        preview.includeEmbeddedPronunciations ? preview.embeddedPronunciationLineCount : 0
    }

    private var aiTranslatedCount: Int {
        preview.aiTranslationLineCount
    }

    private var hasTranslation: Bool {
        bilingualTranslatedCount > 0 || embeddedTranslatedCount > 0 || aiTranslatedCount > 0
    }

    private var effectivePronunciationCount: Int {
        max(preview.pronunciationLineCount, embeddedPronouncedCount)
    }

    private var hasPronunciation: Bool {
        effectivePronunciationCount > 0
    }

    private var actionsDisabled: Bool {
        !preview.isImportable || isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("快速补全", systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                translationActionButton
                Button("AI 生成注音") {
                    onOpenAIStudy(.pronunciation)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(actionsDisabled)
            }

            if let progressSummary = completionSummaryText {
                Label(progressSummary, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("确认导入前可一键生成译文或逐行注音，预览满意后随歌词一并保存到本机。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let untimedGuide = untimedGuideText {
                Label(untimedGuide, systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var translationActionButton: some View {
        if hasTranslation {
            Button("✨ AI 生成译文") {
                onOpenAIStudy(.translation)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(actionsDisabled)
        } else {
            Button("✨ AI 生成译文") {
                onOpenAIStudy(.translation)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(actionsDisabled)
        }
    }

    private var completionSummaryText: String? {
        var parts: [String] = []
        let sourceTranslatedCount = max(bilingualTranslatedCount, embeddedTranslatedCount)
        if sourceTranslatedCount > 0 && aiTranslatedCount > 0 {
            let label = embeddedTranslatedCount > 0 && bilingualTranslatedCount == 0 ? "内置" : "来源"
            parts.append("译文（\(label) \(sourceTranslatedCount) 行 + AI \(aiTranslatedCount) 行）")
        } else if aiTranslatedCount > 0 {
            parts.append("译文 \(aiTranslatedCount) 行")
        } else if embeddedTranslatedCount > 0 && bilingualTranslatedCount == 0 {
            parts.append("内置译文 \(embeddedTranslatedCount) 行")
        } else if bilingualTranslatedCount > 0 {
            parts.append("译文 \(bilingualTranslatedCount) 行")
        }
        if effectivePronunciationCount > 0 {
            if embeddedPronouncedCount > 0 && preview.pronunciationLineCount <= embeddedPronouncedCount {
                parts.append("内置注音 \(effectivePronunciationCount) 行")
            } else {
                parts.append("注音 \(effectivePronunciationCount) 行")
            }
        }
        guard !parts.isEmpty else { return nil }
        return "已附带\(parts.joined(separator: " · "))，确认后一并保存"
    }

    private var untimedGuideText: String? {
        guard preview.untimedLineCount > 0 else { return nil }
        if preview.timedLineCount == 0 {
            return "当前歌词尚无时间轴，可直接点右下角「保存并开始打轴」随播放敲空格打轴。"
        }
        return "当前还有 \(preview.untimedLineCount) 行未打轴，可直接点右下角「保存并开始打轴」随播放敲空格补齐。"
    }
}

/// 逐字时间轴覆盖率提醒卡片：部分逐字或标称逐字来源实际 0 句逐字时明确提醒用户核对。
struct ImportWordTimingCoverageNotice: View {
    let preview: ImportPreview

    private var noticeContent: (title: String, detail: String)? {
        guard preview.vocalLineCount > 0 else { return nil }
        // 合并模式且可应用时，上方 ImportWordTimingMergeCard 已呈现更细化的缺逐字引导，避免重复堆叠橙色警告框。
        if preview.commitMode == .mergeWordTimings
            && preview.wordTimingMerge?.canApply == true
            && preview.vocalWordTimedLineCount > 0 {
            return nil
        }
        if preview.vocalWordTimedLineCount > 0 && preview.missingVocalWordTimingLineCount > 0 {
            if preview.commitMode == .mergeWordTimings {
                return (
                    title: "合并后部分歌词仍缺少逐字时间轴",
                    detail: "合并后有效歌词共 \(preview.vocalLineCount) 句，"
                        + "其中 \(preview.vocalWordTimedLineCount) 句含逐字时间轴，"
                        + "另有 \(preview.missingVocalWordTimingLineCount) 句缺少逐字时间轴"
                        + "（播放时将回退为逐行高亮，可点击「预览差异」核对，或改选「导入为新歌词并替换关联」）。"
                )
            }
            return (
                title: "部分歌词缺少逐字时间轴",
                detail: "有效歌词共 \(preview.vocalLineCount) 句，"
                    + "其中 \(preview.vocalWordTimedLineCount) 句含逐字时间轴，"
                    + "另有 \(preview.missingVocalWordTimingLineCount) 句缺少逐字时间轴"
                    + "（播放时将回退为逐行高亮，请在下方预览核对）。"
            )
        }
        if preview.expectsWordTimings && preview.vocalWordTimedLineCount == 0 {
            return (
                title: "未检测到逐字时间轴",
                detail: "该来源未检测到逐字时间轴（仅含逐行时间轴或纯文本），导入后不会呈现逐字高亮效果。"
            )
        }
        return nil
    }

    var body: some View {
        if let content = noticeContent {
            VStack(alignment: .leading, spacing: 4) {
                Label(content.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(content.detail)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.orange.opacity(0.24), lineWidth: 1)
            )
        }
    }
}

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
