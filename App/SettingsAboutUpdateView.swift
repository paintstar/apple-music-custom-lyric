import AppKit
import ShinAppServices
import SwiftUI

/// 设置页「关于与更新」分类视图：版本展示、检查更新、下载目录配置与本地隐私说明。
struct SettingsAboutUpdateView: View {
    @ObservedObject var updateModel: AppUpdateModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            versionAndUpdateCard
            preferencesAndCleanupCard
            aboutCard
        }
    }

    // MARK: - 1. 版本与更新卡片

    private var versionAndUpdateCard: some View {
        let info = updateModel.bundleInfo
        return SettingsSectionCard(title: "版本与更新") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 48, height: 48)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text("ShinApple").font(.headline)
                            AppUpdateCapsuleBadge(
                                text: "\(info.displayVersion) (Build \(info.buildVersion))",
                                tint: .indigo
                            )
                            AppUpdateCapsuleBadge(
                                text: AppUpdateFormatting.architectureBadgeText(info.architecture),
                                tint: .secondary
                            )
                            if updateModel.isMock {
                                AppUpdateCapsuleBadge(text: "模拟模式", tint: .orange)
                            }
                        }
                        statusSummaryView
                    }
                    Spacer(minLength: 0)
                }

                activeTransferDetails

                HStack(spacing: 10) {
                    primaryActionButton
                    secondaryActionButton
                    Spacer(minLength: 0)
                    Button("GitHub 发布页") { updateModel.openReleasesPage() }
                        .controlSize(.regular)
                }
            }
        }
    }

    @ViewBuilder
    private var statusSummaryView: some View {
        switch updateModel.phase {
        case .idle:
            Text(updateModel.lastCheckedAt.map { "上次检查：\($0.formatted(date: .abbreviated, time: .shortened))" }
                ?? "点击「立即检查更新」获取 GitHub Releases 最新版本。")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在检查最新版本……").font(.caption).foregroundStyle(.secondary)
            }
        case let .upToDate(version, checkedAt):
            let time = checkedAt.formatted(date: .abbreviated, time: .shortened)
            Label("当前已是最新版本（\(version.displayString)）· 检查于 \(time)",
                  systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case let .updateAvailable(release):
            HStack(spacing: 6) {
                Circle().fill(Color.appleMusicPink).frame(width: 7, height: 7)
                Text("发现新版本 \(release.version.fullTagString)（\(release.title)）")
                    .font(.caption.weight(.medium))
            }
        case let .downloading(release, _):
            Text("正在下载新版本 \(release.version.displayString) 安装包……")
                .font(.caption.weight(.medium))
        case let .verifyingAndPreparing(release):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在校验 \(release.version.displayString) 的 SHA-256 摘要、解包并验签……")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .readyToInstall(package):
            Label("新版本 \(package.release.version.displayString) 已校验通过，可立即安装",
                  systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        case let .installing(release):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在退出当前版本并启动 \(release.version.displayString)……")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .failed(message, _):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var activeTransferDetails: some View {
        if case let .downloading(_, progress) = updateModel.phase {
            AppUpdateProgressBar(progress: progress)
        } else if case let .readyToInstall(package) = updateModel.phase {
            Text(AppUpdateFormatting.shortTargetHint(for: package.installTarget))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        switch updateModel.phase {
        case .updateAvailable:
            Button("查看更新与安装…") { updateModel.openUpdateModal() }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        case let .readyToInstall(package):
            if AppUpdateFormatting.canAutoReplace(package.installTarget) {
                Button("立即安装并重启") { updateModel.installAndRelaunch() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else {
                Button("在访达中显示安装包") { updateModel.revealPreparedPackageInFinder(package) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            }
        case .downloading, .verifyingAndPreparing, .installing:
            Button("查看更新详情…") { updateModel.openUpdateModal() }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        case .idle, .checking, .upToDate, .failed:
            if case .failed = updateModel.phase, updateModel.canRestorePreparedPackage {
                Button("恢复已就绪安装包") { updateModel.restorePreparedPackage() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else {
                let isChecking = updateModel.phase == .checking
                Button(isChecking ? "正在检查…" : "立即检查更新") {
                    Task { await updateModel.checkForUpdates(userInitiated: true) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isChecking)
            }
        }
    }

    @ViewBuilder
    private var secondaryActionButton: some View {
        switch updateModel.phase {
        case let .updateAvailable(release) where release.preferredAsset != nil:
            Button("立即下载更新") { updateModel.startDownloadAndPrepare() }
                .controlSize(.regular)
        case .downloading:
            Button("取消下载") { updateModel.cancelDownload() }
                .controlSize(.regular)
        case .readyToInstall:
            Button("查看更新详情…") { updateModel.openUpdateModal() }
                .controlSize(.regular)
        case let .failed(_, release) where release != nil:
            Button("查看更新详情…") { updateModel.openUpdateModal() }
                .controlSize(.regular)
        default:
            EmptyView()
        }
    }

    // MARK: - 2. 更新偏好与旧版清理卡片

    private var preferencesAndCleanupCard: some View {
        SettingsSectionCard(title: "更新偏好与旧版清理") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("启动时自动静默检查新版本", isOn: $updateModel.autoCheckOnLaunch)
                    .disabled(updateModel.isMock)
                if updateModel.isMock {
                    Text("当前处于离线模拟模式，不会联网检查更新。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Divider()
                downloadDirectoryRow
                Divider()

                Toggle("更新安装完成后自动将旧安装包移至废纸篓", isOn: $updateModel.cleanupAfterInstall)

                Text("升级替换仅更新应用程序本体，会自动保留本地歌词数据库、生词本、AI 密钥（钥匙串）及全部偏好设置，并在新版本启动后自动清理旧版本应用与残留临时文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var downloadDirectoryRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text("安装包下载目录").font(.callout.weight(.semibold))
                        Spacer(minLength: 0)
                        directoryButtons
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("安装包下载目录").font(.callout.weight(.semibold))
                        directoryButtons
                    }
                }
                Text(updateModel.isCustomDownloadDirectory ? "自定义位置" : "默认位置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let url = updateModel.downloadDirectoryURL {
                    Text((url.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .help(url.path)
                        .contextMenu {
                            Button("复制完整路径") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.path, forType: .string)
                            }
                        }
                }
                if let message = updateModel.downloadDirectoryMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var directoryButtons: some View {
        HStack(spacing: 8) {
            Button("更改位置…") { updateModel.chooseDownloadDirectory() }
                .controlSize(.regular)
            if updateModel.isCustomDownloadDirectory {
                Button("恢复默认") { updateModel.resetDownloadDirectory() }
                    .controlSize(.regular)
            }
        }
        .disabled(updateModel.isBusyDownloadingOrInstalling)
    }

    // MARK: - 3. 关于卡片

    private var aboutCard: some View {
        let info = updateModel.bundleInfo
        return SettingsSectionCard(title: "关于 ShinApple") {
            VStack(alignment: .leading, spacing: 10) {
                Text("© ShinApple · macOS 歌曲语言学习播放器（\(info.bundleIdentifier)）")
                    .font(.callout.weight(.medium))
                Text("所有本地歌词文档、单词本与学习笔记均保存在本机；无账号系统、无遥测或后台上传。AI API 密钥仅存于 macOS 钥匙串，更新与歌词查询仅按需匿名访问公开端点。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("学习歌曲与备份…") {
                        NotificationCenter.default.post(name: .shinSelectLibraryPage, object: nil)
                    }
                    .controlSize(.regular)
                    Button("开源项目与许可") { updateModel.openReleasesPage() }
                        .controlSize(.regular)
                }
            }
        }
    }
}
