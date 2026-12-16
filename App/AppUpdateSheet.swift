import AppKit
import ShinAppServices
import SwiftUI

/// 应用更新弹窗：展示版本对比、更新日志、下载设置、实时进度与一键安装重启。
struct AppUpdateSheet: View {
    @ObservedObject var updateModel: AppUpdateModel

    private var activeRelease: AppReleaseInfo? {
        switch updateModel.phase {
        case let .updateAvailable(release),
             let .downloading(release, _),
             let .verifyingAndPreparing(release),
             let .installing(release):
            return release
        case let .readyToInstall(package):
            return package.release
        case let .failed(_, release):
            return release ?? updateModel.availableRelease
        case .idle, .checking, .upToDate:
            return updateModel.availableRelease
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            releaseNotesSection
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            downloadOptionsBar
            phaseStatusSection
            Divider()
            footerSection
        }
        .padding(20)
        .frame(width: 540, height: 500)
        .interactiveDismissDisabled(updateModel.isBusyDownloadingOrInstalling)
    }

    private var headerSection: some View {
        let info = updateModel.bundleInfo
        return HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(headerTitleText)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)

                HStack(spacing: 8) {
                    AppUpdateCapsuleBadge(text: "当前 \(info.displayVersion)", tint: .secondary)
                    if let release = activeRelease {
                        Image(systemName: "arrow.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        AppUpdateCapsuleBadge(text: "最新 \(release.version.fullTagString)", tint: .indigo)
                        if let publishedAt = release.publishedAt {
                            Text("发布于 \(publishedAt.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var headerTitleText: String {
        if let release = activeRelease {
            let trimmed = release.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "发现 ShinApple 新版本 \(release.version.fullTagString)" : trimmed
        }
        return "ShinApple 软件更新"
    }

    private var releaseNotesSection: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text("更新说明")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView {
                releaseNotesBody
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(Color.primary.opacity(0.035), in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var releaseNotesBody: some View {
        if let release = activeRelease {
            let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if notes.isEmpty {
                Text("此版本未附带更新说明，可在 GitHub 发布页查看完整变更记录。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(notes)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if case .checking = updateModel.phase {
            Text("正在从 GitHub Releases 读取最新发行说明……")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if case .upToDate = updateModel.phase {
            Text("当前安装的 \(updateModel.bundleInfo.fullDisplayVersion) 已是最新发行版，无需更新。")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            Text("点击右下角按钮检查 GitHub Releases 最新版本。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var downloadOptionsBar: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let pathText = updateModel.downloadDirectoryURL
            .map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "系统默认下载目录"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
                Text("下载目录：").font(.caption).foregroundStyle(.secondary)
                Text(pathText)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(updateModel.downloadDirectoryURL?.path ?? "")
                Spacer(minLength: 8)
                Button("更改位置…") { updateModel.chooseDownloadDirectory() }
                    .controlSize(.small)
                    .disabled(updateModel.isBusyDownloadingOrInstalling)
            }

            if let dirError = updateModel.downloadDirectoryMessage {
                Text(dirError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("更新安装完成后自动将旧安装包移至废纸篓", isOn: $updateModel.cleanupAfterInstall)
                .font(.caption)
                .disabled(updateModel.isBusyDownloadingOrInstalling)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.045), in: shape)
        .overlay {
            shape
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var phaseStatusSection: some View {
        switch updateModel.phase {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检查 GitHub Releases 最新版本……").font(.callout).foregroundStyle(.secondary)
            }
        case let .upToDate(version, checkedAt):
            let time = checkedAt.formatted(date: .omitted, time: .shortened)
            Label("当前 \(version.displayString) 已是最新版本（检查于 \(time)）",
                  systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
        case let .updateAvailable(release):
            availableAssetSummary(release)
        case let .downloading(_, progress):
            AppUpdateProgressBar(progress: progress)
        case .verifyingAndPreparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在校验 SHA-256 哈希、解包并验证开发者代码签名……")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case let .readyToInstall(package):
            readyToInstallView(package)
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在退出当前版本并启动新版本，请稍候……").font(.callout).foregroundStyle(.secondary)
            }
        case let .failed(message, _):
            Label(message, systemImage: "xmark.octagon.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func availableAssetSummary(_ release: AppReleaseInfo) -> some View {
        if let asset = release.preferredAsset {
            let sizeText = ByteCountFormatter.string(fromByteCount: asset.sizeBytes, countStyle: .file)
            VStack(alignment: .leading, spacing: 3) {
                Text("安装包：\(asset.name)（\(sizeText)）").font(.caption.weight(.medium))
                Text("下载后将自动完成 SHA-256 完整性校验与代码签名验证。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            let reason = release.hasUnsupportedArchitectureAssets
                ? "此版本暂未提供适用于当前架构（\(updateModel.bundleInfo.architecture)）的自动安装包，请前往 GitHub 发布页查看。"
                : "此版本未附带可自动下载的 macOS 安装包（.zip / .dmg），请前往 GitHub 发布页手动获取。"
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func readyToInstallView(_ package: AppUpdatePreparedPackage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("新版本 \(package.release.version.displayString) 校验通过，准备就绪",
                  systemImage: "checkmark.seal.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.green)
            Text(AppUpdateFormatting.installTargetDescription(package.installTarget))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("本机歌词数据库、单词本、AI 密钥及偏好设置将完整保留。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            if let release = activeRelease {
                if !updateModel.isBusyDownloadingOrInstalling {
                    Button("忽略此版本") { updateModel.ignoreAvailableRelease() }
                }
                Button("GitHub 发布页") { updateModel.openReleasePage(release) }
            } else {
                Button("GitHub 发布页") { updateModel.openReleasesPage() }
            }
            Spacer(minLength: 8)
            trailingFooterButtons
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private var trailingFooterButtons: some View {
        switch updateModel.phase {
        case .downloading:
            Button("取消下载") { updateModel.cancelDownload() }
                .keyboardShortcut(.cancelAction)
        case .verifyingAndPreparing, .installing:
            Button("请稍候…") {}
                .disabled(true)
        default:
            Button("关闭") { updateModel.dismissUpdateModal() }
                .keyboardShortcut(.cancelAction)
            trailingPrimaryButtons
        }
    }

    @ViewBuilder
    private var trailingPrimaryButtons: some View {
        switch updateModel.phase {
        case let .readyToInstall(package):
            readyToInstallActionButtons(package)
        case let .updateAvailable(release):
            if release.preferredAsset != nil {
                Button("下载并准备安装") { updateModel.startDownloadAndPrepare() }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("前往 GitHub 下载") { updateModel.openReleasePage(release) }
                    .buttonStyle(.borderedProminent)
            }
        case let .failed(_, release):
            if updateModel.canRestorePreparedPackage {
                Button("恢复已就绪安装包") { updateModel.restorePreparedPackage() }
                    .buttonStyle(.borderedProminent)
            } else if let release, release.preferredAsset != nil {
                Button("重试") { updateModel.startDownloadAndPrepare() }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("重新检查") { Task { await updateModel.checkForUpdates(userInitiated: true) } }
                    .buttonStyle(.borderedProminent)
            }
        case .idle, .checking, .upToDate:
            let checking = updateModel.phase == .checking
            Button(checking ? "正在检查…" : "重新检查") {
                Task { await updateModel.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(checking)
        case .downloading, .verifyingAndPreparing, .installing:
            EmptyView()
        }
    }

    @ViewBuilder
    private func readyToInstallActionButtons(_ package: AppUpdatePreparedPackage) -> some View {
        switch package.installTarget {
        case .replaceRunningApp, .installToApplications:
            Button("立即安装并重启") { updateModel.installAndRelaunch() }
                .buttonStyle(.borderedProminent)
        case let .developmentBuild(_, appsDestinationURL, appsWritable):
            if appsWritable {
                Button("打开「应用程序」") {
                    updateModel.openApplicationsFolder(for: appsDestinationURL)
                }
            }
            Button("在访达中显示安装包") { updateModel.revealPreparedPackageInFinder(package) }
                .buttonStyle(.borderedProminent)
        case .readOnlyDestination:
            Button("在访达中显示安装包") { updateModel.revealPreparedPackageInFinder(package) }
                .buttonStyle(.borderedProminent)
        }
    }
}
