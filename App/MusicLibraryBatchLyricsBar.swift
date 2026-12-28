import SwiftUI
import ShinAppleKit

/// 主页列表头部的批量歌词按钮行：紧接「播放 / 随机播放」下方展示，与播放按钮保持一致高度。
struct MusicLibraryBatchLyricsButtons: View {
    @ObservedObject var batchModel: PlaylistBatchLyricsModel
    let tracks: [MusicLibraryTrack]
    let listTitle: String
    let isFiltered: Bool
    let isPartialList: Bool
    let isDisabled: Bool

    private var effectiveListTitle: String {
        isFiltered ? "\(listTitle)（筛选结果）" : listTitle
    }

    private var actionsDisabled: Bool {
        isDisabled || batchModel.isBusy || tracks.isEmpty
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { batchFetchButton; deleteListButton }
            VStack(alignment: .leading, spacing: 8) { batchFetchButton; deleteListButton }
        }
    }

    private var batchFetchButton: some View {
        Button {
            batchModel.prepareBatchFetch(
                tracks: tracks, listTitle: effectiveListTitle, isPartialList: isPartialList
            )
        } label: {
            Label("批量获取歌词", systemImage: "arrow.down.circle")
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .disabled(actionsDisabled)
        .help("统计当前展示列表中尚未关联本地歌词的歌曲，确认后在线串行获取同步歌词（已有歌词自动跳过）。")
        .accessibilityLabel("批量获取歌词")
    }

    private var deleteListButton: some View {
        Button(role: .destructive) {
            batchModel.prepareBatchDelete(
                tracks: tracks, listTitle: effectiveListTitle, isPartialList: isPartialList
            )
        } label: {
            Label("删除列表歌词", systemImage: "trash")
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
        .buttonStyle(.bordered)
        .disabled(actionsDisabled)
        .help("解除当前展示列表中歌曲的本地歌词关联并清理独占歌词文档（需二次确认）。")
        .accessibilityLabel("删除列表歌词")
    }
}

/// 主页列表头部的全宽批量歌词状态区（进度卡片、结果摘要条与统一的获取/删除二次确认对话框）。
/// 挂载于封面与标题区下方，避免进度条挤窄或切歌单时封面跳动，并允许切到空列表/文件夹时继续查看或取消在途任务。
struct MusicLibraryBatchLyricsStatusView: View {
    private enum BatchConfirmation: Identifiable {
        case fetch(PlaylistBatchLyricsModel.BatchFetchPreview)
        case delete(PlaylistBatchLyricsModel.BatchDeletePreview)

        var id: UUID {
            switch self {
            case let .fetch(preview): return preview.id
            case let .delete(preview): return preview.id
            }
        }
    }

    @ObservedObject var batchModel: PlaylistBatchLyricsModel

    private var hasVisibleContent: Bool {
        batchModel.phase != .idle || batchModel.banner != nil
    }

    private var activeConfirmation: BatchConfirmation? {
        if let fetch = batchModel.fetchConfirmation { return .fetch(fetch) }
        if let delete = batchModel.deleteConfirmation { return .delete(delete) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusBody
        }
        .padding(.top, hasVisibleContent ? 14 : 0)
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(
                get: { activeConfirmation != nil },
                set: { if !$0 { dismissActiveConfirmation() } }
            ),
            titleVisibility: .visible,
            presenting: activeConfirmation
        ) { confirmation in
            dialogActions(for: confirmation)
        } message: { confirmation in
            Text(Self.dialogMessage(for: confirmation))
        }
    }

    @ViewBuilder
    private var statusBody: some View {
        switch batchModel.phase {
        case .preparingFetch:
            preparingRow(
                text: "正在统计列表缺失歌词…",
                onCancel: { batchModel.cancelFetchConfirmation() }
            )
        case let .fetching(progress):
            progressCard(
                title: "正在为「\(progress.listTitle)」获取歌词：\(progress.completed) / \(progress.total) · 《\(progress.currentTrackTitle)》",
                fraction: progress.fraction,
                detail: Self.fetchLiveDetail(progress),
                onCancel: { batchModel.cancelActiveOperation() }
            )
        case .preparingDelete:
            preparingRow(
                text: "正在统计列表已关联的本地歌词…",
                onCancel: { batchModel.cancelDeleteConfirmation() }
            )
        case let .deleting(progress):
            progressCard(
                title: "正在删除「\(progress.listTitle)」关联歌词：\(progress.completed) / \(progress.total) · 《\(progress.currentTrackTitle)》",
                fraction: progress.fraction,
                detail: nil,
                onCancel: { batchModel.cancelActiveOperation() }
            )
        case .idle:
            if let banner = batchModel.banner { bannerView(banner) }
        }
    }

    @ViewBuilder
    private func dialogActions(for confirmation: BatchConfirmation) -> some View {
        switch confirmation {
        case let .fetch(preview):
            Button("开始获取（\(preview.missingCount) 首）") {
                batchModel.confirmBatchFetch(preview)
            }
            Button("取消", role: .cancel) { batchModel.cancelFetchConfirmation(preview) }
        case let .delete(preview):
            if preview.hasMixedSources {
                Button("仅删除自动获取的歌词（\(preview.autoCount) 首）", role: .destructive) {
                    batchModel.confirmBatchDelete(preview, scope: .autoOnly)
                }
                Button("删除列表全部关联歌词（\(preview.totalBoundCount) 首）", role: .destructive) {
                    batchModel.confirmBatchDelete(preview, scope: .all)
                }
            } else {
                Button("删除列表全部关联歌词（\(preview.totalBoundCount) 首）", role: .destructive) {
                    batchModel.confirmBatchDelete(preview, scope: .all)
                }
            }
            Button("取消", role: .cancel) { batchModel.cancelDeleteConfirmation(preview) }
        }
    }

    private func dismissActiveConfirmation() {
        switch activeConfirmation {
        case let .fetch(preview): batchModel.cancelFetchConfirmation(preview)
        case let .delete(preview): batchModel.cancelDeleteConfirmation(preview)
        case nil: break
        }
    }

    private var dialogTitle: String {
        switch activeConfirmation {
        case let .fetch(preview): return "为「\(preview.listTitle)」批量获取歌词？"
        case let .delete(preview): return "删除「\(preview.listTitle)」的本地歌词？"
        case nil: return "确认批量操作？"
        }
    }

    private func preparingRow(text: String, onCancel: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            Button("取消", action: onCancel).buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func progressCard(
        title: String, fraction: Double, detail: String?, onCancel: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(title).font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Button("取消", action: onCancel).buttonStyle(.bordered).controlSize(.small)
            }
            ProgressView(value: fraction).progressViewStyle(.linear)
            if let detail {
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.08), lineWidth: 0.75).allowsHitTesting(false)
        }
    }

    private func bannerView(_ banner: PlaylistBatchLyricsModel.BatchBanner) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: Self.bannerSymbol(for: banner.tone))
                .foregroundStyle(Self.bannerColor(for: banner.tone))
                .font(.caption)
                .padding(.top, 1)
            Text(banner.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button { batchModel.dismissBanner() } label: {
                Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.08), lineWidth: 0.75).allowsHitTesting(false)
        }
    }

    private static func fetchLiveDetail(_ progress: PlaylistBatchLyricsModel.BatchFetchProgress) -> String? {
        var parts: [String] = []
        if progress.importedCount > 0 { parts.append("已获取 \(progress.importedCount) 首") }
        if progress.skippedExistingCount > 0 { parts.append("跳过已有 \(progress.skippedExistingCount) 首") }
        if progress.unmatchedCount > 0 { parts.append("未找到 \(progress.unmatchedCount) 首") }
        if progress.failedCount > 0 { parts.append("失败 \(progress.failedCount) 首") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func bannerSymbol(for tone: PlaylistBatchLyricsModel.BatchBannerTone) -> String {
        switch tone {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private static func bannerColor(for tone: PlaylistBatchLyricsModel.BatchBannerTone) -> Color {
        switch tone {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private static func dialogMessage(for confirmation: BatchConfirmation) -> String {
        switch confirmation {
        case let .fetch(preview): return fetchDialogMessage(preview)
        case let .delete(preview): return deleteDialogMessage(preview)
        }
    }

    private static func fetchDialogMessage(_ preview: PlaylistBatchLyricsModel.BatchFetchPreview) -> String {
        let scopeNote = preview.isPartialList ? "（仅针对当前已同步曲目）" : ""
        let header = "「\(preview.listTitle)」共 \(preview.totalTrackCount) 首歌曲\(scopeNote)，"
        let countLine = preview.existingCount > 0
            ? header + "其中 \(preview.missingCount) 首还没有本地歌词，\(preview.existingCount) 首已有歌词（将自动跳过，绝不覆盖）。"
            : header + "其中 \(preview.missingCount) 首还没有本地歌词（已有歌词的歌曲将自动跳过，绝不覆盖）。"
        let detailLine = "确认后将按内部匹配排序第 1 名在线串行搜索并自动关联同步歌词（网易云 / LRCLIB，"
            + "命中本机 AMLL 缓存同曲目时自动升级逐字歌词），标记为「自动获取，未核对」，并自动跳过无时间轴纯文本与疑似日语罗马音。"
        return [
            countLine,
            detailLine,
            "获取过程中可随时取消，完成后也可对单首曲目重新搜词或手动微调。"
        ].joined(separator: "\n")
    }

    private static func deleteDialogMessage(_ preview: PlaylistBatchLyricsModel.BatchDeletePreview) -> String {
        let scopeNote = preview.isPartialList ? "（仅针对当前已同步曲目）" : ""
        var lines = ["「\(preview.listTitle)」中共有 \(preview.totalBoundCount) 首歌曲已关联本地歌词\(scopeNote)。"]
        if preview.hasMixedSources {
            lines.append("其中 \(preview.autoCount) 首为未编辑的自动获取歌词，\(preview.manualCount) 首包含手动导入、已编辑或人工译文成果。")
            lines.append(
                "· 仅删自动获取：将删除 \(preview.autoOnlyDeleteDocumentCount) 份独占歌词文档"
                    + sharedDocumentNote(preview.autoOnlySharedDocumentCount) + "。"
            )
            lines.append(
                "· 删除全部关联：将删除 \(preview.allDeleteDocumentCount) 份独占歌词文档"
                    + sharedDocumentNote(preview.allSharedDocumentCount) + "。"
            )
        } else {
            lines.append(
                preview.manualCount > 0
                    ? "这些歌词包含手动导入、用户确认、已编辑内容或人工译文，删除后无法撤销。"
                    : "这些歌词均为未编辑的自动获取歌词。"
            )
            lines.append(
                "确认后将解除 \(preview.totalBoundCount) 首歌曲的关联，删除 \(preview.allDeleteDocumentCount) 份独占歌词文档"
                    + sharedDocumentNote(preview.allSharedDocumentCount) + "。"
            )
        }
        lines.append("此操作仅修改本机学习歌词库，不会影响官方「音乐」App 曲库。")
        return lines.joined(separator: "\n")
    }

    private static func sharedDocumentNote(_ sharedCount: Int) -> String {
        sharedCount > 0 ? "（另有 \(sharedCount) 份仍被其他歌曲共享，只解除当前关联并保留文档）" : ""
    }
}
