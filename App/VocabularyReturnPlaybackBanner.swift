import SwiftUI
import ShinAppleKit

/// 「返回例句前播放」低打扰提示条：支持单词本/闪卡页宽栏样式与主界面底栏上方紧凑胶囊样式。
struct VocabularyReturnPlaybackBanner: View {
    let context: VocabularyPlaybackReturnContext
    let didAutoPause: Bool
    let isRestoring: Bool
    let message: String?
    var compact = false
    let onRestore: () -> Void
    let onDismiss: () -> Void

    private var primaryText: String {
        let rawTitle = context.trackTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? "原播放曲目"
        let timestamp = VocabularyReturnContextFormatter.formatMs(context.clampedRestorePositionMs)
        let suffix = context.priorStatus == .paused ? "（已暂停）" : ""
        return "例句前播放：「\(title)」· \(timestamp)\(suffix)"
    }

    private var trimmedMessage: String? {
        guard let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    var body: some View {
        let cornerRadius: CGFloat = compact ? 14 : 10
        HStack(spacing: compact ? 8 : 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(compact ? .body : .title3)
                .foregroundStyle(Color.appleMusicPink)

            VStack(alignment: .leading, spacing: 2) {
                Text(primaryText)
                    .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if didAutoPause || trimmedMessage != nil { secondaryInfo }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            restoreButton
            dismissButton
        }
        .padding(.horizontal, compact ? 12 : 14)
        .padding(.vertical, compact ? 7 : 9)
        .background {
            if compact {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Color.black.opacity(0.18))
                    }
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Color.appleMusicPink.opacity(0.08))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(compact ? Color.primary.opacity(0.16) : Color.appleMusicPink.opacity(0.22), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: compact ? .black.opacity(0.16) : .clear, radius: compact ? 8 : 0, y: compact ? 3 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vocabulary-return-banner")
    }

    @ViewBuilder
    private var secondaryInfo: some View {
        if compact {
            HStack(spacing: 6) {
                if didAutoPause {
                    Text("本句已播完自动暂停").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if let warning = trimmedMessage {
                    Text(warning).font(.caption2).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail)
                }
            }
        } else {
            if didAutoPause {
                Text("本句已播完自动暂停").font(.caption).foregroundStyle(.secondary)
            }
            if let warning = trimmedMessage {
                Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var restoreButton: some View {
        Button(action: onRestore) {
            if isRestoring {
                HStack(spacing: 5) { ProgressView().controlSize(.small); Text("返回中…") }
            } else {
                Text("返回播放")
            }
        }
        .buttonStyle(.borderedProminent).tint(Color.appleMusicPink).controlSize(.small).disabled(isRestoring)
        .accessibilityIdentifier("vocabulary-return-restore")
    }

    @ViewBuilder
    private var dismissButton: some View {
        if compact {
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless).accessibilityLabel("忽略").help("忽略并清除返回提示")
            .accessibilityIdentifier("vocabulary-return-dismiss")
        } else {
            Button("忽略", action: onDismiss)
                .buttonStyle(.borderless).controlSize(.small).foregroundStyle(.secondary)
                .accessibilityIdentifier("vocabulary-return-dismiss")
        }
    }
}
