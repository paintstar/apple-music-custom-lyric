import SwiftUI
import ShinAppleKit

// MARK: - Apple Music 自定义歌词同步全局弹窗与轻量反馈层

/// 挂载覆盖确认对话框、全库批量同步弹窗与顶部轻量反馈提示条。
struct AppleMusicLyricsSyncOverlay: ViewModifier {
    @ObservedObject var syncModel: AppleMusicLyricsSyncModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "「音乐」中已有自定义歌词，是否覆盖？",
                isPresented: Binding(
                    get: { syncModel.pendingOverwrite != nil },
                    set: { if !$0 { syncModel.handleOverwriteDialogDismissed() } }
                ),
                titleVisibility: .visible,
                presenting: syncModel.pendingOverwrite
            ) { request in
                Button("覆盖写入", role: .destructive) {
                    syncModel.confirmPendingOverwrite(request)
                }
                Button("取消", role: .cancel) {
                    syncModel.cancelPendingOverwrite(request)
                }
            } message: { request in
                Text(Self.overwriteMessage(for: request))
            }
            .sheet(
                isPresented: $syncModel.isBatchSheetPresented,
                onDismiss: { syncModel.handleBatchSheetDismissed() },
                content: { AppleMusicLyricsSyncSheet(syncModel: syncModel) }
            )
            .overlay(alignment: .topTrailing) {
                if let feedback = syncModel.feedback {
                    AppleMusicSyncFeedbackToast(
                        feedback: feedback,
                        onDismiss: { syncModel.dismissFeedback() }
                    )
                    .padding(.top, 46)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: syncModel.feedback?.id)
    }

    private static func overwriteMessage(for request: AppleMusicOverwriteRequest) -> String {
        let header: String
        let actionNote: String
        if request.conflictCount > 1 {
            header = "\(request.conflictSummaryLabel)在「音乐」中已有自定义歌词。"
            actionNote = "确认覆盖后将仅对上述 \(request.conflictCount) 首冲突曲目以「\(request.format.displayName)」纯文本替换原有自定义歌词。"
        } else {
            header = "「\(request.conflictSummaryLabel)」在「音乐」中已有自定义歌词。"
            actionNote = "确认覆盖后将以「\(request.format.displayName)」纯文本替换原有自定义歌词。"
        }
        let preview = formattedPreview(request.existingPreview)
        if let priorNote = request.priorSummaryNote, !priorNote.isEmpty {
            return "\(header)\n\(priorNote)\n\n当前「音乐」中的歌词片段：\n\(preview)\n\n\(actionNote)"
        }
        return "\(header)\n\n当前「音乐」中的歌词片段：\n\(preview)\n\n\(actionNote)"
    }

    private static func formattedPreview(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return "（已有非空自定义歌词）"
        }
        let lines = normalized.components(separatedBy: .newlines)
        let clippedLines = lines.prefix(4).joined(separator: "\n")
        let maxCharacters = 160
        if clippedLines.count > maxCharacters {
            return String(clippedLines.prefix(maxCharacters)) + "…"
        }
        if lines.count > 4 {
            return clippedLines + "\n…"
        }
        return clippedLines
    }
}

private struct AppleMusicSyncFeedbackToast: View {
    let feedback: AppleMusicSyncFeedback
    let onDismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .font(.body.weight(.semibold))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(feedback.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = feedback.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
            .help("关闭提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape
                .strokeBorder(borderColor, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }

    private var iconName: String {
        switch feedback.tone {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var iconColor: Color {
        switch feedback.tone {
        case .success: return .green
        case .info: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }

    private var borderColor: Color {
        switch feedback.tone {
        case .success: return .green.opacity(0.28)
        case .info: return .primary.opacity(0.12)
        case .warning: return .orange.opacity(0.32)
        case .error: return .red.opacity(0.34)
        }
    }
}
