import SwiftUI
import ShinAppServices

/// 导入预览页顶部的「发现当前歌曲已有本地歌词」智能决策卡片与差异预览弹窗。
/// - 按原文档是否含个人学习成果或手动导入/编辑记录，动态推荐「仅补充逐字时间轴」或「导入为新歌词并替换关联」；
/// - 替换关联模式下支持按需自动保留原歌词中匹配行的译文；
/// - 选中无损补充模式时高亮展示保护承诺（原译注、学习笔记与生词、用户时间偏移），并提供「预览差异」逐行对照。
struct ImportWordTimingMergeCard: View {
    let merge: WordTimingMergePreview
    let commitMode: ImportCommitMode
    var inheritExistingTranslations = true
    let isBusy: Bool
    let onSelectMode: (ImportCommitMode) -> Void
    var onToggleInheritTranslations: (Bool) -> Void = { _ in }

    @State private var isDiffSheetPresented = false

    private var isMergeSelected: Bool {
        commitMode == .mergeWordTimings && merge.canApply
    }

    private var existingHasProtectedContent: Bool {
        merge.existingHasUserStudyData || merge.existingIsManuallyImportedOrEdited
    }

    private var recommendsReplaceForCleanFetchedDoc: Bool {
        merge.canApply && merge.recommendedCommitMode == .replaceBinding
    }

    private var usesPositiveCardTone: Bool {
        guard merge.canApply else { return false }
        if isMergeSelected { return true }
        return merge.recommendedCommitMode == .replaceBinding && commitMode == .replaceBinding
    }

    private var skippedAmbiguousOrUnmatchedCount: Int {
        merge.ambiguousCount + merge.unmatchedCount
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            modeOptions
            matchSummaryBar
            if isMergeSelected {
                protectionChecklist
                if merge.mergedMissingWordTimingLineCount > 0 {
                    missingWordTimingHint
                } else if merge.mergedMissingWordTimingLineCount == 0
                    && !existingHasProtectedContent
                    && merge.incomingHasExtraAnnotationsOrBackgrounds {
                    incomingExtrasNotice
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(usesPositiveCardTone ? Color.green.opacity(0.08) : Color.orange.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    usesPositiveCardTone ? Color.green.opacity(0.28) : Color.orange.opacity(0.24),
                    lineWidth: 1
                )
        )
        .sheet(isPresented: $isDiffSheetPresented) {
            WordTimingMergeDiffSheet(merge: merge)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Label("发现当前歌曲已有本地歌词", systemImage: "waveform.badge.plus")
                .font(.callout.weight(.semibold))
            Spacer(minLength: 8)
            Button("预览差异") {
                isDiffSheetPresented = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(merge.lineResults.isEmpty)
        }
    }

    private var modeOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if recommendsReplaceForCleanFetchedDoc {
                replaceOptionBlock(isRecommended: true)
                mergeOptionRow(isRecommended: false)
            } else {
                mergeOptionRow(isRecommended: merge.recommendedCommitMode == .mergeWordTimings)
                replaceOptionBlock(isRecommended: false)
            }
        }
    }

    private func mergeOptionRow(isRecommended: Bool) -> some View {
        modeOptionRow(
            title: isRecommended ? "仅补充逐字时间轴（推荐）" : "仅补充逐字时间轴",
            subtitle: merge.canApply
                ? "仅向安全匹配的原文行写入逐字时间轴，原有文档与学习记录完整保留。"
                : "当前未找到可可靠匹配的原文行，可切换为替换关联",
            isSelected: commitMode == .mergeWordTimings,
            isDisabled: isBusy || !merge.canApply
        ) {
            onSelectMode(.mergeWordTimings)
        }
    }

    @ViewBuilder
    private func replaceOptionBlock(isRecommended: Bool) -> some View {
        modeOptionRow(
            title: isRecommended ? "导入为新歌词并替换关联（推荐）" : "导入为新歌词并替换关联",
            subtitle: isRecommended
                ? "原歌词暂无个人学习记录，直接替换可获得完整逐字、和声与精校正文（旧文档仍保留在本地库中）。"
                : "将本次内容保存为新歌词文档并替换当前曲目关联（旧文档保留在本地库中）。",
            isSelected: commitMode == .replaceBinding,
            isDisabled: isBusy
        ) {
            onSelectMode(.replaceBinding)
        }

        if commitMode == .replaceBinding, merge.replaceableInheritedTranslationCount > 0 {
            Toggle(
                "自动保留原歌词中匹配的译文（\(merge.replaceableInheritedTranslationCount) 句）",
                isOn: Binding(
                    get: { inheritExistingTranslations },
                    set: { onToggleInheritTranslations($0) }
                )
            )
            .toggleStyle(.checkbox)
            .font(.caption)
            .disabled(isBusy)
            .padding(.leading, 28)
            .padding(.vertical, 2)
        }
    }

    private func modeOptionRow(
        title: String,
        subtitle: String,
        isSelected: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isDisabled ? Color.secondary.opacity(0.45) : (isSelected ? Color.accentColor : Color.secondary))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isDisabled ? .secondary : .primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(isDisabled ? .tertiary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.05))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private var matchSummaryBar: some View {
        HStack(spacing: 8) {
            summaryChip("已匹配 \(merge.matchedExactCount) 行", tint: merge.matchedExactCount > 0 ? .green : .secondary)
            summaryChip("存在文本差异 \(merge.textDiffCount) 行", tint: merge.textDiffCount > 0 ? .orange : .secondary)
            summaryChip(
                "歧义/无法匹配 \(skippedAmbiguousOrUnmatchedCount) 行",
                tint: .secondary
            )
            Spacer(minLength: 0)
        }
    }

    private func summaryChip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
            .fixedSize()
    }

    private var protectionChecklist: some View {
        VStack(alignment: .leading, spacing: 4) {
            protectionItem(translationAndPronunciationPromise)
            protectionItem(studyNotesPromise)
            protectionItem("保留用户时间偏移（当前 \(formattedDelayDescription)）")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }

    private func protectionItem(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("✓")
                .font(.caption.weight(.bold))
                .foregroundStyle(.green)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var translationAndPronunciationPromise: String {
        var details: [String] = []
        if merge.existingTranslationCount > 0 {
            details.append("译文 \(merge.existingTranslationCount) 句")
        }
        if merge.existingPronunciationCount > 0 {
            details.append("注音 \(merge.existingPronunciationCount) 句")
        }
        guard !details.isEmpty else {
            return "保留原有译文与注音"
        }
        return "保留原有译文与注音（现有 \(details.joined(separator: " · "))）"
    }

    private var studyNotesPromise: String {
        var details: [String] = []
        if merge.existingStudyNoteCount > 0 {
            details.append("整句笔记 \(merge.existingStudyNoteCount) 条")
        }
        if merge.existingVocabularyCount > 0 {
            details.append("生词出处 \(merge.existingVocabularyCount) 处")
        }
        guard !details.isEmpty else {
            return "保留学习笔记与生词"
        }
        return "保留学习笔记与生词（现有 \(details.joined(separator: " · "))）"
    }

    private var missingWordTimingHint: some View {
        Label(missingWordTimingHintText, systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.orange.opacity(0.24), lineWidth: 1)
            )
    }

    private var missingWordTimingHintText: String {
        let missing = merge.mergedMissingWordTimingLineCount
        if !existingHasProtectedContent {
            return "当前原歌词无额外译注、笔记、生词或时间偏移；合并后仍有 \(missing) 句缺逐字，"
                + "如需整首完整逐字与和声效果，可改选「导入为新歌词并替换关联」。"
        }
        return "合并后仍有 \(missing) 句缺逐字（播放时回退逐行高亮）；"
            + "可点右上角「预览差异」核对，或改选「导入为新歌词并替换关联」（旧文档仍保留在本地库中）。"
    }

    private var incomingExtrasNotice: some View {
        Label(
            "当前原歌词暂无额外学习记录；「仅补充逐字时间轴」不会导入新来源自带的译文、注音或独立和声行，"
                + "如需一并获取可改选「导入为新歌词并替换关联」。",
            systemImage: "info.circle"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private var formattedDelayDescription: String {
        PlaybackLyricsDisplay(content: .idle, userDelayMs: merge.existingUserDelayMs).delayDescription
    }
}

/// 逐行无损合并对照预览弹窗。
private struct WordTimingMergeDiffSheet: View {
    let merge: WordTimingMergePreview
    @Environment(\.dismiss) private var dismiss
    @State private var filter: FilterOption = .all

    private enum FilterOption: String, CaseIterable, Identifiable {
        case all
        case matched
        case textDiff
        case skipped

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .matched: return "已匹配"
            case .textDiff: return "文本差异"
            case .skipped: return "歧义/未匹配"
            }
        }
    }

    private var filteredResults: [WordTimingMergeLineResult] {
        merge.lineResults.filter { result in
            switch (filter, result.status) {
            case (.all, _):
                return true
            case (.matched, .matched):
                return true
            case (.textDiff, .textDiff):
                return true
            case (.skipped, .ambiguous), (.skipped, .unmatched):
                return true
            default:
                return false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("逐字时间轴匹配差异预览")
                        .font(.headline)
                    Text(
                        "共 \(merge.totalTargetLines) 行原句："
                            + "已匹配 \(merge.matchedExactCount) 行，"
                            + "文本差异 \(merge.textDiffCount) 行，"
                            + "歧义/无法匹配 \(merge.ambiguousCount + merge.unmatchedCount) 行"
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            Picker("筛选状态", selection: $filter) {
                ForEach(FilterOption.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if filteredResults.isEmpty {
                Text("当前筛选条件下没有歌词行。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredResults) { result in
                            diffRow(result)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(18)
        .frame(width: 580, height: 480)
    }

    private func diffRow(_ result: WordTimingMergeLineResult) -> some View {
        let badge = statusBadge(result.status)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("第 \(result.lineIndex + 1) 行")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let startMs = result.existingStartMs {
                    Text(Self.formatTimestamp(startMs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                Text(badge.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(badge.tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badge.tint.opacity(0.14), in: Capsule())
            }

            switch result.status {
            case let .textDiff(sourceLineText):
                VStack(alignment: .leading, spacing: 2) {
                    Text("原句：\(result.existingText)")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("导入：\(sourceLineText)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .matched, .ambiguous, .unmatched:
                Text(result.existingText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(badge.rowTint, in: RoundedRectangle(cornerRadius: 6))
    }

    private struct DiffBadgeStyle {
        let label: String
        let tint: Color
        let rowTint: Color
    }

    private func statusBadge(_ status: WordTimingMergeLineStatus) -> DiffBadgeStyle {
        switch status {
        case let .matched(_, spanCount):
            return DiffBadgeStyle(label: "已匹配 · \(spanCount) 词", tint: .green, rowTint: Color.green.opacity(0.06))
        case .textDiff:
            return DiffBadgeStyle(label: "文本差异 · 跳过", tint: .orange, rowTint: Color.orange.opacity(0.08))
        case .ambiguous:
            return DiffBadgeStyle(label: "存在歧义 · 跳过", tint: .orange, rowTint: Color.orange.opacity(0.06))
        case .unmatched:
            return DiffBadgeStyle(label: "未匹配 · 跳过", tint: .secondary, rowTint: Color.secondary.opacity(0.06))
        }
    }

    private static func formatTimestamp(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        let minutes = clamped / 60_000
        let seconds = (clamped % 60_000) / 1_000
        let millis = clamped % 1_000
        return String(format: "[%02d:%02d.%03d]", minutes, seconds, millis)
    }
}
