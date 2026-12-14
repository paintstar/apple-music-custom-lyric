import SwiftUI
import ShinAppleKit
import ShinAppServices

// MARK: - 打轴模式控制栏

/// 歌词编辑器「空格打轴模式」顶部控制栏。
/// 仅在播放读数与内嵌进度条子区域使用 `TimelineView(.periodic(from: .now, by: 0.05))`
/// 读取宿主权威插值时钟，不驱动整张歌词列表逐帧重绘；打轴进度统计置于时间线外预计算。
struct LyricsTapSyncBarView: View {
    @ObservedObject var model: LyricsEditorModel
    var onOpenAIStudy: ((AIStudyPreviewModel.TaskOption) -> Void)?
    var onSave: (() -> Void)?
    var onReleaseSliderFocus: (() -> Void)?
    var isPreparingAIStudy = false

    @State private var scrubberPreviewMs: Int64?

    var body: some View {
        let progress = model.tapSyncProgress
        let isComplete = progress.total > 0 && progress.synced == progress.total
        VStack(alignment: .leading, spacing: 8) {
            TimelineView(.periodic(from: .now, by: 0.05)) { _ in
                let snapshot = model.currentPlaybackSnapshot()
                let positionMs = model.currentPlaybackPositionMs()
                let durationMs = model.currentPlaybackDurationMs()
                let scrubberDisplayPosition = model.currentPendingSeekPositionMs() ?? positionMs
                let isPlaying = model.isPlaybackPlaying
                let canScrub = model.canSeekPlayback && (durationMs ?? 0) > 1
                let isPreviewingScrub = canScrub && scrubberPreviewMs != nil
                let displayedMs = (canScrub ? scrubberPreviewMs : nil) ?? scrubberDisplayPosition
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 8) {
                        transportRow(
                            positionMs: positionMs,
                            displayedMs: displayedMs,
                            durationMs: durationMs,
                            isPlaying: isPlaying,
                            isPreviewingScrub: isPreviewingScrub
                        )
                        Spacer(minLength: 4)
                        progressBadge(progress: progress, isComplete: isComplete)
                    }
                    LyricsTapSyncScrubberRow(
                        snapshot: snapshot,
                        positionMs: scrubberDisplayPosition,
                        durationMs: durationMs,
                        canSeek: model.canSeekPlayback,
                        onPreview: { scrubberPreviewMs = $0 },
                        onSeek: { target, expected in
                            model.seekTapSync(toMs: target, expected: expected)
                            onReleaseSliderFocus?()
                        }
                    )
                    if let notice = model.tapSyncPlaybackNotice(
                        positionMs: positionMs,
                        isPlaying: isPlaying
                    ) {
                        noticeRow(notice)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            optionsAndActionRow
            if isComplete {
                completionBanner(total: progress.total)
            }
            if let feedback = model.tapSync.feedbackMessage {
                Label(feedback, systemImage: "info.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("空格 打轴并下一行 · ↑/↓ 选行 · ⌫ 清除/回退 · ←/→ 退进 3 秒 · ⌘Z 撤销")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func transportRow(
        positionMs: Int64?,
        displayedMs: Int64?,
        durationMs: Int64?,
        isPlaying: Bool,
        isPreviewingScrub: Bool
    ) -> some View {
        HStack(spacing: 6) {
            LyricsTapSyncClockBadge(
                positionMs: positionMs,
                displayedMs: displayedMs,
                durationMs: durationMs,
                isPlaying: isPlaying,
                isPreviewingScrub: isPreviewingScrub
            )

            Button {
                model.seekTapSyncToBeginning()
            } label: {
                Label("从头", systemImage: "backward.end.fill")
            }
            .controlSize(.small)
            .disabled(!model.canSeekPlayback || (durationMs == nil && positionMs == nil))
            .help("回到歌曲开头（0:00）")

            playPauseButton(isPlaying: isPlaying)

            Button {
                model.rewindTapSync()
            } label: {
                Label("退 3 秒", systemImage: "gobackward")
            }
            .controlSize(.small)
            .disabled(!model.canSeekPlayback || positionMs == nil)
            .help("快退 3 秒重听（快捷键 ←）")

            Button {
                model.fastForwardTapSync()
            } label: {
                Label("进 3 秒", systemImage: "goforward")
            }
            .controlSize(.small)
            .disabled(!model.canSeekPlayback || positionMs == nil)
            .help("快进 3 秒（快捷键 →）")

            Button {
                model.seekToSelectedTapSyncLine()
            } label: {
                Label("跳到选中行", systemImage: "arrow.right.to.line")
            }
            .controlSize(.small)
            .disabled(!model.canSeekSelectedTapSyncLine)
            .help("跳转到当前待打轴行的播放位置试听")
        }
    }

    @ViewBuilder
    private func playPauseButton(isPlaying: Bool) -> some View {
        if isPlaying {
            Button {
                model.toggleTapSyncPlayPause()
            } label: {
                Label("暂停", systemImage: "pause.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("暂停当前播放")
        } else {
            Button {
                model.toggleTapSyncPlayPause()
            } label: {
                Label("播放", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help("开始播放以进行打轴")
        }
    }

    private var optionsAndActionRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text("提前补偿")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("提前补偿", selection: $model.tapSync.reactionCompensationMs) {
                    ForEach(TapSyncReactionPreset.allCases) { preset in
                        Text(preset.label).tag(preset.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 164)
                .help("把打下的时间戳提前若干毫秒以抵消人手反应延迟（默认提前 100ms）")
            }

            Toggle("跳过空行", isOn: $model.tapSync.skipEmptyLines)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("敲空格自动推进与 ↑/↓ 导航时跳过空白行")

            Spacer(minLength: 4)

            Button {
                model.tapStampCurrentLine()
            } label: {
                Label("打轴此行（空格）", systemImage: "record.circle")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(model.tapSyncCursorLineId == nil || model.isSaving)
            .help("记录当前播放时间到高亮行并推进至下一行（快捷键 Space）")
        }
    }

    private func completionBanner(total: Int) -> some View {
        let missingTranslation = model.hasMissingTranslations
        let missingPronunciation = model.hasMissingPronunciations
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("全部 \(total) 行已完成打轴", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
                if missingTranslation || missingPronunciation {
                    Text("可顺手用 AI 补齐译文或注音，再保存")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if missingTranslation {
                    Button("✨ AI 生成译文") {
                        onOpenAIStudy?(.translation)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.isEditing || model.isSaving || isPreparingAIStudy || onOpenAIStudy == nil)
                    .help("为草稿中缺少译文的歌词行批量生成译文")
                }
                if missingPronunciation {
                    Button("AI 生成注音") {
                        onOpenAIStudy?(.pronunciation)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.isEditing || model.isSaving || isPreparingAIStudy || onOpenAIStudy == nil)
                    .help("为草稿中缺少注音的歌词行批量生成逐行注音")
                }
                if model.hasUnsavedChanges {
                    Button(model.isSaving ? "正在保存……" : "保存歌词") {
                        onSave?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isSaving || isPreparingAIStudy || onSave == nil)
                    .help("保存当前打轴与编辑结果到本机歌词库")
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.green.opacity(0.26), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func noticeRow(_ notice: LyricsTapSyncNotice) -> some View {
        Label(
            notice.message,
            systemImage: notice.tone == .warning ? "exclamationmark.triangle.fill" : "info.circle"
        )
        .font(.caption)
        .foregroundStyle(notice.tone == .warning ? .orange : .secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 置于 TimelineView 之外，仅随快照与「跳过空行」设置变化刷新，避免 20Hz 遍历全部歌词行。
    private func progressBadge(progress: (synced: Int, total: Int), isComplete: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: isComplete ? "checkmark.circle.fill" : "clock.badge.checkmark")
                .font(.caption)
            Text("已打轴 \(progress.synced) / \(progress.total)")
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .foregroundStyle(isComplete ? .green : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            (isComplete ? Color.green.opacity(0.12) : Color.primary.opacity(0.05)),
            in: Capsule()
        )
        .fixedSize()
    }
}

// MARK: - 打轴专用专注列表视图

/// 空格打轴模式下的专注歌词行列表。
/// 点击任意行即可定位待打轴光标，自动平滑滚动保持当前待打轴行位于视口中央偏上。
struct LyricsTapSyncListView: View {
    @ObservedObject var model: LyricsEditorModel
    let snapshot: LyricsEditingSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(snapshot.lines.enumerated()), id: \.element.id) { index, line in
                        let isCurrent = model.tapSyncCursorLineId == line.id
                        let isEmpty = line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        TapSyncLineRow(
                            index: index + 1,
                            line: line,
                            resolvedStartMs: model.resolvedStartMs(for: line),
                            isCurrent: isCurrent,
                            isDimmedEmpty: isEmpty && model.tapSync.skipEmptyLines && !isCurrent,
                            canSeek: model.canSeekPlayback,
                            onSelect: { model.selectTapSyncLine(line.id) },
                            onSeek: { model.seekToLine(lineId: line.id) }
                        )
                        .id(line.id)
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            .onAppear {
                scrollToCursor(with: proxy, animated: false)
            }
            .onChange(of: model.tapSyncCursorLineId) { _, _ in
                scrollToCursor(with: proxy, animated: !reduceMotion)
            }
        }
    }

    private func scrollToCursor(with proxy: ScrollViewProxy, animated: Bool) {
        guard let targetId = model.tapSyncCursorLineId else { return }
        let anchor = UnitPoint(x: 0.5, y: 0.35)
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(targetId, anchor: anchor)
            }
        } else {
            proxy.scrollTo(targetId, anchor: anchor)
        }
    }
}

// MARK: - 打轴单行视图

private struct TapSyncLineRow: View {
    let index: Int
    let line: LyricLine
    let resolvedStartMs: Int64?
    let isCurrent: Bool
    let isDimmedEmpty: Bool
    let canSeek: Bool
    let onSelect: () -> Void
    let onSeek: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            cursorIndicator
            Text("\(index)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                .frame(width: 28, alignment: .trailing)

            timestampBadge

            VStack(alignment: .leading, spacing: 2) {
                originalText
                if let translation = translationPreview {
                    Text(translation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if resolvedStartMs != nil {
                Button(action: onSeek) {
                    Label("跳到此句", systemImage: "play.circle")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .disabled(!canSeek)
                .accessibilityLabel("跳到此句播放位置")
                .help("跳转到此句对应播放位置试听")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .opacity(isDimmedEmpty ? 0.5 : 1)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isCurrent {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private var cursorIndicator: some View {
        Image(systemName: isCurrent ? "chevron.right.circle.fill" : "circle")
            .font(.caption)
            .foregroundStyle(isCurrent ? Color.accentColor : .clear)
            .frame(width: 14)
    }

    @ViewBuilder
    private var timestampBadge: some View {
        if let startMs = resolvedStartMs {
            Text(LyricTimeInputParser.displayString(from: startMs))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .frame(width: 82)
                .background(
                    (isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)),
                    in: RoundedRectangle(cornerRadius: 5)
                )
        } else {
            Text("未打轴")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .frame(width: 82)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    @ViewBuilder
    private var originalText: some View {
        let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Text("（空行）")
                .font(.callout)
                .italic()
                .foregroundStyle(.secondary)
        } else {
            Text(line.text)
                .font(isCurrent ? .body.weight(.semibold) : .body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var translationPreview: String? {
        guard let text = line.translations[LyricsEditorModel.translationLanguage]?.text
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private var rowBackground: Color {
        if isCurrent {
            return Color.accentColor.opacity(0.12)
        }
        return Color.primary.opacity(0.035)
    }
}
