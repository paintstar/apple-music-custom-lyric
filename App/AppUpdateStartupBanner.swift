import SwiftUI
import ShinAppServices

/// 应用升级重启后的顶部轻量成功提示条：说明新版本已就绪、本机数据完整保留及旧版清理结果。
struct AppUpdateStartupBanner: View {
    let report: AppUpdateStartupCleanupReport
    let onDismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.green)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(titleText)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭更新完成提示")
            .help("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: 460, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape
                .strokeBorder(Color.green.opacity(0.32), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }

    private var titleText: String {
        let updated = formattedVersion(report.updatedToVersion ?? "")
        if let previous = report.previousVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !previous.isEmpty {
            return "ShinApple 已从 \(formattedVersion(previous)) 更新至 \(updated)"
        }
        return "ShinApple 已更新至 \(updated)"
    }

    private var detailText: String {
        var parts = ["本机歌词数据库、单词本、AI 密钥及偏好设置已完整保留。"]
        if report.removedStaleArchiveCount > 0 && report.removedStaleStagingCount > 0 {
            parts.append("已自动将 \(report.removedStaleArchiveCount) 个旧版安装包移至废纸篓，并清理残留更新缓存。")
        } else if report.removedStaleArchiveCount > 0 {
            parts.append("已自动将 \(report.removedStaleArchiveCount) 个旧版安装包移至废纸篓。")
        } else if report.removedStaleStagingCount > 0 {
            parts.append("已清理残留更新缓存。")
        }
        return parts.joined(separator: "")
    }

    private func formattedVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "最新版本" }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return "v\(trimmed.dropFirst())"
        }
        return "v\(trimmed)"
    }
}

/// 挂载应用更新弹窗（`.sheet`）与升级完成顶部提示条（`.overlay`）。
struct AppUpdateOverlay: ViewModifier {
    @ObservedObject var updateModel: AppUpdateModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .sheet(
                isPresented: $updateModel.isUpdateSheetPresented,
                onDismiss: { updateModel.dismissUpdateModal() },
                content: { AppUpdateSheet(updateModel: updateModel) }
            )
            .overlay(alignment: .top) {
                if let notice = updateModel.startupUpdateNotice {
                    AppUpdateStartupBanner(report: notice) {
                        updateModel.dismissStartupNotice()
                    }
                    .padding(.top, 44)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: updateModel.startupUpdateNotice != nil)
    }
}
