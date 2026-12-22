import SwiftUI
import ShinAppleKit
import ShinAppServices

// MARK: - 全库批量同步到 Apple Music 自定义歌词弹窗

struct AppleMusicLyricsSyncSheet: View {
    @ObservedObject var syncModel: AppleMusicLyricsSyncModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            optionsSection
            Divider()
            statusSection
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footerSection
        }
        .padding(20)
        .frame(width: 560, height: 480)
        .interactiveDismissDisabled(syncModel.isBatchRunning)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("批量同步到 Apple Music 自定义歌词")
                .font(.title3.weight(.semibold))
            Text("将本机歌词库中已关联「音乐」曲目的歌词排版为纯文本（自动去除时间轴）后串行写入；Mac 与 iPhone 均开启「同步资料库」后可同步至手机查看。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var optionsSection: some View {
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("写入排版格式：")
                Picker("写入排版格式", selection: $syncModel.batchFormat) {
                    ForEach(AppleMusicLyricsFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 196, alignment: .leading)
                .accessibilityLabel("写入排版格式")
            }
            Toggle("覆盖已有自定义歌词及 Apple Music 曲库曲目", isOn: $syncModel.batchOverwriteExisting)
            Text("默认仅直接写入纯本地或已上传曲目（且无自定义歌词）；Apple Music 订阅 / 匹配 / 已购曲目可能自带官方同步歌词，默认跳过以防误覆盖。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: cardShape)
        .overlay {
            cardShape
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .disabled(syncModel.isBatchRunning)
    }

    @ViewBuilder
    private var statusSection: some View {
        if syncModel.isBatchRunning {
            runningView
        } else if let report = syncModel.batchReport {
            reportView(report)
        } else {
            idleHintView
        }
    }

    private var idleHintView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("准备就绪", systemImage: "arrow.up.doc")
                .font(.headline)
            Text("点击右下角「开始同步」将扫描本地歌词库中所有含正文且具备本机「音乐」曲目标识的文档，并逐首写入。写入过程可随时取消。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
    }

    private var runningView: some View {
        let progress = syncModel.batchProgress
        let completed = progress?.completedTracks ?? 0
        let total = progress?.totalTracks ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            if total > 0 {
                ProgressView(value: Double(completed), total: Double(total))
                HStack {
                    Text("已完成 \(completed) / \(total) 首")
                        .font(.callout.monospacedDigit().weight(.medium))
                    Spacer()
                    let percent = Int((Double(completed) / Double(total) * 100).rounded())
                    Text("\(percent)%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描本地歌词库……")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let title = progress?.currentTrackTitle, !title.isEmpty {
                Label("正在写入：\(title)", systemImage: "music.note")
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            if syncModel.isCancellingBatch {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在取消，等待当前曲目返回…")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            } else {
                Text("为避免并发冲突，曲目会逐首串行写入「音乐」App。可随时点击「取消」停止剩余曲目。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 8)
    }

    private func reportView(_ report: AppleMusicBatchSyncReport) -> some View {
        let skippedProtectedCount = report.skippedExistingCount + report.skippedPotentialAppleLyricsCount
        let issueCount = report.rejectedOrFailedCount
            + report.trackNotInLibraryCount
            + report.skippedNoPersistentIDCount
        let notableItems = Self.notableItems(in: report.items)
        let hasSubscriptionWrite = report.items.contains { item in
            if case .written(cloudStatus: .subscription) = item.outcome { return true }
            return false
        }

        return VStack(alignment: .leading, spacing: 10) {
            if let reason = report.failureReason, !reason.isEmpty {
                Label(reason, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if report.cancelled {
                Label("已取消批量同步（以下为取消前已处理的曲目统计）", systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 10) {
                BatchSyncStatBadge(title: "已写入", value: report.writtenCount, tint: .green)
                BatchSyncStatBadge(title: "已最新", value: report.alreadyUpToDateCount, tint: .accentColor)
                BatchSyncStatBadge(title: "跳过保护", value: skippedProtectedCount, tint: .orange)
                BatchSyncStatBadge(title: "受限或失败", value: issueCount, tint: issueCount > 0 ? .red : .secondary)
            }

            if report.skippedEmptyDocumentCount > 0 {
                Text("另有 \(report.skippedEmptyDocumentCount) 项空正文歌词未计入写入")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if hasSubscriptionWrite {
                Text("包含 Apple Music 订阅曲目：已回读确认写入，是否同步至手机取决于 Apple Music 资料库策略。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if report.cancelled && report.items.isEmpty && report.failureReason == nil {
                Text("取消前尚未完成任何曲目的写入。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            } else if report.items.isEmpty && report.failureReason == nil && !report.cancelled {
                Text("本机歌词库中暂无符合条件的可同步曲目（需包含歌词正文且已关联本机「音乐」曲目）。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            } else if notableItems.isEmpty && report.failureReason == nil {
                Label("本次处理的全部曲目均已写入或保持最新。", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .padding(.top, 4)
            } else if !notableItems.isEmpty {
                Text("跳过与异常明细（共 \(notableItems.count) 首）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(notableItems) { item in
                            BatchSyncDetailRow(item: item)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
    }

    private var footerSection: some View {
        HStack {
            if syncModel.isBatchRunning {
                Text(syncModel.isCancellingBatch ? "正在取消……" : "正在同步中……")
                    .font(.caption)
                    .foregroundStyle(syncModel.isCancellingBatch ? .orange : .secondary)
                Spacer()
                Button(syncModel.isCancellingBatch ? "正在取消…" : "取消") {
                    syncModel.cancelBatchSync()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(syncModel.isCancellingBatch)
            } else {
                Button("关闭") {
                    syncModel.dismissBatchSheet()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(syncModel.batchReport == nil ? "开始同步" : "重新同步") {
                    syncModel.startBatchSync()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private static func notableItems(
        in items: [AppleMusicTrackSyncItemResult]
    ) -> [AppleMusicTrackSyncItemResult] {
        items.filter { item in
            switch item.outcome {
            case .written, .alreadyUpToDate:
                return false
            case .skippedExistingLyrics, .skippedPotentialAppleLyrics, .skippedNoPersistentID,
                 .trackNotInLibrary, .rejectedByMusic, .failed:
                return true
            }
        }
    }
}

private struct BatchSyncStatBadge: View {
    let title: String
    let value: Int
    let tint: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(value > 0 ? tint : .secondary)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: shape)
        .overlay {
            shape
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}

private struct BatchSyncDetailRow: View {
    let item: AppleMusicTrackSyncItemResult

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(statusTag)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tagColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tagColor.opacity(0.14), in: Capsule())
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var displayTitle: String {
        let title = item.titleHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = item.artistHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty && !artist.isEmpty {
            return "\(title) · \(artist)"
        }
        if !title.isEmpty {
            return title
        }
        return item.trackKey
    }

    private var statusTag: String {
        switch item.outcome {
        case .skippedExistingLyrics: return "跳过已有"
        case .skippedPotentialAppleLyrics: return "可能含官词"
        case .trackNotInLibrary: return "不在资料库"
        case .skippedNoPersistentID: return "无曲目标识"
        case .rejectedByMusic: return "曲库受限"
        case .failed: return "写入失败"
        case .written: return "已写入"
        case .alreadyUpToDate: return "已最新"
        }
    }

    private var tagColor: Color {
        switch item.outcome {
        case .skippedExistingLyrics, .skippedPotentialAppleLyrics, .trackNotInLibrary, .skippedNoPersistentID:
            return .orange
        case .rejectedByMusic, .failed:
            return .red
        case .written:
            return .green
        case .alreadyUpToDate:
            return .accentColor
        }
    }

    private var detailText: String {
        switch item.outcome {
        case let .skippedExistingLyrics(preview, cloudStatus):
            let singleLine = preview
                .components(separatedBy: .newlines)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if singleLine.isEmpty {
                return "「音乐」中已有自定义歌词（\(cloudStatus.displayName)），未勾选覆盖。"
            }
            let snippet = singleLine.count > 36 ? String(singleLine.prefix(36)) + "…" : singleLine
            return "已有歌词「\(snippet)」（\(cloudStatus.displayName)），未勾选覆盖。"
        case .skippedPotentialAppleLyrics(let cloudStatus):
            return "属于「\(cloudStatus.displayName)」曲目，公开脚本无法检测是否含 Apple 官方歌词，已跳过以防覆盖；如需写入请勾选上方覆盖选项。"
        case .trackNotInLibrary:
            return "未在「音乐」资料库找到此曲目，请确认已加入资料库。"
        case .skippedNoPersistentID:
            return "缺少本机「音乐」曲目标识，无法写入。"
        case let .rejectedByMusic(cloudStatus, detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "曲目状态（\(cloudStatus.displayName)）受曲库限制，无法写入。" : trimmed
        case let .failed(message):
            return message
        case .written:
            return "已写入自定义歌词。"
        case .alreadyUpToDate:
            return "已是最新，无需重复写入。"
        }
    }
}
