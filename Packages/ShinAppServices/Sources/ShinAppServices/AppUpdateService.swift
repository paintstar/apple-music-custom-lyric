import Foundation

/// 应用自动更新业务协调门面：串联版本检查、可配置下载目录、进度下载、SHA-256 与签名校验、原子安装与启动后清理。
public final class AppUpdateService: @unchecked Sendable {
    public let settingsStore: AppUpdateSettingsStore
    public let installer: AppUpdateInstaller

    private let networkClient: any AppUpdateNetworkFetching
    private let bundleInfoProvider: @Sendable () -> AppBundleInfo
    private let nowProvider: @Sendable () -> Date

    public init(
        settingsStore: AppUpdateSettingsStore = AppUpdateSettingsStore(),
        networkClient: any AppUpdateNetworkFetching = GitHubReleaseUpdateClient(),
        installer: AppUpdateInstaller = AppUpdateInstaller(),
        bundleInfoProvider: @escaping @Sendable () -> AppBundleInfo = { AppBundleInfo.current() },
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settingsStore = settingsStore
        self.networkClient = networkClient
        self.installer = installer
        self.bundleInfoProvider = bundleInfoProvider
        self.nowProvider = nowProvider
    }

    public var currentBundleInfo: AppBundleInfo {
        bundleInfoProvider()
    }

    public var releasesPageURL: URL {
        GitHubReleaseUpdateClient.releasesPageURL
    }

    /// 检查 GitHub Releases 最新版本；可选择是否跳过用户已忽略的标签。
    public func checkForUpdates(respectIgnoredTag: Bool = false) async throws -> AppUpdateCheckOutcome {
        let info = bundleInfoProvider()
        guard let currentVersion = AppSemanticVersion(parsing: info.shortVersion) else {
            throw AppUpdateError.invalidCurrentVersion(info.shortVersion)
        }

        let release = try await networkClient.fetchLatestRelease(
            architecture: info.architecture,
            userAgentVersion: currentVersion.displayString
        )
        let checkedAt = nowProvider()
        settingsStore.lastCheckedAt = checkedAt

        guard release.version > currentVersion else {
            return .upToDate(current: currentVersion, checkedAt: checkedAt)
        }
        if respectIgnoredTag && settingsStore.ignoredTagName == release.tagName {
            return .upToDate(current: currentVersion, checkedAt: checkedAt)
        }
        return .updateAvailable(release)
    }

    /// 评估当前运行包对应的安装策略目标（原地替换、装入应用程序、开发构建保护或只读提示）。
    public func resolveInstallTarget(for runningURL: URL? = nil) -> AppUpdateInstallTarget {
        let targetURL = runningURL ?? bundleInfoProvider().bundleURL
        let downloadDir = (try? settingsStore.resolveDownloadDirectory()) ?? settingsStore.defaultDownloadDirectoryURL()
        return installer.resolveInstallTarget(runningBundleURL: targetURL, downloadDirectoryURL: downloadDir)
    }

    /// 下载更新包到用户配置的下载目录，执行 SHA-256 校验、解包并验签，返回待安装更新包。
    public func downloadAndPrepareUpdate(
        _ release: AppReleaseInfo,
        onProgress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void = { _ in },
        onStageChange: @escaping @Sendable (AppUpdatePrepareStage) -> Void = { _ in }
    ) async throws -> AppUpdatePreparedPackage {
        let info = bundleInfoProvider()
        guard let asset = release.preferredAsset else {
            throw AppUpdateError.noCompatibleAsset(architecture: info.architecture)
        }
        guard AppReleaseAsset.isSafeArchiveFileName(asset.name) else {
            throw AppUpdateError.invalidReleasePayload("安装包文件名包含不安全字符：\(asset.name)")
        }
        guard asset.sha256Hex != nil else {
            throw AppUpdateError.missingSHA256Digest
        }

        let downloadDir = try settingsStore.resolveDownloadDirectory().standardizedFileURL
        let destinationArchiveURL = downloadDir.appendingPathComponent(asset.name, isDirectory: false).standardizedFileURL
        guard destinationArchiveURL.deletingLastPathComponent() == downloadDir else {
            throw AppUpdateError.invalidReleasePayload("安装包目标路径越界：\(asset.name)")
        }

        let downloadedURL = try await networkClient.downloadAsset(
            asset,
            to: destinationArchiveURL,
            onProgress: { progress in
                onProgress(progress)
                onStageChange(.downloading(progress))
            }
        )

        onStageChange(.verifyingAndPreparing)
        try installer.verifyArchiveSHA256(fileURL: downloadedURL, expectedHex: asset.sha256Hex)

        let installTarget = installer.resolveInstallTarget(
            runningBundleURL: info.bundleURL,
            downloadDirectoryURL: downloadDir
        )
        let extracted = try await installer.extractAndVerify(
            archiveURL: downloadedURL,
            kind: asset.kind,
            expectedVersion: release.version,
            expectedBundleIdentifier: info.bundleIdentifier
        )

        return AppUpdatePreparedPackage(
            release: release,
            archiveURL: downloadedURL,
            stagingDirectoryURL: extracted.stagingDirectoryURL,
            verifiedAppURL: extracted.verifiedAppURL,
            verifiedShortVersion: extracted.verifiedShortVersion,
            verifiedBundleIdentifier: extracted.verifiedBundleIdentifier,
            installTarget: installTarget
        )
    }

    /// 写入升级收据并启动脱离主进程的原子替换安装脚本；调用成功后调用方应立即退出当前应用。
    public func installAndRelaunch(
        _ package: AppUpdatePreparedPackage,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws {
        let info = bundleInfoProvider()
        let downloadDir = try settingsStore.resolveDownloadDirectory()
        let currentVersion = info.semanticVersion?.displayString ?? info.displayVersion
        try installer.launchDetachedInstaller(
            preparedPackage: package,
            currentVersion: currentVersion,
            currentPID: currentPID,
            settingsStore: settingsStore,
            downloadDirectoryURL: downloadDir
        )
    }

    /// 清理暂存目录，并在新版本启动后根据收据将旧版安装包安全移入废纸篓。
    public func performStartupCleanup(updatedFromArgument: String? = nil) -> AppUpdateStartupCleanupReport? {
        let info = bundleInfoProvider()
        guard let currentVersion = AppSemanticVersion(parsing: info.shortVersion) else {
            return nil
        }
        return installer.performPostUpdateCleanupIfNeeded(
            currentVersion: currentVersion,
            updatedFromArgument: updatedFromArgument,
            settingsStore: settingsStore
        )
    }

    /// 取消或放弃本次安装时，清理已解包的临时暂存目录。
    public func cleanupPreparedPackage(_ package: AppUpdatePreparedPackage) {
        try? FileManager.default.removeItem(at: package.stagingDirectoryURL)
    }

    public func ignoreRelease(tagName: String) {
        settingsStore.ignoredTagName = tagName
    }

    public func clearIgnoredRelease() {
        settingsStore.ignoredTagName = nil
    }
}
