import SwiftUI
import ShinAppleKit
import ShinAppServices

// MARK: - 本地歌词库 Apple Music 同步按钮（独立订阅同步忙态，避免进度更新重绘整页列表）

enum LyricsLibrarySyncEligibility {
    static func hasValidScriptBinding(_ item: LyricsLibraryOverviewItem) -> Bool {
        item.bindings.contains { SongBinding.parsePersistentID(from: $0.trackKey) != nil }
    }

    static func hasAnyEligibleItem(in items: [LyricsLibraryOverviewItem]) -> Bool {
        items.contains { $0.lineCount > 0 && hasValidScriptBinding($0) }
    }
}

/// 顶栏「同步全部到「音乐」…」入口：响应同步忙态与可同步项资格。
struct LibraryBatchSyncButton: View {
    @ObservedObject var syncModel: AppleMusicLyricsSyncModel
    let canBatchSync: Bool
    let hasEligibleItems: Bool
    let isDeletingResources: Bool
    let onTap: () -> Void

    private var isDisabled: Bool {
        !canBatchSync || !hasEligibleItems || isDeletingResources || syncModel.isBusy
    }

    var body: some View {
        Button("同步全部到「音乐」…", action: onTap)
            .disabled(isDisabled)
            .help(helpText)
    }

    private var helpText: String {
        if syncModel.isBatchRunning {
            return "批量同步进行中，请等待完成或取消"
        }
        if syncModel.isSyncingSingle {
            return "单曲同步进行中，请稍候"
        }
        if !canBatchSync {
            return "当前歌词库或「音乐」连接未就绪"
        }
        if !hasEligibleItems {
            return "暂无包含正文且已关联本机「音乐」曲目的可同步歌词"
        }
        return "将本机歌词库中已关联本机「音乐」曲目的歌词批量写入自定义歌词"
    }
}

/// 列表行内「写入「音乐」」按钮：空正文、无有效本机曲目标识或同步忙态时禁用。
struct LibraryRowAppleMusicSyncButton: View {
    @ObservedObject var syncModel: AppleMusicLyricsSyncModel
    let documentId: UUID
    let canBatchSync: Bool
    let hasLyricsContent: Bool
    let hasValidScriptBinding: Bool
    let onTap: () -> Void

    private var isSyncingThisDocument: Bool {
        syncModel.isSyncingSingle && syncModel.activeSingleDocumentId == documentId
    }

    private var isDisabled: Bool {
        !canBatchSync || !hasLyricsContent || !hasValidScriptBinding || syncModel.isBusy
    }

    var body: some View {
        Button(action: onTap) {
            if isSyncingThisDocument {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("写入中…")
                }
            } else {
                Text("写入「音乐」")
            }
        }
        .disabled(isDisabled)
        .help(helpText)
    }

    private var helpText: String {
        if syncModel.isBatchRunning {
            return "批量同步进行中，请稍候"
        }
        if syncModel.isSyncingSingle {
            return "正在写入「音乐」自定义歌词，请稍候"
        }
        if !hasLyricsContent {
            return "当前歌词暂无正文行，无法写入「音乐」"
        }
        if !hasValidScriptBinding {
            return "仅支持已关联本机「音乐」曲目的歌词"
        }
        if !canBatchSync {
            return "当前歌词库或「音乐」连接未就绪"
        }
        return "将该歌词以纯文本写入关联曲目的「音乐」自定义歌词"
    }
}
