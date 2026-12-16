import ShinAppServices
import SwiftUI

/// 应用更新 UI 共享的胶囊标签组件。
struct AppUpdateCapsuleBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

/// 应用更新 UI 共享的线性下载进度条与字节统计。
struct AppUpdateProgressBar: View {
    let progress: AppUpdateDownloadProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let fraction = progress.fractionCompleted {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
            HStack {
                Text(AppUpdateFormatting.formattedBytes(progress))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if let fraction = progress.fractionCompleted {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// 更新界面共享的架构标签、字节格式化与安装策略描述文本。
enum AppUpdateFormatting {
    static func architectureBadgeText(_ architecture: String) -> String {
        switch architecture {
        case "arm64": return "Apple Silicon (arm64)"
        case "x86_64": return "Intel (x86_64)"
        default: return architecture
        }
    }

    static func canAutoReplace(_ target: AppUpdateInstallTarget) -> Bool {
        switch target {
        case .replaceRunningApp, .installToApplications:
            return true
        case .developmentBuild, .readOnlyDestination:
            return false
        }
    }

    static func formattedBytes(_ progress: AppUpdateDownloadProgress) -> String {
        let written = ByteCountFormatter.string(fromByteCount: progress.bytesWritten, countStyle: .file)
        if let total = progress.totalBytes, total > 0 {
            let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "\(written) / \(totalStr)"
        }
        return "已下载 \(written)"
    }

    static func shortTargetHint(for target: AppUpdateInstallTarget) -> String {
        switch target {
        case let .replaceRunningApp(destinationURL, _):
            return "安装后将自动替换 \(destinationURL.path) 并重启。"
        case let .installToApplications(destinationURL, _):
            return "安装后将迁入「应用程序」（\(destinationURL.path)）并清理旧副本。"
        case .developmentBuild:
            return "当前运行在开发构建目录，系统已禁止自动覆盖；请在访达中查看安装包。"
        case let .readOnlyDestination(reason, _):
            return "\(reason) 请在访达中查看安装包并手动拖入「应用程序」。"
        }
    }

    static func installTargetDescription(_ target: AppUpdateInstallTarget) -> String {
        switch target {
        case let .replaceRunningApp(destinationURL, _):
            return "将退出当前应用并原地替换 \(destinationURL.path)，随后自动启动新版本。"
        case let .installToApplications(destinationURL, _):
            return "当前从下载目录运行，将安装到「应用程序」（\(destinationURL.path)）并清理旧副本，随后自动重启。"
        case let .developmentBuild(runningURL, _, applicationsWritable):
            let extra = applicationsWritable
                ? "如需体验新版本，请在访达打开安装包后手动拖入「应用程序」。"
                : "请在访达中查看安装包。"
            return "检测到当前为开发构建目录（\(runningURL.path)），不会自动覆盖工程构建产物。\(extra)"
        case let .readOnlyDestination(reason, _):
            return "\(reason) 已校验的安装包保存在下载目录，请在访达中打开并手动拖入「应用程序」。"
        }
    }
}
